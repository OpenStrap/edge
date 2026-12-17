import 'dart:async';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show NumberFormat;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../data/day_label.dart';
import '../../data/db.dart';
import '../../data/export_retention.dart';
import '../../l10n/app_localizations.dart';
import '../../notify/battery_forecast.dart';
import '../../notify/battery_usage.dart';
import '../../state/app_state.dart';
import '../../support/issue_report.dart';
import '../skeleton/guide_plot.dart';
import '../skeleton/skeleton.dart' show SkeletonBar;
import '../ui2.dart';

/// The query identity includes both the physical band and the selected interval.
typedef BatteryUsageQuery = ({String? band, int from, int to});
typedef BatteryUsageRead =
    Future<List<Map<String, dynamic>>> Function(BatteryUsageQuery);

Future<List<Map<String, dynamic>>> readBatteryUsage(
  BatteryUsageQuery query, {
  int limit = 20000,
}) => LocalDb.recentBandBatterySamples(
  physicalBandId: query.band,
  unattributedOnly: query.band == null,
  fromTs: query.from,
  toTs: query.to,
  limit: limit,
);

AppLocalizations _l10n(BuildContext context) =>
    AppLocalizations.of(context) ?? lookupAppLocalizations(const Locale('en'));

DateTime _epoch(int sec) => DateTime.fromMillisecondsSinceEpoch(sec * 1000);
String _dayOf(int sec) => dayLabelOf(_epoch(sec));

String _dailyDrain(AppLocalizations l, double? rate) => rate == null
    ? l.batteryUsageDailyDrain
    : l.batteryUsageDaily(
        NumberFormat(
          '0.0',
          l.localeName,
        ).format(double.parse((rate * 24).toStringAsFixed(1))),
      );

String _coverage(AppLocalizations l, BatteryForecast f) =>
    l.batteryUsageCoverage('${f.spanUsed.inHours}', '${f.samplesUsed}');

Widget _placeholderBox(P p, double height) => Container(
  height: height,
  decoration: BoxDecoration(color: p.track, borderRadius: R.rMd),
);

Widget _section(
  List<Widget> children, {
  String? title,
  P? p,
  EdgeInsets pad = const EdgeInsets.all(S.x4),
}) => Padding(
  padding: const EdgeInsets.only(bottom: S.x4),
  child: Surface(
    pad: pad,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title != null) ...[
          Text(title, style: F.head.copyWith(color: p!.ink)),
          const SizedBox(height: 12),
        ],
        ...children,
      ],
    ),
  ),
);

