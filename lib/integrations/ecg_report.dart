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

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

/// `18 Dec 2026`: day, month in letters and year, so the date reads the same
/// to a reader used to either day-month or month-day order.
String ecgReportDate(DateTime d) => '${d.day} ${_months[d.month - 1]} ${d.year}';

String _hm(DateTime d) => '${_two(d.hour)}:${_two(d.minute)}';

/// A time of day for the report: `HH:mm` on a 24-hour clock, else `h:mm AM`.
/// The period stays English whatever the app language, because the report
/// is English and its font has no glyphs for, say, Chinese or Thai markers.
String ecgReportClock(DateTime d, {required bool use24h}) {
  if (use24h) return _hm(d);
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  return '$h:${_two(d.minute)} ${d.hour < 12 ? 'AM' : 'PM'}';
}

/// The file name for a reading: its local start time, then its id (the
/// table's primary key, reduced to letters, digits and `_`), so two readings
/// never write the same file.
String ecgReportFileName(EcgReading r) {
  final d = DateTime.fromMillisecondsSinceEpoch(r.startTs * 1000);
  final id = r.id.replaceAll(RegExp('[^A-Za-z0-9_]'), '');
  return 'openstrap-ecg-${d.year}-${_two(d.month)}-${_two(d.day)}'
      '-${_two(d.hour)}${_two(d.minute)}${_two(d.second)}-$id.pdf';
}

/// Report text the PDF's built-in font can draw: Latin-1. Anything else in
/// user-typed text (emoji, CJK, Cyrillic notes) becomes `?`, because the
/// font has no glyph for it and rendering would fail.
String _pdfSafe(String s) => String.fromCharCodes([
      for (final c in s.runes)
        if (c == 0x0A || (c >= 0x20 && c <= 0x7E) || (c >= 0xA0 && c <= 0xFF))
          c
        else
          0x3F,
    ]);

const _gridMinor = PdfColor.fromInt(0xFFF6D5D2);
const _gridMajor = PdfColor.fromInt(0xFFE8A39C);
const _gapFill = PdfColor.fromInt(0xFFE6E6E6);
const _teal = PdfColor.fromInt(0xFF0F6B63);
const _tealSoft = PdfColor.fromInt(0xFFE3F2F0);
const _tealLine = PdfColor.fromInt(0xFFB9DCD7);
const _ink2 = PdfColor.fromInt(0xFF5F6368);
const _rule = PdfColor.fromInt(0xFFDADCE0);

/// Width of the calibration gutter at the start of every row, in mm.
const double _gutterMm = 8;

/// Small line icons, drawn for this report (24 × 24, stroked).
String _icon(String body, {PdfColor color = _teal, double width = 2}) {
  final hex = color.toHex().substring(0, 7);
  return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" '
      'fill="none" stroke="$hex" stroke-width="$width" '
      'stroke-linecap="round" stroke-linejoin="round">$body</svg>';
}

const _iHeart =
    '<path d="M12 20s-7-4.4-9-9a4.8 4.8 0 0 1 9-3 4.8 4.8 0 0 1 9 3c-2 4.6-9 9-9 9z"/>';
const _iPulse = '<path d="M3 12h4l2-4 3 8 2-4h7"/>';
const _iPerson =
    '<circle cx="12" cy="8" r="4"/><path d="M4 21c0-4 3.6-7 8-7s8 3 8 7"/>';
const _iCalendar =
    '<rect x="3" y="5" width="18" height="16" rx="2"/><path d="M3 10h18M8 3v4M16 3v4"/>';
const _iWatch =
    '<rect x="6" y="6" width="12" height="12" rx="3"/><path d="M9 6l1-3h4l1 3M9 18l1 3h4l1-3"/>';
const _iBars = '<path d="M5 20v-4M10 20v-8M15 20v-12M20 20V4"/>';
const _iBolt = '<path d="M13 2L4 14h7l-1 8 9-12h-7z"/>';
const _iDash = '<path d="M3 12h4M10 12h4M17 12h4"/>';
const _iLayers =
    '<path d="M12 3l9 5-9 5-9-5z"/><path d="M3 13l9 5 9-5"/>';

