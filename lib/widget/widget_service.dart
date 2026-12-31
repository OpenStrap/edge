// Widget bridge — writes a small snapshot of today's metrics into the shared App
// Group so the iOS WidgetKit extension (and Android widget) can render them with
// no network. Called whenever the app loads /today or finishes a sync. The widget
// process reads these keys; it never runs Dart.
//
// The App Group id MUST match the one set in Xcode (Runner + widget targets) and
// in the Swift suite name. See guides/IOS_INSTALLATION.md.

import 'dart:math' show min;
import 'package:flutter/foundation.dart';
import 'package:home_widget/home_widget.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Color, Locale;

import '../data/day_label.dart' show calendarDaysBetween, todayLabel;
import '../l10n/app_localizations.dart';
import '../l10n/decimal_text.dart';
import '../l10n/display_text.dart';
import '../state/locale_controller.dart';
import '../state/vitals_only.dart';
import '../data/local_repository.dart';
import '../models/metric.dart';
import '../models/payloads.dart';
import '../ui2/baseline_gauge.dart' show baselineNights, usualZ;
import '../ui2/charts.dart' show Hypnogram, SleepStage;
import '../ui2/screens/home_screen.dart'
    show readinessBand, sleepStagesOf, unsettledNightNote;
import '../ui2/sleep_ring_model.dart';
import '../ui2/theme.dart' show P;
import '../ui2/trend.dart' show Side, UsualRange, kUsualMinDays, usualWord;

class WidgetService {
  static const _platform = MethodChannel('openstrap/ios_config');

  /// Fallback App Group id. iOS builds read the configured value from Info.plist.
  static const String fallbackAppGroupId = String.fromEnvironment(
    'APP_GROUP_IDENTIFIER',
    defaultValue: 'group.com.example.openstrap',
  );
  static String appGroupId = fallbackAppGroupId;

  /// WidgetKit "kind" (Swift) / Android provider class name.
  static const String _iOSName = 'OpenStrapWidget';

  /// WidgetKit "kind" for the lock-screen Band Battery widget (Swift).
  static const String _batteryIOSName = 'OpenStrapBatteryWidget';
  static const String _androidName = 'OpenStrapWidgetProvider';

  /// Android provider class for the Band Battery widget.
  static const String _batteryAndroidName = 'OpenStrapBatteryWidgetProvider';

  /// The other two faces on the same snapshot: last night's sleep, and the
  /// overnight autonomic pair (HRV + resting HR). They read the keys [push]
  /// writes, so they reload with it — a widget left holding yesterday because
  /// nobody told it to re-read is the failure this list exists to stop.
  static const List<(String?, String)> _snapshotWidgets = [
    (_iOSName, _androidName),
    ('OpenStrapSleepWidget', 'SleepWidgetProvider'),
    ('OpenStrapOvernightWidget', 'OvernightWidgetProvider'),
    // Today's Vitals only tile (Resting HR · HRV · Sleep).
    ('OpenStrapVitalsWidget', 'VitalsWidgetProvider'),
  ];

  static Future<void> _reloadSnapshotWidgets() async {
    for (final (ios, android) in _snapshotWidgets) {
      await HomeWidget.updateWidget(iOSName: ios, androidName: android);
    }
  }

  static bool _inited = false;
  static Future<void> init() async {
    if (_inited) return;
    try {
      final configured = await _platform.invokeMethod<String>(
        'appGroupIdentifier',
      );
      if (configured != null && configured.isNotEmpty) {
        appGroupId = configured;
      }
      await HomeWidget.setAppGroupId(appGroupId);
      _inited = true;
    } catch (_) {
      /* platform without widgets — ignore */
    }
  }

  /// Rebuild the snapshot from the derived store and publish it.
  ///
  /// THE entry point — [push] is the writer underneath. Call it on the one
  /// signal that changes what the widget should say: a completed derivation.
  /// It had exactly one caller left (the iOS BGTask); the foreground caller was
  /// `today_screen.dart`'s fetch, which was deleted with the old UI, so on
  /// Android nothing refreshed the home widget, the Watch mirror or the Siri
  /// intents at all — they answered with whatever the last BGTask wake wrote.
  ///
  /// Best-effort; never throws into the caller.
  static Future<void> refresh(LocalRepository? repo) async {
    if (repo == null) return;
    try {
      final t = TodayData.fromJson(await repo.getToday());
      // The usual ranges the resting HR and HRV rings are read against: the
      // same block Home's Vitals only tile reads (today's day heart bundle).
      Map<String, dynamic>? baselines;
      var baselinesFailed = false;
      try {
        final day = t.status?.todayDay ?? todayLabel();
        baselines = ((await repo.getDayHeart(day))['baselines'] as Map?)
            ?.cast<String, dynamic>();
      } catch (_) {
        // Unknown, not empty: the rings say the comparison is unavailable.
        baselinesFailed = true;
      }
      // The night's stage totals, for the Vitals widget's sleep ring split by
      // stage as Home draws it. The night Home reads them from.
      SleepStageMin? stages;
      final night = t.status?.overnightDay ?? t.status?.todayDay;
      try {
        if (night != null) {
          stages = sleepStagesOf(await repo.getDaySleepV2(night));
        }
      } catch (_) {/* no split: the ring is one colour, as on Home */}
      // The nights before this one, for the average time asleep the Vitals
      // only sleep ring reads against (the same read Home makes).
      List<double>? sleepNights;
      var sleepNightsFailed = false;
      try {
        sleepNights = await repo.sleepNightsBefore(
            night ?? todayLabel(), kSleepAverageWindow);
      } catch (_) {
        // Unknown, not zero nights: no false "0 of 14".
        sleepNightsFailed = true;
      }
      await push(t,
          baselines: baselines,
          baselinesFailed: baselinesFailed,
          sleepStages: stages,
          sleepNights: sleepNights,
          sleepNightsFailed: sleepNightsFailed,
          vitalsOnly: await VitalsOnlyMode.stored());
    } catch (_) {/* the widget is a mirror; it must never break its source */}
  }

