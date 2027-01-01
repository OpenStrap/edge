// briefing_engine.dart — turns the local derived store into a morning/evening
// AI briefing via the user's OWN key (BYOK — CoachConfig + CoachEngine.postChat;
// no second LLM client, no second key store, no OpenStrap backend).
//
// Pipeline: collect a COMPACT inputs snapshot from the repository (read-only,
// zero compute — same store the screens read) → build a small prompt → one-shot
// completion → parse into (one-liner, markdown breakdown) → cache in
// BriefingStore keyed day+period.
//
// Honesty contract (same as everywhere else in this app): a metric that is
// absent from the store is absent from the prompt — the system prompt forbids
// the model from mentioning anything it wasn't given, and the breakdown screen
// shows exactly the inputs snapshot so the user can see what the model saw.
//
// Omission alone is NOT that contract, though, which is what [kWithheldKey]
// exists for. See its doc: silence about a refused metric leaves the model free
// to narrate the thing it measures out of whatever else it was handed, and this
// file already documents that happening (see [readinessBand]).

import 'package:flutter/foundation.dart' show debugPrint;

import '../coach/coach_config.dart';
import '../coach/coach_engine.dart';
import '../coach/coach_prompt.dart' show kVitalsOnlyRule, withLanguage;
import '../state/locale_controller.dart';
import '../data/day_label.dart';
import '../data/local_repository.dart';
import '../models/metric.dart' show whyFromNote;
import '../models/payloads.dart' show todayHeadlineOf;
import '../state/vitals_only.dart';
import '../ui2/screens/home_screen.dart' as ring show readinessBand;
import 'ai_prefs.dart';
import 'briefing.dart';
import 'briefing_reasons.dart';
import 'nightly_sweep.dart';

/// Where a briefing's request went, as stored on the [Briefing]: Apple's
/// on-device pseudo-base, or the endpoint's scheme, host and port ONLY. A
/// custom base URL can carry an access key in its path or query, and saved
/// briefings travel in backups, so nothing past the host is kept. Null when
/// the endpoint has no host, which the screen then reports as unknown.
String? briefingEndpointOf(CoachConfig config) {
  if (config.usesApple) return kAppleOnDeviceBase;
  final u = Uri.tryParse(config.apiBase.trim());
  if (u == null || u.host.isEmpty) return null;
  // Built with Uri so an IPv6 host keeps its brackets (http://[::1]:11434).
  return Uri(scheme: u.scheme, host: u.host, port: u.hasPort ? u.port : null)
      .toString();
}

/// Injectable one-shot completion (tests pass a fake; production defaults to
/// [CoachEngine.completeText] — the shared BYOK plumbing).
typedef BriefingComplete = Future<String> Function({
  required String system,
  required String user,
});

// ── input collection (repo → compact snapshot) ────────────────────────────────

num? _num(dynamic v) => v is num ? v : null;

/// Unwrap either a bare number or a `{value: …}` metric envelope.
num? _metricNum(dynamic v) {
  if (v is num) return v;
  if (v is Map) return _num(v['value']);
  return null;
}

Map<String, dynamic>? _map(dynamic v) =>
    v is Map ? v.cast<String, dynamic>() : null;

String _hhmm(DateTime d) =>
    '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

void _put(Map<String, dynamic> out, String key, num? v, {int? round}) {
  if (v == null || !v.isFinite) return;
  out[key] = round == null
      ? v
      : num.parse(v.toStringAsFixed(round)); // keep ints as ints
}

/// Reserved key in the inputs snapshot: the metrics this briefing ASKED FOR and
/// did not get, each with the reason the store gave, where it gave one.
///
/// WHY THIS IS NOT JUST OMISSION. Every refused metric is already dropped from
/// the payload — `Metric.value` arrives as null (or the store's `'—'`
/// placeholder), `_metricNum` returns null and `_put` skips the key. That much
/// was always right and is unchanged. What omission cannot do is stop the model
/// narrating the refused thing anyway out of what it WAS given: [readinessBand]
/// below exists because a model handed HRV and RHR free-associates a recovery
/// verdict from them, and when readiness is refused there is no score left to
/// contradict it. A silence is the one input shape the model will fill in.
///
/// So the refusal is stated, not hidden. The notes are machine-readable
/// precisely so this is possible — [whyFromNote] is the same parser the metric
/// cards use, and it returns null rather than inventing a cause for a token
/// nobody has written a sentence for, which is why an entry here may be a bare
/// key name.
///
/// MORNING ONLY. The evening pass is the nightly sweep, which ships findings and
/// nothing else; a list of what was refused is the day read back, which is the
/// exact failure `sweepInputs` exists to prevent, and a non-empty map there
/// would call a model on nights that should call none.
const String kWithheldKey = 'withheld';

