// Doctor report: a PDF health summary built from the local derived series,
// in the same layout as the ECG report (report_style.dart). Pure render in
// [renderDoctorReport]; DB reads in [buildDoctorReport]. A metric with no days
// prints "not measured". Nothing is filled or estimated.
//
// Blood pressure comes from the user's own cuff, through the phone's health
// app. It gets its own section, every figure carries its source's name, each
// source is summarised on its own, and this app's sleep, resting heart rate
// and readiness for the same day sit beside a reading, never mixed into it.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:path_provider/path_provider.dart';

import '../data/day_label.dart';
import '../ecg/ecg_models.dart' show EcgCategory;
import '../health/cuff_readings.dart';
import 'ecg_report.dart' show loadReportContext;
import 'report_style.dart';
import '../data/db.dart';
import '../data/med_store.dart';
import '../data/served_readiness.dart';
import '../sync/reset_gate.dart';
import '../state/vitals_only.dart';

class DoctorMetric {
  const DoctorMetric(this.label, this.unit, this.points, {this.decimals = 0});
  final String label;
  final String unit;

  /// (yyyy-MM-dd, value), oldest first, only days that have a value.
  final List<({String date, double v})> points;
  final int decimals;
}

class DoctorEvent {
  const DoctorEvent(this.date, this.text);
  final String date;
  final String text;
}

class DoctorMed {
  const DoctorMed(this.name, this.dose, this.taken, this.of);
  final String name;
  final String dose;
  final int taken;
  final int of;
}

class DoctorReportData {
  const DoctorReportData({
    required this.from,
    required this.to,
    required this.generated,
    this.age,
    this.sex,
    this.heightCm,
    this.weightKg,
    this.metrics = const [],
    this.events = const [],
    this.meds = const [],
    this.cuff = const [],
    this.generatedAt,
    this.clock,
    this.band,
    this.firmware,
    this.appVersion,
  });
  final String from, to, generated; // yyyy-MM-dd
  final int? age;
  final String? sex;
  final double? heightCm, weightKg;
  final List<DoctorMetric> metrics;
  final List<DoctorEvent> events;
  final List<DoctorMed> meds;

  /// Blood-pressure readings from the user's cuff in the period, newest
  /// first.
  final List<CuffReading> cuff;

  /// When the PDF was made; the time is printed only when this is set.
  final DateTime? generatedAt;

  /// Formats a time of day, following the app's clock setting. `HH:mm` when
  /// null.
  final String Function(DateTime)? clock;

  /// The band paired when the report was made, by its model name (e.g.
  /// `WHOOP 5`); null when the app cannot name it.
  final String? band;

  /// The band firmware in use when the report was made, and the app version.
  final String? firmware, appVersion;
}

// metric_series keys, as pivoted by v_daily in data/db.dart.
const _specs = <(String key, String label, String unit, int dec, double scale)>[
  ('rhr', 'Resting heart rate', 'bpm', 0, 1),
  ('rmssd', 'Overnight HRV (RMSSD)', 'ms', 0, 1),
  ('tst_min', 'Sleep duration', 'h', 1, 1 / 60),
  ('resp_rate', 'Respiratory rate', 'br/min', 1, 1),
  ('spo2', 'Blood oxygen', '%', 0, 1),
  ('skin_temp_z', 'Skin temperature vs baseline', 'z-score', 1, 1),
  ('readiness', 'Readiness', '/100', 0, 1),
  ('strain', 'Strain', '', 1, 1),
  ('steps', 'Steps', '', 0, 1),
];

/// One stored ECG reading as the report prints it. A category this version
/// does not know is left out, never printed as its stored name.
@visibleForTesting
String ecgEventText(Map<String, Object?> e) {
  final c = EcgCategory.parse(e['category'] as String?);
  return 'ECG reading'
      '${c != null ? ', band category: ${c.label}' : ''}'
      '${e['avg_hr'] != null ? ', avg HR ${e['avg_hr']} bpm' : ''}';
}

