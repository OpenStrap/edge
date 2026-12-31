import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/health/cuff_readings.dart';
import 'package:openstrap_edge/integrations/doctor_report.dart';
import 'package:openstrap_edge/integrations/report_style.dart';

/// The text on the pages of the uncompressed PDF, words joined by spaces.
Future<String> _text(DoctorReportData d) async {
  final raw = latin1.decode(await renderDoctorReport(d, compress: false));
  return [
    for (final m in RegExp(r'\[\((.*?)\)\]TJ').allMatches(raw)) m.group(1)!,
  ].join(' ').replaceAllMapped(RegExp(r'\\([()\\])'), (m) => m.group(1)!);
}

DoctorReportData _data({List<CuffReading> cuff = const []}) => DoctorReportData(
  from: '2026-08-24',
  to: '2026-11-21',
  generated: '2026-11-21',
  generatedAt: DateTime(2026, 11, 21, 18, 30),
  age: 34,
  sex: 'm',
  band: 'WHOOP 5',
  firmware: '50.38.0.0',
  appVersion: '0.14.0 (86)',
  metrics: [
    DoctorMetric('Resting heart rate', 'bpm', [
      for (var i = 0; i < 20; i++)
        (
          date: '2026-11-${(i + 1).toString().padLeft(2, '0')}',
          v: 55.0 + i % 4,
        ),
    ]),
    const DoctorMetric('Sleep duration', 'h', [
      (date: '2026-11-03', v: 7.25),
    ], decimals: 1),
    const DoctorMetric('Blood oxygen', '%', []),
  ],
  events: const [
    DoctorEvent('2026-11-03', 'ECG reading, band category: sinus'),
  ],
  meds: const [DoctorMed('Vitamin D', '1000 IU', 18, 20)],
  cuff: cuff,
);

void main() {
  test('an ECG reading is worded, never printed as its stored name', () {
    expect(ecgEventText({'category': 'highHeartRateNoAfib', 'avg_hr': 112}),
        'ECG reading, band category: High heart rate, no AFib detected, '
        'avg HR 112 bpm');
    expect(ecgEventText({'category': 'somethingNew', 'avg_hr': null}),
        'ECG reading');
  });

  test('renders a PDF, including a metric with no data', () async {
    final bytes = await renderDoctorReport(_data());
    expect(ascii.decode(bytes.sublist(0, 4)), '%PDF');
    expect(bytes.length, greaterThan(1000));
  });

  test('uses the ECG report layout: title, cards, period, device', () async {
    final t = await _text(_data());
    expect(t, contains('Health summary Last 90 days'));
    expect(t, contains('Generated 21 Nov 2026, 18:30'));
    expect(t, contains('by OpenStrap 0.14.0 (86)'));
    expect(t, contains('From: 24 Aug 2026'));
    expect(t, contains('To: 21 Nov 2026'));
    expect(t, contains('Band: WHOOP 5'));
    expect(t, contains('Band firmware: 50.38.0.0'));
    expect(t, contains('Age: 34'));
    expect(t, contains('Page 1 of 1'));
    expect(t, contains('This is not a diagnosis.'));
  });

  test('the time follows the clock it is given', () async {
    final d = _data();
    final t = await _text(
      DoctorReportData(
        from: d.from,
        to: d.to,
        generated: d.generated,
        generatedAt: d.generatedAt,
        clock: (x) => reportClock(x, use24h: false),
      ),
    );
    expect(t, contains('Generated 21 Nov 2026, 6:30 PM'));
  });

  test('no cuff readings: the section says so', () async {
    final t = await _text(_data());
    expect(t, contains('BLOOD PRESSURE (CUFF)'));
    expect(t, contains('No readings imported in this period.'));
  });

  test(
    'cuff readings carry their source and are summarised per source',
    () async {
      final t = await _text(
        _data(
          cuff: [
            CuffReading(
              at: DateTime(2026, 11, 3, 7, 40),
              source: 'OMRON connect',
              systolic: 120,
              diastolic: 80,
            ),
            CuffReading(
              at: DateTime(2026, 11, 2, 7, 40),
              source: 'OMRON connect',
              systolic: 130,
              diastolic: 90,
            ),
            CuffReading(
              at: DateTime(2026, 11, 1, 21, 5),
              source: 'Withings',
              systolic: 160,
              diastolic: 100,
            ),
          ],
        ),
      );
      expect(t, contains('not measured by the band'));
      // One summary line per source, never a figure across both.
      expect(t, contains('OMRON connect 2 2 Nov 2026 3 Nov 2026 125/85'));
      expect(t, contains('Withings 1 1 Nov 2026 1 Nov 2026 160/100'));
      expect(t, isNot(contains('137/90')));
      // Each reading with its source, and the band's sleep for that day beside
      // it.
      expect(t, contains('3 Nov 2026 07:40 120/80 OMRON connect 7.3'));
      expect(t, contains('1 Nov 2026 21:05 160/100 Withings'));
    },
  );

  test('a lone half prints a dash for the other', () async {
    final t = await _text(
      _data(
        cuff: [
          CuffReading(
            at: DateTime(2026, 11, 3, 7, 40),
            source: 'Omron',
            systolic: 120,
          ),
        ],
      ),
    );
    expect(t, contains('120/- Omron'));
    expect(t, contains('120/-'));
  });

  test('a long list is cut, and says so', () async {
    final t = await _text(
      _data(
        cuff: [
          for (var i = 0; i < kDoctorReportCuffRows + 5; i++)
            CuffReading(
              at: DateTime(2026, 11, 20).subtract(Duration(hours: 12 * i)),
              source: 'Omron',
              systolic: 120,
              diastolic: 80,
            ),
        ],
      ),
    );
    expect(
      t,
      contains(
        'The $kDoctorReportCuffRows most recent of ${kDoctorReportCuffRows + 5} readings.',
      ),
    );
  });

  test('names a person typed or an app chose cannot break the PDF', () async {
    final t = await _text(
      DoctorReportData(
        from: '2026-08-24',
        to: '2026-11-21',
        generated: '2026-11-21',
        meds: const [DoctorMed('维生素 D', '1 粒', 1, 1)],
        cuff: [
          CuffReading(
            at: DateTime(2026, 11, 3, 7, 40),
            source: '血压计',
            systolic: 120,
            diastolic: 80,
          ),
        ],
      ),
    );
    expect(t, contains('120/80 ???'));
  });

  test('the 30-day band counts only the last 30 days of cuff readings',
      () async {
    final t = await _text(_data(cuff: [
      CuffReading(
          at: DateTime(2026, 11, 20, 8),
          source: 'Omron',
          systolic: 120,
          diastolic: 80),
      CuffReading(
          at: DateTime(2026, 9, 1, 8),
          source: 'Omron',
          systolic: 125,
          diastolic: 82),
    ]));
    expect(t, contains('CUFF READINGS 1'));
    // The section keeps the whole period.
    expect(t, contains('Omron 2 1 Sep 2026 20 Nov 2026'));
  });
}
