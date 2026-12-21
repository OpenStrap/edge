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
import 'report_style.dart';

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
      // Each packet owns one second: samples past it are not drawn, so they
      // cannot spill into the next packet's slot.
      run!.addAll(p.samples.length > kEcgSampleRateHz
          ? p.samples.sublist(0, kEcgSampleRateHz)
          : p.samples);
      // Only a full second joins the next one; after a short packet the next
      // starts at its own offset.
      if (p.samples.length < kEcgSampleRateHz) close();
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

/// Whether any sample the report draws lies outside the printed range.
/// Samples past a packet's one second are not drawn ([ecgReportStrips]),
/// so they are not counted.
bool ecgReportClips(List<EcgAcceptedPacket> packets) {
  for (final p in packets) {
    if (p.placeholder) continue;
    for (final v in p.samples.take(kEcgSampleRateHz)) {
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
/// keeps under `band_firmware`: the version with the latest first-seen time
/// at or before that time. Entries are read in any order, since the phone
/// clock can move backwards between them. An ECG needs the MG connected, and every connection records
/// its firmware, so that entry is the MG's. Null when the history does not
/// reach back that far.
String? firmwareAt(Map<String, dynamic>? payload, int atSec) {
  final history = payload?['history'];
  if (history is! List) return null;
  String? fw;
  int? best;
  for (final e in history) {
    if (e is! Map) continue;
    final seen = e['first_seen'];
    final v = e['fw'];
    if (seen is! num || v is! String || v.isEmpty) continue;
    final t = seen.toInt();
    if (t <= atSec && (best == null || t >= best)) {
      best = t;
      fw = v;
    }
  }
  return fw;
}

/// Reads the profile, the firmware history and the app version. Best-effort:
/// anything that cannot be read is left null.
Future<EcgReportContext> loadEcgReportContext(EcgReading r) =>
    loadReportContext(atSec: r.startTs);

/// The same for any report: the firmware is the one in use at [atSec].
Future<EcgReportContext> loadReportContext({required int atSec}) async {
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
    if (m is Map) fw = firmwareAt(m.cast<String, dynamic>(), atSec);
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
    this.clock,
  });

  final EcgReading reading;
  final List<EcgAcceptedPacket> packets;
  final String categoryLabel;
  final String wristLabel;

  /// Why the band could not read the trace, when it says so.
  final List<String> reasons;
  final DateTime generated;
  final EcgReportContext context;

  /// How a time of day is written, so the report follows the app's 12/24-hour
  /// setting. Defaults to 24-hour `HH:mm`.
  final String Function(DateTime)? clock;
}

String _two(int v) => v.toString().padLeft(2, '0');

/// The file name for a reading: its local start time, then its id (the
/// table's primary key, reduced to letters, digits and `_`), so two readings
/// never write the same file.
String ecgReportFileName(EcgReading r) {
  final d = DateTime.fromMillisecondsSinceEpoch(r.startTs * 1000);
  final id = r.id.replaceAll(RegExp('[^A-Za-z0-9_]'), '');
  return 'openstrap-ecg-${d.year}-${_two(d.month)}-${_two(d.day)}'
      '-${_two(d.hour)}${_two(d.minute)}${_two(d.second)}-$id.pdf';
}

const _gridMinor = PdfColor.fromInt(0xFFF6D5D2);
const _gridMajor = PdfColor.fromInt(0xFFE8A39C);
const _gapFill = PdfColor.fromInt(0xFFE6E6E6);
/// Width of the calibration gutter at the start of every row, in mm.
const double _gutterMm = 8;

pw.Widget _strip(EcgStrip s) {
  const mm = PdfPageFormat.mm;
  final gutter = _gutterMm * mm;
  final width = gutter + kEcgReportSecondsPerStrip * kEcgReportMmPerSecond * mm;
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
                ..drawRect(gutter + g * kEcgReportMmPerSecond * mm, 0,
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
                  ..moveTo(gutter + i * mm, 0)
                  ..lineTo(gutter + i * mm, height);
              }
              for (var j = 0; j <= rows; j++) {
                if ((j % 5 == 0) != major) continue;
                canvas
                  ..moveTo(gutter, j * mm)
                  ..lineTo(gutter + usedWidth, j * mm);
              }
              canvas.strokePath();
            }
            // Calibration pulse: 1 mV high, 200 ms wide, at the row's scale.
            const pulseH = kEcgReportMmPerMv * mm;
            const pulseW = 0.2 * kEcgReportMmPerSecond * mm;
            canvas
              ..setStrokeColor(PdfColors.black)
              ..setLineWidth(0.6)
              ..setLineJoin(PdfLineJoin.miter)
              ..moveTo(0.5 * mm, mid)
              ..lineTo(1.5 * mm, mid)
              ..lineTo(1.5 * mm, mid + pulseH)
              ..lineTo(1.5 * mm + pulseW, mid + pulseH)
              ..lineTo(1.5 * mm + pulseW, mid)
              ..lineTo(gutter - 0.5 * mm, mid)
              ..strokePath()
              ..setLineJoin(PdfLineJoin.round);
            const dx = kEcgReportMmPerSecond * mm / kEcgSampleRateHz;
            for (final run in s.runs) {
              final x0 = gutter + run.startS * kEcgReportMmPerSecond * mm;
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
      // One label per second.
      pw.SizedBox(
        width: width,
        height: 10,
        child: pw.Stack(children: [
          for (var t = 0; t <= s.seconds; t++)
            pw.Positioned(
              // Centred on its line; the row's last label ends on it instead,
              // so it is not cut at the page edge.
              left: gutter +
                  t * kEcgReportMmPerSecond * mm -
                  (t == kEcgReportSecondsPerStrip ? 16 : 8),
              top: 1.5,
              child: pw.SizedBox(
                width: 16,
                child: pw.Text('${s.startS + t}s',
                    textAlign: t == kEcgReportSecondsPerStrip
                        ? pw.TextAlign.right
                        : pw.TextAlign.center,
                    style: const pw.TextStyle(fontSize: 6.5, color: reportInk2)),
              ),
            ),
        ]),
      ),
      pw.SizedBox(height: 6),
    ],
  );
}