/// Read-only snapshot of what the store knows for [period]. Only fields that
/// exist end up in the map — the prompt builder and the "based on" UI both walk
/// this map, so what the model saw and what the user sees are the same thing.
/// [wallNow] is the real clock for the sweep's partial-day check, separate
/// from [now] (the day being read) so a caller can pin both.
///
/// [scores] false is Settings › Vitals only: no readiness and no sleep debt
/// (time asleep against a need) reach the model, and the sweep leaves out
/// recovery and strain.
Future<Map<String, dynamic>> collectBriefingInputs(
  LocalRepository repo,
  BriefingPeriod period, {
  DateTime? now,
  DateTime? wallNow,
  bool scores = true,
  bool journalReasons = false,
}) async {
  final t = await repo.getToday();
  final daily = _map(t['daily']) ?? const {};
  final out = <String, dynamic>{};
  final withheld = <String>[];

  /// Take the metric's value, or record the refusal. [env] is either a metric
  /// envelope (`{value, note, …}`) or a bare number; only an envelope can say
  /// why, and a bare absence is named without one rather than given a guess.
  void take(String key, dynamic env, {int? round}) {
    final v = _metricNum(env);
    if (v != null && v.isFinite) {
      _put(out, key, v, round: round);
      return;
    }
    final why = whyFromNote(_map(env)?['note'] as String?);
    withheld.add(why == null ? key : '$key ($why)');
  }

  if (period == BriefingPeriod.morning) {
    // The same headline Home shows: no number until today's night is final,
    // never a held-over or still-draining one presented as this morning's.
    if (scores) {
      take(
        'readiness',
        todayHeadlineOf(t)['recovery_state'] == 'final'
            ? daily['readiness']
            : null,
        round: 0);
    }
    // While today's night is still building, Today shows the PREVIOUS night's
    // RHR, HRV and sleep. Those must not reach the model as this morning's.
    // With no earlier night to hold over (a first night), nothing is shown and
    // getDaySleep would still hand over the unsettled row, so 'building'
    // refuses on its own.
    final status = _map(t['status']);
    final ownNight = status?['showing_prior_overnight'] != true &&
        status?['overnight_state'] != 'building';
    if (!ownNight) {
      withheld.addAll(const [
        'resting_hr (last night not in yet)',
        'hrv_rmssd (last night not in yet)',
        'sleep (last night not in yet)',
      ]);
      out[kWithheldKey] = withheld;
      return out;
    }
    take('resting_hr', daily['resting_hr'], round: 0);
    final hrv = _map(t['hrv']);
    take('hrv_rmssd', hrv?['rmssd'], round: 1);

    // The overnight bundle Today is showing — same source of truth as the
    // Sleep screen.
    final sleepDay =
        (status?['overnight_day'] as String?) ?? todayLabel(now);
    Map<String, dynamic>? ds;
    try {
      final read = await repo.getDaySleep(sleepDay);
      if (read['has_sleep'] == true || _num(read['duration_min']) != null) {
        ds = read;
      }
    } catch (_) {/* sleep detail absent → morning runs on the daily scalars */}
    if (ds == null) {
      // One refusal for the whole night, not five for its parts: there is no
      // night, so no per-field gate ever ran and none of them has a reason.
      withheld.add('sleep (no scored night)');
    } else {
      take('sleep_min', ds['duration_min'], round: 0);
      final eff = _num(ds['efficiency']);
      take('sleep_efficiency_pct',
          eff == null ? null : (eff <= 1 ? eff * 100 : eff), round: 0);
      if (scores) take('sleep_debt_min', ds['debt_min'], round: 0);
      take('deep_min', ds['deep_min'], round: 0);
      take('rem_min', ds['rem_min'], round: 0);
      take('awake_min', ds['awake_min'], round: 0);
      final onset = _num(ds['onset_ts'])?.toInt();
      final wake = _num(ds['wake_ts'])?.toInt();
      // Named when absent, like every other field — [take] cannot do these two
      // because they are clock strings rather than numbers, and that is the
      // whole of the difference. A scored night with no onset used to hand over
      // six sleep numbers and no refusal rule for the seventh, which is exactly
      // the hole `withheld` exists to close. Bare, with no reason: these are
      // raw columns, not metric envelopes, so there is no note to read one from.
      if (onset != null && onset > 0) {
        out['bedtime'] = _hhmm(
            DateTime.fromMillisecondsSinceEpoch(onset * 1000));
      } else {
        withheld.add('bedtime');
      }
      if (wake != null && wake > 0) {
        out['wake_time'] =
            _hhmm(DateTime.fromMillisecondsSinceEpoch(wake * 1000));
      } else {
        withheld.add('wake_time');
      }
    }
    // A reasons block explains a recovery that was actually given. Under
    // Vitals only there is none, but the lines also carry the person's usual
    // the night is read against (never strain, a score), so they stay.
    if (out.containsKey('readiness') || !scores) {
      final r = await _reasonLines(repo, out, now ?? DateTime.now(), wallNow,
          journalReasons: journalReasons, scores: scores);
      if (r.isNotEmpty) out[kReasonsKey] = r;
    }
    if (withheld.isNotEmpty) out[kWithheldKey] = withheld;
  } else {
    // The evening pass is the nightly SWEEP, not a recap. It used to hand over
    // strain, steps, calories, stress and the day's workouts, which produced
    // exactly what you would expect: the day's numbers read back to someone who
    // had just looked at them. Nothing but findings goes now — see
    // nightly_sweep.dart for the bar one has to clear, and note that an empty
    // map here is the normal, correct answer on most days.
    final series = await collectSweepSeries(repo, now ?? DateTime.now(),
        wallNow: wallNow, scores: scores);
    // No metric has a value for today yet (band not synced, derive not in):
    // "nothing stood out" would be a verdict on a day nobody measured, and it
    // would be cached for the rest of the day. Throw so nothing is stored.
    if (series.isEmpty) {
      throw CoachException('Nothing measured for today yet.');
    }
    return sweepInputs(
      sweepFindings(series),
      // Vitals only: that bedtime is worked back from the sleep need.
      recommendedBedtime: scores ? await _recommendedBedtime(repo) : null,
    );
  }
  return out;
}

