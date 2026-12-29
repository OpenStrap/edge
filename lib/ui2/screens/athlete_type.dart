// ATHLETE TYPE: the name, and which side each of its three axes is on. The
// rules are in lib/compute/athlete_type.dart.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../compute/athlete_type.dart';
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/athlete_type_text.dart';
import '../../notify/athlete_type_watch.dart' show loadAthleteReadings;
import '../athlete/athlete_emblem.dart';
import '../athlete/athlete_share.dart';
import '../ui2.dart';
import 'detail_load.dart';
import 'home_screen.dart' show go;
import 'metric_detail.dart' show detailScaffold;

/// The emblem's width here: it is the hero of the screen, about 72% of the
/// width. On a short screen (a phone on its side) the height holds it back so
/// the name still shows under it.
double athleteHeroSize(Size screen) =>
    math.min(screen.width * .72, screen.height * .6).clamp(220.0, 320.0);

class AthleteTypeScreen extends StatefulWidget {
  const AthleteTypeScreen({super.key, this.data});

  /// Handed in by tests; production reads it.
  final AthleteResult? data;

  @override
  State<AthleteTypeScreen> createState() => _AthleteTypeScreenState();
}

class _AthleteTypeScreenState
    extends DetailState<AthleteTypeScreen, AthleteResult> with RevisionReload {
  _AthleteTypeScreenState() : super('athlete_type');

  @override
  AthleteResult? get handed => widget.data;

  /// A derive can move a reading, and Health re-reads then too.
  @override
  void reload() {
    if (widget.data == null) load(LoadCause.background);
  }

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
    ], trailing: switch (value?.type) {
      final t? when !Shown.failed(c, model.key) => Pressable(
          semanticLabel: l?.activityShareTitle ?? 'Share',
          onTap: () => go(c, AthleteShareScreen(t)),
          child:
              Icon(LucideIcons.share2, size: 19, color: P.of(c).ink2),
        ),
      _ => null,
    });
  }
}

List<Widget> _body(BuildContext c, AthleteResult r) {
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  final type = r.type;
  return [
    if (type == null)
      StatusCard(
        l?.atypeNoneTitle ?? 'No type yet',
        l?.atypeNoneBody(r.measured) ??
            'A type needs all three readings below. ${r.measured} of 3 measured.',
        icon: LucideIcons.hourglass,
      )
    else ...[
      Padding(
        padding: const EdgeInsets.only(top: S.x6, bottom: S.x8),
        child: Center(
          child: AthleteEmblem(type,
              size: athleteHeroSize(MediaQuery.sizeOf(c)), turns: true),
        ),
      ),
      // One word: it shrinks to the width rather than break inside the name.
      FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(type.label, style: F.display.copyWith(color: p.ink)),
      ),
      const SizedBox(height: S.x2),
      Text(athleteTypeLine(l, type),
          textAlign: TextAlign.center,
          style: F.body.copyWith(color: p.ink2)),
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
        l?.atypeWindow ??
            'Estimated from your last 90 days of data. Adapts as you train.',
        style: F.cap.copyWith(color: p.ink3, height: 1.5)),
  ];
}

String _axisName(AppLocalizations? l, AthleteAxis a) => switch (a) {
      AthleteAxis.engine => l?.atypeEngine ?? 'Power',
      AthleteAxis.rebound => l?.atypeRebound ?? 'Regen',
      AthleteAxis.durability => l?.atypeDurability ?? 'Endurance',
    };

Widget _row(AppLocalizations? l, AthleteAxis a, AthleteResult r) {
  final (icon, color) = switch (a) {
    AthleteAxis.engine => (LucideIcons.gauge, C.orange),
    AthleteAxis.rebound => (LucideIcons.heartPulse, C.red),
    AthleteAxis.durability => (LucideIcons.timer, C.blue),
  };
  final high = r.axes[a]?.high;
  return MetricRow(
    icon,
    color,
    _axisName(l, a),
    switch (high) {
      null => '',
      true => l?.atypeHigh ?? 'High',
      false => l?.atypeLow ?? 'Low',
    },
    sub: high != null
        ? ''
        : switch (a) {
            AthleteAxis.engine => l?.atypeNeedsEngine ??
                'Needs a few outdoor runs with a route and heart rate, '
                    'and your age and sex in Profile',
            AthleteAxis.rebound => l?.atypeNeedsRebound ??
                'Needs 3 workouts with heart rate for at least a minute '
                    'after they end',
            AthleteAxis.durability => l?.atypeNeedsDurability ??
                'Needs 3 steady runs, walks, rides or rows of 30 minutes or '
                    'more, with heart rate',
          },
  );
}
