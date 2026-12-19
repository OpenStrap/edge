// ECG report: one saved WHOOP MG reading as a PDF for a doctor.
//
// Pure layout in [ecgReportStrips] and [renderEcgReport]; the file write in
// [writeEcgReport]. The result printed is the band's own category, labelled
// as such, never a phone-side classification. The trace is the accepted
// window exactly as stored: one second per packet, a placeholder packet is a
// visible gap, and nothing is filled, smoothed or rescaled per reading.
//
// The trace is drawn at the usual paper scale, 25 mm/s and 10 mm/mV, so a
// reader can measure it with the same ruler they use on any rhythm strip.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:shared_preferences/shared_preferences.dart';

import '../data/db.dart';
import '../ecg/ecg_models.dart';
import '../sync/reset_gate.dart';

/// Paper speed of the printed trace.
const double kEcgReportMmPerSecond = 25;

/// Gain of the printed trace: millimetres per millivolt.
const double kEcgReportMmPerMv = 10;

/// Seconds of trace on one printed row.
const int kEcgReportSecondsPerStrip = 10;

/// Half the height of a printed row, in microvolts. A sample beyond it is
/// drawn at the edge and the report says that clipping happened.
const int kEcgReportHalfRangeUv = 1500;

/// One sample run that is drawn as one unbroken line.
class EcgTraceRun {
  const EcgTraceRun(this.startS, this.samples);

  /// Offset of the first sample from the start of its strip, in seconds.
  final double startS;
  final List<int> samples;
}

/// One printed row: [seconds] long, starting [startS] into the reading.
class EcgStrip {
  const EcgStrip({
    required this.startS,
    required this.seconds,
    required this.runs,
    required this.gaps,
  });

  final int startS;
  final int seconds;
  final List<EcgTraceRun> runs;

  /// Missing seconds inside this strip, as offsets from its start.
  final List<int> gaps;
}

/// Cuts the accepted window into rows of [secondsPerStrip]. Each packet is
/// one second, as on the detail screen; a placeholder (or a packet with no
/// samples) breaks the line and is listed in [EcgStrip.gaps], and a packet
/// that does not hold exactly one second of samples ends its run, so the
/// packet after it still starts on its own second.
List<EcgStrip> ecgReportStrips(
  List<EcgAcceptedPacket> packets, {
  int secondsPerStrip = kEcgReportSecondsPerStrip,
}) {
  if (secondsPerStrip <= 0) {
    throw ArgumentError.value(
        secondsPerStrip, 'secondsPerStrip', 'must be positive');
  }
  final strips = <EcgStrip>[];
  for (var s0 = 0; s0 < packets.length; s0 += secondsPerStrip) {
    final end = (s0 + secondsPerStrip).clamp(0, packets.length);
    final runs = <EcgTraceRun>[];
    final gaps = <int>[];
    List<int>? run;
    var runStart = 0.0;
    void close() {
      if (run != null && run!.isNotEmpty) runs.add(EcgTraceRun(runStart, run!));
      run = null;
    }

    for (var i = s0; i < end; i++) {
      final p = packets[i];
      final offset = (i - s0).toDouble();
      if (p.placeholder || p.samples.isEmpty) {
        close();
        gaps.add(i - s0);
        continue;
      }
      if (run == null) {
        run = <int>[];
        runStart = offset;
      }
      run!.addAll(p.samples);
      // Each packet owns one second. Only a full second joins the next one;
      // after a short (or long) packet the next starts at its own offset.
      if (p.samples.length != kEcgSampleRateHz) close();
    }
    close();
    strips.add(EcgStrip(
      startS: s0,
      seconds: end - s0,
      runs: runs,
      gaps: gaps,
    ));
  }
  return strips;
}

/// Whether any sample lies outside the printed range.
bool ecgReportClips(List<EcgAcceptedPacket> packets) {
  for (final p in packets) {
    if (p.placeholder) continue;
    for (final v in p.samples) {
      if (v.abs() > kEcgReportHalfRangeUv) return true;
    }
  }
  return false;
}

/// The band that takes an ECG. Only the WHOOP MG records one, so every
/// stored reading comes from it.
const String kEcgReportDevice = 'WHOOP MG';

