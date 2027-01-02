// Opt-in Auto Wake window — pure policy, serialization and onset detection.
//
// MVP scope (maintainer feedback on OpenStrap/edge#1544): max-sleep mode for
// free days only. There is deliberately no floor, no one-off "latest tonight"
// and no workday latest-time mode yet. The strap always holds a real
// SET_ALARM: the emergency fallback before a trusted onset, then the computed
// deadline once onset is accepted. The existing Smart Wake early-buzz path may
// only call runAlarm(); it never moves or cancels the strap's fallback.
//
// Zero Flutter, BLE or SQLite imports here. The runtime wiring lives in
// lib/state/auto_wake_runtime.dart and lib/state/wake_context.dart.

import 'dart:convert';
import 'dart:math' as math;

import '../data/day_label.dart' show dayLabelOf;

/// SharedPreferences keys. `kAutoWakeConfigKey` travels in backups; the two
/// night-state keys are in `kPrefsNotBackedUp` in data/backup_extras.dart.
const String kAutoWakeConfigKey = 'alarm.auto_wake_config';
const String kAutoWakeActivePlanKey = 'auto_wake.active_plan';
const String kAutoWakeSpentNightKey = 'auto_wake.spent_night';

const int kAutoWakeConfigVersion = 1;
const int kAutoWakeActivePlanVersion = 1;

/// Explicit 8 h fallback when no personal sleep need has been learned yet.
/// Always reported with [AutoWakeSleepNeed.isEstimate] = true, never silently
/// passed off as the user's own need (AGENTS.md §3.3).
const int kAutoWakeDefaultSleepNeedMin = 480;
const int kAutoWakeMinSleepNeedMin = 360;
const int kAutoWakeMaxSleepMinMinutes = 480; // 8 h
const int kAutoWakeMaxSleepMaxMinutes = 720; // 12 h
const int kAutoWakeMaxSleepStepMinutes = 15;

/// The light-sleep window is capped at 30 min when the deadline is capped, and
/// never squeezed below 5 min (same constants as the design doc).
const int kAutoWakeCappedWindowMinutes = 30;
const int kAutoWakeMinWindowMinutes = 5;

/// False-onset discard: getting back up before 90 min restores the fallback.
const Duration kAutoWakeKeepPlanAfter = Duration(minutes: 90);

/// Do not send a past or imminent SET_ALARM; leave the current fallback arm.
const Duration kAutoWakeArmSafety = Duration(minutes: 5);

const int _kEveryDayMask = 0x7F; // bits 0..6 = Mon..Sun

/// The single MVP Auto Wake rule (max sleep for free days). No hidden defaults:
/// every field is nullable until the user explicitly picks it, and `isComplete`
/// gates enabling/arming.
class AutoWakeConfig {
  final int version;
  final bool enabled;
  final int weekdaysMask; // bit 0=Mon..6=Sun (same as AlarmItem)
  final int? emergencyHour; // 0..23
  final int? emergencyMinute; // 0..59
  final int? maxSleepMinutes; // e.g. 480..720, required
  final int? smartWindowMinutes; // 0/15/30/45/60, required choice

  const AutoWakeConfig({
    this.version = kAutoWakeConfigVersion,
    this.enabled = false,
    this.weekdaysMask = 0,
    this.emergencyHour,
    this.emergencyMinute,
    this.maxSleepMinutes,
    this.smartWindowMinutes,
  });

  static const AutoWakeConfig defaults = AutoWakeConfig();

  bool get hasValidEmergencyTime =>
      emergencyHour != null &&
      emergencyHour! >= 0 &&
      emergencyHour! <= 23 &&
      emergencyMinute != null &&
      emergencyMinute! >= 0 &&
      emergencyMinute! <= 59;

  bool get hasValidMaxSleep =>
      maxSleepMinutes != null &&
      maxSleepMinutes! >= kAutoWakeMinSleepNeedMin &&
      maxSleepMinutes! <= 24 * 60;

  bool get hasValidSmartWindow =>
      smartWindowMinutes != null &&
      smartWindowMinutes! >= 0 &&
      smartWindowMinutes! <= 120;

  /// Complete enough to enable and arm. Incomplete configs can never arm.
  bool get isComplete =>
      (weekdaysMask & _kEveryDayMask) != 0 &&
      hasValidEmergencyTime &&
      hasValidMaxSleep &&
      hasValidSmartWindow;

