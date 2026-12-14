import 'dart:async';
import 'package:intl/intl.dart' show NumberFormat;
import '../../data/day_label.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../../data/export_retention.dart';
import '../ui2.dart';
import '../skeleton/skeleton.dart' show SkeletonBar;
import '../../l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../data/db.dart';
import '../../notify/battery_usage.dart';
import '../../state/app_state.dart';
import '../../support/issue_report.dart';

/// The query identity includes both the physical band and the selected interval.
typedef BatteryUsageQuery = ({String? band, int from, int to});
typedef BatteryUsageRead =
    Future<List<Map<String, dynamic>>> Function(BatteryUsageQuery);

Future<List<Map<String, dynamic>>> readBatteryUsage(BatteryUsageQuery query) =>
    LocalDb.recentBandBatterySamples(
      physicalBandId: query.band,
      unattributedOnly: query.band == null,
      fromTs: query.from,
      toTs: query.to,
      limit: 20000,
    );

class BatteryUsageScreen extends StatefulWidget {
  final String? physicalBandId;
  final String? generation;
  final BatteryUsageRead read;
  const BatteryUsageScreen({
    super.key,
    required this.physicalBandId,
    this.generation,
    this.read = readBatteryUsage,
  });
  @override
  State<BatteryUsageScreen> createState() => _BatteryUsageScreenState();
}

class _BatteryUsageScreenState extends State<BatteryUsageScreen> {
  int _days = 14;
  bool _unattributed = false;
  int _request = 0;
  Timer? _freshnessRefresh;
  bool _loading = true;
  Object? _error;
  List<Map<String, dynamic>> _rows = [];
  late BatteryUsageQuery _query;
  String? get _selectedBand =>
      batteryEvidenceAt(
            serial: widget.physicalBandId,
            connectionSerial: widget.physicalBandId,
            firmware: null,
            firmwareObservedAt: null,
            sampleTs: 0,
          )['physical_band_id']
          as String?;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(BatteryUsageScreen old) {
    super.didUpdateWidget(old);
    if (old.physicalBandId != widget.physicalBandId) _load();
  }

  @override
  void dispose() {
    _freshnessRefresh?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    _freshnessRefresh?.cancel();
    final request = ++_request;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final query = (
      band: _unattributed ? null : _selectedBand,
      from: now - _days * 86400,
      to: now,
    );
    final retainStructure =
        request > 1 &&
        _query.band == query.band &&
        _query.to - _query.from == query.to - query.from;
    setState(() {
      _loading = true;
      _error = null;
      if (!retainStructure) {
        _rows = [];
      }
      _query = query;
    });
    try {
      final rows = await widget.read(query);
      if (mounted && request == _request) {
        setState(() {
          _rows = rows;
          _loading = false;
        });
        if (rows.isNotEmpty) {
          final expiresIn =
              (rows.first['ts'] as int) +
              batteryUsageFreshness.inSeconds -
              DateTime.now().millisecondsSinceEpoch ~/ 1000 +
              1;
          if (expiresIn > 0) {
            _freshnessRefresh = Timer(Duration(seconds: expiresIn), _load);
          }
        }
      }
    } catch (error) {
      if (mounted && request == _request) {
        setState(() {
          _error = error;
          _loading = false;
        });
      }
    }
  }

  Widget _comparisonText(String text, {TextStyle? style}) => Stack(
    children: [
      Visibility(
        visible: !_loading,
        maintainState: true,
        maintainAnimation: true,
        maintainSize: true,
        child: _BatteryText(text, style: style),
      ),
      if (_loading)
        const Positioned.fill(
          child: Align(
            alignment: Alignment.centerLeft,
            child: FractionallySizedBox(widthFactor: 0.8, child: SkeletonBar()),
          ),
        ),
    ],
  );

