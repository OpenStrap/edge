// The ECG PDF: how the accepted window is cut into printed rows, and what
// the rendered document says.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ecg/ecg_models.dart';
import 'package:openstrap_edge/integrations/ecg_report.dart';

EcgAcceptedPacket _pkt(int seq, {int n = 100, int value = 0}) =>
    EcgAcceptedPacket(
      sequence: seq,
      strapSeconds: 1787823700 + seq,
      strapSubsec: 0,
      samples: Int16List.fromList(List.filled(n, value)),
      inner: Uint8List(0),
    );

EcgReading _reading({
  int packets = 3,
  EcgCategory category = EcgCategory.sinusRhythm,
  String? notes,
}) =>
    EcgReading(
      id: 'ecg_1',
      deviceId: '',
      wrist: EcgWrist.left,
      startTs: 1787823754,
      endTs: 1787823784,
      strapTerminalTs: 1787823784,
      strapTerminalSubsec: 0,
      resultCode: 1,
      category: category,
      avgHr: 77,
      quality: 3,
      unreadableMask: 0,
      interruptions: 1,
      sampleCount: packets * 100,
      minUv: -150,
      maxUv: 149,
      rmsUv: 86.6,
      missingSegments: 0,
      status: EcgReadingStatus.completed,
      notes: notes,
      createdAt: 1787823784000,
    );

EcgReportData _data(List<EcgAcceptedPacket> packets, {String? notes}) =>
    EcgReportData(
      reading: _reading(packets: packets.length, notes: notes),
      packets: packets,
      categoryLabel: 'Sinus rhythm',
      wristLabel: 'Left wrist',
      reasons: const [],
      generated: DateTime(2026, 12, 19, 10, 5),
    );

/// The printed words of the uncompressed PDF, joined by single spaces. The
/// pdf package writes each word as its own `[(word)]TJ`, so a phrase is only
/// searchable once the words are put back together.
Future<String> _pdfText(EcgReportData d) async {
  final raw = latin1.decode(await renderEcgReport(d, compress: false));
  return [
    for (final m in RegExp(r'\[\((.*?)\)\]TJ').allMatches(raw)) m.group(1)!,
  ].join(' ');
}

/// Pages in the uncompressed PDF.
Future<int> _pages(EcgReportData d) async {
  final raw = latin1.decode(await renderEcgReport(d, compress: false));
  return RegExp(r'/Type/Page\b').allMatches(raw).length;
}

