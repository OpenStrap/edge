// streak_gallery_screens.dart: the gallery cases for the streak screens.
//
// The lead merges [streakScreensGalleryCases] into the component gallery, so
// the tile, the heat map, the share card and the sheet body are swept at every
// text scale like the rest of the grammar. Nothing here touches the database
// or Provider: the data is built from a fixed calendar with [buildStreak].

import 'package:flutter/material.dart';

import '../../data/day_label.dart';
import '../../l10n/app_localizations.dart';
import '../theme.dart';
import 'streak_card.dart';
import 'streak_heatmap.dart';
import 'streak_logic.dart';
import 'streak_sheet.dart';
import 'streak_tile.dart';

/// A fixed "today" (a Saturday) so every case draws the same calendar.
const kStreakFixtureToday = '2026-12-19';

/// A streak of [run] counted days ending today (or yesterday when
/// [doneToday] is false), with [missEvery] > 0 dropping every n-th day of the
/// run so the heat map has kept days, and a trail of older sporadic workouts
/// behind it. Built through [buildStreak], so the numbers are the real rule's.
StreakData streakFixture({
  required int run,
  bool doneToday = true,
  int missEvery = 0,
  bool history = true,
  String today = kStreakFixtureToday,
}) {
  final minutes = <String, int>{};
  final workouts = <String, int>{};
  void add(int back) {
    final label = dayLabelBefore(today, back)!;
    minutes[label] = 12 + (back * 17) % 70;
    workouts[label] = 1 + back % 2;
  }

  var k = doneToday ? 0 : 1;
  var counted = 0;
  final first = k;
  while (counted < run) {
    final miss =
        missEvery > 0 && k > first && (k - first) % missEvery == missEvery - 1;
    if (!miss) {
      add(k);
      counted++;
    }
    k++;
  }
  if (history) {
    // three quiet days so the run really ends, then every third day or so
    for (var b = k + 3; b < 200; b++) {
      if ((b * 7 + 3) % 5 < 2) add(b);
    }
  }
  return buildStreak(
    minutesByDay: minutes,
    workoutsByDay: workouts,
    today: today,
    weekday: DateTime.parse(today).weekday,
  );
}

/// The same child under another locale, to see long strings (German).
Widget _in(Locale locale, Widget child) => Localizations(
  locale: locale,
  delegates: const [
    AppLocalizations.delegate,
    DefaultWidgetsLocalizations.delegate,
  ],
  child: child,
);

/// The same child at a fixed text scale.
Widget _scaled(double scale, Widget child) => Builder(
  builder: (c) => MediaQuery(
    data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
    child: child,
  ),
);

Map<String, Widget> streakScreensGalleryCases() {
  final none = streakFixture(run: 0, history: false);
  final spark4 = streakFixture(run: 4, doneToday: false);
  final done12 = streakFixture(run: 12);
  final month = streakFixture(run: 45, missEvery: 9);
  final year = streakFixture(run: 400);
  final almost = streakFixture(run: 59, doneToday: false, missEvery: 8);
  void tap() {}
  return {
    'streak tile, no streak': StreakTile(none, onTap: tap),
    'streak tile, Spark teaser, today open': StreakTile(spark4, onTap: tap),
    'streak tile, done today': StreakTile(done12, onTap: tap),
    'streak tile, top tier': StreakTile(year, onTap: tap),
    'streak tile, long strings': _in(
      const Locale('de'),
      StreakTile(almost, onTap: tap),
    ),
    'streak tile, largest text': _scaled(3.1, StreakTile(month, onTap: tap)),
    'streak home badge': Row(
      children: [
        StreakHomeBadge(spark4),
        const SizedBox(width: S.x4),
        StreakHomeBadge(month),
      ],
    ),
    'streak heat map, sheet': Builder(
      builder: (c) =>
          ColoredBox(color: P.of(c).card, child: StreakHeatMap(month)),
    ),
    'streak heat map, card': ColoredBox(
      color: C.n900,
      child: Padding(
        padding: const EdgeInsets.all(S.x4),
        child: StreakHeatMap(month, width: kHeatCardW, card: true),
      ),
    ),
    'streak card': StreakCard(month),
    'streak card, long strings': _in(const Locale('de'), StreakCard(year)),
    'streak sheet body': Builder(
      builder: (c) => ColoredBox(
        color: P.of(c).card,
        child: Padding(
          padding: const EdgeInsets.all(S.x5),
          child: StreakSheetBody(month, onShare: (_) {}),
        ),
      ),
    ),
    'streak sheet body, no tier yet': Builder(
      builder: (c) => ColoredBox(
        color: P.of(c).card,
        child: Padding(
          padding: const EdgeInsets.all(S.x5),
          child: StreakSheetBody(spark4, onShare: (_) {}),
        ),
      ),
    ),
  };
}
