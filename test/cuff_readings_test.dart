// Cuff blood-pressure readings: putting the two halves back together and
// summarising per source, never across sources.

import 'package:flutter_test/flutter_test.dart';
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
}
