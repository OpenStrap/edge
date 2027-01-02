// CoachEngine — the agentic core. Talks to an OpenAI-compatible provider directly
// (BYOK), runs a tool-calling loop over read-only data tools + a plot tool + action
// tools (writes require user confirmation), and streams items back to the UI.
//
// Data flow: user asks → model calls data tools (we read via the LocalRepository
// seam) → model reasons → optionally calls plot_chart with a figure it built →
// optionally proposes an action (we confirm) → model returns the final text.
//
// CLOUD EXCISED: the data tools used to hit the authed backend via ApiClient. They
// now go through LocalRepository (lib/data/local_repository.dart) — the same
// surface, implemented on-device by the future analytics re-layer. The LLM call
// itself still uses `http` directly (BYOK, the user's own provider — not our backend).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../ai/briefing.dart' show BriefingStore;
import '../ai/journal_ai.dart' show mergeJournalEntry;
import '../data/day_label.dart';
import '../data/db.dart';
import '../state/prefs.dart';
import '../data/local_repository.dart';
import '../models/metric.dart' show Metric;
import '../models/payloads.dart' show todayHeadlineOf;
import '../sync/reset_gate.dart';
import '../state/vitals_only.dart';
import 'coach_actions.dart';
import 'coach_chat_completions.dart';
import 'coach_chatgpt.dart';
import '../integrations/calendar.dart';
import '../integrations/weather.dart';
import 'coach_config.dart';
import 'coach_apple.dart';
import 'coach_db.dart';
import 'coach_gemini.dart';
import 'coach_prompt.dart';
import 'coach_messages.dart';
import 'coach_responses.dart';

// ── value types ──────────────────────────────────────────────────────────────

/// A figure the model built from data it fetched; the app renders it animated.
class ChartSpec {
  final String type; // 'bar' | 'line' | 'area'
  final String title;
  final List<String> xLabels;
  final List<ChartSeries> series;
  final String unit;
  final String? note;
  ChartSpec({
    required this.type,
    required this.title,
    required this.xLabels,
    required this.series,
    this.unit = '',
    this.note,
  });

  // Some OpenAI-compatible models (e.g. minimax via NVIDIA NIM) wrap array params
  // as {"item":[...]} and emit numbers as strings. Be liberal in what we accept.
  static List<dynamic> _asList(dynamic v) {
    if (v is List) return v;
    if (v is Map && v['item'] is List) return v['item'] as List;
    if (v is Map && v['items'] is List) return v['items'] as List;
    return const [];
  }

  /// The one rule for reading a model-written number, shared with the `render`
  /// figures.
  static double? asNum(dynamic v) {
    if (v == null) return null;
    // NaN/Infinity is not a value, and jsonEncode cannot save it.
    if (v is num) return v.isFinite ? v.toDouble() : null;
    if (v is String) {
      final d = double.tryParse(v.trim());
      if (d != null) return d.isFinite ? d : null;
      // tolerate "62 ms" / "62ms": one number, then unit text with no more
      // digits. "12,345", "7:30", "2h 15m" and "1.2k" are not a single plain
      // number, so they read as absent rather than as 12, 7, 2 or 1.2.
      final m = RegExp(r'^\s*(-?\d+(?:\.\d+)?)\s*([^\d,.:]*)$').firstMatch(v);
      if (m == null) return null;
      if (RegExp(r'^[kKMB]$').hasMatch(m.group(2)!.trim())) return null;
      final u = double.tryParse(m.group(1)!);
      return u != null && u.isFinite ? u : null;
    }
    if (v is Map) return asNum(v['value'] ?? v['y'] ?? v['v']); // {value:62}/{y:62}
    return null;
  }

  Map<String, dynamic> toJson() => {
        'type': type, 'title': title, 'x_labels': xLabels, 'unit': unit, 'note': note,
        'series': series.map((s) => {'name': s.name, 'values': s.values}).toList(),
      };

  static ChartSpec? tryParse(Map<String, dynamic> j) {
    try {
      final rawSeries = _asList(j['series']);
      final series = rawSeries.whereType<Map>().map((s) {
        final vals = _asList(s['values'] ?? s['data'] ?? s['y']).map(asNum).toList();
        return ChartSeries(name: (s['name'] ?? s['label'] ?? '').toString(), values: vals);
      }).where((s) => s.values.any((v) => v != null)).toList(); // drop all-null series
      if (series.isEmpty) return null;
      final xs = _asList(j['x_labels'] ?? j['labels'] ?? j['x']).map((e) => '$e').toList();
      return ChartSpec(
        type: (j['type'] ?? 'bar').toString(),
        title: (j['title'] ?? '').toString(),
        xLabels: xs,
        series: series,
        unit: (j['unit'] ?? j['y_unit'] ?? '').toString(),
        note: j['note']?.toString(),
      );
    } catch (_) {
      return null;
    }
  }
}

class ChartSeries {
  final String name;
  final List<double?> values;
  ChartSeries({required this.name, required this.values});
}

/// A write the model wants to perform — surfaced to the user for confirmation.
class ActionRequest {
  final String tool;
  final String title;     // e.g. "Log a period"
  final String summary;   // human description of exactly what will happen
  final Map<String, dynamic> args;
  ActionRequest({required this.tool, required this.title, required this.summary, required this.args});
}

/// One rendered chat item.
enum CoachItemKind { user, assistant, chart, render, error }

class CoachItem {
  final CoachItemKind kind;
  final String? text;
  final ChartSpec? chart;
  /// Generic render spec ({type, title?, ...payload}) drawn by [CoachRender].
  final Map<String, dynamic>? render;
  CoachItem.user(this.text) : kind = CoachItemKind.user, chart = null, render = null;
  CoachItem.assistant(this.text) : kind = CoachItemKind.assistant, chart = null, render = null;
  CoachItem.error(this.text) : kind = CoachItemKind.error, chart = null, render = null;
  CoachItem.chart(this.chart) : kind = CoachItemKind.chart, text = null, render = null;
  CoachItem.render(this.render) : kind = CoachItemKind.render, text = null, chart = null;

  Map<String, dynamic> toJson() =>
      {'kind': kind.name, 'text': text, 'chart': chart?.toJson(), 'render': render};

  static CoachItem fromJson(Map<String, dynamic> j) {
    final k = j['kind'];
    if (k == 'chart' && j['chart'] is Map) {
      final c = ChartSpec.tryParse((j['chart'] as Map).cast<String, dynamic>());
      if (c != null) return CoachItem.chart(c);
    }
    if (k == 'render' && j['render'] is Map) {
      return CoachItem.render((j['render'] as Map).cast<String, dynamic>());
    }
    final t = j['text']?.toString();
    if (k == 'user') return CoachItem.user(t);
    if (k == 'error') return CoachItem.error(t);
    return CoachItem.assistant(t);
  }
}

/// Lightweight index entry for a saved chat session (for the history list).
class CoachSessionMeta {
  final String id;
  final String title;
  final int updatedAt; // ms since epoch
  final String preview;
  CoachSessionMeta(this.id, this.title, this.updatedAt, this.preview);
  Map<String, dynamic> toJson() => {'id': id, 'title': title, 'updatedAt': updatedAt, 'preview': preview};
  static CoachSessionMeta fromJson(Map<String, dynamic> j) => CoachSessionMeta(
        (j['id'] ?? '').toString(), (j['title'] ?? '').toString(),
        (j['updatedAt'] as num?)?.toInt() ?? 0, (j['preview'] ?? '').toString());
}

// ── engine ───────────────────────────────────────────────────────────────────

/// Read-only tools with nothing required to ask for. A provider that sends NO
/// arguments at all for one of these (an empty string, or no `arguments` key)
/// is making a valid call, so it runs with `{}`. Refusing it would leave the
/// coach unable to read today's data on a provider that never sends `"{}"`.
/// Everything that writes is NOT here: an empty or missing argument for those
/// would run on fabricated defaults. Malformed text still refuses for all.
const kNoArgumentReadTools = {
  'get_today', 'get_medications', 'get_nutrition', 'get_weather', 'get_calendar',
};

class CoachEngine {
  final CoachConfig config;
  final LocalRepository api;
  final String storageKey; // per-user, so accounts don't share a transcript

  /// Pins the reply language (tests); null follows the app language.
  final String? languageCode;

  /// The data generation this engine started under. A reply still in flight
  /// when "Delete everything" runs lands after the chat files were swept, and
  /// saving it would write the deleted conversation back.
  /// An engine built while a reset is still running (the UI is not blocked
  /// during one) would otherwise take the new generation and save after the
  /// sweep; -1 never matches, so it never saves.
  final int _resetGen = ResetGate.active ? -1 : ResetGate.generation;
  final http.Client _http;

  /// Count of [send] calls currently inside their provider call(s). A local
  /// model can take minutes to answer, and the screen that started the call
  /// is routinely gone before it finishes — navigated away, or the app
  /// backgrounded and the route rebuilt. [dispose] must not close [_http]
  /// while this is above zero: doing so aborts whichever request(s) are still
  /// in flight out from under them, and the failure lands in a screen state
  /// (the caller's `mounted` checks) that no longer exists to show it — total
  /// silence instead of an answer or a real error. A plain bool here would
  /// under-count: if two `send` calls overlap, the first to finish would flip
  /// it false and let a requested dispose close the client on the second.
  int _sending = 0;

  /// Set by [requestDispose] when it is called while [_sending] is above
  /// zero. The actual close happens once the last overlapping [send]'s
  /// `finally` sees the count reach zero, not before.
  bool _disposeRequested = false;

  // OpenAI-format running history (system is added per-request) — the context we
  // resend every turn so the model remembers the conversation.
  final List<Map<String, dynamic>> _history = [];