Widget _batteryPage(
  P p,
  String title,
  List<Widget> children, {
  Widget? trailing,
}) => Scaffold(
  backgroundColor: p.bg,
  body: SafeArea(
    child: Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: S.x4),
          child: NavBar(title, trailing: trailing),
        ),
        Expanded(
          child: DefaultTextStyle(
            style: F.body.copyWith(color: p.ink2),
            child: ListView(
              padding: const EdgeInsets.all(S.x4),
              children: children,
            ),
          ),
        ),
      ],
    ),
  ),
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
  int _days = 14, _request = 0;
  bool _unattributed = false, _loading = true;
  Timer? _freshnessRefresh;
  Object? _error;
  List<Map<String, dynamic>> _rows = [];
  late BatteryUsageQuery _query;

  String? get _selectedBand => validPhysicalBandId(widget.physicalBandId);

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
      if (!mounted || request != _request) return;
      setState(() {
        _rows = rows;
        _loading = false;
      });
      final timeout = batteryFreshnessTimeout(rows, DateTime.now());
      if (timeout != null) _freshnessRefresh = Timer(timeout, _load);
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
        child: Text(text, style: style),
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

  Widget _card(P p, String title, List<Widget> children) =>
      _section(children, title: title, p: p, pad: const EdgeInsets.all(S.x5));

  @override
  Widget build(BuildContext context) {
    final l = _l10n(context);
    final p = P.of(context);
    final now = DateTime.now();
    final nowSec = now.millisecondsSinceEpoch ~/ 1000;
    final rows = _loading || _error != null ? <Map<String, dynamic>>[] : _rows;
    final band = _query.band ?? '';
    final forecast = forecastBatteryUsage(
      rows: rows.take(batteryUsageMaxSamples).toList(),
      physicalBandId: band,
      now: now,
    );
    // Without a proven physical band, unattributed rows cannot claim a current
    // charge percentage or charging state (AGENTS §3.3).
    final latest = _query.band == null || rows.isEmpty ? null : rows.first;
    final pct = (latest?['battery_pct'] as num?)?.toDouble();
    final ts = latest?['ts'] as int?;
    final fresh = ts != null && nowSec - ts <= batteryUsageFreshness.inSeconds;
    final emptyHours = forecast.predictedEmptyAt?.difference(now).inHours;
    final comparisons = firmwareBatteryUsage(
      rows: _error == null ? _rows : [],
      physicalBandId: band,
    );
    final title = switch (widget.generation) {
      'gen5' => 'WHOOP 5.0',
      'gen4' => 'WHOOP 4.0',
      _ => l.batteryUsageBandBattery,
    };
    return _batteryPage(
      p,
      title,
      trailing: Pressable(
        onTap: _load,
        semanticLabel: l.voiceCuesRefresh,
        child: Icon(LucideIcons.refreshCw, color: p.ink),
      ),
      [
        Text(
          _query.band == null
              ? l.batteryUsageUnattributedHistory
              : l.batteryUsageBandBattery,
          style: F.t1.copyWith(color: p.ink),
        ),
        Text(l.batteryUsageIntroduction),
        const SizedBox(height: 8),
        if (_loading)
          Semantics(
            label: l.batteryUsageLoadingBatteryHistory,
            child: _placeholderBox(p, S.x4),
          ),
        if (_error != null)
          _card(p, l.batteryUsageCouldNotLoadBatteryHistory, [
            Text(l.batteryUsageYourSavedObservationsAreUnchanged),
            BigButton(l.batteryUsageRetry, soft: true, onTap: _load),
          ]),
        _card(p, l.batteryUsageCurrentCharge, [
          Row(
            children: [
              Expanded(
                child: Text(
                  pct == null ? '—' : '${pct.round()}%',
                  style: F.n48.copyWith(
                    height: 1.15,
                    color: p.ink,
                  ),
                ),
              ),
              Icon(
                LucideIcons.batteryMedium,
                size: 64,
                color: pct == null ? p.ink3 : p.on(C.green),
              ),
            ],
          ),
          Text(
            _loading
                ? l.batteryUsageLoadingBatteryHistory
                : ts == null || ts > nowSec
                ? l.batteryUsageNoRecentReading
                : l.batteryUsageSeen(
                    fresh ? l.batteryUsageUpdated : l.batteryUsageLastSeen,
                    '${now.difference(_epoch(ts)).inMinutes}',
                  ),
          ),
          if (latest?['charging'] == 1) Text(l.supplementCharging5f99fe),
          Text(
            emptyHours == null
                ? forecast.note == 'stale_reading'
                      ? l.batteryUsageReconnectToUpdateTheEstimate
                      : l.batteryUsageWaitingForAContinuousDischargeHistory
                : emptyHours < 1
                ? l.devicesBatteryUnderAnHourLeft
                : l.batteryUsageRemaining('$emptyHours'),
          ),
          const SizedBox(height: 12),
          Text(_dailyDrain(l, forecast.drainPctPerHour)),
          Text(forecast.isUsable ? _coverage(l, forecast) : '—'),
          Text(l.batteryUsageSinceLastCharge),
          const SizedBox(height: S.x4),
          Text(
            l.batteryUsageBatteryHistory,
            style: F.head.copyWith(color: p.ink),
          ),
          if (_loading)
            _placeholderBox(p, 140)
          else if (rows.isEmpty)
            Text(l.batteryUsageKeepUsingYourBandBatteryReadingsAppear)
          else
            SizedBox(
              height: 140,
              child: Semantics(
                image: true,
                label: l.batteryUsageBatteryHistory,
                child: CustomPaint(
                  painter: _BatteryHistory(rows, p.ink3, p.line, p.on(C.green)),
                ),
              ),
            ),
          Text(l.batteryUsageGapsAndUnknownStateDoNotCount),
        ]),
        _card(p, l.batteryUsageFirmwareAndUsage, [
          for (final w in comparisons)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _comparisonText(
                  w.firmware,
                  style: F.head.copyWith(color: p.ink),
                ),
                _comparisonText(_dailyDrain(l, w.forecast.drainPctPerHour)),
                _comparisonText(_coverage(l, w.forecast)),
                const SizedBox(height: S.x3),
              ],
            ),
          if (comparisons.isEmpty)
            Text(
              rows.any(
                    (r) =>
                        r['firmware_version'] == null ||
                        r['firmware_observed_at'] == null ||
                        (r['ts'] as int) < (r['firmware_observed_at'] as int),
                  )
                  ? l.batteryUsageFirmwareWasNotRecordedReliablyForSome
                  : l.batteryUsageWaitingForAContinuousDischargeHistory,
            ),
          Text(l.batteryUsageObservedAssociationDoesNotEstablishThatFirmware),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: Text(l.batteryUsageComparisonHelp),
            children: [Text(l.batteryUsageGapsAndUnknownStateDoNotCount)],
          ),
        ]),
        _card(p, l.batteryUsageDeviceActivity, [
          for (final r in rows.where((r) => r['charging'] == 1).take(5))
            Text('${l.supplementCharging5f99fe} · ${_dayOf(r['ts'] as int)}'),
          for (final period in {
            for (final r in rows)
              if (r['firmware_version'] != null &&
                  r['firmware_observed_at'] == r['ts'])
                (r['firmware_version'], r['ts'] as int),
          }.take(5))
            Text(
              '${l.deviceFirmwareLabel} · ${period.$1} · ${_dayOf(period.$2)}',
            ),
          Text(l.batteryUsageRecentDiagnosticLogsHaveBoundedCoverageComplete),
        ]),
        _card(p, l.batteryUsageCondition, [
          Text(l.batteryUsageCapacityUnavailable),
          Text(l.batteryUsageChargesUnavailable),
          Text(l.batteryUsageTheseObservationsAreNotFullChargeCycles),
        ]),
        Text(_query.band ?? l.batteryUsageUnattributedHistory),
        if (_selectedBand != null)
          Wrap(
            spacing: S.x2,
            children: [
              for (final (unattributed, label) in [
                (false, l.batteryUsageThisBand),
                (true, l.batteryUsageUnattributedHistory),
              ])
                Pressable(
                  onTap: () {
                    _unattributed = unattributed;
                    _load();
                  },
                  child: Pill(
                    label,
                    _unattributed == unattributed ? C.green : C.n500,
                  ),
                ),
            ],
          ),
        DropdownButton<int>(
          value: _days,
          isExpanded: true,
          items: [
            for (final d in [7, 14, 30])
              DropdownMenuItem(
                value: d,
                child: Text(l.batteryUsageRange('$d')),
              ),
          ],
          onChanged: (d) {
            if (d != null) {
              _days = d;
              _load();
            }
          },
        ),
        BigButton(
          l.batteryUsageReportShorterBatteryLife,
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
    );
  }
}

