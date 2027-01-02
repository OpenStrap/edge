import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../compute/strain_duration.dart';
import '../../data/day_label.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/decimal_text.dart';
import '../../models/metric.dart' show whyFromNote;
import '../../state/app_state.dart';
import '../ui2.dart'
    show RevisionReload, C, F, Motion, P, Section, Surface, ZoneRows;

/// Only read the day's data when the For you list reaches this section.
/// An unavailable planner must not block the weekly training load.
class ActivityStrainPlanner extends StatelessWidget {
  const ActivityStrainPlanner({super.key});

  @override
  Widget build(BuildContext context) {
    final calculating = context.select<AppState, bool>(
      (a) => a.deriving || a.derivePending,
    );
    // Discard even an apparently valid zero during analysis. Remounting
    // starts a fresh read after the last queued job, even without a revision.
    if (!calculating) return const _DayPlanner();
    final l =
        AppLocalizations.of(context) ??
        lookupAppLocalizations(const Locale('en'));
    return Section(
      l.plannerTarget,
      Surface(
        child: Text(
          l.plannerCalculating,
          style: F.body.copyWith(color: P.of(context).ink2),
        ),
      ),
    );
  }
}

class _DayPlanner extends StatefulWidget {
  const _DayPlanner();

  @override
  State<_DayPlanner> createState() => _DayPlannerState();
}

class _DayPlannerState extends State<_DayPlanner> with RevisionReload {
  Map<String, dynamic>? _data;
  bool _failed = false;
  late String _day;
  late Timer _timer;

  @override
  void initState() {
    super.initState();
    _day = todayLabel(clock.now());
    _scheduleTick();
    unawaited(_load());
  }