  // Serializable display transcript (text bubbles + charts) shown in the UI.
  final List<CoachItem> transcript = [];

  /// Test seams for the history-trimming invariant. `_history` is private and
  /// the trim only runs deep inside the tool-calling loop, so there is no other
  /// way to pin the orphaned-`tool` edge case without a live provider.
  @visibleForTesting
  List<Map<String, dynamic>> get debugHistory => _history;

  @visibleForTesting
  void debugTrimHistory() => _trimHistory();

  String _systemPrompt() => withLanguage(
      coachSystemPrompt(_today(),
          vitalsOnly: VitalsOnlyMode.instance.on,
          // Apple's route builds its own instructions and does not read this
          // prompt; the note is left out of it too, so it never depends on that.
          notes: config.usesApple ? null : Prefs.getString(Prefs.coachNotes, '')),
      languageCode ?? appLanguageCode());

  @visibleForTesting
  String get debugSystemPrompt => _systemPrompt();

  // Current session identity (sessions are persisted per-user, many per user).
  String _sessionId = '';
  String _title = '';
  int _createdAt = 0;
  /// `rev` of the session file as this engine last read or wrote it.
  String _savedRev = '';
  String get sessionId => _sessionId;

  /// Stamp of the save this engine last loaded or wrote for its chat.
  String? _rev;

  /// Latest save stamp per chat (`storageKey/id`) in this process. Two screens
  /// can hold the same chat in two engines, each saving its own copy of the
  /// whole file; an engine whose [_rev] is behind this would drop the other's
  /// turn, so it saves as a new chat instead.
  static final Map<String, String> _savedRevs = {};

  /// The app's live session, which the repo seam alone cannot start or finish:
  /// timer, sensors, GPS and tallies live there. `started` is false when one
  /// was already running (`id` is that one).
  final ({String id, bool started}) Function(String type)? startLiveWorkout;

  /// Finishes the live session if [id] is it; null when it is not.
  final Future<Map<String, dynamic>?> Function(String id)? stopLiveWorkout;

  CoachEngine({
    this.startLiveWorkout,
    this.stopLiveWorkout,
    required this.config,
    required this.api,
    this.storageKey = 'anon',
    this.languageCode,
    http.Client? client,
  }) : _http = client ?? http.Client();

  // ── prompt size ceilings ────────────────────────────────────────────────────
  //
  // The coach's tools read the on-device health database and every result is
  // resent, verbatim, on EVERY subsequent turn. Without a ceiling a model that
  // keeps widening its queries would eventually serialize the whole database
  // into a request bound for a third-party endpoint. Three bounds, all
  // independent of the provider's own context limit:
  //   • per tool result  — one query can't dominate the window;
  //   • rolling history  — the resent conversation is bounded in BYTES, not
  //     just in message count (60 × 16 KB was ~1 MB);
  //   • per request      — a hard fail-closed ceiling in [postChat].

  /// Max characters of any single tool result kept in the resent history.
  static const int kMaxToolResultChars = 16000;

  /// The ceiling for `get_ecg_reading` alone.
  ///
  /// The bound above exists because the MODEL widens its own queries — it can
  /// keep asking `run_sql` for more until one result dominates the window.
  /// `get_ecg_reading` is not that shape: it is a bound lookup of ONE reading
  /// by id, and its size is decided by the band (a completed reading is 30 s
  /// at 100 Hz), not by the model. Clipping it would not restrain a model, it
  /// would only decimate a waveform to make room for the prose describing it.
  static const int kMaxEcgToolResultChars = 24000;

  /// Max characters of running history resent on each turn.
  static const int kMaxHistoryChars = 120000;

  /// What an over-budget tool result in the current turn is replaced with.
  static const String _kDroppedToolResult =
      '(earlier result dropped to fit the conversation size limit — '
      're-run the query if it is still needed)';

  /// Hard ceiling on one serialized provider request body.
  static const int kMaxRequestBytes = 400 * 1024;

  static int _capFor(String tool) =>
      tool == 'get_ecg_reading' ? kMaxEcgToolResultChars : kMaxToolResultChars;

  static String _clipToolResult(String s, String tool) {
    final cap = _capFor(tool);
    return s.length <= cap
        ? s
        : '${s.substring(0, cap)}…(truncated — narrow the query)';
  }

  int _historyChars() {
    var n = 0;
    for (final m in _history) {
      // Bytes, as the limit says and as the request size is checked: a
      // character count lets non-ASCII history through the trim and then
      // over kMaxRequestBytes.
      n += utf8.encode(jsonEncode(m)).length;
    }
    return n;
  }

  /// Bound the resent history in bytes, dropping WHOLE turns from the oldest
  /// end so a `tool` message never outlives the assistant turn whose
  /// `tool_calls` it answers (providers 400 on an orphaned tool message).
  void _trimHistory() {
    if (_history.any((message) => message.containsKey('_responses_output'))) {
      // Responses reasoning and function calls form one ordered continuation.
      // Keep the current user turn intact, including opaque reasoning items.
      while (_historyChars() > kMaxHistoryChars) {
        final nextTurn = _history.indexWhere((m) => m['role'] == 'user', 1);
        if (nextTurn < 0) {
          throw CoachException(
            'This turn exceeded the conversation size limit. '
            'Start a new chat or ask a narrower question.',
          );
        }
        _history.removeRange(0, nextTurn);
      }
      return;
    }
    // The current turn starts at the LAST user message and is never dropped:
    // a tool-heavy turn (a handful of 16k run_sql results, each re-escaped by
    // jsonEncode) can outgrow the budget by itself, and walking the history
    // down past the question sent the provider a bare system prompt — the
    // model then answered "how can I help?" or the provider 400'd on a request
    // with no user message, and the question was gone from the saved session.
    if (_history.any((m) => m['role'] == 'user')) {
      // Whole older turns go first, oldest first. The search from index 1
      // stops at or before the current question, so it is never removed.
      while (_historyChars() > kMaxHistoryChars &&
          _history.lastIndexWhere((m) => m['role'] == 'user') > 0) {
        _history.removeRange(
            0, _history.indexWhere((m) => m['role'] == 'user', 1));
      }
      // Still over with only the current turn left: replace this turn's
      // oldest tool results with a stub. The message itself stays so its
      // tool_call_id still pairs with the assistant turn that requested it.
      for (var i = 0;
          i < _history.length && _historyChars() > kMaxHistoryChars;
          i++) {
        final m = _history[i];
        if (m['role'] == 'tool' && m['content'] != _kDroppedToolResult) {
          _history[i] = {...m, 'content': _kDroppedToolResult};
        }
      }
      if (_historyChars() > kMaxHistoryChars) {
        throw CoachException(
          'This turn exceeded the conversation size limit. '
          'Start a new chat or ask a narrower question.',
        );
      }
      return;
    }
    while (_historyChars() > kMaxHistoryChars && _history.length > 1) {
      _history.removeAt(0);
      while (_history.length > 1 && _history.first['role'] != 'user') {
        _history.removeAt(0);
      }
    }
    // Both loops stop at `length > 1`, so one turn larger than the whole budget
    // can strand a lone `tool` at the head: [assistant(tool_calls), tool] drops
    // the assistant and then has nothing left to pair with. That orphan is the
    // exact shape this method exists to prevent, and providers 400 on it, so
    // enforce the invariant unconditionally rather than as a side effect of the
    // loop bounds.
    while (_history.isNotEmpty && _history.first['role'] == 'tool') {
      _history.removeAt(0);
    }
  }

  void reset() { _history.clear(); transcript.clear(); }
  bool get hasHistory => _history.isNotEmpty;

  Future<Directory> _dir() => getApplicationDocumentsDirectory();
  Future<File> _sessionFile(String id) async => File('${(await _dir()).path}/coach_s_${storageKey}_$id.json');
  Future<File> _indexFile() async => File('${(await _dir()).path}/coach_idx_$storageKey.json');
  /// Millisecond stamp first so ids still read and sort by time, then a random
  /// suffix: two screens' engines can start a chat in the same millisecond.
  String _newId() => '${DateTime.now().millisecondsSinceEpoch}-'
      '${_idRandom.nextInt(1 << 32).toRadixString(16).padLeft(8, '0')}';
  static final _idRandom = Random();

  /// The `render` types `CoachFigure` draws (aliases included). Anything else
  /// would show an "app does not draw this" card while the model is told it
  /// worked, so it is refused back to the model instead.
  static const _renderTypes = {
    'line', 'area', 'multi_series', 'bar', 'bars', 'lanes', 'dual_axis',
    'hypnogram', 'zone_bar', 'stacked_zone_bar', 'gauge', 'kpi_grid',
    'heatmap', 'table',
  };

  /// Deletes every saved chat for every storage key. The transcripts live as
  /// files beside the database, not in it, so wiping the database leaves
  /// them, and the key is the same 'local' after a reset — the next profile
  /// would reopen the previous one's conversations, tool results included.
  /// Returns the number of files that could not be deleted.
  static Future<int> deleteAllSavedSessions() =>
      _serialFiles(_deleteAllSavedSessions);

  /// One queue for every chat-file write and the reset's sweep. A save that
  /// had already passed its reset check could otherwise still be writing
  /// while the sweep listed the folder, and land after it.
  static Future<void> _filesTail = Future<void>.value();

  /// Chats deleted in this process. Each screen has its own engine, so a
  /// second screen on the same chat still holds its id; this is what stops
  /// that engine's next save. Ids are minted fresh per chat and only reopened
  /// from the saved list, so a deleted one never legitimately comes back.
  /// Keyed `storageKey/id`, since chats of different accounts sit side by side.
  static final Set<String> _deletedSessionIds = {};

