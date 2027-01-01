// briefing.dart — the daily AI briefing value type + its on-device cache.
//
// A Briefing is one generated note for one local day + period (morning = last
// night's sleep/recovery; evening = the nightly sweep, which is findings about
// today or nothing at all — see nightly_sweep.dart). It carries
// BOTH the notification-length one-liner and the short structured breakdown,
// plus the exact inputs snapshot it was generated from (so the breakdown screen
// can show "based on" metrics without re-querying, and regeneration is honest
// about what the model saw).
//
// Storage: SharedPreferences via the synchronous `Prefs` façade — one slot per
// period, newest-wins. Today's card reads it synchronously at build (no async
// flash); a stale (previous-day) slot simply reads back as null. This is a
// cache, not a record: losing it only means a regenerate.

import 'dart:convert';

import '../coach/coach_prompt.dart' show appLanguageCode;
import '../data/day_label.dart';
import '../state/prefs.dart';
import '../state/vitals_only.dart';
import 'ai_prefs.dart';

enum BriefingPeriod { morning, evening }

extension BriefingPeriodLabel on BriefingPeriod {
  String get id => this == BriefingPeriod.morning ? 'morning' : 'evening';
  String get title =>
      this == BriefingPeriod.morning ? 'Morning briefing' : 'Nightly sweep';
}

/// Which period the Today card should surface right now. Mornings through the
/// afternoon show the morning briefing; from 17:00 the evening recap takes over
/// (falling back to the cached morning one until the recap exists).
BriefingPeriod currentBriefingPeriod(DateTime now) =>
    now.hour >= 17 ? BriefingPeriod.evening : BriefingPeriod.morning;

/// The moment an evening sweep opened at [now] is about. Before the evening
/// window it is still last night's sweep (its notification tapped next
/// morning, or just after midnight), so it reads and regenerates YESTERDAY.
/// [todayCached] is true when today's sweep slot is already written, which
/// means the real slot has passed and the sweep is about today. [eveningMin]
/// is the user-resolved slot (minutes from midnight, possibly pre-17:00);
/// the default is the 17:00 window. From 17:00 on the day is open and the
/// screen is about today even if the slot is later.
DateTime eveningSweepMoment(DateTime now,
        {bool todayCached = false, int eveningMin = 17 * 60}) =>
    todayCached || now.hour * 60 + now.minute >= (eveningMin < 17 * 60 ? eveningMin : 17 * 60)
        ? now
        // day-1 rolls over month/year and never builds a skipped local midnight.
        : DateTime(now.year, now.month, now.day - 1, 23, 59, 59);

/// How the user prompt writes a duration. 2: hours and minutes (`sleep: 8h 32m`).
/// A note without it was sent as raw minutes (`sleep_min: 512`), so the "what
/// was sent" screen must still show it that way.
const int kBriefingPromptFormat = 2;

class Briefing {
  /// Local day label (YYYY-MM-DD) the briefing belongs to.
  final String day;
  final BriefingPeriod period;

  /// Notification-length single sentence (plain text, no markdown).
  final String oneLiner;

  /// Short structured markdown breakdown (a few bullets — not an essay).
  final String breakdownMd;

  final int generatedAtMs;

  /// The compact metric snapshot the prompt was built from (only fields that
  /// were actually present — absent metrics are never fabricated).
  final Map<String, dynamic> inputs;

  /// Where the request went and which model answered, recorded when it was
  /// written: the "what was sent" screen describes THIS briefing, not
  /// whatever the settings say now. Null on a note saved before these were
  /// recorded, and on one that called no model.
  final String? endpoint;
  final String? model;

  /// Language the text was written in. Null on a note saved before this was
  /// recorded: those were generated with no language line, so English.
  final String? lang;

  /// Whether journal-derived reasons were allowed into the prompt. Null on an
  /// older note: they never were.
  final bool? journalReasons;