  /// True when [t] is describing a day that is more than one calendar day
  /// behind [now] — i.e. the app has not derived anything for over 24 h and the
  /// numbers are not "today's" by any reading.
  ///
  /// LAST NIGHT'S sleep shown during today is NOT stale: that is the normal
  /// state of every metric here until the next night lands, which is why this
  /// allows a one-day lag rather than demanding an exact match. Returns false
  /// when the payload carries no status block — an unknown age is not a claim
  /// of staleness.
  @visibleForTesting
  static bool isStale(TodayData t, {DateTime? now}) {
    final s = t.status;
    if (s == null) return false;
    final day = _parseDay(_snapshotDay(s));
    if (day == null) return false;
    // Counted in calendar days, not elapsed hours: across a spring-forward
    // night two local midnights are only 47 h apart, which floors to one day
    // and kept a two-day-old snapshot looking fresh for a whole extra day.
    return calendarDaysBetween(day, now ?? DateTime.now()) > 1;
  }

  /// The newest day the snapshot has numbers for. A held-over night can be
  /// days old while today's activity is current; [_heldOverWhy] already
  /// refuses that night's figures.
  static String? _snapshotDay(TodayStatus? s) {
    final night = s?.overnightDay, activity = s?.activityDay;
    if (night == null || activity == null) {
      return night ?? activity ?? s?.todayDay;
    }
    return activity.compareTo(night) > 0 ? activity : night;
  }

  /// 'yyyy-mm-dd' → local midnight. Null for anything else.
  static DateTime? _parseDay(String? label) {
    if (label == null) return null;
    final p = label.split('-');
    if (p.length != 3) return null;
    final y = int.tryParse(p[0]), m = int.tryParse(p[1]), d = int.tryParse(p[2]);
    if (y == null || m == null || d == null) return null;
    return DateTime(y, m, d);
  }

  /// Fingerprint of the last snapshot that fully landed (all keys + reload +
  /// Watch sync). The change gate below — same pattern as [pushBattery]'s
  /// caller — because push() runs after EVERY derive pass, and an unchanged
  /// snapshot was still ~15 binder calls, a native widget re-render broadcast,
  /// and a WCSession transfer. `updated_at` is deliberately excluded: it is
  /// write-time metadata, and any genuinely new data moves at least one value.
  static String? _lastPushFingerprint;

  /// The keys the change gate fingerprints, IN ORDER. Documentation AND the
  /// test hook: `test/battery_audit_policy_test.dart` asserts every key
  /// [push] writes appears here, because a written-but-unfingerprinted key
  /// silently freezes until its value changes by accident. Keep both sides
  /// in lockstep when adding a key.
  @visibleForTesting
  static const List<String> fingerprintKeyOrder = [
    'statusDay',
    'has_data',
    'readiness',
    'readiness_tier',
    'readiness_band',
    'hrv',
    'hrv_baseline',
    'strain',
    'sleep_min',
    'sleep_need_min',
    'rhr',
    'sleep_efficiency',
    'overnight_why',
    'coach_line',
    'ring_recovery_state',
    'ring_recovery_value',
    'ring_recovery_sub',
    'ring_recovery_why',
    'ring_recovery_frac',
    'ring_strain_state',
    'ring_strain_value',
    'ring_strain_sub',
    'ring_strain_why',
    'ring_strain_frac',
    'ring_sleep_state',
    'ring_sleep_value',
    'ring_sleep_sub',
    'ring_sleep_why',
    'ring_sleep_frac',
    'ring_rhr_state',
    'ring_rhr_value',
    'ring_rhr_sub',
    'ring_rhr_why',
    'ring_rhr_frac',
    'ring_hrv_state',
    'ring_hrv_value',
    'ring_hrv_sub',
    'ring_hrv_why',
    'ring_hrv_frac',
    'ring_rhr_gauge',
    'ring_rhr_z',
    'ring_rhr_lo',
    'ring_rhr_hi',
    'ring_rhr_dashes',
    'ring_hrv_gauge',
    'ring_hrv_z',
    'ring_hrv_lo',
    'ring_hrv_hi',
    'ring_hrv_dashes',
    'ring_sleep_arcs',
    'ring_sleep_tile_sub',
    'ring_sleep_tile_frac',
    'ring_sleep_tile_dashes',
    'vitals_only',
    // 'updated_at' deliberately absent: write-time metadata. Any genuinely
    // new data moves at least one fingerprinted value.
  ];

  /// Serializes overlapping [push] calls (app resume, post-derive, background
  /// wake all fire it unawaited with no lock of their own) so their ~20
  /// sequential per-key platform-channel writes never interleave into a
  /// snapshot that mixes fields from two different TodayData instances.
  /// ponytail: a single static future chain, not per-key locking — fine
  /// since every call writes the same key set and the last call's data
  /// should win outright, not merge with an in-flight one.
  static Future<void> _pushChain = Future.value();

  /// Push the latest snapshot and trigger a widget reload. Best-effort; never
  /// throws into the caller. Sentinels: ints use -1 / strings use '' for "no data".
  ///
  /// [baselines] is the day's personal `baselines` block (resting_hr / hrv),
  /// which the resting HR and HRV rings are read against. Without it they
  /// show the reading and how many nights the usual range still needs.
  ///
  /// [sleepStages] splits the Vitals widget's sleep ring by stage.
  ///
  /// [sleepNights] are the minutes asleep on the nights before this one: the
  /// average the Vitals widget's sleep ring is read against, and the main
  /// widgets' too when [vitalsOnly] is on (Settings › Vitals only), in place
  /// of the sleep need.
  ///
  /// [baselinesFailed] / [sleepNightsFailed] mean that read threw: the rings
  /// keep the reading and say the comparison is unavailable instead of
  /// counting nights from zero.
  static Future<void> push(TodayData t,
      {Map<String, dynamic>? baselines,
      bool baselinesFailed = false,
      SleepStageMin? sleepStages,
      List<double>? sleepNights,
      bool sleepNightsFailed = false,
      bool vitalsOnly = false}) {
    final next = _pushChain.then((_) => _pushInternal(t, baselines,
        sleepStages, sleepNights ?? const [], vitalsOnly,
        baselinesFailed: baselinesFailed,
        sleepNightsFailed: sleepNightsFailed));
    _pushChain = next;
    return next;
  }