pw.Widget _svg(String body, double size, {PdfColor color = _teal}) =>
    pw.SizedBox(
        width: size, height: size, child: pw.SvgImage(svg: _icon(body, color: color)));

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
                    style: const pw.TextStyle(fontSize: 6.5, color: _ink2)),
              ),
            ),
        ]),
      ),
      pw.SizedBox(height: 6),
    ],
  );
}

pw.Widget _card(String icon, String title, List<pw.Widget> body) =>
    pw.Container(
      decoration: pw.BoxDecoration(
        border: pw.Border.all(color: _tealLine, width: 0.7),
        borderRadius: pw.BorderRadius.circular(4),
      ),
      child: pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
        children: [
          pw.Container(
            margin: const pw.EdgeInsets.all(3),
            padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: pw.BoxDecoration(
              color: _tealSoft,
              borderRadius: pw.BorderRadius.circular(3),
            ),
            child: pw.Row(children: [
              _svg(icon, 10),
              pw.SizedBox(width: 5),
              pw.Text(title,
                  style: pw.TextStyle(
                      fontSize: 8,
                      color: _teal,
                      fontWeight: pw.FontWeight.bold,
                      letterSpacing: 0.4)),
            ]),
          ),
          pw.Container(
            // Same height for all three cards: two lines of pairs.
            height: 28,
            padding: const pw.EdgeInsets.fromLTRB(10, 1, 10, 0),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: body,
            ),
          ),
        ],
      ),
    );

/// One `Label: value` pair per cell, two cells per line. A pair whose label
/// is in [wide] takes a whole line.
List<pw.Widget> _pairs(List<(String, String)> items, {Set<String> wide = const {}}) {
  final lines = <List<(String, String)>>[];
  for (final kv in items) {
    if (wide.contains(kv.$1) || lines.isEmpty || lines.last.length == 2 ||
        wide.contains(lines.last.first.$1)) {
      lines.add([kv]);
    } else {
      lines.last.add(kv);
    }
  }
  pw.Widget cell((String, String) kv) => pw.Expanded(
        child: pw.RichText(
          text: pw.TextSpan(children: [
            pw.TextSpan(
                text: '${kv.$1}:  ',
                style: const pw.TextStyle(fontSize: 8.5, color: _ink2)),
            pw.TextSpan(text: kv.$2, style: const pw.TextStyle(fontSize: 8.5)),
          ]),
        ),
      );
  return [
    for (final line in lines)
      pw.Padding(
        padding: const pw.EdgeInsets.only(top: 2),
        child: pw.Row(children: [
          cell(line.first),
          if (line.length > 1)
            cell(line[1])
          else if (!wide.contains(line.first.$1))
            pw.Expanded(child: pw.SizedBox()),
        ]),
      ),
  ];
}

