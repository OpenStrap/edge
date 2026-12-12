// Last night's vitals reach Home sooner, without moving the readiness gate:
//
//  * respiratory rate and skin temperature travel on provisional keys while
//    the night settles, like resting HR and HRV already did;
//  * a strap that went quiet at wake never moves the data edge again, so a
//    connected drain that came back empty 30 min past the wake confirms it
//    (night_in_progress → provisional) instead of waiting out the 12 h
//    give-up. It never settles the night: overnight_state, and so the
//    readiness pin and the briefing, still wait for the edge (#448).

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_home_vitals_sooner_test.db';
  });

  setUp(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  // Woke three hours ago; the strap recorded nothing after.
  final wake = nowSec - 3 * 3600;
  final onset = wake - 7 * 3600;

  Future<void> seedTonight() => LocalDb.putDayResult(
        dayId: todayLabel(),
        algoVersion: kAlgoVersion,
        payloadJson: jsonEncode({
          'data_edge_sec': wake,
          'scalars': {
            'readiness': 61,
            'rhr': 52,
            'rmssd': 48,
            'resp_rate': 14.21,
            'skin_temp_z': 0.4,
          },
          'sleep': {
            'window': {
              'value': {'onset_ms': onset * 1000, 'offset_ms': wake * 1000},
            },
            'accounting': {
              'value': {'tst_sec': 25200},
            },
          },
        }),
        windowJson: jsonEncode({
          'onset_ms': onset * 1000,
          'offset_ms': wake * 1000,
        }),
      );

  Future<Map<String, dynamic>> today() =>
      LocalRepositoryImpl(getProfileMap: () => {}).getToday();

  test('an unconfirmed night serves all four vitals provisionally', () async {
    await seedTonight();
    await LocalDb.refreshComputeFreshness();

    final t = await today();
    final status = t['status'] as Map;
    expect(status['recovery_state'], 'night_in_progress');
    expect(status['overnight_state'], isNot('ready'));
    expect((t['resp_provisional'] as Map)['value'], 14.2);
    expect((t['resp_provisional'] as Map)['provisional'], true);
    expect((t['skin_temp_provisional'] as Map)['value'], 0.4);
    expect((t['skin_temp_provisional'] as Map)['provisional'], isNull,
        reason: "the block's own flag means a settle band, not this night");
    // The settled side is still withheld (#578).
    expect(t['resp'], isNull);
    expect((t['skin_temp'] as Map)['value'], isNull);
  });

  test('an empty drain past the wake confirms it without settling the night',
      () async {
    await seedTonight();
    await LocalDb.noteDrainedEmpty(atSec: nowSec, frontierSec: wake);
    await LocalDb.refreshComputeFreshness();

    final t = await today();
    final status = t['status'] as Map;
    expect(status['recovery_state'], 'provisional');
    expect(status['overnight_state'], isNot('ready'),
        reason: 'the readiness gate still waits for the edge or the give-up');
  });

  test('an empty drain whose frontier is past this row confirms nothing',
      () async {
    await seedTonight();
    // The band had an hour more than the row was derived on.
    await LocalDb.noteDrainedEmpty(atSec: nowSec, frontierSec: wake + 3600);
    await LocalDb.refreshComputeFreshness();

    final t = await today();
    expect((t['status'] as Map)['recovery_state'], 'night_in_progress');
  });

  test('an empty drain whose frontier is far behind this row confirms nothing',
      () async {
    await seedTonight();
    // An older drain (or another band's): its frontier is hours behind.
    await LocalDb.noteDrainedEmpty(atSec: nowSec, frontierSec: wake - 3600);
    await LocalDb.refreshComputeFreshness();

    final t = await today();
    expect((t['status'] as Map)['recovery_state'], 'night_in_progress');
  });
}