  static Future<void> _pushInternal(
      TodayData t,
      Map<String, dynamic>? baselines,
      SleepStageMin? sleepStages,
      List<double> sleepNights,
      bool vitalsOnly,
      {bool baselinesFailed = false,
      bool sleepNightsFailed = false}) async {
    try {
      await init();
      // WHICH NIGHT IS THIS. `getToday` holds the last night that scored over
      // until today's settles, so every morning before the first sync the
      // overnight block belongs to the night BEFORE last. Home refuses those
      // numbers rather than printing them in the today slot (`overnightMetric`
      // in lib/ui2/screens/home_screen.dart) — a figure in the today slot is
      // read as today's before any caption under it is, and that is even truer
      // on a home screen than in the app. So the same refusal happens here, and
      // the reason travels in the numbers' place.
      final heldWhy = _heldOverWhy(t.status);
      Metric ov(Metric m) => heldWhy == null ? m : Metric(note: heldWhy);

      final readiness = ov(t.readiness);
      // The DAY's strain, not the night's — Home does not refuse it either
      // (home_screen.dart: `strain: metricOf(d('strain'))`).
      final s = t.strain;
      final sleep = ov(t.sleepDuration);
      final need = t.sleepNeed;
      final eff = ov(t.sleepEfficiency);
      final rhr = ov(t.restingHr);
      final hrv = heldWhy == null ? t.hrv : null;
      // The widget, Watch and Siri never run Dart, so every word they show
      // from this snapshot is translated here, in the language the app is set
      // to (read from the saved setting when this runs headless).
      final l = await _l10n();
      String tr(String s) => localizedText(l, s);

      // has_data is the ONE flag every native reader gates on (the WidgetKit
      // home + lock-screen widgets, the Watch mirror, the Siri intents), and it
      // is the only way this side can say "don't show a number" to any of them.
      // A snapshot the app KNOWS is over a day old must not sit on a lock
      // screen looking current — the widget's own no-data state is the honest
      // answer, and the alternative is a readiness score from last week with
      // nothing on it to say so.
      Future<void> setI(String k, int v) =>
          HomeWidget.saveWidgetData<int>(k, v);

      // Resolve every value first — the change gate below needs the WHOLE
      // snapshot before it decides anything. has_data is the ONE flag every
      // native reader gates on (the WidgetKit home + lock-screen widgets, the
      // Watch mirror, the Siri intents); a snapshot the app KNOWS is over a
      // day old must not sit on a lock screen looking current.
      final hasData = !t.isEmpty && !isStale(t);
      // Headline composite Readiness — the Recovery ring on Home.
      // Settings › Vitals only: the scores stay calculated and stored, but
      // none of them is published. Every native reader (both widgets, the
      // Watch, Siri) gets the "no score" value, and the main widget and the
      // Watch draw their vitals face off `vitals_only`.
      final rv = vitalsOnly || readiness.isEmpty ? null : readiness.value;
      final readinessInt = rv == null ? -1 : rv.round();
      final band = readinessBand(rv, l);
      final tier = band.tier;
      final bandLabel = tier < 0 ? '' : band.label;
      final hrvV = hrv == null ? -1 : hrv.rmssd.round();
      final hrvBase = hrv?.baseline == null ? -1 : hrv!.baseline!.round();
      final strainV = vitalsOnly || s.isEmpty ? -1.0 : s.value!.toDouble();
      final sleepMin = sleep.isEmpty ? -1 : sleep.value!.round();
      final needMin = vitalsOnly || need.isEmpty ? -1 : need.value!.round();
      final rhrV = rhr.isEmpty ? -1 : rhr.value!.round();
      final effMin = eff.isEmpty ? -1 : eff.value!.round();
      final overnightWhy = heldWhy == null ? '' : tr(heldWhy);
      // The coach line is the day's plan or a strain target: Home drops
      // "Today's plan" in Vitals only, so the wrist does too.
      final coachLine = vitalsOnly ? '' : _coachLine(t.coach, l);
      // The day this snapshot describes leads the fingerprint — the SAME
      // field `isStale` reads. Without it, two consecutive days with
      // identical rounded metrics produce the same fingerprint, the push is
      // skipped, `updated_at` never advances, and the native `fresh` check
      // (updatedAt + 26 h) flips to "No recent data" on day 2 despite a
      // clean current-day sync. Including it guarantees a new day always
      // pushes while keeping the within-day skip that is the point of the
      // gate.
      final statusDay = _snapshotDay(t.status) ?? '';

      // THE THREE HOME RINGS, RESOLVED HERE. Recovery · Strain · Sleep, the
      // same trio and the same four states as `RingTrio` on Home. Resolved in
      // Dart rather than three times in Swift, Kotlin and Watch Swift for the
      // reason `readiness_tier` already exists: a rule copied into four build
      // targets is four rules.
      // A provisional night rides the calibrating state, which every native
      // reader already draws muted: the number, greyed, "Finishing up". The
      // Watch and Siri read the bare `readiness` int and keep -1 until final.
      final provisional =
          rv == null && !vitalsOnly ? t.provisionalReadinessScore : null;
      // THE NIGHT AGAINST YOUR AVERAGE: the Vitals widget's sleep ring always
      // (it mirrors Home's Vitals only tile), the other widgets' in Vitals
      // only. Under kUsualMinDays nights there is no average yet: the reading
      // on the dashed ring, counting the nights, as on Home.
      final avgMin = sleepAverageMin(sleepNights, minNights: kUsualMinDays);
      final avgModel = sleep.isEmpty || avgMin == null
          ? null
          : sleepRingVsAverage(
              durationMin: sleep.value!,
              stages: sleepStages,
              averageMin: avgMin);
      final avgHave = sleepNights.length.clamp(0, kUsualMinDays);
      final unavailable =
          l?.homeComparisonUnavailable ?? 'Comparison unavailable';
      final avgTile = sleep.isEmpty
          ? null
          : sleepNightsFailed
              ? _Ring('sleep',
                  value: _hm(sleep.value, l), sub: unavailable, frac: null)
          : avgModel == null
              ? _Ring('sleep',
                  state: 1,
                  value: _hm(sleep.value, l),
                  sub: l?.homeCalibratingNights(avgHave, kUsualMinDays) ??
                      '$avgHave of $kUsualMinDays nights',
                  frac: avgHave / kUsualMinDays,
                  dashes: kUsualMinDays)
              : _Ring('sleep',
                  value: _hm(sleep.value, l),
                  sub: l?.homeSleepPctOfAverageCompact(
                          avgModel.pct, _hm(avgModel.targetMin, l)) ??
                      '${avgModel.pct}% of ${_hm(avgModel.targetMin)} avg',
                  frac: min(1.0, avgModel.sweep));
      final rings = [
        // Vitals only: no recovery or strain ring at all. The slots go empty
        // (state 2, no words) and the main widget draws the vitals face.
        if (vitalsOnly) ...[
          _Ring.hidden('recovery'),
          _Ring.hidden('strain'),
        ] else ...[
        provisional != null
            ? _Ring('recovery',
                state: 1,
                value: '$provisional',
                sub: l?.homeRecoveryFinishingUp ?? 'Finishing up',
                frac: provisional / 100)
            : rv == null
            ? _gapRing('recovery', readiness, 'Not scored', l)
            : _Ring('recovery',
                value: '${rv.round()}',
                sub: band.label,
                frac: rv / 100),
        s.isEmpty
            // 0-21 is the scale's own ceiling, not a target invented here.
            ? _gapRing('strain', s, 'No strain', l, unit: 'days')
            : _Ring('strain',
                value: s.value!.toStringAsFixed(1),
                sub: l?.homeStrainOf21 ?? 'of 21',
                frac: s.value! / 21),
        ],
        sleep.isEmpty
            ? _gapRing('sleep', sleep, 'No sleep', l,
                fallbackWhy: unsettledNightNote(t.status?.overnightState) ??
                    'No night long enough to score was recorded.')
            // Vitals only: the Sleep and main widgets read the night against
            // your average, as Home does, never a need.
            : vitalsOnly
            ? avgTile!
            : _Ring('sleep',
                value: _hm(sleep.value, l),
                sub: needMin <= 0
                    ? tr('No target yet')
                    : (l?.supplementOutOf(_hm(need.value, l)) ??
                        'of ${_hm(need.value)}'),
                frac: needMin <= 0 || sleep.isEmpty
                    ? null
                    : sleep.value! / need.value!),
        // Home's Vitals only tile: Resting HR · HRV · Sleep (the sleep ring
        // above). Read by the Vitals widget, whatever the app's setting.
        _vitalRing('rhr', rhr, baselines?['resting_hr'], 'bpm',
            l?.homeNoRestingHr ?? 'No resting heart rate', l,
            readFailed: baselinesFailed),
        _vitalRing(
            'hrv',
            heldWhy != null
                ? Metric(note: heldWhy)
                : (hrv == null
                    ? Metric.empty
                    : Metric(value: hrv.rmssd, unit: 'ms')),
            baselines?['hrv'],
            'ms',
            l?.healthNoMetric('HRV') ?? 'No HRV',
            l,
            readFailed: baselinesFailed),
      ];

      // THE VITALS WIDGET'S SLEEP RING, as Home's Vitals only tile draws it:
      // the arc split by stage (Deep, REM, Light, then Awake, each its share
      // of the sweep), "99% of 7h 12m avg" under the number, a full lap an
      // average night. Its own sweep and bead count ride `ring_sleep_tile_*`,
      // because `ring_sleep_frac` is the need's when Vitals only is off.
      final sleepArcs = avgModel == null ? '' : _sleepArcs(avgModel);
      final sleepTileSub = avgTile?.sub ?? '';
      final sleepTileFrac = avgTile?.frac ?? -1.0;
      final sleepTileDashes = avgTile?.dashes ?? 0;

      // THE CHANGE GATE. push() runs after EVERY derive pass; an unchanged
      // snapshot still costs ~30 binder calls, a native widget re-render
      // broadcast and a WCSession transfer. The fingerprint covers EVERY key
      // written below — a key missing here is a key that silently freezes,
      // which already bit once inside this PR when #261 added ring_* /
      // sleep_efficiency to push() and the fingerprint did not know. When you
      // add a key above, add it HERE too. `updated_at` is deliberately
      // excluded: write-time metadata, and any genuinely new data moves at
      // least one value in the list.
      final fpValues = <Object>[
        // The calendar day too: native readers drop strain unless `updated_at`
        // is today, so a new day must push even when nothing else moved.
        '$statusDay/${todayLabel()}',
        hasData,
        readinessInt,
        tier,
        bandLabel,
        hrvV,
        hrvBase,
        strainV,
        sleepMin,
        needMin,
        rhrV,
        effMin,
        overnightWhy,
        coachLine,
        for (final r in rings) ...[r.state, r.value, r.sub, r.why, r.frac],
        for (final r in rings)
          if (_gaugeRings.contains(r.key)) ...[
            r.gauge,
            r.z,
            r.lo,
            r.hi,
            r.dashes,
          ],
        sleepArcs,
        sleepTileSub,
        sleepTileFrac,
        sleepTileDashes,
        vitalsOnly,
      ];
      assert(
        fpValues.length == fingerprintKeyOrder.length,
        'widget fingerprint out of sync with push() — add new keys to '
        'BOTH the writes above and fingerprintKeyOrder',
      );
      final fp = fpValues.join('|');
      if (fp == _lastPushFingerprint) return;

      await HomeWidget.saveWidgetData<bool>('has_data', hasData);
      await setI('readiness', readinessInt);
      await setI('readiness_tier', tier);
      await HomeWidget.saveWidgetData<String>('readiness_band', bandLabel);
      await setI('hrv', hrvV);
      await setI('hrv_baseline', hrvBase);
      await HomeWidget.saveWidgetData<double>('strain', strainV);
      await setI('sleep_min', sleepMin);
      await setI('sleep_need_min', needMin);
      await setI('rhr', rhrV);
      await setI('sleep_efficiency', effMin);
      await HomeWidget.saveWidgetData<String>('overnight_why', overnightWhy);
      await HomeWidget.saveWidgetData<String>('coach_line', coachLine);
      for (final r in rings) {
        await setI('ring_${r.key}_state', r.state);
        await HomeWidget.saveWidgetData<String>('ring_${r.key}_value', r.value);
        await HomeWidget.saveWidgetData<String>('ring_${r.key}_sub', r.sub);
        await HomeWidget.saveWidgetData<String>('ring_${r.key}_why', r.why);
        await HomeWidget.saveWidgetData<double>('ring_${r.key}_frac', r.frac);
        if (!_gaugeRings.contains(r.key)) continue;
        await setI('ring_${r.key}_gauge', r.gauge);
        await HomeWidget.saveWidgetData<double>('ring_${r.key}_z', r.z);
        await HomeWidget.saveWidgetData<String>('ring_${r.key}_lo', r.lo);
        await HomeWidget.saveWidgetData<String>('ring_${r.key}_hi', r.hi);
        await setI('ring_${r.key}_dashes', r.dashes);
      }
      await HomeWidget.saveWidgetData<String>('ring_sleep_arcs', sleepArcs);
      await HomeWidget.saveWidgetData<String>(
          'ring_sleep_tile_sub', sleepTileSub);
      await HomeWidget.saveWidgetData<double>(
          'ring_sleep_tile_frac', sleepTileFrac);
      await setI('ring_sleep_tile_dashes', sleepTileDashes);
      await HomeWidget.saveWidgetData<bool>('vitals_only', vitalsOnly);
      await setI('updated_at', DateTime.now().millisecondsSinceEpoch ~/ 1000);

      await _reloadSnapshotWidgets();
      await _syncWatch();
      // Only after everything landed — a mid-write failure must retry on the
      // next push, not be remembered as done. The Watch leg is best-effort:
      // `_syncWatch` always resolves and WatchBridge uses updateApplicationContext
      // (WCSession re-delivers the latest state on reconnect), so a transient
      // WCSession failure self-heals on the next push — and the day-in-fingerprint
      // above guarantees a push at least once per day.
      _lastPushFingerprint = fp;
    } catch (_) {
      /* widgets unavailable / not configured yet — ignore */
    }
  }