class _BatteryHistory extends CustomPainter implements GuidePlot {
  final List<Map<String, dynamic>> rows;
  final Color ink, grid, line;
  _BatteryHistory(this.rows, this.ink, this.grid, this.line);

  @override
  Color get guideLineColor => line;

  @override
  void paint(Canvas canvas, Size size) {
    final points = [
      for (final r in rows.reversed)
        if (r['battery_pct'] is num) r,
    ];
    if (points.isEmpty) return;
    final plot = Rect.fromLTRB(28, 8, size.width - 4, size.height - 24);
    void label(String text, Offset at) {
      (TextPainter(
        text: TextSpan(
          text: text,
          style: F.over.copyWith(color: ink),
        ),
        textDirection: TextDirection.ltr,
      )..layout()).paint(canvas, at);
    }

    final gridPaint = Paint()..color = grid;
    for (final pct in [100, 50, 0]) {
      final y = plot.bottom - pct / 100 * plot.height;
      canvas.drawLine(Offset(plot.left, y), Offset(plot.right, y), gridPaint);
      label('$pct', Offset(0, y - 6));
    }
    final start = points.first['ts'] as int;
    final end = points.last['ts'] as int;
    final span = end - start;
    label(_dayOf(start), Offset(plot.left, size.height - 16));
    label(_dayOf(end), Offset(size.width - 66, size.height - 16));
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
  String Function(AppLocalizations)? _status;
  final _before = TextEditingController(), _after = TextEditingController();
  final _acquired = TextEditingController(), _notes = TextEditingController();

  @override
  void dispose() {
    for (final c in [_before, _after, _acquired, _notes]) {
      c.dispose();
    }
    super.dispose();
  }

  ReportDraft _draft(AppLocalizations l, String version) {
    final periods = {
      for (final r in widget.rows)
        if (r['firmware_version'] != null &&
            r['firmware_observed_at'] != null &&
            r['timestamp_domain'] != null)
          (
            r['firmware_version'],
            r['firmware_observed_at'],
            r['timestamp_domain'],
          ),
    };
    return ReportDraft(
      category: ReportCategory.other,
      title: l.batteryUsageReportBatteryLife,
      description: _notes.text,
      includeActivityLogs: _logs,
      batteryEvidence: {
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
          for (final (ver, since, dom) in periods)
            {'version': ver, 'known_since': since, 'timestamp_domain': dom},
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
        'activity_coverage': _logs
            ? 'recent retained log only'
            : 'not included',
      },
    );
  }

  Future<void> _prepare() async {
    if (_busy) return;
    final l = _l10n(context);
    final app = context.read<AppState>();
    final subject = l.batteryUsageOpenstrapBatteryReport;
    final box = context.findRenderObject() as RenderBox?;
    final origin = box == null
        ? null
        : box.localToGlobal(Offset.zero) & box.size;
    // Capture reviewed choices before the first await.
    final draft = _draft(l, 'unknown');
    setState(() {
      _busy = true;
      _status = (l) => l.batteryUsagePreparingReport;
    });
    try {
      final info = await PackageInfo.fromPlatform();
      draft.batteryEvidence!['app_version'] =
          '${info.version}+${info.buildNumber}';
      final report = await collectReport(app, draft);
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
          () => _status = switch (result.status) {
            ShareResultStatus.dismissed =>
              (l) => l.batteryUsageSharingCancelledYourReportHasNotBeen,
            ShareResultStatus.success => (l) => l.batteryUsageReportShared,
            ShareResultStatus.unavailable =>
              (l) => l.batteryUsageReportPreparedSharingOutcomeIsUnavailable,
          },
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _status = (l) => l.batteryUsageCouldNotPrepareOrShareTheReport,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _dropdown(
    String label,
    String value,
    Map<String, String> options,
    ValueChanged<String> onChanged,
  ) => DropdownButtonFormField<String>(
    initialValue: value,
    isExpanded: true,
    isDense: false,
    itemHeight: null,
    decoration: InputDecoration(labelText: label),
    items: [
      for (final e in options.entries)
        DropdownMenuItem(value: e.key, child: Text(e.value)),
    ],
    onChanged: _busy ? null : (s) => setState(() => onChanged(s!)),
  );

  @override
  Widget build(BuildContext context) {
    final l = _l10n(context);
    final p = P.of(context);
    final logDisclosure =
        l.batteryUsageRecentRetainedLogsMayContainIdentifiersCoverage;
    return _batteryPage(p, l.batteryUsageReportBatteryLife, [
      Text(l.batteryUsageShareAFocusedReportToHelpInvestigate),
      const SizedBox(height: 16),
      _section([
        Text(l.batteryUsageWhatHaveYouNoticed),
        _dropdown(l.batteryUsageBatteryProblem, _symptom, {
          'Shorter time between charges':
              l.batteryUsageShorterTimeBetweenCharges,
          'Sudden drop in charge': l.batteryUsageSuddenDropInCharge,
          'Band shuts down before 0%': l.batteryUsageBandShutsDownBefore,
          'Charging problem': l.batteryUsageChargingProblem,
        }, (s) => _symptom = s),
        _dropdown(l.batteryUsageWhenDidItStart, _started, {
          'After a firmware update': l.batteryUsageAfterAFirmwareUpdate,
          'In the last week': l.batteryUsageInTheLastWeek,
          'Gradually over time': l.batteryUsageGraduallyOverTime,
          'Not sure': l.batteryUsageNotSure,
        }, (s) => _started = s),
        for (final (controller, label) in [
          (_before, l.batteryUsageUsedToLast),
          (_after, l.batteryUsageLastsNow),
          (_acquired, l.batteryUsageWhenDidYouGetThisBandOptional),
          (_notes, l.batteryUsageAnythingElseOptional),
        ])
          Padding(
            padding: const EdgeInsets.only(bottom: S.x4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ExcludeSemantics(
                  child: Text(label, style: F.cap.copyWith(color: p.ink2)),
                ),
                const SizedBox(height: S.x2),
                Semantics(
                  label: label,
                  child: TextField(
                    controller: controller,
                    enabled: !_busy,
                    style: F.body.copyWith(color: p.ink),
                    minLines: controller == _notes ? 3 : 1,
                    maxLines: controller == _notes ? 4 : 1,
                    keyboardType: controller == _acquired
                        ? TextInputType.datetime
                        : TextInputType.text,
                    decoration: InputDecoration(
                      isDense: true,
                      filled: true,
                      fillColor: p.card2,
                      border: OutlineInputBorder(
                        borderRadius: R.rMd,
                        borderSide: BorderSide(color: p.line),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        Text(l.batteryUsageLeaveBlankIfUnknownAUsedBand),
      ]),
      _section([
        Text(l.batteryUsageReviewWhatYouShare),
        Text(
          '${l.batteryUsageThisBand}: ${widget.query.band ?? l.batteryUsageUnattributedHistory}',
        ),
        ListTile(
          leading: const Icon(LucideIcons.check),
          title: Text(l.batteryUsageBatteryAndDeviceSummary),
          subtitle: Text(
            l.batteryUsageBatteryReadingsKnownFirmwarePeriodsAppVersion,
          ),
        ),
        CheckboxListTile(
          value: _logs,
          onChanged: _busy ? null : (v) => setState(() => _logs = v!),
          title: Text(l.batteryUsageIncludeRecentDeviceActivity),
          subtitle: Text(logDisclosure),
        ),
        ExpansionTile(
          title: Text(l.batteryUsagePreviewReportContents),
          children: [
            for (final path in _draft(l, 'unknown').inventory)
              ListTile(title: Text(describeReportFile(l, path))),
            ListTile(
              title: Text(
                _logs
                    ? logDisclosure
                    : l.batteryUsageHeartRateAndSleepDataNotIncluded,
              ),
            ),
          ],
        ),
        Text(l.batteryUsageNoReportIsSharedUntilYouReview),
        if (_status != null)
          Semantics(liveRegion: true, child: Text(_status!(l))),
        BigButton(
          _busy ? l.batteryUsagePreparingReport : l.batteryUsagePrepareReport,
          onTap: _busy ? null : _prepare,
        ),
      ]),
      BigButton(
        l.batteryUsageBackToBatteryUsage,
        soft: true,
        onTap: _busy ? null : () => Navigator.of(context).pop(),
      ),
    ]);
  }
}