/// The deterministic "why" lines, or empty. Any failure means no lines: the
/// block is optional, and a read that failed must not become a made-up reason.
Future<List<String>> _reasonLines(
  LocalRepository repo,
  Map<String, dynamic> out,
  DateTime now,
  DateTime? wallNow, {
  required bool journalReasons,
  bool scores = true,
}) async {
  try {
    final today = {
      for (final s in await collectSweepSeries(repo, now,
          wallNow: wallNow, only: {'sleep', 'hrv', 'resting_hr'}))
        s.key: s
    };
    final y = DateTime(now.year, now.month, now.day - 1, 12);
    final prior = scores
        ? {
            for (final s in await collectSweepSeries(repo, y,
                wallNow: wallNow, only: {'strain'}))
              s.key: s
          }
        : const <String, SweepSeries>{};
    // Today's numbers are the ones already in the payload, so a reason line
    // never disagrees with the figure beside it.
    ReasonSeries? mine(String outKey, String seriesKey) {
      final v = out[outKey];
      final h = today[seriesKey]?.history;
      return v is num && h != null ? (value: v.toDouble(), history: h) : null;
    }

    final ps = prior['strain'];
    double? alcohol;
    if (journalReasons) {
      // A journal read that fails costs only the journal reason.
      try {
        final m = await repo.getJournalMetrics(todayLabel(y));
        alcohol = m['alcohol_units']?.value;
      } catch (e) {
        debugPrint('[ai] journal reasons skipped: $e');
      }
    }
    return [
      for (final r in briefingReasons(
        strainYesterday:
            ps == null ? null : (value: ps.today, history: ps.history),
        sleepMin: mine('sleep_min', 'tst_min'),
        hrv: mine('hrv_rmssd', 'rmssd'),
        restingHr: mine('resting_hr', 'rhr'),
        alcoholUnitsYesterday: alcohol,
      ))
        r.text
    ];
  } catch (e) {
    debugPrint('[ai] reasons skipped: $e');
    return const [];
  }
}

/// True when a morning briefing was built while last night was still building,
/// so it is a stopgap that should be redone once the night is ready.
bool briefingIsProvisional(Map<String, dynamic>? inputs) {
  final w = inputs?[kWithheldKey];
  return w is List && w.any((e) => e.toString().contains('last night not in yet'));
}