Future<File> buildDoctorReport({
  int days = 90,
  DateTime? now,
  String Function(DateTime)? clock,
  String? band,
}) async {
  final gen = ResetGate.generation;
  final at = now ?? DateTime.now();
  final to = dayLabelOf(at);
  // Calendar days, not 24 h steps: a DST change must not move the window.
  final from = dayLabelBefore(to, days - 1)!;
  final metrics = <DoctorMetric>[];
  // Settings › Vitals only: the report carries measurements, not scores.
  final scores = !await VitalsOnlyMode.stored();
  for (final s in _specs) {
    if (!scores && isScoreKey(s.$1)) continue;
    // Own-measured days only: a vendor snapshot is not our measurement.
    final rows = s.$1 == 'readiness'
        ? await servedReadinessRows(from)
        : kOvernightSeriesKeys.contains(s.$1)
            ? await servedOvernightRows(s.$1, from)
            : await LocalDb.metricSeries(s.$1, from: from, measuredOnly: true);
    metrics.add(DoctorMetric(s.$2, s.$3, [
      for (final r in rows)
        if ((r['date'] as String).compareTo(to) <= 0)
          (date: r['date'] as String, v: (r['value'] as num).toDouble() * s.$5),
    ], decimals: s.$4));
  }

  final ctx =
      await loadReportContext(atSec: at.millisecondsSinceEpoch ~/ 1000);
  // Cuff readings of the same calendar days as the rest of the report.
  final fromSec = localDayStartSec(from);
  final cuff = [
    for (final r in await loadCuffReadings(
        from: fromSec == null
            ? DateTime(at.year, at.month, at.day - days)
            : DateTime.fromMillisecondsSinceEpoch(fromSec * 1000)))
      if (dayLabelOf(r.at).compareTo(to) <= 0) r,
  ];

  final events = <DoctorEvent>[];
  for (final r in await LocalDb.metricSeries('irregular_rhythm_flag', from: from, measuredOnly: true)) {
    if ((r['value'] as num) == 1 && (r['date'] as String).compareTo(to) <= 0) {
      events.add(DoctorEvent(r['date'] as String,
          'Irregular heart rhythm screen flagged (overnight pulse timing)'));
    }
  }
  for (final e in await LocalDb.listEcgReadings(
      limit: 500,
      fromTs: localDayStartSec(from),
      toTs: localDayEndSec(to))) {
    final d = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(
        (e['start_ts'] as int) * 1000));
    if (d.compareTo(from) < 0 || d.compareTo(to) > 0) continue;
    events.add(DoctorEvent(d, ecgEventText(e)));
  }
  events.sort((a, b) => a.date.compareTo(b.date));

  final db = await LocalDb.instance;
  final defs = await MedDb.defs(db);
  final doses = await MedDb.doses(db, from: from, to: to);
  final meds = <DoctorMed>[];
  for (final d in defs) {
    var taken = 0, of = 0;
    for (var i = 0; i < days; i++) {
      final lbl = dayLabelBefore(to, i)!;
      final slots = slotsForDay(
        [d],
        lbl,
        {d.key: doses['${d.key}|$lbl'] ?? const {}},
        now: at,
      );
      final a = adherence(slots);
      taken += a.taken;
      of += a.of;
    }
    meds.add(DoctorMed(d.label, d.doseLabel, taken, of));
  }

  final data = DoctorReportData(
    from: from,
    to: to,
    generated: to,
    age: ctx.age,
    sex: ctx.sex,
    heightCm: ctx.heightCm,
    weightKg: ctx.weightKg,
    metrics: metrics,
    events: events,
    meds: meds,
    cuff: cuff,
    generatedAt: at,
    clock: clock,
    band: band,
    firmware: ctx.firmware,
    appVersion: ctx.appVersion,
  );
  final bytes = await renderDoctorReport(data);
  // A reset that began while this was built must not leave a copy of the
  // record behind, so refuse before and after the write.
  if (ResetGate.changedSince(gen)) throw StateError('Data was deleted while the report was being built.');
  final file = File('${(await getTemporaryDirectory()).path}/openstrap-report-$to.pdf');
  await file.writeAsBytes(bytes, flush: true);
  if (ResetGate.changedSince(gen)) {
    try {
      await file.delete();
    } catch (_) {}
    throw StateError('Data was deleted while the report was being built.');
  }
  return file;
}

