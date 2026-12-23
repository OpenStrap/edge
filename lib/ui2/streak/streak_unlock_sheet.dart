// streak_unlock_sheet.dart: the moment a new tier is earned.
//
// The content of the unlock sheet (the lead wires the modal route and the
// "shown once" gate; this widget has no Navigator calls). It plays the shared
// choreography on one clock (real ms, 3685 in total; Thunder's own clock is
// 2670): the unlit art, the tier's first action, build, signature moment,
// settle, the shield drawing on, the number rolling from n-1 to n (only the
// changed digits), "day streak", the 14-cell strip behind a glowing head, then
// Done and, 60 ms later, a soft Share. The art keeps looping after that.
//
// Tap on the animation jumps to the end. Reduce motion shows the final state at
// once and never starts a ticker. Haptics are plain HapticFeedback, per tier.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../grammar.dart';
import '../theme.dart';
import 'award/award_art.dart';
import 'award/award_core.dart';
import 'award/award_registry.dart';
import 'award_hero.dart';
import 'award_tier.dart';
import 'streak_heatmap.dart';
import 'streak_logic.dart';
import 'streak_strings.dart';

/// Where the unlock stands when the user taps to skip (real ms: past the
/// settle, the last idle key and the longest lag, so the cyclic loop is running).
const double _kSkipTo = 5200;

const double _authoredW = 338, _gap = 4;

class StreakUnlockSheet extends StatefulWidget {
  final AwardTier tier;

  /// The streak that earned the tier (the number rolls from days - 1).
  final int days;

  /// What comes after this tier; null at the top.
  final NextTier? next;
  final VoidCallback? onShare, onDone;

  /// Heat level (0..4) of each of the last 14 days, oldest first. Null lights
  /// every counted day at one level (a counted day, not a number of minutes).
  final List<int>? levels;

  const StreakUnlockSheet({
    super.key,
    required this.tier,
    required this.days,
    required this.next,
    this.onShare,
    this.onDone,
    this.levels,
  });

  @override
  State<StreakUnlockSheet> createState() => _StreakUnlockSheetState();
}