  /// Test seam: awaited by a save right after its reset check passes, so a
  /// test can hold a save mid-write while a reset sweeps.
  @visibleForTesting
  static Future<void> Function()? debugAfterSaveCheck;
  static Future<T> _serialFiles<T>(Future<T> Function() body) {
    final run = _filesTail.then((_) => body());
    _filesTail = run.then((_) {}, onError: (_) {});
    return run;
  }

  static Future<int> _deleteAllSavedSessions() async {
    _deletedSessionIds.clear();
    final dir = await getApplicationDocumentsDirectory();
    if (!await dir.exists()) return 0;
    var failed = 0;
    await for (final e in dir.list(followLinks: false)) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (!name.endsWith('.json') && !name.endsWith('.json.tmp')) continue;
      if (!name.startsWith('coach_s_') && !name.startsWith('coach_idx_')) continue;
      try {
        await e.delete();
      } catch (_) {
        failed++;
      }
    }
    return failed;
  }

  /// All saved sessions for this user, most recent first.
  Future<List<CoachSessionMeta>> listSessions() async {
    try {
      final f = await _indexFile();
      if (!await f.exists()) return _sessionsFromFiles();
      final list = (jsonDecode(await f.readAsString()) as List)
          .map((e) => CoachSessionMeta.fromJson((e as Map).cast<String, dynamic>())).toList();
      // A kill between a chat's write and the index write leaves the chat
      // file out of the index; pick those up instead of orphaning them.
      list.addAll(await _sessionsFromFiles(known: {for (final m in list) m.id}));
      list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      return list;
    } catch (_) {
      // Unreadable index (e.g. truncated by a kill mid-write): rebuild it from
      // the chat files instead of returning [] — the next save would rewrite
      // the index with only the current chat and orphan every other one.
      return _sessionsFromFiles();
    }
  }

  Future<List<CoachSessionMeta>> _sessionsFromFiles({Set<String> known = const {}}) async {
    final out = <CoachSessionMeta>[];
    try {
      final prefix = 'coach_s_${storageKey}_';
      final idPattern = RegExp(r'^\d+(-[0-9a-f]+)?$');
      await for (final e in (await _dir()).list(followLinks: false)) {
        if (e is! File) continue;
        final name = e.uri.pathSegments.last;
        if (!name.startsWith(prefix) || !name.endsWith('.json')) continue;
        final id = name.substring(prefix.length, name.length - 5);
        if (!idPattern.hasMatch(id) || known.contains(id)) continue;
        if (_deletedSessionIds.contains('$storageKey/$id')) continue;
        try {
          final j = jsonDecode(await e.readAsString()) as Map<String, dynamic>;
          out.add(CoachSessionMeta(id, (j['title'] ?? '').toString(),
              (j['updatedAt'] as num?)?.toInt() ?? 0, ''));
        } catch (_) {}
      }
    } catch (_) {}
    out.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return out;
  }

  /// Write to a temp file then rename, so a kill mid-write can't leave a
  /// truncated index behind.
  Future<void> _writeIndex(List<CoachSessionMeta> metas) async =>
      _writeAtomic(await _indexFile(), jsonEncode(metas.map((m) => m.toJson()).toList()));

  static Future<void> _writeAtomic(File f, String body) async {
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(body, flush: true);
    await tmp.rename(f.path);
  }

  /// On open: resume the most recent session, or start fresh if none.
  Future<void> restore() async {
    final metas = await listSessions();
    if (metas.isEmpty) {
      newSession();
      return;
    }
    await openSession(metas.first.id);
  }

  /// Start a brand-new conversation (not written to disk until first message).
  void newSession() {
    _sessionId = _newId();
    _rev = null;
    _title = '';
    _createdAt = 0;
    _savedRev = '';
    _history.clear();
    transcript.clear();
  }

  /// Load a specific session into the working set.
  Future<void> openSession(String id) async {
    try {
      final f = await _sessionFile(id);
      if (!await f.exists()) {
        newSession();
        return;
      }
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      _sessionId = id;
      _rev = _savedRevs['$storageKey/$id'];
      _title = (j['title'] ?? '').toString();
      _createdAt = (j['createdAt'] as num?)?.toInt() ?? 0;
      _savedRev = (j['rev'] ?? '').toString();
      _history
        ..clear()
        ..addAll(((j['history'] as List?) ?? const []).map((e) => (e as Map).cast<String, dynamic>()));
      transcript
        ..clear()
        ..addAll(((j['transcript'] as List?) ?? const [])
            .map((e) => CoachItem.fromJson((e as Map).cast<String, dynamic>())));
    } catch (_) {
      newSession();
    }
  }

  /// Persist the current session (caps history, updates the index).
  /// [trim] false caps only what is written: a mid-turn save must not cut the
  /// history the request in flight is about to be built from.
  /// It also writes the history as it is now: by the time the file queue gets
  /// to it, the turn may hold a tool call whose result is not in yet.
  Future<void> persist({bool trim = true}) {
    final asOfNow = trim ? null : List.of(_history);
    return _serialFiles(() => _persist(asOfNow));
  }

  Future<void> _persist(List<Map<String, dynamic>>? asOfNow) async {
    // Checked inside the queue: a reset that started while this waited has
    // swept the files by now, and this must not write the chat back.
    if (transcript.isEmpty || ResetGate.changedSince(_resetGen)) return;
    // Deleted from another screen's engine on the same chat: its late save
    // must not write the file and index entry back.
    if (_deletedSessionIds.contains('$storageKey/$_sessionId')) return;
    await debugAfterSaveCheck?.call();
    if (_sessionId.isEmpty) _sessionId = _newId();
    // Another engine saved this chat after we loaded it: writing ours over it
    // would lose its turn. Keep both, ours as a new chat.
    if (_savedRevs['$storageKey/$_sessionId'] != _rev) _sessionId = _newId();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_createdAt == 0) _createdAt = now;
    if (_title.isEmpty) _title = _deriveTitle();
    var history = asOfNow ?? _history;
    if (history.length > 60) {
      // A message-count cut can orphan function results or reasoning state.
      // Advance to a complete user turn; keep an oversized current turn intact.
      final cut = history.indexWhere(
        (m) => m['role'] == 'user',
        history.length - 60,
      );
      if (cut > 0) {
        if (asOfNow == null) {
          _history.removeRange(0, cut);
        } else {
          history = asOfNow.sublist(cut);
        }
      }
    }
    try {
      var f = await _sessionFile(_sessionId);
      // Another engine (a second coach screen) saved this chat since this one
      // read it. Overwriting would drop its turns, so save ours as a new chat.
      final onDisk = await _revOf(f);
      if (onDisk != null && onDisk != _savedRev) {
        _sessionId = _newId();
        _createdAt = now;
        f = await _sessionFile(_sessionId);
      }
      final rev = _newId();
      await _writeAtomic(f, jsonEncode({
        'rev': rev, 'title': _title, 'createdAt': _createdAt, 'updatedAt': now,
        'history': history, 'transcript': transcript.map((e) => e.toJson()).toList(),
      }, toEncodable: _encodable));
      _savedRev = rev;
      // Only after the file holds it, so an engine that opens the chat
      // between the two never pairs the new stamp with the old contents.
      _rev = rev;
      _savedRevs['$storageKey/$_sessionId'] = rev;
      await _updateIndex(_sessionId, _title, now, _preview());
    } catch (e) {
      debugPrint('coach: could not save chat: $e');
    }
  }

  static Future<String?> _revOf(File f) async {
    try {
      if (!await f.exists()) return null;
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return (j['rev'] ?? '').toString();
    } catch (_) {
      return null; // unreadable: nothing worth keeping, overwrite it
    }
  }

  /// NaN/Infinity from a model's tool args (a render payload, `1e999`) would
  /// make jsonEncode throw and the chat unsaveable; save them as null.
  static Object? _encodable(dynamic o) =>
      o is num ? null : (o as dynamic).toJson();

  Future<void> _updateIndex(String id, String title, int updatedAt, String preview) async {
    final metas = await listSessions();
    metas.removeWhere((m) => m.id == id);
    metas.insert(0, CoachSessionMeta(id, title, updatedAt, preview));
    final keep = metas.take(30).toList();
    for (final d in metas.skip(30)) {
      try {
        final f = await _sessionFile(d.id);
        if (await f.exists()) await f.delete();
        final t = File('${f.path}.tmp');
        if (await t.exists()) await t.delete();
      } catch (_) {}
    }
    try {
      await _writeIndex(keep);
    } catch (_) {}
  }

  /// Delete a session (and start fresh if it was the current one).
  Future<void> deleteSession(String id) =>
      _serialFiles(() => _deleteSession(id));

  Future<void> _deleteSession(String id) async {
    _deletedSessionIds.add('$storageKey/$id');
    try {
      final f = await _sessionFile(id);
      if (await f.exists()) await f.delete();
      final t = File('${f.path}.tmp');
      if (await t.exists()) await t.delete();
    } catch (_) {}
    final metas = await listSessions()..removeWhere((m) => m.id == id);
    try {
      await _writeIndex(metas);
    } catch (_) {}
    if (id == _sessionId) newSession();
  }

  String _deriveTitle() {
    for (final it in transcript) {
      if (it.kind != CoachItemKind.user) continue;
      final t = (it.text ?? '').trim();
      if (t.isEmpty) continue;
      return t.length > 40 ? '${t.substring(0, 40)}…' : t;
    }
    return 'New chat';
  }

  String _preview() {
    for (final it in transcript.reversed) {
      final t = it.text?.trim();
      if (t != null && t.isNotEmpty) return t.length > 80 ? '${t.substring(0, 80)}…' : t;
    }
    return '';
  }

  /// True when [base]'s host is anthropic.com or one of its subdomains. A
  /// domain-boundary check, not endsWith('anthropic.com'), so a lookalike
  /// host (evil-anthropic.com) never receives the key in Anthropic headers.
  static bool _isAnthropicHost(String base) {
    final host = (Uri.tryParse(base)?.host ?? '').toLowerCase();
    return host == 'anthropic.com' || host.endsWith('.anthropic.com');
  }

  /// A key and a chat only go over https, or over http to a host on this
  /// network. Checked before every request, not just on save: the model list
  /// is fetched for an address that is not saved yet.
  static void _requireSecureEndpoint(String base) {
    if (isSecureCoachEndpoint(base)) return;
    throw CoachException(
      'This server address uses http:// on the internet, which would send your '
      'key and conversation unprotected. Use https://, or an address on your '
      'own network.',
    );
  }

  /// Live model list from the provider's /models endpoint (OpenAI-compatible).
  /// Static so Settings can probe an as-yet-unsaved base URL + key. [api] is
  /// the API chosen in Settings: [CoachApi.messages] lists with Anthropic's
  /// headers and pagination on any host, as the chat itself is sent.
  static Future<List<String>> fetchModels(
    String apiBase,
    String apiKey, {
    CoachApi? api,
    http.Client? client,
  }) async {
    var b = apiBase.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    _requireSecureEndpoint(b);
    // Anthropic's native Models API authenticates with x-api-key +
    // anthropic-version (a bearer token is rejected) and paginates with
    // has_more/last_id, but its response shape (data[].id) matches OpenAI's.
    final isGemini = api == CoachApi.gemini ||
        (api == null &&
            CoachGemini.isGeminiHost(b) &&
            !CoachGemini.isOpenAiCompatPath(b));
    final isAnthropic =
        !isGemini && (api == CoachApi.messages || _isAnthropicHost(b));
    final c = client ?? http.Client();
    final ids = <String>[];
    final seen = <String>{};
    const totalBudget = Duration(seconds: 20);
    final deadline = DateTime.now().add(totalBudget);
    String? after;
    try {
    do {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException('Models request timed out.', totalBudget);
      }
      final uri = Uri.parse(isGemini
          ? '$b/models?pageSize=1000${after == null ? '' : '&pageToken=${Uri.encodeQueryComponent(after)}'}'
          : isAnthropic
              ? '$b/models?limit=1000${after == null ? '' : '&after_id=$after'}'
              : '$b/models');
      // dart:io drops Authorization on a cross-origin redirect but forwards
      // custom headers, so x-api-key / x-goog-api-key would follow a redirect
      // to another host. Don't follow one: a 3xx fails like any other non-200.
      final req = http.Request('GET', uri)
        ..followRedirects = !isAnthropic && !isGemini
        ..headers.addAll(isGemini
            ? {'x-goog-api-key': apiKey}
            : isAnthropic
                ? {'x-api-key': apiKey, 'anthropic-version': CoachMessages.kApiVersion}
                : {'Authorization': 'Bearer $apiKey'});
      // One shared budget for the whole paginated listing: headers and body together.
      final resp = await c
          .send(req)
          .then(http.Response.fromStream)
          .timeout(remaining);
      if (resp.statusCode != 200) {
        throw CoachException('Models request failed (${resp.statusCode}): ${_short(resp.body)}');
      }
      final j = jsonDecode(resp.body);
      if (isGemini) {
        final models = (j['models'] as List?) ?? const [];
        for (final entry in models) {
          if (entry is! Map) continue;
          final methods = entry['supportedGenerationMethods'];
          if (methods is List && !methods.contains('generateContent')) {
            continue;
          }
          final rawName = entry['name']?.toString() ?? '';
          final name = CoachGemini.normalizeModelName(rawName);
          if (name.isNotEmpty) ids.add(name);
        }
        after = j['nextPageToken']?.toString();
      } else {
        final data = (j['data'] as List?) ?? const [];
        ids.addAll(data
            .map((e) => (e as Map)['id']?.toString() ?? '')
            .where((s) => s.isNotEmpty));
        after = (isAnthropic && j['has_more'] == true) ? j['last_id']?.toString() : null;
      }
      // A cursor that doesn't move (or a runaway listing) would page forever:
      // stop on a repeat, or after 50 pages.
      if (after != null && (after.isEmpty || !seen.add(after) || seen.length >= 50)) {
        after = null;
      }
    } while (after != null);
    } finally {
      if (client == null) c.close();
    }
    ids.sort();
    return ids;
  }

  static String _short(String s) => s.length > 200 ? s.substring(0, 200) : s;

  // LOCAL day label — the coach's SQL views (v_daily/v_metric/…) are keyed by
  // the device-local dates the derivation engine files days under, so "today"
  // must be local too (a UTC date here pointed the model one day back until
  // ~05:30 for a UTC+5:30 user).
  static String _today() => todayLabel();

  /// Run one user turn. Emits items via [onItem]; reports the current tool via
  /// [onStatus]; asks the user to confirm writes via [confirm] (returns true to
  /// proceed). Returns when the model produces its final answer (or hits the cap).
  Future<void> send(
    String userText, {
    required void Function(CoachItem) onItem,
    required void Function(String?) onStatus,
    required Future<bool> Function(ActionRequest) confirm,
  }) async {
    _sending++;
    try {
      await _send(userText, onItem: onItem, onStatus: onStatus, confirm: confirm);
    } finally {
      _sending--;
      if (_sending == 0 && _disposeRequested) dispose();
    }
  }

  bool _screenClosed = false;

  Future<void> _send(
    String userText, {
    required void Function(CoachItem) onItem,
    required void Function(String?) onStatus,
    required Future<bool> Function(ActionRequest) confirm,
  }) async {
    void emit(CoachItem it) { transcript.add(it); onItem(it); }
    emit(CoachItem.user(userText));
    _history.add({'role': 'user', 'content': userText});
    // Saved now so a screen reopened mid-reply still shows the question. Not
    // awaited: the request does not wait on the disk.
    unawaited(persist(trim: false));

    _screenClosed = false;
    const maxIters = 10;
    for (var i = 0; i < maxIters; i++) {
      // the confirm screen is gone: stop instead of letting the model retry
      if (_screenClosed) {
        onStatus(null);
        return;
      }
      onStatus('Thinking…');
      _trimHistory();
      final messages = <Map<String, dynamic>>[
        {'role': 'system', 'content': _systemPrompt()},
        ..._history,
      ];

      final reply = await _chat(messages);
      final toolCalls = (reply['tool_calls'] as List?) ?? const [];
      final content = (reply['content'] as String?)?.trim();
      final responseState = <String, dynamic>{
        if (reply['_responses_output'] is List)
          '_responses_output': reply['_responses_output'],
        if (reply['_responses_model'] is String)
          '_responses_model': reply['_responses_model'],
        if (reply['_responses_api_base'] is String)
          '_responses_api_base': reply['_responses_api_base'],
        if (reply['_gemini_parts'] is List)
          '_gemini_parts': reply['_gemini_parts'],
        if (reply['_gemini_model'] is String)
          '_gemini_model': reply['_gemini_model'],
        if (reply['_gemini_api_base'] is String)
          '_gemini_api_base': reply['_gemini_api_base'],
        if (reply['_gemini_synthetic_call_ids'] is List)
          '_gemini_synthetic_call_ids': reply['_gemini_synthetic_call_ids'],
      };

      if (toolCalls.isEmpty) {
        if (content != null && content.isNotEmpty) _emitAssistantText(content, emit);
        _history.add({'role': 'assistant', 'content': content ?? '', ...responseState});
        onStatus(null);
        return;
      }

      // Assistant turn that requested tools (echo any interim text).
      if (content != null && content.isNotEmpty) _emitAssistantText(content, emit);
      _history.add({'role': 'assistant', 'content': content ?? '', 'tool_calls': toolCalls, ...responseState});

      for (final tcRaw in toolCalls) {
        final tc = tcRaw as Map;
        final id = tc['id']?.toString() ?? '';
        final fn = (tc['function'] as Map?) ?? const {};
        final name = fn['name']?.toString() ?? '';
        Map<String, dynamic> args = {};
        var argsParsed = false;
        try {
          final a = fn['arguments'];
          if (a is Map) {
            args = a.cast<String, dynamic>();
            argsParsed = true;
          } else if (a is String && a.isNotEmpty) {
            final decoded = jsonDecode(a);
            if (decoded is Map) {
              args = decoded.cast<String, dynamic>();
              argsParsed = true;
            }
          }
        } catch (_) {
          argsParsed = false;
        }
        // No arguments at all is a valid call for a read tool that asks for none.
        if (!argsParsed && kNoArgumentReadTools.contains(name)) {
          final raw = fn['arguments'];
          if (raw == null || (raw is String && raw.trim().isEmpty)) {
            argsParsed = true;
          }
        }
        // Only an OBJECT is a valid argument map. Empty/missing strings,
        // arrays and numbers are normal failures from OpenAI-compatible
        // providers. Running the tool with `{}` built the confirmation from
        // fabricated defaults (and on confirm wrote them: `log_period` logged
        // today, `start_workout` started `other`). Tell the model instead, so
        // it can re-issue a complete call.
        if (!argsParsed) {
          _history.add({
            'role': 'tool',
            'tool_call_id': id,
            'name': name,
            'content': 'Error: the "$name" arguments were not a complete JSON '
                'object, so the tool was NOT run and nothing was written. '
                'Call it again with valid JSON arguments.',
          });
          continue;
        }

        onStatus(_statusFor(name, args));
        final result = await _runTool(name, args, onItem: emit, confirm: confirm);
        _history.add({
          'role': 'tool',
          'tool_call_id': id,
          'name': name,
          'content': _clipToolResult(result, name),
        });
      }
    }
    emit(CoachItem.assistant('I dug through several steps but couldn’t wrap that up — try narrowing the question.'));
    onStatus(null);
  }

  // Some providers (esp. ones with shaky tool-calling) sometimes answer with a
  // fenced JSON code block instead of actually calling plot_chart/render — that
  // renders as an unexplained grey code block in the UI (GptMarkdown's default
  // code-field styling), not a chart. Detect a chart/render JSON payload inside
  // any fence and draw it as a real figure instead; leave real code fences (rare,
  // the coach is told never to write code) or non-figure JSON untouched.
  static void _emitAssistantText(String content, void Function(CoachItem) emit) {
    final fence = RegExp(r'```[a-zA-Z0-9_-]*\n([\s\S]*?)```');
    final figures = <CoachItem>[];
    final cleaned = content.replaceAllMapped(fence, (m) {
      try {
        final decoded = jsonDecode((m.group(1) ?? '').trim());
        if (decoded is Map && decoded['type'] != null) {
          final j = decoded.cast<String, dynamic>();
          final type = j['type'].toString().toLowerCase();
          if ((type == 'bar' || type == 'line' || type == 'area') && j['series'] != null) {
            final spec = ChartSpec.tryParse(j);
            if (spec != null) {
              figures.add(CoachItem.chart(spec));
              return '';
            }
          }
          if (_renderTypes.contains(type)) {
            figures.add(CoachItem.render(j));
            return '';
          }
        }
      } catch (_) {
        // not JSON / not a figure — leave the fence as-is.
      }
      return m.group(0) ?? '';
    }).trim();
    if (cleaned.isNotEmpty) emit(CoachItem.assistant(cleaned));
    for (final f in figures) {
      emit(f);
    }
  }

  // ── provider call ────────────────────────────────────────────────────────────
  Future<Map<String, dynamic>> _chat(List<Map<String, dynamic>> messages) =>
      postChat(config, {
        'model': config.model,
        'messages': messages,
        'tools': _toolDefs,
        'tool_choice': 'auto',
        'temperature': 0.3,
      }, client: _http, appleToday: _todayReadiness, languageCode: languageCode);

  /// True when [model] names a Claude version that rejects OpenAI sampling
  /// params (temperature/top_p/top_k) with a 400: Opus >= 4.7, Sonnet and
  /// Haiku >= 5, and the Fable/Mythos family. Claude is served under many
  /// provider namings — bare "claude-…", OpenRouter "anthropic/claude-…",
  /// Bedrock-style "anthropic.claude-…-v1:0" — with "-" or "." version
  /// separators, so match the id anywhere and parse family + version instead
  /// of keying off a prefix. Older Claude models still accept sampling and are
  /// deliberately excluded, as is every non-Claude model. Public for tests.
  static bool claudeRejectsSampling(String model) {
    final m = model.toLowerCase();
    final i = m.indexOf('claude');
    if (i < 0) return false;
    final id = m.substring(i);
    if (id.startsWith('claude-fable') || id.startsWith('claude-mythos')) {
      return true;
    }
    // Minor is capped at 2 digits with no digit following, so a date suffix
    // (claude-opus-4-20250514) never parses as a minor version.
    final v =
        RegExp(r'^claude-(opus|sonnet|haiku)[-.](\d+)(?:[-.](\d{1,2})(?!\d))?')
            .firstMatch(id);
    // Legacy version-first ids (claude-3-5-sonnet-…) all accept sampling.
    if (v == null) return false;
    final major = int.parse(v.group(2)!);
    final minor = int.tryParse(v.group(3) ?? '') ?? 0;
    if (v.group(1) == 'opus') {
      return major > 4 || (major == 4 && minor >= 7);
    }
    return major >= 5; // sonnet, haiku
  }

  /// THE one provider POST. Every LLM call in the app
  /// (the coach tool loop, the daily briefings, the journal chat) goes through
  /// here so there is exactly ONE provider client + error contract. Returns the
  /// normalized assistant message. The configured API selects the wire format;
  /// model identifiers are passed through unchanged. Throws [CoachException].
  static Future<Map<String, dynamic>> postChat(
    CoachConfig config,
    Map<String, dynamic> body, {
    http.Client? client,
    Future<({String day, num? readiness, bool pending})?> Function()? appleToday,
    String? languageCode,
  }) async {
    // Apple's on-device model: no HTTP, nothing leaves the phone.
    if (config.usesApple) {
      try {
        return await AppleOnDevice.reply(body,
            today: appleToday, languageCode: languageCode);
      } on StateError catch (e) {
        throw CoachException(e.message);
      }
    }
    final c = client ?? http.Client();
    final model = body['model'] as String? ?? '';
    final api = config.api;
    final apiBase = config.apiBase;
    _requireSecureEndpoint(apiBase);
    final chatgpt = config.usesChatGpt;
    // Replayed reasoning is tied to who paid for it, so a ChatGPT-plan turn
    // never replays an API-key turn's output on the same base, or another
    // account's, or vice versa.
    final replayBase = chatgpt
        ? '$apiBase#chatgpt:${config.chatgpt.session?.sub ?? ''}'
        : apiBase;
    try {
      body = switch (api) {
        CoachApi.responses => CoachResponses.request(body, apiBase: replayBase),
        CoachApi.chatCompletions => CoachChatCompletions.request(body),
        CoachApi.messages => CoachMessages.request(body),
        CoachApi.gemini => CoachGemini.request(body, apiBase: apiBase),
      };
      if (chatgpt) body = chatGptRequest(body);
      // Recent Claude models reject sampling params with a 400, on Anthropic's
      // own endpoint and through any pass-through provider alike. Strip them for
      // exactly those model versions; older Claude models and every other
      // provider keep their sampling params untouched.
      if (claudeRejectsSampling(body['model'] as String? ?? '')) {
        body = {...body}
          ..remove('temperature')
          ..remove('top_p')
          ..remove('top_k');
      }
      // FAIL-CLOSED size ceiling. Nothing leaves the device until this passes —
      // the request is never truncated and silently sent, it is refused, so a
      // runaway tool loop cannot ship the health database to a third party.
      final payload = jsonEncode(body);
      final payloadBytes = utf8.encode(payload).length;
      if (payloadBytes > kMaxRequestBytes) {
        throw CoachException(
          'That question pulled in too much data '
          '(${payloadBytes ~/ 1024} KB; the limit is '
          '${kMaxRequestBytes ~/ 1024} KB), so nothing was sent. Try a shorter '
          'time range, or start a new chat.',
        );
      }
      final bearer = chatgpt
          ? await config.chatgpt.accessToken()
          : (config.hasKey ? config.apiKey : null);
      // http.post follows a 303 as a GET to wherever it points, and dart:io
      // forwards custom headers across origins (it strips only
      // Authorization), so x-api-key must not ride a redirect: a 3xx fails
      // like any other non-200.
      final uri = api == CoachApi.gemini
          ? CoachGemini.generateContentUri(apiBase, model)
          : Uri.parse('$apiBase/${api.endpoint}');
      final req = http.Request('POST', uri)
        ..followRedirects = api != CoachApi.messages && api != CoachApi.gemini
        ..headers.addAll({
          // The Messages API authenticates with x-api-key, Gemini with
          // x-goog-api-key, and a bearer token is read differently there, so
          // send exactly one.
          if (bearer != null && api == CoachApi.gemini)
            'x-goog-api-key': bearer
          else if (bearer != null && api == CoachApi.messages)
            'x-api-key': bearer
          else if (bearer != null)
            'Authorization': 'Bearer $bearer',
          if (api == CoachApi.messages)
            'anthropic-version': CoachMessages.kApiVersion,
          'content-type': 'application/json',
        })
        ..body = payload;
      final resp = await c
          .send(req)
          .then(http.Response.fromStream)
          .timeout(config.requestTimeout);
      if (resp.statusCode != 200) {
        throw CoachException(chatgpt
            ? chatGptHttpError(resp.statusCode, utf8.decode(resp.bodyBytes))
            : 'Provider error (${resp.statusCode}): ${_briefErr(resp.body)}');
      }
      final Object? j;
      try {
        // The plan route only streams; the buffered body is its SSE events.
        j = chatgpt
            ? chatGptCompletedResponse(utf8.decode(resp.bodyBytes))
            : jsonDecode(utf8.decode(resp.bodyBytes));
      } on ChatGptException {
        rethrow;
      } catch (_) {
        throw CoachException(
          'Provider returned a non-JSON response. Check the API base URL — '
          'it must point at a compatible API base.',
        );
      }
      if (j is! Map) throw CoachException('Unexpected response from provider.');
      return switch (api) {
        CoachApi.responses => CoachResponses.reply(
            j.cast<String, dynamic>(), model, apiBase: replayBase),
        CoachApi.chatCompletions => CoachChatCompletions.reply(
            j.cast<String, dynamic>()),
        CoachApi.messages => CoachMessages.reply(j.cast<String, dynamic>()),
        CoachApi.gemini => CoachGemini.reply(
            j.cast<String, dynamic>(), model, apiBase: apiBase),
      };
    } on FormatException catch (e) {
      throw CoachException(e.message);
    } on ChatGptException catch (e) {
      throw CoachException(e.message);
    } finally {
      if (client == null) c.close();
    }
  }

  /// One-shot multi-turn text completion (no tools). Reuses [postChat] — the
  /// briefing + journal engines call this instead of owning an HTTP client.
  static Future<String> chatOnce({
    required CoachConfig config,
    required List<Map<String, dynamic>> messages,
    double temperature = 0.4,
  }) async {
    final msg = await postChat(config, {
      'model': config.model,
      'messages': messages,
      'temperature': temperature,
    });
    return ((msg['content'] as String?) ?? '').trim();
  }

  /// One-shot "system + user → text" completion. The simplest reuse surface.
  static Future<String> completeText({
    required CoachConfig config,
    required String system,
    required String user,
    double temperature = 0.4,
  }) =>
      chatOnce(config: config, temperature: temperature, messages: [
        {'role': 'system', 'content': system},
        {'role': 'user', 'content': user},
      ]);

  static String _briefErr(String body) {
    try {
      final j = jsonDecode(body);
      return (j['error']?['message'] ?? body).toString();
    } catch (_) {
      return body.length > 300 ? body.substring(0, 300) : body;
    }
  }

  @visibleForTesting
  Future<String> debugRunTool(String name, Map<String, dynamic> args,
          {void Function(CoachItem)? onItem}) =>
      _runTool(name, args, onItem: onItem ?? (_) {}, confirm: (_) async => false);

  /// Today's readiness under the headline rule, for run_sql's views: the
  /// final number or nothing. If today can't be read, today's readiness is
  /// masked rather than left as whatever a mid-sync derive stored.
  Future<({String day, num? readiness, bool pending})?> _todayReadiness() async {
    try {
      final h = todayHeadlineOf(await api.getToday());
      final fin = h['recovery_state'] == 'final';
      return (
        day: '${h['day'] ?? todayLabel()}',
        readiness: fin ? h['recovery'] as num? : null,
        pending: !fin,
      );
    } catch (_) {
      return (day: todayLabel(), readiness: null, pending: true);
    }
  }

  // ── tool execution ───────────────────────────────────────────────────────────
  Future<String> _runTool(
    String name,
    Map<String, dynamic> args, {
    required void Function(CoachItem) onItem,
    required Future<bool> Function(ActionRequest) confirm,
  }) async {
    try {
      switch (name) {
        // data — one read-only SQL tool over the derived views
        case 'run_sql':
          return await CoachDb.runCoachSql('${args['sql'] ?? ''}',
              today: await _todayReadiness());

        // data — the two stores that are NOT in the SQL views. Widening
        // `coach_db`'s allow-list to reach them would trade a structural btree
        // gate for a text-level one; a typed read tool costs nothing.
        case 'get_today':
          final today = await api.getToday();
          final h = todayHeadlineOf(today);
          // Settings › Vitals only: the prompt rule asks the model not to say
          // a score; this one it is never handed. The vitals that replace
          // the scores ride here (v_daily's today row waits for the night).
          if (VitalsOnlyMode.instance.on) {
            h.removeWhere((k, _) => isScoreKey(k));
            final st = today['status'];
            if (!(st is Map && st['showing_prior_overnight'] == true)) {
              final daily = today['daily'] is Map ? today['daily'] as Map : const {};
              final rhr = Metric.parse(daily['resting_hr']);
              final rhrP = Metric.parse(daily['resting_hr_provisional']);
              final hrv = today['hrv'] is Map ? (today['hrv'] as Map)['rmssd'] : null;
              final hrvP = today['hrv_provisional'] is Map
                  ? (today['hrv_provisional'] as Map)['rmssd']
                  : null;
              h['resting_hr'] = !rhr.isEmpty ? rhr.value : (rhrP.isEmpty ? null : rhrP.value);
              h['hrv_rmssd_ms'] = hrv ?? hrvP;
              // A value off the night still settling says so: it may move.
              if (rhr.isEmpty && !rhrP.isEmpty) h['resting_hr_provisional'] = true;
              if (hrv == null && hrvP != null) h['hrv_provisional'] = true;
            }
          }
          return jsonEncode(h);
        case 'get_nutrition':
          return await CoachActions.nutritionDay(
              await LocalDb.instance, args['date']);
        case 'get_medications':
          return await CoachActions.medications(await LocalDb.instance);
        // context — opt-in, from Connections; each says so when off.
        case 'get_weather':
          return await weatherForCoach(
              pastDays: CoachActions.num_(args['past_days'])?.round() ?? 7);
        case 'get_calendar':
          return await calendarForCoach(
              daysAhead: CoachActions.num_(args['days_ahead'])?.round() ?? 2);
        // data — one saved ECG reading, by id. Bound query + bounded payload;
        // the packet tables stay unreachable through run_sql.
        case 'get_ecg_reading':
          return await CoachActions.ecgReading(
              await LocalDb.instance, args['reading_id']);

        // plot — legacy bar/line/area figure
        case 'plot_chart':
          final spec = ChartSpec.tryParse(args);
          if (spec == null) return 'Could not parse figure; check the schema.';
          onItem(CoachItem.chart(spec));
          return 'Chart rendered for the user.';

        // render — rich typed widget spec ({type, title?, ...payload})
        case 'render':
          if (args['type'] == null) return 'render needs a "type" field.';
          if (!_renderTypes.contains('${args['type']}'.toLowerCase())) {
            return 'The app cannot draw a "${args['type']}" figure. Use one of: '
                '${_renderTypes.join(', ')}.';
          }
          onItem(CoachItem.render(Map<String, dynamic>.from(args)));
          return 'Rendered "${args['type']}" for the user.';

        // actions (confirmed)
        case 'log_journal':
          final journalDate =
              CoachActions.day(args['date'], rolloverMin: Prefs.logDayRollover);
          return await _action(confirm, ActionRequest(
            tool: name, title: 'Log journal',
            summary: 'Add journal for $journalDate: tags ${args['tags'] ?? []}, note "${args['note'] ?? ''}".',
            args: args,
          ), () async {
            // postJournal replaces the day's whole row, so the stored day is
            // read and merged first — otherwise "log that I had coffee" wipes
            // every tag and note already logged for that day.
            Map<String, dynamic>? row;
            for (final e in await api.getJournal(range: 'all')) {
              if (e['date'] == journalDate) row = e;
            }
            final merged = mergeJournalEntry(
              existingTags: ((row?['tags'] as List?) ?? const [])
                  .map((e) => '$e')
                  .toList(),
              existingNote: (row?['note'] as String?) ?? '',
              newTags: ((args['tags'] as List?) ?? const [])
                  .map((e) => '$e')
                  .toList(),
              newNote: '${args['note'] ?? ''}',
            );
            await api.postJournal(journalDate, merged.tags, merged.note);
            BriefingStore.markJournalDone(journalDate);
            return 'Journal saved.';
          });
        case 'log_period':
          final periodDate = CoachActions.day(args['date']);
          return await _action(confirm, ActionRequest(
            tool: name, title: 'Log period',
            summary: 'Log a period start on $periodDate.', args: args,
          ), () async => await api.logPeriod(periodDate)
              ? 'Period logged.'
              : 'Not logged: that day cannot be the start of a new period.');
        case 'start_workout':
          return await _action(confirm, ActionRequest(
            tool: name, title: 'Start workout',
            summary: 'Start a ${args['type'] ?? 'workout'} session now.', args: args,
          ), () async {
            final start = startLiveWorkout;
            if (start == null) return 'A workout cannot be started from here.';
            final r = start('${args['type'] ?? 'other'}');
            return r.started
                ? _enc({'workout_id': r.id})
                : 'A workout is already running (workout_id ${r.id}); '
                    'nothing was started.';
          });
        case 'end_workout':
          final workoutId = args['workout_id'];
          if (workoutId is! String || workoutId.trim().isEmpty) {
            return 'end_workout needs the workout_id that start_workout returned.';
          }
          return await _action(confirm, ActionRequest(
            tool: name, title: 'End workout',
            summary: 'End the active workout.', args: args,
          ), () async {
            final live = await stopLiveWorkout?.call(workoutId);
            if (live != null) return _enc(live);
            final r = await api.endWorkout(workoutId);
            if (r['ended'] == false) {
              return 'No workout with id $workoutId; nothing was ended.';
            }
            return _enc(r);
          });
        case 'log_food':
          // Resolved now: approving after midnight writes the day shown.
          final food = {...args, 'date': CoachActions.day(args['date'])};
          return await _action(confirm, ActionRequest(
            tool: name, title: 'Log food',
            summary: 'Add "${args['label']}"${writtenExtras(name, food)} '
                'to ${args['meal']} on '
                '${food['date']}'
                '${args['kcal'] == null ? '' : ' (${args['kcal']} kcal)'}.',
            args: food,
          ), () async => CoachActions.logFood(await LocalDb.instance, food));
        case 'log_journal_fields':
          // Resolved before the confirmation: approving after a rollover
          // boundary must write the day the user was shown.
          final fieldsDay =
              CoachActions.journalFieldsDay(args, Prefs.logDayRollover);
          final intakeDay = CoachActions.day(args['date']);
          final (rest, intake) = _splitFields(args['fields']);
          final split = fieldsDay != intakeDay && rest.isNotEmpty && intake.isNotEmpty;
          // Intake-only calls are written to the calendar day, so show it.
          final shownDay = rest.isEmpty ? intakeDay : fieldsDay;
          final clean = {...args}..remove('intake_date');
          return await _action(confirm, ActionRequest(
            tool: name, title: 'Log how the day went',
            summary: split
                ? 'Record ${_fieldSummary(rest)} for $fieldsDay, '
                    '${_fieldSummary(intake)} for $intakeDay.'
                : 'Record ${_fieldSummary(args['fields'])} for $shownDay.',
            args: {
              ...clean,
              'date': shownDay,
              if (split) 'intake_date': intakeDay,
            },
          ), () async => CoachActions.logJournalFields(
              api, {...args, 'date': fieldsDay, 'intake_date': intakeDay},
              rolloverMin: Prefs.logDayRollover));
        case 'add_completed_workout':
          return await _action(confirm, ActionRequest(
            tool: name, title: 'Log a workout',
            summary: 'Save a ${args['duration_min']}-minute '
                '${args['type'] ?? 'workout'} starting '
                '${args['start_time']} on ${args['date'] ?? 'today'}.',
            args: args,
          ), () async => CoachActions.addCompletedWorkout(api, args));
        case 'add_medication':
          // Re-adding a med keeps its stored dose, so show that one.
          final old = await CoachActions.existingMed(
              await LocalDb.instance, CoachActions.str(args['name']));
          final med = {
            ...args,
            if (CoachActions.str(args['dose_value']).isEmpty &&
                old?.doseValue != null)
              'dose_value': old!.doseValue! % 1 == 0
                  ? old.doseValue!.toInt()
                  : old.doseValue,
            if (CoachActions.str(args['dose_unit']).isEmpty &&
                (old?.doseUnit ?? '').isNotEmpty)
              'dose_unit': old!.doseUnit,
          };
          return await _action(confirm, ActionRequest(
            tool: name, title: 'Add a medication',
            summary: 'Schedule ${args['name']}${writtenExtras(name, med)} '
                'at ${args['time']}, '
                '${_daysSummary(args['weekdays'])}. '
                'This app does not check interactions.',
            args: med,
          ), () async => CoachActions.addMedication(await LocalDb.instance, med));
        case 'mark_medication':
          final dose =
              await CoachActions.doseSlot(await LocalDb.instance, args);
          final shown = {
            ...args,
            'date': dose.date,
            'time': CoachActions.clock(dose.slot),
          };
          return await _action(confirm, ActionRequest(
            tool: name, title: 'Mark a dose',
            summary: 'Record ${args['name']}${writtenExtras(name, shown)} on '
                '${dose.date} as ${args['state']}.',
            args: shown,
          ), () async =>
              CoachActions.markMedication(await LocalDb.instance, shown));
        case 'add_calendar_event':
          // a Z/offset stamp parses to UTC; show the local time it is written at
          final start = DateTime.tryParse('${args['start'] ?? ''}')?.toLocal();
          final end = DateTime.tryParse('${args['end'] ?? ''}')?.toLocal();
          if (start == null || end == null) {
            return 'Error: start and end must be ISO local date-times. Nothing was added.';
          }
          final note = CoachActions.str(args['note']);
          return await _action(confirm, ActionRequest(
            tool: name, title: 'Add to calendar',
            summary: 'Add "${args['title']}" on ${start.toString().substring(0, 16)} '
                'until ${end.toString().substring(0, 16)}.'
                '${note.isEmpty ? '' : ' Note: "$note".'}',
            args: args,
          ), () => addCalendarEvent(
              title: '${args['title'] ?? 'Recovery'}',
              start: start, end: end,
              note: note.isEmpty ? null : note));
        case 'set_step_goal':
          return await _action(confirm, ActionRequest(
            tool: name, title: 'Set step goal',
            summary: 'Set your daily step goal to ${args['goal']}.', args: args,
          ), () async {
            // A provider that sends "9000" as a string is not an edge case.
            final goal = CoachActions.num_(args['goal']);
            if (goal == null) throw CoachActionError('A step goal must be a number.');
            await api.setStepGoal(goal.round());
            return 'Step goal updated.';
          });

        default:
          return 'Unknown tool: $name';
      }
    } on CoachScreenClosed {
      _screenClosed = true;
      return 'Not done: the screen was closed before the user could confirm. Nothing was changed.';
    } catch (e) {
      return 'Tool $name failed: ${e is RepositoryException ? e.body : e}';
    }
  }

  Future<String> _action(
    Future<bool> Function(ActionRequest) confirm,
    ActionRequest req,
    Future<String> Function() run,
  ) async {
    final ok = await confirm(req);
    if (!ok) return 'User declined the action. Do not retry it.';
    return await run();
  }

  String _enc(Object? data) {
    final s = jsonEncode(data);
    return s.length > 16000 ? '${s.substring(0, 16000)}…(truncated)' : s;
  }

  /// "500 ml of water and mood 4" — the confirmation has to say what it writes,
  /// not "3 fields".
  static String _fieldSummary(Object? fields) {
    if (fields is! Map || fields.isEmpty) return 'nothing';
    return fields.entries
        .map((e) => '${e.key.toString().replaceAll('_', ' ')} ${e.value}')
        .join(', ');
  }

  /// (non-intake, intake) halves of a fields map, keys trimmed the way the
  /// writer reads them.
  static (Map, Map) _splitFields(Object? fields) {
    final rest = {}, intake = {};
    if (fields is Map) {
      for (final e in fields.entries) {
        final k = CoachActions.str(e.key);
        (CoachActions.intakeFields.contains(k) ? intake : rest)[k] = e.value;
      }
    }
    return (rest, intake);
  }

  /// The values a write stores that its confirmation sentence has no slot
  /// for, as " (…)" to follow the name. Empty when there are none.
  static String writtenExtras(
    String tool,
    Map<String, dynamic> args, {
    String Function(String key)? label,
  }) {
    String v(String k) => CoachActions.str(args[k]);
    final tr = label ?? (String k) => k;
    // 'sat_fat_g' reads "sat fat 3 g".
    String pair(String k) {
      final unit = RegExp(r'_(g|mg)$').firstMatch(k);
      final word = (unit == null ? k : k.substring(0, unit.start))
          .replaceAll('_', ' ');
      return '${tr(word)} ${v(k)}${unit == null ? '' : ' ${unit[1]}'}';
    }

    final parts = <String>[
      if (tool == 'mark_medication') v('time'),
      if (tool == 'add_medication') ...[
        '${v('dose_value')} ${v('dose_unit')}'.trim(),
        if (v('kind').isNotEmpty) tr(v('kind')),
      ],
      if (tool == 'log_food') ...[
        if (v('quantity').isNotEmpty) '${v('quantity')} ${v('unit')}'.trim(),
        for (final k in const [
          'time', 'protein_g', 'carbs_g', 'fat_g', 'fibre_g', 'sugar_g',
          'sat_fat_g', 'sodium_mg', 'iron_mg', 'calcium_mg', 'note', //
        ])
          if (v(k).isNotEmpty) pair(k),
      ],
    ]..removeWhere((p) => p.isEmpty);
    return parts.isEmpty ? '' : ' (${parts.join(', ')})';
  }

  static String _daysSummary(Object? weekdays) {
    const names = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final days =
        CoachActions.medicationWeekdays(weekdays is List ? weekdays : null);
    if (days.length == 7) return 'every day';
    return days.map((d) => names[d - 1]).join(', ');
  }

  String _statusFor(String name, Map<String, dynamic> args) {
    switch (name) {
      case 'run_sql': return 'Querying your data…';
      case 'get_today': return 'Reading today…';
      case 'get_nutrition': return 'Reading your food log…';
      case 'get_medications': return 'Reading your medications…';
      case 'get_weather': return 'Checking the weather…';
      case 'get_calendar': return 'Reading your calendar…';
      case 'plot_chart': return 'Plotting…';
      case 'render': return 'Rendering ${args['type'] ?? 'figure'}…';
      default: return 'Working…';
    }
  }

  void dispose() => _http.close();

  /// What the screen should call instead of [dispose] directly. Closing
  /// [_http] while [send] is mid-flight aborts that request; deferring the
  /// close until [send]'s own `finally` sees it land is what lets a user
  /// navigate away from the coach screen without losing an in-progress
  /// answer.
  void requestDispose() {
    if (_sending > 0) {
      _disposeRequested = true;
    } else {
      dispose();
    }
  }

  // ── tool schema (OpenAI format) ───────────────────────────────────────────────
  static Map<String, dynamic> _fn(String name, String desc, Map<String, dynamic> props, [List<String> required = const []]) => {
        'type': 'function',
        'function': {
          'name': name,
          'description': desc,
          'parameters': {'type': 'object', 'properties': props, 'required': required},
        },
      };

  static final List<Map<String, dynamic>> _toolDefs = [
    _fn('run_sql',
        'Read your health data by running ONE read-only SQLite SELECT over the '
        'derived views. Views & columns: '
        'v_metric(date,key,value); '
        'v_daily(date,resting_hr,hrv,sdnn,readiness,strain,resp_rate,stress,'
        'sleep_efficiency,sleep_min,deep_min,rem_min,light_min,nap_min,steps,'
        // `odi_per_hour` is NOT listed: the view still has the column but the
        // pipeline stopped writing the key when band SpO2 was dropped, so it
        // is always NULL. Advertising a column that can never hold a
        // value makes the model query it, get nothing, and reason about the
        // hole. A column that can never have data is a lie to the model.
        'active_calories,total_calories,skin_temp_z,lf_hf,hrv_cv,dip_pct,'
        'worn_min,hrr_bpm,brv_cv,irregular_flag); '
        'v_series(date,series,t,v) — series ∈ hr_curve,strain_curve,hrv_timeline,'
        'hrv_day,resp_day,skin_temp_day,zone_timeline,activity_curve; ALWAYS filter '
        'WHERE date=\'YYYY-MM-DD\' AND series=\'…\'; '
        'v_hypnogram(date,start_ts,end_ts,stage); '
        'v_sessions(id,start_ts,end_ts,date,type,status,calories,strain,max_hr,'
        'duration_min,steps,hrr_bpm,source,zone_min_json) — date is the LOCAL '
        'calendar day; filter "today\'s workout" by date, never by converting '
        'start_ts/end_ts yourself; '
        'v_baselines(key,value,mean,z,delta,ratio,n,updated_at); '
        'v_insights(id,kind,title,body,date,created_at,read); '
        'v_ecg_readings(id,start_ts,end_ts,date,wrist,status,category,'
        'result_code,avg_hr,quality,unreadable_mask,interruptions,duration_s,'
        'sample_count,sample_rate_hz,sample_unit,min_uv,max_uv,rms_uv,'
        'missing_segments) — WHOOP MG ECG readings, SUMMARY only (the '
        'category is the band\'s own result); the waveform is in '
        'get_ecg_reading. '
        'Read-only, derived only — no other tables. Dates are \'YYYY-MM-DD\'; '
        'timestamps are epoch seconds. Prefer aggregates (AVG/MIN/MAX/COUNT) over '
        'SELECT *. Results are capped at 200 rows.',
        {'sql': {'type': 'string', 'description': 'a single SELECT statement'}},
        ['sql']),
    _fn('plot_chart', 'Render a simple chart from data you fetched (bar/line/area). Build the figure yourself.', {
      'type': {'type': 'string', 'enum': ['bar', 'line', 'area']},
      'title': {'type': 'string'},
      'x_labels': {'type': 'array', 'items': {'type': 'string'}},
      'series': {'type': 'array', 'items': {'type': 'object', 'properties': {
        'name': {'type': 'string'},
        'values': {'type': 'array', 'items': {'type': ['number', 'null']}},
      }}},
      'unit': {'type': 'string'},
      'note': {'type': 'string'},
    }, ['type', 'x_labels', 'series']),
    _fn('render',
        'Render a RICH figure from data you fetched. Pick a "type" and provide its '
        'payload. Types: line/area/bar/multi_series {x_labels,series:[{name,values}],unit}; '
        'lanes {series:[{name,values}]} (2-3 quantities in different units); '
        'hypnogram {segments:[{start,end,stage}]} (stage∈wake|light|deep|rem, epoch sec); '
        'zone_bar {zones:[five numbers]} (minutes in HR zones 1-5); '
        'gauge {value,min?,max?,unit?}; '
        'kpi_grid {cards:[{label,value,unit?,baseline?}]}; '
        'heatmap {weeks:[[7 numbers, Mon-Sun]],unit?} (null for a day with no data); '
        'table {columns:[..],rows:[[..]]}. Nothing else renders. Always include a "title".',
        {
          'type': {'type': 'string'},
          'title': {'type': 'string'},
        }, ['type']),
    _fn('get_nutrition',
        'Read one day of food. Returns every entry and the day totals as the '
        'app computes them (a total over an entry with no numbers is a FLOOR '
        'and says so). Food is NOT in run_sql — use this.',
        {'date': {'type': 'string', 'description': 'YYYY-MM-DD, default today'}}),
    _fn('get_today',
        'TODAY\'s recovery, strain and sleep EXACTLY as the Home screen shows '
        'them. Use this, not v_daily, for any question about today: v_daily\'s '
        'today readiness, sleep, HR, HRV and stress are NULL until the night is final. recovery_state: final | '
        'provisional (still finishing, may move) | night_in_progress (asleep, '
        'no score yet) | none. Under Vitals only it carries today\'s resting_hr '
        'and hrv_rmssd_ms (null when not measured yet; *_provisional true means '
        'the night is still settling and it may move) instead of scores.', {}),
    _fn('get_medications',
        'Read the medication/supplement schedule and today\'s doses '
        '(taken/skipped/missed/upcoming). Not in run_sql — use this.', {}),
    _fn('get_ecg_reading',
        'Read ONE saved WHOOP MG ECG reading by id: local time, status, the '
        'BAND-REPORTED category and result code, average HR, signal quality, '
        'unreadable reasons, duration, sample count, missing segments, '
        'min/max/RMS, and the accepted waveform in microvolts at the band\'s '
        'own sample rate (null where a segment is missing; a window too long '
        'for one result is decimated by a whole-number stride, reported as '
        '`stride`). Never returns raw frames, a band serial or the notes. The '
        'category is the band\'s HeartKey result, not yours; you may read the '
        'waveform yourself and say if you disagree with it.',
        {'reading_id': {'type': 'string', 'description': 'the reading id from v_ecg_readings'}},
        ['reading_id']),
    _fn('log_food',
        'Log something eaten (asks the user to confirm). EVERY nutrient is '
        'optional: an eating occasion with no numbers is a complete log, and '
        'you must never invent a calorie or macro figure to fill a field. Only '
        'pass a number the user told you or that is on a label they described.',
        {
          'date': {'type': 'string', 'description': 'YYYY-MM-DD, default today'},
          'meal': {'type': 'string', 'enum': ['breakfast', 'lunch', 'dinner', 'snack']},
          'label': {'type': 'string', 'description': 'what it was'},
          'time': {'type': 'string', 'description': 'HH:MM, optional'},
          'quantity': {'type': 'number'},
          'unit': {'type': 'string', 'description': 'g, ml, piece…'},
          'kcal': {'type': 'number'},
          'protein_g': {'type': 'number'},
          'carbs_g': {'type': 'number'},
          'fat_g': {'type': 'number'},
          'fibre_g': {'type': 'number'},
          'sugar_g': {'type': 'number'},
          'sat_fat_g': {'type': 'number'},
          'sodium_mg': {'type': 'number'},
          'iron_mg': {'type': 'number'},
          'calcium_mg': {'type': 'number'},
          'note': {'type': 'string'},
        }, ['meal', 'label']),
    _fn('log_journal_fields',
        'Record the user\'s own numbers for a day (asks them to confirm). This '
        'is where WATER and MOOD live. Fields: mood, sleep_quality, energy, '
        'stress, soreness (all 1–5), water_ml, caffeine_mg, alcohol_units, '
        'screens_min, weight_kg. Fields you do not pass are left as they are. '
        'water_ml, caffeine_mg and alcohol_units add to the day\'s total.',
        {
          'date': {'type': 'string', 'description': 'YYYY-MM-DD, default today'},
          'fields': {'type': 'object', 'description': 'field key -> number'},
          'time': {'type': 'string', 'description': 'HH:MM — only used by caffeine/alcohol'},
        }, ['fields']),
    _fn('add_completed_workout',
        'Log a workout that ALREADY HAPPENED (asks the user to confirm). Use '
        'this for "I ran this morning" — start_workout is only for one starting '
        'right now. The window is scored from the recorded 1 Hz data; a window '
        'with nothing recorded behind it is saved unscored, and the result says '
        'which.',
        {
          'date': {'type': 'string', 'description': 'YYYY-MM-DD, default today'},
          'start_time': {'type': 'string', 'description': 'HH:MM local, 24-h'},
          'duration_min': {'type': 'integer'},
          'type': {'type': 'string', 'description': 'run, ride, walk, strength, swim, yoga…'},
        }, ['start_time', 'duration_min', 'type']),
    _fn('add_medication',
        'Add or replace a medication/supplement schedule (asks the user to '
        'confirm). weekdays are 1=Monday…7=Sunday; pass them whenever the user '
        'says anything other than daily. This app does NOT check interactions '
        'and you must not imply that it does.',
        {
          'name': {'type': 'string'},
          'time': {'type': 'string', 'description': 'HH:MM, 24-h'},
          'weekdays': {'type': 'array', 'items': {'type': 'integer'}},
          'dose_value': {'type': 'number'},
          'dose_unit': {'type': 'string', 'description': 'mg, ml, tablet…'},
          'kind': {'type': 'string', 'enum': ['medication', 'supplement']},
        }, ['name', 'time']),
    _fn('mark_medication',
        'Record one scheduled dose (asks the user to confirm). "skipped" is a '
        'decision the user made; "not_taken" undoes a mark. They are different '
        'facts — do not collapse them.',
        {
          'name': {'type': 'string'},
          'date': {'type': 'string', 'description': 'YYYY-MM-DD, default today'},
          'time': {'type': 'string', 'description': 'HH:MM of the scheduled slot, not when it was taken; required when there is more than one dose that day'},
          'state': {'type': 'string', 'enum': ['taken', 'skipped', 'not_taken']},
        }, ['name', 'state']),
    _fn('log_journal', 'Log a journal entry (asks the user to confirm).', {
      'date': {'type': 'string', 'description': 'YYYY-MM-DD, default today'},
      'tags': {'type': 'array', 'items': {'type': 'string'}}, 'note': {'type': 'string'},
    }),
    _fn('log_period', 'Log a period start (asks the user to confirm).',
        {'date': {'type': 'string', 'description': 'YYYY-MM-DD, default today'}}),
    _fn('start_workout', 'Start a live workout (asks the user to confirm).', {'type': {'type': 'string', 'description': 'running, walking, cycling, hiking, swimming, weight_training, yoga…'}}),
    _fn('end_workout', 'End the active workout (asks the user to confirm).', {'workout_id': {'type': 'string'}}, ['workout_id']),
    _fn('set_step_goal', 'Set the daily step goal (asks the user to confirm).', {'goal': {'type': 'integer'}}, ['goal']),
    _fn('get_weather',
        'Daily weather, air quality (US AQI, PM2.5) and pollen where the user '
        'is, for the past N days plus today and tomorrow. Use it to test an '
        'outside explanation for a low HRV, high RHR or bad night; say it is a '
        'possible factor, never the cause. Off unless the user enabled it.',
        {'past_days': {'type': 'integer', 'description': '1-30, default 7'}}),
    _fn('get_calendar',
        'The user\'s calendar events from now to N days ahead (titles, times). '
        'Use it to plan training or rest around what is booked. Off unless '
        'the user enabled it.',
        {'days_ahead': {'type': 'integer', 'description': '1-14, default 2'}}),
    _fn('add_calendar_event',
        'Add one event to the user\'s calendar, e.g. a recovery block or a '
        'bedtime reminder (asks the user to confirm).',
        {
          'title': {'type': 'string'},
          'start': {'type': 'string', 'description': 'local ISO date-time, e.g. 2026-11-22T21:30'},
          'end': {'type': 'string', 'description': 'local ISO date-time'},
          'note': {'type': 'string'},
        },
        ['title', 'start', 'end']),
  ];
}

/// Thrown by a confirm callback whose screen is gone; ends the turn quietly.
class CoachScreenClosed implements Exception {}

class CoachException implements Exception {
  final String message;
  CoachException(this.message);
  @override
  String toString() => message;
}