  /// Blank the App Group snapshot — home widget, lock-screen battery widget,
  /// Watch mirror and the Siri intents all read it.
  ///
  /// Part of "Delete everything". These surfaces never run Dart, so nothing
  /// else can correct them: without this the home screen kept showing the
  /// readiness, sleep and HRV of a database that no longer existed, and the
  /// Watch kept mirroring it, indefinitely.
  ///
  /// `has_data: false` is the one flag every native reader gates on, so it
  /// alone is sufficient — the rest is cleared so no stale value survives to be
  /// read by some future reader that forgets to check the flag.
  static Future<void> clear() async {
    try {
      await init();
      // The change gate must not swallow the first push after a wipe.
      _lastPushFingerprint = null;
      await HomeWidget.saveWidgetData<bool>('has_data', false);
      for (final k in const [
        'readiness',
        'readiness_tier',
        'hrv',
        'hrv_baseline',
        'sleep_min',
        'sleep_need_min',
        'sleep_efficiency',
        'rhr',
        'batt_pct',
        // A Siri "enable tomorrow's alarm" request pending before the wipe
        // is not one we still owe anybody either.
        'enable_tomorrow_alarm_weekday',
        'enable_tomorrow_alarm_requested_at',
      ]) {
        await HomeWidget.saveWidgetData<int>(k, -1);
      }
      await HomeWidget.saveWidgetData<double>('strain', -1.0);
      // The three resolved home rings. `state: 2` with no reason and no arc is
      // the honest shape of a wiped database — not a ring reporting zero.
      for (final r in const ['recovery', 'strain', 'sleep', 'rhr', 'hrv']) {
        await HomeWidget.saveWidgetData<int>('ring_${r}_state', 2);
        await HomeWidget.saveWidgetData<double>('ring_${r}_frac', -1.0);
        for (final f in const ['value', 'sub', 'why']) {
          await HomeWidget.saveWidgetData<String>('ring_${r}_$f', '');
        }
      }
      for (final r in _gaugeRings) {
        await HomeWidget.saveWidgetData<int>('ring_${r}_gauge', 0);
        await HomeWidget.saveWidgetData<int>('ring_${r}_dashes', 0);
      }
      await HomeWidget.saveWidgetData<String>('ring_sleep_arcs', '');
      await HomeWidget.saveWidgetData<String>('ring_sleep_tile_sub', '');
      await HomeWidget.saveWidgetData<double>('ring_sleep_tile_frac', -1.0);
      await HomeWidget.saveWidgetData<int>('ring_sleep_tile_dashes', 0);
      for (final k in const [
        'readiness_band',
        'overnight_why',
        'coach_line',
        'batt_name',
        // A route a Siri intent asked for before the wipe is not a route we
        // still owe anybody.
        'pending_route',
      ]) {
        await HomeWidget.saveWidgetData<String>(k, '');
      }
      // The two App Intent latches. They are set by the widget process and
      // consumed by Dart on the next resume, so "Delete everything" used to
      // leave an armed end_session on disk that killed the NEXT workout.
      for (final k in const [
        'batt_charging',
        'end_session',
        'end_breathing_session',
      ]) {
        await HomeWidget.saveWidgetData<bool>(k, false);
      }
      await _reloadSnapshotWidgets();
      await HomeWidget.updateWidget(
        iOSName: _batteryIOSName,
        androidName: _batteryAndroidName,
      );
      await _syncWatch();
    } catch (_) {
      /* widgets unavailable / not configured yet — ignore */
    }
  }