  /// Strictly opt-in: off unless explicitly enabled AND complete.
  bool get isEffective => enabled && isComplete;

  bool isActiveOnWeekday(int weekday) =>
      weekday >= 1 &&
      weekday <= 7 &&
      ((weekdaysMask >> (weekday - 1)) & 1) == 1;

  AutoWakeConfig copyWith({
    int? version,
    bool? enabled,
    int? weekdaysMask,
    int? emergencyHour,
    int? emergencyMinute,
    int? maxSleepMinutes,
    int? smartWindowMinutes,
  }) => AutoWakeConfig(
    version: version ?? this.version,
    enabled: enabled ?? this.enabled,
    weekdaysMask: weekdaysMask ?? this.weekdaysMask,
    emergencyHour: emergencyHour ?? this.emergencyHour,
    emergencyMinute: emergencyMinute ?? this.emergencyMinute,
    maxSleepMinutes: maxSleepMinutes ?? this.maxSleepMinutes,
    smartWindowMinutes: smartWindowMinutes ?? this.smartWindowMinutes,
  );

  Map<String, dynamic> toJson() => {
    'version': version,
    'enabled': enabled,
    'weekdaysMask': weekdaysMask & _kEveryDayMask,
    'emergencyHour': emergencyHour,
    'emergencyMinute': emergencyMinute,
    'maxSleepMinutes': maxSleepMinutes,
    'smartWindowMinutes': smartWindowMinutes,
  };

  factory AutoWakeConfig.fromJson(Map<String, dynamic> json) {
    final version = _asInt(json['version']) ?? kAutoWakeConfigVersion;
    if (version != kAutoWakeConfigVersion) return AutoWakeConfig.defaults;
    final parsed = AutoWakeConfig(
      version: version,
      enabled: json['enabled'] == true,
      weekdaysMask: (_asInt(json['weekdaysMask']) ?? 0) & _kEveryDayMask,
      emergencyHour: _asInt(json['emergencyHour']),
      emergencyMinute: _asInt(json['emergencyMinute']),
      maxSleepMinutes: _asInt(json['maxSleepMinutes']),
      smartWindowMinutes: _asInt(json['smartWindowMinutes']),
    );
    // A corrupted/incomplete stored rule must never come up enabled.
    return parsed.enabled && !parsed.isComplete
        ? parsed.copyWith(enabled: false)
        : parsed;
  }

  /// Parse the stored JSON, or null when it is absent or malformed.
  static AutoWakeConfig? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final map = decoded.cast<String, dynamic>();
      final version = _asInt(map['version']) ?? kAutoWakeConfigVersion;
      if (version != kAutoWakeConfigVersion) return null;
      return AutoWakeConfig.fromJson(map);
    } catch (_) {
      return null;
    }
  }

  String encode() => jsonEncode(toJson());

  @override
  bool operator ==(Object other) =>
      other is AutoWakeConfig &&
      other.version == version &&
      other.enabled == enabled &&
      other.weekdaysMask == weekdaysMask &&
      other.emergencyHour == emergencyHour &&
      other.emergencyMinute == emergencyMinute &&
      other.maxSleepMinutes == maxSleepMinutes &&
      other.smartWindowMinutes == smartWindowMinutes;

  @override
  int get hashCode => Object.hash(
    version,
    enabled,
    weekdaysMask,
    emergencyHour,
    emergencyMinute,
    maxSleepMinutes,
    smartWindowMinutes,
  );

  @override
  String toString() =>
      'AutoWakeConfig(v$version, enabled: $enabled, mask: $weekdaysMask, '
      'emergency: $emergencyHour:$emergencyMinute, maxSleep: $maxSleepMinutes, '
      'smart: $smartWindowMinutes)';
}

/// The sleep need used for tonight's plan, with an explicit honesty flag when
/// the 8 h fallback is used instead of a learned personal need.
class AutoWakeSleepNeed {
  final int minutes;
  final bool isEstimate;

  const AutoWakeSleepNeed({required this.minutes, required this.isEstimate});

  @override
  bool operator ==(Object other) =>
      other is AutoWakeSleepNeed &&
      other.minutes == minutes &&
      other.isEstimate == isEstimate;

