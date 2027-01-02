// Runtime glue for Auto Wake: the SQL 1-minute aggregate, SharedPreferences
// persistence (config travels, plan does not), plan reconciliation from real
// decoded_onehz rows, re-arm bookkeeping and false-onset discard.

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/auto_wake.dart';
import 'package:openstrap_edge/state/auto_wake_runtime.dart';
import 'package:openstrap_edge/state/wake_context.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';

AutoWakeConfig _config({
  int mask = 0x7F,
  int maxSleep = 600,
  int smart = 30,
  int eh = 10,
  int em = 0,
}) => AutoWakeConfig(
  enabled: true,
  weekdaysMask: mask,
  emergencyHour: eh,
  emergencyMinute: em,
  maxSleepMinutes: maxSleep,
  smartWindowMinutes: smart,
);

/// Insert [minutes] of 1 Hz rows from [start] (local minute). [dev] sets the
/// constant accel deviation from 1 g via az = sqrt(1 + dev), var = 0.
Future<void> _addMinutes(
  Database db,
  DateTime start,
  int minutes, {
  int perMinute = 30,
  double hr = 58,
  double dev = 0.01,
  int startCounter = 0,
}) async {
  final batch = db.batch();
  var counter = startCounter;
  final az = math.sqrt(1 + dev);
  for (var m = 0; m < minutes; m++) {
    final minuteSec =
        start.add(Duration(minutes: m)).millisecondsSinceEpoch ~/ 1000;
    for (var s = 0; s < perMinute; s++) {
      final recTs = minuteSec + s;
      batch.insert('decoded_onehz', {
        'device_id': '',
        'ts_ms': recTs * 1000,
        'rec_ts': recTs,
        'counter': counter++,
        'hr': hr,
        'ax': 0.0,
        'ay': 0.0,
        'az': az,
      });
    }
  }
  await batch.commit(noResult: true);
}