  /// True when written under Settings › Vitals only (scores filtered out). It
  /// reads as absent once the setting is off, so the scored note is redone.
  final bool? vitalsOnly;

  /// The prompt format this note was written under ([kBriefingPromptFormat]).
  /// Null on a note saved before it was recorded: raw minutes.
  final int? promptFormat;

  /// Whether the request wrote durations as hours and minutes.
  bool get sentDurationsAsHm => (promptFormat ?? 1) >= 2;

  const Briefing({
    required this.day,
    required this.period,
    required this.oneLiner,
    required this.breakdownMd,
    required this.generatedAtMs,
    required this.inputs,
    this.endpoint,
    this.model,
    this.lang,
    this.journalReasons,
    this.vitalsOnly,
    this.promptFormat,
  });

  /// Whether producing this note involved a model at all.
  ///
  /// The nightly sweep with no findings is written on-device and asks nobody:
  /// no request, no payload, nothing to disclose. THE one place that rule is
  /// stated — the "what was sent" screen reads it rather than re-deriving it,
  /// because a screen that guesses wrong about this is the worst bug this app
  /// can ship.
  bool get calledModel =>
      period != BriefingPeriod.evening || inputs.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'day': day,
        'period': period.id,
        'one_liner': oneLiner,
        'breakdown_md': breakdownMd,
        'generated_at_ms': generatedAtMs,
        'inputs': inputs,
        'endpoint': ?endpoint,
        'model': ?model,
        'lang': ?lang,
        'journal_reasons': ?journalReasons,
        if (vitalsOnly == true) 'vitals_only': true,
        'prompt_format': ?promptFormat,
      };

  static Briefing? fromJson(dynamic j) {
    if (j is! Map) return null;
    final day = j['day'];
    final one = j['one_liner'];
    if (day is! String || one is! String) return null;
    return Briefing(
      day: day,
      period: j['period'] == 'evening'
          ? BriefingPeriod.evening
          : BriefingPeriod.morning,
      oneLiner: one,
      breakdownMd: (j['breakdown_md'] as String?) ?? '',
      generatedAtMs: (j['generated_at_ms'] as num?)?.toInt() ?? 0,
      inputs: j['inputs'] is Map
          ? (j['inputs'] as Map).cast<String, dynamic>()
          : const {},
      endpoint: j['endpoint'] is String ? j['endpoint'] as String : null,
      model: j['model'] is String ? j['model'] as String : null,
      lang: j['lang'] is String ? j['lang'] as String : null,
      journalReasons:
          j['journal_reasons'] is bool ? j['journal_reasons'] as bool : null,
      vitalsOnly: j['vitals_only'] == true ? true : null,
      promptFormat: j['prompt_format'] is int ? j['prompt_format'] as int : null,
    );
  }
}

/// A cached briefing written in another language than the app's now. Treated
/// as not generated, so it regenerates instead of showing yesterday's language.
///
/// Also stale when the journal-reasons toggle differs from what the note was
/// written under, so a toggle change regenerates.
///
/// Only the morning note carries journal reasons, so the evening one never
/// goes stale on the toggle.
bool briefingStale(Briefing b, String lang, {bool journalReasons = false}) =>
    (b.lang ?? 'en') != lang ||
    (b.period == BriefingPeriod.morning &&
        (b.journalReasons ?? false) != journalReasons);

/// Resolves which period's briefing an entry point meaning "today's
/// briefing" (Home's link row, a generic notification tap) should actually
/// show, per [currentBriefingPeriod]'s own documented fallback: past 17:00 it
/// returns [BriefingPeriod.evening] even when nothing has been written there
/// yet, "falling back to the cached morning one until [it] exists."
///
/// [current] is [BriefingStore.read] for [period]; [morningFallback] is the
/// same for [BriefingPeriod.morning] — passed in rather than read here so
/// this stays a pure function, testable without touching SharedPreferences.
({BriefingPeriod period, Briefing? briefing}) resolveBriefingToShow(
  BriefingPeriod period,
  Briefing? current,
  Briefing? morningFallback,
) {
  if (current != null) return (period: period, briefing: current);
  if (morningFallback != null) {
    return (period: BriefingPeriod.morning, briefing: morningFallback);
  }
  return (period: period, briefing: null);
}