  @override
  int get hashCode => Object.hash(minutes, isEstimate);

  @override
  String toString() =>
      'AutoWakeSleepNeed($minutes min${isEstimate ? ', estimate' : ''})';
}

/// Resolve a learned `sleep_need_min` value into tonight's need. Anything
/// missing/non-finite/non-positive abstains to the explicit 8 h estimate.
AutoWakeSleepNeed resolveAutoWakeSleepNeed(double? learnedMinutes) {
  if (learnedMinutes != null && learnedMinutes.isFinite && learnedMinutes > 0) {
    return AutoWakeSleepNeed(
      minutes: learnedMinutes.round(),
      isEstimate: false,
    );
  }
  return const AutoWakeSleepNeed(
    minutes: kAutoWakeDefaultSleepNeedMin,
    isEstimate: true,
  );
}

/// One 1-minute aggregate of `decoded_onehz` (HR + accelerometer).
class AutoWakeMinuteBucket {
  /// Unix seconds at the start of the minute (`(rec_ts / 60) * 60`).
  final int minTs;
  final int n;
  final double hrMean;
  final double accelDev;
  final double accelVar;

  const AutoWakeMinuteBucket({
    required this.minTs,
    required this.n,
    required this.hrMean,
    required this.accelDev,
    required this.accelVar,
  });

  /// Parse one SQL aggregate row; null when a field is missing/non-numeric.
  static AutoWakeMinuteBucket? tryFromRow(Map<String, Object?> row) {
    final ts = _asInt(row['min_ts']);
    final n = _asInt(row['n']);
    final hr = _asDouble(row['hr_mean']);
    final dev = _asDouble(row['accel_dev']);
    final variance = _asDouble(row['accel_var']);
    if (ts == null ||
        n == null ||
        hr == null ||
        dev == null ||
        variance == null) {
      return null;
    }
    return AutoWakeMinuteBucket(
      minTs: ts,
      n: n,
      hrMean: hr,
      accelDev: dev,
      accelVar: variance,
    );
  }
}

/// Person's recent resting HR from trailing nights, or null unless at least
/// three valid nights exist. Never invents a default resting HR.
double? autoWakePersonalRhr(List<double> trailingRhr) {
  final valid = [
    for (final v in trailingRhr)
      if (v.isFinite && v > 0) v,
  ];
  if (valid.length < 3) return null;
  return _median(valid);
}

/// Accepted retrospective sleep onset, plus whether the pre-onset hour
/// contained clear awake evidence and no data gap > 10 min.
class AutoWakeOnset {
  final DateTime onset;
  final bool trusted;

  const AutoWakeOnset({required this.onset, required this.trusted});

  @override
  bool operator ==(Object other) =>
      other is AutoWakeOnset &&
      other.onset == onset &&
      other.trusted == trusted;

  @override
  int get hashCode => Object.hash(onset, trusted);

  @override
  String toString() =>
      'AutoWakeOnset(${onset.toIso8601String()}, trusted: $trusted)';
}