/// The metrics the sweep looks at, keyed by the name [LocalRepository.getChart]
/// speaks (it maps those onto series keys itself). Deliberately short: every
/// one of these is a number the user already has a screen for, so a finding
/// about it can be checked.
///
/// `cumulative` marks a value that grows through the day, so the current day's
/// stored point is only the total so far.
const Map<String,
        ({String key, String label, String unit, int dp, bool cumulative})>
    kSweepMetrics = {
  'recovery': (key: 'readiness', label: 'recovery', unit: '', dp: 0, cumulative: false),
  'resting_hr': (key: 'rhr', label: 'resting heart rate', unit: 'bpm', dp: 0, cumulative: false),
  'hrv': (key: 'rmssd', label: 'HRV', unit: 'ms', dp: 0, cumulative: false),
  'strain': (key: 'strain', label: 'strain', unit: '', dp: 1, cumulative: true),
  'steps': (key: 'steps', label: 'steps', unit: '', dp: 0, cumulative: true),
  'sleep': (key: 'tst_min', label: 'time asleep', unit: 'min', dp: 0, cumulative: false),
  'efficiency': (
    key: 'efficiency',
    label: 'sleep efficiency',
    unit: '%',
    dp: 0,
    cumulative: false
  ),
};

/// Today's value plus its own trailing history, per metric, read from the same
/// derived store the trend screens draw. A metric with no value TODAY is left
/// out entirely — there is nothing to have a finding about.
///
/// The window stops at the most recent algo-version break. Values either side
/// of one are not comparable, and a version bump reported as "the lowest in 60
/// days" would be a finding about us, not about the user.
///
/// Imported days are another vendor's numbers, so a day is only read against
/// days of its own kind: band against band, imported against imported.
///
/// [wallNow] is the real clock (defaults to now). When the day being read has
/// not ended by it, cumulative metrics are marked partial.
///
/// [only] limits the read to those chart keys (default: all).
///
/// A failed read throws. Dropping it would turn "could not read" into "no
/// finding", and the evening sweep caches that as "Nothing stood out".
///
/// [scores] false (Settings › Vitals only) leaves out recovery and strain.
Future<List<SweepSeries>> collectSweepSeries(
  LocalRepository repo,
  DateTime now, {
  DateTime? wallNow,
  bool scores = true,
  Set<String>? only,
  Future<Map<String, dynamic>> Function(String)? chart,
}) async {
  final today = todayLabel(now);
  final inProgress =
      today.compareTo(todayLabel(wallNow ?? DateTime.now())) >= 0;
  final out = <SweepSeries>[];
  for (final e in kSweepMetrics.entries) {
    if (!scores && isScoreKey(e.key)) continue;
    if (only != null && !only.contains(e.key)) continue;
    final data = await (chart ?? repo.getChart)(e.key);
    final points = data['points'];
    if (points is! List) continue;
    var cutoff = 0;
    final breaks = data['algo_breaks'];
    if (breaks is List) {
      for (final b in breaks) {
        final t = b is Map ? _num(b['t'])?.toInt() : null;
        if (t == null || t <= cutoff) continue;
        // Only breaks up to the day being read. A past day swept against a
        // LATER bump had a cutoff after its whole history: 0 days, always.
        final day =
            todayLabel(DateTime.fromMillisecondsSinceEpoch(t * 1000));
        if (day.compareTo(today) <= 0) cutoff = t;
      }
    }
    final importedDates = data['imported_dates'];
    final imported =
        importedDates is List ? importedDates.toSet() : const <dynamic>{};
    final todayImported = imported.contains(today);
    double? todayValue;
    final history = <double>[];
    for (final p in points) {
      if (p is! Map) continue;
      final t = _num(p['t'])?.toInt();
      final v = _num(p['v'])?.toDouble();
      if (t == null || v == null || !v.isFinite) continue;
      final day = todayLabel(DateTime.fromMillisecondsSinceEpoch(t * 1000));
      if (day == today) {
        todayValue = v;
      } else if (day.compareTo(today) < 0 &&
          t >= cutoff &&
          imported.contains(day) == todayImported) {
        history.add(v);
      }
    }
    if (todayValue == null) continue;
    final m = e.value;
    out.add(SweepSeries(
      key: m.key,
      label: m.label,
      unit: m.unit,
      decimals: m.dp,
      today: todayValue,
      history: history,
      partial: m.cumulative && inProgress,
    ));
  }
  return out;
}

/// The sleep coach's recommended bedtime as `HH:MM`, or null when it has not
/// earned one yet (it needs free-day nights before it says anything).
Future<String?> _recommendedBedtime(LocalRepository repo) async {
  try {
    final coach = _map((await repo.getInsights())['sleep_coach']);
    final v = _map(_map(coach?['bedtime'])?['value']);
    final min = _num(v?['bedtime_min_of_day'])?.round();
    if (min == null || min < 0) return null;
    final m = min % 1440;
    return '${(m ~/ 60).toString().padLeft(2, '0')}:'
        '${(m % 60).toString().padLeft(2, '0')}';
  } catch (_) {
    return null;
  }
}

