// With no row for today, every today read falls back to the latest complete
// day. That fallback fetched and decoded all 14 recent payloads to use one;
// it now reads day ids and decodes one day at a time, newest first.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart' show kAlgoVersion;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';

Future<void> _put(String day, {required double strain, required bool slept}) =>
    LocalDb.putDayResult(
      dayId: day,
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode({
        'date': day,
        'scalars': {'strain': strain},
        if (slept)
          'sleep': {
            'accounting': {
              'value': {'tst_sec': 420 * 60},
            },
          },
      }),
      windowJson: '{}',
    );

void main() {
  late LocalRepositoryImpl repo;
  final n = DateTime.now();
  String ago(int d) => dayLabelOf(DateTime(n.year, n.month, n.day - d));

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_latest_bundle_lazy_test.db';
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

  test('stops at the newest day with sleep, decoding only up to it', () async {
    await _put(ago(1), strain: 4, slept: false);
    await _put(ago(2), strain: 9, slept: true);
    for (var d = 3; d < 10; d++) {
      await _put(ago(d), strain: 1, slept: true);
    }
    final before = LocalRepositoryImpl.bundleDecodes;
    final s = await repo.getDayStrain(todayLabel());
    expect(s['strain'], 9);
    expect(LocalRepositoryImpl.bundleDecodes - before, 2,
        reason: 'yesterday (no sleep) and the day before, nothing older');
  });
}