/// What the report says about the person, the band and the app, read from
/// the phone. Every field is optional: a missing one is left off the page,
/// never guessed. The band serial is never included.
class EcgReportContext {
  const EcgReportContext({
    this.age,
    this.sex,
    this.heightCm,
    this.weightKg,
    this.firmware,
    this.appVersion,
  });

  final int? age;

  /// `m` or `f`, as the profile stores it.
  final String? sex;
  final double? heightCm, weightKg;

  /// The band firmware this app recorded as current when the reading began.
  final String? firmware;

  /// The app version and build that wrote the PDF, e.g. `0.14.0 (86)`.
  final String? appVersion;
}

/// The band firmware in use at [atSec], from the history `LocalDb`
/// keeps under `band_firmware`: the last version first seen at or before
/// that time. An ECG needs the MG connected, and every connection records
/// its firmware, so that entry is the MG's. Null when the history does not
/// reach back that far.
String? firmwareAt(Map<String, dynamic>? payload, int atSec) {
  final history = payload?['history'];
  if (history is! List) return null;
  String? fw;
  for (final e in history) {
    if (e is! Map) continue;
    final seen = e['first_seen'];
    final v = e['fw'];
    if (seen is! num || v is! String || v.isEmpty) continue;
    if (seen.toInt() <= atSec) {
      fw = v;
    } else {
      break;
    }
  }
  return fw;
}

/// Reads the profile, the firmware history and the app version. Best-effort:
/// anything that cannot be read is left null.
Future<EcgReportContext> loadEcgReportContext(EcgReading r) async {
  Map<String, dynamic> prof = const {};
  try {
    final raw =
        (await SharedPreferences.getInstance()).getString('local_profile_json');
    if (raw != null) prof = (jsonDecode(raw) as Map).cast<String, dynamic>();
  } catch (_) {}
  String? fw;
  try {
    final raw =
        (await LocalDb.computeFreshness(LocalDb.kBandFirmwareKey))?['payload_json'];
    final m = raw is String ? jsonDecode(raw) : null;
    if (m is Map) fw = firmwareAt(m.cast<String, dynamic>(), r.startTs);
  } catch (_) {}
  String? app;
  try {
    final info = await PackageInfo.fromPlatform();
    app = info.buildNumber.isEmpty
        ? info.version
        : '${info.version} (${info.buildNumber})';
  } catch (_) {}
  final age = prof['age'];
  final sex = prof['sex'];
  final heightCm = prof['height_cm'];
  final weightKg = prof['weight_kg'];
  return EcgReportContext(
    age: age is num ? age.round() : null,
    sex: sex is String ? sex : null,
    heightCm: heightCm is num ? heightCm.toDouble() : null,
    weightKg: weightKg is num ? weightKg.toDouble() : null,
    firmware: fw,
    appVersion: app,
  );
}

/// Everything the PDF prints. Labels arrive already resolved so the renderer
/// stays free of Flutter and of the app's localisation.
class EcgReportData {
  const EcgReportData({
    required this.reading,
    required this.packets,
    required this.categoryLabel,
    required this.wristLabel,
    required this.reasons,
    required this.generated,
    this.context = const EcgReportContext(),
  });

  final EcgReading reading;
  final List<EcgAcceptedPacket> packets;
  final String categoryLabel;
  final String wristLabel;

  /// Why the band could not read the trace, when it says so.
  final List<String> reasons;
  final DateTime generated;
  final EcgReportContext context;
}

String _two(int v) => v.toString().padLeft(2, '0');

String _stamp(DateTime d) =>
    '${d.year}-${_two(d.month)}-${_two(d.day)} ${_two(d.hour)}:${_two(d.minute)}';

/// FNV-1a over the reading id: eight hex digits that tell two readings
/// apart when they start in the same second.
String _idTag(String id) {
  var h = 0x811c9dc5;
  for (final c in id.codeUnits) {
    h = ((h ^ c) * 0x01000193) & 0xffffffff;
  }
  return h.toRadixString(16).padLeft(8, '0');
}

/// The file name for a reading: its local start time, then a tag from its id,
/// so two readings never write the same file.
String ecgReportFileName(EcgReading r) {
  final d = DateTime.fromMillisecondsSinceEpoch(r.startTs * 1000);
  return 'openstrap-ecg-${d.year}-${_two(d.month)}-${_two(d.day)}'
      '-${_two(d.hour)}${_two(d.minute)}${_two(d.second)}-${_idTag(r.id)}.pdf';
}

