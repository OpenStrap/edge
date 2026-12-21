// The look shared by the app's PDF reports for a doctor (the ECG reading and
// the health summary): colours, line icons, the title row, the labelled
// cards, the stat band and the footer. One copy, so the reports cannot drift
// apart. Pure `pdf` widgets; no Flutter, no localisation (the reports are
// English).

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

const reportTeal = PdfColor.fromInt(0xFF0F6B63);
const reportTealSoft = PdfColor.fromInt(0xFFE3F2F0);
const reportTealLine = PdfColor.fromInt(0xFFB9DCD7);
const reportInk2 = PdfColor.fromInt(0xFF5F6368);
const reportRule = PdfColor.fromInt(0xFFDADCE0);

/// Small text in the report's secondary colour.
const reportNote = pw.TextStyle(fontSize: 7.5, color: reportInk2);

/// Body text of a report.
const reportSmall = pw.TextStyle(fontSize: 8.5);

String _two(int v) => v.toString().padLeft(2, '0');

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

/// `18 Dec 2026`: day, month in letters and year, so the date reads the same
/// to a reader used to either day-month or month-day order.
String reportDate(DateTime d) => '${d.day} ${_months[d.month - 1]} ${d.year}';

/// `HH:mm`, the clock a report uses when it is given none.
String reportHm(DateTime d) => '${_two(d.hour)}:${_two(d.minute)}';

/// A time of day for a report: `HH:mm` on a 24-hour clock, else `h:mm AM`.
/// The period stays English whatever the app language, because the reports
/// are English and their font has no glyphs for, say, Chinese or Thai markers.
String reportClock(DateTime d, {required bool use24h}) {
  if (use24h) return reportHm(d);
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  return '$h:${_two(d.minute)} ${d.hour < 12 ? 'AM' : 'PM'}';
}

/// Report text the PDF's built-in font can draw: Latin-1. Anything else in
/// text a person typed or an app named (emoji, CJK, Cyrillic) becomes `?`,
/// because the font has no glyph for it and rendering would fail.
String pdfSafe(String s) => String.fromCharCodes([
      for (final c in s.runes)
        if (c == 0x0A || (c >= 0x20 && c <= 0x7E) || (c >= 0xA0 && c <= 0xFF))
          c
        else
          0x3F,
    ]);

/// Line icons drawn for the reports (24 × 24, stroked).
abstract final class ReportIcon {
  static const heart =
      '<path d="M12 20s-7-4.4-9-9a4.8 4.8 0 0 1 9-3 4.8 4.8 0 0 1 9 3c-2 4.6-9 9-9 9z"/>';
  static const pulse = '<path d="M3 12h4l2-4 3 8 2-4h7"/>';
  static const person =
      '<circle cx="12" cy="8" r="4"/><path d="M4 21c0-4 3.6-7 8-7s8 3 8 7"/>';
  static const calendar =
      '<rect x="3" y="5" width="18" height="16" rx="2"/><path d="M3 10h18M8 3v4M16 3v4"/>';
  static const watch =
      '<rect x="6" y="6" width="12" height="12" rx="3"/><path d="M9 6l1-3h4l1 3M9 18l1 3h4l1-3"/>';
  static const bars = '<path d="M5 20v-4M10 20v-8M15 20v-12M20 20V4"/>';
  static const bolt = '<path d="M13 2L4 14h7l-1 8 9-12h-7z"/>';
  static const dash = '<path d="M3 12h4M10 12h4M17 12h4"/>';
  static const layers =
      '<path d="M12 3l9 5-9 5-9-5z"/><path d="M3 13l9 5 9-5"/>';
  static const gauge =
      '<path d="M4 16a8 8 0 1 1 16 0"/><path d="M12 16l4-5"/><circle cx="12" cy="16" r="1"/>';
  static const flag = '<path d="M5 21V4M5 4h11l-2 4 2 4H5"/>';
  static const pill =
      '<rect x="3" y="9" width="18" height="6" rx="3" transform="rotate(-45 12 12)"/><path d="M9.5 9.5l5 5"/>';
  static const chart = '<path d="M4 20V4M4 20h16M7 15l4-4 3 3 5-6"/>';
}

