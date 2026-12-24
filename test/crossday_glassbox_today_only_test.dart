// The readiness inputs in the crossday rollup are one night's. The rollup may
// be served for days after it was built; those inputs may not, or an earlier
// night's HRV and resting HR read as today's.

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
    LocalDb.dbName = 'crossday_glassbox_today_only_test.db';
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

  Future<Map<String, dynamic>> insightsBuiltFor(String day) async {
    await LocalDb.putBaseline(
      'crossday',
      jsonEncode({
        'algo_version': kAlgoVersion,
        'built_for_day': day,
        'readiness_glassbox': {
          'value': {
            'breakdown': [
              {'label': 'HRV'},
            ],
          },
        },
        'load': {'value': 1},
      }),
    );
    return LocalRepositoryImpl(getProfileMap: () => const {}).getInsights();
  }

  test('yesterday\'s rollup keeps its load but not its night\'s inputs',
      () async {
    final now = DateTime.now();
    final cd = await insightsBuiltFor(
        dayLabelOf(DateTime(now.year, now.month, now.day - 1)));
    expect(cd.containsKey('readiness_glassbox'), isFalse);
    expect(cd['load'], isNotNull);
  });

  test('today\'s rollup keeps the inputs', () async {
    final cd = await insightsBuiltFor(todayLabel());
    expect(cd.containsKey('readiness_glassbox'), isTrue);
  });
}
