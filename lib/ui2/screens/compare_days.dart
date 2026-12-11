import 'package:flutter/material.dart';

import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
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

Future<Map<String, dynamic>> _safe(Future<Map<String, dynamic>> f) async {
  try {
    return await f;
  } catch (_) {
    return const {};
  }
}

/// The stored headline figures of one day, off the read seam.
Future<Map<String, num?>> _load(LocalRepository r, String day) async {
  final heart = await _safe(r.getDayHeart(day));
  final strain = await _safe(r.getDayStrain(day));
  final sleep = await _safe(r.getDaySleep(day));
  final hrv = heart['hrv'];
  return {
    'recovery': heart['recovery'] as num?,
    'strain': strain['strain'] as num?,
    // Night sleep only: a nap-only day has no `has_sleep`.
    'sleep': sleep['has_sleep'] == true ? sleep['total_asleep_min'] as num? : null,
    'rhr': heart['resting_hr'] as num?,
    'hrv': hrv is Map ? hrv['rmssd'] as num? : null,
  };
}

class CompareDays extends StatefulWidget {
  const CompareDays({super.key});
  @override
  State<CompareDays> createState() => _CompareDaysState();
}

class _CompareDaysState extends State<CompareDays> {
  List<String>? _days;
  String? _a, _b;
  Map<String, num?> _va = const {}, _vb = const {};

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final r = repoOf(context);
    final days = r == null ? <String>[] : await r.availableDays();
    if (!mounted) return;
    setState(() => _days = days);
    if (days.length >= 2) {
      _a = days[1];
      _b = days[0];
      await _reload();
    }
  }

  Future<void> _reload() async {
    final r = repoOf(context);
    if (r == null || _a == null || _b == null) return;
    final a = await _load(r, _a!), b = await _load(r, _b!);
    if (!mounted) return;
    setState(() {
      _va = a;
      _vb = b;
    });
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
    if (_days == null) return detailScaffold(c, title, const []);
    if (_days!.length < 2) {
      return detailScaffold(c, title, [
        Text(l?.compareDaysNeedTwo ?? 'Needs two days with data.',
            style: F.body.copyWith(color: p.ink2)),
      ]);
    }
    final rows = compareRows(_va, _vb);
    return detailScaffold(c, title, [
      Row(children: [
        Expanded(
            child: _picker(_a, (v) {
          setState(() => _a = v);
          _reload();
        }, l)),
        const SizedBox(width: S.x3),
        Expanded(
            child: _picker(_b, (v) {
          setState(() => _b = v);
          _reload();
        }, l)),
      ]),
      const SizedBox(height: S.x3),
      Surface(
        pad: const EdgeInsets.symmetric(horizontal: S.x4),
        child: Column(children: [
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
