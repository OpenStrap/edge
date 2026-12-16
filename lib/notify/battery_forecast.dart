// battery_forecast.dart — will the band still be alive when you wake up?
//
// WHY THIS EXISTS
// A band that dies at 03:00 does not cost you a battery bar; it costs the whole
// night. Sleep is the one block this app cannot reconstruct from anything else:
// no nocturnal HRV, no sleep stages, no recovery score in the morning, and a
// hole in the rolling baselines that quietly degrades every baseline-relative
// metric for days afterwards. The band already reports battery every few
// minutes and we already persist it (`band_battery`), so the information needed
// to say "charge it now" at dinner time has been sitting on disk unused.
//
// WHAT THIS IS NOT
// It is not a fuel gauge and it does not model the pack. It answers one narrow
// question — at the rate you have ACTUALLY been discharging over the last few
// hours, where do you land at wake time? — and it abstains loudly the moment
// that question is not answerable. A wrong "you're fine" is worse than silence,
// because silence still lets the user look at the battery number themselves.
//
// ESTIMATOR
// Theil–Sen: the median of all pairwise slopes (Theil 1950; Sen 1968). Chosen
// over least squares because the input is quantised percentage points sampled
// at irregular intervals, so a single stuck or rounded reading drags an OLS fit
// noticeably; the median of slopes ignores it. It also degrades honestly — with
// too few points the median is simply not computed and we abstain.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../state/clock_format.dart' show formatClockOf;

/// One battery observation from `band_battery`.
class BatterySample {
  const BatterySample({
    required this.tsSec,
    required this.pct,
    required this.charging,
    required this.resolutionPct,
    this.physicalBandId,
    this.firmwareVersion,
  });

  /// Unix seconds (the table's `ts`).
  final int tsSec;

  /// Battery percentage 0–100 (the table's `battery_pct`).
  final double pct;

  /// True while on the charger; null means no charging state was observed.
  final bool? charging;

  /// Stored protocol gauge step; null legacy rows end the discharge run.
  final double? resolutionPct;
  final String? physicalBandId;
  final String? firmwareVersion;
}

/// Why a forecast could not be made. Mirrors the analytics convention of a
/// machine-readable note rather than a silent null.
class ForecastNote {
  static const charging = 'charging';
  static const notDraining = 'not_draining';
  static const rateImplausible = 'rate_implausible';

  /// `need_history:have=H,need=N` — same shape as the analytics cold-start
  /// note, so the two read alike in logs and diagnostics.
  static String needHistory(int have, int need) =>
      'need_history:have=$have,need=$need';

  /// `need_span:have=Hm,need=Nm` — enough samples, but over too short a window
  /// to trust a slope through them.
  static String needSpan(Duration have, Duration need) =>
      'need_span:have=${have.inMinutes}m,need=${need.inMinutes}m';
}

/// The forecast. Every numeric field is null when unknown — never a guess.
class BatteryForecast {
  const BatteryForecast({
    required this.samplesUsed,
    required this.spanUsed,
    this.drainPctPerHour,
    this.currentPct,
    this.predictedPctAtWake,
    this.predictedEmptyAt,
    this.note,
  });

  /// Abstention with a reason and no numbers.
  const BatteryForecast.abstain(
    String reason, {
    this.samplesUsed = 0,
    this.spanUsed = Duration.zero,
  }) : drainPctPerHour = null,
       currentPct = null,
       predictedPctAtWake = null,
       predictedEmptyAt = null,
       note = reason;

  /// Readings that fed the fit. When the run has tenths readings, only those
  /// count.
  final int samplesUsed;

  /// Time from the oldest to the newest of those readings.
  final Duration spanUsed;

  /// Percentage points lost per hour. Always > 0 when present.
  final double? drainPctPerHour;

  /// Level of the anchor reading. The anchor is the newest tenths reading in
  /// the run, or the newest reading when the run has no tenths reading.
  final double? currentPct;

  /// Where the current rate lands at the wake time passed in. May be negative —
  /// that is meaningful ("it runs out well before then") and is deliberately not
  /// clamped to zero, so callers can see the size of the shortfall.
  final double? predictedPctAtWake;

