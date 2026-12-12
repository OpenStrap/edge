import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../state/vitals_only.dart';
import '../ui2.dart';
import 'home_screen.dart' show hm, prettyDay, repoOf;
import 'metric_detail.dart' show detailScaffold;

/// One line of the comparison. [diff] is `b - a`, and only when BOTH days
/// carry the figure: a missing side is never read as zero.
class CompareRow {
  const CompareRow(this.key, this.a, this.b);
  final String key;
  final num? a, b;
  num? get diff => (a == null || b == null) ? null : b! - a!;
}

const compareKeys = ['recovery', 'strain', 'sleep', 'rhr', 'hrv'];

/// Rows for [compareKeys], in that order, from two `key -> value` maps
/// (absent or null = not measured that day).
List<CompareRow> compareRows(Map<String, num?> a, Map<String, num?> b) =>
    [for (final k in compareKeys) CompareRow(k, a[k], b[k])];

/// Where the screen reads from. The default reads the stored day through the
/// repository seam; a test injects its own.
abstract class CompareDaysSource {
  /// Local day labels with data, newest first.
  Future<List<String>> days();

  /// The stored headline figures of one day (absent = not measured).
  /// A read that fails throws; it is never turned into missing figures.
  Future<Map<String, num?>> figures(String day);
}

class _RepoSource implements CompareDaysSource {
  _RepoSource(this.r);
  final LocalRepository? r;
  @override
  Future<List<String>> days() async => r == null ? <String>[] : r!.availableDays();

  @override
  Future<Map<String, num?>> figures(String day) => compareFiguresFrom(r!, day);
}

/// The five headline figures for [day], read through the repository.
///
/// The Today request falls back to the latest complete day when today's row
/// cannot be read, and that day's numbers must never appear under today's
/// label: when the repository reports it served a different day, every figure
/// is missing (a dash), not borrowed.
@visibleForTesting
Future<Map<String, num?>> compareFiguresFrom(LocalRepository r, String day) =>
    // One bundle decode per day for the three getters.
    r.sharingDayReads(() async {
      final heart = await r.getDayHeart(day);
      final served = heart['served_day'];
      if (served is String && served != day) {
        return const <String, num?>{
          'recovery': null,
          'strain': null,
          'sleep': null,
          'rhr': null,
          'hrv': null,
        };
      }
      final strain = await r.getDayStrain(day);
      final sleep = await r.getDaySleep(day);
      final hrv = heart['hrv'];
      return <String, num?>{
        'recovery': heart['recovery'] as num?,
        'strain': strain['strain'] as num?,
        // The night's duration, as the Sleep screen shows it. A nap-only
        // day has no `has_sleep`, so it stays a dash.
        'sleep': sleep['has_sleep'] == true
            ? sleep['duration_min'] as num?
            : null,
        'rhr': heart['resting_hr'] as num?,
        'hrv': hrv is Map ? hrv['rmssd'] as num? : null,
      };
    });

const _spinner = Padding(
    padding: EdgeInsets.only(top: S.x8),
    child: Center(child: CircularProgressIndicator()));

class CompareDays extends StatefulWidget {
  const CompareDays({super.key, this.source});

  /// Defaults to the repository in [AppState].
  final CompareDaysSource? source;
  @override
  State<CompareDays> createState() => _CompareDaysState();
}

/// selecting (picks change) -> loading -> loaded | error. Every change goes
/// through [_begin]; [_run] commits only while its generation is current.
enum _Phase { loading, loaded, error }

class _CompareDaysState extends State<CompareDays> {
  late final CompareDaysSource _src =
      widget.source ?? _RepoSource(repoOf(context));
  List<String>? _days;
  String? _a, _b;
  Map<String, num?> _va = const {}, _vb = const {};
  _Phase _phase = _Phase.loading;
  int _gen = 0;

  @override
  void initState() {
    super.initState();
    VitalsOnlyMode.instance.addListener(_onVitals);
    _begin();
  }

  @override
  void dispose() {
    VitalsOnlyMode.instance.removeListener(_onVitals);
    super.dispose();
  }

  void _onVitals() {
    if (mounted) setState(() {});
  }

  /// Starts a load; anything still in flight becomes stale and old figures
  /// are dropped so they never sit under a new date.
  void _begin() {
    final gen = ++_gen;
    setState(() {
      _phase = _Phase.loading;
      _va = _vb = const {};
    });
    _run(gen, _a, _b);
  }