/// Per-day+period briefing cache + the journal "done for today" flag.
class BriefingStore {
  BriefingStore._();

  static String _slotKey(BriefingPeriod p) => 'ai.briefing.${p.id}';
  static const String _kJournalDoneDay = 'ai.journal_done_day';

  /// Synchronous read of the cached briefing for [period]. Returns null when
  /// nothing is cached or the cached slot belongs to a different day than
  /// [day] (default: today, local).
  ///
  /// A note written in another language than [lang] (default: the app's now)
  /// reads as absent, so no screen shows yesterday's language. Use
  /// [readAnyLanguage] to see what is really stored.
  static Briefing? read(BriefingPeriod period,
      {String? day, String? lang, bool? journalReasons}) {
    final b = readAnyLanguage(period, day: day);
    return b == null ||
            briefingStale(b, lang ?? appLanguageCode(),
                journalReasons: journalReasons ?? AiPrefs.journalReasonsNow())
        ? null
        : b;
  }

  /// [read] without the language check.
  static Briefing? readAnyLanguage(BriefingPeriod period, {String? day}) {
    final raw = Prefs.getString(_slotKey(period), '');
    if (raw.isEmpty) return null;
    try {
      final b = Briefing.fromJson(jsonDecode(raw));
      if (b == null) return null;
      if (b.day != (day ?? todayLabel())) return null;
      // Settings › Vitals only: a briefing written from a score before the
      // switch is not shown (or re-announced); the next one is written
      // without. It stays stored, so turning the setting off brings it back.
      if (VitalsOnlyMode.instance.on && _citesScore(b)) return null;
      // The other direction: a note filtered for Vitals only (maybe "nothing
      // stood out" while recovery was low) is not the scored answer.
      if (!VitalsOnlyMode.instance.on && b.vitalsOnly == true) return null;
      return b;
    } catch (_) {
      return null;
    }
  }

  /// Whether [b] was written from a score: one in its inputs, the bedtime
  /// worked back from the sleep need, or a sweep finding that names one.
  static bool _citesScore(Briefing b) =>
      b.inputs.keys.any(isScoreKey) ||
      RegExp(r'recover|readiness|strain|stress score', caseSensitive: false)
          .hasMatch(jsonEncode(b.inputs));

  static void write(Briefing b) =>
      Prefs.setString(_slotKey(b.period), jsonEncode(b.toJson()));

  // ── last night's sleep edited after the morning note was written ───────────

  static const String _kNightEditedDay = 'ai.briefing.night_edited_day';

  /// The user corrected or rejected [day]'s night, so its morning note quotes
  /// the old one. Only today counts, as in [markJournalDone].
  static void markNightEdited(String day) {
    if (day == todayLabel()) Prefs.setString(_kNightEditedDay, day);
  }

  static bool nightEdited(String day) =>
      Prefs.getString(_kNightEditedDay, '') == day;

  static void clearNightEdited() => Prefs.setString(_kNightEditedDay, '');

  // ── journal "done for today" (suppresses tonight's pre-sleep nudge) ─────────

  /// Called by the journal writers (compose screen, coach log_journal). Only
  /// today counts: the key holds one day, so editing an older entry must not
  /// wipe tonight's mark.
  static void markJournalDone([String? day]) {
    final d = day ?? _logToday();
    if (d == _logToday()) Prefs.setString(_kJournalDoneDay, d);
  }

  static bool journalDoneToday([String? day]) =>
      Prefs.getString(_kJournalDoneDay, '') == (day ?? _logToday());

  static String _logToday() => logDayLabel(null, Prefs.logDayRollover);
}