  /// When the current rate reaches 0%.
  final DateTime? predictedEmptyAt;

  /// Abstention reason, or null on a usable forecast.
  final String? note;

  bool get isUsable => drainPctPerHour != null;
}

/// Pure, I/O-free battery projection. No database, no clock of its own — the
/// caller passes `now`, which is what makes every branch testable.
class BatteryForecaster {
  // Fit-policy owner: four points over two hours reject short quantised
  // runs; measured event gaps p50=1141 s, p95=6817 s mean sparse runs must
  // abstain (battery_measured_cadence.json). The 25 points/h ceiling is a
  // reset/artefact safety policy, not a measured typical discharge rate.
  const BatteryForecaster({
    this.minSamples = 4,
    this.minSpan = const Duration(hours: 2),
    this.maxSampleAge = defaultMaxSampleAge,
    this.maxPlausibleDrainPctPerHour = 25.0,
    this.reservePct = defaultReservePct,
  });

  /// The default [reservePct], named so [describe] can test the same number the
  /// trigger did without the two drifting.
  // Alert-policy owner: 5 points is an explicit safety reserve, not an
  // inferred battery measurement (battery_forecast_test.dart).
  static const double defaultReservePct = 5.0;
  // Lookback owner: export windows contain up to 662 rows per 48 h
  // (measured from a band export kept outside the repo).
  // 48 h is a policy horizon, not a measured discharge-cycle duration.
  static const defaultMaxSampleAge = Duration(hours: 48);
  // Coverage owner: export event gaps p95=6817 s, p99=13124 s;
  // two hours accepts the former and abstains across the latter.
  static const batteryUsageMaxGap = Duration(hours: 2);
  // Freshness owner: live polls are scheduled every 300 s; 30 min permits
  // six missed polls. Replay counts actual stale abstentions, not event age.
  static const maxReadingAge = Duration(minutes: 30);

  /// Fewer points than this and the median slope is not meaningful.
  final int minSamples;

  /// A slope through samples spanning less than this is dominated by the 1%
  /// quantisation of the reading itself.
  final Duration minSpan;

  /// Ignore anything older — a week-old discharge rate says nothing about
  /// tonight's, and wear patterns change.
  final Duration maxSampleAge;

  /// Above this, treat the slope as an artefact (a pack reset, a bad sample,
  /// a firmware quirk) rather than a real discharge rate.
  final double maxPlausibleDrainPctPerHour;

  /// Land above this and we call it survivable. Not zero: a band at 1% has
  /// effectively already failed, and the estimate has real error bars.
  final double reservePct;