pw.Widget _stat(String icon, String label, String value, {String? unit}) =>
    pw.Expanded(
      child: pw.Padding(
        padding: const pw.EdgeInsets.symmetric(horizontal: 8),
        child: pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Padding(
                padding: const pw.EdgeInsets.only(top: 1),
                child: _svg(icon, 11)),
            pw.SizedBox(width: 5),
            pw.Expanded(
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  pw.Text(label.toUpperCase(),
                      style: const pw.TextStyle(
                          fontSize: 6.5, color: _ink2, letterSpacing: 0.3)),
                  pw.SizedBox(height: 3),
                  pw.RichText(
                    text: pw.TextSpan(children: [
                      pw.TextSpan(
                          text: value,
                          style: pw.TextStyle(
                              fontSize: 14, fontWeight: pw.FontWeight.bold)),
                      if (unit != null)
                        pw.TextSpan(
                            text: ' $unit',
                            style: const pw.TextStyle(fontSize: 8, color: _ink2)),
                    ]),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );

pw.Widget _divider() => pw.Container(width: 0.6, height: 26, color: _tealLine);

Future<Uint8List> renderEcgReport(EcgReportData d, {bool compress = true}) {
  final r = d.reading;
  final x = d.context;
  final clock = d.clock ?? _hm;
  final doc = pw.Document(title: 'ECG reading', compress: compress);
  const small = pw.TextStyle(fontSize: 8.5);
  const note = pw.TextStyle(fontSize: 7.5, color: _ink2);
  final recorded = DateTime.fromMillisecondsSinceEpoch(r.startTs * 1000);
  // A window of placeholders and empty packets holds no trace to draw.
  final cut = ecgReportStrips(d.packets);
  final strips = cut.any((s) => s.runs.isNotEmpty) ? cut : const <EcgStrip>[];
  final person = <(String, String)>[
    if (x.age != null) ('Age', '${x.age}'),
    if (x.sex != null && x.sex!.isNotEmpty)
      ('Sex', switch (x.sex!.toLowerCase()) {
        'm' => 'Male',
        'f' => 'Female',
        final other => other.toUpperCase(),
      }),
    if (x.heightCm != null) ('Height', '${x.heightCm!.round()} cm'),
    if (x.weightKg != null) ('Weight', '${x.weightKg!.toStringAsFixed(1)} kg'),
  ];
  final remarks = [
    if (d.reasons.isNotEmpty)
      'Why the band could not read it: ${_pdfSafe(d.reasons.join(', '))}.',
    if ((r.notes ?? '').trim().isNotEmpty) 'Notes: ${_pdfSafe(r.notes!.trim())}',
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
    footer: (ctx) => pw.Container(
      margin: const pw.EdgeInsets.only(top: 6),
      padding: const pw.EdgeInsets.only(top: 4),
      decoration: const pw.BoxDecoration(
          border: pw.Border(top: pw.BorderSide(color: _rule, width: 0.5))),
      child: pw.Row(children: [
        if (strips.isNotEmpty)
          pw.Text(
            '${kEcgReportMmPerSecond.round()} mm/s  ·  '
            '${kEcgReportMmPerMv.round()} mm/mV  ·  $kEcgSampleRateHz Hz  ·  '
            'No lead or polarity is claimed',
            style: note),
        pw.Spacer(),
        pw.Text(
            'The result comes from the band, not from this app. '
            'Values come from a consumer wearable. This is not a diagnosis.',
            style: note),
        pw.Spacer(),
        pw.Text('Page ${ctx.pageNumber} of ${ctx.pagesCount}', style: note),
      ]),
    ),
    build: (_) => [
      // Title row.
      pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.center,
        children: [
          pw.Stack(alignment: pw.Alignment.center, children: [
            _svg(_iHeart, 26),
            pw.Padding(
                padding: const pw.EdgeInsets.only(bottom: 2),
                child: _svg(_iPulse, 13)),
          ]),
          pw.SizedBox(width: 8),
          pw.Text('ECG reading',
              style: pw.TextStyle(fontSize: 20, fontWeight: pw.FontWeight.bold)),
          pw.Container(
              margin: const pw.EdgeInsets.symmetric(horizontal: 10),
              width: 0.8,
              height: 18,
              color: _rule),
          pw.Text('Single-channel wrist ECG, ${r.durationS} s',
              style: const pw.TextStyle(fontSize: 9.5, color: _ink2)),
          pw.Spacer(),
          pw.SizedBox(
            width: 40,
            height: 22,
            child: pw.CustomPaint(painter: (c, size) {
              c
                ..setFillColor(_tealLine)
                ..moveTo(10, 0)
                ..lineTo(20, 0)
                ..lineTo(30, size.y)
                ..lineTo(20, size.y)
                ..closePath()
                ..fillPath()
                ..setFillColor(_teal)
                ..moveTo(22, 0)
                ..lineTo(30, 0)
                ..lineTo(40, size.y)
                ..lineTo(32, size.y)
                ..closePath()
                ..fillPath();
            }),
          ),
          pw.SizedBox(width: 10),
          pw.Text(
            'Generated ${ecgReportDate(d.generated)}, ${clock(d.generated)}'
            '${x.appVersion == null ? '' : '  |  by OpenStrap ${x.appVersion}'}',
            style: const pw.TextStyle(fontSize: 8, color: _ink2),
          ),
        ],
      ),
      pw.SizedBox(height: 10),
      // Person, recording, device.
      pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Expanded(
            child: _card(_iPerson, 'PERSON', person.isEmpty
                ? [pw.Text('Not set in the app profile.', style: note)]
                : _pairs(person)),
          ),
          pw.SizedBox(width: 8),
          pw.Expanded(
            child: _card(_iCalendar, 'RECORDING', _pairs([
              ('Recorded', '${ecgReportDate(recorded)}, ${clock(recorded)}'),
              ('Duration', '${r.durationS} s'),
              ('Wrist', d.wristLabel),
            ], wide: const {'Recorded'})),
          ),
          pw.SizedBox(width: 8),
          pw.Expanded(
            child: _card(_iWatch, 'DEVICE', _pairs([
              ('Device', kEcgReportDevice),
              if (x.firmware != null) ('Band firmware', _pdfSafe(x.firmware!)),
            ])),
          ),
        ],
      ),
      pw.SizedBox(height: 8),
      // The band's result and the reading's numbers.
      pw.ClipRRect(
        horizontalRadius: 5,
        verticalRadius: 5,
        child: pw.Container(
        color: _tealSoft,
        child: pw.Row(children: [
          pw.Container(
            width: 196,
            height: 50,
            child: pw.Stack(children: [
              pw.Positioned.fill(
                child: pw.CustomPaint(painter: (c, size) {
                  // Dark block with a slanted right edge; rounded left corners
                  // come from the band's own radius.
                  c
                    ..setFillColor(_teal)
                    ..moveTo(0, 0)
                    ..lineTo(size.x - 18, 0)
                    ..lineTo(size.x, size.y)
                    ..lineTo(0, size.y)
                    ..closePath()
                    ..fillPath();
                }),
              ),
              pw.Padding(
                padding: const pw.EdgeInsets.fromLTRB(12, 8, 26, 6),
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Text('BAND-REPORTED RESULT',
                        style: pw.TextStyle(
                            fontSize: 7,
                            color: PdfColors.white,
                            fontWeight: pw.FontWeight.bold,
                            letterSpacing: 0.4)),
                    pw.SizedBox(height: 4),
                    pw.SizedBox(
                      width: 158,
                      height: 22,
                      child: pw.FittedBox(
                        fit: pw.BoxFit.scaleDown,
                        alignment: pw.Alignment.centerLeft,
                        child: pw.Text(d.categoryLabel,
                            style: pw.TextStyle(
                                fontSize: 19,
                                color: PdfColors.white,
                                fontWeight: pw.FontWeight.bold)),
                      ),
                    ),
                  ],
                ),
              ),
            ]),
          ),
          _stat(_iHeart, 'Avg heart rate',
              r.avgHr == null ? 'not reported' : '${r.avgHr}',
              unit: r.avgHr == null ? null : 'bpm'),
          _divider(),
          _stat(_iBars, 'Signal quality',
              r.quality == null ? 'not reported' : '${r.quality}'),
          _divider(),
          _stat(_iBolt, 'Interruptions', '${r.interruptions}'),
          _divider(),
          _stat(_iDash, 'Missing segments', '${r.missingSegments}'),
          _divider(),
          _stat(_iLayers, 'Samples', '${r.sampleCount}',
              unit: 'at $kEcgSampleRateHz Hz'),
        ]),
        ),
      ),
      for (final line in remarks)
        pw.Padding(
            padding: const pw.EdgeInsets.only(top: 4),
            child: pw.Text(line, style: small)),
      pw.SizedBox(height: 10),
      if (strips.isEmpty)
        pw.Text('No waveform was saved with this reading.', style: small)
      else ...[
        pw.Text(
          'Filtered, input-referred microvolts as the band sent them. '
          'The pulse at the start of each row is 1 mV. Grey areas are '
          'missing seconds.',
          style: note,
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
