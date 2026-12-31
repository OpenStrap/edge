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
import '../../state/vitals_only.dart';
import '../onboarding/profile_setup.dart' show formatDay;
import '../ui2.dart';
import 'detail_load.dart';
import 'custom_chart_math.dart';
import 'home_screen.dart' show go, metricValue, unitBeside;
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

/// Where the screen reads stored history from. The default reads
/// `metric_series` through [LocalDb]; a test injects its own.
abstract class CustomChartSource {
  /// Stored-value count per metric_series key.
  Future<Map<String, int>> counts(List<String> keys);

  /// date -> value for [key] from local day [from] on. Imported days count
  /// too, the same rule [counts] uses, so a listed metric is never empty
  /// because of a different filter.
  Future<Map<String, double>> series(String key, String from);
}

class _DbSource implements CustomChartSource {
  const _DbSource();
  @override
  Future<Map<String, int>> counts(List<String> keys) =>
      LocalDb.metricSeriesCounts(keys);
  @override
  Future<Map<String, double>> series(String key, String from) async => {
        for (final r in await LocalDb.metricSeries(key, from: from))
          r['date'] as String: (r['value'] as num).toDouble(),
      };
}

class CustomChartScreen extends StatefulWidget {
  final CustomChartSource source;
  const CustomChartScreen({super.key, this.source = const _DbSource()});

  @override
  State<CustomChartScreen> createState() => _CustomChartScreenState();
}

class _Loaded {
  final List<String> days; // oldest first, local calendar days
  final List<List<double?>> raw; // per slot, dense
  _Loaded(this.days, this.raw);
}

class _CustomChartScreenState extends State<CustomChartScreen> {
  final _metricsWithHistory = DetailLoad<List<(String, String)>>('chart_metrics');
  final _chart = DetailLoad<_Loaded>('custom_chart');
  late final _model = DetailSections([_metricsWithHistory, _chart]);
  final _pick = <(String, String)?>[null, null];
  int _range = 30;

  @override
  void initState() {
    super.initState();
    VitalsOnlyMode.instance.addListener(_onVitals);
    _loadMetrics(LoadCause.initial);
  }

  @override
  void dispose() {
    VitalsOnlyMode.instance.removeListener(_onVitals);
    _model.dispose();
    super.dispose();
  }

  bool _hidden((String, String) m) =>
      VitalsOnlyMode.instance.hides(m.$1) ||
      VitalsOnlyMode.instance.hides(m.$2);

  List<(String, String)> get _options =>
      [for (final m in _metricsWithHistory.last ?? const <(String, String)>[]) if (!_hidden(m)) m];

  /// Drops a pick that is no longer offered and fills empty slots with
  /// distinct metrics. Returns whether a pick changed.
  bool _reconcile() {
    final opts = _options;
    final before = List.of(_pick);
    for (var s = 0; s < 2; s++) {
      if (_pick[s] != null && !opts.contains(_pick[s])) _pick[s] = null;
    }
    if (opts.length < 2) {
      _pick[0] = _pick[1] = null;
    } else {
      for (var s = 0; s < 2; s++) {
        _pick[s] ??= opts.firstWhere((m) => m != _pick[1 - s]);
      }
    }
    return _pick[0] != before[0] || _pick[1] != before[1];
  }

  void _onVitals() {
    if (!mounted) return;
    if (_metricsWithHistory.last != null && _reconcile()) {
      _loadChart(LoadCause.filter);
    } else {
      setState(() {});
    }
  }

  Future<void> _loadMetrics(LoadCause cause) async {
    final about = About.undated(_metricsWithHistory.key);
    final outcome = await _metricsWithHistory.refresh(about, cause, () async {
      final counts = await widget.source.counts([for (final m in _metrics) m.$2]);
      return [for (final m in _metrics) if ((counts[m.$2] ?? 0) > 0) m];
    }, (_) => about);
    if (outcome is RefreshLoaded && mounted && _reconcile()) _loadChart(cause);
  }

  void _loadChart(LoadCause cause) {
    final a = _pick[0], b = _pick[1];
    if (a == null || b == null) {
      setState(() {});
      return;
    }
    final n = DateTime.now();
    final days = [
      for (var i = _range - 1; i >= 0; i--)
        dayLabelOf(DateTime(n.year, n.month, n.day - i)),
    ];
    final about = About.day(_chart.key, days.last, [_range, a, b]);
    final source = widget.source;
    _chart.refresh(about, cause, () async {
      final raw = <List<double?>>[];
      for (final m in [a, b]) {
        raw.add(denseByDay(await source.series(m.$2, days.first), days));
      }
      return _Loaded(days, raw);
    }, (_) => about);
  }

  String _title(BuildContext c, (String, String) m) =>
      uiText(c, specOf(m.$1).title);

  @override
  Widget build(BuildContext c) => ShownScope(source: _model, builder: _build);