String _iconSvg(String body, PdfColor color) {
  final hex = color.toHex().substring(0, 7);
  return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" '
      'fill="none" stroke="$hex" stroke-width="2" '
      'stroke-linecap="round" stroke-linejoin="round">$body</svg>';
}

/// One of the [ReportIcon]s at [size] points.
pw.Widget reportIcon(String body, double size, {PdfColor color = reportTeal}) =>
    pw.SizedBox(
        width: size,
        height: size,
        child: pw.SvgImage(svg: _iconSvg(body, color)));

/// The first row of every report: a heart with a pulse line, the title, a
/// short subtitle, two slanted stripes and when (and by what) it was made.
pw.Widget reportTitleRow({
  required String title,
  required String subtitle,
  required String generated,
}) =>
    pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.center,
      children: [
        pw.Stack(alignment: pw.Alignment.center, children: [
          reportIcon(ReportIcon.heart, 26),
          pw.Padding(
              padding: const pw.EdgeInsets.only(bottom: 2),
              child: reportIcon(ReportIcon.pulse, 13)),
        ]),
        pw.SizedBox(width: 8),
        pw.Text(title,
            style: pw.TextStyle(fontSize: 20, fontWeight: pw.FontWeight.bold)),
        pw.Container(
            margin: const pw.EdgeInsets.symmetric(horizontal: 10),
            width: 0.8,
            height: 18,
            color: reportRule),
        pw.Text(subtitle,
            style: const pw.TextStyle(fontSize: 9.5, color: reportInk2)),
        // The rest of the row: the stripes and the generated line, which
        // wraps onto a second line rather than run past the margin when the
        // page is narrow (a portrait report on a 12-hour clock).
        pw.Expanded(
          child: pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.end,
            children: [
        pw.SizedBox(
          width: 40,
          height: 22,
          child: pw.CustomPaint(painter: (c, size) {
            c
              ..setFillColor(reportTealLine)
              ..moveTo(10, 0)
              ..lineTo(20, 0)
              ..lineTo(30, size.y)
              ..lineTo(20, size.y)
              ..closePath()
              ..fillPath()
              ..setFillColor(reportTeal)
              ..moveTo(22, 0)
              ..lineTo(30, 0)
              ..lineTo(40, size.y)
              ..lineTo(32, size.y)
              ..closePath()
              ..fillPath();
          }),
        ),
        pw.SizedBox(width: 10),
        pw.Flexible(
          child: pw.Text(generated,
              textAlign: pw.TextAlign.right,
              style: const pw.TextStyle(fontSize: 8, color: reportInk2)),
        ),
            ],
          ),
        ),
      ],
    );

/// The pale teal label bar used by cards and section headings.
pw.Widget reportLabelBar(String icon, String title) => pw.Container(
      padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: pw.BoxDecoration(
        color: reportTealSoft,
        borderRadius: pw.BorderRadius.circular(3),
      ),
      child: pw.Row(children: [
        reportIcon(icon, 10),
        pw.SizedBox(width: 5),
        pw.Text(title.toUpperCase(),
            style: pw.TextStyle(
                fontSize: 8,
                color: reportTeal,
                fontWeight: pw.FontWeight.bold,
                letterSpacing: 0.4)),
      ]),
    );

/// A section heading in a report's body.
pw.Widget reportSection(String icon, String title) => pw.Padding(
      padding: const pw.EdgeInsets.only(top: 12, bottom: 5),
      child: reportLabelBar(icon, title),
    );