// ── prompt building (PURE — unit-tested on sample data) ───────────────────────

/// The reader's local time of day at GENERATION time — passed into the prompt
/// as context only (the model is told not to write a greeting off it; the app
/// renders its own greeting fresh at read time, since a cached briefing can be
/// read hours after it was generated). Deliberately distinct from
/// [BriefingPeriod]: the morning briefing (last night's sleep + recovery) is
/// shown right up to 17:00.
String partOfDay(DateTime now) {
  final h = now.hour;
  if (h < 12) return 'morning';
  if (h < 17) return 'afternoon';
  if (h < 21) return 'evening';
  return 'night';
}

/// Coarse readiness band injected alongside the raw score in the prompt —
/// without it the model free-associates tone from the sub-metrics (HRV/RHR)
/// and can contradict the score itself (a 16/100 read as "strong overnight
/// recovery"). The band is declared authoritative in the system prompt.
///
/// DERIVED FROM THE RING, never re-declared. It used to carry its own 40/66
/// cuts with a comment insisting they match the ring's — and then #250 moved
/// the ring to the score's own quantiles (26/37/61) and left these behind. A
/// 61 was "Good to go" on Home and "moderate" in the briefing on the same
/// morning: the tone-vs-score contradiction this function exists to prevent,
/// arrived from the one direction the comment could not police.
///
/// So there is one classifier ([readinessBand] in home_screen.dart) and this
/// is a PRESENTATION of it: four tiers folded to the three words the prompt
/// speaks, with both warning tiers reading "low".
String readinessBand(num v) => switch (ring.readinessBand(v).tier) {
      3 => 'good',
      2 => 'moderate',
      _ => 'low',
    };

/// The nightly sweep's rules.
///
/// Written against the failure it exists to prevent: a note that restates the
/// day back, wrapped in hedges, ending in nothing to do. The model is given
/// ONLY findings — every number in the payload is already unusual for this
/// user — so there is no ordinary number for it to pad with, and these rules
/// close the remaining ways to say nothing at length.
String _sweepSystemPrompt({bool scores = true}) =>
    'You write one short note at the end of the day for a local-first fitness '
        'band app.\n'
        'You are given only FINDINGS: things measured as unusual for THIS '
        'user, against their own history. You were not given the ordinary '
        'numbers of their day, and there is nothing wrong with that.\n'
        'HARD RULES:\n'
        '- Do not summarise the day. Do not restate a number as news. Every '
        'number you write must be one you were given.\n'
        '- No diagnosis, no severity, no "consult a professional", and no '
        'disclaimer of any kind. A hedge is filler; it is not caution.\n'
        '- No praise, no encouragement, no streaks, no score, no grade.\n'
        '- Never assert a cause. Two findings on the same day are two '
        'findings; say they coincided, never that one caused the other.\n'
        '- Give ONE concrete thing to do tomorrow, and attach the finding it '
        'follows from. If the findings do not support an action, say what '
        'stood out and stop — that is a complete note.\n'
        '- Do not open with a greeting or any reference to the time of day — '
        'this text can be read hours after it was written. Direct, second '
        'person, plain. No emojis, no headers.\n'
        'OUTPUT FORMAT (exactly):\n'
        'Line 1: one plain-text sentence, max 140 characters — the finding '
        'that matters most. No markdown.\n'
        'Line 2: ---\n'
        'Then 2-3 markdown bullet points (each starting with "- "), max 14 '
        'words each. One fact or one action per bullet, nothing else.'
        '${scores ? '' : '\n$kVitalsOnlyRule'}';

/// [scores] false is Settings › Vitals only: the morning note is about the
/// night's measurements, with no recovery verdict and no "how you should
/// feel".
String briefingSystemPrompt(BriefingPeriod period,
        {bool scores = true, String? lang}) =>
    withLanguage(_briefingSystemPrompt(period, scores: scores), lang);