  /// Mirror the just-written App Group snapshot to the paired Apple Watch
  /// (iOS only; no-op elsewhere or without a watch). One source of truth: the
  /// native side reads the same App Group keys and pushes them over WCSession.
  static Future<void> _syncWatch() async {
    try {
      await _platform.invokeMethod('syncWatch');
    } catch (_) {
      /* not iOS / no watch / channel absent — ignore */
    }
  }

  /// How often an unchanged battery reading is re-pushed while connected.
  /// `batt_at` is the widget's "last contact" stamp and it mutes after 18 h,
  /// so a value that never moves still has to refresh the stamp.
  static const batteryHeartbeat = Duration(hours: 1);

  /// True when the device-state hook should re-push an unchanged reading:
  /// connected, and nothing pushed within [batteryHeartbeat].
  static bool batteryHeartbeatDue(
    DateTime? lastPush,
    DateTime now, {
    required bool connected,
  }) =>
      connected &&
      (lastPush == null || now.difference(lastPush) >= batteryHeartbeat);

  /// Push the band's battery snapshot for the lock-screen Band Battery widget.
  /// Battery is a live BLE value (not in /today), so that widget never refreshes
  /// over the network — it renders whatever we last wrote here. Call from the
  /// device-state hook, only when pct/charging changed or [batteryHeartbeatDue]
  /// (the hook fires ~1 Hz on live HR; reloading the widget every tick is
  /// wasteful).
  /// Sentinel: pct -1 = never seen the band. [name] is the strap's advertising
  /// name (the widget falls back to "Strap" when empty/null).
  static Future<void> pushBattery(int? pct, bool? charging, String? name) async {
    try {
      await init();
      await HomeWidget.saveWidgetData<int>('batt_pct', pct ?? -1);
      await HomeWidget.saveWidgetData<bool>('batt_charging', charging ?? false);
      await HomeWidget.saveWidgetData<String>('batt_name', name ?? '');
      await HomeWidget.saveWidgetData<int>(
          'batt_at', DateTime.now().millisecondsSinceEpoch ~/ 1000);
      await HomeWidget.updateWidget(
          iOSName: _batteryIOSName, androidName: _batteryAndroidName);
      await _syncWatch();
    } catch (_) {/* widgets unavailable / not configured yet — ignore */}
  }

