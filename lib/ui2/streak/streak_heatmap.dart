// streak_heatmap.dart: the 26-week workout heat map.
//
// Weeks are columns (oldest left, this week last and partial), Monday on top,
// seven rows, future days not drawn. One painter serves the detail sheet
// (about 350 pt wide, pitch 13.5) and the share card (264.4 pt, pitch 10.2).
//
// A cell holds that local day's workout minutes in four fixed levels (see
// heatLevelOf), so a level means the same thing for every user. Levels 1-3 are
// tints that carry order, not a value; the rows above the map in the sheet and
// the one semantics label are the text channel.

import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter/material.dart';

import '../../data/day_label.dart';
import '../../l10n/app_localizations.dart';
import '../theme.dart';
import 'streak_logic.dart';
import 'streak_strings.dart';
import '../activity/poster.dart' show kPosterW;
import '../skeleton/guide_plot.dart' show GuidePlot;

/// Authored widths: the sheet's content width and the card's inner width.
const kHeatSheetW = 350.0;
const kHeatCardW = kPosterW - 2 * S.x5;

/// Cell colours for levels 0..4. Levels 1-3 are [C.orange] at 28 / 52 / 76 %
/// over the empty cell; level 4 is the accent as ink ([P.on]) in the app and
/// raw [C.orange] on the share card, which is dark whatever the theme.
List<Color> streakHeatPalette(P p, {bool card = false}) {
  final empty = card
      ? Color.alphaBlend(C.white.withValues(alpha: .08), C.n900)
      : p.card2;
  Color over(double a) =>
      Color.alphaBlend(C.orange.withValues(alpha: a), empty);
  return [
    empty,
    over(.28),
    over(.52),
    over(.76),
    card ? C.orange : p.on(C.orange),
  ];
}

/// What the painter needs, worked out once per build.
class _HeatGrid {
  final DateTime start; // the Monday of the first column
  final List<int> levels; // one per day drawn, oldest first
  final Set<int> kept; // indexes of kept days in the current run
  const _HeatGrid(this.start, this.levels, this.kept);

  factory _HeatGrid.of(StreakData d) {
    final today = DateTime.parse(d.today);
    final n = (kStreakWeeks - 1) * 7 + today.weekday;
    final start = DateTime(today.year, today.month, today.day - (n - 1));
    final levels = <int>[];
    final kept = <int>{};
    for (var i = 0; i < n; i++) {
      final label = dayLabelOf(
        DateTime(start.year, start.month, start.day + i),
      );
      levels.add(heatLevelOf(d.minutes[label] ?? 0));
      if (d.keptDays.contains(label)) kept.add(i);
    }
    return _HeatGrid(start, levels, kept);
  }

  DateTime get end =>
      DateTime(start.year, start.month, start.day + levels.length - 1);
}

/// First day and last day the map covers, for the card's date range.
(DateTime, DateTime) streakHeatSpan(StreakData d) {
  final g = _HeatGrid.of(d);
  return (g.start, g.end);
}

class StreakHeatMap extends StatelessWidget {
  final StreakData data;

  /// Width in pt. Null fills the parent (the sheet); the card passes
  /// [kHeatCardW].
  final double? width;

  /// The share-card variant: dark palette, raw accent, no outlined days.
  final bool card;