class _StreakUnlockSheetState extends State<StreakUnlockSheet>
    with SingleTickerProviderStateMixin {
  late final AwardArt _art = awardArtOf(widget.tier);
  late final double _total = _art.track.unlockMs;
  late final Ticker _ticker = createTicker(_tick);

  /// Art clock: every frame while the unlock runs, 30 fps afterwards.
  final ValueNotifier<double> _clock = ValueNotifier(0);

  /// UI clock, clamped to the end so the widgets stop rebuilding once settled.
  late final ValueNotifier<double> _ui = ValueNotifier(0);
  double _base = 0, _el = 0, _last = -1000;
  final Set<int> _fired = {};
  bool _started = false;

  List<(double, Future<void> Function())> get _haptics => switch (widget.tier) {
    AwardTier.spark => [
      (535, HapticFeedback.lightImpact),
      (1615, HapticFeedback.mediumImpact),
    ],
    AwardTier.fire => [
      (535, HapticFeedback.lightImpact),
      (1615, HapticFeedback.mediumImpact),
      (2215, HapticFeedback.selectionClick),
    ],
    AwardTier.thunder => [
      (600, HapticFeedback.heavyImpact),
      (720, HapticFeedback.lightImpact),
    ],
    AwardTier.comet => [
      (535, HapticFeedback.lightImpact),
      (1615, HapticFeedback.mediumImpact),
    ],
    AwardTier.phoenix => [(1615, HapticFeedback.mediumImpact)],
  };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!Motion.enabled(context)) {
      if (_ticker.isActive) _ticker.stop();
      _ui.value = _total;
    } else if (!_started || !_ticker.isActive) {
      // Motion came back after a reduce-motion stop part-way: join the idle
      // loop where a skip would, so the art catches up with the settled UI.
      if (_started) _base = _kSkipTo;
      _started = true;
      _ticker.start();
    }
  }

  void _tick(Duration e) {
    _el = e.inMicroseconds / 1000;
    final ms = _base + _el, hs = _haptics;
    for (var i = 0; i < hs.length; i++) {
      if (ms >= hs[i].$1 && _fired.add(i) && ms - hs[i].$1 < 250) hs[i].$2();
    }
    _ui.value = math.min(ms, _total);
    if (ms < _total || ms - _last >= Motion.awardFrame.inMilliseconds) {
      _last = ms;
      _clock.value = ms;
    }
  }

  void _skip() {
    if (!_ticker.isActive || _base + _el >= _total) return;
    _base = _kSkipTo - _el;
  }

  @override
  void dispose() {
    _ticker.dispose();
    _clock.dispose();
    _ui.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c), l = AppLocalizations.of(c);
    final reduce = !Motion.enabled(c), w = widget;
    final need = w.tier.days;
    final art = CustomPaint(
      painter: AwardPainter(
        art: _art,
        light: !p.dark,
        kind: AwardKind.unlock,
        warmth: lockWarmth(need - 1, need),
        reduce: reduce,
        stage: true,
        sheetLight: true,
        clock: reduce ? null : _clock,
      ),
    );
    // Sheet inset S.x5 on the sides and bottom (the top is the art's own headroom).
    return Padding(
      padding: const EdgeInsets.fromLTRB(S.x5, 0, S.x5, S.x5),
      // Scrolls only if it does not fit (a short screen), and then keeps Done and
      // Share reachable. Not primary: a scroll view that has nothing to scroll
      // must not take the sheet's swipe-down from it.
      child: SingleChildScrollView(
      primary: false,
      child: LayoutBuilder(
      builder: (c, box) {
        final aw = math.min(box.maxWidth, _authoredW),
            ah = aw * 377 / _authoredW,
            overlap = aw * 82 / _authoredW;
        return ValueListenableBuilder<double>(
          valueListenable: _ui,
          builder: (c, t, _) {
            final ui = reduce ? kAwardUiAll : awardUi(_art.track.clock(t));
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Semantics(
                  image: true,
                  label: streakTierA11y(l, w.tier, w.days),
                  child: ExcludeSemantics(
                    child: Pressable(
                      onTap: _ticker.isActive && t < _total ? _skip : null,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Align(
                            alignment: Alignment.topCenter,
                            heightFactor: (ah - overlap) / ah,
                            child: SizedBox(width: aw, height: ah, child: art),
                          ),
                          _NumberGroup(
                            days: w.days,
                            ui: ui,
                            p: p,
                            label: l?.streakUnit(w.days) ?? 'day streak',
                          ),
                          _Strip(
                            ui: ui,
                            p: p,
                            width: box.maxWidth,
                            days: w.days,
                            levels: w.levels,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (w.next != null)
                  Padding(
                    padding: const EdgeInsets.only(top: S.x3),
                    child: Opacity(
                      opacity: ui.strip,
                      child: Text(
                        l?.streakUnlockNext(
                              awardTierName(l, AwardTier.values[w.next!.tier]),
                              w.next!.need,
                            ) ??
                            'Next: ${awardTierName(l, AwardTier.values[w.next!.tier])} at ${w.next!.need} days',
                        style: F.cap.copyWith(color: p.ink2),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(top: S.x5),
                  child: _Rise(
                    a: ui.b1,
                    child: BigButton(
                      l?.actionDone ?? 'Done',
                      color: C.orange,
                      onTap: w.onDone,
                    ),
                  ),
                ),
                if (w.onShare != null)
                  Padding(
                    padding: const EdgeInsets.only(top: S.x3),
                    child: _Rise(
                      a: ui.b2,
                      child: BigButton(
                        l?.streakShare ?? 'Share',
                        icon: LucideIcons.share,
                        soft: true,
                        color: C.orange,
                        onTap: w.onShare,
                      ),
                    ),
                  ),
              ],
            );
          },
        );
      },
    ),
    ),
    );
  }
}

/// Fades and rises 10 px as [a] goes 0 to 1; not tappable until it is mostly there.
class _Rise extends StatelessWidget {
  final double a;
  final Widget child;
  const _Rise({required this.a, required this.child});

  @override
  Widget build(BuildContext c) => IgnorePointer(
    ignoring: a < .5,
    child: Opacity(
      opacity: a,
      child: Transform.translate(offset: Offset(0, 10 * (1 - a)), child: child),
    ),
  );
}

/// The number: only the digits that change roll (the old one drops out, the
/// new one drops in), dim to gold; "day streak" rises under it; the group
/// lifts 8 px once it has settled.
class _NumberGroup extends StatelessWidget {
  final int days;
  final AwardUi ui;
  final P p;
  final String label;
  const _NumberGroup({
    required this.days,
    required this.ui,
    required this.p,
    required this.label,
  });

  @override
  Widget build(BuildContext c) {
    final nw = '$days', od = '${days - 1}'.padLeft(nw.length);
    final dim = p.dark ? Award.numDimDk : Award.numDimLt,
        gold = p.dark ? Award.numGoldDk : p.on(C.orange);
    final col = Color.lerp(dim, gold, ui.num)!;
    final style = F.n48.copyWith(color: col);
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: Transform.translate(
        offset: Offset(0, ui.shift),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ExcludeSemantics(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                textDirection: TextDirection.ltr,
                children: [
                  for (var i = 0; i < nw.length; i++)
                    _Digit(
                      old: od[i].trim(),
                      now: nw[i],
                      roll: ui.roll,
                      style: style,
                    ),
                ],
              ),
            ),
            Opacity(
              opacity: ui.label,
              child: Transform.translate(
                offset: Offset(0, 6 * (1 - ui.label)),
                child: Text(label, style: F.head.copyWith(color: p.ink2)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Digit extends StatelessWidget {
  final String old, now;
  final double roll;
  final TextStyle style;
  const _Digit({
    required this.old,
    required this.now,
    required this.roll,
    required this.style,
  });

  @override
  Widget build(BuildContext c) {
    final changed = old != now;
    const travel = 36.0;
    final clear = style.copyWith(color: Colors.transparent);
    return ClipRect(
      child: Stack(
        children: [
          Text('0', style: clear), // tabular figures: every digit is this wide
          if (!changed) Text(now, style: style),
          if (changed && old.isNotEmpty)
            Transform.translate(
              offset: Offset(0, roll * travel),
              child: Text(
                old,
                style: style.copyWith(
                  color: style.color!.withValues(alpha: 1 - roll),
                ),
              ),
            ),
          if (changed)
            Transform.translate(
              offset: Offset(0, -(1 - roll) * travel),
              child: Text(
                now,
                style: style.copyWith(
                  color: style.color!.withValues(alpha: roll),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 14 cells, the last min(14, days) lit left to right behind a glowing head.
class _Strip extends StatelessWidget {
  final AwardUi ui;
  final P p;
  final double width;
  final int days;
  final List<int>? levels;
  const _Strip({
    required this.ui,
    required this.p,
    required this.width,
    required this.days,
    required this.levels,
  });

  @override
  Widget build(BuildContext c) {
    final pal = streakHeatPalette(p);
    final cw = (width - 13 * _gap) / 14,
        ch = cw * 14 / 20,
        pitch = cw + _gap,
        ln = math.min(14, days);
    final fill = ui.fill, head = fill * (ln + .6);
    return Padding(
      padding: const EdgeInsets.only(top: S.x4 + S.x1),
      child: Opacity(
        opacity: ui.strip,
        child: Transform.translate(
          offset: Offset(0, ui.shift),
          child: ExcludeSemantics(
            child: SizedBox(
              width: width,
              height: ch,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  for (var j = 0; j < 14; j++)
                    Positioned(
                      left: j * pitch,
                      child: () {
                        final lit = j >= 14 - ln,
                            jj = j - (14 - ln),
                            q = lit ? cl(head - jj) : 0.0;
                        final lv = lit
                            ? (levels != null && j < levels!.length
                                  ? levels![j].clamp(1, 4)
                                  : 3)
                            : 0;
                        return Transform.scale(
                          scale: 1 + .3 * math.sin(math.pi * cl(q)),
                          child: Container(
                            width: cw,
                            height: ch,
                            decoration: BoxDecoration(
                              color: q > 0
                                  ? Color.lerp(pal[0], pal[lv], eo(q))
                                  : pal[0],
                              borderRadius: BorderRadius.circular(R.sm / 2),
                            ),
                          ),
                        );
                      }(),
                    ),
                  if (fill > 0 && fill < .99)
                    Positioned(
                      left:
                          (14 - ln + math.min(ln.toDouble(), head)) * pitch +
                          cw * .35 -
                          15,
                      top: ch / 2 - 15,
                      child: Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            colors: [
                              Award.stripHead.withValues(
                                alpha: p.dark ? .95 : .76,
                              ),
                              Award.stripHeadEnd.withValues(
                                alpha: p.dark ? .45 : .36,
                              ),
                              Award.stripHeadEnd.withValues(alpha: 0),
                            ],
                            stops: const [0, .5, 1],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
