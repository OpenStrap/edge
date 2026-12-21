// The ECG PDF: how the accepted window is cut into printed rows, and what
// the rendered document says.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ecg/ecg_models.dart';
import 'package:openstrap_edge/integrations/ecg_report.dart';
import 'package:openstrap_edge/integrations/report_style.dart';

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

EcgReportData _data(
  List<EcgAcceptedPacket> packets, {
  String? notes,
  EcgReportContext context = const EcgReportContext(),
}) =>
    EcgReportData(
      reading: _reading(packets: packets.length, notes: notes),
      packets: packets,
      categoryLabel: 'Sinus rhythm',
      wristLabel: 'Left wrist',
      reasons: const [],
      generated: DateTime(2026, 12, 19, 10, 5),
      context: context,
    );

/// The printed words of the uncompressed PDF, joined by single spaces. The
/// pdf package writes each word as its own `[(word)]TJ`, so a phrase is only
/// searchable once the words are put back together.
Future<String> _pdfText(EcgReportData d) async {
  final raw = latin1.decode(await renderEcgReport(d, compress: false));
  return [
    for (final m in RegExp(r'\[\((.*?)\)\]TJ').allMatches(raw)) m.group(1)!,
  ].join(' ').replaceAllMapped(RegExp(r'\\([()\\])'), (m) => m.group(1)!);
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

    test('a short packet keeps the next packet on its own second', () {
      final s = ecgReportStrips([_pkt(1, n: 50), _pkt(2), _pkt(3)]).single;
      expect(s.gaps, isEmpty);
      expect(s.runs, hasLength(2));
      expect(s.runs[0].startS, 0);
      expect(s.runs[0].samples, hasLength(50));
      expect(s.runs[1].startS, 1);
      expect(s.runs[1].samples, hasLength(200));
    });

    test('a long packet draws only its own second', () {
      final s = ecgReportStrips([_pkt(1, n: 150), _pkt(2)]).single;
      expect(s.runs, hasLength(1));
      expect(s.runs.single.samples, hasLength(200));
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

    test('a sample past the drawn second does not count', () {
      final samples = List.filled(kEcgSampleRateHz + 5, 0)
        ..[kEcgSampleRateHz + 2] = kEcgReportHalfRangeUv + 100;
      final p = EcgAcceptedPacket(
        sequence: 1,
        strapSeconds: 1787823701,
        strapSubsec: 0,
        samples: Int16List.fromList(samples),
        inner: Uint8List(0),
      );
      expect(ecgReportClips([p]), isFalse);
    });
  });

  test('the file name carries the local start time and the id', () {
    final r = _reading();
    final d = DateTime.fromMillisecondsSinceEpoch(r.startTs * 1000);
    String two(int v) => v.toString().padLeft(2, '0');
    expect(
      ecgReportFileName(r),
      matches(RegExp('^openstrap-ecg-${d.year}-${two(d.month)}-${two(d.day)}'
          '-${two(d.hour)}${two(d.minute)}${two(d.second)}'
          r'-ecg_1\.pdf$')),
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

  test('deleting a reading removes only its own reports', () async {
    final dir = await Directory.systemTemp.createTemp('ecg_');
    addTearDown(() => dir.delete(recursive: true));
    EcgReading withId(String id) =>
        EcgReading.fromRow({..._reading().toRow(), 'id': id})!;
    final a = withId('ecg_1_1'), b = withId('ecg_2_2');
    for (final n in [ecgReportFileName(a), ecgReportFileName(b), 'other.pdf']) {
      File('${dir.path}/$n').writeAsStringSync('x');
    }
    // Same start second, another id: not this reading's file.
    final sameSecond = ecgReportFileName(withId('ecg_1_10'));
    File('${dir.path}/$sameSecond').writeAsStringSync('x');
    await deleteEcgReportsFor(a, tmpRoot: dir);
    final left = dir.listSync().map((e) => e.uri.pathSegments.last).toSet();
    expect(left, {ecgReportFileName(b), 'other.pdf', sameSecond});
  });

  test('deleting a reading also removes its report from another time zone '
      'and a staged write', () async {
    final dir = await Directory.systemTemp.createTemp('ecg_');
    addTearDown(() => dir.delete(recursive: true));
    final a = EcgReading.fromRow({..._reading().toRow(), 'id': 'ecg_1_1'})!;
    // Written while the phone was in another zone: same id, other time.
    const otherZone = 'openstrap-ecg-2026-08-27-031500-ecg_1_1.pdf';
    const staged = 'openstrap-ecg-2026-08-27-031500-ecg_1_1.pdf.part';
    const otherId = 'openstrap-ecg-2026-08-27-031500-ecg_1_10.pdf';
    for (final n in [ecgReportFileName(a), otherZone, staged, otherId]) {
      File('${dir.path}/$n').writeAsStringSync('x');
    }
    await deleteEcgReportsFor(a, tmpRoot: dir);
    final left = dir.listSync().map((e) => e.uri.pathSegments.last).toSet();
    expect(left, {otherId});
  });

  test('old reports are swept, recent ones and other files are kept', () async {
    final dir = await Directory.systemTemp.createTemp('ecg_');
    addTearDown(() => dir.delete(recursive: true));
    final now = DateTime(2026, 12, 19, 12);
    File old() => File('${dir.path}/openstrap-ecg-2026-12-17-080000-ecg_1_1.pdf');
    File fresh() => File('${dir.path}/openstrap-ecg-2026-12-19-080000-ecg_2_2.pdf');
    File other() => File('${dir.path}/openstrap-report-2026-12-17.pdf');
    for (final f in [old(), fresh(), other()]) {
      f.writeAsStringSync('x');
    }
    old().setLastModifiedSync(now.subtract(const Duration(hours: 30)));
    fresh().setLastModifiedSync(now.subtract(const Duration(hours: 2)));
    other().setLastModifiedSync(now.subtract(const Duration(hours: 30)));
    await sweepOldEcgReports(tmpRoot: dir, now: now);
    expect(old().existsSync(), isFalse);
    expect(fresh().existsSync(), isTrue);
    expect(other().existsSync(), isTrue);
  });

  test('a strip length that is not positive is refused', () {
    expect(() => ecgReportStrips([_pkt(1)], secondsPerStrip: 0),
        throwsArgumentError);
    expect(() => ecgReportStrips([_pkt(1)], secondsPerStrip: -1),
        throwsArgumentError);
  });

  group('firmwareAt', () {
    final history = {
      'fw': '50.40.0.0',
      'history': [
        {'fw': '50.36.1.0', 'first_seen': 100},
        {'fw': '50.38.0.0', 'first_seen': 200},
        {'fw': '50.40.0.0', 'first_seen': 300},
      ],
    };

    test('the last version first seen at or before the reading', () {
      expect(firmwareAt(history, 250), '50.38.0.0');
      expect(firmwareAt(history, 200), '50.38.0.0');
      expect(firmwareAt(history, 999), '50.40.0.0');
    });

    test('entries out of order: the latest one not after the reading', () {
      final shuffled = {
        'history': [
          {'fw': '50.40.0.0', 'first_seen': 300},
          {'fw': '50.36.1.0', 'first_seen': 100},
          {'fw': '50.38.0.0', 'first_seen': 200},
        ],
      };
      expect(firmwareAt(shuffled, 250), '50.38.0.0');
      expect(firmwareAt(shuffled, 999), '50.40.0.0');
    });

    test('null before the history begins, or without one', () {
      expect(firmwareAt(history, 99), isNull);
      expect(firmwareAt(null, 500), isNull);
      expect(firmwareAt({'fw': '50.40.0.0'}, 500), isNull);
    });
  });

  group('renderEcgReport', () {
    test('prints the person, the band and the app version when known',
        () async {
      final text = await _pdfText(_data(
        [_pkt(1)],
        context: const EcgReportContext(
          age: 38,
          sex: 'm',
          heightCm: 180,
          weightKg: 80,
          firmware: '50.38.0.0',
          appVersion: '0.14.0 (86)',
        ),
      ));
      expect(text, contains('Age: 38 Sex: Male Height: 180 cm Weight: 80.0 kg'));
      expect(text, contains('Device: WHOOP MG Band firmware: 50.38.0.0'));
      expect(text, contains('by OpenStrap 0.14.0 (86)'));
    });

    test('writes times with the clock it is given, dates day-first', () async {
      final d = _data([_pkt(1)]);
      final twelve = EcgReportData(
        reading: d.reading,
        packets: d.packets,
        categoryLabel: d.categoryLabel,
        wristLabel: d.wristLabel,
        reasons: d.reasons,
        generated: DateTime(2026, 12, 19, 22, 5),
        clock: (t) => '${t.hour % 12 == 0 ? 12 : t.hour % 12}:'
            '${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'AM' : 'PM'}',
      );
      final text = latin1.decode(await renderEcgReport(twelve, compress: false));
      expect(text, contains('10:05'));
      expect(text, contains('PM'));
      expect(reportDate(DateTime(2026, 12, 9)), '9 Dec 2026');
    });

    test('the report clock is 24-hour or English AM/PM', () {
      expect(reportClock(DateTime(2026, 1, 1, 0, 5), use24h: true), '00:05');
      expect(reportClock(DateTime(2026, 1, 1, 0, 5), use24h: false), '12:05 AM');
      expect(reportClock(DateTime(2026, 1, 1, 12, 0), use24h: false), '12:00 PM');
      expect(reportClock(DateTime(2026, 1, 1, 22, 41), use24h: false), '10:41 PM');
    });

    test('leaves off what it does not know', () async {
      final text = await _pdfText(_data([_pkt(1)]));
      expect(text, contains('Device: WHOOP MG'));
      expect(text, isNot(contains('Band firmware')));
      expect(text, isNot(contains('by OpenStrap')));
      expect(text, contains('Not set in the app profile.'));
      expect(text, isNot(contains('Weight')));
    });

    test('is a PDF that names the band result and is not a diagnosis',
        () async {
      final bytes = await renderEcgReport(
          _data([for (var i = 0; i < 30; i++) _pkt(i)]));
      expect(latin1.decode(bytes.sublist(0, 5)), '%PDF-');
      final text = await _pdfText(
          _data([for (var i = 0; i < 30; i++) _pkt(i)], notes: 'after coffee'));
      expect(text, contains('BAND-REPORTED RESULT Sinus rhythm'));
      expect(text, contains('Sinus rhythm'));
      expect(text, contains('77 bpm'));
      expect(text, contains('Wrist: Left wrist'));
      expect(text, contains('Left wrist'));
      expect(text, contains('25 mm/s · 10 mm/mV'));
      expect(text, contains('The pulse at the start of each row is 1 mV'));
      expect(text, contains('No lead or polarity is claimed'));
      expect(text, contains('This is not a diagnosis'));
      expect(text, contains('Notes: after coffee'));
      expect(text, contains('20s 21s'));
      expect(text, contains('29s 30s'));
      expect(text, isNot(contains('drawn at the edge')));
    });

    test('notes the font cannot draw do not break the report', () async {
      final text = await _pdfText(
          _data([_pkt(1)], notes: 'after coffee ☕ 心 caffè'));
      expect(text, contains('Notes: after coffee ? ? caff'));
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
      expect(text, isNot(contains('1s')));
    });

    test('a long reading flows onto more than one page', () async {
      final d = _data([for (var i = 0; i < 120; i++) _pkt(i)]);
      expect(await _pages(d), greaterThan(1));
      expect(await _pdfText(d), contains('119s 120s'));
      expect(await _pdfText(d), contains('Page 2 of'));
    });
  });
}
