// A failing Auto Wake observation query in the headless re-arm must not abort
// fixed-alarm arming; the helper keeps the persisted (sanitized) Auto Wake
// state and lets the caller continue to arm the resolved target.

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/auto_wake.dart';
import 'package:openstrap_edge/state/auto_wake_runtime.dart';
import 'package:openstrap_edge/sync/background_sync.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';

const _config = AutoWakeConfig(
  enabled: true,
  weekdaysMask: 0x7F,
  emergencyHour: 10,
  emergencyMinute: 0,
  maxSleepMinutes: 600,
  smartWindowMinutes: 30,
);

void main() {
  late String dir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    LocalDb.dbName = 'openstrap_auto_wake_headless_error_test.db';
    dir = await databaseFactory.getDatabasesPath();
    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test(
    'reconcile failure retains stored Auto Wake state instead of throwing',
    () async {
      final db = await LocalDb.instance;
      final prefs = await SharedPreferences.getInstance();
      await writeAutoWakeConfig(prefs, _config);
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
      // The observation query now throws while everything else still works.
      await db.execute('DROP TABLE decoded_onehz');

      final auto = await reconcileHeadlessAutoWake(
        prefs: prefs,
        remoteId: 'BAND-A',
        now: DateTime(2026, 6, 1, 21, 30),
        resetGeneration: ResetGate.generation,
      );
      expect(auto.config, _config);
      expect(auto.plan, plan);
      expect(auto.spentNight, isNull);
    },
  );
}
