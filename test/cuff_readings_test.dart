// Cuff blood-pressure readings: putting the two halves back together and
// summarising per source, never across sources.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/health/cuff_readings.dart';
import 'package:openstrap_edge/health/health_measurement_import.dart'
    show kKindDiastolic, kKindSystolic;

Map<String, dynamic> _row(
  String uuid,
  String kind,
  int ts,
  double v, {
  String source = 'Omron Connect',
}) => {
  'uuid': uuid,
  'kind': kind,
  'ts': ts,
  'value': v,
  'unit': 'MILLIMETER_OF_MERCURY',
  'source': source,
};

void main() {
  group('pairCuffReadings', () {
    test('halves with the same time and source make one reading', () {
      final r = pairCuffReadings([
        _row('a', kKindSystolic, 1000, 128),
        _row('a:bp_diastolic', kKindDiastolic, 1000, 82),
      ]);
      expect(r, hasLength(1));
      expect(r.single.systolic, 128);
      expect(r.single.diastolic, 82);
      expect(r.single.source, 'Omron Connect');
      expect(r.single.label, '128/82');
    });

    test('Apple Health halves with their own ids pair the same way', () {
      final r = pairCuffReadings([
        _row('x1', kKindDiastolic, 2000, 79),
        _row('x2', kKindSystolic, 2000, 121),
      ]);
      expect(r.single.label, '121/79');
    });

    test('the same second from two apps stays two readings', () {
      final r = pairCuffReadings([
        _row('a', kKindSystolic, 1000, 128),
        _row('b', kKindSystolic, 1000, 140, source: 'Withings'),
        _row('a:bp_diastolic', kKindDiastolic, 1000, 82),
        _row('c', kKindDiastolic, 1000, 90, source: 'Withings'),
      ]);
      expect(r, hasLength(2));
      expect(
        {for (final x in r) x.source: x.label},
        {'Omron Connect': '128/82', 'Withings': '140/90'},
      );
    });

    test(
      'two readings in the same second pair by their Health Connect ids',
      () {
        final r = pairCuffReadings([
          _row('a', kKindSystolic, 1000, 128),
          _row('b', kKindSystolic, 1000, 140),
          // Stored in the other order: the ids, not the order, decide.
          _row('b:bp_diastolic', kKindDiastolic, 1000, 95),
          _row('a:bp_diastolic', kKindDiastolic, 1000, 82),
        ]);
        expect({for (final x in r) x.label}, {'128/82', '140/95'});
      },
    );

    test(
      'a Health Connect half whose partner is gone is not paired by time',
      () {
        // A's diastolic and B's systolic were rejected on import: the two
        // survivors are halves of different readings.
        final r = pairCuffReadings([
          _row('A', kKindSystolic, 1000, 128),
          _row('B:bp_diastolic', kKindDiastolic, 1000, 82),
        ]);
        expect({for (final x in r) x.label}, {'128/–', '–/82'});
      },
    );

    test('two readings in the same second with no shared id stay halves', () {
      final r = pairCuffReadings([
        _row('x1', kKindSystolic, 1000, 128),
        _row('x2', kKindSystolic, 1000, 140),
        _row('x3', kKindDiastolic, 1000, 82),
        _row('x4', kKindDiastolic, 1000, 95),
      ]);
      expect(r, hasLength(4));
      expect({for (final x in r) x.label}, {'128/–', '140/–', '–/82', '–/95'});
    });

    test('a lone half is shown, not dropped', () {
      final r = pairCuffReadings([_row('a', kKindSystolic, 1000, 128)]);
      expect(r.single.diastolic, isNull);
      expect(r.single.label, '128/–');
    });

    test('newest first, other kinds ignored', () {
      final r = pairCuffReadings([
        _row('old', kKindSystolic, 1000, 120),
        _row('new', kKindSystolic, 5000, 130),
        {..._row('g', 'glucose', 6000, 95)},
      ]);
      expect([for (final x in r) x.systolic], [130, 120]);
    });
  });

  group('summarizeCuffReadings', () {
    test('figures are per source, never blended', () {
      final readings = pairCuffReadings([
        _row('a', kKindSystolic, 1000, 120),
        _row('a:bp_diastolic', kKindDiastolic, 1000, 80),
        _row('b', kKindSystolic, 2000, 130),
        _row('b:bp_diastolic', kKindDiastolic, 2000, 90),
        _row('c', kKindSystolic, 3000, 160, source: 'Withings'),
        _row('d', kKindDiastolic, 3000, 100, source: 'Withings'),
      ]);
      final s = summarizeCuffReadings(readings);
      expect([for (final x in s) x.source], ['Omron Connect', 'Withings']);
      final omron = s.first;
      expect(omron.count, 2);
      expect(omron.meanSystolic, 125);
      expect(omron.meanDiastolic, 85);
      expect(omron.minSystolic, 120);
      expect(omron.maxSystolic, 130);
      expect(omron.first, DateTime.fromMillisecondsSinceEpoch(1000 * 1000));
      expect(omron.last, DateTime.fromMillisecondsSinceEpoch(2000 * 1000));
      final withings = s.last;
      expect(withings.count, 1);
      expect(withings.meanSystolic, 160);
    });

    test('a source with only one half has no figure for the other', () {
      final s = summarizeCuffReadings(
        pairCuffReadings([_row('a', kKindSystolic, 1000, 120)]),
      );
      expect(s.single.meanSystolic, 120);
      expect(s.single.meanDiastolic, isNull);
      expect(s.single.minDiastolic, isNull);
    });

    test('nothing in, nothing out', () {
      expect(summarizeCuffReadings(const []), isEmpty);
    });
  });

  group('loadCuffReadings against the db', () {
    late Directory dir;
    setUp(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      databaseFactory = databaseFactoryFfi;
      LocalDb.dbName = 'openstrap_cuff_readings_test.db';
      dir = Directory(await databaseFactory.getDatabasesPath());
      await LocalDb.close();
      await databaseFactory.deleteDatabase(p.join(dir.path, LocalDb.dbName));
      await LocalDb.instance;
    });
    tearDown(() async {
      await LocalDb.close();
      await databaseFactory.deleteDatabase(p.join(dir.path, LocalDb.dbName));
    });

    test('every reading in the window comes back, however many', () async {
      // More rows in the window than the old 5,000 cap, and some before it.
      const inWindow = 5200;
      await LocalDb.putImportedMeasurements([
        for (var i = 0; i < inWindow; i++) ...[
          {
            'uuid': 's$i',
            'kind': kKindSystolic,
            'ts': 2000000 + i * 60,
            'value': 120.0,
            'unit': 'MILLIMETER_OF_MERCURY',
            'source': 'Omron',
          },
          {
            'uuid': 's$i:bp_diastolic',
            'kind': kKindDiastolic,
            'ts': 2000000 + i * 60,
            'value': 80.0,
            'unit': 'MILLIMETER_OF_MERCURY',
            'source': 'Omron',
          },
        ],
        for (var i = 0; i < 10; i++)
          {
            'uuid': 'old$i',
            'kind': kKindSystolic,
            'ts': 1000 + i,
            'value': 150.0,
            'unit': 'MILLIMETER_OF_MERCURY',
            'source': 'Omron',
          },
      ]);
      final r = await loadCuffReadings(
        from: DateTime.fromMillisecondsSinceEpoch(2000000 * 1000),
      );
      expect(r, hasLength(inWindow));
      expect(r.every((x) => x.label == '120/80'), isTrue);
    });
  });
}