  /// Project the battery forward to [wakeAt].
  ///
  /// [samples] may be in any order and may span charge cycles; only the CURRENT
  /// uninterrupted discharge run is used, because a rate measured across a
  /// charge is not a rate at all.
  BatteryForecast forecast({
    required List<BatterySample> samples,
    required DateTime now,
    required DateTime wakeAt,
    required String? physicalBandId,
    Duration maxReadingAge = BatteryForecaster.maxReadingAge,
  }) {
    if (physicalBandId == null || physicalBandId.trim().isEmpty) {
      return const BatteryForecast.abstain('unknown_band');
    }
    final nowSec = now.millisecondsSinceEpoch ~/ 1000;
    final oldestAllowed = nowSec - maxSampleAge.inSeconds;
    final fresh = [
      for (final s in samples)
        if (s.tsSec >= oldestAllowed &&
            s.pct.isFinite &&
            s.pct >= 0 &&
            s.pct <= 100)
          s,
    ]..sort((a, b) => b.tsSec.compareTo(a.tsSec));
    final run = <BatterySample>[];
    // Highest reference level seen for each gauge step. An older reading is
    // checked against every entry with the tolerance for that pair of steps.
    final levels = <double, double>{};
    for (var i = 0; i < fresh.length;) {
      final group = <BatterySample>[fresh[i++]];
      while (i < fresh.length && fresh[i].tsSec == group.first.tsSec) {
        group.add(fresh[i++]);
      }
      if (run.isEmpty &&
          group.any(
            (s) => s.physicalBandId == physicalBandId && s.tsSec > nowSec,
          )) {
        return const BatteryForecast.abstain('stale_reading');
      }
      if (group.first.tsSec > nowSec) {
        continue;
      }
      var conflict = false;
      for (final a in group) {
        for (final b in group) {
          if (a.physicalBandId != b.physicalBandId ||
              a.firmwareVersion != b.firmwareVersion ||
              (a.charging == true) != (b.charging == true) ||
              a.resolutionPct == null ||
              b.resolutionPct == null ||
              (a.pct - b.pct).abs() >
                  _tolerance(a.resolutionPct!, b.resolutionPct!)) {
            conflict = true;
          }
        }
      }
      if (conflict) {
        break;
      }
      group.sort((a, b) {
        final step = a.resolutionPct!.compareTo(b.resolutionPct!);
        return step != 0 ? step : a.pct.compareTo(b.pct);
      });
      final s = group.first;
      if (s.physicalBandId != physicalBandId ||
          s.resolutionPct == null ||
          !s.resolutionPct!.isFinite ||
          s.resolutionPct! <= 0) {
        break;
      }
      if (s.charging == true) {
        if (run.isEmpty) {
          return const BatteryForecast.abstain(ForecastNote.charging);
        }
        break;
      }
      if (run.isNotEmpty &&
          (run.last.tsSec - s.tsSec > batteryUsageMaxGap.inSeconds ||
              run.last.firmwareVersion != s.firmwareVersion)) {
        break;
      }
      if (levels.entries.any(
        (e) => s.pct < e.value - _tolerance(s.resolutionPct!, e.key),
      )) {
        break;
      }
      run.add(s);
      final level = _medianOfTail(run);
      levels.update(
        s.resolutionPct!,
        (old) => math.max(old, level),
        ifAbsent: () => level,
      );
    }
    if (run.isEmpty) {
      return BatteryForecast.abstain(ForecastNote.needHistory(0, minSamples));
    }
    final fine = run.where((s) => s.resolutionPct! < 1).toList();
    final fit = fine.isEmpty ? run : fine;
    final anchor = fit.first;
    if (nowSec - run.first.tsSec > maxReadingAge.inSeconds ||
        nowSec - anchor.tsSec > batteryUsageMaxGap.inSeconds) {
      return const BatteryForecast.abstain('stale_reading');
    }
    if (fit.length < minSamples) {
      return BatteryForecast.abstain(
        ForecastNote.needHistory(fit.length, minSamples),
        samplesUsed: fit.length,
      );
    }

    final span = Duration(seconds: fit.first.tsSec - fit.last.tsSec);
    if (span < minSpan) {
      return BatteryForecast.abstain(
        ForecastNote.needSpan(span, minSpan),
        samplesUsed: fit.length,
        spanUsed: span,
      );
    }

    final rate = _theilSenDrainPctPerHour(fit);
    if (rate == null || rate <= 0) {
      return BatteryForecast.abstain(
        ForecastNote.notDraining,
        samplesUsed: fit.length,
        spanUsed: span,
      );
    }
    if (rate > maxPlausibleDrainPctPerHour) {
      return BatteryForecast.abstain(
        ForecastNote.rateImplausible,
        samplesUsed: fit.length,
        spanUsed: span,
      );
    }

    final currentPct = fit.first.pct;
    // Count down from when the anchor was READ, not from `now`. The anchor can
    // be up to [batteryUsageMaxGap] old while newer whole-percent polls keep
    // the run fresh, and the band drained for all of that time.
    final sampledAt = DateTime.fromMillisecondsSinceEpoch(
      fit.first.tsSec * 1000,
      isUtc: now.isUtc,
    );
    final hoursToWake = wakeAt.difference(sampledAt).inSeconds / 3600.0;
    final predicted = currentPct - rate * hoursToWake;
    final hoursToEmpty = currentPct / rate;

    return BatteryForecast(
      samplesUsed: fit.length,
      spanUsed: span,
      drainPctPerHour: rate,
      currentPct: currentPct,
      predictedPctAtWake: predicted,
      predictedEmptyAt: sampledAt.add(
        Duration(seconds: (hoursToEmpty * 3600).round()),
      ),
    );
  }