  const StreakHeatMap(this.data, {super.key, this.width, this.card = false});

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final p = card ? const P(true) : P.of(c);
    final grid = _HeatGrid.of(data);
    final pal = streakHeatPalette(p, card: card);
    final muted = card ? C.white.withValues(alpha: .6) : p.ink3;
    final label =
        l?.streakHeatA11y(data.activeDays, data.windowDays) ??
        'Workout days, last $kStreakWeeks weeks, '
            '${data.activeDays} of ${data.windowDays} days';
    return Semantics(
      label: label,
      image: true,
      child: ExcludeSemantics(
        child: LayoutBuilder(
          builder: (c, box) {
            final w =
                width ?? (box.maxWidth.isFinite ? box.maxWidth : kHeatSheetW);
            // A cell is .84 of the pitch, so 26 columns end at 25.84 pitches:
            // dividing by that puts the last column on the right margin.
            final pitch = w / (kStreakWeeks - .16);
            // Axis text stops growing at 1.3x: the labels are ticks on a fixed
            // grid, and the semantics label carries the information.
            return MediaQuery.withClampedTextScaling(
              maxScaleFactor: 1.3,
              child: SizedBox(
                width: w,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _Months(grid.start, w, muted, streakLocaleOf(c)),
                    SizedBox(height: card ? 2 : 0),
                    CustomPaint(
                      size: Size(w, pitch * 7),
                      painter: _HeatPainter(
                        grid.levels,
                        card ? const {} : grid.kept,
                        pal,
                        pitch,
                      ),
                    ),
                    const SizedBox(height: S.x2),
                    _Legend(
                      pal,
                      pitch * .84,
                      muted,
                      card ? F.over : F.cap,
                      l?.streakLess ?? 'Less',
                      l?.streakMore ?? 'More',
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _HeatPainter extends CustomPainter implements GuidePlot {
  /// A placeholder shows one muted wave in the accent instead of the days.
  @override
  Color get guideLineColor => C.orange;

  final List<int> levels;
  final Set<int> kept;
  final List<Color> pal;
  final double pitch;
  const _HeatPainter(this.levels, this.kept, this.pal, this.pitch);

  @override
  void paint(Canvas canvas, Size size) {
    final cell = pitch * .84;
    final radius = Radius.circular(pitch * .16);
    final sw = pitch * .11 < 1 ? 1.0 : pitch * .11;
    final fill = Paint();
    final edge = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = sw
      ..color = pal[4];
    for (var d = 0; d < levels.length; d++) {
      final x = (d ~/ 7) * pitch, y = (d % 7) * pitch;
      if (kept.contains(d)) {
        // An empty cell with a level-4 outline: missed, but kept in the run.
        final r = RRect.fromRectAndRadius(
          Rect.fromLTWH(x + sw / 2, y + sw / 2, cell - sw, cell - sw),
          radius,
        );
        canvas.drawRRect(r, fill..color = pal[0]);
        canvas.drawRRect(r, edge);
      } else {
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(x, y, cell, cell), radius),
          fill..color = pal[levels[d]],
        );
      }
    }
  }

  @override
  bool shouldRepaint(_HeatPainter o) =>
      o.pitch != pitch ||
      !listEquals(o.levels, levels) ||
      !setEquals(o.kept, kept) ||
      !listEquals(o.pal, pal);
}

/// Month names over the first column whose Monday falls on day 1 to 7. Each
/// label may use the room up to the next one and scales down rather than
/// overlapping it at large text sizes.
class _Months extends StatelessWidget {
  final DateTime start;
  final double width;
  final Color color;
  final String code;
  const _Months(this.start, this.width, this.color, this.code);

  @override
  Widget build(BuildContext c) {
    final pitch = width / (kStreakWeeks - .16);
    final style = F.over.copyWith(
      color: color,
      fontWeight: FontWeight.w400,
      letterSpacing: 0,
    );
    final lefts = <double>[];
    final names = <String>[];
    for (var col = 0; col < kStreakWeeks; col++) {
      final monday = DateTime(start.year, start.month, start.day + col * 7);
      if (monday.day <= 7) {
        lefts.add(col * pitch);
        names.add(streakMonthName(code, monday));
      }
    }
    // A label too near the right edge is moved in, so it stays on the card.
    final flush = lefts.isNotEmpty && width - lefts.last < 3 * pitch;
    if (flush) lefts[lefts.length - 1] = width - 3 * pitch;
    return SizedBox(
      height: MediaQuery.textScalerOf(c).scale(14),
      child: Stack(
        children: [
          for (var i = 0; i < lefts.length; i++)
            Positioned(
              left: lefts[i],
              width: (i + 1 < lefts.length ? lefts[i + 1] : width) - lefts[i],
              top: 0,
              bottom: 0,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: flush && i == lefts.length - 1
                    ? Alignment.centerRight
                    : Alignment.centerLeft,
                child: Text(names[i], style: style, maxLines: 1),
              ),
            ),
        ],
      ),
    );
  }
}

/// "Less", five swatches, "More", right aligned. Not interactive.
class _Legend extends StatelessWidget {
  final List<Color> pal;
  final double sz;
  final Color color;
  final TextStyle base;
  final String less, more;
  const _Legend(this.pal, this.sz, this.color, this.base, this.less, this.more);

  @override
  Widget build(BuildContext c) {
    final style = base.copyWith(
      color: color,
      fontWeight: FontWeight.w400,
      letterSpacing: 0,
    );
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerRight,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(less, style: style, maxLines: 1),
          SizedBox(width: sz * .5),
          for (var i = 0; i < pal.length; i++) ...[
            if (i > 0) SizedBox(width: sz * .25),
            Container(
              width: sz,
              height: sz,
              decoration: BoxDecoration(
                color: pal[i],
                borderRadius: BorderRadius.all(Radius.circular(sz * .2)),
              ),
            ),
          ],
          SizedBox(width: sz * .5),
          Text(more, style: style, maxLines: 1),
        ],
      ),
    );
  }
}