  /// Tell the iOS widget + Live Activity which appearance the app is rendering
  /// (Ember on Paper vs Char) so those native surfaces match — including when the
  /// user overrides the OS in-app. Reloads the home widget immediately; the Live
  /// Activity picks it up on its next (frequent) content-state update.
  static Future<void> setThemeDark(bool dark) async {
    try {
      await init();
      await HomeWidget.saveWidgetData<bool>('theme_dark', dark);
      await _reloadSnapshotWidgets();
      // The battery widget shares the Ember/Char surface — retheme it too.
      await HomeWidget.updateWidget(
        iOSName: _batteryIOSName,
        androidName: _batteryAndroidName,
      );
      await _syncWatch();
    } catch (_) {
      /* widgets unavailable — ignore */
    }
  }

  /// Sets `end_session` back after a Finish whose stop failed, so the next
  /// resume tries again. The tap's time is still stored beside it.
  static Future<void> relatchEndSessionFlag() async {
    try {
      await init();
      await HomeWidget.saveWidgetData<bool>('end_session', true);
    } catch (_) {}
  }

  /// Non-null once (and clears) if the Live Activity's Finish button was
  /// tapped; `at` is when, null if the tap carried no time.
  /// The App Intent sets `end_session` in the App Group; we consume it on resume.
  static Future<({DateTime? at})?> consumeEndSessionFlag() async {
    try {
      await init();
      final v = await HomeWidget.getWidgetData<bool>(
        'end_session',
        defaultValue: false,
      );
      if (v == true) {
        final ms = await HomeWidget.getWidgetData<int>(
          'end_session_at_ms',
          defaultValue: 0,
        );
        await HomeWidget.saveWidgetData<bool>('end_session', false);
        return (
          at: ms == null || ms <= 0
              ? null
              : DateTime.fromMillisecondsSinceEpoch(ms),
        );
      }
    } catch (_) {}
    return null;
  }

  /// Non-null once (and clears) if a Siri/Shortcuts App Intent asked to open a
  /// specific in-app screen (e.g. StartBreathingIntent sets `pending_route` =
  /// '/breathing' in the App Group before launching the app). Same
  /// App-Group-flag pattern as [consumeEndSessionFlag]. Feed the result
  /// through the normal tap-route pipeline (AppState._handleTapRoute /
  /// tap_router.dart) — never invent a separate navigation path.
  static Future<String?> consumePendingRoute() async {
    try {
      await init();
      final v = await HomeWidget.getWidgetData<String>(
        'pending_route',
        defaultValue: '',
      );
      if (v != null && v.isNotEmpty) {
        await HomeWidget.saveWidgetData<String>('pending_route', '');
        return v;
      }
    } catch (_) {}
    return null;
  }