/// Retrospective onset detection over 1-minute HR + accelerometer buckets.
///
/// Evening/night gate: only buckets from [eveningStart] onward are considered
/// (afternoon naps excluded). A candidate is accepted only when a 20-minute
/// window has at least 16 valid minutes, no internal gap > 5 min, is >= 85%
/// immobile with max accel_dev < 0.14, and has calm low HR (personal RHR when
/// available, otherwise a >= 4 bpm drop from >= 15 pre-sleep awake minutes).
/// False onset (getting back up before 90 min) rejects the candidate and keeps
/// scanning. An untrusted candidate (no awake evidence before it) does not end
/// the scan either: a later trusted onset wins once the earlier still spell has
/// clearly ended. Missing/thin/ambiguous data returns null, never a guess.
AutoWakeOnset? detectSleepOnset(
  List<AutoWakeMinuteBucket> buckets, {
  double? personalRhr,
  required DateTime eveningStart,
  required DateTime now,
}) {
  final eveningSec = eveningStart.millisecondsSinceEpoch ~/ 1000;
  final nowSec = now.millisecondsSinceEpoch ~/ 1000;
  if (buckets.isEmpty || nowSec < eveningSec) return null;

  // One bucket per minute (SQL groups by the minute); invalid buckets are the
  // ones with fewer than 30 valid 1 Hz samples.
  final byMinute = <int, AutoWakeMinuteBucket>{};
  for (final b in buckets) {
    if (b.n < 30) continue;
    if (b.minTs < eveningSec || b.minTs > nowSec) continue;
    byMinute[b.minTs] = b;
  }
  if (byMinute.length < 16) return null;
  final valid = byMinute.values.toList()
    ..sort((a, b) => a.minTs.compareTo(b.minTs));

  final rhr = personalRhr != null && personalRhr.isFinite && personalRhr > 0
      ? personalRhr
      : null;

  AutoWakeOnset? untrusted;
  var lastSpellSec = 0;
  for (var i = 0; i < valid.length; i++) {
    final t = valid[i].minTs;
    final tEnd = t + 20 * 60;

    // 20 consecutive minutes starting at t.
    final window = <AutoWakeMinuteBucket>[];
    for (var j = i; j < valid.length; j++) {
      final b = valid[j];
      if (b.minTs >= tEnd) break;
      window.add(b);
    }
    if (window.length < 16) continue;

    // No internal data gap > 5 min.
    var gapTooBig = false;
    for (var j = 1; j < window.length; j++) {
      if (window[j].minTs - window[j - 1].minTs > 5 * 60) {
        gapTooBig = true;
        break;
      }
    }
    if (gapTooBig) continue;

    // Immobility: >= 85% of valid minutes still, and no large movement.
    var still = 0;
    var maxDev = 0.0;
    for (final b in window) {
      if (b.accelDev < 0.05 && b.accelVar < 0.004) still++;
      if (b.accelDev > maxDev) maxDev = b.accelDev;
    }
    if (maxDev >= 0.14) continue;
    if (still * 100 < window.length * 85) continue;

    // Calm low HR.
    final hrs = [for (final b in window) b.hrMean];
    final medianHr = _median(hrs);
    if (rhr != null) {
      if (medianHr > rhr + 8.0) continue;
      if (_percentile(hrs, 0.90) > rhr + 16.0) continue;
    } else {
      final preSleep = [
        for (final b in valid)
          if (b.minTs >= eveningSec && b.minTs < t) b,
      ];
      // Never invent a resting HR: require enough real awake data first.
      if (preSleep.length < 15) continue;
      final awakeHr = _median([for (final b in preSleep) b.hrMean]);
      if (medianHr > awakeHr - 4.0) continue;
    }

    // False-onset / got-back-up guard: sustained wakefulness in the next
    // 90 min rejects this candidate and keeps scanning for a later one.
    // Report the first still minute inside the qualifying window as the onset:
    // the 20-minute window tolerates up to 15% movement, so its start can sit
    // a minute or two before the person actually settled.
    final onsetSec = window
        .firstWhere((b) => b.accelDev < 0.05 && b.accelVar < 0.004)
        .minTs;
    if (_gotBackUpAfter(valid, onsetSec, nowSec, rhr)) continue;

    final candidate = AutoWakeOnset(
      onset: DateTime.fromMillisecondsSinceEpoch(onsetSec * 1000),
      trusted: _onsetIsTrusted(valid, onsetSec, rhr),
    );
    if (candidate.trusted &&
        (untrusted == null ||
            _stillSpellEnded(valid, lastSpellSec, onsetSec, rhr))) {
      return candidate;
    }
    // Wake evidence only counts after the latest still spell we passed over.
    untrusted ??= candidate;
    lastSpellSec = onsetSec;
  }
  return untrusted;
}

bool _isAwake(AutoWakeMinuteBucket b, double? rhr) =>
    b.accelDev >= 0.08 ||
    b.accelVar >= 0.015 ||
    (rhr != null && b.hrMean >= rhr + 12.0);

/// >= 30 awake minutes within some 60-minute span between the two onsets. A
/// shorter night waking (e.g. after a late reconnect in mid-sleep) must not
/// turn into a new bedtime and push the wake time later.
bool _stillSpellEnded(
  List<AutoWakeMinuteBucket> valid,
  int fromSec,
  int toSec,
  double? rhr,
) {
  final awake = [
    for (final b in valid)
      if (b.minTs > fromSec && b.minTs < toSec && _isAwake(b, rhr)) b.minTs,
  ];
  for (var i = 29; i < awake.length; i++) {
    if (awake[i] - awake[i - 29] < 60 * 60) return true;
  }
  return false;
}