const _gridMinor = PdfColor.fromInt(0xFFF6D5D2);
const _gridMajor = PdfColor.fromInt(0xFFE8A39C);
const _gapFill = PdfColor.fromInt(0xFFE6E6E6);

pw.Widget _strip(EcgStrip s) {
  const mm = PdfPageFormat.mm;
  final width = kEcgReportSecondsPerStrip * kEcgReportMmPerSecond * mm;
  final height = 2 * kEcgReportHalfRangeUv / 1000 * kEcgReportMmPerMv * mm;
  final usedWidth = s.seconds * kEcgReportMmPerSecond * mm;
  final mid = height / 2;
  const uvToPt = kEcgReportMmPerMv / 1000 * mm;
  return pw.Column(
    crossAxisAlignment: pw.CrossAxisAlignment.start,
    children: [
      pw.SizedBox(
        width: width,
        height: height,
        child: pw.CustomPaint(
          size: PdfPoint(width, height),
          painter: (canvas, size) {
            for (final g in s.gaps) {
              canvas
                ..setFillColor(_gapFill)
                ..drawRect(g * kEcgReportMmPerSecond * mm, 0,
                    kEcgReportMmPerSecond * mm, height)
                ..fillPath();
            }
            // 1 mm grid, every fifth line darker, over the used width only.
            final cols = (usedWidth / mm).round();
            final rows = (height / mm).round();
            for (final major in [false, true]) {
              canvas
                ..setStrokeColor(major ? _gridMajor : _gridMinor)
                ..setLineWidth(major ? 0.5 : 0.25);
              for (var i = 0; i <= cols; i++) {
                if ((i % 5 == 0) != major) continue;
                canvas
                  ..moveTo(i * mm, 0)
                  ..lineTo(i * mm, height);
              }
              for (var j = 0; j <= rows; j++) {
                if ((j % 5 == 0) != major) continue;
                canvas
                  ..moveTo(0, j * mm)
                  ..lineTo(usedWidth, j * mm);
              }
              canvas.strokePath();
            }
            canvas
              ..setStrokeColor(PdfColors.black)
              ..setLineWidth(0.6)
              ..setLineJoin(PdfLineJoin.round);
            const dx = kEcgReportMmPerSecond * mm / kEcgSampleRateHz;
            for (final run in s.runs) {
              final x0 = run.startS * kEcgReportMmPerSecond * mm;
              for (var i = 0; i < run.samples.length; i++) {
                final v = run.samples[i]
                    .clamp(-kEcgReportHalfRangeUv, kEcgReportHalfRangeUv);
                final x = x0 + i * dx;
                final y = mid + v * uvToPt;
                i == 0 ? canvas.moveTo(x, y) : canvas.lineTo(x, y);
              }
              canvas.strokePath();
            }
          },
        ),
      ),
      pw.Padding(
        padding: const pw.EdgeInsets.only(top: 2, bottom: 8),
        child: pw.Text('${s.startS} to ${s.startS + s.seconds} s',
            style: const pw.TextStyle(fontSize: 7, color: PdfColors.grey700)),
      ),
    ],
  );
}