  // Watch the day even while the planner has no usable reading.
  void _scheduleTick() {
    final now = clock.now();
    final midnight = DateTime(now.year, now.month, now.day + 1);
    final remaining = midnight.difference(now);
    final interval = Motion.strainPlannerTick;
    _timer = Timer(remaining < interval ? remaining : interval, () {
      if (!mounted) return;
      if (_day != todayLabel(clock.now())) {
        reload();
      } else if (_data?['strain_basis'] != null) {
        setState(() {});
      }
      _scheduleTick();
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  void reload() {
    setState(() {
      _day = todayLabel(clock.now());
      _data = null;
    });
    unawaited(_load());
  }

  Future<void> _load() async {
    final token = beginRead(#planner);
    // A restore can emit several revisions before the next frame.
    await Future<void>.value();
    if (!mounted || !stillNewest(#planner, token)) return;
    final repo = context.read<AppState>().repo;
    Map<String, dynamic> next = const {};
    var failed = false;
    try {
      if (repo != null) next = await repo.getStrainPlanner(_day);
    } catch (_) {
      failed = true;
    }
    if (!stillNewest(#planner, token)) return;
    setState(() {
      _data = next;
      _failed = failed;
    });
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    if (data == null) return const SizedBox.shrink();
    final basis = StrainBasis.read(
      data['strain_basis'],
      data['strain_net'] as num?,
      data['strain'] as num?,
    );
    final stamp = basis == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(basis.asOf * 1000);
    if (basis == null ||
        stamp == null ||
        dayLabelOf(stamp) != todayLabel(clock.now()) ||
        stamp.isAfter(clock.now())) {
      final l =
          AppLocalizations.of(context) ??
          lookupAppLocalizations(const Locale('en'));
      final String message;
      if (_failed) {
        message = l.plannerReadError;
      } else if (data['strain'] == null) {
        message =
            whyFromNote(data['note'] as String?, unit: 'days') ??
            l.plannerWaiting;
      } else if (basis != null) {
        message = l.plannerTime;
      } else if (data['planner_no_zones'] == true) {
        message = l.plannerZonesMissing;
      } else if (data['strain_basis'] == null || data['strain_net'] == null) {
        message = l.plannerRebuild;
      } else {
        message = l.plannerMismatch;
      }
      return Section(
        l.plannerTarget,
        Surface(
          child: Text(
            message,
            style: F.body.copyWith(color: P.of(context).ink2),
          ),
        ),
        action: l.homeTryAgain,
        onAction: reload,
      );
    }
    return StrainPlanner(
      key: ValueKey(_day),
      basis: basis,
      goal: data['strain_goal'] as Map?,
    );
  }
}

class StrainPlanner extends StatefulWidget {
  const StrainPlanner({super.key, required this.basis, required this.goal});

  final StrainBasis basis;
  final Map? goal;

  @override
  State<StrainPlanner> createState() => _StrainPlannerState();
}

class _StrainPlannerState extends State<StrainPlanner> {
  static const _key = 'strain_planner_daily_goal';
  late final String _day;
  SharedPreferences? _prefs;
  double? _manual;
  bool _edited = false;

  @override
  void initState() {
    super.initState();
    _day = todayLabel(clock.now());
    _restore();
  }

  Future<void> _restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      _prefs = prefs;
      if (_edited) {
        _save();
        return;
      }
      final pair = prefs.getStringList(_key);
      if (pair == null || pair.length != 2 || pair.first != _day) return;
      final value = double.tryParse(pair.last);
      if (value != null && value >= 0 && value <= 21) {
        setState(() => _manual = value);
      }
    } catch (_) {
      // Planning still works in memory when preferences are unavailable.
    }
  }

  Future<void> _save() async {
    if (!_edited || todayLabel(clock.now()) != _day) return;
    try {
      if (_manual == null) {
        await _prefs?.remove(_key);
      } else {
        await _prefs?.setStringList(_key, [_day, '$_manual']);
      }
    } catch (_) {
      // Keep this session's choice.
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.basis;
    final now = clock.now();
    final stamp = DateTime.fromMillisecondsSinceEpoch(b.asOf * 1000);
    if (todayLabel(now) != _day ||
        dayLabelOf(stamp) != _day ||
        stamp.isAfter(now)) {
      return const SizedBox.shrink();
    }
    final horizon = DateTime(
      now.year,
      now.month,
      now.day + 1,
    ).difference(now).inMinutes;
    final l = AppLocalizations.of(context);
    final goal = widget.goal;
    final lo = goal?['low'], hi = goal?['high'];
    final coach = lo is num && hi is num && lo >= 0 && hi <= 21 && lo <= hi
        ? ((lo + hi) * 5).round() / 10
        : null;
    final target = _manual ?? coach;
    final time = TimeOfDay.fromDateTime(stamp).format(context);
    final label = l?.plannerTarget ?? 'Strain target';
    final units = l?.activityZonesBpmUnit ?? 'bpm';
    final p = P.of(context);
    final accent = p.on(C.purple);
    final caption = F.cap.copyWith(color: p.ink2);
    final value = target ?? b.current;

    void change(double v) {
      setState(() {
        _edited = true;
        _manual = (v * 10).round().clamp(0, 210) / 10;
      });
    }

    Widget step(bool up) {
      final enabled = up ? value < 21 : value > 0;
      return IconButton(
        tooltip: up
            ? l?.activityLiveIncrease(label) ?? '$label up'
            : l?.activityLiveDecrease(label) ?? '$label down',
        icon: Icon(up ? LucideIcons.plus : LucideIcons.minus, size: 19),
        style: IconButton.styleFrom(
          foregroundColor: accent,
          backgroundColor: p.wash(C.purple),
          minimumSize: const Size.square(44),
        ),
        onPressed: enabled
            ? () {
                change(value + (up ? .1 : -.1));
                _save();
              }
            : null,
      );
    }

    Widget score(String title, String number, {bool end = false}) => Expanded(
      child: Column(
        crossAxisAlignment: end
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: caption,
            textAlign: end ? TextAlign.end : TextAlign.start,
          ),
          const SizedBox(height: 4),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              number,
              style: F.n34.copyWith(color: end ? accent : p.ink),
            ),
          ),
        ],
      ),
    );

    Widget option(StrainOption row) {
      final zone = l?.activityLiveZoneLabel(row.zone) ?? 'Zone ${row.zone}';
      final duration = row.minutes == null
          ? row.canRise
                ? l?.plannerLate ?? 'Beyond today'
                : l?.plannerFlat ?? 'No added strain'
          : l?.zoneRowsMinutes(row.minutes!) ?? '${row.minutes} min';
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 4,
          children: [
            Wrap(
              spacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: ZoneRows.pigment[row.zone - 1],
                  ),
                ),
                Text(
                  zone,
                  style: F.body.copyWith(
                    color: p.ink,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text('${row.bpm} $units', style: caption),
              ],
            ),
            Text(
              duration,
              style: row.minutes == null
                  ? caption
                  : F.n17.copyWith(color: p.ink),
            ),
          ],
        ),
      );
    }

    return Section(
      label,
      Surface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                score(
                  l?.dayStrainTitle ?? 'Day strain',
                  displayFixed(b.current, 1),
                ),
                Icon(LucideIcons.arrowRight, size: 20, color: p.ink3),
                score(
                  label,
                  target == null ? '—' : displayFixed(target, 1),
                  end: true,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                step(false),
                Expanded(
                  child: Semantics(
                    label: label,
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        activeTrackColor: accent,
                        inactiveTrackColor: p.track,
                        thumbColor: accent,
                        overlayColor: p.wash(C.purple),
                        tickMarkShape: SliderTickMarkShape.noTickMark,
                        trackHeight: 5,
                      ),
                      child: Slider(
                        min: 0,
                        max: 21,
                        divisions: 210,
                        value: value,
                        semanticFormatterCallback: (v) => displayFixed(v, 1),
                        onChanged: change,
                        onChangeEnd: (_) => _save(),
                      ),
                    ),
                  ),
                ),
                step(true),
              ],
            ),
            if (coach != null)
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 6,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    child: Text(
                      '${l?.plannerCoach ?? 'Coach'}  ${displayFixed((lo as num).toDouble(), 1)}–${displayFixed((hi as num).toDouble(), 1)}',
                      style: caption,
                    ),
                  ),
                  if (_manual != null)
                    TextButton(
                      onPressed: () {
                        setState(() {
                          _edited = true;
                          _manual = null;
                        });
                        _save();
                      },
                      style: TextButton.styleFrom(
                        foregroundColor: accent,
                        textStyle: F.cap.copyWith(fontWeight: FontWeight.w700),
                      ),
                      child: Text(l?.plannerReset ?? 'Use coach target'),
                    ),
                ],
              ),
            Divider(color: p.line, height: 24),
            if (!b.settled)
              Text(
                l?.plannerCalibrating ??
                    'Still learning your usual heart rate during quiet periods.',
                style: caption,
              ),
            if (now.difference(stamp).inMinutes >= 15)
              Text(
                l?.plannerStale ?? 'Sync to include more recent activity.',
                style: F.cap.copyWith(
                  color: p.on(C.orange),
                  fontWeight: FontWeight.w700,
                ),
              ),
            if (target == null)
              Text(
                l?.plannerSet ?? 'Set a target to estimate training time.',
                style: F.body.copyWith(color: p.ink),
              )
            else if (b.current >= target)
              Row(
                children: [
                  Icon(LucideIcons.circleCheck, color: p.on(C.green), size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l?.homeStrainTargetMet ?? 'Strain target met',
                      style: F.head.copyWith(color: p.ink),
                    ),
                  ),
                ],
              )
            else ...[
              Text(
                l?.plannerChoose ?? 'Estimated time to reach your target',
                style: F.head.copyWith(color: p.ink),
              ),
              const SizedBox(height: 4),
              for (final row in b.options(target, horizon)) option(row),
              const SizedBox(height: 4),
              Text(
                l?.plannerNote ??
                    'Estimates assume constant heart rate and exclude other activity.',
                style: caption,
              ),
            ],
            const SizedBox(height: 8),
            Text(
              l?.plannerAsOf(time) ?? 'Based on readings through $time',
              style: caption,
            ),
          ],
        ),
      ),
    );
  }
}