bool _onsetIsTrusted(
  List<AutoWakeMinuteBucket> valid,
  int onsetSec,
  double? rhr,
) {
  final start = onsetSec - 60 * 60;
  final pre = [
    for (final b in valid)
      if (b.minTs >= start && b.minTs < onsetSec) b,
  ];
  if (pre.isEmpty) return false;

  // No data gap > 10 min immediately before onset. A missing stretch in the
  // prior hour or a hole right before t means we cannot trust the onset.
  for (var i = 1; i < pre.length; i++) {
    if (pre[i].minTs - pre[i - 1].minTs > 10 * 60) return false;
  }
  if (onsetSec - pre.last.minTs > 10 * 60) return false;

  return pre.where((b) => _isAwake(b, rhr)).length >= 10;
}

/// Whether the data shows the person got back up after this particular onset.
/// Used to re-check a stored plan independently of which candidate
/// [detectSleepOnset] currently returns.
bool autoWakeOnsetDisproved(
  List<AutoWakeMinuteBucket> buckets, {
  required int onsetSec,
  required DateTime now,
  double? personalRhr,
}) {
  final valid = [
    for (final b in buckets)
      if (b.n >= 30) b,
  ]..sort((a, b) => a.minTs.compareTo(b.minTs));
  return _gotBackUpAfter(
    valid,
    onsetSec,
    now.millisecondsSinceEpoch ~/ 1000,
    personalRhr != null && personalRhr.isFinite && personalRhr > 0
        ? personalRhr
        : null,
  );
}

bool _gotBackUpAfter(
  List<AutoWakeMinuteBucket> valid,
  int onsetSec,
  int nowSec,
  double? rhr,
) {
  final start = onsetSec + 20 * 60;
  final end = math.min(nowSec, onsetSec + kAutoWakeKeepPlanAfter.inSeconds);
  if (end <= start) return false;

  final span = [
    for (final b in valid)
      if (b.minTs >= start && b.minTs <= end) b,
  ];
  if (span.length < 10) return false;

  // >= 10 sustained wake minutes in any 15-min span.
  for (var i = 0; i < span.length; i++) {
    final anchor = span[i].minTs;
    final spanEnd = anchor + 15 * 60;
    var wake = 0;
    for (var j = i; j < span.length; j++) {
      final b = span[j];
      if (b.minTs >= spanEnd) break;
      final sustained =
          b.accelDev >= 0.10 && (rhr == null || b.hrMean >= rhr + 15.0);
      if (sustained) wake++;
    }
    if (wake >= 10) return true;
  }
  return false;
}

/// Result of the pure plan math: the earliest allowed wake, the deadline
/// actually armed on the strap, and the light-sleep window opening.
class AutoWakeComputedPlan {
  final DateTime onset;
  final bool trusted;
  final DateTime emergencyAt;
  final DateTime earliest;
  final DateTime deadline;
  final DateTime windowStart;
  final int sleepNeedMin;
  final bool sleepNeedIsEstimate;
  final int maxSleepMinutes;
  final int smartWindowMinutes;

  const AutoWakeComputedPlan({
    required this.onset,
    required this.trusted,
    required this.emergencyAt,
    required this.earliest,
    required this.deadline,
    required this.windowStart,
    required this.sleepNeedMin,
    required this.sleepNeedIsEstimate,
    required this.maxSleepMinutes,
    required this.smartWindowMinutes,
  });

  @override
  String toString() =>
      'AutoWakeComputedPlan(onset: $onset, trusted: $trusted, '
      'deadline: $deadline, window: $windowStart, emergency: $emergencyAt)';
}