  Widget _build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final title = l?.customChartTitle ?? 'Compare two metrics';
    final have = Shown.data<List<(String, String)>>(c, _metricsWithHistory.key);
    if (Shown.failed(c, _metricsWithHistory.key) || Shown.failed(c, _chart.key) && _pick[0] != null) {
      return detailScaffold(c, title, [
        const SizedBox(height: S.x4),
        StatusCard(l?.wellnessLoadFailedTitle ?? 'This could not be read',
            l?.wellnessLoadFailedBody ?? 'Nothing was deleted.',
            fix: l?.reportSaveRetry ?? 'Try again',
            onFix: () => have == null
                ? _loadMetrics(LoadCause.retry)
                : _loadChart(LoadCause.retry),
            icon: LucideIcons.databaseZap),
      ]);
    }
    if (have == null) {
      return detailScaffold(c, title, [
        detailRegion<List<(String, String)>>(c, _metricsWithHistory.key,
            value: have, shape: () => const [], body: (_) => _chartShape),
      ]);
    }
    final options = _options;
    if (options.length < 2) {
      return detailScaffold(c, title, [
        const SizedBox(height: S.x4),
        StatusCard(
            l?.customChartNeedTwo ??
                'Two metrics with stored history are needed to compare them.',
            '',
            icon: LucideIcons.chartLine),
      ]);
    }
    final d = Shown.data<_Loaded>(c, _chart.key);
    return detailScaffold(c, title, [
      const SizedBox(height: S.x4),
      ChoiceTiles<int>(
        options: [
          for (final r in const [7, 30, 90])
            (r, l?.customChartRangeDays(r) ?? '$r days'),
        ],
        selected: _range,
        onPick: (r) {
          _range = r;
          _loadChart(LoadCause.range);
        },
      ),
      const SizedBox(height: S.x3),
      for (var s = 0; s < 2; s++) ...[
        if (_pick[s] != null)
          _Picker(
            color: _seriesColors[s],
            value: _pick[s]!,
            options: [for (final m in options) if (m != _pick[1 - s]) m],
            label: (m) => _title(c, m),
            onChanged: (m) {
              _pick[s] = m;
              _loadChart(LoadCause.filter);
            },
          ),
        const SizedBox(height: S.x2),
      ],
      const SizedBox(height: S.x2),
      detailRegion<_Loaded>(c, _chart.key,
          value: d,
          shape: () => _noSeries,
          body: (d) => identical(d, _noSeries)
              ? _chartShape
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: _body(c, l, d),
                )),
    ]);
  }

  static const _chartHeight = 240.0;

  // The chart card's geometry with nothing on it. fl_chart paints its own
  // lines, which the placeholder mask does not replace, so the placeholder
  // carries no series at all rather than a made-up one.
  static const _chartShape =
      Surface(child: SizedBox(height: _chartHeight));
  static final _noSeries = _Loaded(const [], const []);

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
    // Enough days, but a median of zero or less cannot be a percent base.
    final bad = [
      for (var s = 0; s < 2; s++) if (norm[s].every((v) => v == null)) s
    ];
    if (bad.isNotEmpty) {
      return [
        for (final s in bad) ...[
          StatusCard(
              l?.customChartZeroMedian(_title(c, _pick[s]!)) ??
                  '${_title(c, _pick[s]!)} has a median of zero or less in this range, so it '
                      'cannot be drawn as a percent of its usual level.',
              '',
              icon: LucideIcons.chartLine),
          const SizedBox(height: S.x2),
        ],
      ];
    }
    final lo = [for (final r in norm) for (final v in r) ?v]
        .fold<double>(0, (m, v) => v < m ? v : m);
    final p = P.of(c);
    String real(int s, double v) {
      final spec = specOf(_pick[s]!.$1);
      final u = unitBeside(spec.unit);
      return '${metricValue(spec.unit, v, decimals: spec.decimals)}${u.isEmpty ? '' : ' $u'}';
    }

    return [
      Surface(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
        SizedBox(
          height: _chartHeight,
          child: fl.LineChart(LineChartData(
            minX: 0,
            maxX: (d.days.length - 1).toDouble(),
            minY: lo,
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
              // The two dates are a Row below: fl_chart centres a title on
              // its spot, which hangs half of each end date off the card.
              bottomTitles: const AxisTitles(),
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
                  // A day with a gap on both sides draws no line, so it gets a dot.
                  dotData: FlDotData(
                    checkToShowDot: (spot, _) {
                      final i = spot.x.round();
                      return (i == 0 || norm[s][i - 1] == null) &&
                          (i == norm[s].length - 1 || norm[s][i + 1] == null);
                    },
                  ),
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
        const SizedBox(height: S.x2),
        Row(children: [
          for (final (i, day) in [d.days.first, d.days.last].indexed)
            Expanded(
              child: Text(formatDay(DateTime.parse(day), l),
                  textAlign: i == 0 ? TextAlign.start : TextAlign.end,
                  style: F.cap.copyWith(color: p.ink3)),
            ),
        ]),
        ]),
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
          itemHeight: null,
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