  Widget _card(String title, List<Widget> children) => Padding(
    padding: const EdgeInsets.only(bottom: S.x4),
    child: Surface(
      pad: const EdgeInsets.all(S.x5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _BatteryText(title, style: F.head.copyWith(color: P.of(context).ink)),
          const SizedBox(height: 12),
          ...children,
        ],
      ),
    ),
  );
  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final rows = _loading || _error != null ? <Map<String, dynamic>>[] : _rows;
    final forecast = forecastBatteryUsage(
      rows: rows,
      physicalBandId: _query.band ?? '',
      now: now,
    );
    final latest = rows.isEmpty ? null : rows.first;
    final pct = (latest?['battery_pct'] as num?)?.toDouble();
    final ts = latest?['ts'] as int?;
    final fresh =
        ts != null &&
        now.millisecondsSinceEpoch ~/ 1000 - ts <=
            batteryUsageFreshness.inSeconds;
    final comparisons = firmwareBatteryUsage(
      rows: _error == null ? _rows : [],
      physicalBandId: _query.band ?? '',
    );
    return _BatteryPage(
      title: widget.generation == 'gen5'
          ? 'WHOOP 5.0'
          : widget.generation == 'gen4'
          ? 'WHOOP 4.0'
          : 'Band battery',
      trailing: Pressable(
        onTap: _load,
        semanticLabel: _bt(context, 'Refresh'),
        child: Icon(LucideIcons.refreshCw, color: P.of(context).ink),
      ),
      child: ListView(
        padding: const EdgeInsets.all(S.x4),
        children: [
          _BatteryText(
            _query.band == null ? 'Unattributed history' : 'Band battery',
            style: F.t1.copyWith(color: P.of(context).ink),
          ),
          const _BatteryText(
            'Your charge history and how usage changes over time.',
          ),
          const SizedBox(height: 8),
          if (_loading)
            Semantics(
              label: _bt(context, 'Loading battery history'),
              child: Container(
                height: S.x4,
                decoration: BoxDecoration(
                  color: P.of(context).track,
                  borderRadius: R.rMd,
                ),
              ),
            ),
          if (_error != null)
            _card('Could not load battery history', [
              const _BatteryText('Your saved observations are unchanged.'),
              BigButton(_bt(context, 'Retry'), soft: true, onTap: _load),
            ]),
          _card('Current charge', [
            Row(
              children: [
                Expanded(
                  child: _BatteryText(
                    pct == null ? '—' : '${pct.round()}%',
                    style: F.display.copyWith(
                      fontSize: 54,
                      height: 1.15,
                      color: P.of(context).ink,
                    ),
                  ),
                ),
                Icon(
                  LucideIcons.batteryMedium,
                  size: 64,
                  color: pct == null
                      ? P.of(context).ink3
                      : P.of(context).on(C.green),
                ),
              ],
            ),
            _BatteryText(
              _loading
                  ? 'Loading battery history'
                  : ts == null || ts > now.millisecondsSinceEpoch ~/ 1000
                  ? 'No recent reading'
                  : '${fresh ? 'Updated' : 'Last seen'} ${now.difference(DateTime.fromMillisecondsSinceEpoch(ts * 1000)).inMinutes} min ago',
            ),
            if (latest?['charging'] == 1) const _BatteryText('Charging'),
            _BatteryText(
              forecast.predictedEmptyAt == null
                  ? forecast.note == 'stale_reading'
                        ? 'Reconnect to update the estimate'
                        : 'Waiting for a continuous discharge history'
                  : forecast.predictedEmptyAt!.difference(now).inHours < 1
                  ? (AppLocalizations.of(context) ??
                            lookupAppLocalizations(const Locale('en')))
                        .devicesBatteryUnderAnHourLeft
                  : 'About ${forecast.predictedEmptyAt!.difference(now).inHours} hours left at this rate',
            ),
            const SizedBox(height: 12),
            _BatteryText(
              forecast.drainPctPerHour == null
                  ? 'Daily drain: —'
                  : 'Daily drain: ${(forecast.drainPctPerHour! * 24).toStringAsFixed(1)} points',
            ),
            _BatteryText(
              forecast.isUsable
                  ? 'Over ${forecast.spanUsed.inHours} observed hours · ${forecast.samplesUsed} readings'
                  : '—',
            ),
            const _BatteryText('Since last charge: —'),
            const SizedBox(height: S.x4),
            _BatteryText(
              'Battery history',
              style: F.head.copyWith(color: P.of(context).ink),
            ),
            if (_loading)
              Container(
                height: 140,
                decoration: BoxDecoration(
                  color: P.of(context).track,
                  borderRadius: R.rMd,
                ),
              )
            else if (rows.isEmpty)
              const _BatteryText(
                'Keep using your band. Battery readings appear here when observed.',
              )
            else
              SizedBox(
                height: 140,
                child: Semantics(
                  image: true,
                  label: _bt(context, 'Battery history'),
                  child: CustomPaint(
                    painter: _BatteryHistory(
                      rows,
                      P.of(context).ink3,
                      P.of(context).line,
                      P.of(context).on(C.green),
                    ),
                  ),
                ),
              ),
            const _BatteryText(
              'Gaps and unknown state do not count as continuous discharge coverage.',
            ),
          ]),
          _card('Compared with earlier firmware', [
            for (final window in comparisons)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _comparisonText(
                    window.firmware,
                    style: F.head.copyWith(color: P.of(context).ink),
                  ),
                  _comparisonText(
                    'Daily drain: ${(window.forecast.drainPctPerHour! * 24).toStringAsFixed(1)} points',
                  ),
                  _comparisonText(
                    'Over ${window.forecast.spanUsed.inHours} observed hours · ${window.forecast.samplesUsed} readings',
                  ),
                  const SizedBox(height: S.x3),
                ],
              ),
            if (comparisons.isEmpty)
              _BatteryText(
                rows.any(
                      (r) =>
                          r['firmware_version'] == null ||
                          r['firmware_observed_at'] == null ||
                          (r['ts'] as int) < (r['firmware_observed_at'] as int),
                    )
                    ? 'Firmware was not recorded reliably for some observations. Battery history remains available.'
                    : 'Waiting for a continuous discharge history',
              ),
            const _BatteryText(
              'Observed association does not establish that firmware caused a change.',
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const _BatteryText('How this comparison works'),
              children: const [
                _BatteryText(
                  'Gaps and unknown state do not count as continuous discharge coverage.',
                ),
              ],
            ),
          ]),
          _card('Device activity', [
            for (final row in rows.where((r) => r['charging'] == 1).take(5))
              _BatteryText(
                '${_bt(context, 'Charging')} · ${dayLabelOf(DateTime.fromMillisecondsSinceEpoch((row['ts'] as int) * 1000))}',
              ),
            for (final period in {
              for (final row in rows)
                if (row['firmware_version'] != null &&
                    row['firmware_observed_at'] == row['ts'])
                  (row['firmware_version'], row['ts'] as int),
            }.take(5))
              _BatteryText(
                '${AppLocalizations.of(context)?.deviceFirmwareLabel ?? lookupAppLocalizations(const Locale('en')).deviceFirmwareLabel} · ${period.$1} · ${dayLabelOf(DateTime.fromMillisecondsSinceEpoch(period.$2 * 1000))}',
              ),
            const _BatteryText(
              'Recent diagnostic logs have bounded coverage. Complete command history is unavailable; energy consumed per command is not measured.',
            ),
          ]),
          _card('Battery condition', [
            const _BatteryText('Capacity health: unavailable'),
            const _BatteryText('Charges logged: unavailable'),
            const _BatteryText(
              'These observations are not full charge cycles. Charging voltage does not measure battery capacity or remaining lifespan.',
            ),
          ]),
          _BatteryText(_query.band ?? 'Unattributed history'),
          if (_selectedBand != null)
            Wrap(
              spacing: S.x2,
              children: [
                Pressable(
                  onTap: () {
                    _unattributed = false;
                    _load();
                  },
                  child: Pill(
                    _bt(context, 'This band'),
                    _unattributed ? C.n500 : C.green,
                  ),
                ),
                Pressable(
                  onTap: () {
                    _unattributed = true;
                    _load();
                  },
                  child: Pill(
                    _bt(context, 'Unattributed history'),
                    _unattributed ? C.green : C.n500,
                  ),
                ),
              ],
            ),
          DropdownButton<int>(
            value: _days,
            isExpanded: true,
            items: [7, 14, 30]
                .map(
                  (d) => DropdownMenuItem(
                    value: d,
                    child: _BatteryText('Last $d days'),
                  ),
                )
                .toList(),
            onChanged: (d) {
              if (d != null) {
                _days = d;
                _load();
              }
            },
          ),
          BigButton(
            _bt(context, 'Report shorter battery life'),
            onTap: _loading || _error != null
                ? null
                : () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => BatteryReportScreen(
                        query: _query,
                        generation: widget.generation,
                        rows: List.unmodifiable(rows),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _BatteryHistory extends CustomPainter {
  final List<Map<String, dynamic>> rows;
  final Color ink, grid, line;
  _BatteryHistory(this.rows, this.ink, this.grid, this.line);
  @override
  void paint(Canvas canvas, Size size) {
    final points = rows
        .where((r) => r['battery_pct'] is num)
        .toList()
        .reversed
        .toList();
    if (points.isEmpty) {
      return;
    }
    final plot = Rect.fromLTRB(28, 8, size.width - 4, size.height - 24);
    void label(String text, Offset at) {
      final painter = TextPainter(
        text: TextSpan(
          text: text,
          style: F.cap.copyWith(color: ink, fontSize: 10),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      painter.paint(canvas, at);
    }

    for (final pct in [100, 50, 0]) {
      final y = plot.bottom - pct / 100 * plot.height;
      canvas.drawLine(
        Offset(plot.left, y),
        Offset(plot.right, y),
        Paint()..color = grid,
      );
      label('$pct', Offset(0, y - 6));
    }
    final start = points.first['ts'] as int;
    final end = points.last['ts'] as int;
    final span = end - start;
    label(
      dayLabelOf(DateTime.fromMillisecondsSinceEpoch(start * 1000)),
      Offset(plot.left, size.height - 16),
    );
    label(
      dayLabelOf(DateTime.fromMillisecondsSinceEpoch(end * 1000)),
      Offset(size.width - 66, size.height - 16),
    );
    final paint = Paint()
      ..color = line
      ..strokeWidth = 2;
    Offset? prior;
    int? priorTs;
    for (final p in points) {
      final ts = p['ts'] as int;
      final point = Offset(
        plot.left + (span == 0 ? 0 : (ts - start) / span * plot.width),
        plot.bottom - (p['battery_pct'] as num) / 100 * plot.height,
      );
      if (prior != null && ts - priorTs! <= batteryUsageMaxGap.inSeconds) {
        canvas.drawLine(prior, point, paint);
      }
      canvas.drawCircle(point, 2, paint);
      prior = point;
      priorTs = ts;
    }
  }

  @override
  bool shouldRepaint(_BatteryHistory old) =>
      old.rows != rows ||
      old.ink != ink ||
      old.grid != grid ||
      old.line != line;
}

class BatteryReportScreen extends StatefulWidget {
  final BatteryUsageQuery query;
  final String? generation;
  final List<Map<String, dynamic>> rows;
  const BatteryReportScreen({
    super.key,
    required this.query,
    required this.rows,
    this.generation,
  });
  @override
  State<BatteryReportScreen> createState() => _BatteryReportScreenState();
}

class _BatteryReportScreenState extends State<BatteryReportScreen> {
  String _symptom = 'Shorter time between charges';
  String _started = 'Not sure';
  bool _logs = false, _busy = false;
  String? _status;
  final _before = TextEditingController(), _after = TextEditingController();
  final _acquired = TextEditingController(), _notes = TextEditingController();
  @override
  void dispose() {
    for (final c in [_before, _after, _acquired, _notes]) {
      c.dispose();
    }
    super.dispose();
  }

  Map<String, Object?> _evidence(String version) => {
    'type': 'battery_life',
    'schema_version': 1,
    'physical_band_id': widget.query.band,
    'generation': widget.generation,
    'from_ts': widget.query.from,
    'to_ts': widget.query.to,
    'generated_at': DateTime.now().toUtc().toIso8601String(),
    'app_version': version,
    'observations': widget.rows,
    'firmware_periods': [
      for (final period in {
        for (final row in widget.rows)
          if (row['firmware_version'] != null &&
              row['firmware_observed_at'] != null &&
              row['timestamp_domain'] != null)
            (
              row['firmware_version'],
              row['firmware_observed_at'],
              row['timestamp_domain'],
            ),
      })
        {
          'version': period.$1,
          'known_since': period.$2,
          'timestamp_domain': period.$3,
        },
    ],
    'wearer_answers': {
      'symptom': _symptom,
      'started': _started,
      'runtime_before': _before.text,
      'runtime_now': _after.text,
      'acquired_month': _acquired.text,
      'notes': _notes.text,
    },
    'complete_command_history': false,
    'activity_coverage': _logs ? 'recent retained log only' : 'not included',
  };
  ReportDraft _draft(String version) => ReportDraft(
    category: ReportCategory.other,
    title: _bt(context, 'Report battery life'),
    description: _notes.text,
    batteryEvidence: _evidence(version),
    includeActivityLogs: _logs,
  );
  Future<void> _prepare() async {
    if (_busy) {
      return;
    }
    final app = context.read<AppState>();
    final subject = _bt(context, 'OpenStrap battery report');
    final box = context.findRenderObject() as RenderBox?;
    final origin = box == null
        ? null
        : box.localToGlobal(Offset.zero) & box.size;
    // Capture reviewed choices before the first await.
    final draft = _draft('unknown');
    setState(() {
      _busy = true;
      _status = 'Preparing report…';
    });
    try {
      final info = await PackageInfo.fromPlatform();
      final captured = ReportDraft(
        category: ReportCategory.other,
        title: draft.title,
        description: draft.description,
        includeActivityLogs: draft.includeActivityLogs,
        batteryEvidence: {
          ...draft.batteryEvidence!,
          'app_version': '${info.version}+${info.buildNumber}',
        },
      );
      final report = await collectReport(app, captured);
      await pruneSharedReports(report.zip.parent, current: report.zip);
      if (!mounted) {
        await report.zip.delete();
        return;
      }
      final result = await Share.shareXFiles(
        [XFile(report.zip.path)],
        subject: subject,
        sharePositionOrigin: origin,
      );
      if (mounted) {
        setState(
          () => _status = result.status == ShareResultStatus.dismissed
              ? 'Sharing cancelled. Your report has not been sent.'
              : result.status == ShareResultStatus.success
              ? 'Report shared.'
              : 'Report prepared. Sharing outcome is unavailable.',
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _status =
              'Could not prepare or share the report. Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => _BatteryPage(
    title: 'Report battery life',
    child: ListView(
      padding: const EdgeInsets.all(S.x4),
      children: [
        const _BatteryText(
          'Share a focused report to help investigate unexpected drain.',
        ),
        const SizedBox(height: 16),
        Surface(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const _BatteryText('What have you noticed?'),
              DropdownButtonFormField<String>(
                initialValue: _symptom,
                isExpanded: true,
                isDense: false,
                itemHeight: null,
                decoration: InputDecoration(
                  labelText: _bt(context, 'Battery problem'),
                ),
                items:
                    [
                          'Shorter time between charges',
                          'Sudden drop in charge',
                          'Band shuts down before 0%',
                          'Charging problem',
                        ]
                        .map(
                          (s) => DropdownMenuItem(
                            value: s,
                            child: _BatteryText(s),
                          ),
                        )
                        .toList(),
                onChanged: _busy ? null : (s) => setState(() => _symptom = s!),
              ),
              DropdownButtonFormField<String>(
                initialValue: _started,
                isExpanded: true,
                isDense: false,
                itemHeight: null,
                decoration: InputDecoration(
                  labelText: _bt(context, 'When did it start?'),
                ),
                items:
                    [
                          'After a firmware update',
                          'In the last week',
                          'Gradually over time',
                          'Not sure',
                        ]
                        .map(
                          (s) => DropdownMenuItem(
                            value: s,
                            child: _BatteryText(s),
                          ),
                        )
                        .toList(),
                onChanged: _busy ? null : (s) => setState(() => _started = s!),
              ),
              for (final field in [
                (_before, 'Used to last'),
                (_after, 'Lasts now'),
                (_acquired, 'When did you get this band? (optional)'),
                (_notes, 'Anything else? (optional)'),
              ])
                Padding(
                  padding: const EdgeInsets.only(bottom: S.x4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ExcludeSemantics(
                        child: _BatteryText(
                          field.$2,
                          style: F.cap.copyWith(color: P.of(context).ink2),
                        ),
                      ),
                      const SizedBox(height: S.x2),
                      Semantics(
                        label: _bt(context, field.$2),
                        child: TextField(
                          controller: field.$1,
                          enabled: !_busy,
                          style: F.body.copyWith(color: P.of(context).ink),
                          minLines: field.$1 == _notes ? 3 : 1,
                          maxLines: field.$1 == _notes ? 4 : 1,
                          keyboardType: field.$1 == _acquired
                              ? TextInputType.datetime
                              : TextInputType.text,
                          decoration: InputDecoration(
                            isDense: true,
                            filled: true,
                            fillColor: P.of(context).card2,
                            border: OutlineInputBorder(
                              borderRadius: R.rMd,
                              borderSide: BorderSide(color: P.of(context).line),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              const _BatteryText(
                'Leave blank if unknown. A used band may be older than your acquisition date.',
              ),
            ],
          ),
        ),
        const SizedBox(height: S.x4),
        Surface(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const _BatteryText('Review what you share'),
              _BatteryText(
                '${_bt(context, 'This band')}: ${widget.query.band ?? _bt(context, 'Unattributed history')}',
              ),
              const ListTile(
                leading: Icon(LucideIcons.check),
                title: _BatteryText('Battery and device summary'),
                subtitle: _BatteryText(
                  'Battery readings, known firmware periods, app version and your answers.',
                ),
              ),
              CheckboxListTile(
                value: _logs,
                onChanged: _busy ? null : (v) => setState(() => _logs = v!),
                title: const _BatteryText('Include recent device activity'),
                subtitle: const _BatteryText(
                  'Application activity logs may contain health details (such as sleep duration) and device identifiers. Only recent retained history is included.',
                ),
              ),
              ExpansionTile(
                title: const _BatteryText('Preview report contents'),
                children: [
                  for (final path in _draft('unknown').inventory)
                    ListTile(
                      title: _BatteryText(
                        describeReportFile(
                          AppLocalizations.of(context) ??
                              lookupAppLocalizations(const Locale('en')),
                          path,
                        ),
                      ),
                    ),
                  ListTile(
                    title: _BatteryText(
                      _logs
                          ? 'Application activity logs may contain health details (such as sleep duration) and device identifiers. Only recent retained history is included.'
                          : 'Heart rate and sleep data: not included',
                    ),
                  ),
                ],
              ),
              const _BatteryText(
                'No report is shared until you review it and choose a destination.',
              ),
              if (_status != null)
                Semantics(liveRegion: true, child: _BatteryText(_status!)),
              BigButton(
                _bt(context, _busy ? 'Preparing report…' : 'Prepare report'),
                onTap: _busy ? null : _prepare,
              ),
            ],
          ),
        ),
        const SizedBox(height: S.x4),
        BigButton(
          _bt(context, 'Back to battery usage'),
          soft: true,
          onTap: _busy ? null : () => Navigator.of(context).pop(),
        ),
      ],
    ),
  );
}

class _BatteryPage extends StatelessWidget {
  final String title;
  final Widget child;
  final Widget? trailing;
  const _BatteryPage({required this.title, required this.child, this.trailing});
  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: P.of(context).bg,
    body: SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(_bt(context, title), trailing: trailing),
          ),
          Expanded(
            child: DefaultTextStyle(
              style: F.body.copyWith(color: P.of(context).ink2),
              child: child,
            ),
          ),
        ],
      ),
    ),
  );
}

class _BatteryText extends StatelessWidget {
  final String data;
  final TextStyle? style;
  const _BatteryText(this.data, {this.style});
  @override
  Widget build(BuildContext context) => Text(_bt(context, data), style: style);
}

String _bt(BuildContext context, String text) {
  final l =
      AppLocalizations.of(context) ??
      lookupAppLocalizations(const Locale('en'));
  {
    final m = RegExp(r'^Last (\d+) days$').firstMatch(text);
    if (m != null) {
      return l.batteryUsageRange(m[1]!);
    }
  }
  {
    final m = RegExp(r'^(Updated|Last seen) (\d+) min ago$').firstMatch(text);
    if (m != null) {
      return l.batteryUsageSeen(_bt(context, m[1]!), m[2]!);
    }
  }
  {
    final m = RegExp(r'^About (\d+) hours left at this rate$').firstMatch(text);
    if (m != null) {
      return l.batteryUsageRemaining(m[1]!);
    }
  }
  {
    final m = RegExp(r'^Daily drain: (.+) points$').firstMatch(text);
    if (m != null) {
      return l.batteryUsageDaily(
        NumberFormat('0.0', l.localeName).format(double.parse(m[1]!)),
      );
    }
  }
  {
    final m = RegExp(
      r'^Over (\d+) observed hours · (\d+) readings$',
    ).firstMatch(text);
    if (m != null) {
      return l.batteryUsageCoverage(m[1]!, m[2]!);
    }
  }
  return switch (text) {
    "Your charge history and how usage changes over time." =>
      l.batteryUsageIntroduction,
    "How this comparison works" => l.batteryUsageComparisonHelp,
    "Band battery" => l.batteryUsageBandBattery,
    "Unattributed history" => l.batteryUsageUnattributedHistory,
    "Loading battery history" => l.batteryUsageLoadingBatteryHistory,
    "Could not load battery history" =>
      l.batteryUsageCouldNotLoadBatteryHistory,
    "Your saved observations are unchanged." =>
      l.batteryUsageYourSavedObservationsAreUnchanged,
    "Current charge" => l.batteryUsageCurrentCharge,
    "No recent reading" => l.batteryUsageNoRecentReading,
    "Reconnect to update the estimate" =>
      l.batteryUsageReconnectToUpdateTheEstimate,
    "Waiting for a continuous discharge history" =>
      l.batteryUsageWaitingForAContinuousDischargeHistory,
    "Daily drain: —" => l.batteryUsageDailyDrain,
    "Since last charge: —" => l.batteryUsageSinceLastCharge,
    "Battery history" => l.batteryUsageBatteryHistory,
    "Keep using your band. Battery readings appear here when observed." =>
      l.batteryUsageKeepUsingYourBandBatteryReadingsAppear,
    "Gaps and unknown state do not count as continuous discharge coverage." =>
      l.batteryUsageGapsAndUnknownStateDoNotCount,
    "Compared with earlier firmware" => l.batteryUsageFirmwareAndUsage,
    "Firmware was not recorded reliably for some observations. Battery history remains available." =>
      l.batteryUsageFirmwareWasNotRecordedReliablyForSome,
    "Observed association does not establish that firmware caused a change." =>
      l.batteryUsageObservedAssociationDoesNotEstablishThatFirmware,
    "Device activity" => l.batteryUsageDeviceActivity,
    "These observations are not full charge cycles. Charging voltage does not measure battery capacity or remaining lifespan." =>
      l.batteryUsageTheseObservationsAreNotFullChargeCycles,
    "Recent diagnostic logs have bounded coverage. Complete command history is unavailable; energy consumed per command is not measured." =>
      l.batteryUsageRecentDiagnosticLogsHaveBoundedCoverageComplete,
    "Report shorter battery life" => l.batteryUsageReportShorterBatteryLife,
    "Shorter time between charges" => l.batteryUsageShorterTimeBetweenCharges,
    "Not sure" => l.batteryUsageNotSure,
    "Preparing report…" => l.batteryUsagePreparingReport,
    "OpenStrap battery report" => l.batteryUsageOpenstrapBatteryReport,
    "Sharing cancelled. Your report has not been sent." =>
      l.batteryUsageSharingCancelledYourReportHasNotBeen,
    "Report shared." => l.batteryUsageReportShared,
    "Could not prepare or share the report. Please try again." =>
      l.batteryUsageCouldNotPrepareOrShareTheReport,
    "Report battery life" => l.batteryUsageReportBatteryLife,
    "Share a focused report to help investigate unexpected drain." =>
      l.batteryUsageShareAFocusedReportToHelpInvestigate,
    "What have you noticed?" => l.batteryUsageWhatHaveYouNoticed,
    "Battery problem" => l.batteryUsageBatteryProblem,
    "Sudden drop in charge" => l.batteryUsageSuddenDropInCharge,
    "Band shuts down before 0%" => l.batteryUsageBandShutsDownBefore,
    "Charging problem" => l.batteryUsageChargingProblem,
    "When did it start?" => l.batteryUsageWhenDidItStart,
    "After a firmware update" => l.batteryUsageAfterAFirmwareUpdate,
    "In the last week" => l.batteryUsageInTheLastWeek,
    "Gradually over time" => l.batteryUsageGraduallyOverTime,
    "Used to last" => l.batteryUsageUsedToLast,
    "Lasts now" => l.batteryUsageLastsNow,
    "When did you get this band? (optional)" =>
      l.batteryUsageWhenDidYouGetThisBandOptional,
    "Anything else? (optional)" => l.batteryUsageAnythingElseOptional,
    "Leave blank if unknown. A used band may be older than your acquisition date." =>
      l.batteryUsageLeaveBlankIfUnknownAUsedBand,
    "Review what you share" => l.batteryUsageReviewWhatYouShare,
    "Battery and device summary" => l.batteryUsageBatteryAndDeviceSummary,
    "Battery readings, known firmware periods, app version and your answers." =>
      l.batteryUsageBatteryReadingsKnownFirmwarePeriodsAppVersion,
    "Include recent device activity" =>
      l.batteryUsageIncludeRecentDeviceActivity,
    "Application activity logs may contain health details (such as sleep duration) and device identifiers. Only recent retained history is included." =>
      l.batteryUsageRecentRetainedLogsMayContainIdentifiersCoverage,
    "Preview report contents" => l.batteryUsagePreviewReportContents,
    "Heart rate and sleep data: not included" =>
      l.batteryUsageHeartRateAndSleepDataNotIncluded,
    "No report is shared until you review it and choose a destination." =>
      l.batteryUsageNoReportIsSharedUntilYouReview,
    "Prepare report" => l.batteryUsagePrepareReport,
    "Back to battery usage" => l.batteryUsageBackToBatteryUsage,
    "Retry" => l.batteryUsageRetry,
    "Charging" => l.supplementCharging5f99fe,
    "Refresh" => l.voiceCuesRefresh,
    "This band" => l.batteryUsageThisBand,
    "Updated" => l.batteryUsageUpdated,
    "Last seen" => l.batteryUsageLastSeen,
    "Report prepared. Sharing outcome is unavailable." =>
      l.batteryUsageReportPreparedSharingOutcomeIsUnavailable,
    "Battery condition" => l.batteryUsageCondition,
    "Capacity health: unavailable" => l.batteryUsageCapacityUnavailable,
    "Charges logged: unavailable" => l.batteryUsageChargesUnavailable,
    _ => text,
  };
}
