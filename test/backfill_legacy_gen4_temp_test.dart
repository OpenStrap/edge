// Backfills rewrite old days under kAlgoVersion; a pre-cutover gen4 day must
// not carry its u16@68 skin temp across that rewrite (it would pass the
// version masks in the baseline and the cross-day record).

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/compute/derivation_engine.dart'
    show kAlgoVersion, kGen4TempCutover, isLegacyGen4Temp, skinTempBaselineNights;
import 'package:openstrap_edge/compute/readiness_calibration_backfill.dart';
import 'package:openstrap_edge/compute/strain_backfill.dart';
import 'package:openstrap_edge/data/day_label.dart' show dayLabelOf;
import 'package:openstrap_edge/data/db.dart';

Future<void> seed(String day, Map<String, dynamic> bundle,
    {required int version, required Map<String, double?> series}) async {
  await LocalDb.putDayResult(
    dayId: day,
    algoVersion: version,
    payloadJson: jsonEncode(bundle),
    windowJson: '{}',
    finalized: true,
    series: series,
    deviceFamily: 'gen4',
  );
}

Future<bool> hasTemp(String day) async => (await LocalDb.metricSeries(
        'skin_temp_adc'))
    .any((r) => r['date'] == day);

Future<bool> hasTempZ(String day) async =>
    (await LocalDb.metricSeries('skin_temp_z')).any((r) => r['date'] == day);

Map<String, dynamic> scalarsOf(Map<String, dynamic> row) =>
    ((jsonDecode(row['payload_json'] as String) as Map)['scalars'] as Map)
        .cast<String, dynamic>();

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_backfill_legacy_temp_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('isLegacyGen4Temp: only old gen4 or unstamped family', () {
    expect(isLegacyGen4Temp(kGen4TempCutover - 1, 'gen4'), isTrue);
    expect(isLegacyGen4Temp(kGen4TempCutover - 1, null), isTrue);
    expect(isLegacyGen4Temp(kGen4TempCutover - 1, 'gen5'), isFalse);
    expect(isLegacyGen4Temp(kGen4TempCutover, 'gen4'), isFalse);
  });

  test('strain backfill drops legacy @68 temp from payload and series',
      () async {
    final wake = [for (var i = 0; i < 600; i++) {'t': i * 60, 'v': 12.0}];
    await seed(
      '2026-07-09',
      {
        'device_family': 'gen4',
        'scalars': {
          'trimp': 177.8,
          'strain': 12.0,
          'skin_temp_z': 0.4,
          'skin_temp_adc': 4100.0,
        },
        'series': {'strain_curve': wake},
      },
      version: kStrainRescaleAlgo - 1,
      series: {
        'trimp': 177.8,
        'strain': 12.0,
        'skin_temp_adc': 4100.0,
        'skin_temp_z': 0.4
      },
    );
    // Data edge: puts 07-09 outside raw retention so it is rescaled here.
    await seed('2026-08-20', {'scalars': {'trimp': 1.0, 'strain': 1.0}},
        version: kAlgoVersion, series: {'trimp': 1.0, 'strain': 1.0});
    // Inside the 28 day window the quiet level is read over.
    final now = DateTime.now();
    for (var d = 1; d <= 7; d++) {
      await LocalDb.putMetricSeriesValue(
          dayLabelOf(DateTime(now.year, now.month, now.day - d)),
          'quiet_hrr',
          0.20);
    }
    final r = await backfillStrainScale(female: false);
    expect(r.bundleDays, 1);
    final row = (await LocalDb.dayResult('2026-07-09'))!;
    expect(row['algo_version'], kStrainRescaleAlgo);
    expect(scalarsOf(row).containsKey('skin_temp_z'), isFalse);
    expect(scalarsOf(row).containsKey('skin_temp_adc'), isFalse);
    expect(await hasTemp('2026-07-09'), isFalse);
    expect(await hasTempZ('2026-07-09'), isFalse);
  });

  test('readiness backfill drops legacy @68 temp from payload and series',
      () async {
    await seed(
      '2026-08-01',
      {
        'device_family': 'gen4',
        'scalars': {
          'readiness': 60.0,
          'skin_temp_z': 0.4,
          'skin_temp_adc': 4100.0,
        },
        'clinical': {
          'readiness_composite': {
            'value': {'score': 60.0, 'composite_z': 0.4},
            'drivers': [
              {'label': 'HRV', 'contribution': 0.4, 'detail': 'oriented robust-z (median+MAD)=0.4'},
            ],
          },
        },
      },
      version: 111,
      series: {'readiness': 60.0, 'skin_temp_adc': 4100.0, 'skin_temp_z': 0.4},
    );
    await backfillReadinessCalibration(
        rawDays: () async => const {},
        zHistoryLoader: () async => (_, _) => const <double>[]);
    final row = (await LocalDb.dayResult('2026-08-01'))!;
    expect(row['algo_version'], kAlgoVersion);
    expect(scalarsOf(row).containsKey('skin_temp_adc'), isFalse);
    expect(await hasTemp('2026-08-01'), isFalse);
    expect(await hasTempZ('2026-08-01'), isFalse);
  });

  test('a partial row still drops the series rows named in dropSeries',
      () async {
    await LocalDb.putMetricSeriesValue('2026-09-05', 'skin_temp_adc', 4100.0);
    await LocalDb.putMetricSeriesValue('2026-09-05', 'skin_temp_z', 0.4);
    await LocalDb.putDayResult(
      dayId: '2026-09-05',
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode({'scalars': <String, dynamic>{}}),
      windowJson: '{}',
      partial: true,
      series: const {'strain': 3.0},
      dropSeries: const {'skin_temp_adc', 'skin_temp_z'},
      deviceFamily: 'gen4',
    );
    expect(await hasTemp('2026-09-05'), isFalse);
    expect(await hasTempZ('2026-09-05'), isFalse);
    // The partial row still writes no series of its own.
    expect(
        (await LocalDb.metricSeries('strain'))
            .any((r) => r['date'] == '2026-09-05'),
        isFalse);
  });

  test('need_baseline night count ignores legacy-only rows', () async {
    // Earlier tests left the only skin_temp_adc rows cleared; add a legacy one.
    await seed('2026-09-01', {'device_family': 'gen4', 'scalars': {}},
        version: kGen4TempCutover - 1, series: {'skin_temp_adc': 4100.0});
    expect(await skinTempBaselineNights(), 0);
    await seed('2026-09-02', {'device_family': 'gen4', 'scalars': {}},
        version: kGen4TempCutover, series: {'skin_temp_adc': 31.0});
    expect(await skinTempBaselineNights(), 1);
  });
}