Future<Uint8List> renderEcgReport(EcgReportData d, {bool compress = true}) {
  final r = d.reading;
  final x = d.context;
  final doc = pw.Document(title: 'ECG reading', compress: compress);
  final person = [
    if (x.age != null) 'age ${x.age}',
    if (x.sex != null && x.sex!.isNotEmpty) 'sex ${x.sex!.toUpperCase()}',
    if (x.heightCm != null) 'height ${x.heightCm!.round()} cm',
    if (x.weightKg != null) 'weight ${x.weightKg!.toStringAsFixed(1)} kg',
  ];
  const small = pw.TextStyle(fontSize: 9);
  const note = pw.TextStyle(fontSize: 8, color: PdfColors.grey700);
  final recorded = DateTime.fromMillisecondsSinceEpoch(r.startTs * 1000);
  // A window of placeholders and empty packets holds no trace to draw.
  final cut = ecgReportStrips(d.packets);
  final strips = cut.any((s) => s.runs.isNotEmpty) ? cut : const <EcgStrip>[];
  final rows = <List<String>>[
    ['Band-reported result', d.categoryLabel],
    ['Average heart rate', r.avgHr == null ? 'not reported' : '${r.avgHr} bpm'],
    ['Signal quality', r.quality == null ? 'not reported' : '${r.quality}'],
    ['Duration', '${r.durationS} s'],
    ['Wrist', d.wristLabel],
    ['Interruptions', '${r.interruptions}'],
    ['Missing segments', '${r.missingSegments}'],
    ['Samples', '${r.sampleCount} at $kEcgSampleRateHz Hz'],
    ['Device', kEcgReportDevice],
    if (x.firmware != null) ['Band firmware', x.firmware!],
  ];
  doc.addPage(pw.MultiPage(
    pageFormat: PdfPageFormat.a4.landscape,
    margin: const pw.EdgeInsets.all(28),
    build: (_) => [
      pw.Text('ECG reading',
          style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold)),
      pw.Text(
          'Recorded ${_stamp(recorded)}. Generated ${_stamp(d.generated)}'
          '${x.appVersion == null ? '' : ' by OpenStrap ${x.appVersion}'}.',
          style: small),
      if (person.isNotEmpty) pw.Text(person.join(', '), style: small),
      pw.SizedBox(height: 8),
      pw.TableHelper.fromTextArray(
        data: rows,
        headerCount: 0,
        tableWidth: pw.TableWidth.min,
        cellStyle: const pw.TextStyle(fontSize: 8),
        cellAlignment: pw.Alignment.centerLeft,
        border: null,
        cellPadding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        columnWidths: const {
          0: pw.FixedColumnWidth(110),
          1: pw.FixedColumnWidth(200),
        },
      ),
      if (d.reasons.isNotEmpty) ...[
        pw.SizedBox(height: 4),
        pw.Text('Why the band could not read it: ${d.reasons.join(', ')}',
            style: small),
      ],
      if ((r.notes ?? '').trim().isNotEmpty) ...[
        pw.SizedBox(height: 4),
        pw.Text('Notes: ${r.notes!.trim()}', style: small),
      ],
      pw.SizedBox(height: 10),
      if (strips.isEmpty)
        pw.Text('No waveform was saved with this reading.', style: small)
      else ...[
        pw.Text(
          '${kEcgReportMmPerSecond.round()} mm/s, '
          '${kEcgReportMmPerMv.round()} mm/mV. Filtered, input-referred '
          'microvolts as the band sent them. No lead or polarity is claimed. '
          'Grey areas are missing seconds.'
          '${ecgReportClips(d.packets) ? ' Samples beyond '
              '±${(kEcgReportHalfRangeUv / 1000).toStringAsFixed(1)} mV '
              'are drawn at the edge of the row.' : ''}',
          style: note,
        ),
        pw.SizedBox(height: 6),
        for (final s in strips) _strip(s),
      ],
      pw.SizedBox(height: 8),
      pw.Text(
        'The result comes from the band, not from this app. '
        'Values come from a consumer wearable. This is not a diagnosis.',
        style: note,
      ),
    ],
  ));
  return doc.save();
}

/// Renders [d] into the temporary folder and returns the file. Refuses, and
/// leaves no copy behind, when a data reset begins while it is built.
///
/// [resetGeneration] is the [ResetGate.generation] the caller read BEFORE it
/// loaded the reading, so a reset between that load and this call also
/// refuses. Without it the generation is read here.
Future<File> writeEcgReport(EcgReportData d, {int? resetGeneration}) async {
  final gen = resetGeneration ?? ResetGate.generation;
  if (ResetGate.changedSince(gen)) {
    throw StateError('Data was deleted while the report was being built.');
  }
  final bytes = await renderEcgReport(d);
  if (ResetGate.changedSince(gen)) {
    throw StateError('Data was deleted while the report was being built.');
  }
  final file = File(
      '${(await getTemporaryDirectory()).path}/${ecgReportFileName(d.reading)}');
  try {
    await file.writeAsBytes(bytes, flush: true);
  } catch (_) {
    // A failed write must not leave part of the record behind.
    try {
      await file.delete();
    } catch (_) {}
    rethrow;
  }
  if (ResetGate.changedSince(gen)) {
    try {
      await file.delete();
    } catch (_) {}
    throw StateError('Data was deleted while the report was being built.');
  }
  return file;
}