String _fmt(double v, int dec) => v.toStringAsFixed(dec);

double? _mean(Iterable<double> v) =>
    v.isEmpty ? null : v.reduce((a, b) => a + b) / v.length;

/// `24 Aug 2026` from `2026-08-24`; the label itself when it does not parse.
String _day(String label) {
  final d = DateTime.tryParse(label);
  return d == null ? label : reportDate(d);
}

List<String> _row(DoctorMetric m, DoctorReportData d) {
  final p = m.points;
  if (p.isEmpty) {
    return [m.label, m.unit, '-', '-', '-', '-', '-', '0'];
  }
  String cut(int days) {
    final lo = dayLabelBefore(d.to, days - 1) ?? d.to;
    final x = _mean([
      for (final e in p)
        if (e.date.compareTo(lo) >= 0) e.v,
    ]);
    return x == null ? '-' : _fmt(x, m.decimals);
  }

  final vs = [for (final e in p) e.v];
  vs.sort();
  return [
    m.label,
    m.unit,
    cut(7),
    cut(30),
    _fmt(_mean(vs)!, m.decimals),
    _fmt(vs.first, m.decimals),
    _fmt(vs.last, m.decimals),
    '${p.length}',
  ];
}

/// The mean of the last 30 days of [label], or null.
String? _last30(DoctorReportData d, String label) {
  for (final m in d.metrics) {
    if (m.label != label) continue;
    final lo = dayLabelBefore(d.to, 29) ?? d.to;
    final x = _mean([
      for (final e in m.points)
        if (e.date.compareTo(lo) >= 0) e.v,
    ]);
    return x == null ? null : _fmt(x, m.decimals);
  }
  return null;
}

/// A report table: a pale teal header row, then rows split by thin rules.
/// [flex] gives each column's share of the width; [right] the columns whose
/// text is aligned right (numbers).
pw.Widget _table(
  List<String> headers,
  List<List<String>> rows, {
  required List<double> flex,
  Set<int> right = const {},
}) {
  pw.Widget cell(String t, int i, {bool head = false}) => pw.Padding(
    padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 3),
    child: pw.Text(
      pdfSafe(head ? t.toUpperCase() : t),
      textAlign: right.contains(i) ? pw.TextAlign.right : pw.TextAlign.left,
      style: head
          ? pw.TextStyle(
              fontSize: 6.5,
              color: reportTeal,
              fontWeight: pw.FontWeight.bold,
              letterSpacing: 0.3,
            )
          : const pw.TextStyle(fontSize: 8),
    ),
  );
  return pw.Table(
    columnWidths: {
      for (var i = 0; i < flex.length; i++) i: pw.FlexColumnWidth(flex[i]),
    },
    border: const pw.TableBorder(
      horizontalInside: pw.BorderSide(color: reportRule, width: 0.5),
      bottom: pw.BorderSide(color: reportRule, width: 0.5),
    ),
    children: [
      pw.TableRow(
        repeat: true,
        decoration: const pw.BoxDecoration(color: reportTealSoft),
        children: [
          for (var i = 0; i < headers.length; i++)
            cell(headers[i], i, head: true),
        ],
      ),
      for (final r in rows)
        pw.TableRow(
          children: [for (var i = 0; i < r.length; i++) cell(r[i], i)],
        ),
    ],
  );
}

const _chartW = 160.0, _chartH = 54.0;

/// Height of the three cards under the title: room for three lines.
const _cardH = 38.0;