  /// A pending EnableTomorrowAlarmIntent (Siri/Shortcuts) request, or null if
  /// nothing is pending. Consumed on read.
  ///
  /// The intent latches the unix second it ran at ([requestedAt]); the caller
  /// resolves which weekday that means against the schedule
  /// (siriTomorrowDateForAlarms), using that instant rather than the time of
  /// this launch/resume, which may be after midnight. [weekday] is set instead
  /// only for a request an older build latched as a fixed weekday before an
  /// update, so it isn't dropped. Same App-Group-flag pattern as
  /// [consumeEndSessionFlag] — the widget process cannot reach the band itself
  /// (no BLE), so it only latches the request; AppState.checkPendingSiriRoute
  /// does the real `setScheduleDay` write on launch/resume, and calls
  /// [relatchEnableTomorrowAlarm] if that write throws so a failure doesn't
  /// silently drop the request.
  static Future<({int? requestedAt, int? weekday})?>
      consumeEnableTomorrowAlarmRequest() async {
    try {
      await init();
      final at = await HomeWidget.getWidgetData<int>(
        'enable_tomorrow_alarm_requested_at',
        defaultValue: -1,
      );
      final legacy = await HomeWidget.getWidgetData<int>(
        'enable_tomorrow_alarm_weekday',
        defaultValue: -1,
      );
      final hasAt = at != null && at > 0;
      final hasLegacy = legacy != null && legacy >= 0 && legacy <= 6;
      if (!hasAt && !hasLegacy) return null;
      // The latch being returned is cleared LAST: if the first clear throws,
      // the request is still on disk for the next resume, never erased with
      // nothing returned.
      const atKey = 'enable_tomorrow_alarm_requested_at';
      const legacyKey = 'enable_tomorrow_alarm_weekday';
      await HomeWidget.saveWidgetData<int>(hasAt ? legacyKey : atKey, -1);
      await HomeWidget.saveWidgetData<int>(hasAt ? atKey : legacyKey, -1);
      if (hasAt) return (requestedAt: at, weekday: null);
      return (requestedAt: null, weekday: legacy);
    } catch (_) {}
    return null;
  }

  /// Re-latches a request after [consumeEnableTomorrowAlarmRequest] consumed
  /// it but the `setScheduleDay` write it was for threw — so the Siri request
  /// survives to retry on the next launch/resume instead of being silently
  /// dropped on a transient DB/BLE failure. The original [requestedAt] is
  /// kept, so the retry resolves the same weekday.
  static Future<void> relatchEnableTomorrowAlarm(
      ({int? requestedAt, int? weekday}) request) async {
    try {
      await init();
      if (request.requestedAt != null) {
        await HomeWidget.saveWidgetData<int>(
            'enable_tomorrow_alarm_requested_at', request.requestedAt);
      } else if (request.weekday != null) {
        await HomeWidget.saveWidgetData<int>(
            'enable_tomorrow_alarm_weekday', request.weekday);
      }
    } catch (_) {}
  }

  /// Non-null once (and clears) if the BREATHING Live Activity's stop button
  /// was tapped; `at` is when, null if the tap carried no time. A separate flag (`end_breathing_session`) from the workout's
  /// `end_session` — EndBreathingIntent in OpenStrapBreathingLiveActivity.swift
  /// sets it; two independent Live Activities must never share one flag.
  static Future<({DateTime? at})?> consumeEndBreathingFlag() async {
    try {
      await init();
      final v = await HomeWidget.getWidgetData<bool>(
        'end_breathing_session',
        defaultValue: false,
      );
      if (v == true) {
        final ms = await HomeWidget.getWidgetData<int>(
          'end_breathing_session_at_ms',
          defaultValue: 0,
        );
        await HomeWidget.saveWidgetData<bool>('end_breathing_session', false);
        return (
          at: ms == null || ms <= 0
              ? null
              : DateTime.fromMillisecondsSinceEpoch(ms),
        );
      }
    } catch (_) {}
    return null;
  }

  /// Why the overnight block on offer is not today's, or null when it is.
  ///
  /// Two absences that are not interchangeable and the same two sentences
  /// `staleOvernightNote` uses on Home — one resolves on its own, the other
  /// wants a sync. Written out here rather than imported because that helper
  /// takes the raw `getToday()` map and this seam is handed the parsed payload.
  static String? _heldOverWhy(TodayStatus? s) {
    if (s == null || !s.showingPriorOvernight) return null;
    return s.overnightBuilding
        ? 'Last night is still being worked out.'
        : 'Nothing from last night has reached the app yet.';
  }

  /// The absent half of a ring: CALIBRATING when the note says the gate is a
  /// baseline still filling — the one absence that is progress and can honestly
  /// draw an arc — otherwise the word and the pipeline's own reason.
  /// Mirrors `_gap` in lib/ui2/screens/home_screen.dart.
  static _Ring _gapRing(String key, Metric m, String word, AppLocalizations? l,
      {String unit = 'nights', String fallbackWhy = ''}) {
    String tr(String s) => localizedText(l, s);
    final counts = baselineCountsFromNote(m.note);
    if (counts != null) {
      return _Ring(key,
          state: 1,
          value: tr('Calibrating'),
          sub: (unit == 'days'
                  ? l?.homeCalibratingDays(counts.have, counts.need)
                  : l?.homeCalibratingNights(counts.have, counts.need)) ??
              '${counts.have} of ${counts.need} $unit',
          frac: (counts.have / counts.need).clamp(0.0, 1.0));
    }
    return _Ring(key,
        state: 2,
        value: tr(word),
        // THE PIPELINE'S REASON FIRST, a sentence written here second, and
        // where there is neither the ring says it does not know rather than
        // guessing a cause.
        why: tr(whyFromNote(m.note, unit: unit) ??
            (fallbackWhy.isNotEmpty
                ? fallbackWhy
                : "We don't know why this is missing.")));
  }

  /// The rings drawn as Home's baseline gauge, with the extra `_gauge`,
  /// `_z`, `_lo`, `_hi` and `_dashes` keys.
  static const _gaugeRings = {'rhr', 'hrv'};