/// Pure plan math for the single max-sleep mode.
///
/// - `earliest = onset + sleepNeedMin`
/// - `rawDeadline = earliest + smartWindowMinutes`
/// - A trusted onset is capped by `onset + maxSleepMinutes`.
/// - An untrusted onset holds the emergency fallback (`deadline = emergencyAt`)
///   and never re-arms early: the caller must not lock/re-arm an untrusted
///   plan.
/// - When capped, the light-sleep window keeps up to 30 min before the
///   deadline, never squeezed below 5 min; with smart wake off the window is
///   the deadline itself.
AutoWakeComputedPlan computeAutoWakePlan({
  required DateTime onset,
  required bool trusted,
  required int sleepNeedMin,
  required bool sleepNeedIsEstimate,
  required DateTime emergencyAt,
  required int maxSleepMinutes,
  required int smartWindowMinutes,
}) {
  final earliest = onset.add(Duration(minutes: sleepNeedMin));
  final rawDeadline = earliest.add(Duration(minutes: smartWindowMinutes));
  if (!trusted) {
    // An untrusted onset must never move the strap at all: it holds the
    // emergency fallback (no early-buzz window before a trusted onset).
    return AutoWakeComputedPlan(
      onset: onset,
      trusted: false,
      emergencyAt: emergencyAt,
      earliest: earliest,
      deadline: emergencyAt,
      windowStart: emergencyAt,
      sleepNeedMin: sleepNeedMin,
      sleepNeedIsEstimate: sleepNeedIsEstimate,
      maxSleepMinutes: maxSleepMinutes,
      smartWindowMinutes: smartWindowMinutes,
    );
  }
  final cap = onset.add(Duration(minutes: maxSleepMinutes));
  final deadline = rawDeadline.isBefore(cap) ? rawDeadline : cap;

  late final DateTime windowStart;
  if (smartWindowMinutes > 0) {
    final cappedWin = math.min(
      smartWindowMinutes,
      kAutoWakeCappedWindowMinutes,
    );
    final capStart = deadline.subtract(Duration(minutes: cappedWin));
    var ws = earliest.isBefore(capStart) ? earliest : capStart;
    final latestStart = deadline.subtract(
      const Duration(minutes: kAutoWakeMinWindowMinutes),
    );
    if (ws.isAfter(latestStart)) ws = latestStart;
    if (ws.isAfter(deadline)) ws = deadline;
    windowStart = ws;
  } else {
    windowStart = deadline;
  }

  return AutoWakeComputedPlan(
    onset: onset,
    trusted: trusted,
    emergencyAt: emergencyAt,
    earliest: earliest,
    deadline: deadline,
    windowStart: windowStart,
    sleepNeedMin: sleepNeedMin,
    sleepNeedIsEstimate: sleepNeedIsEstimate,
    maxSleepMinutes: maxSleepMinutes,
    smartWindowMinutes: smartWindowMinutes,
  );
}

/// Safety sanity guard: a deadline at or within 5 minutes of now must not send
/// a past/imminent SET_ALARM; the currently armed fallback stays in place.
bool autoWakeDeadlineIsArmable(DateTime deadline, DateTime now) =>
    deadline.isAfter(now.add(kAutoWakeArmSafety));

/// The wake morning of the overnight cycle containing [now]: before local noon
/// it is today's morning, from noon onward it is tomorrow's morning (same
/// noon-to-noon window as [alarmArmsTonight]).
DateTime autoWakeMorningOf(DateTime now) {
  final local = now.isUtc ? now.toLocal() : now;
  return local.hour < 12
      ? DateTime(local.year, local.month, local.day)
      : DateTime(local.year, local.month, local.day + 1);
}

/// Local 20:00 on the evening before [wakeMorning] — onset scanning starts
/// here, excluding afternoon naps.
DateTime autoWakeEveningStartFor(DateTime wakeMorning) =>
    DateTime(wakeMorning.year, wakeMorning.month, wakeMorning.day - 1, 20, 0);

DateTime autoWakeEmergencyInstant(AutoWakeConfig config, DateTime wakeMorning) {
  if (!config.hasValidEmergencyTime) {
    throw ArgumentError('Auto Wake emergency time is not set');
  }
  return DateTime(
    wakeMorning.year,
    wakeMorning.month,
    wakeMorning.day,
    config.emergencyHour!,
    config.emergencyMinute!,
  );
}

/// Local `YYYY-MM-DD` label of the wake morning.
String autoWakeNightLabel(DateTime wakeMorning) => dayLabelOf(wakeMorning);

/// Noon-to-noon night label of a concrete wake instant: a morning alarm belongs
/// to that morning's night; an evening alarm belongs to the next morning's
/// night. Used to mark a night spent when any alarm fires.
String autoWakeAlarmNightLabel(DateTime instant) {
  final local = instant.isUtc ? instant.toLocal() : instant;
  return local.hour < 12
      ? dayLabelOf(local)
      : dayLabelOf(DateTime(local.year, local.month, local.day + 1));
}