pw.Widget _chart(DoctorMetric m) {
  final p = m.points;
  final lo = p.isEmpty
      ? 0.0
      : p.map((e) => e.v).reduce((a, b) => a < b ? a : b);
  final hi = p.isEmpty
      ? 0.0
      : p.map((e) => e.v).reduce((a, b) => a > b ? a : b);
  return pw.SizedBox(
    width: _chartW,
    child: pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Text(
          '${m.label} (${m.unit})',
          style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
        ),
        pw.SizedBox(height: 3),
        if (p.length < 2)
          pw.Container(
            width: _chartW,
            height: _chartH,
            alignment: pw.Alignment.center,
            decoration: pw.BoxDecoration(
              border: pw.Border.all(color: reportRule, width: 0.5),
            ),
            child: pw.Text('not measured', style: reportNote),
          )
        else
          pw.CustomPaint(
            size: const PdfPoint(_chartW, _chartH),
            painter: (canvas, size) {
              final span = hi == lo ? 1.0 : hi - lo;
              final t0 = DateTime.parse(p.first.date).millisecondsSinceEpoch;
              final tSpan =
                  (DateTime.parse(p.last.date).millisecondsSinceEpoch - t0)
                      .clamp(1, 1 << 62);
              canvas
                ..setStrokeColor(reportRule)
                ..setLineWidth(0.4);
              for (var k = 1; k < 4; k++) {
                canvas
                  ..moveTo(0, size.y * k / 4)
                  ..lineTo(size.x, size.y * k / 4);
              }
              canvas
                ..strokePath()
                ..setStrokeColor(reportTealLine)
                ..setLineWidth(0.6)
                ..drawRect(0, 0, size.x, size.y)
                ..strokePath()
                ..setStrokeColor(reportTeal)
                ..setLineWidth(1.1);
              for (var i = 0; i < p.length; i++) {
                final x =
                    (DateTime.parse(p[i].date).millisecondsSinceEpoch - t0) /
                    tSpan *
                    size.x;
                final y = (p[i].v - lo) / span * (size.y - 6) + 3;
                i == 0 ? canvas.moveTo(x, y) : canvas.lineTo(x, y);
              }
              canvas.strokePath();
            },
          ),
        pw.SizedBox(height: 2),
        pw.Text(
          p.length < 2
              ? ''
              : 'Range ${_fmt(lo, m.decimals)} to ${_fmt(hi, m.decimals)}, '
                    '${_day(p.first.date)} to ${_day(p.last.date)}',
          style: const pw.TextStyle(fontSize: 6.5, color: reportInk2),
        ),
      ],
    ),
  );
}

/// The most readings the blood-pressure table lists; the summary above it
/// covers all of them.
const kDoctorReportCuffRows = 40;

String _mm(double? v) => v == null ? '-' : v.round().toString();

String _range(double? lo, double? hi) =>
    lo == null || hi == null ? '-' : '${_mm(lo)} to ${_mm(hi)}';

