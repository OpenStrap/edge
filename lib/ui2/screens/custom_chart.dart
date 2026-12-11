// Build your own chart: two stored metrics on one chart, each drawn as a
// percent of its own median over the range so different units can share an
// axis. The tooltip shows the real value and unit.
import 'package:fl_chart/fl_chart.dart' hide LineChart;
import 'package:fl_chart/fl_chart.dart' as fl show LineChart;
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../data/day_label.dart';
import '../../data/db.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/display_text.dart';
import '../ui2.dart';
import 'custom_chart_math.dart';
import 'home_screen.dart' show go, metricValue, prettyDay, unitBeside;
import 'metric_detail.dart' show detailScaffold, specOf;

/// (MetricSpec key, metric_series key). The pairs the Health catalogue
/// charts; `skin_temp_z` is left out because a z-score has no useful median.
const _metrics = <(String, String)>[
  ('resting_hr', 'rhr'),
  ('hrv', 'rmssd'),
  ('hrv_cv', 'hrv_cv'),
  ('lf_hf', 'lf_hf'),
  ('dip', 'dip_pct'),
  ('hrr', 'hrr_bpm'),
  ('sleep', 'tst_min'),
  ('efficiency', 'efficiency'),
  ('deep', 'deep_min'),
  ('rem', 'rem_min'),
  ('nap_min', 'nap_min'),
  ('resp_rate', 'resp_rate'),
  ('brv', 'brv_cv'),
  ('steps', 'steps'),
  ('active_min', 'active_min'),
  ('calories', 'calories'),
  ('strain', 'strain'),
  ('trimp', 'trimp'),
  ('wear', 'worn_min'),
];

/// The one row on Trends that opens the chart.
Widget customChartEntry(BuildContext c) {
  final l = AppLocalizations.of(c);
  return MetricRow(LucideIcons.chartSpline, C.blue,
      l?.customChartTitle ?? 'Compare two metrics', '',
      sub: l?.customChartEntrySub ?? 'Put any two on one chart',
      onTap: () => go(c, const CustomChartScreen()));
}

class CustomChartScreen extends StatefulWidget {
  const CustomChartScreen({super.key});

  @override
  State<CustomChartScreen> createState() => _CustomChartScreenState();
}

class _Loaded {
  final List<String> days; // oldest first, local calendar days
  final List<List<double?>> raw; // per slot, dense
  _Loaded(this.days, this.raw);
}

class _CustomChartScreenState extends State<CustomChartScreen> {
  List<(String, String)>? _have; // metrics with any stored history
  final _pick = <(String, String)?>[null, null];
  int _range = 30;
  _Loaded? _data;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      final counts = await LocalDb.metricSeriesCounts(
          [for (final m in _metrics) m.$2]);
      final have = [for (final m in _metrics) if ((counts[m.$2] ?? 0) > 0) m];
      if (!mounted) return;
      setState(() {
        _have = have;
        if (have.length >= 2) {
          _pick[0] = have[0];
          _pick[1] = have[1];
        }
      });
      await _load();
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _load() async {
    final a = _pick[0], b = _pick[1];
    if (a == null || b == null) return;
    final n = DateTime.now();
    final days = [
      for (var i = _range - 1; i >= 0; i--)
        dayLabelOf(DateTime(n.year, n.month, n.day - i)),
    ];
    final raw = <List<double?>>[];
    for (final m in [a, b]) {
      final rows =
          await LocalDb.metricSeries(m.$2, from: days.first, measuredOnly: true);
      raw.add(denseByDay({
        for (final r in rows)
          r['date'] as String: (r['value'] as num).toDouble(),
      }, days));
    }
    if (!mounted || _pick[0] != a || _pick[1] != b) return;
    setState(() => _data = _Loaded(days, raw));
  }

  void _set(int slot, (String, String) m) {
    setState(() {
      _pick[slot] = m;
      _data = null;
    });
    _load();
  }