/// Local `YYYY-MM-DD` calendar date of the wake that fired, used to mark that
/// morning spent. Unlike [autoWakeAlarmNightLabel]'s noon-to-noon identity
/// this is the same date the resolver keys Auto Wake mornings by, so an
/// afternoon fixed alarm (e.g. a 15:00 nap alarm) or a 13:00 fallback spends
/// only its own day and can never consume the next morning's Auto Wake.
String autoWakeSpentNightLabel(DateTime instant) {
  final local = instant.isUtc ? instant.toLocal() : instant;
  return dayLabelOf(local);
}

/// Strict local midnight parse of a `YYYY-MM-DD` label.
DateTime? autoWakeParseDayLabel(String? label) {
  if (label == null || label.length != 10) return null;
  final parts = label.split('-');
  if (parts.length != 3) return null;
  final y = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  final d = int.tryParse(parts[2]);
  if (y == null || m == null || d == null) return null;
  final dt = DateTime(y, m, d);
  if (dt.year != y || dt.month != m || dt.day != d) return null;
  return dt;
}

/// Persisted state for tonight's accepted plan, bound to the band it was
/// armed for. Ephemeral/local-only (never travels in backups).
class AutoWakeActivePlan {
  final int version;
  final String nightDayLabel; // local wake morning label
  final int onsetTsSec;
  final bool trusted;
  final int windowStartEpoch; // unix seconds
  final int deadlineEpoch; // unix seconds
  final int emergencyEpoch; // unix seconds
  final int sleepNeedMin;
  final bool sleepNeedIsEstimate;
  final String? armedRemoteId;
  final bool rearmedToDeadline;

  const AutoWakeActivePlan({
    this.version = kAutoWakeActivePlanVersion,
    required this.nightDayLabel,
    required this.onsetTsSec,
    required this.trusted,
    required this.windowStartEpoch,
    required this.deadlineEpoch,
    required this.emergencyEpoch,
    required this.sleepNeedMin,
    required this.sleepNeedIsEstimate,
    this.armedRemoteId,
    this.rearmedToDeadline = false,
  });

  DateTime get onset => DateTime.fromMillisecondsSinceEpoch(onsetTsSec * 1000);
  DateTime get deadline =>
      DateTime.fromMillisecondsSinceEpoch(deadlineEpoch * 1000);
  DateTime get windowStart =>
      DateTime.fromMillisecondsSinceEpoch(windowStartEpoch * 1000);
  DateTime get emergency =>
      DateTime.fromMillisecondsSinceEpoch(emergencyEpoch * 1000);

  AutoWakeActivePlan copyWith({
    int? version,
    String? nightDayLabel,
    int? onsetTsSec,
    bool? trusted,
    int? windowStartEpoch,
    int? deadlineEpoch,
    int? emergencyEpoch,
    int? sleepNeedMin,
    bool? sleepNeedIsEstimate,
    String? armedRemoteId,
    bool? rearmedToDeadline,
  }) => AutoWakeActivePlan(
    version: version ?? this.version,
    nightDayLabel: nightDayLabel ?? this.nightDayLabel,
    onsetTsSec: onsetTsSec ?? this.onsetTsSec,
    trusted: trusted ?? this.trusted,
    windowStartEpoch: windowStartEpoch ?? this.windowStartEpoch,
    deadlineEpoch: deadlineEpoch ?? this.deadlineEpoch,
    emergencyEpoch: emergencyEpoch ?? this.emergencyEpoch,
    sleepNeedMin: sleepNeedMin ?? this.sleepNeedMin,
    sleepNeedIsEstimate: sleepNeedIsEstimate ?? this.sleepNeedIsEstimate,
    armedRemoteId: armedRemoteId ?? this.armedRemoteId,
    rearmedToDeadline: rearmedToDeadline ?? this.rearmedToDeadline,
  );

  Map<String, dynamic> toJson() => {
    'version': version,
    'nightDayLabel': nightDayLabel,
    'onsetTsSec': onsetTsSec,
    'trusted': trusted,
    'windowStartEpoch': windowStartEpoch,
    'deadlineEpoch': deadlineEpoch,
    'emergencyEpoch': emergencyEpoch,
    'sleepNeedMin': sleepNeedMin,
    'sleepNeedIsEstimate': sleepNeedIsEstimate,
    'armedRemoteId': armedRemoteId,
    'rearmedToDeadline': rearmedToDeadline,
  };