Future<Uint8List> renderEcgReport(EcgReportData d, {bool compress = true}) {
  final r = d.reading;
  final x = d.context;
  final clock = d.clock ?? reportHm;
  final doc = pw.Document(title: 'ECG reading', compress: compress);
  final recorded = DateTime.fromMillisecondsSinceEpoch(r.startTs * 1000);
  // A window of placeholders and empty packets holds no trace to draw.
  final cut = ecgReportStrips(d.packets);
  final strips = cut.any((s) => s.runs.isNotEmpty) ? cut : const <EcgStrip>[];
  final remarks = [
    if (d.reasons.isNotEmpty)
      'Why the band could not read it: ${pdfSafe(d.reasons.join(', '))}.',
    if ((r.notes ?? '').trim().isNotEmpty) 'Notes: ${pdfSafe(r.notes!.trim())}',
    if (strips.isNotEmpty && ecgReportClips(d.packets))
      'Samples beyond ±${(kEcgReportHalfRangeUv / 1000).toStringAsFixed(1)} mV '
          'are drawn at the edge of the row.',
  ];
  const mm = PdfPageFormat.mm;
  final contentMm = _gutterMm + kEcgReportSecondsPerStrip * kEcgReportMmPerSecond;
  final side = (PdfPageFormat.a4.landscape.width - contentMm * mm) / 2;

  doc.addPage(pw.MultiPage(
    pageFormat: PdfPageFormat.a4.landscape,
    margin: pw.EdgeInsets.fromLTRB(side, 22, side, 16),
    footer: (ctx) => reportFooter(
      ctx,
      left: strips.isEmpty
          ? ''
          : '${kEcgReportMmPerSecond.round()} mm/s  ·  '
              '${kEcgReportMmPerMv.round()} mm/mV  ·  $kEcgSampleRateHz Hz  ·  '
              'No lead or polarity is claimed',
      disclaimer: 'The result comes from the band, not from this app. '
          'Values come from a consumer wearable. This is not a diagnosis.',
    ),
    build: (_) => [
      reportTitleRow(
        title: 'ECG reading',
        subtitle: 'Single-channel wrist ECG, ${r.durationS} s',
        generated: 'Generated ${reportDate(d.generated)}, ${clock(d.generated)}'
            '${x.appVersion == null ? '' : '  |  by OpenStrap ${x.appVersion}'}',
      ),
      pw.SizedBox(height: 10),
      // Person, recording, device.
      pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Expanded(
            child: reportPersonCard(reportPersonPairs(
              age: x.age,
              sex: x.sex,
              heightCm: x.heightCm,
              weightKg: x.weightKg,
            )),
          ),
          pw.SizedBox(width: 8),
          pw.Expanded(
            child: reportCard(ReportIcon.calendar, 'Recording', reportPairs([
              ('Recorded', '${reportDate(recorded)}, ${clock(recorded)}'),
              ('Duration', '${r.durationS} s'),
              ('Wrist', d.wristLabel),
            ], wide: const {'Recorded'})),
          ),
          pw.SizedBox(width: 8),
          pw.Expanded(
            child: reportCard(ReportIcon.watch, 'Device', reportPairs([
              ('Device', kEcgReportDevice),
              if (x.firmware != null) ('Band firmware', pdfSafe(x.firmware!)),
            ])),
          ),
        ],
      ),
      pw.SizedBox(height: 8),
      // The band's result and the reading's numbers.
      reportHeadlineBand(
        label: 'Band-reported result',
        headline: d.categoryLabel,
        stats: [
          reportStat(ReportIcon.heart, 'Avg heart rate',
              r.avgHr == null ? 'not reported' : '${r.avgHr}',
              unit: r.avgHr == null ? null : 'bpm'),
          reportStatDivider(),
          reportStat(ReportIcon.bars, 'Signal quality',
              r.quality == null ? 'not reported' : '${r.quality}'),
          reportStatDivider(),
          reportStat(ReportIcon.bolt, 'Interruptions', '${r.interruptions}'),
          reportStatDivider(),
          reportStat(ReportIcon.dash, 'Missing segments', '${r.missingSegments}'),
          reportStatDivider(),
          reportStat(ReportIcon.layers, 'Samples', '${r.sampleCount}',
              unit: 'at $kEcgSampleRateHz Hz'),
        ],
      ),
      for (final line in remarks)
        pw.Padding(
            padding: const pw.EdgeInsets.only(top: 4),
            child: pw.Text(line, style: reportSmall)),
      pw.SizedBox(height: 10),
      if (strips.isEmpty)
        pw.Text('No waveform was saved with this reading.', style: reportSmall)
      else ...[
        pw.Text(
          'Filtered, input-referred microvolts as the band sent them. '
          'The pulse at the start of each row is 1 mV. Grey areas are '
          'missing seconds.',
          style: reportNote,
        ),
        pw.SizedBox(height: 4),
        for (final s in strips) _strip(s),
      ],
    ],
  ));
  return doc.save();
}