  /// True when this forecast says the band does not make it to wake with the
  /// reserve intact. False for a usable forecast that survives — and false for
  /// an abstention, because "we don't know" must never alarm.
  bool willNotSurvive(BatteryForecast f) {
    final p = f.predictedPctAtWake;
    return p != null && p <= reservePct;
  }

  // Gauge tolerance owner: noncharging poll/event pairs within 300 s were
  // offset by p5=-0.9, p99=0.8, max=1.7 points, with a low outlier at -9.4
  // (battery_measured_cadence.json). Mixed 2.0 covers all but that tail, and
  // a reading past it ends the run. Same-step 1.0 is the spec's jitter budget.
  // Mixed boundary is pinned by battery_forecast_test.dart.
  static double _tolerance(double a, double b) => a == b ? 1.0 : 2.0;

  /// Median of the last up-to-3 accepted samples in the run, used as the
  /// reference level for charge detection. With two samples it returns the
  /// lower one, so one raised reading cannot end the run.
  static double _medianOfTail(List<BatterySample> run) {
    final tail = run.length <= 3
        ? [for (final s in run) s.pct]
        : [for (final s in run.sublist(run.length - 3)) s.pct];
    tail.sort();
    final mid = tail.length ~/ 2;
    return tail.length.isOdd ? tail[mid] : tail[mid - 1];
  }

  /// Median of all pairwise slopes, in percentage points lost per hour.
  /// Positive means discharging. Null when no pair is far enough apart in time
  /// to give a finite slope.
  static double? _theilSenDrainPctPerHour(List<BatterySample> run) {
    final slopes = Float64List(run.length * (run.length - 1) ~/ 2);
    var m = 0;
    for (var i = 0; i < run.length; i++) {
      for (var j = i + 1; j < run.length; j++) {
        final dtHours = (run[i].tsSec - run[j].tsSec) / 3600.0;
        if (dtHours.abs() < _minPairHours) continue;
        // run[i] is newer than run[j]; discharging ⇒ pct fell ⇒ positive rate.
        slopes[m++] = (run[j].pct - run[i].pct) / dtHours;
      }
    }
    if (m == 0) return null;
    final mid = m ~/ 2;
    final hi = _select(slopes, m, mid);
    if (m.isOdd) return hi;
    // After selection everything before [mid] is <= slopes[mid].
    var lo = double.negativeInfinity;
    for (var i = 0; i < mid; i++) {
      if (slopes[i] > lo) lo = slopes[i];
    }
    return (lo + hi) / 2.0;
  }

  /// Value that would sit at index [k] if the first [n] entries of [a] were
  /// sorted (Hoare quickselect, in place). Finding the median this way is far
  /// cheaper than sorting ~80k slopes on the UI isolate.
  @visibleForTesting
  static double selectKth(Float64List a, int n, int k) => _select(a, n, k);

  static double _select(Float64List a, int n, int k) {
    var lo = 0, hi = n - 1;
    while (lo < hi) {
      final pivot = a[(lo + hi) >> 1];
      var i = lo, j = hi;
      while (i <= j) {
        while (a[i] < pivot) {
          i++;
        }
        while (a[j] > pivot) {
          j--;
        }
        if (i <= j) {
          final t = a[i];
          a[i] = a[j];
          a[j] = t;
          i++;
          j--;
        }
      }
      if (k <= j) {
        hi = j;
      } else if (k >= i) {
        lo = i;
      } else {
        break;
      }
    }
    return a[k];
  }

  /// Pairs closer together than this produce a slope dominated by quantisation
  /// (1% over 30 s reads as 120%/h), so they are excluded from the median.
  // Pair separation owner: whole-percent quantisation over 15 min is
  // 4 points/h; this is a conservative fit policy, not measured band cadence.
  static const double _minPairHours = 0.25;