  Future<void> _run(int gen, String? a, String? b) async {
    try {
      if (_days == null) {
        final days = await _src.days();
        if (!mounted || gen != _gen) return;
        _days = days;
        if (days.length < 2) {
          setState(() => _phase = _Phase.loaded);
          return;
        }
        a = _a = days[1];
        b = _b = days[0];
      }
      if (a == null || b == null) {
        setState(() => _phase = _Phase.loaded);
        return;
      }
      final va = await _src.figures(a);
      final vb = await _src.figures(b);
      if (!mounted || gen != _gen) return;
      setState(() {
        _va = va;
        _vb = vb;
        _phase = _Phase.loaded;
      });
    } catch (_) {
      if (mounted && gen == _gen) setState(() => _phase = _Phase.error);
    }
  }

  /// Picking the day the other side holds swaps the two, so the screen never
  /// compares a day with itself.
  void _pick(bool left, String v) {
    final mine = left ? _a : _b, other = left ? _b : _a;
    if (v == mine) return;
    if (v == other) {
      _a = left ? v : mine;
      _b = left ? mine : v;
    } else if (left) {
      _a = v;
    } else {
      _b = v;
    }
    _begin();
  }

  String _fmt(String k, num? v) {
    if (v == null) return '—';
    if (k == 'sleep') return hm(v);
    return k == 'strain' ? v.toStringAsFixed(1) : '${v.round()}';
  }

  String _fmtDiff(String k, num? d) {
    if (d == null) return '—';
    final abs = d.abs();
    return signed(d.toDouble(), _fmt(k, abs));
  }

  String _label(String k, AppLocalizations? l) => switch (k) {
        'recovery' => l?.readinessDetailTitle ?? 'Recovery',
        'strain' => l?.homeRingStrain ?? 'Strain',
        'sleep' => l?.healthTimeAsleep ?? 'Time asleep',
        'rhr' => l?.healthRowRestingHr ?? 'Resting heart rate',
        _ => l?.healthRowHrv ?? 'HRV',
      };

  Widget _picker(String? value, ValueChanged<String> on, AppLocalizations? l) =>
      DropdownButton<String>(
        value: value,
        isExpanded: true,
        items: [
          for (final d in _days!)
            DropdownMenuItem(value: d, child: Text(prettyDay(d, l))),
        ],
        onChanged: (v) {
          if (v != null) on(v);
        },
      );

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final title = l?.compareDaysTitle ?? 'Compare days';
    if (_phase == _Phase.error) {
      return detailScaffold(c, title, [
        const SizedBox(height: S.x4),
        StatusCard(l?.wellnessLoadFailedTitle ?? 'This could not be read',
            l?.wellnessLoadFailedBody ?? 'Reading your stored data failed.',
            fix: l?.reportSaveRetry ?? 'Try again',
            onFix: _begin,
            icon: LucideIcons.databaseZap),
      ]);
    }
    if (_days == null) {
      return detailScaffold(c, title, const [_spinner]);
    }
    if (_days!.length < 2) {
      return detailScaffold(c, title, [
        Text(l?.compareDaysNeedTwo ?? 'Needs two days with data.',
            style: F.body.copyWith(color: p.ink2)),
      ]);
    }
    final rows = [
      for (final r in compareRows(_va, _vb))
        if (!VitalsOnlyMode.instance.hides(r.key)) r
    ];
    final loading = _phase == _Phase.loading;
    return detailScaffold(c, title, [
      Row(children: [
        Expanded(
            child: _picker(_a, (v) => _pick(true, v), l)),
        const SizedBox(width: S.x3),
        Expanded(
            child: _picker(_b, (v) => _pick(false, v), l)),
      ]),
      const SizedBox(height: S.x3),
      if (loading)
        _spinner
      else
      Surface(
        pad: const EdgeInsets.symmetric(horizontal: S.x4),
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.only(top: S.x3),
            child: Row(children: [
              const Spacer(flex: 7),
              Expanded(
                  flex: 2,
                  child: Text(l?.compareDaysDifference ?? 'Difference',
                      textAlign: TextAlign.end,
                      style: F.body.copyWith(color: p.ink2))),
            ]),
          ),
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) Divider(color: p.line, height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: S.x3),
              child: Row(children: [
                Expanded(
                    flex: 3,
                    child: Text(_label(rows[i].key, l),
                        style: F.body.copyWith(color: p.ink))),
                Expanded(
                    flex: 2,
                    child: Text(_fmt(rows[i].key, rows[i].a),
                        textAlign: TextAlign.end,
                        style: F.body.copyWith(color: p.ink))),
                Expanded(
                    flex: 2,
                    child: Text(_fmt(rows[i].key, rows[i].b),
                        textAlign: TextAlign.end,
                        style: F.body.copyWith(color: p.ink))),
                Expanded(
                    flex: 2,
                    child: Text(_fmtDiff(rows[i].key, rows[i].diff),
                        textAlign: TextAlign.end,
                        style: F.body.copyWith(color: p.ink2))),
              ]),
            ),
          ],
        ]),
      ),
    ]);
  }
}