String _briefingSystemPrompt(BriefingPeriod period, {bool scores = true}) {
  if (period == BriefingPeriod.evening) {
    return _sweepSystemPrompt(scores: scores);
  }
  final scope = scores
      ? 'last night\'s sleep and recovery, and what they mean for the day ahead'
      : 'last night\'s sleep and overnight vitals against this person\'s usual';
  return 'You write a health briefing for a local-first fitness band app. '
      'Summarize $scope.\n'
      'HARD RULES:\n'
      '- Do NOT open with a greeting or any reference to the time of day — '
      'the app shows its own greeting separately, computed at the moment the '
      'reader actually opens it, and this text may be read hours after it was '
      'written. Start straight with the substance.\n'
      '- Use ONLY the numbers provided. Never invent, estimate or mention a '
      'metric that is not in the data. No medical advice or diagnosis.\n'
      '- Anything under "withheld" was REFUSED by the measurement layer, not '
      'merely forgotten. You may say it is unavailable and give the reason '
      'shown, and nothing else: never a value, never a range, never a '
      'direction, never a quality word for what it measures — and never '
      'reasoned out of the numbers you WERE given. Calling recovery strong '
      'while readiness is withheld IS stating the withheld number.\n'
      '- If a "readiness" value is given, its parenthesized band label '
      '(low / moderate / good) is AUTHORITATIVE for tone: a low or moderate '
      'band must never be described as strong, solid or good recovery, even '
      'if individual sub-metrics (HRV, RHR) look fine in isolation.\n'
      '- The app calls the readiness score "recovery". Write "recovery", '
      'never "readiness"; say "HRV", never RMSSD; "your usual", never '
      '"baseline"; a duration in the form given ("8h 32m", or "45m" under '
      'an hour), never as a total of minutes.\n'
      '- Under "reasons" are things that came with this reading, found by the '
      'app from the user\'s own history. Explain the "why" using ONLY those '
      'lines, as associations ("came with", "alongside", "after"), never '
      '"because" or "caused". Add no other explanation. With no "reasons" '
      'block, say nothing about why. Reasons never override the band: on a '
      'good or moderate day they are context, not an account of a low score.\n'
      '- Warm, direct, second person. No emojis. No headers.\n'
      '${scores ? '' : kVitalsOnlyRule}'
      'OUTPUT FORMAT (exactly):\n'
      'Line 1: one plain-text sentence, max 140 characters — the whole story '
      'at a glance. No markdown.\n'
      'Line 2: ---\n'
      'Then 3-5 markdown bullet points (each starting with "- "), max 14 words '
      'each, one glanceable fact or gentle nudge per bullet, grounded in the '
      'numbers. No filler openers ("It\'s worth noting", "Additionally").';
}

/// A `_min` entry as [buildBriefingUserPrompt] sends it: the key without its
/// unit and the value in hours and minutes (`sleep: 8h 32m`). Null for any
/// other entry. Every `_min` key here is a duration; bare minutes came back as
/// "512 minutes of sleep" where every screen says 8h 32m. The "What was sent"
/// screen shows durations through this too.
(String, String)? promptHmEntry(String k, dynamic v) =>
    k.endsWith('_min') && v is num
    ? (k.substring(0, k.length - 4), promptHm(v))
    : null;

String buildBriefingUserPrompt(
  BriefingPeriod period,
  String day,
  Map<String, dynamic> inputs,
  String timeOfDay,
) {
  final b = StringBuffer()
    ..writeln(period == BriefingPeriod.morning
        ? 'Overnight briefing for $day (reader\'s local time: $timeOfDay). '
            'Overnight data:'
        : 'Nightly sweep for $day (reader\'s local time: $timeOfDay). What '
            'came back as unusual for this person, and nothing else:');
  // A payload of nothing but refusals is still a payload of no measurements,
  // so the "nothing yet" line is keyed off the MEASURED entries, not the map.
  //
  // The null/`'—'` filter is the structural half of the withheld rule, and it
  // is HERE rather than in the collector because every prompt routes through
  // this function while collectors can be added. `'$v'` renders an absent
  // metric as the word "null" or as the store's em-dash placeholder
  // (`local_repository_impl._scalarMetric` writes `value: v ?? '—'`), and
  // either one is a refused metric arriving in the prompt looking like data.
  final measured = inputs.keys.where((k) =>
      k != kWithheldKey && k != kReasonsKey && inputs[k] != null && inputs[k] != '—');
  if (measured.isEmpty) {
    b.writeln('(no metrics available yet)');
  } else {
    for (final k in measured) {
      final v = inputs[k];
      final d = promptHmEntry(k, v);
      if (k == 'readiness' && v is num) {
        // Inject the band label the model must treat as authoritative (see
        // the system prompt) — a bare "readiness: 16" otherwise reads as
        // just another number and gets free-associated a positive tone.
        b.writeln('$k: $v (${readinessBand(v)})');
      } else if (d != null) {
        b.writeln('${d.$1}: ${d.$2}');
      } else {
        b.writeln(v is List ? '$k: ${v.join(', ')}' : '$k: $v');
      }
    }
  }
  // Last, under its own header, so the rule in the system prompt has something
  // to name and a refusal can never be read as just another line of data.
  final w = inputs[kWithheldKey];
  if (w is List && w.isNotEmpty) {
    b.writeln('withheld (refused — see the withheld rule):');
    for (final e in w) {
      b.writeln('- $e');
    }
  }
  final why = inputs[kReasonsKey];
  if (why is List && why.isNotEmpty) {
    b.writeln('reasons (came with this reading; associations, not causes):');
    for (final e in why) {
      b.writeln('- $e');
    }
  }
  return b.toString().trimRight();
}