  /// A resting HR or HRV ring as Home's Vitals only tile draws it: the
  /// reading on a gauge of where it sits against your usual range
  /// (`BaselineGauge`: the zone bars, a dot at today's z, the range's ends).
  /// Under [kUsualMinDays] nights it is the reading with the nights so far,
  /// drawn as one dash per night needed (`DashedRing`), muted.
  static _Ring _vitalRing(String key, Metric m, Object? block, String unit,
      String noWord, AppLocalizations? l,
      {bool readFailed = false}) {
    final v = m.value;
    if (v == null) return _gapRing(key, m, noWord, l);
    final reading = '${v.round()} $unit';
    final z = usualZ(v, block);
    if (z == null && readFailed) {
      return _Ring(key,
          value: reading,
          sub: l?.homeComparisonUnavailable ?? 'Comparison unavailable',
          frac: null);
    }
    if (z == null) {
      final have = baselineNights(block).clamp(0, kUsualMinDays);
      return _Ring(key,
          state: 1,
          value: reading,
          sub: l?.homeCalibratingNights(have, kUsualMinDays) ??
              '$have of $kUsualMinDays nights',
          frac: have / kUsualMinDays,
          dashes: kUsualMinDays);
    }
    // The same band Health's usual-range charts draw, so the numbers agree.
    final band = UsualRange.fromBaseline(block);
    return _Ring(key,
        value: reading,
        sub: usualWord(
            l, z < -1 ? Side.below : (z > 1 ? Side.above : Side.inside)),
        // Resting HR is one-sided, as on Home: lower than usual is never a
        // warning.
        gauge: key == 'rhr' ? 2 : 1,
        z: z,
        lo: band == null ? '' : '${band.lo.round()}',
        hi: band == null ? '' : '${band.hi.round()}');
  }

  /// [m]'s arcs as `lightARGB,darkARGB,fraction` triples joined by `;`, in
  /// drawing order. The colours are `Hypnogram.cols` for each theme, solved
  /// here once so the widget never re-derives a stage colour. A ring with no
  /// stage split is one solid arc in the light-sleep shade's place: '' here,
  /// and the widget draws its plain sleep arc. One lap at most: the widgets have
  /// no sign for a night past the average, only the percent under the ring.
  static String _sleepArcs(SleepRingModel m) {
    if (m.arcs.every((a) => a.kind == SleepArcKind.solid)) return '';
    final light = Hypnogram.cols(const P(false)),
        dark = Hypnogram.cols(const P(true));
    String argb(Color c) => c.toARGB32().toString();
    return [
      for (final a in m.oneLap)
        if (a.kind != SleepArcKind.solid)
          () {
            final s = switch (a.kind) {
              SleepArcKind.deep => SleepStage.deep,
              SleepArcKind.rem => SleepStage.rem,
              SleepArcKind.light => SleepStage.light,
              _ => SleepStage.awake,
            };
            return '${argb(light[s]!)},${argb(dark[s]!)},'
                '${a.fraction.toStringAsFixed(4)}';
          }(),
    ].join(';');
  }

  static Future<AppLocalizations?> _l10n() async {
    try {
      return lookupAppLocalizations(
          Locale(await LocaleController.presentationLanguageCode()));
    } catch (_) {
      return null;
    }
  }

  static String _coachLine(CoachData? c, AppLocalizations? l) {
    if (c == null) return '';
    if (c.plan.isNotEmpty) return localizedText(l, c.plan.first.title);
    final tgt = c.strainTarget;
    if (tgt != null) {
      final n = displayFixed(tgt.value, 1);
      return l?.homeAimForStrain(n) ?? 'Aim for $n strain';
    }
    return localizedText(l, c.summary);
  }
}

/// One home ring as the native surfaces receive it: already-formatted text, a
/// sweep, and which of the four states it is in. Nothing downstream of this
/// decides what a metric means.
class _Ring {
  final String key;

  /// 0 measured · 1 calibrating (arc is progress, drawn muted) · 2 absent.
  final int state;

  /// The number, or the absence in words. Never a bare dash and never empty:
  /// a widget is the surface most likely to be read out of context, and a blank
  /// circle says nothing at all.
  final String value;

  /// What the number is out of ("of 21", "of 7h 30m", the readiness band), or
  /// the calibration count.
  final String sub;

  /// The pipeline's own reason, absent rings only. '' otherwise.
  final String why;

  /// What to sweep, 0…1 — negative when there is nothing honest to sweep.
  final double frac;

  /// Resting HR and HRV only. How to draw the dial: 0 the plain arc,
  /// 1 a two-sided baseline gauge, 2 a one-sided one (below usual is never a
  /// warning). [z] is where today sits on it, [lo]/[hi] the usual range's
  /// ends ('' when unknown). [dashes] > 0 draws the arc as that many dashes
  /// with [frac] of them filled (the calibrating ring).
  final int gauge;
  final double z;
  final String lo, hi;
  final int dashes;

  /// CLAMPED HERE, not at the three call sites. Sleeping longer than your need
  /// is a fraction above 1, and the native readers take this as a sweep — an
  /// arc that laps itself, or a progress bar that draws past its own end,
  /// depending on which of the four targets is reading. The number the ring
  /// shows is the real one ("8h 10m of 7h 30m"); only the arc is bounded.
  _Ring(this.key,
      {this.state = 0,
      required this.value,
      this.sub = '',
      this.why = '',
      double? frac,
      this.gauge = 0,
      this.z = 0,
      this.lo = '',
      this.hi = '',
      this.dashes = 0})
      : frac = frac == null ? -1 : frac.clamp(0.0, 1.0);

  /// A score ring under Settings › Vitals only: absent and wordless, so no
  /// reader can show the score or its absence. The one place a ring's value
  /// is empty; the main widget and the Watch draw their vitals face instead.
  _Ring.hidden(this.key)
      : state = 2,
        value = '',
        sub = '',
        why = '',
        frac = -1,
        gauge = 0,
        z = 0,
        lo = '',
        hi = '',
        dashes = 0;
}

/// [l] is passed in rather than read from the UI's locale: a push can run on a
/// background isolate that never binds the app's language override.
String _hm(num? minutes, [AppLocalizations? l]) {
  if (minutes == null) return '';
  final m = minutes.round();
  final mm = (m % 60).toString().padLeft(2, '0');
  return m < 60
      ? l?.supplementMinutesValue('$m') ?? '${m}m'
      : l?.supplementHoursMinutesValue('${m ~/ 60}', mm) ?? '${m ~/ 60}h ${mm}m';
}