  /// The next occurrence of the user's wake time (quiet-hours end), as a local
  /// DateTime. Minutes-from-midnight in, absolute instant out — kept here so
  /// the wrap-past-midnight arithmetic is unit-tested rather than inlined at
  /// the call site.
  ///
  /// Rolls to tomorrow via the DateTime CONSTRUCTOR, never `add(Duration(days:
  /// 1))`. A Duration is absolute elapsed time, so across a DST boundary
  /// "+24 h" lands an hour either side of the wall-clock time the user actually
  /// set — which would then skew hours-to-wake and the projection built on it.
  /// The constructor normalises a day overflow (day 32 → the 1st) while keeping
  /// the wall-clock hour fixed, which is the property that matters here.
  static DateTime nextWakeTime(DateTime now, int wakeMinuteOfDay) {
    final h = wakeMinuteOfDay ~/ 60;
    final m = wakeMinuteOfDay % 60;
    final today = DateTime(now.year, now.month, now.day, h, m);
    if (today.isAfter(now)) return today;
    return DateTime(now.year, now.month, now.day + 1, h, m);
  }

  /// True when [nowMinuteOfDay] sits in the run-up to bedtime.
  ///
  /// The warning is only worth firing while it is still ACTIONABLE — you are
  /// awake, near a charger, and have time to act. Telling someone at 02:00 that
  /// their band died an hour ago is a notification that wakes them for nothing;
  /// telling them at 09:00 that tonight might be tight is noise they will have
  /// forgotten by evening. Both ends of the window matter, and the arithmetic
  /// wraps midnight (a 01:00 bedtime means a 21:00–01:00 window), which is
  /// exactly the kind of thing worth a test rather than an inline expression.
  static bool inEveningWindow(
    int nowMinuteOfDay,
    int bedtimeMinuteOfDay, {
    int leadMinutes = 240,
  }) {
    const day = 1440;
    final start = (bedtimeMinuteOfDay - leadMinutes) % day;
    final end = bedtimeMinuteOfDay % day;
    if (start == end) return true; // a full-day lead — degenerate but defined
    return start < end
        ? (nowMinuteOfDay >= start && nowMinuteOfDay < end)
        : (nowMinuteOfDay >= start || nowMinuteOfDay < end);
  }

  /// Human-readable one-liner for the notification body. Kept next to the model
  /// so the numbers and the words can never drift apart.
  /// The "before you wake" clause is CONDITIONAL on the forecast actually
  /// saying so, rather than assumed. Today the only caller gates on
  /// [willNotSurvive] first, so the claim happens to hold — but a function
  /// whose text asserts an invariant it never checks is one refactor away from
  /// lying, and a UI surface showing a survivable forecast is the obvious next
  /// caller. Check it here instead of relying on where it is called from.
  ///
  /// Middle branch: the trigger is [willNotSurvive], i.e. the level at wake vs
  /// [reservePct] — but the text only tested the 0% instant, so every alert
  /// landing in (0, reserve] read "it runs out around 08:30, after your usual
  /// wake time" under the title "Charge your strap before bed". The user read
  /// the body, didn't charge, and lost the night. The body now tests the same
  /// thing the trigger did.
  static String describe(
    BatteryForecast f, {
    required DateTime wakeAt,
    double reservePct = defaultReservePct,
  }) {
    final rate = f.drainPctPerHour;
    final pct = f.currentPct;
    final empty = f.predictedEmptyAt;
    if (rate == null || pct == null || empty == null) return '';
    final head =
        'At ${rate.toStringAsFixed(1)}%/h it runs out around '
        '${formatClockOf(empty)}';
    if (empty.isBefore(wakeAt)) {
      return '$head — before you wake. Charge it now to keep tonight\'s sleep.';
    }
    final atWake = f.predictedPctAtWake;
    if (atWake != null && atWake <= reservePct) {
      return '$head, just after your usual wake time — about '
          '${atWake.round()}% left when you get up. Charge it now to keep '
          'tonight\'s sleep.';
    }
    return '$head, after your usual wake time.';
  }

  /// Whole hours remaining at the current rate, for compact UI. Null when the
  /// forecast abstained.
  static int? hoursRemaining(BatteryForecast f, DateTime now) {
    final empty = f.predictedEmptyAt;
    if (empty == null) return null;
    return math.max(0, empty.difference(now).inMinutes) ~/ 60;
  }
}