List<pw.Widget> _bloodPressure(DoctorReportData d) {
  final clock = d.clock ?? reportHm;
  final out = <pw.Widget>[
    reportSection(ReportIcon.gauge, 'Blood pressure (cuff)'),
    pw.Text(
      'Readings from the user\'s own blood-pressure monitor, imported through '
      'the phone\'s health app. They are not measured by the band. Each source '
      'is summarised on its own and never combined with another.',
      style: reportNote,
    ),
    pw.SizedBox(height: 5),
  ];
  if (d.cuff.isEmpty) {
    out.add(
      pw.Text('No readings imported in this period.', style: reportSmall),
    );
    return out;
  }
  out.add(
    _table(
      [
        'Source',
        'Readings',
        'First',
        'Last',
        'Mean (mmHg)',
        'Systolic',
        'Diastolic',
      ],
      [
        for (final s in summarizeCuffReadings(d.cuff))
          [
            s.source,
            '${s.count}',
            reportDate(s.first),
            reportDate(s.last),
            '${_mm(s.meanSystolic)}/${_mm(s.meanDiastolic)}',
            _range(s.minSystolic, s.maxSystolic),
            _range(s.minDiastolic, s.maxDiastolic),
          ],
      ],
      flex: const [3, 1.2, 1.7, 1.7, 1.6, 1.4, 1.4],
      right: const {1, 4, 5, 6},
    ),
  );
  // This app's numbers for the same day, beside each reading: two sources
  // side by side, so a doctor can read one against the other. Labelled
  // "same day", not "band": a day can come from another wearable's data.
  final byLabel = {for (final m in d.metrics) m.label: m};
  final beside = <(String head, DoctorMetric m)>[
    if (byLabel['Sleep duration'] case final m?) ('Sleep (same day)', m),
    if (byLabel['Resting heart rate'] case final m?)
      ('Resting HR (same day)', m),
    if (byLabel['Readiness'] case final m?) ('Readiness (same day)', m),
  ];
  String bandOn(DoctorMetric m, String day) {
    for (final e in m.points) {
      if (e.date == day) return _fmt(e.v, m.decimals);
    }
    return '-';
  }

  final shown = d.cuff.take(kDoctorReportCuffRows).toList();
  out
    ..add(pw.SizedBox(height: 8))
    ..add(
      _table(
        [
          'Date',
          'Time',
          'Reading (mmHg)',
          'Source',
          for (final b in beside) b.$1,
        ],
        [
          for (final r in shown)
            [
              reportDate(r.at),
              clock(r.at),
              r.label.replaceAll('–', '-'),
              r.source,
              for (final b in beside) bandOn(b.$2, dayLabelOf(r.at)),
            ],
        ],
        flex: [1.7, 1.1, 1.5, 2.6, for (final _ in beside) 1.4],
        right: {2, for (var i = 0; i < beside.length; i++) 4 + i},
      ),
    );
  if (d.cuff.length > shown.length) {
    out.add(
      pw.Padding(
        padding: const pw.EdgeInsets.only(top: 3),
        child: pw.Text(
          'The ${shown.length} most recent of ${d.cuff.length} readings.',
          style: reportNote,
        ),
      ),
    );
  }
  return out;
}