/// A bordered card with a label bar and [body] under it. [bodyHeight] gives
/// cards in one row the same height.
pw.Widget reportCard(String icon, String title, List<pw.Widget> body,
        {double? bodyHeight = 28}) =>
    pw.Container(
      decoration: pw.BoxDecoration(
        border: pw.Border.all(color: reportTealLine, width: 0.7),
        borderRadius: pw.BorderRadius.circular(4),
      ),
      child: pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
        children: [
          pw.Padding(
            padding: const pw.EdgeInsets.all(3),
            child: reportLabelBar(icon, title),
          ),
          pw.Container(
            height: bodyHeight,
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
List<pw.Widget> reportPairs(List<(String, String)> items,
    {Set<String> wide = const {}}) {
  final lines = <List<(String, String)>>[];
  for (final kv in items) {
    if (wide.contains(kv.$1) ||
        lines.isEmpty ||
        lines.last.length == 2 ||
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
                style: const pw.TextStyle(fontSize: 8.5, color: reportInk2)),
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

/// The person card's pairs from the app profile, or empty when none is set.
List<(String, String)> reportPersonPairs({
  int? age,
  String? sex,
  double? heightCm,
  double? weightKg,
}) =>
    [
      if (age != null) ('Age', '$age'),
      if (sex != null && sex.isNotEmpty)
        ('Sex', switch (sex.toLowerCase()) {
          'm' => 'Male',
          'f' => 'Female',
          final other => pdfSafe(other.toUpperCase()),
        }),
      if (heightCm != null) ('Height', '${heightCm.round()} cm'),
      if (weightKg != null) ('Weight', '${weightKg.toStringAsFixed(1)} kg'),
    ];

/// The person card: the profile's pairs, or a line saying none is set.
pw.Widget reportPersonCard(List<(String, String)> person,
        {double? bodyHeight = 28}) =>
    reportCard(
      ReportIcon.person,
      'Person',
      person.isEmpty
          ? [pw.Text('Not set in the app profile.', style: reportNote)]
          : reportPairs(person),
      bodyHeight: bodyHeight,
    );

/// One number in the stat band: an icon, a small caps label and the value.
pw.Widget reportStat(String icon, String label, String value, {String? unit}) =>
    pw.Expanded(
      child: pw.Padding(
        padding: const pw.EdgeInsets.symmetric(horizontal: 8),
        child: pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Padding(
                padding: const pw.EdgeInsets.only(top: 1),
                child: reportIcon(icon, 11)),
            pw.SizedBox(width: 5),
            pw.Expanded(
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  pw.Text(label.toUpperCase(),
                      style: const pw.TextStyle(
                          fontSize: 6.5, color: reportInk2, letterSpacing: 0.3)),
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
                            style: const pw.TextStyle(
                                fontSize: 8, color: reportInk2)),
                    ]),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );

/// The thin rule between two [reportStat]s.
pw.Widget reportStatDivider() =>
    pw.Container(width: 0.6, height: 26, color: reportTealLine);

/// The band of a report's headline: a dark block with a slanted edge holding
/// [label] and [headline], then [stats] on the pale band. The block is the
/// same colour whatever the headline says, so the colour never suggests a
/// finding.
pw.Widget reportHeadlineBand({
  required String label,
  required String headline,
  required List<pw.Widget> stats,
  double blockWidth = 196,
}) =>
    pw.ClipRRect(
      horizontalRadius: 5,
      verticalRadius: 5,
      child: pw.Container(
        color: reportTealSoft,
        child: pw.Row(children: [
          pw.Container(
            width: blockWidth,
            height: 50,
            child: pw.Stack(children: [
              pw.Positioned.fill(
                child: pw.CustomPaint(painter: (c, size) {
                  c
                    ..setFillColor(reportTeal)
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
                    pw.Text(label.toUpperCase(),
                        style: pw.TextStyle(
                            fontSize: 7,
                            color: PdfColors.white,
                            fontWeight: pw.FontWeight.bold,
                            letterSpacing: 0.4)),
                    pw.SizedBox(height: 4),
                    pw.SizedBox(
                      width: blockWidth - 38,
                      height: 22,
                      child: pw.FittedBox(
                        fit: pw.BoxFit.scaleDown,
                        alignment: pw.Alignment.centerLeft,
                        child: pw.Text(headline,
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
          ...stats,
        ]),
      ),
    );

/// The footer of every page: [left] (may be empty), the [disclaimer] and the
/// page number.
pw.Widget reportFooter(pw.Context ctx,
        {String left = '', required String disclaimer}) =>
    pw.Container(
      margin: const pw.EdgeInsets.only(top: 6),
      padding: const pw.EdgeInsets.only(top: 4),
      decoration: const pw.BoxDecoration(
          border: pw.Border(top: pw.BorderSide(color: reportRule, width: 0.5))),
      child: pw.Row(children: [
        if (left.isNotEmpty) pw.Text(left, style: reportNote),
        pw.Spacer(),
        pw.Text(disclaimer, style: reportNote),
        pw.Spacer(),
        pw.Text('Page ${ctx.pageNumber} of ${ctx.pagesCount}',
            style: reportNote),
      ]),
    );