/// Split the model's reply into (one-liner, markdown breakdown). Lenient: the
/// contract is line-1 + `---` + bullets, but a model that skips the separator
/// still parses (first non-empty line becomes the one-liner).
({String oneLiner, String breakdownMd}) parseBriefingResponse(String raw) {
  var text = raw.trim();
  // Strip a wrapping code fence if the model added one.
  if (text.startsWith('```')) {
    final firstNl = text.indexOf('\n');
    if (firstNl > 0) text = text.substring(firstNl + 1);
    if (text.endsWith('```')) {
      text = text.substring(0, text.length - 3);
    }
    text = text.trim();
  }
  final lines = text.split('\n');
  final sepIdx = lines.indexWhere((l) => RegExp(r'^\s*-{3,}\s*$').hasMatch(l));

  String one;
  String rest;
  if (sepIdx > 0) {
    one = lines.take(sepIdx).join(' ');
    rest = lines.skip(sepIdx + 1).join('\n');
  } else {
    final firstIdx = lines.indexWhere((l) => l.trim().isNotEmpty);
    one = firstIdx < 0 ? '' : lines[firstIdx];
    rest = firstIdx < 0 ? '' : lines.skip(firstIdx + 1).join('\n');
  }
  // One-liner is plain text: drop bullet/heading markers, clamp length.
  one = one.replaceFirst(RegExp(r'^\s*[-*#>]+\s*'), '').trim();
  if (one.length > 200) one = '${one.substring(0, 199)}…';
  rest = rest.trim();
  // A model that returns a single line (no bullets) has no distinct breakdown.
  // Leave it EMPTY rather than echoing the one-liner back as a lone bullet —
  // the breakdown card would then render the same sentence a second time
  // (the "duplicates on the briefing page" bug). The UI hides an empty
  // breakdown, so the one-liner shows exactly once.
  return (oneLiner: one, breakdownMd: rest);
}

// ── the engine ────────────────────────────────────────────────────────────────

class BriefingEngine {
  final CoachConfig config;
  final LocalRepository repo;

  /// Test seam — production uses the shared CoachEngine BYOK call.
  final BriefingComplete? complete;

  /// Pins the language (tests); null reads the saved app language.
  final String? languageCode;

  /// Pins the journal-reasons opt-in (tests); null reads [AiPrefs].
  final bool? journalReasons;

  BriefingEngine(
      {required this.config,
      required this.repo,
      this.complete,
      this.languageCode,
      this.journalReasons});

  bool get configured => complete != null || config.configured;

