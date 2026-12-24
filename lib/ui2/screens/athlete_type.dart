// ATHLETE TYPE: the name, and the three numbers it is read from. The rules are
// in lib/compute/athlete_type.dart.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../compute/athlete_type.dart';
import '../../compute/vo2max_standing_read.dart' show kVo2maxStandingWindowSec;
import '../../data/db.dart';
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/decimal_text.dart';
import '../ui2.dart';
import 'detail_load.dart';
import 'metric_detail.dart' show detailScaffold;

/// The readings behind the type, off the stored session rows. Health and the
/// screen below both use this, so they cannot disagree.
Future<AthleteReadings> loadAthleteReadings() async {
  final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  await LocalDb.clearPreGuardVo2maxEstimates();
  return readAthleteReadings(
      await LocalDb.sessionsInRange(nowSec - kVo2maxStandingWindowSec, nowSec),
      nowSec: nowSec);
}

class AthleteTypeScreen extends StatefulWidget {
  const AthleteTypeScreen({super.key, this.data});

  /// Handed in by tests; production reads it.
  final AthleteResult? data;

  @override
  State<AthleteTypeScreen> createState() => _AthleteTypeScreenState();
}

class _AthleteTypeScreenState
    extends DetailState<AthleteTypeScreen, AthleteResult> {
  _AthleteTypeScreenState() : super('athlete_type');

  @override
  AthleteResult? get handed => widget.data;

  @override
  Future<AthleteResult> read(LocalRepository repo) async =>
      athleteTypeOf(await loadAthleteReadings(), await repo.getProfile());

  @override
  AthleteResult shape(AthleteResult? last) => const AthleteResult({});

  @override
  Widget detail(BuildContext c, AthleteResult? value) {
    final l = AppLocalizations.of(c);
    return detailScaffold(c, l?.atypeTitle ?? 'Athlete type', [
      if (Shown.failed(c, model.key))
        StatusCard(
          l?.wellnessLoadFailedTitle ?? 'This could not be read',
          l?.wellnessLoadFailedBody ??
              'Reading your stored data failed. Nothing was deleted, this is '
                  'a read that went wrong, not missing data.',
          fix: l?.homeTryAgain ?? 'Try again',
          icon: LucideIcons.databaseZap,
          onFix: () => load(LoadCause.retry),
        )
      else
        detailBody(c, (r) => _body(c, r)),
    ]);
  }
}

List<Widget> _body(BuildContext c, AthleteResult r) {
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  final type = r.type;
  final note = F.cap.copyWith(color: p.ink3, height: 1.5);
  return [
    if (type == null)
      StatusCard(
        l?.atypeNoneTitle ?? 'No type yet',
        l?.atypeNoneBody(r.measured) ??
            'A type needs all three readings below. ${r.measured} of 3 measured.',
        icon: LucideIcons.hourglass,
      )
    else ...[
      Text(type.label, style: F.t1.copyWith(color: p.ink)),
      const SizedBox(height: S.x1),
      Text(_line(l, type), style: F.body.copyWith(color: p.ink2)),
    ],
    Section(
      l?.atypeReadings ?? 'Your three readings',
      Surface(
        pad: const EdgeInsets.symmetric(horizontal: S.x4),
        child: Column(children: [
          for (final a in AthleteAxis.values) ...[
            if (a != AthleteAxis.engine) Divider(color: p.line, height: 1),
            _row(l, a, r),
          ],
        ]),
      ),
    ),
    const SizedBox(height: S.x4),
    if (r.closest case final a?) ...[
      Text(
        l?.atypeClosest(_axisName(l, a)) ??
            'Closest change: ${_axisName(l, a)}',
        style: F.body.copyWith(color: p.ink),
      ),
      const SizedBox(height: S.x3),
    ],
    Text(
        l?.atypeWindow ?? 'From your last 90 days. It changes as you train.',
        style: note),
    Text(
        l?.atypeEstimates ??
            'Rebound and Durability thresholds are estimates.',
        style: note),
  ];
}

String _axisName(AppLocalizations? l, AthleteAxis a) => switch (a) {
      AthleteAxis.engine => l?.atypeEngine ?? 'Engine',
      AthleteAxis.rebound => l?.atypeRebound ?? 'Rebound',
      AthleteAxis.durability => l?.atypeDurability ?? 'Durability',
    };