void main() {
  late Database db;
  late String dir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    LocalDb.dbName = 'openstrap_auto_wake_runtime_test.db';
    dir = await databaseFactory.getDatabasesPath();
    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    db = await LocalDb.instance;
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  group('onehzMinuteBucketsBetween', () {
    test(
      'aggregates per minute, filters invalid rows and keeps the SQL shape',
      () async {
        final start = DateTime(2026, 6, 1, 22, 0);
        await _addMinutes(db, start, 2, perMinute: 30, hr: 60, dev: 0.01);
        // Invalid HR and null accelerometer rows in the same first minute must
        // not count toward n or the mean.
        final firstSec = start.millisecondsSinceEpoch ~/ 1000;
        await db.insert('decoded_onehz', {
          'device_id': '',
          'ts_ms': (firstSec + 40) * 1000,
          'rec_ts': firstSec + 40,
          'counter': 9000,
          'hr': 250,
          'ax': 0.0,
          'ay': 0.0,
          'az': 1.0,
        });
        await db.insert('decoded_onehz', {
          'device_id': '',
          'ts_ms': (firstSec + 41) * 1000,
          'rec_ts': firstSec + 41,
          'counter': 9001,
          'hr': 60,
          'ax': null,
          'ay': null,
          'az': null,
        });
        // Another device's overlapping recording (e.g. a Polar Loop import)
        // must not contribute to the primary band's minute aggregate.
        for (var s = 0; s < 10; s++) {
          final recTs = firstSec + s;
          await db.insert('decoded_onehz', {
            'device_id': 'POLAR-LOOP',
            'ts_ms': recTs * 1000,
            'rec_ts': recTs,
            'counter': 9100 + s,
            'hr': 150.0,
            'ax': 1.0,
            'ay': 1.0,
            'az': 1.0,
          });
        }

        final rows = await LocalDb.onehzMinuteBucketsBetween(
          firstSec,
          firstSec + 119,
        );
        expect(rows, hasLength(2));
        final first = AutoWakeMinuteBucket.tryFromRow(rows.first)!;
        expect(first.minTs, firstSec);
        expect(first.n, 30);
        expect(first.hrMean, closeTo(60, 0.001));
        expect(first.accelDev, closeTo(0.01, 0.001));
        expect(first.accelVar, closeTo(0, 0.001));
        final second = AutoWakeMinuteBucket.tryFromRow(rows.last)!;
        expect(second.minTs, firstSec + 60);
        expect(second.n, 30);
      },
    );
  });

  group('persistence helpers', () {
    test(
      'config travels and malformed stored JSON falls back to off',
      () async {
        final prefs = await SharedPreferences.getInstance();
        expect(readAutoWakeConfig(prefs).isEffective, isFalse);
        await writeAutoWakeConfig(prefs, _config());
        expect(readAutoWakeConfig(prefs).isEffective, isTrue);
        await prefs.setString(kAutoWakeConfigKey, '{"enabled":true}');
        final broken = readAutoWakeConfig(prefs);
        expect(broken.enabled, isFalse);
        expect(broken.isEffective, isFalse);
      },
    );

    test('active plan persist/read/clear and spent night marker', () async {
      final prefs = await SharedPreferences.getInstance();
      final plan = AutoWakeActivePlan(
        nightDayLabel: '2026-06-02',
        onsetTsSec: DateTime(2026, 6, 1, 22).millisecondsSinceEpoch ~/ 1000,
        trusted: true,
        windowStartEpoch:
            DateTime(2026, 6, 2, 6).millisecondsSinceEpoch ~/ 1000,
        deadlineEpoch:
            DateTime(2026, 6, 2, 6, 30).millisecondsSinceEpoch ~/ 1000,
        emergencyEpoch: DateTime(2026, 6, 2, 10).millisecondsSinceEpoch ~/ 1000,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: false,
        armedRemoteId: 'BAND-A',
      );
      await writeAutoWakeActivePlan(prefs, plan);
      expect(readAutoWakeActivePlan(prefs), plan);

      final rearmed = await updateAutoWakePlanRearmed(
        prefs,
        plan.deadlineEpoch,
        now: DateTime(2026, 6, 2, 1),
      );
      expect(rearmed!.rearmedToDeadline, isTrue);
      expect(readAutoWakeActivePlan(prefs)!.rearmedToDeadline, isTrue);

      final notRearmed = await updateAutoWakePlanRearmed(
        prefs,
        plan.emergencyEpoch,
        now: DateTime(2026, 6, 2, 1),
      );
      expect(notRearmed!.rearmedToDeadline, isFalse);
      expect(readAutoWakeSpentNight(prefs), isNull);

      await clearAutoWakeActivePlan(prefs);
      expect(readAutoWakeActivePlan(prefs), isNull);

      await markAutoWakeNightSpent(prefs, DateTime(2026, 6, 2, 6, 30));
      expect(readAutoWakeSpentNight(prefs), '2026-06-02');
      expect(prefs.getString(kAutoWakeSpentNightKey), '2026-06-02');
      await markAutoWakeNightSpent(prefs, DateTime(2026, 6, 2, 15, 0));
      expect(
        readAutoWakeSpentNight(prefs),
        '2026-06-02',
        reason: 'an afternoon alarm spends only its own calendar day',
      );
    });

    test('replacing an armed deadline after it passed marks the day spent',
        () async {
      final prefs = await SharedPreferences.getInstance();
      final plan = AutoWakeActivePlan(
        nightDayLabel: '2026-06-02',
        onsetTsSec: DateTime(2026, 6, 1, 23).millisecondsSinceEpoch ~/ 1000,
        trusted: true,
        windowStartEpoch:
            DateTime(2026, 6, 2, 6, 30).millisecondsSinceEpoch ~/ 1000,
        deadlineEpoch: DateTime(2026, 6, 2, 7).millisecondsSinceEpoch ~/ 1000,
        emergencyEpoch: DateTime(2026, 6, 2, 10).millisecondsSinceEpoch ~/ 1000,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: false,
        armedRemoteId: 'BAND-A',
        rearmedToDeadline: true,
      );
      await writeAutoWakeActivePlan(prefs, plan);
      final tomorrow = DateTime(2026, 6, 3, 10).millisecondsSinceEpoch ~/ 1000;
      final updated = await updateAutoWakePlanRearmed(
        prefs,
        tomorrow,
        now: DateTime(2026, 6, 2, 7, 2),
      );
      expect(updated!.rearmedToDeadline, isFalse);
      expect(readAutoWakeSpentNight(prefs), '2026-06-02');
      final wake = resolveActiveWakeContext(
        alarms: const [],
        config: _config(),
        plan: updated,
        spentNightLabel: readAutoWakeSpentNight(prefs),
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 2, 7, 2),
      );
      expect(wake.targetArmAt, DateTime(2026, 6, 3, 10));
    });

    test('replacing the target before the deadline keeps recovery', () async {
      final prefs = await SharedPreferences.getInstance();
      final plan = AutoWakeActivePlan(
        nightDayLabel: '2026-06-02',
        onsetTsSec: DateTime(2026, 6, 1, 23).millisecondsSinceEpoch ~/ 1000,
        trusted: true,
        windowStartEpoch:
            DateTime(2026, 6, 2, 6, 30).millisecondsSinceEpoch ~/ 1000,
        deadlineEpoch: DateTime(2026, 6, 2, 7).millisecondsSinceEpoch ~/ 1000,
        emergencyEpoch: DateTime(2026, 6, 2, 10).millisecondsSinceEpoch ~/ 1000,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: false,
        armedRemoteId: 'BAND-A',
        rearmedToDeadline: true,
      );
      await writeAutoWakeActivePlan(prefs, plan);
      final updated = await updateAutoWakePlanRearmed(
        prefs,
        DateTime(2026, 6, 3, 10).millisecondsSinceEpoch ~/ 1000,
        now: DateTime(2026, 6, 2, 6),
      );
      expect(updated!.rearmedToDeadline, isFalse);
      expect(readAutoWakeSpentNight(prefs), isNull);
    });

    test('a never-armed passed deadline keeps today fallback selection',
        () async {
      final prefs = await SharedPreferences.getInstance();
      final plan = AutoWakeActivePlan(
        nightDayLabel: '2026-06-02',
        onsetTsSec: DateTime(2026, 6, 1, 23).millisecondsSinceEpoch ~/ 1000,
        trusted: true,
        windowStartEpoch:
            DateTime(2026, 6, 2, 6, 30).millisecondsSinceEpoch ~/ 1000,
        deadlineEpoch: DateTime(2026, 6, 2, 7).millisecondsSinceEpoch ~/ 1000,
        emergencyEpoch: DateTime(2026, 6, 2, 10).millisecondsSinceEpoch ~/ 1000,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: false,
        armedRemoteId: 'BAND-A',
      );
      await writeAutoWakeActivePlan(prefs, plan);
      final updated = await updateAutoWakePlanRearmed(
        prefs,
        plan.emergencyEpoch,
        now: DateTime(2026, 6, 2, 7, 2),
      );
      expect(updated!.rearmedToDeadline, isFalse);
      expect(readAutoWakeSpentNight(prefs), isNull);
      final wake = resolveActiveWakeContext(
        alarms: const [],
        config: _config(),
        plan: updated,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 2, 7, 2),
      );
      expect(wake.source, WakeSource.autoEmergency);
      expect(wake.targetArmAt, DateTime(2026, 6, 2, 10));
    });
  });

  group('reconcileAutoWakeNight', () {
    test(
      'trusted onset persists a plan, then a false onset clears it',
      () async {
        final prefs = await SharedPreferences.getInstance();
        await writeAutoWakeConfig(prefs, _config());

        // Awake 21:40–21:59 (HR 80, movement), asleep from 22:00 (HR 58).
        await _addMinutes(
          db,
          DateTime(2026, 6, 1, 21, 40),
          20,
          hr: 80,
          dev: 0.12,
        );
        await _addMinutes(
          db,
          DateTime(2026, 6, 1, 22, 0),
          41,
          hr: 58,
          dev: 0.01,
          startCounter: 100000,
        );

        final now = DateTime(2026, 6, 1, 23);
        final r = await reconcileAutoWakeNight(
          prefs: prefs,
          pairedRemoteId: 'BAND-A',
          now: now,
        );
        expect(r.planChanged, isTrue);
        expect(r.plan, isNotNull);
        final plan = r.plan!;
        expect(plan.nightDayLabel, '2026-06-02');
        expect(plan.trusted, isTrue);
        expect(plan.armedRemoteId, 'BAND-A');
        expect(plan.rearmedToDeadline, isFalse);
        expect(plan.onset, DateTime(2026, 6, 1, 22));
        expect(plan.sleepNeedMin, kAutoWakeDefaultSleepNeedMin);
        expect(plan.sleepNeedIsEstimate, isTrue);
        // 22:00 + 8 h need = 06:00, + 30 min smart window = 06:30;
        // 22:00 + 10 h max sleep = 08:00, so the deadline is 06:30.
        expect(plan.windowStart, DateTime(2026, 6, 2, 6));
        expect(plan.deadline, DateTime(2026, 6, 2, 6, 30));
        expect(plan.emergency, DateTime(2026, 6, 2, 10));
        expect(readAutoWakeActivePlan(prefs), plan);

        // Re-running with no new data keeps the same plan and its rearm flag.
        await updateAutoWakePlanRearmed(prefs, plan.deadlineEpoch);
        final again = await reconcileAutoWakeNight(
          prefs: prefs,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 1, 23, 5),
        );
        expect(again.planChanged, isFalse);
        expect(again.plan!.rearmedToDeadline, isTrue);

        // Getting back up at 22:41 (within 90 min) rejects the onset and clears
        // the plan so the caller can restore the emergency fallback.
        await _addMinutes(
          db,
          DateTime(2026, 6, 1, 22, 41),
          25,
          hr: 80,
          dev: 0.12,
          startCounter: 300000,
        );
        final discarded = await reconcileAutoWakeNight(
          prefs: prefs,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 1, 23, 15),
        );
        expect(discarded.planChanged, isTrue);
        expect(discarded.plan, isNull);
        expect(readAutoWakeActivePlan(prefs), isNull);
      },
    );

    test('a plan owned by another band is cleared, never reused', () async {
      final prefs = await SharedPreferences.getInstance();
      await writeAutoWakeConfig(prefs, _config());
      final foreign = AutoWakeActivePlan(
        nightDayLabel: '2026-06-02',
        onsetTsSec: DateTime(2026, 6, 1, 22).millisecondsSinceEpoch ~/ 1000,
        trusted: true,
        windowStartEpoch:
            DateTime(2026, 6, 2, 6).millisecondsSinceEpoch ~/ 1000,
        deadlineEpoch:
            DateTime(2026, 6, 2, 6, 30).millisecondsSinceEpoch ~/ 1000,
        emergencyEpoch: DateTime(2026, 6, 2, 10).millisecondsSinceEpoch ~/ 1000,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: true,
        armedRemoteId: 'BAND-OLD',
      );
      await writeAutoWakeActivePlan(prefs, foreign);
      final r = await reconcileAutoWakeNight(
        prefs: prefs,
        pairedRemoteId: 'BAND-NEW',
        now: DateTime(2026, 6, 2, 1),
      );
      expect(r.plan, isNull);
      expect(r.planChanged, isTrue);
      expect(readAutoWakeActivePlan(prefs), isNull);
    });

    test(
      'after 90 min the trusted plan is locked and not re-detected',
      () async {
        final prefs = await SharedPreferences.getInstance();
        await writeAutoWakeConfig(prefs, _config());
        final plan = AutoWakeActivePlan(
          nightDayLabel: '2026-06-02',
          onsetTsSec: DateTime(2026, 6, 1, 22).millisecondsSinceEpoch ~/ 1000,
          trusted: true,
          windowStartEpoch:
              DateTime(2026, 6, 2, 6).millisecondsSinceEpoch ~/ 1000,
          deadlineEpoch:
              DateTime(2026, 6, 2, 6, 30).millisecondsSinceEpoch ~/ 1000,
          emergencyEpoch:
              DateTime(2026, 6, 2, 10).millisecondsSinceEpoch ~/ 1000,
          sleepNeedMin: 480,
          sleepNeedIsEstimate: true,
          armedRemoteId: 'BAND-A',
          rearmedToDeadline: true,
        );
        await writeAutoWakeActivePlan(prefs, plan);
        // No buckets at all: past the 90-minute guard detection is skipped, so
        // the locked plan survives instead of being wiped by an empty read.
        final r = await reconcileAutoWakeNight(
          prefs: prefs,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 1, 23, 41),
        );
        expect(r.plan, plan);
        expect(r.planChanged, isFalse);
      },
    );

    test('sanitize drops wrong night/emergency/disabled plans', () async {
      final config = _config();
      final plan = AutoWakeActivePlan(
        nightDayLabel: '2026-06-02',
        onsetTsSec: DateTime(2026, 6, 1, 22).millisecondsSinceEpoch ~/ 1000,
        trusted: true,
        windowStartEpoch:
            DateTime(2026, 6, 2, 6).millisecondsSinceEpoch ~/ 1000,
        deadlineEpoch:
            DateTime(2026, 6, 2, 6, 30).millisecondsSinceEpoch ~/ 1000,
        emergencyEpoch: DateTime(2026, 6, 2, 10).millisecondsSinceEpoch ~/ 1000,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: true,
        armedRemoteId: 'BAND-A',
      );
      expect(
        sanitizeAutoWakeActivePlan(
          plan: plan,
          config: config,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 2, 1),
        ),
        plan,
      );
      expect(
        sanitizeAutoWakeActivePlan(
          plan: plan,
          config: config.copyWith(enabled: false),
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 2, 1),
        ),
        isNull,
      );
      expect(
        sanitizeAutoWakeActivePlan(
          plan: plan,
          config: config.copyWith(emergencyHour: 9),
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 2, 1),
        ),
        isNull,
      );
      expect(
        sanitizeAutoWakeActivePlan(
          plan: plan,
          config: config,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 2, 13),
        ),
        isNull,
        reason: 'after noon the cycle belongs to the next morning',
      );
    });

    test(
      'a pending plan with a deadline after noon survives past noon',
      () async {
        final wakeWeekday = DateTime(2026, 6, 2).weekday;
        final lateConfig = _config(mask: 1 << (wakeWeekday - 1), eh: 13, em: 0);
        final latePlan = AutoWakeActivePlan(
          nightDayLabel: '2026-06-02',
          onsetTsSec: DateTime(2026, 6, 2, 4).millisecondsSinceEpoch ~/ 1000,
          trusted: true,
          windowStartEpoch:
              DateTime(2026, 6, 2, 12).millisecondsSinceEpoch ~/ 1000,
          deadlineEpoch:
              DateTime(2026, 6, 2, 12, 30).millisecondsSinceEpoch ~/ 1000,
          emergencyEpoch:
              DateTime(2026, 6, 2, 13).millisecondsSinceEpoch ~/ 1000,
          sleepNeedMin: 480,
          sleepNeedIsEstimate: false,
          armedRemoteId: 'BAND-A',
        );
        expect(
          sanitizeAutoWakeActivePlan(
            plan: latePlan,
            config: lateConfig,
            pairedRemoteId: 'BAND-A',
            now: DateTime(2026, 6, 2, 12, 15),
          ),
          latePlan,
        );
        expect(
          sanitizeAutoWakeActivePlan(
            plan: latePlan,
            config: lateConfig,
            pairedRemoteId: 'BAND-A',
            now: DateTime(2026, 6, 2, 13, 5),
          ),
          isNull,
          reason: 'deadline and emergency fallback have both passed',
        );
      },
    );

    test(
      'reconcile keeps a post-noon deadline plan when tomorrow is inactive',
      () async {
        final prefs = await SharedPreferences.getInstance();
        final wakeWeekday = DateTime(2026, 6, 2).weekday;
        await writeAutoWakeConfig(
          prefs,
          _config(mask: 1 << (wakeWeekday - 1), eh: 13, em: 0),
        );
        final plan = AutoWakeActivePlan(
          nightDayLabel: '2026-06-02',
          onsetTsSec: DateTime(2026, 6, 2, 4).millisecondsSinceEpoch ~/ 1000,
          trusted: true,
          windowStartEpoch:
              DateTime(2026, 6, 2, 12).millisecondsSinceEpoch ~/ 1000,
          deadlineEpoch:
              DateTime(2026, 6, 2, 12, 30).millisecondsSinceEpoch ~/ 1000,
          emergencyEpoch:
              DateTime(2026, 6, 2, 13).millisecondsSinceEpoch ~/ 1000,
          sleepNeedMin: 480,
          sleepNeedIsEstimate: false,
          armedRemoteId: 'BAND-A',
          rearmedToDeadline: true,
        );
        await writeAutoWakeActivePlan(prefs, plan);

        final r = await reconcileAutoWakeNight(
          prefs: prefs,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 2, 12, 15),
        );
        expect(r.plan, plan);
        expect(r.planChanged, isFalse);
        expect(readAutoWakeActivePlan(prefs), plan);
      },
    );

    test(
      'late backfill inside the 90-minute guard rejects a false onset',
      () async {
        final prefs = await SharedPreferences.getInstance();
        await writeAutoWakeConfig(prefs, _config());
        await _addMinutes(
          db,
          DateTime(2026, 6, 1, 21, 40),
          20,
          hr: 80,
          dev: 0.12,
        );
        await _addMinutes(
          db,
          DateTime(2026, 6, 1, 22, 0),
          41,
          hr: 58,
          dev: 0.01,
          startCounter: 100000,
        );
        final initial = await reconcileAutoWakeNight(
          prefs: prefs,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 1, 23),
        );
        expect(initial.plan, isNotNull);
        expect(initial.plan!.onset, DateTime(2026, 6, 1, 22));

        // Awake minutes 75–89 arrive late; the next reconcile is past the 90-min
        // wall-clock guard and must still evaluate the completed span.
        await _addMinutes(
          db,
          DateTime(2026, 6, 1, 23, 15),
          15,
          hr: 80,
          dev: 0.12,
          startCounter: 300000,
        );
        final late = await reconcileAutoWakeNight(
          prefs: prefs,
          pairedRemoteId: 'BAND-A',
          now: DateTime(2026, 6, 1, 23, 31),
        );
        expect(late.planChanged, isTrue);
        expect(late.plan, isNull);
        expect(readAutoWakeActivePlan(prefs), isNull);
      },
    );

    test('post-guard backfill with only an untrusted onset keeps the plan',
        () async {
      final prefs = await SharedPreferences.getInstance();
      await writeAutoWakeConfig(prefs, _config());
      for (final day in ['2026-05-28', '2026-05-29', '2026-05-30']) {
        await LocalDb.putMetricSeriesValue(day, 'rhr', 60);
      }
      // Awake 20:40–20:49, asleep from 20:50 through 22:20.
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 20, 40),
        10,
        perMinute: 60,
        hr: 80,
        dev: 0.09,
      );
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 20, 50),
        91,
        perMinute: 60,
        hr: 55,
        dev: 0.01,
        startCounter: 100000,
      );
      final initial = await reconcileAutoWakeNight(
        prefs: prefs,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 1, 21, 10),
      );
      expect(initial.plan, isNotNull);
      expect(initial.plan!.onset, DateTime(2026, 6, 1, 20, 50));
      expect(initial.plan!.trusted, isTrue);

      // Backfill earlier sleep 20:00–20:19: the detector surfaces that
      // earlier onset, but it is untrusted and must not clear the locked plan.
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 20, 0),
        20,
        perMinute: 60,
        hr: 55,
        dev: 0.01,
        startCounter: 200000,
      );
      final later = await reconcileAutoWakeNight(
        prefs: prefs,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 1, 22, 30),
      );
      expect(later.plan, isNotNull);
      expect(later.plan!.onset, DateTime(2026, 6, 1, 20, 50));
      expect(later.planChanged, isFalse);
    });

    test('post-guard backfill that disproves the stored onset clears the plan',
        () async {
      final prefs = await SharedPreferences.getInstance();
      await writeAutoWakeConfig(prefs, _config());
      for (final day in ['2026-05-28', '2026-05-29', '2026-05-30']) {
        await LocalDb.putMetricSeriesValue(day, 'rhr', 60);
      }
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 20, 40),
        10,
        hr: 80,
        dev: 0.09,
      );
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 20, 50),
        75,
        hr: 55,
        startCounter: 100000,
      );
      final initial = await reconcileAutoWakeNight(
        prefs: prefs,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 1, 21, 10),
      );
      expect(initial.plan!.onset, DateTime(2026, 6, 1, 20, 50));

      // One backfill brings an earlier untrusted candidate and wake minutes
      // that disprove the stored 20:50 onset.
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 20, 0),
        20,
        hr: 55,
        startCounter: 200000,
      );
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 22, 5),
        10,
        hr: 80,
        dev: 0.12,
        startCounter: 300000,
      );
      final later = await reconcileAutoWakeNight(
        prefs: prefs,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 1, 22, 30),
      );
      expect(later.planChanged, isTrue);
      expect(later.plan, isNull);
      expect(readAutoWakeActivePlan(prefs), isNull);
    });

    test('a missed fire keeps the due plan despite a higher sleep need',
        () async {
      final prefs = await SharedPreferences.getInstance();
      await writeAutoWakeConfig(prefs, _config(maxSleep: 720));
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 21, 40),
        20,
        hr: 80,
        dev: 0.12,
      );
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 22, 0),
        100,
        startCounter: 100000,
      );
      final initial = await reconcileAutoWakeNight(
        prefs: prefs,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 2, 0, 0),
      );
      final armed = initial.plan!.copyWith(rearmedToDeadline: true);
      await writeAutoWakeActivePlan(prefs, armed);
      await LocalDb.putMetricSeriesValue('2026-06-01', 'sleep_need_min', 600);

      final due = await reconcileAutoWakeNight(
        prefs: prefs,
        pairedRemoteId: 'BAND-A',
        now: armed.deadline.add(const Duration(minutes: 1)),
      );
      expect(due.planChanged, isFalse);
      expect(due.plan, armed);
      expect(readAutoWakeActivePlan(prefs), armed);
    });

    test('a reset during observation skips the pending plan write', () async {
      final prefs = await SharedPreferences.getInstance();
      await writeAutoWakeConfig(prefs, _config());
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 21, 40),
        20,
        hr: 80,
        dev: 0.12,
      );
      await _addMinutes(
        db,
        DateTime(2026, 6, 1, 22, 0),
        41,
        hr: 58,
        dev: 0.01,
        startCounter: 100000,
      );
      final gen = ResetGate.generation;
      final pending = reconcileAutoWakeNight(
        prefs: prefs,
        pairedRemoteId: 'BAND-A',
        now: DateTime(2026, 6, 1, 23),
        resetGeneration: gen,
      );
      ResetGate.enter();
      try {
        final r = await pending;
        expect(r.plan, isNull);
        expect(r.planChanged, isFalse);
        expect(readAutoWakeActivePlan(prefs), isNull);
      } finally {
        ResetGate.leave();
      }
    });
  });
}
