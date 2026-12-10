import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/compute/hr_energy_line.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _t0 = 1_700_000_000;

/// A straight 70 min walk at 80 m/min, heart rate held at 105.
({List<Map<String, dynamic>> route, List<Map<String, dynamic>> hr}) _walk() {
  final route = <Map<String, dynamic>>[
    for (var s = 0; s <= 70 * 60; s += 5)
      {
        'ts_ms': (_t0 + s) * 1000,
        'lat': 48.0 + 80.0 * s / 60 / 111195.0,
        'lng': 2.0,
        'alt': 100.0,
        'accuracy': 5.0,
      },
  ];
  final hr = <Map<String, dynamic>>[
    for (var s = 0; s <= 70 * 60; s++) {'rec_ts': _t0 + s, 'hr': 105},
  ];
  return (route: route, hr: hr);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await LocalDb.close();
    LocalDb.dbName = 'hr_energy_line_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDown(() async => LocalDb.close());

  test('nothing is stored until a session is folded', () async {
    expect(await HrEnergyLine.load(), isNull);
  });

  test('a GPS walk teaches the line and is counted once', () async {
    final w = _walk();
    final first = await HrEnergyLine.foldSession(
        id: 'w1', type: 'walking', route: w.route, hrRows: w.hr, restingHr: 55);
    expect(first, isTrue);
    final stats = (await HrEnergyLine.load())!;
    expect(stats.minutes, greaterThan(60));
    final slope =
        ana.HrEnergyFit.slopePerKg(stats, restingHr: 55, hrmax: 185)!;
    expect(slope, closeTo(0.0008, 1e-5));

    // A re-score of the same session must not count it twice.
    final again = await HrEnergyLine.foldSession(
        id: 'w1', type: 'walking', route: w.route, hrRows: w.hr, restingHr: 55);
    expect(again, isFalse);
    expect((await HrEnergyLine.load())!.minutes, stats.minutes);
  });

  test('only outdoor on-foot sessions teach it', () async {
    final w = _walk();
    for (final t in ['treadmill', 'rucking', 'cycling', null]) {
      expect(
          await HrEnergyLine.foldSession(
              id: 'x-$t',
              type: t,
              route: w.route,
              hrRows: w.hr,
              restingHr: 55),
          isFalse,
          reason: '$t');
    }
    expect(await HrEnergyLine.load(), isNull);
  });

  test('without a resting HR there is nothing to anchor the line to', () async {
    final w = _walk();
    expect(
        await HrEnergyLine.foldSession(
            id: 'w2',
            type: 'walking',
            route: w.route,
            hrRows: w.hr,
            restingHr: null),
        isFalse);
  });
}