Widget _row(AppLocalizations? l, AthleteAxis a, AthleteResult r) {
  final (icon, color, unit) = switch (a) {
    AthleteAxis.engine => (LucideIcons.gauge, C.orange, 'mL/kg/min'),
    AthleteAxis.rebound => (LucideIcons.heartPulse, C.red, 'bpm'),
    AthleteAxis.durability => (LucideIcons.timer, C.blue, '%'),
  };
  final m = r.axes[a];
  if (m == null) {
    return MetricRow(icon, color, _axisName(l, a), '', sub: _needs(l, a, r));
  }
  final level = m.high
      ? (l?.atypeHigh(m.count) ?? 'High, from ${m.count} workouts')
      : (l?.atypeLow(m.count) ?? 'Low, from ${m.count} workouts');
  // One decimal, or as many as it takes to tell a reading under its line from
  // the line: 4.96 against 5% reads as under, 5.0 would not. Durability is the
  // axis that is high when under. The average prints to the same decimals.
  final under = (a == AthleteAxis.durability) == m.high;
  var places = 1;
  while (under &&
      places < 6 &&
      displayFixed(m.value, places) == displayFixed(m.threshold, places)) {
    places++;
  }
  final shown = displayFixed(m.value, places);
  final line = displayFixed(m.threshold, places);
  final how = switch (a) {
    AthleteAxis.engine => l?.atypeEngineHow(line) ??
        'VO2max. High is $line or more, the average '
            'for your age and sex.',
    AthleteAxis.rebound => l?.atypeReboundHow ??
        'Heart rate drop in the first minute after effort. High is 18 bpm or '
            'more.',
    AthleteAxis.durability => l?.atypeDurabilityHow ??
          'Heart rate rise between the two halves of a steady '
              'workout. The first 10 minutes are not counted. If heart '
              'rate ends more than 15% below its typical level, that last '
              'stretch is not counted either. High is a rise under 5%.',
  };
  return MetricRow(icon, color, _axisName(l, a), shown,
      unit: unit, sub: '$level\n$how');
}

String _needs(AppLocalizations? l, AthleteAxis a, AthleteResult r) =>
    switch (a) {
      AthleteAxis.engine when r.needsProfile =>
        l?.atypeNeedsProfile ?? 'Needs your age and sex in your profile',
      AthleteAxis.engine =>
        l?.atypeNeedsRuns ?? 'Needs 3 runs with a VO2max estimate',
      AthleteAxis.rebound =>
        l?.atypeNeedsRecovery ?? 'Needs 3 workouts with a recovery reading',
      AthleteAxis.durability => l?.atypeNeedsSteady ??
          'Needs 3 runs, walks, rides or rows, each with at least 20 '
              'minutes of heart rate, few gaps and an average of 100 bpm '
              'or more. The first 10 minutes are not counted. If heart '
              'rate ends more than 15% below its typical level, that last '
              'stretch is not counted either.',
    };

String _line(AppLocalizations? l, AthleteType t) => switch (t) {
      AthleteType.diesel =>
        l?.atypeDiesel ??
          'Big engine, quick recovery, heart rate drift under 5%.',
      AthleteType.racer => l?.atypeRacer ??
          'Big engine and quick recovery; heart rate climbs during '
              'steady workouts.',
      AthleteType.grinder => l?.atypeGrinder ??
          'Big engine, heart rate drift under 5%; slower to recover.',
      AthleteType.powerhouse =>
        l?.atypePowerhouse ??
          'Big engine; slower to recover, and heart rate climbs '
              'during steady workouts.',
      AthleteType.metronome => l?.atypeMetronome ??
          'Heart rate drift under 5% and quick recovery; engine has '
              'room to grow.',
      AthleteType.sparkplug => l?.atypeSparkplug ??
          'Quick recovery; heart rate climbs during steady workouts, '
              'and engine has room to grow.',
      AthleteType.steady => l?.atypeSteady ??
          'Heart rate drift under 5%; engine and recovery have room '
              'to grow.',
      AthleteType.starter => l?.atypeStarter ??
          'Early days on all three, the most room to move.',
    };