  String _title(BuildContext c, (String, String) m) =>
      uiText(c, specOf(m.$1).title);

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final title = l?.customChartTitle ?? 'Compare two metrics';
    final have = _have;
    if (_failed) {
      return detailScaffold(c, title, [
        const SizedBox(height: S.x4),
        StatusCard(l?.wellnessLoadFailedTitle ?? 'This could not be read',
            l?.wellnessLoadFailedBody ?? 'Reading your stored data failed.',
            icon: LucideIcons.databaseZap),
      ]);
    }
    if (have == null) {
      return detailScaffold(c, title, const [
        Padding(
            padding: EdgeInsets.only(top: S.x8),
            child: Center(child: CircularProgressIndicator())),
      ]);
    }
    if (have.length < 2) {
      return detailScaffold(c, title, [
        const SizedBox(height: S.x4),
        StatusCard(
            l?.customChartNeedTwo ??
                'Two metrics with stored history are needed to compare them.',
            '',
            icon: LucideIcons.chartLine),
      ]);
    }
    final d = _data;
    return detailScaffold(c, title, [
      const SizedBox(height: S.x4),
      ChoiceTiles<int>(
        options: [
          for (final r in const [7, 30, 90])
            (r, l?.customChartRangeDays(r) ?? '$r days'),
        ],
        selected: _range,
        onPick: (r) {
          setState(() {
            _range = r;
            _data = null;
          });
          _load();
        },
      ),
      const SizedBox(height: S.x3),
      for (var s = 0; s < 2; s++) ...[
        _Picker(
          color: _seriesColors[s],
          value: _pick[s]!,
          options: have,
          label: (m) => _title(c, m),
          onChanged: (m) => _set(s, m),
        ),
        const SizedBox(height: S.x2),
      ],
      const SizedBox(height: S.x2),
      if (d == null)
        const Padding(
            padding: EdgeInsets.only(top: S.x8),
            child: Center(child: CircularProgressIndicator()))
      else
        ..._body(c, l, d),
    ]);
  }

  List<Widget> _body(BuildContext c, AppLocalizations? l, _Loaded d) {
    final short = <int>[
      for (var s = 0; s < 2; s++)
        if (d.raw[s].where((v) => v != null).length < kCustomChartMinPoints) s
    ];
    if (short.isNotEmpty) {
      return [
        for (final s in short) ...[
          StatusCard(
              l?.customChartNotEnough(_title(c, _pick[s]!)) ??
                  'Not enough data for ${_title(c, _pick[s]!)}',
              l?.customChartNotEnoughBody ??
                  'It needs at least 3 days with a value in this range.',
              icon: LucideIcons.chartLine),
          const SizedBox(height: S.x2),
        ],
      ];
    }
    final norm = [for (final r in d.raw) percentOfMedian(r)];
    // A median of zero or less cannot be scaled; say so as no data.
    final bad = [for (var s = 0; s < 2; s++) if (norm[s].every((v) => v == null)) s];
    if (bad.isNotEmpty) {
      return [
        for (final s in bad)
          StatusCard(
              l?.customChartNotEnough(_title(c, _pick[s]!)) ??
                  'Not enough data for ${_title(c, _pick[s]!)}',
              '',
              icon: LucideIcons.chartLine),
      ];
    }
    final p = P.of(c);
    String real(int s, double v) {
      final spec = specOf(_pick[s]!.$1);
      final u = unitBeside(spec.unit);
      return '${metricValue(spec.unit, v)}${u.isEmpty ? '' : ' $u'}';
    }

    return [
      Surface(
        child: SizedBox(
          height: 240,
          child: fl.LineChart(LineChartData(
            minY: 0,
            gridData: FlGridData(
                drawVerticalLine: false,
                getDrawingHorizontalLine: (_) =>
                    FlLine(color: p.line, strokeWidth: 1)),
            borderData: FlBorderData(show: false),
            titlesData: FlTitlesData(
              topTitles: const AxisTitles(),
              rightTitles: const AxisTitles(),
              leftTitles: AxisTitles(
                sideTitles: SideTitles(
                  showTitles: true,
                  reservedSize: 40,
                  getTitlesWidget: (v, m) => Text('${v.round()}%',
                      style: F.cap.copyWith(color: p.ink3)),
                ),
              ),
              bottomTitles: AxisTitles(
                sideTitles: SideTitles(
                  showTitles: true,
                  reservedSize: 24,
                  interval: (d.days.length - 1).toDouble(),
                  getTitlesWidget: (v, m) => Text(
                      prettyDay(d.days[v.round().clamp(0, d.days.length - 1)], l),
                      style: F.cap.copyWith(color: p.ink3)),
                ),
              ),
            ),
            lineTouchData: LineTouchData(
              touchTooltipData: LineTouchTooltipData(
                getTooltipItems: (spots) => [
                  for (final t in spots)
                    LineTooltipItem(
                      '${_title(c, _pick[t.barIndex]!)}: '
                      '${real(t.barIndex, d.raw[t.barIndex][t.spotIndex]!)}',
                      F.cap.copyWith(color: p.inkOnFill),
                    ),
                ],
              ),
            ),
            lineBarsData: [
              for (var s = 0; s < 2; s++)
                LineChartBarData(
                  color: p.on(_seriesColors[s]),
                  barWidth: 2,
                  isCurved: false,
                  dotData: const FlDotData(show: false),
                  // Spots keep their day index; a gap is a null spot.
                  spots: [
                    for (var i = 0; i < norm[s].length; i++)
                      norm[s][i] == null
                          ? FlSpot.nullSpot
                          : FlSpot(i.toDouble(), norm[s][i]!),
                  ],
                ),
            ],
          )),
        ),
      ),
      const SizedBox(height: S.x3),
      Text(
          l?.customChartScaleNote ??
              'Each line is a percent of its own median over this range. '
                  'Touch the chart for the real values.',
          style: F.cap.copyWith(color: p.ink3)),
    ];
  }
}

const _seriesColors = [C.blue, C.orange];

class _Picker extends StatelessWidget {
  final Color color;
  final (String, String) value;
  final List<(String, String)> options;
  final String Function((String, String)) label;
  final ValueChanged<(String, String)> onChanged;
  const _Picker(
      {required this.color,
      required this.value,
      required this.options,
      required this.label,
      required this.onChanged});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Row(children: [
      Container(
          width: 12,
          height: 12,
          decoration: BoxDecoration(color: p.on(color), shape: BoxShape.circle)),
      const SizedBox(width: S.x3),
      Expanded(
        child: DropdownButton<(String, String)>(
          isExpanded: true,
          value: value,
          underline: const SizedBox.shrink(),
          style: F.body.copyWith(color: p.ink),
          items: [
            for (final m in options)
              DropdownMenuItem(value: m, child: Text(label(m))),
          ],
          onChanged: (m) {
            if (m != null) onChanged(m);
          },
        ),
      ),
    ]);
  }
}