void main() {
  group('ecgReportStrips', () {
    test('no packets, no strips', () {
      expect(ecgReportStrips(const []), isEmpty);
    });

    test('30 one-second packets make three 10-second rows', () {
      final strips = ecgReportStrips([for (var i = 0; i < 30; i++) _pkt(i)]);
      expect(strips.map((s) => s.startS), [0, 10, 20]);
      expect(strips.every((s) => s.seconds == 10), isTrue);
      expect(strips.every((s) => s.runs.length == 1), isTrue);
      expect(strips.first.runs.single.samples, hasLength(1000));
    });

    test('a partial last row is only as long as the seconds it holds', () {
      final strips = ecgReportStrips([for (var i = 0; i < 23; i++) _pkt(i)]);
      expect(strips, hasLength(3));
      expect(strips.last.startS, 20);
      expect(strips.last.seconds, 3);
    });

    test('a placeholder breaks the line and is listed as a gap', () {
      final strips = ecgReportStrips([
        _pkt(1),
        _pkt(2),
        EcgAcceptedPacket.placeholder(3),
        _pkt(5),
      ]);
      final s = strips.single;
      expect(s.gaps, [2]);
      expect(s.runs, hasLength(2));
      expect(s.runs[0].startS, 0);
      expect(s.runs[0].samples, hasLength(200));
      expect(s.runs[1].startS, 3);
      expect(s.runs[1].samples, hasLength(100));
    });

    test('a packet with no samples is a gap too, never a line across it', () {
      final strips = ecgReportStrips([_pkt(1), _pkt(2, n: 0), _pkt(3)]);
      expect(strips.single.gaps, [1]);
      expect(strips.single.runs, hasLength(2));
    });

    test('a gap at a row boundary stays in its own row', () {
      final strips = ecgReportStrips([
        for (var i = 0; i < 10; i++) _pkt(i),
        EcgAcceptedPacket.placeholder(10),
        _pkt(11),
      ]);
      expect(strips[0].gaps, isEmpty);
      expect(strips[1].gaps, [0]);
      expect(strips[1].runs.single.startS, 1);
    });
  });

  group('ecgReportClips', () {
    test('only samples beyond the printed range count', () {
      expect(ecgReportClips([_pkt(1, value: kEcgReportHalfRangeUv)]), isFalse);
      expect(
          ecgReportClips([_pkt(1, value: -kEcgReportHalfRangeUv - 1)]), isTrue);
      expect(ecgReportClips([EcgAcceptedPacket.placeholder(1)]), isFalse);
    });
  });

  test('the file name carries the local start time and a tag of the id', () {
    final r = _reading();
    final d = DateTime.fromMillisecondsSinceEpoch(r.startTs * 1000);
    String two(int v) => v.toString().padLeft(2, '0');
    expect(
      ecgReportFileName(r),
      matches(RegExp('^openstrap-ecg-${d.year}-${two(d.month)}-${two(d.day)}'
          '-${two(d.hour)}${two(d.minute)}${two(d.second)}'
          r'-[0-9a-f]{8}\.pdf$')),
    );
  });

  test('two readings in the same second get different file names', () {
    EcgReading withId(String id) {
      final r = _reading();
      return EcgReading.fromRow({...r.toRow(), 'id': id})!;
    }

    expect(ecgReportFileName(withId('ecg_1787823754000_1')),
        isNot(ecgReportFileName(withId('ecg_1787823754000_2'))));
    expect(ecgReportFileName(withId('ecg_1787823754000_1')),
        ecgReportFileName(withId('ecg_1787823754000_1')));
  });

  test('a strip length that is not positive is refused', () {
    expect(() => ecgReportStrips([_pkt(1)], secondsPerStrip: 0),
        throwsArgumentError);
    expect(() => ecgReportStrips([_pkt(1)], secondsPerStrip: -1),
        throwsArgumentError);
  });

  group('renderEcgReport', () {
    test('is a PDF that names the band result and is not a diagnosis',
        () async {
      final bytes = await renderEcgReport(
          _data([for (var i = 0; i < 30; i++) _pkt(i)]));
      expect(latin1.decode(bytes.sublist(0, 5)), '%PDF-');
      final text = await _pdfText(
          _data([for (var i = 0; i < 30; i++) _pkt(i)], notes: 'after coffee'));
      expect(text, contains('Band-reported result'));
      expect(text, contains('Sinus rhythm'));
      expect(text, contains('77 bpm'));
      expect(text, contains('Left wrist'));
      expect(text, contains('25 mm/s, 10 mm/mV'));
      expect(text, contains('No lead or polarity is claimed'));
      expect(text, contains('This is not a diagnosis'));
      expect(text, contains('Notes: after coffee'));
      expect(text, contains('20 to 30 s'));
      expect(text, isNot(contains('drawn at the edge')));
    });

    test('says so when samples are clipped', () async {
      final text = await _pdfText(_data([_pkt(1, value: 4000)]));
      expect(text, contains('drawn at the edge of the row'));
    });

    test('a reading with no waveform still prints its details', () async {
      final text = await _pdfText(_data(const []));
      expect(text, contains('Sinus rhythm'));
      expect(text, contains('No waveform was saved with this reading.'));
      expect(text, isNot(contains('mm/s')));
    });

    test('only placeholders and empty packets: no grid, the no-waveform line',
        () async {
      final text = await _pdfText(
          _data([EcgAcceptedPacket.placeholder(1), _pkt(2, n: 0)]));
      expect(text, contains('No waveform was saved with this reading.'));
      expect(text, isNot(contains('mm/s')));
      expect(text, isNot(contains('0 to 2 s')));
    });

    test('a long reading flows onto more than one page', () async {
      final d = _data([for (var i = 0; i < 120; i++) _pkt(i)]);
      expect(await _pages(d), greaterThan(1));
      expect(await _pdfText(d), contains('110 to 120 s'));
    });
  });
}