/// Deletes every report written for [r] from the temporary folder, matched
/// by the reading id the file name ends with, so no other reading's report
/// is touched. Not by the whole name: its time part is local time, and a
/// report written in another time zone has a different one. The staged
/// `.part` of an interrupted write goes too. A deleted reading must not
/// leave a copy behind. Best-effort; never throws.
Future<void> deleteEcgReportsFor(EcgReading r, {Directory? tmpRoot}) async {
  try {
    tmpRoot ??= await getTemporaryDirectory();
    final id = r.id.replaceAll(RegExp('[^A-Za-z0-9_]'), '');
    final mine =
        RegExp('^openstrap-ecg-\\d{4}-\\d{2}-\\d{2}-\\d{6}-$id\\.pdf(\\.part)?\$');
    await for (final e in tmpRoot.list()) {
      if (e is File && mine.hasMatch(e.uri.pathSegments.last)) {
        try {
          await e.delete();
        } catch (_) {}
      }
    }
  } catch (_) {}
}

/// How long a shared report stays in the temporary folder: long enough for
/// the app it was shared to to read it.
const Duration kEcgReportKeep = Duration(hours: 24);

/// Deletes ECG reports in the temporary folder last written more than
/// [maxAge] ago, so sharing many readings does not pile up copies of the
/// record. Best-effort; never throws.
Future<void> sweepOldEcgReports({
  Directory? tmpRoot,
  Duration maxAge = kEcgReportKeep,
  DateTime? now,
}) async {
  try {
    tmpRoot ??= await getTemporaryDirectory();
    final cutoff = (now ?? DateTime.now()).subtract(maxAge);
    for (final e in tmpRoot.listSync()) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (!name.startsWith('openstrap-ecg-')) continue;
      try {
        if (e.lastModifiedSync().isBefore(cutoff)) await e.delete();
      } catch (_) {}
    }
  } catch (_) {}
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
  final tmp = await getTemporaryDirectory();
  await sweepOldEcgReports(tmpRoot: tmp);
  final file = File('${tmp.path}/${ecgReportFileName(d.reading)}');
  // Write beside the target, then rename: an app still reading an earlier
  // share of this reading keeps the file it opened.
  final part = File('${file.path}.part');
  try {
    await part.writeAsBytes(bytes, flush: true);
    await part.rename(file.path);
  } catch (_) {
    // A failed write must not leave part of the record behind.
    for (final f in [part, file]) {
      try {
        await f.delete();
      } catch (_) {}
    }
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