  /// Generate (or re-generate) the briefing for [period] today, cache it, and
  /// return it. Throws [CoachException] on provider errors / missing key.
  Future<Briefing> generate(BriefingPeriod period,
      {DateTime? now, DateTime? wallNow, bool retried = false}) async {
    if (!configured) {
      throw CoachException('Add your AI key to enable briefings.');
    }
    // One effective timestamp for the whole generation, so the day snapshot,
    // greeting and generatedAt can't straddle midnight / a greeting boundary.
    final effectiveNow = now ?? DateTime.now();
    final day = todayLabel(effectiveNow);
    final tod = partOfDay(effectiveNow);
    // Before the night is read, so an edit made while this runs counts again.
    // Not put back on failure: one edit is worth one request, never a retry.
    if (period == BriefingPeriod.morning) BriefingStore.clearNightEdited();
    var scores = !await VitalsOnlyMode.stored();
    final lang = languageCode ?? await _headlessLanguage();
    var jr = journalReasons ?? await _journalReasonsOptIn();
    var inputs = await collectBriefingInputs(repo, period,
        now: effectiveNow, wallNow: wallNow, journalReasons: jr, scores: scores);
    // Vitals only can flip while the reads run: rebuild under the current mode
    // so no score is sent after the user turned them off (or withheld after on).
    if (scores == await VitalsOnlyMode.stored()) {
      scores = !scores;
      inputs = await collectBriefingInputs(repo, period,
          now: effectiveNow, wallNow: wallNow, journalReasons: jr, scores: scores);
    }
    // Consent is rechecked last, after every rebuild, so it is the freshest
    // read before dispatch.
    // The switch can go off while the chart reads run. Recheck right before
    // dispatch and rebuild without the journal line, so nothing is sent after
    // consent was withdrawn. (A flip to on is handled by the redo below.)
    if (jr && journalReasons == null && !await _journalReasonsOptIn()) {
      jr = false;
      inputs = await collectBriefingInputs(repo, period,
          now: effectiveNow, wallNow: wallNow, journalReasons: false, scores: scores);
    }
    // NOTHING TO SAY IS AN ANSWER. The evening sweep hands back an empty map on
    // any day where nothing was unusual for this user, which is most days. No
    // model is called — there is no question to ask — so nothing leaves the
    // device, and the "what was sent" screen has an empty payload to show
    // because the payload really was empty.
    if (period == BriefingPeriod.evening && inputs.isEmpty) {
      final b = Briefing(
        day: day,
        period: period,
        oneLiner: kNothingStoodOut,
        breakdownMd: '',
        generatedAtMs: (wallNow ?? effectiveNow).millisecondsSinceEpoch,
        inputs: const {},
        lang: lang,
        vitalsOnly: !scores,
      );
      return _commit(b, inputs);
    }
    // Where the request goes, read in the same synchronous run as the request
    // itself (postChat reads the config before its first await): a provider
    // switched while the model is answering must not relabel this briefing.
    final sentTo = briefingEndpointOf(config);
    final sentModel = config.model;
    final raw = await (complete ??
        (({required String system, required String user}) =>
            CoachEngine.completeText(
                config: config, system: system, user: user)))(
      system: briefingSystemPrompt(period, scores: scores, lang: lang),
      user: buildBriefingUserPrompt(period, day, inputs, tod),
    );
    if (raw.trim().isEmpty) {
      throw CoachException('Empty response from provider.');
    }
    final parsed = parseBriefingResponse(raw);
    final b = Briefing(
      day: day,
      period: period,
      oneLiner: parsed.oneLiner,
      breakdownMd: parsed.breakdownMd,
      generatedAtMs: (wallNow ?? effectiveNow).millisecondsSinceEpoch,
      inputs: inputs,
      endpoint: sentTo,
      model: sentModel,
      lang: lang,
      journalReasons: period == BriefingPeriod.morning ? jr : null,
      vitalsOnly: !scores,
      promptFormat: kBriefingPromptFormat,
    );
    // Flipped while the model was answering: this note was built under the
    // old mode. Redo once under the new one; never store it as is.
    if (!retried && scores == await VitalsOnlyMode.stored()) {
      return generate(period, now: now, wallNow: wallNow, retried: true);
    }
    // The opt-in flipped while the model was answering: this note was built
    // under the old setting. Redo it once under the new one. A second flip is
    // stored as is: it carries the setting it was built under, so the next
    // read sees it as stale.
    if (!retried &&
        journalReasons == null &&
        period == BriefingPeriod.morning &&
        await _journalReasonsOptIn() != jr) {
      // The redo is a bonus: if it throws, keep the note already paid for. It
      // carries its own marker, so the next read treats it as stale.
      try {
        return await generate(period,
            now: now, wallNow: wallNow, retried: true);
      } catch (e) {
        debugPrint('[ai] journal-flip redo failed, keeping first note: $e');
      }
    }
    return _commit(b, inputs);
  }

  /// The one write path for model results and empty sweeps alike. An older
  /// request must not overwrite a newer note (any language), nor a complete
  /// same-language briefing with a provisional one.
  Briefing _commit(Briefing b, Map<String, dynamic> inputs) {
    final cur = BriefingStore.readAnyLanguage(b.period, day: b.day);
    if (cur != null) {
      if (cur.generatedAtMs > b.generatedAtMs) return cur;
      if ((cur.lang ?? 'en') == b.lang &&
          briefingIsProvisional(inputs) &&
          !briefingIsProvisional(cur.inputs)) {
        return cur;
      }
    }
    BriefingStore.write(b);
    return b;
  }
}

Future<String> _headlessLanguage() async {
  try {
    return await LocaleController.presentationLanguageCode();
  } catch (_) {
    return 'en';
  }
}

Future<bool> _journalReasonsOptIn() async {
  try {
    return (await AiPrefs.load()).journalReasons;
  } catch (_) {
    return false;
  }
}