  static AutoWakeActivePlan? tryFromJson(Map<String, dynamic> json) {
    final version = _asInt(json['version']) ?? kAutoWakeActivePlanVersion;
    if (version != kAutoWakeActivePlanVersion) return null;
    final label = json['nightDayLabel'];
    final onset = _asInt(json['onsetTsSec']);
    final trusted = json['trusted'];
    final windowStart = _asInt(json['windowStartEpoch']);
    final deadline = _asInt(json['deadlineEpoch']);
    final emergency = _asInt(json['emergencyEpoch']);
    final sleepNeed = _asInt(json['sleepNeedMin']);
    final estimate = json['sleepNeedIsEstimate'];
    if (label is! String ||
        autoWakeParseDayLabel(label) == null ||
        onset == null ||
        onset <= 0 ||
        trusted is! bool ||
        windowStart == null ||
        windowStart <= 0 ||
        deadline == null ||
        deadline <= 0 ||
        emergency == null ||
        emergency <= 0 ||
        sleepNeed == null ||
        sleepNeed <= 0 ||
        estimate is! bool) {
      return null;
    }
    final owner = json['armedRemoteId'];
    if (owner != null && owner is! String) return null;
    return AutoWakeActivePlan(
      version: version,
      nightDayLabel: label,
      onsetTsSec: onset,
      trusted: trusted,
      windowStartEpoch: windowStart,
      deadlineEpoch: deadline,
      emergencyEpoch: emergency,
      sleepNeedMin: sleepNeed,
      sleepNeedIsEstimate: estimate,
      armedRemoteId: owner as String?,
      rearmedToDeadline: json['rearmedToDeadline'] == true,
    );
  }

  static AutoWakeActivePlan? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return tryFromJson(decoded.cast<String, dynamic>());
    } catch (_) {
      return null;
    }
  }

  String encode() => jsonEncode(toJson());

  /// True when both plans describe the same computed arm target (ignores the
  /// bookkeeping `rearmedToDeadline` flag).
  bool sameWindowAs(AutoWakeActivePlan other) =>
      nightDayLabel == other.nightDayLabel &&
      onsetTsSec == other.onsetTsSec &&
      trusted == other.trusted &&
      windowStartEpoch == other.windowStartEpoch &&
      deadlineEpoch == other.deadlineEpoch &&
      emergencyEpoch == other.emergencyEpoch &&
      sleepNeedMin == other.sleepNeedMin &&
      sleepNeedIsEstimate == other.sleepNeedIsEstimate &&
      armedRemoteId == other.armedRemoteId;

  @override
  bool operator ==(Object other) =>
      other is AutoWakeActivePlan &&
      sameWindowAs(other) &&
      rearmedToDeadline == other.rearmedToDeadline;

  @override
  int get hashCode => Object.hash(
    nightDayLabel,
    onsetTsSec,
    trusted,
    windowStartEpoch,
    deadlineEpoch,
    emergencyEpoch,
    sleepNeedMin,
    sleepNeedIsEstimate,
    armedRemoteId,
    rearmedToDeadline,
  );

  @override
  String toString() =>
      'AutoWakeActivePlan($nightDayLabel, onset: '
      '${DateTime.fromMillisecondsSinceEpoch(onsetTsSec * 1000)}, '
      'deadline: ${DateTime.fromMillisecondsSinceEpoch(deadlineEpoch * 1000)}, '
      'rearmed: $rearmedToDeadline)';
}

double _median(List<double> xs) {
  final sorted = [...xs]..sort();
  final mid = sorted.length ~/ 2;
  return sorted.length.isOdd
      ? sorted[mid]
      : (sorted[mid - 1] + sorted[mid]) / 2.0;
}

double _percentile(List<double> xs, double p) {
  final sorted = [...xs]..sort();
  final idx = ((sorted.length * p).ceil() - 1).clamp(0, sorted.length - 1);
  return sorted[idx];
}

int? _asInt(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  return null;
}

double? _asDouble(Object? v) {
  if (v is num) {
    final d = v.toDouble();
    return d.isFinite ? d : null;
  }
  return null;
}