/// [compress] is for tests, which read the page text.
Future<Uint8List> renderDoctorReport(
  DoctorReportData d, {
  bool compress = true,
}) async {
  final doc = pw.Document(title: 'Health summary', compress: compress);
  final clock = d.clock ?? reportHm;
  final genDay = DateTime.tryParse(d.generated);
  final generated = [
    'Generated ',
    if (d.generatedAt != null)
      '${reportDate(d.generatedAt!)}, ${clock(d.generatedAt!)}'
    else
      genDay == null ? d.generated : reportDate(genDay),
    if (d.appVersion != null) '\nby OpenStrap ${pdfSafe(d.appVersion!)}',
  ].join();
  final from = DateTime.tryParse(d.from), to = DateTime.tryParse(d.to);
  final days = from == null || to == null
      ? null
      : DateTime.utc(
              to.year,
              to.month,
              to.day,
            ).difference(DateTime.utc(from.year, from.month, from.day)).inDays +
            1;
  final measured = {
    for (final m in d.metrics)
      for (final e in m.points) e.date,
  }.length;
  final device = <(String, String)>[
    if (d.band != null) ('Band', pdfSafe(d.band!)),
    if (d.firmware != null) ('Band firmware', pdfSafe(d.firmware!)),
    if (d.appVersion != null) ('App', 'OpenStrap ${pdfSafe(d.appVersion!)}'),
  ];
  final trend = {
    'Resting heart rate',
    'Overnight HRV (RMSSD)',
    'Sleep duration',
  };
  // Under "Last 30 days" like the rest of the band: the section below has
  // the whole period.
  final lo30 = dayLabelBefore(d.to, 29) ?? d.to;
  final cuff30 = d.cuff
      .where((r) => dayLabelOf(r.at).compareTo(lo30) >= 0)
      .length;
  pw.Widget stat(String icon, String label, String? v, String unit) =>
      reportStat(icon, label, v ?? '-', unit: v == null ? null : unit);

  doc.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.fromLTRB(32, 28, 32, 24),
      footer: (ctx) => reportFooter(
        ctx,
        left: 'OpenStrap health summary',
        disclaimer:
            'Values come from a consumer wearable and the user\'s own '
            'devices. This is not a diagnosis.',
      ),
      build: (_) => [
        reportTitleRow(
          title: 'Health summary',
          subtitle: days == null ? 'Daily measures' : 'Last $days days',
          generated: generated,
        ),
        pw.SizedBox(height: 10),
        pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Expanded(
              child: reportPersonCard(
                reportPersonPairs(
                  age: d.age,
                  sex: d.sex,
                  heightCm: d.heightCm,
                  weightKg: d.weightKg,
                ),
                bodyHeight: _cardH,
              ),
            ),
            pw.SizedBox(width: 8),
            pw.Expanded(
              child: reportCard(ReportIcon.calendar, 'Period', [
                ...reportPairs(
                  [
                    ('From', _day(d.from)),
                    ('To', _day(d.to)),
                    ('Days with data', '$measured'),
                  ],
                  wide: const {'From', 'To', 'Days with data'},
                ),
              ], bodyHeight: _cardH),
            ),
            pw.SizedBox(width: 8),
            pw.Expanded(
              child: reportCard(
                ReportIcon.watch,
                'Device',
                device.isEmpty
                    ? [pw.Text('Not recorded.', style: reportNote)]
                    : reportPairs(device, wide: {for (final p in device) p.$1}),
                bodyHeight: _cardH,
              ),
            ),
          ],
        ),
        pw.SizedBox(height: 8),
        reportHeadlineBand(
          label: 'Averages',
          headline: 'Last 30 days',
          blockWidth: 128,
          stats: [
            stat(
              ReportIcon.heart,
              'Resting HR',
              _last30(d, 'Resting heart rate'),
              'bpm',
            ),
            reportStatDivider(),
            stat(
              ReportIcon.pulse,
              'Overnight HRV',
              _last30(d, 'Overnight HRV (RMSSD)'),
              'ms',
            ),
            reportStatDivider(),
            stat(ReportIcon.layers, 'Sleep', _last30(d, 'Sleep duration'), 'h'),
            reportStatDivider(),
            reportStat(ReportIcon.gauge, 'Cuff readings', '$cuff30'),
          ],
        ),
        reportSection(ReportIcon.bars, 'Daily measures'),
        _table(
          ['Metric', 'Unit', '7-day', '30-day', 'Mean', 'Min', 'Max', 'Days'],
          [for (final m in d.metrics) _row(m, d)],
          flex: const [3.4, 1.2, 1, 1, 1, 1, 1, 0.8],
          right: const {2, 3, 4, 5, 6, 7},
        ),
        pw.Padding(
          padding: const pw.EdgeInsets.only(top: 3),
          child: pw.Text(
            'Days: days with a value in the period. A metric with 0 days was '
            'not measured; nothing is filled in.',
            style: reportNote,
          ),
        ),
        reportSection(ReportIcon.chart, 'Trends'),
        pw.Row(
          mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            for (final m in d.metrics)
              if (trend.contains(m.label)) _chart(m),
          ],
        ),
        ..._bloodPressure(d),
        reportSection(ReportIcon.flag, 'Flagged events'),
        if (d.events.isEmpty)
          pw.Text('None in this period.', style: reportSmall)
        else
          _table(
            ['Date', 'Event'],
            [
              for (final e in d.events) [_day(e.date), e.text],
            ],
            flex: const [1.3, 6],
          ),
        reportSection(ReportIcon.pill, 'Medications'),
        if (d.meds.isEmpty)
          pw.Text('None recorded.', style: reportSmall)
        else
          _table(
            ['Medication', 'Dose', 'Scheduled doses taken'],
            [
              for (final m in d.meds)
                [
                  m.name,
                  m.dose,
                  m.of == 0
                      ? 'no scheduled doses in period'
                      : '${m.taken} of ${m.of}',
                ],
            ],
            flex: const [3, 2, 2.4],
          ),
        pw.SizedBox(height: 10),
        pw.Text(
          'HRV is derived from pulse timing. Blood pressure comes from the cuff '
          'named beside each reading; the band does not measure it. "Same '
          'day" columns are this report\'s own values for that day.',
          style: reportNote,
        ),
      ],
    ),
  );
  return doc.save();
}
