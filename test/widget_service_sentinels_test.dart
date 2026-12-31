// The home-widget / watch snapshot is a WRITE-ONLY surface: whatever Dart puts
// in the App Group is what the user sees on their lock screen, with no chance
// to notice it was invented. Every int key uses -1 for "no data" and the native
// readers gate on it — so a nullable metric must never be written as a plausible
// default instead.

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/compute/derivation_engine.dart'
    show kAlgoVersion;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/models/payloads.dart';
import 'package:openstrap_edge/ui2/screens/home_screen.dart' show readinessBand;
import 'package:openstrap_edge/ui2/charts.dart' show Hypnogram, SleepStage;
import 'package:openstrap_edge/ui2/sleep_ring_model.dart' show SleepStageMin;
import 'package:openstrap_edge/ui2/theme.dart' show P;
import 'package:openstrap_edge/widget/widget_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, Object?> written;
  late List<String> iosConfigCalls;

  setUp(() {
    written = {};
    iosConfigCalls = [];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('home_widget'),
        (call) async {
      if (call.method == 'saveWidgetData') {
        final args = (call.arguments as Map).cast<String, Object?>();
        written[args['id'] as String] = args['data'];
      }
      return true;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('openstrap/ios_config'), (call) async {
      iosConfigCalls.add(call.method);
      return call.method == 'appGroupIdentifier' ? 'group.test' : null;
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('home_widget'), null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('openstrap/ios_config'), null);
  });

  // THROUGH THE REAL PAYLOAD, deliberately. These two used to hand
  // `WidgetService.push` a `TodayData.fromJson({'sleep': {'duration_min': 437}})`
  // that `getToday()` never produces — the seam wrote `need_min: 480`
  // unconditionally — so the guard passed while every widget, the Watch and the
  // lock screen drew their sleep ring against a fabricated 8 h denominator.
  // Driving `LocalRepositoryImpl.getToday()` is the whole point: the sentinel is
  // only reachable if the PAYLOAD omits the key.
  group('sleep need, end to end from the repository', () {
    late LocalRepositoryImpl repo;

    // 437 min asleep, and a stored crossday need of 462 min for the second test.
    String todayBundle() => jsonEncode({
          'date': todayLabel(),
          'scalars': {'readiness': 74.0, 'rhr': 52.0},
          'sleep': {
            'accounting': {
              'value': {'tst_sec': 437 * 60, 'efficiency_pct': 91.0},
            },
          },
        });

    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      LocalDb.dbName = 'openstrap_widget_sentinels_test.db';
      await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
      );
      repo = LocalRepositoryImpl(getProfileMap: () => const {});
    });

    tearDownAll(() async {
      await LocalDb.close();
      await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
      );
    });

    setUp(() async {
      final db = await LocalDb.instance;
      await db.delete('day_result');
      await db.delete('baselines');
      await LocalDb.putDayResult(
        dayId: todayLabel(),
        algoVersion: kAlgoVersion,
        payloadJson: todayBundle(),
        windowJson: '{}',
      );
      await LocalDb.refreshComputeFreshness();
    });

    test('an unlearned sleep need reaches the App Group as the -1 sentinel, '
        'never as a fabricated 8h00m', () async {
      // No crossday artifact at all — the ordinary state until enough
      // undisturbed nights exist for `sleepNeed` to estimate one.
      final t = TodayData.fromJson(await repo.getToday());
      expect(t.sleepNeed.isEmpty, isTrue);

      await WidgetService.push(t);
      expect(written['sleep_min'], 437);
      // 480 here put a hard 8h00m need on the home widget AND the watch, and
      // the sleep ring was drawn as a fraction of that invented denominator.
      expect(written['sleep_need_min'], -1);
    });

    test('a LEARNED sleep need is published as itself', () async {
      await LocalDb.putBaseline(
        'crossday',
        jsonEncode({
          'algo_version': kAlgoVersion,
          'built_for_day': todayLabel(),
          'sleep_coach': {
            'need': {
              'value': {'need_sec': 462 * 60},
              'confidence': 0.7,
              'tier': 'ESTIMATE',
            },
          },
        }),
      );

      await WidgetService.push(TodayData.fromJson(await repo.getToday()));
      // 462, the value `crossday_pipeline` computed — the only sleep need this
      // app has.
      expect(written['sleep_need_min'], 462);
    });

    test('a strain target built yesterday is not served as today\'s', () async {
      Future<Map<String, dynamic>> todayWith(String builtFor) async {
        await LocalDb.putBaseline(
          'crossday',
          jsonEncode({
            'algo_version': kAlgoVersion,
            'built_for_day': builtFor,
            'regularity': {'value': 80},
            'strain_coach': {
              'value': {'target_min': 13.0, 'target_max': 18.0},
            },
          }),
        );
        return repo.getToday();
      }

      final fresh = await todayWith(todayLabel());
      expect((fresh['coach'] as Map)['strain_target'], isNotNull);
      final stale = await todayWith(dayLabelBefore(todayLabel(), 1)!);
      expect(stale['coach'], isNull);
      // The multi-day families keep their longer allowance.
      expect(stale['regularity'], isNotNull);
    });

    test('today hrv and sleeping-hr baselines leave tonight out, like the day '
        'screens', () async {
      final db = await LocalDb.instance;
      await db.delete('metric_series');
      final today = DateTime.parse(todayLabel());
      for (var i = 1; i <= 27; i++) {
        final d = today.subtract(Duration(days: i));
        final day = '${d.year.toString().padLeft(4, '0')}-'
            '${d.month.toString().padLeft(2, '0')}-'
            '${d.day.toString().padLeft(2, '0')}';
        await db.insert(
            'metric_series', {'date': day, 'key': 'rmssd', 'value': 50.0});
        await db.insert(
            'metric_series', {'date': day, 'key': 'rhr', 'value': 55.0});
      }
      await LocalDb.putDayResult(
        dayId: todayLabel(),
        algoVersion: kAlgoVersion,
        payloadJson: jsonEncode({
          'date': todayLabel(),
          'scalars': {'readiness': 74.0, 'rhr': 59.0, 'rmssd': 30.0},
          'clinical': {'resting_hr': {'value': 59.0}},
          'sleep': {
            'accounting': {
              'value': {'tst_sec': 437 * 60, 'efficiency_pct': 91.0},
            },
          },
        }),
        windowJson: '{}',
        series: {'rmssd': 30.0, 'rhr': 59.0},
      );

      final t = await repo.getToday();
      // Tonight's own 30 / 59 used to sit in the window: 49.3 and 55.1.
      expect((t['hrv'] as Map)['baseline'], 50);
      final noct = t['nocturnal'] as Map;
      expect(noct['vs_baseline_bpm'], 4.0);
      expect(noct['elevated'], isTrue);
    });

    test('day screens for today, before today derives, leave the served '
        'night out of its own baseline', () async {
      final db = await LocalDb.instance;
      await db.delete('metric_series');
      await db.delete('day_result');
      String label(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
          '${d.month.toString().padLeft(2, '0')}-'
          '${d.day.toString().padLeft(2, '0')}';
      final today = DateTime.parse(todayLabel());
      for (var i = 2; i <= 28; i++) {
        final day = label(today.subtract(Duration(days: i)));
        await db.insert(
            'metric_series', {'date': day, 'key': 'rmssd', 'value': 50.0});
        await db.insert(
            'metric_series', {'date': day, 'key': 'rhr', 'value': 55.0});
      }
      // No row for today yet, so today's screens serve last night's bundle.
      final lastNight = label(today.subtract(const Duration(days: 1)));
      await LocalDb.putDayResult(
        dayId: lastNight,
        algoVersion: kAlgoVersion,
        payloadJson: jsonEncode({
          'date': lastNight,
          'scalars': {'readiness': 74.0, 'rhr': 59.0, 'rmssd': 30.0},
          'clinical': {'resting_hr': {'value': 59.0}},
          'sleep': {
            'accounting': {
              'value': {'tst_sec': 437 * 60, 'efficiency_pct': 91.0},
            },
          },
        }),
        windowJson: '{}',
        series: {'rmssd': 30.0, 'rhr': 59.0},
      );

      final heart = await repo.getDayHeart(todayLabel());
      expect((heart['hrv'] as Map)['baseline'], 50);
      expect((heart['nocturnal'] as Map)['vs_baseline_bpm'], 4.0);
      expect((await repo.getDayHrv(todayLabel()))['baseline'], 50.0);
      final sleep = await repo.getDaySleep(todayLabel());
      expect((sleep['nocturnal'] as Map)['vs_baseline_bpm'], 4.0);
    });
  });

  // `readinessBand` is the ONLY copy of the readiness cut-offs. The widget, the
  // Watch and Siri each used to carry their own, so a score of 65 was green on
  // the phone, orange on the widget and yellow on the wrist — and 38 was red
  // here and yellow there. They now render the published tier and label, which
  // makes these boundaries a four-surface contract.
  group('readiness banding', () {
    test('tiers at the boundaries', () {
      expect(readinessBand(100).tier, 3);
      expect(readinessBand(61).tier, 3);
      expect(readinessBand(60.9).tier, 2);
      expect(readinessBand(50).tier, 2);
      expect(readinessBand(37).tier, 2);
      expect(readinessBand(36.9).tier, 1);
      expect(readinessBand(26).tier, 1);
      expect(readinessBand(25.9).tier, 0);
      expect(readinessBand(0).tier, 0);
    });

    // The bug the cut-offs above exist to fix (#250): the score's centre is 50
    // by construction, so whatever band contains 50 is the one a typical night
    // gets. It must not be a warning.
    test('a night at personal median is the neutral band, not a warning', () {
      expect(readinessBand(50).label, 'Steady');
    });

    test('an unscored day is tier -1, which every native reader paints grey',
        () {
      expect(readinessBand(null).tier, -1);
    });

    test('every scored tier has a label to say out loud', () {
      for (final v in const [0, 40, 60, 80, 100]) {
        expect(readinessBand(v).label, isNotEmpty);
      }
    });

    test('the tier and its label are published for the native surfaces',
        () async {
      await WidgetService.push(TodayData.fromJson({
        'daily': {'readiness': 50},
      }));
      expect(written['readiness'], 50);
      expect(written['readiness_tier'], 2);
      expect(written['readiness_band'], 'Steady');
    });

    test('an unscored readiness publishes the -1 / "" sentinels, never a band',
        () async {
      await WidgetService.push(TodayData.fromJson({'daily': const {}}));
      expect(written['readiness'], -1);
      expect(written['readiness_tier'], -1);
      expect(written['readiness_band'], '');
    });

    test('clear() blanks both — the widget outlives the database', () async {
      await WidgetService.clear();
      expect(written['readiness_tier'], -1);
      expect(written['readiness_band'], '');
    });
  });

  // The Vitals widget (Android, VitalsWidgetProvider): Today's Vitals only
  // tile, Resting HR · HRV · Sleep. Each reading against the usual range from
  // the day's baselines block, the nights still needed under 14, or the gap.
  group('vitals rings', () {
    // The change gate would skip a later test's identical push.
    tearDown(WidgetService.clear);
    Map<String, dynamic> base(int nights) => {
          'resting_hr': {'baseline': 54, 'spread': 2, 'n_valid': nights},
          'hrv': {'baseline': 60, 'spread': 6, 'n_valid': nights},
        };
    final today = {
      'daily': {'resting_hr': 54},
      'hrv': {'rmssd': 40},
    };

    test('a reading with a full usual range says where it sits', () async {
      await WidgetService.push(TodayData.fromJson(today), baselines: base(20));
      expect(written['ring_rhr_state'], 0);
      expect(written['ring_rhr_value'], '54 bpm');
      expect(written['ring_rhr_sub'], 'Normal for you');
      expect(written['ring_hrv_value'], '40 ms');
      expect(written['ring_hrv_sub'], 'Below usual');
      // Home's gauges: resting HR one-sided, HRV two-sided; z is today's
      // distance from usual in half-widths of the usual range (1.253 x
      // spread), and the range's ends are the Health tab's.
      expect(written['ring_rhr_gauge'], 2);
      expect(written['ring_rhr_z'], 0.0);
      expect(written['ring_hrv_gauge'], 1);
      expect(written['ring_hrv_z'] as double, closeTo(-20 / (1.253 * 6), 1e-9));
      expect(written['ring_hrv_lo'], '52');
      expect(written['ring_hrv_hi'], '68');
      expect(written['ring_rhr_dashes'], 0);
    });

    test('under 14 nights: the reading, muted, and the nights so far',
        () async {
      await WidgetService.push(TodayData.fromJson(today), baselines: base(6));
      expect(written['ring_rhr_state'], 1);
      expect(written['ring_rhr_value'], '54 bpm');
      expect(written['ring_rhr_sub'], '6 of 14 nights');
      // One bead per night the usual range needs, as on Home: no gauge yet.
      expect(written['ring_rhr_dashes'], 14);
      expect(written['ring_rhr_gauge'], 0);
    });

    // Home's Vitals only tile: the night against your average time asleep,
    // split by stage. 20 nights averaging 480 min.
    final avgNights = List<double>.filled(20, 480);

    test('the sleep ring carries its stage split, against your average',
        () async {
      await WidgetService.push(
          TodayData.fromJson({
            'sleep': {'duration_min': 450},
          }),
          sleepStages: const SleepStageMin(deep: 90, rem: 90, light: 270, awake: 30),
          sleepNights: avgNights);
      // 450 of the 480 average: 94%, never a need.
      expect(written['ring_sleep_tile_sub'], '94% of 8h 00m avg');
      expect(written['ring_sleep_tile_frac'] as double, closeTo(450 / 480, 1e-9));
      expect(written['ring_sleep_tile_dashes'], 0);
      final arcs = (written['ring_sleep_arcs'] as String).split(';');
      expect(arcs, hasLength(4)); // deep, rem, light, awake
      final fracs = [for (final a in arcs) double.parse(a.split(',')[2])];
      // Each stage's share of the earned sweep (450 / 480), awake included.
      expect(fracs.reduce((a, b) => a + b), closeTo(450 / 480, 1e-3));
      expect(fracs[0], closeTo(90 / 480 * 450 / 480, 1e-3));
    });

    test('above average: one lap, every stage in it, the real percent said',
        () async {
      // 540 of the 480 average. The native dials clip at one lap, so arcs
      // summing past 1 would lose Awake and part of Light; the arcs arrive
      // already scaled to one lap, as Home draws them.
      await WidgetService.push(
          TodayData.fromJson({
            'sleep': {'duration_min': 540},
          }),
          sleepStages:
              const SleepStageMin(deep: 90, rem: 120, light: 300, awake: 30),
          sleepNights: avgNights);
      expect(written['ring_sleep_tile_sub'], '113% of 8h 00m avg');
      expect(written['ring_sleep_tile_frac'] as double, closeTo(1.0, 1e-9));
      final arcs = (written['ring_sleep_arcs'] as String).split(';');
      expect(arcs, hasLength(4));
      final fracs = [for (final a in arcs) double.parse(a.split(',')[2])];
      expect(fracs.reduce((a, b) => a + b), closeTo(1.0, 1e-3));
      // Each arc in drawing order carries its own stage's colours (both
      // themes) and its share of the night: Awake still drawn, Light never
      // painted in Deep's colour.
      final light = Hypnogram.cols(const P(false)),
          dark = Hypnogram.cols(const P(true));
      const order = [
        (SleepStage.deep, 90),
        (SleepStage.rem, 120),
        (SleepStage.light, 300),
        (SleepStage.awake, 30),
      ];
      for (final (i, (stage, min)) in order.indexed) {
        final f = arcs[i].split(',');
        expect(int.parse(f[0]), light[stage]!.toARGB32(), reason: '$stage');
        expect(int.parse(f[1]), dark[stage]!.toARGB32(), reason: '$stage');
        expect(fracs[i], closeTo(min / 540, 1e-3), reason: '$stage');
      }
    });

    test('no stage split: no arcs, the plain arc against your average',
        () async {
      await WidgetService.push(
          TodayData.fromJson({
            'sleep': {'duration_min': 450},
          }),
          sleepNights: avgNights);
      expect(written['ring_sleep_arcs'], '');
      expect(written['ring_sleep_tile_sub'], '94% of 8h 00m avg');
      expect(written['ring_sleep_tile_frac'] as double, closeTo(450 / 480, 1e-9));
    });

    test('the sleep tile never reads against the need, setting off or on',
        () async {
      await WidgetService.push(
          TodayData.fromJson({
            'sleep': {'duration_min': 450, 'need_min': 500},
          }),
          sleepNights: avgNights);
      expect(written['ring_sleep_tile_sub'], '94% of 8h 00m avg');
      // With Vitals only off the main widgets keep the need.
      expect(written['ring_sleep_sub'], 'of 8h 20m');
    });

    test('under 14 nights: no average, the reading and the nights so far',
        () async {
      await WidgetService.push(
          TodayData.fromJson({
            'sleep': {'duration_min': 450},
          }),
          sleepStages: const SleepStageMin(deep: 90, rem: 90, light: 270, awake: 30),
          sleepNights: List<double>.filled(5, 480));
      expect(written['ring_sleep_tile_sub'], '5 of 14 nights');
      expect(written['ring_sleep_tile_frac'] as double, closeTo(5 / 14, 1e-9));
      expect(written['ring_sleep_tile_dashes'], 14);
      // No average to split a sweep of: the beads, not the stage ring.
      expect(written['ring_sleep_arcs'], '');
    });

    test('Vitals only: the main and Sleep widgets read the average too',
        () async {
      await WidgetService.push(
          TodayData.fromJson({
            'sleep': {'duration_min': 450, 'need_min': 500},
          }),
          sleepNights: avgNights,
          vitalsOnly: true);
      expect(written['ring_sleep_state'], 0);
      expect(written['ring_sleep_sub'], '94% of 8h 00m avg');
      expect(written['ring_sleep_frac'] as double, closeTo(450 / 480, 1e-9));
    });

    test('Vitals only with no average yet: the main ring counts the nights',
        () async {
      await WidgetService.push(
          TodayData.fromJson({
            'sleep': {'duration_min': 450, 'need_min': 500},
          }),
          sleepNights: List<double>.filled(3, 480),
          vitalsOnly: true);
      expect(written['ring_sleep_state'], 1);
      expect(written['ring_sleep_value'], isNotEmpty);
      expect(written['ring_sleep_sub'], '3 of 14 nights');
    });

    test('no reading is the gap, never a number', () async {
      await WidgetService.push(TodayData.fromJson({'daily': const {}}),
          baselines: base(20));
      expect(written['ring_rhr_state'], 2);
      expect(written['ring_rhr_value'], 'No resting heart rate');
      expect(written['ring_hrv_state'], 2);
      expect(written['ring_hrv_frac'], -1.0);
    });
  });

  // Every mutator that writes to the App Group snapshot must also mirror it
  // to the paired Apple Watch (`_syncWatch`) — otherwise the watch keeps
  // rendering a stale value until some unrelated write happens to fire next.
  // `setThemeDark` used to omit this call.
  group('watch sync fires on every mutator', () {
    test('setThemeDark syncs the watch', () async {
      await WidgetService.setThemeDark(true);
      expect(iosConfigCalls, contains('syncWatch'));
    });

    test('push syncs the watch', () async {
      await WidgetService.push(TodayData.fromJson({'daily': const {}}));
      expect(iosConfigCalls, contains('syncWatch'));
    });

    test('pushBattery syncs the watch', () async {
      await WidgetService.pushBattery(80, false, 'Strap');
      expect(iosConfigCalls, contains('syncWatch'));
    });

    test('clear syncs the watch', () async {
      await WidgetService.clear();
      expect(iosConfigCalls, contains('syncWatch'));
    });
  });

  // The three home rings, resolved in Dart because two of their four states
  // CANNOT be worked out natively: the calibration counts and the pipeline's
  // reason both live in a metric's `note`, which never used to cross the App
  // Group. The widget drew one dimmed empty circle for both, so "four more
  // nights and this fills in" and "the band recorded nothing" were the same
  // picture, forever.
  group('the home rings', () {
    test('a measured ring publishes the number, what it is out of, and a sweep',
        () async {
      await WidgetService.push(TodayData.fromJson({
        'daily': {
          'readiness': 74,
          'strain': 12.4,
        },
        'sleep': {'duration_min': 437, 'need_min': 465},
      }));
      expect(written['ring_recovery_state'], 0);
      expect(written['ring_recovery_value'], '74');
      expect(written['ring_recovery_sub'], 'Good to go');
      expect(written['ring_strain_value'], '12.4');
      expect(written['ring_strain_sub'], 'of 21');
      expect(written['ring_sleep_value'], '7h 17m');
      expect(written['ring_sleep_sub'], 'of 7h 45m');
      expect(written['ring_sleep_frac'], closeTo(437 / 465, 1e-9));
      // Nothing is missing, so nothing has a reason.
      expect(written['ring_recovery_why'], '');
    });

    // Settings › Vitals only: the scores stay stored but nothing native gets
    // one. The main widget and the Watch read `vitals_only` and draw their
    // vitals face; Siri says the score is hidden.
    test('Vitals only publishes no score to any native reader', () async {
      await WidgetService.push(
          TodayData.fromJson({
            'daily': {'readiness': 74, 'strain': 12.4},
            'sleep': {'duration_min': 437, 'need_min': 465},
          }),
          vitalsOnly: true);
      expect(written['vitals_only'], true);
      expect(written['readiness'], -1);
      expect(written['readiness_tier'], -1);
      expect(written['readiness_band'], '');
      expect(written['strain'], -1.0);
      expect(written['sleep_need_min'], -1);
      expect(written['coach_line'], '');
      for (final r in ['recovery', 'strain']) {
        expect(written['ring_${r}_state'], 2, reason: r);
        expect(written['ring_${r}_value'], '', reason: r);
        expect(written['ring_${r}_sub'], '', reason: r);
        expect(written['ring_${r}_frac'], -1.0, reason: r);
      }
      // The measured night still reaches the widget.
      expect(written['ring_sleep_value'], '7h 17m');
      expect(written['sleep_min'], 437);
    });

    test('turning Vitals only off publishes the scores again', () async {
      final day = TodayData.fromJson({
        'daily': {'readiness': 74, 'strain': 12.4},
        'sleep': {'duration_min': 437, 'need_min': 465},
      });
      await WidgetService.push(day, vitalsOnly: true);
      await WidgetService.push(day);
      expect(written['vitals_only'], false);
      expect(written['readiness'], 74);
      expect(written['ring_recovery_value'], '74');
      expect(written['ring_strain_value'], '12.4');
    });

    test('a provisional night publishes its own number greyed, the held-over '
        'prior night never', () async {
      await WidgetService.push(TodayData.fromJson({
        'daily': {
          'readiness': 61, // the prior night, held over
          'readiness_provisional': 27.6,
        },
        'status': {
          'today_day': todayLabel(),
          'overnight_state': 'building',
          'recovery_state': 'provisional',
          'showing_prior_overnight': true,
          'overnight_day': '2000-01-01',
        },
      }));
      expect(written['ring_recovery_state'], 1); // drawn muted natively
      expect(written['ring_recovery_value'], '28');
      expect(written['ring_recovery_sub'], 'Finishing up');
      // Watch / Siri read the bare int: nothing until it is final.
      expect(written['readiness'], -1);
    });

    // The one absence that is PROGRESS rather than a gap, and the only one a
    // ring may honestly draw an arc for.
    test('a baseline still filling is calibration progress, not a low score',
        () async {
      await WidgetService.push(TodayData.fromJson({
        'daily': {
          'readiness': {'value': null, 'note': 'need_baseline:have=2,need=5'},
        },
      }));
      expect(written['readiness'], -1);
      expect(written['ring_recovery_state'], 1);
      expect(written['ring_recovery_value'], 'Calibrating');
      expect(written['ring_recovery_sub'], '2 of 5 nights');
      expect(written['ring_recovery_frac'], closeTo(0.4, 1e-9));
    });

    test('an absence is a word and a reason — never a dash, never an arc',
        () async {
      await WidgetService.push(TodayData.fromJson({
        'daily': {'readiness': null},
        'sleep': const {},
      }));
      expect(written['ring_sleep_state'], 2);
      expect(written['ring_sleep_value'], 'No sleep');
      expect(written['ring_sleep_frac'], -1.0);
      // Every absent ring says something. A blank circle says nothing at all,
      // which on a home screen is worse than a number.
      for (final r in const ['recovery', 'strain', 'sleep']) {
        expect(written['ring_${r}_value'], isNotEmpty, reason: r);
        expect(written['ring_${r}_value'], isNot(contains('—')), reason: r);
        expect(written['ring_${r}_why'], isNotEmpty, reason: r);
      }
    });

    test('sleep with no learned need is measured but unscaled, not filled to 8h',
        () async {
      await WidgetService.push(TodayData.fromJson({
        'sleep': {'duration_min': 437},
      }));
      expect(written['ring_sleep_state'], 0);
      expect(written['ring_sleep_value'], '7h 17m');
      expect(written['ring_sleep_sub'], 'No target yet');
      expect(written['ring_sleep_frac'], -1.0);
    });

    // The widget, Watch and Siri never run Dart: what this writes is what they
    // say, so it has to be in the app's language, not always English.
    test('rings are written in the language the app is set to', () async {
      SharedPreferences.setMockInitialValues({'locale_override': 'de'});
      addTearDown(() => SharedPreferences.setMockInitialValues({}));
      await WidgetService.push(TodayData.fromJson({
        'daily': {'readiness': 74},
        'sleep': {'duration_min': 437, 'need_min': 465},
      }));
      expect(written['ring_recovery_sub'], isNot('Good to go'));
      expect(written['readiness_band'], written['ring_recovery_sub']);
      expect(written['ring_strain_value'], 'Kein Strain');
      expect(written['ring_sleep_sub'], isNot('of 7h 45m'));
    });
  });

  // `getToday` holds the last night that scored over until today's settles, so
  // every morning before the first sync the overnight block belongs to the
  // night BEFORE last. Home refuses those numbers rather than printing them in
  // the today slot (`overnightMetric`), and a home screen is the surface where
  // a number is read as today's hardest of all.
  group('a night that is not today\'s', () {
    Map<String, dynamic> heldOver(String state) => {
          'daily': {'readiness': 74, 'resting_hr': 52, 'strain': 9.1},
          'sleep': {'duration_min': 437},
          'hrv': {'rmssd': 62.0, 'baseline': 58.0},
          'status': {
            'showing_prior_overnight': true,
            'overnight_state': state,
            'overnight_day': todayLabel(),
          },
        };

    test('its numbers are refused and the reason travels in their place',
        () async {
      await WidgetService.push(TodayData.fromJson(heldOver('missing')));
      expect(written['readiness'], -1);
      expect(written['readiness_tier'], -1);
      expect(written['sleep_min'], -1);
      expect(written['hrv'], -1);
      expect(written['rhr'], -1);
      expect(written['ring_recovery_value'], 'Not scored');
      expect(written['ring_recovery_why'],
          'Nothing from last night has reached the app yet.');
      expect(written['overnight_why'],
          'Nothing from last night has reached the app yet.');
    });

    test('a night still being worked out is a different sentence — it resolves '
        'on its own and asks nothing of anyone', () async {
      await WidgetService.push(TodayData.fromJson(heldOver('building')));
      expect(written['ring_sleep_why'], 'Last night is still being worked out.');
    });

    // The first morning: no earlier scored night to hold over.
    test('with no earlier night, an unsettled one is not called unrecorded',
        () async {
      Future<Object?> why(Map<String, dynamic> status) async {
        await WidgetService.push(TodayData.fromJson({
          'daily': {'strain': 9.1},
          'sleep': const {},
          'status': status,
        }));
        return written['ring_sleep_why'];
      }

      expect(await why({'overnight_state': 'building'}),
          'Last night is still being worked out.');
      expect(await why({'overnight_state': 'missing'}),
          'Nothing from last night has reached the app yet.');
      expect(await why({'overnight_state': 'ready'}),
          'No night long enough to score was recorded.');
      expect(await why({'activity_state': 'ready'}),
          'No night long enough to score was recorded.');
    });

    test('the coach line gives the strain target Home gives', () async {
      await WidgetService.push(TodayData.fromJson({
        'daily': {'strain': 9.1},
        'coach': {
          'strain_target': {'value': 11.5, 'low': 9, 'high': 14},
        },
      }));
      expect(written['coach_line'], 'Aim for 11.5 strain');
    });

    test('the DAY\'s strain is not an overnight figure and survives', () async {
      await WidgetService.push(TodayData.fromJson(heldOver('missing')));
      expect(written['strain'], 9.1);
      expect(written['ring_strain_value'], '9.1');
    });
  });

  // The widget, the Watch mirror and the Siri intents all render whatever was
  // last written here, with no way to notice how old it is — the native readers
  // gate on `has_data` and nothing else. So a snapshot the app KNOWS is old has
  // to fall through to their no-data state rather than sit on a lock screen
  // looking like this morning's number.
  group('staleness', () {
    TodayData at(String day) => TodayData.fromJson({
          'daily': {
            'readiness': {'value': 74},
          },
          'sleep': {'duration_min': 437},
          'status': {'today_day': day, 'overnight_day': day},
        });

    String label(DateTime d) =>
        '${d.year}-${d.month.toString().padLeft(2, '0')}-'
        '${d.day.toString().padLeft(2, '0')}';

    final now = DateTime(2026, 8, 15);

    test('today is fresh', () {
      expect(WidgetService.isStale(at(label(now)), now: now), isFalse);
    });

    test('last night is fresh — it is the normal state of every metric here',
        () {
      expect(
          WidgetService.isStale(at(label(DateTime(2026, 8, 14))), now: now),
          isFalse);
    });

    test('anything older is stale', () {
      expect(WidgetService.isStale(at(label(DateTime(2026, 8, 13))), now: now),
          isTrue);
      expect(WidgetService.isStale(at(label(DateTime(2026, 7, 30))), now: now),
          isTrue);
    });

    // Only bites where the device clock observes DST (e.g.
    // TZ=America/New_York): 2027-03-13 → 03-15 spans the 23 h spring-forward
    // day, so the two local midnights are 47 h apart.
    test('two calendar days back is stale across a spring-forward night', () {
      expect(
          WidgetService.isStale(at('2027-03-13'),
              now: DateTime(2027, 3, 15, 9)),
          isTrue);
      expect(
          WidgetService.isStale(at('2027-03-14'),
              now: DateTime(2027, 3, 15, 23, 59)),
          isFalse);
    });

    test('an unknown age is not a claim of staleness', () {
      expect(
          WidgetService.isStale(TodayData.fromJson({'daily': const {}}),
              now: now),
          isFalse);
    });

    test('an old held-over night does not hide today\'s strain', () async {
      final d = DateTime.now();
      await WidgetService.push(TodayData.fromJson({
        'daily': {'readiness': 74, 'strain': 9.1},
        'sleep': {'duration_min': 437},
        'status': {
          'today_day': todayLabel(),
          'activity_day': todayLabel(),
          'overnight_day': label(DateTime(d.year, d.month, d.day - 2)),
          'overnight_state': 'building',
          'showing_prior_overnight': true,
        },
      }));
      expect(written['has_data'], isTrue);
      expect(written['strain'], 9.1);
      expect(written['readiness'], -1);
      expect(written['sleep_min'], -1);
    });

    test('a stale snapshot is published with has_data false', () async {
      await WidgetService.push(at('2020-01-01'));
      expect(written['has_data'], isFalse);
      // The numbers are still written — the native readers just don't show
      // them — so nothing has to be invented when the app catches up.
      expect(written['sleep_min'], 437);
    });
  });

  // app.dart's resume path, app_state.dart's post-derive path and the iOS
  // background wake path all call WidgetService.refresh->push() unawaited,
  // with nothing serializing overlapping calls. push() writes ~20 keys with
  // an `await` between each, so without a lock two concurrent calls with
  // different snapshots can interleave their writes field-by-field.
  group('concurrent push() calls never interleave', () {
    late List<Object?> order;

    setUp(() {
      order = [];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      // Force a task-queue hop on every write so two overlapping push() calls
      // are guaranteed to interleave (if nothing serializes them) instead of
      // one call's ~20 writes happening to run back-to-back by luck.
      messenger.setMockMethodCallHandler(const MethodChannel('home_widget'),
          (call) async {
        await Future.delayed(Duration.zero);
        if (call.method == 'saveWidgetData') {
          final args = (call.arguments as Map).cast<String, Object?>();
          written[args['id'] as String] = args['data'];
          order.add(args['data']);
        }
        return true;
      });
    });

    // Distinct in nearly every field push() writes, so almost every value on
    // the wire is attributable to exactly one call.
    TodayData snapshot(double readiness, int sleepMin, String coachTitle) =>
        TodayData.fromJson({
          'daily': {
            'readiness': readiness,
            'strain': readiness / 10,
            'resting_hr': readiness + 10,
          },
          'sleep': {
            'duration_min': sleepMin,
            'need_min': sleepMin + 60,
            'efficiency': readiness,
          },
          'coach': {
            'plan': [
              {'title': coachTitle},
            ],
          },
        });

    test('two overlapping calls write as two contiguous blocks, never mixed',
        () async {
      final valuesA = snapshot(40, 300, 'snapshot A plan');
      final valuesB = snapshot(90, 500, 'snapshot B plan');
      final aTokens = {40, 40.0, 4.0, 50, 300, 360, 'snapshot A plan'};
      final bTokens = {90, 90.0, 9.0, 100, 500, 560, 'snapshot B plan'};

      final a = WidgetService.push(valuesA);
      final b = WidgetService.push(valuesB);
      await Future.wait([a, b]);

      // Reduce the recorded wire order to which call each attributable value
      // came from (dropping shared/ambiguous values like -1 sentinels or
      // booleans), then assert the result is at most two contiguous runs —
      // i.e. call A's writes and call B's writes never take turns.
      final attributed = order
          .where((v) => aTokens.contains(v) || bTokens.contains(v))
          .map((v) => aTokens.contains(v) ? 'A' : 'B')
          .toList();
      expect(attributed, isNotEmpty,
          reason: 'the mock recorded no attributable writes at all');
      var runs = 1;
      for (var i = 1; i < attributed.length; i++) {
        if (attributed[i] != attributed[i - 1]) runs++;
      }
      expect(runs, lessThanOrEqualTo(2),
          reason: 'writes from the two push() calls interleaved: $attributed');

      // And the two headline fields agree with each other (same call).
      final finalReadiness = written['readiness'];
      final finalCoach = written['coach_line'];
      if (finalReadiness == 40) {
        expect(finalCoach, 'snapshot A plan');
      } else {
        expect(finalReadiness, 90);
        expect(finalCoach, 'snapshot B plan');
      }
    });
  });
}
