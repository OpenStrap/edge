import 'skeleton/async_section.dart';
// THE UX GRAMMAR
//
// Every card has a job. Cards are not decoration, and a screen that reaches
// for a card without being able to name which of the seven it is has not
// finished thinking.
//
//   A · Signal      one number, glanceable, lives in grids
//   B · Progress    something moving toward a goal
//   C · Trend       something changing over time
//   D · Insight     something the system noticed
//   E · Action      something the user should do
//   F · Status      something absent or uncertain
//   G · Deep dive   a gateway into serious data
//
// Plus the non-card primitives (rows, inline metrics, sections) and the
// widgets that encode the behavioural rules — Recommendation, GoalTrajectory,
// Observation, Consistency.
//
// Two rules the components enforce so screens cannot break them:
//
//   • ABSENCE IS A STATUS, NOT A DASH. There is no "empty" variant of Signal
//     or Trend. A metric with no value renders `StatusCard(what, why, fix:)`.
//     The audit found 102 bare `—` with no reason attached; the fix is that
//     the component that would draw one does not exist.
//   • EVERY TAP TARGET IS ≥ 44 pt. Not by convention — `Pressable` is the only
//     gesture primitive in lib/ui2 and `Scrubber` the only drag (the tokens
//     test enforces both, `Listener` included), and `Pressable` applies the
//     minimum itself. There is no longer an `expand: false` to opt out with,
//     and the golden sweep measures every Pressable in every case rather than
//     the five tabs of the shell.

import '../l10n/display_text.dart';
import '../l10n/app_localizations.dart';
import '../l10n/decimal_text.dart' show parseTypedNumber;
import '../l10n/presentation_text.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../data/journal_fields.dart' show formatMinuteOfDay;
import '../models/metric.dart';
import 'skeleton/unit_paint.dart' show GuideUnitMark;
import 'charts.dart';
import 'scroll_hint.dart';
import 'theme.dart';
import 'trend.dart';
import 'skeleton/guide_plot.dart' show GuideDecoration;

/// ── PRESSABLE ── the only gesture primitive in lib/ui2 ────────────────────
///
/// Guarantees a 44 pt minimum hit area regardless of how small the visual is,
/// and gates its own press feedback through [motion]. Everything tappable in
/// this library — cards, links, tabs, buttons — is built on it.
class Pressable extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;

  /// Screen-reader label. Required for anything whose child is not plain text
  /// (an icon-only control), optional otherwise.
  final String? semanticLabel;

  /// Runs again and again while the finger stays down (a stepper), until it
  /// says false. [onTap] stays the single press.
  final bool Function()? onHold;

  // There is no `expand: false`. It used to exist, documented as "the hit area
  // is still expanded via the parent's slop" — no such mechanism was ever in
  // this codebase, so what it actually did was drop the 44 pt minimum at seven
  // call sites: an 18 × 18 destructive delete, two 20-22 pt closes and a
  // screen's primary action among them. An opt-out nobody can audit is not a
  // guarantee, so the opt-out is gone and the seven visuals are unchanged —
  // only their hit boxes grew.

  const Pressable({
    super.key,
    required this.child,
    this.onTap,
    this.semanticLabel,
    this.onHold,
  });

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> {
  bool _down = false;
  bool _focused = false;
  Timer? _held;

  void _release([_]) {
    _held?.cancel();
    if (mounted && _down) setState(() => _down = false);
  }

  void _hold(_) {
    setState(() => _down = true);
    // The long press has already cancelled onTap: step now, or a press let go
    // before the first tick does nothing.
    if (widget.onHold?.call() != true) return;
    _held = Timer.periodic(Motion.fast, (_) {
      if (widget.onHold?.call() != true) _held?.cancel();
    });
  }

  @override
  void dispose() {
    _held?.cancel();
    super.dispose();
  }

  // Eligibility changes keep the child mounted; focus and press state do not.
  @override
  void didUpdateWidget(Pressable old) {
    super.didUpdateWidget(old);
    if (widget.onTap == null) { _focused = false; _down = false; _held?.cancel(); }
  }

  // The guide run (guides/guide_dim.dart) paints its dim or skeleton INSIDE the
  // component, so it moves with the content in every frame. The mark sits BELOW this
  // control's own Semantics: the first render object of a Pressable (what
  // `tester.getSemantics(find.byType(Pressable))` reads) stays its semantics node, so
  // a screen reader and the tree tests see exactly what they saw before guides.
  @override
  Widget build(BuildContext c) {
    Widget out = ConstrainedBox(
      constraints: const BoxConstraints(minWidth: S.tap, minHeight: S.tap),
      // widthFactor/heightFactor pin the Align to its child's size. Without
      // them Align fills every pixel it is offered, which turned each card
      // into a greedy box that ate the whole scroll view — caught by the
      // first golden, and invisible in any layout with a bounded parent.
      child: Align(
        alignment: Alignment.center,
        widthFactor: 1,
        heightFactor: 1,
        child: widget.child,
      ),
    );
    final enabled = widget.onTap != null;
    return Semantics(
      button: enabled ? true : null,
      label: widget.semanticLabel,
      // Enter/Space (ActivateIntent is bound to both by default) fire onTap, and
      // a ring shows while focus is keyboard-driven.
      child: GuideUnitMark(component: c, child: FocusableActionDetector(
        enabled: enabled,
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onTap?.call();
              return null;
            },
          ),
        },
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: R.rMd,
            border: _focused
                ? Border.all(color: P.of(c).ink, width: 2)
                : null,
          ),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapUp: enabled ? (_) => setState(() => _down = false) : null,
            onTapCancel: enabled ? () => setState(() => _down = false) : null,
            onLongPressStart: enabled && widget.onHold != null ? _hold : null,
            onLongPressEnd: enabled && widget.onHold != null ? _release : null,
            onLongPressCancel: enabled && widget.onHold != null ? _release : null,
            child: AnimatedScale(
              scale: _down ? .975 : 1,
              duration: motion(c, Motion.fast),
              child: out,
            ),
          ),
        ),
      ),
      ),
    );
  }
}

/// A sideways swipe as a shortcut for a previous and a next button that are on
/// the screen too: it says nothing to a screen reader because they do.
class Swipes extends StatelessWidget {
  final VoidCallback onPrevious, onNext;
  final Widget child;
  const Swipes(
      {super.key,
      required this.onPrevious,
      required this.onNext,
      required this.child});

  @override
  Widget build(BuildContext c) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onHorizontalDragEnd: (d) {
          final v = d.primaryVelocity ?? 0;
          if (v.abs() < 200) return;
          v > 0 ? onPrevious() : onNext();
        },
        child: child,
      );
}

/// ── PANNER ── a drag or pinch that moves content by the finger's travel ──
///
/// [Scrubber] maps the finger to a place on a strip; this moves something by
/// how far the fingers went — a photo inside its frame — and reports a pinch
/// as a scale since [onStart]. Same contract as the scrubber: the slider role
/// with [onIncrease]/[onDecrease], so the position can be stepped without a
/// drag, spoken via [value], plus [actions] for whatever else the gesture
/// does (zoom). Null [onMove] is an inert wrapper (nothing to move yet).
class Panner extends StatelessWidget {
  final VoidCallback? onStart;

  /// Finger travel since the last update, and the pinch scale since
  /// [onStart] (1 for a one-finger drag).
  final void Function(Offset delta, double scale)? onMove;

  final String label;
  final String? value, increasedValue, decreasedValue;
  final VoidCallback? onIncrease, onDecrease;
  final Map<CustomSemanticsAction, VoidCallback>? actions;
  final Widget child;

  const Panner({
    super.key,
    required this.label,
    required this.child,
    this.onStart,
    this.onMove,
    this.value,
    this.increasedValue,
    this.decreasedValue,
    this.onIncrease,
    this.onDecrease,
    this.actions,
  });

  @override
  Widget build(BuildContext c) {
    final move = onMove;
    if (move == null) return child;
    return Semantics(
      label: label,
      slider: true,
      value: value,
      increasedValue: increasedValue,
      decreasedValue: decreasedValue,
      onIncrease: onIncrease,
      onDecrease: onDecrease,
      customSemanticsActions: actions,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onScaleStart: (_) => onStart?.call(),
        onScaleUpdate: (e) => move(e.focalPointDelta, e.scale),
        child: child,
      ),
    );
  }
}

/// ── SCRUBBER ── the only continuous drag in lib/ui2 ───────────────────────
///
/// It lives here for the same reason [Pressable] does: a drag is a gesture, and
/// a gesture nobody can audit is a control somebody cannot reach. The hypnogram
/// scrub used to be a bare `Listener` on a screen — a precise drag along a
/// 110 pt strip, over a silent painter, with no discrete alternative at all, so
/// per-stage timing was unreachable without a pointer.
///
/// What this adds over the `Listener` it replaces: the slider role, so VoiceOver
/// and Switch Control expose increase/decrease and can walk it a step at a time;
/// [describe], so the position is spoken rather than only drawn; and a tap
/// anywhere on the strip that jumps straight there, which is the whole gesture
/// for anyone who cannot hold a drag steady.
class Scrubber extends StatelessWidget {
  /// 0…1 along the strip. Null means nothing has been placed yet.
  final double? value;
  final ValueChanged<double> onChanged;

  /// What the control IS — 'Hypnogram'.
  final String label;

  /// What the current position READS as — '03:12, light sleep'. This is the
  /// entire readout for a screen-reader user, so it says the value, not the
  /// fraction.
  final String Function(double) describe;

  /// One increase/decrease step. The default walks the strip in twenty moves,
  /// which is about a twenty-minute resolution on a night.
  final double step;

  /// Where an increase or a decrease lands, when that is not one [step] away:
  /// a strip with gaps would otherwise hold a screen reader at the first one.
  final double? up, down;

  final Widget child;

  /// PRESS AND HOLD instead of touch-and-drag, for a chart that sits inside a
  /// tappable card: a tap still opens the card, a hold reads a value, and
  /// [onEnd] fires when the finger lifts so the readout can go away.
  final bool hold;
  final VoidCallback? onEnd;

  const Scrubber({
    super.key,
    required this.value,
    required this.onChanged,
    required this.label,
    required this.describe,
    required this.child,
    this.step = .05,
    this.up,
    this.down,
    this.hold = false,
    this.onEnd,
  });

  @override
  Widget build(BuildContext c) {
    final v = value;
    // From nothing, increase enters at the start and decrease at the end —
    // either direction places the cursor rather than doing nothing.
    final up = this.up ?? ((v ?? -step) + step).clamp(0.0, 1.0);
    final down = this.down ?? ((v ?? 1 + step) - step).clamp(0.0, 1.0);
    // A local function so the heavy-work guard can follow the callback.
    void end() => onEnd?.call();
    return Semantics(
      label: label,
      slider: true,
      value: v == null
          ? (AppLocalizations.of(c)?.scrubberNothingSelected ??
                'Nothing selected')
          : describe(v),
      // Flutter requires both neighbours alongside a value, and it is right to:
      // they are what a screen reader reads as you step, so a slider that only
      // states where it IS gives no feedback for the action it just performed.
      increasedValue: describe(up),
      decreasedValue: describe(down),
      onIncrease: () => onChanged(up),
      onDecrease: () => onChanged(down),
      child: LayoutBuilder(
        builder: (_, box) {
          final w = box.maxWidth;
          void set(Offset o) =>
              onChanged(w <= 0 ? 0 : (o.dx / w).clamp(0.0, 1.0));
          if (hold) {
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onLongPressStart: (e) => set(e.localPosition),
              onLongPressMoveUpdate: (e) => set(e.localPosition),
              onLongPressEnd: (_) => end(),
              onLongPressCancel: end,
              child: child,
            );
          }
          // Decide dominance before accepting the arena: a diagonal move can
          // cross horizontal slop while still belonging to the page scroll.
          // Raw recognizers don't inherit the device's touch slop the way
          // GestureDetector does, so hand it over explicitly.
          final gs = MediaQuery.maybeGestureSettingsOf(c);
          return RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: {
              TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                () => TapGestureRecognizer(),
                (r) => r
                  ..gestureSettings = gs
                  ..onTapUp = (e) => set(e.localPosition),
              ),
              _ScrubDragRecognizer: GestureRecognizerFactoryWithHandlers<_ScrubDragRecognizer>(
                () => _ScrubDragRecognizer(),
                (r) {
                  r.gestureSettings = gs;
                  r.dragStartBehavior = DragStartBehavior.down;
                  r.onlyAcceptDragOnThreshold = true;
                  r.onStart = (e) => set(e.localPosition);
                  r.onUpdate = (e) => set(e.localPosition);
                  r.onEnd = (_) => end();
                  r.onCancel = end;
                },
              ),
              LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                () => LongPressGestureRecognizer(),
                (r) {
                  r.gestureSettings = gs;
                  r.onLongPressStart = (e) => set(e.localPosition);
                  r.onLongPressMoveUpdate = (e) => set(e.localPosition);
                  r.onLongPressEnd = (_) => end();
                  r.onLongPressCancel = end;
                }),
            },
            child: child,
          );
        },
      ),
    );
  }
}

/// Owns the pending pointer displacement; Flutter owns the drag after intent
/// is accepted. A long press uses its separate recognizer and stays free-axis.
class _ScrubDragRecognizer extends HorizontalDragGestureRecognizer {
  Offset _pending = Offset.zero;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _pending = Offset.zero;
    super.addAllowedPointer(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent) _pending += event.delta;
    if (event is PointerPanZoomUpdateEvent) _pending = event.pan;
    super.handleEvent(event);
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(PointerDeviceKind kind, double? slop,
  ) =>
      super.hasSufficientGlobalDistanceToAccept(kind, slop) &&
      _pending.dx.abs() > 1.5 * _pending.dy.abs();
}

/// One cell of a [ChartPanel]: a label and what the series reads at the shown
/// instant. A null [value] reads a dash — nothing was recorded there, and the
/// panel never fills it from a neighbour.
@immutable
class ChartPanelCell {
  final String label;

  /// The series colour: the swatch beside the label.
  final Color? color;
  final String? value;

  /// The value's own ink; the plain ink when null.
  final Color? valueColor;

  /// Keep the swatch's width when [color] is null, so a cell whose colour
  /// depends on its value does not rewrap its label between values.
  final bool reserveSwatch;
  const ChartPanelCell(this.label,
      {this.color, this.value, this.valueColor, this.reserveSwatch = false,
  });
}

/// ── CHART PANEL ── what a chart reads at one instant, always on screen ────
///
/// An inset box under the chart that is there at rest (`LATEST · <day>`, the
/// newest reading) and while a finger is on the chart (`SELECTED · <day>`), so
/// the chart never changes height under the thumb and nothing is readable only
/// while it is held. Every series is listed with its value at that instant; a
/// series with nothing there reads a dash — never a neighbour's value, never an
/// interpolation.
///
/// One semantic owner at a time. While a finger is on the chart the slider
/// ([Scrubber.describe]) speaks the whole selected reading, so the caption and
/// the cells are excluded. At rest the slider has nothing selected, so the
/// panel speaks the LATEST reading itself: the caption and every cell as one
/// `LATEST · <day>, label value, …` node. Either way each shown value is
/// spoken once. What the slider does not say is spoken here always: each of
/// [stats] as one `label value` node, and [onOpen] as an `Open <day>` button.
class ChartPanel extends StatelessWidget {
  /// The caption's time: a day or a clock time. Null reads a dash.
  final String? time;

  /// A finger is on the chart: SELECTED, with a border and caption in [color].
  final bool scrubbed;

  /// The series colour for the caption and the border while [scrubbed].
  final Color color;

  /// The series read at [time]. A single cell is drawn large.
  final List<ChartPanelCell> cells;

  /// Summary figures of that one series (a 7-day average), spoken `label value`.
  final List<ChartPanelCell> stats;

  /// Every [time] the panel can show. The caption reserves the height of the
  /// tallest of them, so a scrub never reflows the panel.
  final List<String> timeSpan;

  /// Opens the shown day; null on a day with no value, and then the panel
  /// offers nothing to press and draws no chevron. When it is set the panel
  /// ends its value line in a chevron.
  final VoidCallback? onOpen;
  final String? openLabel;

  /// An optional small line under the cells (which devices fed the shown day).
  /// Never spoken on its own: at rest it ends the resting reading; while
  /// scrubbed the slider owns it.
  final String? note;

  /// Keep the note's line height even when [note] is empty, so the panel does
  /// not change size between days with and without one.
  final bool reserveNote;

  const ChartPanel({
    super.key,
    required this.time,
    required this.scrubbed,
    required this.color,
    required this.cells,
    this.stats = const [],
    this.timeSpan = const [],
    this.onOpen,
    this.openLabel,
    this.note,
    this.reserveNote = false,
  });

  static const panelKey = ValueKey('chart-panel');
  static const captionKey = ValueKey('chart-panel-caption');
  static const valueKey = ValueKey('chart-panel-value');
  static const noteKey = ValueKey('chart-panel-note');
  static const absent = '—';

  /// The tallest caption of a span, per (span, width, style, scale, direction,
  /// strings): measured once, not on every pointer move.
  static final _captionHeights = <Object, double>{};

  static const _border = 1.5;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final big = cells.length == 1;
    // Container counts the border as padding; take it off so a scrub moves
    // nothing inside the panel.
    final inset = scrubbed ? _border : 0.0;
    final panel = Container(
      key: panelKey,
      decoration: BoxDecoration(
        color: p.card2,
        borderRadius: R.rMd,
        border: scrubbed ? Border.all(color: color, width: _border) : null,
      ),
      padding: EdgeInsets.symmetric(
          horizontal: S.x3 - inset, vertical: S.x2 - inset,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            container: !scrubbed,
            label: scrubbed ? null : _reading(c),
            child: ExcludeSemantics(child: _caption(c, p)),
          ),
          const SizedBox(height: S.x1),
          _withOpenMark(
            c,
            p,
            big: big,
            child: _equal(c, [
              for (final x in cells)
                ExcludeSemantics(child: _cell(c, p, x, big: big)),
            ]),
          ),
          if (stats.isNotEmpty) ...[
            const SizedBox(height: S.x2),
            _equal(c, [
              for (final x in stats)
                KeyedSubtree(
                  key: ValueKey('chart-panel-stat:${x.label}'),
                  child: Semantics(
                    container: true,
                    label: '${x.label} ${x.value ?? _none(c)}',
                    child: ExcludeSemantics(child: _cell(c, p, x)),
                  ),
                ),
            ]),
          ],
          if (reserveNote || (note ?? '').isNotEmpty) ...[
            const SizedBox(height: S.x1),
            ExcludeSemantics(
              child: Text(
                (note ?? '').isEmpty ? ' ' : note!,
                key: noteKey,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: F.over.copyWith(color: p.ink3),
              ),
            ),
          ],
        ],
      ),
    );
    if (onOpen == null) return panel;
    return Semantics(
      container: true,
      button: true,
      label: openLabel,
      onTap: onOpen,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onOpen,
        child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: S.tap), child: panel,
        ),
      ),
    );
  }

  /// What a screen reader says for a value that was not recorded.
  static String _none(BuildContext c) =>
      AppLocalizations.of(c)?.metricDetailNoRecordLabel ?? 'No record';

  /// The resting reading as one sentence: the caption, then each cell.
  String _reading(BuildContext c) {
    final l = AppLocalizations.of(c);
    final none = _none(c);
    final reading = [
      '${l?.chartPanelLatest ?? 'LATEST'} · ${time ?? absent}',
      for (final x in cells) '${x.label} ${x.value ?? none}',
    ].join(', ');
    return (note ?? '').isEmpty ? reading : '$reading · $note';
  }

  Widget _caption(BuildContext c, P p) {
    final l = AppLocalizations.of(c);
    final latest = l?.chartPanelLatest ?? 'LATEST';
    final selected = l?.chartPanelSelected ?? 'SELECTED';
    final measure = F.over.copyWith(fontWeight: FontWeight.w700);
    final style = measure.copyWith(color: scrubbed ? color : p.ink2);
    final scaler = MediaQuery.textScalerOf(c);
    final dir = Directionality.of(c);
    final now = time ?? absent;
    return LayoutBuilder(builder: (_, box) {
      double tallest(Iterable<String> times) {
        var h = 0.0;
        for (final mode in [latest, selected]) {
          for (final at in times) {
            final tp = TextPainter(
              text: TextSpan(text: '$mode · $at', style: measure),
              textDirection: dir,
              textScaler: scaler,
            )..layout(maxWidth: box.maxWidth);
            h = math.max(h, tp.height);
            tp.dispose();
          }
        }
        return h;
      }

      final key = (
        measure, scaler, box.maxWidth, dir, '$latest|$selected',
        Object.hashAll(timeSpan), timeSpan.length,
        );
      var height = _captionHeights[key];
      if (height == null) {
        height = tallest(timeSpan);
        if (_captionHeights.length > 64) _captionHeights.clear();
        _captionHeights[key] = height;
      }
      // A caption the span does not hold is measured alone.
      if (!timeSpan.contains(now)) height = math.max(height, tallest([now]));
      return ConstrainedBox(
        constraints: BoxConstraints(minHeight: height),
        child: Text('${scrubbed ? selected : latest} · $now',
            key: captionKey, style: style,
          ),
      );
    },
    );
  }

  /// The cells with a chevron at the trailing edge, centred on the value line,
  /// when the day opens. A panel that offers to open ([openLabel]) keeps the
  /// chevron's width on a day that cannot, so scrubbing onto a gap day never
  /// rewraps a label or changes the height. The chevron is only a picture:
  /// the panel already speaks `Open <day>`.
  Widget _withOpenMark(BuildContext c, P p,
      {required bool big, required Widget child,
  }) {
    if (onOpen == null && openLabel == null) return child;
    const size = 18.0;
    final tp = TextPainter(
      text: TextSpan(
          text: absent,
          style: (big ? F.n34 : F.cap).copyWith(
              fontWeight: big ? FontWeight.w700 : FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
      textDirection: Directionality.of(c),
      textScaler: MediaQuery.textScalerOf(c),
    )..layout();
    final line = tp.height;
    tp.dispose();
    final rtl = Directionality.of(c) == TextDirection.rtl;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(child: child),
        const SizedBox(width: S.x2),
        SizedBox(
          width: size,
          height: line,
          child: onOpen == null
              ? null
              : OverflowBox(
                  minHeight: size,
                  maxHeight: size,
                  child: ExcludeSemantics(
                    child: Icon(
                        rtl ? LucideIcons.chevronLeft : LucideIcons.chevronRight,
                        size: size,
                        color: p.ink3,
                    ),
                  ),
                ),
        ),
      ],
    );
  }

  /// Equal-width cells: one row when they fit, wrapped when they do not.
  Widget _equal(BuildContext c, List<Widget> items) {
    if (items.isEmpty) return const SizedBox.shrink();
    final scale = math.max(1.0, MediaQuery.textScalerOf(c).scale(1));
    const gap = S.x3;
    final minW = 92.0 * scale;
    return LayoutBuilder(builder: (_, box) {
      final w = box.maxWidth;
      final cols = w.isFinite
          ? ((w + gap) / (minW + gap)).floor().clamp(1, items.length)
          : items.length;
      final cellW = w.isFinite ? ((w - gap * (cols - 1)) / cols) - .01 : minW;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var r = 0; r * cols < items.length; r++) ...[
            if (r > 0) const SizedBox(height: S.x2),
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var k = 0; k < cols; k++) ...[
                    if (k > 0) const SizedBox(width: gap),
                    SizedBox(
                        width: cellW,
                        child: r * cols + k < items.length
                            ? items[r * cols + k]
                            : null,
                      ),
                  ],
                ],
              ),
            ),
          ],
        ],
      );
    },
    );
  }

  Widget _cell(BuildContext c, P p, ChartPanelCell cell, {bool big = false}) {
    final present = cell.value != null;
    final style = (big ? F.n34 : F.cap).copyWith(
        color: present ? (cell.valueColor ?? p.ink) : p.ink3,
        fontWeight: big ? FontWeight.w700 : FontWeight.w600,
        fontFeatures: const [FontFeature.tabularFigures()],
    );
    // A dash is as tall as a number, so a gap does not shorten the panel.
    final tp = TextPainter(
      text: TextSpan(text: absent, style: style),
      textDirection: Directionality.of(c),
      textScaler: MediaQuery.textScalerOf(c),
    )..layout();
    final height = tp.height;
    tp.dispose();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (cell.color != null || cell.reserveSwatch) ...[
            Padding(
              padding: const EdgeInsets.only(top: 2.5),
              child: SizedBox(
                width: 9,
                height: 9,
                child: cell.color == null
                    ? null
                    : DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: cell.color,
                          border: Border.all(color: p.line, width: .5),
                        ),
                      ),
              ),
            ),
            const SizedBox(width: S.x1),
          ],
          // A label is a constant, so it wraps rather than clipping.
          Expanded(
            child: Text(cell.label,
                style: F.over.copyWith(
                    color: p.ink3, fontWeight: FontWeight.w600,
                ),
              ),
          ),
        ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: height),
            child: Row(key: big ? valueKey : null, children: [
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(cell.value ?? absent, maxLines: 1, style: style,
                    ),
                ),
              ),
            ],
            ),
          ),
        ),
      ],
    );
  }
}

/// The base card surface. Elevation, not outline.
class Surface extends StatelessWidget {
  final Widget child;
  final EdgeInsets pad;
  final VoidCallback? onTap;
  final Color? color;
  final int elevation;
  final String? semanticLabel;

  const Surface({
    super.key,
    required this.child,
    this.pad = const EdgeInsets.all(S.x4),
    this.onTap,
    this.color,
    this.elevation = 1,
    this.semanticLabel,
  });

  // The guide mark is INSIDE the Pressable (around the card), never outside it: the
  // Surface's first render object stays the Pressable's semantics node, as before guides.
  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Pressable(
      onTap: onTap,
      semanticLabel: semanticLabel,
      child: GuideUnitMark(component: c, child: Container(
        width: double.infinity,
        padding: pad,
        decoration: BoxDecoration(
          color: color ?? p.card,
          borderRadius: R.rLg,
          boxShadow: p.el(elevation),
        ),
        child: child,
      ),
      ),
    );
  }
}

/// A decorated box that is ONE guide unit, though it is not a [Surface]: a guide run
/// dims it, or draws its placeholders, as a whole, so the dim reaches the edges of
/// the drawn box (decoration and padding) and nothing inside is dimmed a second time.
/// With [card] true it counts as a card of the page (the guide's three-card window);
/// without, it is a plain unit (the day selector bar). With no guide running it is a
/// plain proxy: no pixel, layout or semantics change.
class GuideBox extends StatelessWidget {
  final bool card;
  final Widget child;
  const GuideBox({super.key, this.card = false, required this.child});

  @override
  Widget build(BuildContext c) => GuideUnitMark(component: c, child: child);
}

/// Full-width section. Whitespace separates concepts, not borders.
class Section extends StatelessWidget {
  final bool wrapTitle;
  final String title;
  final String? action;
  final Widget child;
  final VoidCallback? onAction;

  const Section(
    this.title,
    this.child, {
    super.key,
    this.action,
    this.onAction,
    this.wrapTitle = false,
  });

  @override
  Widget build(BuildContext c) => GuideUnitMark(component: c, child: _section(c));

  Widget _section(BuildContext c) {
    final p = P.of(c);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(S.x1, S.x5, S.x1, S.x2),
          child: LayoutBuilder(builder: (c, box) => Row(
            // spaceBetween owns the gap, so the action sits on the right edge
            // however short the title is. Previously the title was Expanded
            // and the action Flexible — both default to flex: 1, so they split
            // the row 50/50 and the action started at the midpoint instead of
            // being anchored. Making the action a plain child fixes the anchor
            // but overflows on a long title, so the TITLE is the half that
            // gives: Flexible, two lines, ellipsised.
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text(
                  title,
                  style: F.head.copyWith(color: p.ink),
                  maxLines: wrapTitle ? null : 2,
                  overflow: wrapTitle
                      ? TextOverflow.visible
                      : TextOverflow.ellipsis,
                ),
              ),
              if (action != null)
                // Not flex: two flex halves capped the title at 50% even
                // beside a short action.
                ConstrainedBox(
                  constraints: BoxConstraints(
                      maxWidth: box.maxWidth * .45),
                  child: Pressable(
                    onTap: onAction,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: S.x2),
                      child: Text(
                        action!,
                        style: F.cap.copyWith(
                          color: p.on(C.blue),
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ),
            ],
          )),
        ),
        child,
      ],
    );
  }
}

// ══════════════════ A · SIGNAL ══════════════════
/// One number. Glanceable. Lives in grids.
class SignalCard extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String label, value, unit, sub;

  final VoidCallback? onTap;

  /// A small dial in the header row's slack — steps is the only caller today,
  /// showing progress toward its goal without a second card. It brings its own
  /// loading boundary: the card's fade covers the figures only.
  final Widget? trailing;

  /// A figure that can still move (the night is still settling): the value is
  /// drawn grey, as a provisional ring is.
  final bool muted;

  /// The load model's section this figure belongs to.
  final Object? section;

  const SignalCard(
    this.icon,
    this.color,
    this.label,
    this.value, {
    super.key,
    this.unit = '',
    this.sub = '',
    this.onTap,
    this.trailing,
    this.muted = false,
    this.section,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final waiting = section != null && Shown.waiting(c, section!);
    return Surface(
      onTap: waiting ? null : onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: p.on(color)),
              const SizedBox(width: S.x2),
              Expanded(
                child: Text(
                  label,
                  style: F.cap.copyWith(color: p.ink2),
                  // Two: a half-width tile cannot hold "Frecuencia
                  // respiratoria" on one.
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              ?trailing,
            ],
          ),
          const SizedBox(height: S.x3),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: AlignmentDirectional.centerStart,
                  child: Slow(section: section,
                    child: Figure(
                    value,
                    style: F.n24.copyWith(color: muted ? p.ink3 : p.ink),
                    maxLines: 1,
                  ),
                  ),
                ),
              ),
              if (unit.isNotEmpty) ...[
                const SizedBox(width: S.x1),
                Text(uiText(c, unit), style: F.cap.copyWith(color: p.ink3)),
              ],
            ],
          ),
          if (sub.isNotEmpty) ...[
            const SizedBox(height: S.x1),
            Slow(section: section,
              child: Figure(
              sub,
              style: F.over.copyWith(color: p.ink3),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            ),
          ],
        ],
      ),
    );
  }
}

// ══════════════════ B · PROGRESS ══════════════════
/// Something moving toward a goal. Current → target.
class ProgressCard extends StatelessWidget {
  final String label, value, target;
  final double frac;
  final Color color;
  final IconData? icon;

  const ProgressCard(
    this.label,
    this.value,
    this.target,
    this.frac,
    this.color, {
    super.key,
    this.icon,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final amount = Wrap(
      spacing: S.x2,
      children: [
        Text(
          value,
          style: F.cap.copyWith(color: p.ink, fontWeight: FontWeight.w600),
        ),
        Text(target, style: F.cap.copyWith(color: p.ink3)),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Label and amount share a line until the text scale makes that a choice
        // between truncating a measurement and growing the card. `1h 38m / of
        // 2h 00m` overflowed by 262 px at 3× — and by 105 px with the golden's
        // own two-character fixture, which is how it shipped.
        if (bigText(c))
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (icon != null) ...[
                    Icon(icon, size: 15, color: p.on(color)),
                    const SizedBox(width: S.x2),
                  ],
                  Expanded(
                    child: Text(label, style: F.cap.copyWith(color: p.ink2)),
                  ),
                ],
              ),
              const SizedBox(height: S.x1),
              amount,
            ],
          )
        else
          Row(
            children: [
              if (icon != null) ...[
                Icon(icon, size: 15, color: p.on(color)),
                const SizedBox(width: S.x2),
              ],
              Expanded(
                child: Text(label, style: F.cap.copyWith(color: p.ink2)),
              ),
              amount,
            ],
          ),
        const SizedBox(height: S.x2),
        _Bar(frac: frac, color: color),
      ],
    );
  }
}

/// The one progress bar. Everything with a fraction uses it. A null [frac]
/// is the moving bar of work under way with no fraction to show yet.
class _Bar extends StatelessWidget {
  final double? frac;
  final Color color;
  final double height;
  const _Bar({required this.frac, required this.color, this.height = 8});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return ClipRRect(
      borderRadius: R.rPill,
      child: LinearProgressIndicator(
        value: frac?.clamp(0, 1),
        minHeight: height,
        backgroundColor: p.track,
        valueColor: AlwaysStoppedAnimation(p.on(color)),
      ),
    );
  }
}

/// The one progress bar, for screens outside this file. A function, not a
/// widget, so the bar stays one class and the loading baseline keeps its row.
Widget progressBar({
  required double? frac,
  required Color color,
  double height = 8,
}) => _Bar(frac: frac, color: color, height: height);

// ══════════════════ C · TREND ══════════════════
/// Something changing. Value → context → direction.
///
/// Given a [band] and the [latest] reading it is the shared trend header: the
/// value, a word ("Normal for you" / "Above usual" / "Below usual"), an arrow,
/// the difference from usual, and a sparkline drawn over the band on an axis
/// scaled to it, so a calm month looks calm. Without one it is the plain card:
/// [delta] and [window] as the caller wrote them.
///
/// With [dayOf], pressing and holding the sparkline reads the day under the
/// finger in place of [window]; a tap still opens [onTap].
class TrendCard extends StatefulWidget {
  final String label, value, unit, delta, window;
  final bool up;

  /// Whether the move is good news — or NULL when there is nothing to compare
  /// against. Null draws no arrow and passes no judgement: the card states
  /// [delta] as the caller wrote it ("no baseline") and stops there. Unused
  /// when a [band] is given; the band decides.
  final bool? good;

  /// DENSE — see [MetricRow.series].
  final List<double?> series;
  final Color color;
  final VoidCallback? onTap;

  /// Your usual range. Non-null switches the card to the verdict header.
  final UsualRange? band;

  /// The reading judged against [band] — the number [value] prints.
  final double? latest;

  /// Null for a metric with no better direction.
  final bool? higherBetter;

  /// How a raw number in this metric prints, without its unit.
  final String Function(double)? format;

  /// The day a series slot stands for, for the press-and-hold readout.
  final String Function(int slot)? dayOf;

  const TrendCard(
    this.label,
    this.value,
    this.unit,
    this.delta,
    this.window,
    this.series,
    this.color, {
    super.key,
    this.up = false,
    this.good = true,
    this.onTap,
    this.band,
    this.latest,
    this.higherBetter = true,
    this.format,
    this.dayOf,
  });

  @override
  State<TrendCard> createState() => _TrendCardState();
}

class _TrendCardState extends State<TrendCard> {
  int? _held;

  String _fmt(double v) => widget.format?.call(v) ?? axisFixedOrInt(v);

  @override
  Widget build(BuildContext c) {
    final w = widget;
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final displayUnit = uiText(c, w.unit);
    final u = displayUnit.isEmpty ? '' : ' $displayUnit';
    final band = w.latest == null ? null : w.band;
    final side = band?.side(w.latest!);
    final verdictDetail = band == null
        ? ''
        : vsUsualText(
            l,
            '${signed(w.latest! - band.usual, _fmt((w.latest! - band.usual).abs()))}$u',
            '${_fmt(band.usual)}$u',
          );
    final j = band == null ? w.good : null;
    // The arrow says which WAY, the colour says whether that is good news, and
    // those are independent: "HRV down" and "resting heart rate down" draw the
    // same arrow in different hues. Hue alone is not a channel, so the reading
    // goes in the label too.
    //
    // With no baseline there is no way and no news — an arrow and a hue would
    // both be inventions, so neither is drawn and the label says nothing about
    // better or worse.
    final dir = j == null ? p.ink3 : p.on(j ? C.green : C.orange);
    final judgement = band != null
        ? '${usualWord(l, side!)}, $verdictDetail'
        : (j == null
            ? ''
            : uiText(c, j ? 'an improvement' : 'worse than usual'));
    final change = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (j != null) ...[
          Icon(
            w.up ? LucideIcons.arrowUpRight : LucideIcons.arrowDownRight,
            size: 14,
            color: dir,
          ),
          const SizedBox(width: S.x1),
        ],
        Flexible(
          child: Text(
            w.delta,
            style: F.cap.copyWith(color: dir, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
    final held = _held;
    final heldValue =
        held == null || held >= w.series.length ? null : w.series[held];
    final small = held == null || w.dayOf == null
        ? w.window
        : '${w.dayOf!(held)} · ${heldValue == null ? (l?.metricDetailNoRecordLabel ?? 'No record') : '${_fmt(heldValue)}$u'}';

    final vals = [
      for (final v in w.series)
        if (v != null && v.isFinite) v,
    ];
    final axis = band?.axis(vals, format: _fmt);
    final ink = p.on(w.color);
    Widget plot = Stack(fit: StackFit.expand, children: [
      if (band != null && axis != null)
        BandLayer(band, axis, p.wash(w.color)),
      CustomPaint(
        size: Size.infinite,
        // No `dotInk` when there is no band: `dots` is off then, and the
        // knockout colour is only ever read inside the head-dot branch.
        painter: LineChart(w.series, ink,
            fill: false,
            dots: band != null,
            dotInk: p.card,
            axis: axis,
            selectedX: held == null || w.series.length < 2
                ? null
                : held / (w.series.length - 1),
          ),
      ),
    ],
    );
    if (w.dayOf != null && w.series.length > 1) {
      // Excluded from semantics: the card's own label carries the summary and
      // the card is a button into the metric screen, whose chart is the
      // screen-reader slider.
      plot = ExcludeSemantics(
        child: Scrubber(
          hold: true,
          value: held == null ? null : held / (w.series.length - 1),
          step: 1 / (w.series.length - 1),
          label: w.label,
          describe: (v) => '',
          onChanged: (v) {
            final slot = (v * (w.series.length - 1)).round();
            if (slot != _held) setState(() => _held = slot);
          },
          onEnd: () => setState(() => _held = null),
          child: plot,
        ),
      );
    }

    return Surface(
      onTap: w.onTap,
      semanticLabel:
          '${w.label}, ${w.value} $displayUnit${band == null && w.delta.isNotEmpty ? ', ${w.delta}' : ''} ${w.window}${judgement.isEmpty ? '' : ', $judgement'}'
              .trim(),
      child: ExcludeSemantics(child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(w.label, style: F.cap.copyWith(color: p.ink2)),
          const SizedBox(height: S.x2),
          // A realistic value — `7h 42m`, not the two characters the golden used
          // to pass on — pushed the delta and its arrow clean off the card: 202 px
          // at 2×, 458 at 3×. Above the restack point the change moves to its own
          // run rather than off the edge.
          if (bigText(c))
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.end,
              spacing: S.x2,
              runSpacing: S.x1,
              children: [
                Text(w.value, style: F.n34.copyWith(color: p.ink)),
                Text(displayUnit, style: F.cap.copyWith(color: p.ink3)),
                if (band == null) change,
              ],
            )
          else
            // The value and the change share a line only when both fit, the
            // change at the end; otherwise the change takes the next run, and
            // the value is cut only when it is wider than the whole card. A
            // Row could not say that: the value, a Spacer and the change were
            // three flex peers, so each got a third of the line and `8h 32m`
            // read `8h 3…` with room beside it. (`unit` was once Expanded for
            // the same shove, and split the line 50/50.) Full width, or
            // spaceBetween has no room to push into.
            SizedBox(
              width: double.infinity,
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.end,
                spacing: S.x2,
                runSpacing: S.x1,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Flexible(
                        child: Text(
                          w.value,
                          style: F.n34.copyWith(color: p.ink),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (displayUnit.isNotEmpty) ...[
                        const SizedBox(width: S.x1),
                        Text(displayUnit, style: F.cap.copyWith(color: p.ink3)),
                      ],
                    ],
                  ),
                  // An empty change is still a line tall: beside a full-width
                  // value it would take a blank run of its own.
                  if (band == null && (j != null || w.delta.isNotEmpty)) change,
                ],
              ),
            ),
          if (band != null) ...[
            const SizedBox(height: S.x1),
            ReadingVerdict(
              side: side!,
              detail: verdictDetail,
              higherBetter: w.higherBetter,
            ),
          ],
          const SizedBox(height: S.x1),
          Text(small, style: F.over.copyWith(color: p.ink3)),
          const SizedBox(height: S.x4),
          SizedBox(height: 64, child: plot),
        ],
      )),
    );
  }
}

// ══════════════════ D · INSIGHT ══════════════════
/// Something the system noticed. Recommendation → reason → action.
class InsightCard extends StatelessWidget {
  final String headline, reason, action;
  final IconData icon;
  final Color color;

  const InsightCard(
    this.headline,
    this.reason, {
    super.key,
    this.action = '',
    this.icon = LucideIcons.sparkles,
    this.color = C.blue,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final ink = p.on(color);
    return Surface(
      color: p.wash(color, strength: .65),
      elevation: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: p.wash(color),
                  borderRadius: R.rSm,
                ),
                child: Icon(icon, size: 16, color: ink),
              ),
              const SizedBox(width: S.x3),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      headline,
                      style: F.body.copyWith(
                        color: p.ink,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: S.x1),
                    Text(
                      reason,
                      style: F.cap.copyWith(color: p.ink2, height: 1.5),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (action.isNotEmpty) ...[
            const SizedBox(height: S.x2),
            Padding(
              padding: const EdgeInsets.only(left: S.x10 + S.x1),
              child: _Cta(action, ink),
            ),
          ],
        ],
      ),
    );
  }
}

/// The "do the thing →" affordance. Always a label plus an arrow, never an
/// arrow alone.
class _Cta extends StatelessWidget {
  final String label;
  final Color color;

  /// The arrow is the promise that this goes somewhere. A `StatusCard` whose
  /// fix is advice ("Wear the band overnight") has nothing to tap, so it gets
  /// the emphasis without the arrow — 60% of cards were drawing a dead link.
  final bool arrow;
  const _Cta(this.label, this.color, {this.arrow = true});

  @override
  Widget build(BuildContext c) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Flexible(
        child: Text(
          label,
          style: F.cap.copyWith(color: color, fontWeight: FontWeight.w600),
        ),
      ),
      if (arrow) ...[
        const SizedBox(width: S.x1),
        Icon(LucideIcons.arrowRight, size: 13, color: color),
      ],
    ],
  );
}

// ══════════════════ E · ACTION ══════════════════
/// Something the user should do.
class ActionCard extends StatelessWidget {
  final String title, meta, cta;
  final IconData icon;
  final Color color;
  final VoidCallback? onTap;

  /// Replaces the [icon] tile, for a card whose subject has a picture of its
  /// own (the athlete type emblem).
  final Widget? leading;

  const ActionCard(
    this.title,
    this.meta,
    this.cta,
    this.icon,
    this.color, {
    super.key,
    this.onTap,
    this.leading,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    // A long button label on slightly enlarged text restacks too: beside it
    // the title column gets so narrow that words split.
    // ponytail: length heuristic; measure with TextPainter if it misfires
    final wide = bigText(c) ||
        (cta.length > 10 && MediaQuery.textScalerOf(c).scale(1) > 1.15);
    // The CTA is never Flexible: it is a button label, and a clipped one reads
    // as a different word. Below the restack point it wins the row against the
    // title, which is the right loser; above it, it takes its own line.
    final badge = Container(
      padding: const EdgeInsets.symmetric(horizontal: S.x3, vertical: S.x2),
      decoration: BoxDecoration(
          color: onTap == null ? p.card2 : p.fill(color), borderRadius: R.rSm),
      child: Text(
        cta,
        style: F.cap.copyWith(
            color: onTap == null ? p.ink3 : p.inkOnFill,
            fontWeight: FontWeight.w600),
      ),
    );
    final head = Row(
      children: [
        leading ??
            Container(
              width: S.tap,
              height: S.tap,
              alignment: Alignment.center,
              decoration:
                  BoxDecoration(color: p.wash(color), borderRadius: R.rMd),
              child: Icon(icon, size: 20, color: p.on(color)),
            ),
        const SizedBox(width: S.x3),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: F.body.copyWith(
                  color: p.ink,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(meta, style: F.cap.copyWith(color: p.ink3)),
            ],
          ),
        ),
        if (!wide) ...[const SizedBox(width: S.x3), badge],
      ],
    );
    return Surface(
      onTap: onTap,
      child: !wide
          ? head
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                head,
                const SizedBox(height: S.x3),
                Align(alignment: Alignment.centerLeft, child: badge),
              ],
            ),
    );
  }
}

// ══════════════════ F · STATUS ══════════════════

/// How much of the window a gap has to swallow before it is allowed to be the
/// reason. An hour: a radio hiccup or a shower is not why a night went
/// unscored, and offering one as the cause is the false diagnosis with an
/// unactionable fix that costs more trust than the bare absence did.
///
/// The WINDOW does the rest of the work — it decides WHERE a gap has to fall,
/// which is the part that separates "on the charger all night" from "took it
/// off at lunch". A proportional gate on top of it reads well and is wrong:
/// the night window is deliberately wide enough to hold any bedtime, so a
/// third of it is nearly five hours, and the ordinary three-hour charge that
/// really did cost the night would be thrown away for being too short.
const int _kGapMinSec = 60 * 60;

/// THE MEASURED REASON A METRIC IS MISSING, when the wear record holds one.
///
/// [wear] is one or two `getDayWear` maps — two when the window crosses
/// midnight, because a night's gap starts on the evening BEFORE the day it is
/// filed under. Touching off-stretches are joined across that seam first, or a
/// band off from 11:20 PM to 2:14 AM would be two sub-threshold gaps meeting at
/// midnight instead of the one three-hour hole it was.
///
/// Each map's `segments` are `{on, start, end, len_min}`
/// over the OBSERVABLE day, so the leading and trailing holes are on the list
/// too — a night whose records begin at 9 am really does carry its 00:00–09:00
/// gap. Reads as a wear MEASUREMENT only when the key is there: an ABSENT
/// `segments` is "we never looked", and `[]` from an older bundle is not
/// "the band was never off your wrist" either, so both return null.
///
/// [fromSec]/[toSec] are the window the missing metric was read from. The gap
/// has to be the one that plausibly explains THAT window — a hole at 3 pm says
/// nothing about a night — and when none does, this returns null and the caller
/// says nothing extra rather than reaching for the nearest gap it can find.
String? wearGapWhy(
  List<Map<String, dynamic>?> wear, {
  required int fromSec,
  required int toSec,
}) {
  if (toSec <= fromSec) return null;
  final off = <List<int>>[];
  for (final w in wear) {
    final segs = w?['segments'];
    if (segs is! List) continue;
    for (final s in segs) {
      if (s is! Map || s['on'] != false) continue;
      final a = (s['start'] as num?)?.toInt(), b = (s['end'] as num?)?.toInt();
      if (a != null && b != null && b > a) off.add([a, b]);
    }
  }
  if (off.isEmpty) return null;
  off.sort((x, y) => x[0].compareTo(y[0]));
  final joined = <List<int>>[off.first];
  for (final o in off.skip(1)) {
    if (o[0] <= joined.last[1]) {
      joined.last[1] = math.max(joined.last[1], o[1]);
    } else {
      joined.add(o);
    }
  }
  int? bestStart, bestEnd;
  var best = 0;
  for (final o in joined) {
    final overlap = math.min<int>(o[1], toSec) - math.max<int>(o[0], fromSec);
    if (overlap < _kGapMinSec || overlap <= best) continue;
    best = overlap;
    bestStart = o[0];
    bestEnd = o[1];
  }
  if (bestStart == null || bestEnd == null) return null;
  // The stretch's OWN bounds, not the part of it inside the window: the gap is
  // a thing that happened, and clipping it to the question would report a
  // shorter absence than the one that was measured.
  return 'Your band was off your wrist ${_clock(bestStart)} – '
      '${_clock(bestEnd)}.';
}

String _clock(int epochSec) {
  final d = DateTime.fromMillisecondsSinceEpoch(epochSec * 1000);
  return formatMinuteOfDay(d.hour * 60 + d.minute);
}

/// Something unavailable or uncertain. WHAT is missing → WHY → WHAT FIXES IT.
///
/// This is the only correct rendering of an absent metric anywhere in the app.
/// Never an error, never a bare dash, never a zero.
/// A bar under a [StatusCard]'s body: what has been done of what is in
/// flight, with one line saying what the bar is a fraction OF. A null
/// [fraction] draws the moving bar of work under way with no count yet.
class StatusProgress {
  final double? fraction;
  final String line;
  const StatusProgress(this.fraction, this.line);
}

class StatusCard extends StatelessWidget {
  final String what, why, fix;
  final IconData icon;
  final VoidCallback? onFix;

  /// Progress of the thing the card says is happening. Null draws no bar,
  /// which every card had before; only a card backed by a real count or a
  /// real time window passes one.
  final StatusProgress? progress;

  /// Replaces the [icon] glyph — a small spinner in place of a static icon is
  /// the whole difference between "this is missing" and "this is happening",
  /// and the rest of the card (title, body, fix) is identical either way.
  final Widget? leading;

  const StatusCard(
    this.what,
    this.why, {
    super.key,
    this.fix = '',
    this.icon = LucideIcons.circleHelp,
    this.onFix,
    this.leading,
    this.progress,
  });

  /// Build straight from an abstention — turns the metric's own note into the
  /// honest three-part copy instead of a dash. Returns null when [m] actually
  /// has a value.
  ///
  /// THE PIPELINE'S REASON OUTRANKS THE SCREEN'S. [why] is a sentence written
  /// into a widget by someone who never saw the day, so it is the FALLBACK, not
  /// the answer: whenever the metric came back carrying a reason of its own,
  /// that reason is what renders. And when there is neither — no note, no
  /// [why] — the card says it does not know. It used to say "No measurement
  /// covering this period", which is a cause, and it was printed on days with
  /// 89 % wear and a scored night.
  /// [gap] is a MEASURED reason from the wear record — see [wearGapWhy]. It
  /// ranks between the two existing sources, which is the only place it can
  /// honestly sit: the pipeline saw the day and keeps the first sentence, so a
  /// gap is ADDED to it, while a [why] written into a widget by someone who
  /// never saw the day is replaced by the thing that was measured. Null gap
  /// leaves every existing card byte-identical. A need_baseline card leaves
  /// the gap out: what it is missing is more nights, not that stretch.
  static StatusCard? forMetric(
    String what,
    Metric? m, {
    String unit = 'nights',
    String why = '',
    String? gap,
  }) {
    if (m != null && !m.isEmpty) return null;
    final need = needMessageFromNote(m?.note, unit: unit);
    // A need_baseline note is rendered as the FIX ("Need 3 more nights"), so
    // its why stays the generic one — every other note is the why itself.
    final told = need == null ? whyFromNote(m?.note) : null;
    return StatusCard(
      what,
      told != null
          ? (gap == null ? told : '$told $gap')
          : (need == null ? gap : null) ??
              (why.isNotEmpty
                  ? why
                  : need != null
                      ? 'Not enough history yet to know what normal looks like for you.'
                      : "We don't know why this is missing."),
      fix: need ?? '',
    );
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Surface(
      elevation: 0,
      color: p.card2,
      onTap: onFix,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              leading ?? Icon(icon, size: 16, color: p.ink3),
              const SizedBox(width: S.x2),
              Expanded(
                child: Text(
                  uiText(c, what),
                  style: F.body.copyWith(
                    color: p.ink2,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          // A card may be a title and an action with no body. That is the
          // minimal-text ideal, not a broken card — what it must never be is a
          // title alone, which is why `fix` and `why` cannot both be empty at
          // the call sites that matter.
          if (why.isNotEmpty) ...[
            const SizedBox(height: S.x2),
            Text(
              presentationText(AppLocalizations.of(c), why),
              style: F.cap.copyWith(color: p.ink3, height: 1.5),
            ),
          ],
          if (progress case final pr?) ...[
            const SizedBox(height: S.x3),
            Semantics(
              label: pr.line,
              value: pr.fraction == null
                  ? null
                  : '${(pr.fraction!.clamp(0, 1) * 100).round()}%',
              child: _Bar(frac: pr.fraction, color: C.blue, height: 6),
            ),
            const SizedBox(height: S.x2),
            // Already the bar's semantic label: read once, not twice.
            ExcludeSemantics(
              child: Text(
                pr.line,
                style: F.cap.copyWith(color: p.ink3),
              ),
            ),
          ],
          if (fix.isNotEmpty) ...[
            const SizedBox(height: S.x3),
            _Cta(
              presentationText(AppLocalizations.of(c), fix),
              p.on(C.blue),
              arrow: onFix != null,
            ),
          ],
        ],
      ),
    );
  }
}

// ══════════════════ G · DEEP DIVE ══════════════════
/// A gateway into serious data.
class DeepDiveCard extends StatelessWidget {
  final String label, value, unit, cta;
  final Widget? preview;
  final Color color;
  final VoidCallback? onTap;

  const DeepDiveCard(
    this.label,
    this.value,
    this.unit,
    this.cta,
    this.color, {
    super.key,
    this.preview,
    this.onTap,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Surface(
      onTap: onTap,
      semanticLabel: '$label, $value ${uiText(c, unit)}. $cta',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Same restack as TrendCard, for the same reason: `7h 42m` beside a
          // full-width label overflowed by 184 px at 3×.
          if (bigText(c))
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: F.cap.copyWith(color: p.ink2)),
                const SizedBox(height: S.x1),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.end,
                  spacing: S.x1,
                  children: [
                    Text(value, style: F.n24.copyWith(color: p.ink)),
                    Text(uiText(c, unit), style: F.cap.copyWith(color: p.ink3)),
                  ],
                ),
              ],
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                // Same 50/50 split as above: Expanded and Flexible are both
                // flex: 1, so the reading started at the midpoint. Both
                // shrinkable with spaceBetween owning the gap anchors it.
                Flexible(
                  child: Text(
                    label,
                    style: F.cap.copyWith(color: p.ink2),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: S.x2),
                Flexible(
                  child: Text(
                    value,
                    style: F.n24.copyWith(color: p.ink),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: S.x1),
                Text(uiText(c, unit), style: F.cap.copyWith(color: p.ink3)),
              ],
            ),
          if (preview != null) ...[const SizedBox(height: S.x3), preview!],
          const SizedBox(height: S.x3),
          _Cta(cta, p.on(color)),
        ],
      ),
    );
  }
}

// ══════════════════ ROWS — for lists, not cards ══════════════════

/// Which way is good news for THIS metric.
///
/// Resting heart rate falling is good, HRV rising is good, and skin
/// temperature moving is neither — it is a deviation signal, and calling a
/// rise "worse" would be a claim this project does not make. Metrics with no
/// settled direction get [neither] and an arrow with no hue: the direction is
/// still stated, the judgement is not invented.
enum Rising { good, bad, neither }

/// Which way a series is going, or null when there is no basis for saying.
enum Trend { rising, falling, steady }

/// The direction of the newest few days against the ones before them.
///
/// THE RULE, so it is one rule and not a feeling: the mean of the newest 3
/// recorded values against the mean of up to 14 before them, and the move
/// only counts as a direction if it clears HALF A STANDARD DEVIATION of that
/// baseline (Cohen's small effect, 1988). Inside that, a day-to-day wobble
/// and a trend look identical, and an arrow would be pointing at a coin flip
/// — so it reads [Trend.steady].
///
/// Null is a different answer from steady: fewer than 3 + 4 recorded values
/// is not a weak comparison, it is no comparison, and the row draws nothing
/// rather than a flat arrow that would read as a measured "no change".
///
/// A baseline with zero spread (a quantized series that really did sit still)
/// does NOT abstain — any move off it is a real move. Abstaining on a zero
/// spread is the readiness bug this codebase has already paid for once.
Trend? trendOf(List<double?> series) {
  final v = [
    for (final x in series)
      if (x != null && x.isFinite) x,
  ];
  const recentN = 3, baseMax = 14, baseMin = 4;
  if (v.length < recentN + baseMin) return null;
  double mean(Iterable<double> l) =>
      l.fold<double>(0, (a, b) => a + b) / l.length;
  final recent = v.sublist(v.length - recentN);
  final base = v.sublist(
      math.max(0, v.length - recentN - baseMax), v.length - recentN,
  );
  final mb = mean(base);
  final delta = mean(recent) - mb;
  final sd = math.sqrt(
      base.map((x) => (x - mb) * (x - mb)).fold<double>(0, (a, b) => a + b) /
          (base.length - 1),
  );
  if (delta.abs() <= 0.5 * sd) return Trend.steady;
  return delta > 0 ? Trend.rising : Trend.falling;
}

/// Whether this move is good news — hue only, never direction.
///
/// Steady is not good or bad news, and a metric with no settled direction has
/// no news at all: both draw in ink.
Color _trendHue(P p, Trend trend, Rising rising) {
  if (trend == Trend.steady || rising == Rising.neither) return p.ink3;
  final good = (trend == Trend.rising) == (rising == Rising.good);
  return good ? p.on(C.green) : p.on(C.orange);
}

/// What the arrow says, in words, for the screen reader — including the case
/// where there is no arrow, so an empty slot is not a silent hole.
String _trendWord(Trend? t) => switch (t) {
      Trend.rising => 'trending up',
      Trend.falling => 'trending down',
      Trend.steady => 'steady',
      null => 'no trend yet, not enough days recorded',
    };

/// A metric in a list: name → value → trend.
class MetricRow extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String name, sub, value, unit;

  /// DENSE — one slot per calendar day, `null` for a day with no record. A
  /// compacted list draws a gap as continuity.
  ///
  /// Read for a DIRECTION, not drawn: the trailing slot used to hold a 52 pt
  /// sparkline, which at that size showed a shape nobody could read a number
  /// off. See [trendOf] for what counts as a direction.
  final List<double?> series;

  /// Which way is good news here. Defaults to [Rising.neither] — a caller that
  /// has not said gets a direction and no judgement, never a guess.
  final Rising rising;

  final String? status;
  final VoidCallback? onTap;

  /// Drawn where the value goes, for a reading that is a level and not a number.
  final Widget? figure;

  const MetricRow(
    this.icon,
    this.color,
    this.name,
    this.value, {
    super.key,
    this.sub = '',
    this.unit = '',
    this.series = const [],
    this.rising = Rising.neither,
    this.status,
    this.onTap,
    this.figure,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final displayUnit = uiText(c, unit);
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          name,
          style: F.body.copyWith(color: p.ink),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        if (sub.isNotEmpty) Text(sub, style: F.over.copyWith(color: p.ink3)),
      ],
    );
    final big = bigText(c);
    final valueText = Text(
      value,
      style: F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600),
      // At large text the value has a line of its own (see below), and a
      // value that is a WORD ('What applies to you' → a phrase) can still be
      // wider than that line. It wraps there rather than overflowing the row.
      maxLines: big ? null : 1,
      overflow: big ? null : TextOverflow.ellipsis,
    );
    final amount = figure ?? Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        // NOT Flexible on the one-line row. Sharing the row's flex with the
        // name gave the value a quarter of the width and no more, so
        // 'Respiratory rate' shipped reading `1… br/min` — a truncated
        // measurement, which this row is supposed to never do. It is the name
        // that gives way there. On the large-text layout the value is alone
        // on its line, so flexing there only lets a too-long one wrap.
        if (big) Flexible(child: valueText) else valueText,
        if (unit.isNotEmpty) ...[
          const SizedBox(width: 2),
          Text(displayUnit, style: F.over.copyWith(color: p.ink3)),
        ],
      ],
    );
    // `status` is a word — 'ON TRACK' needs 92 pt at 1.0× and was being
    // silently clipped inside a 52 pt box before any scaling at all — so it
    // gets measured space rather than the arrow's fixed slot.
    final trend = trendOf(series);
    // NO ARROW AND NO EXPLANATION IN THE ROW: a metric with too little history
    // has nothing to say here, and a horizontal arrow would say "no change",
    // which is a measurement it has not made. The reason goes to the screen
    // reader and the row stays quiet — see [_trendWord].
    final trailing = status != null
        ? Text(
            status!,
            style: F.over.copyWith(color: p.on(C.green)),
            textAlign: TextAlign.end,
          )
        : trend == null
        ? const SizedBox.shrink()
        : Icon(
            switch (trend) {
              Trend.rising => LucideIcons.arrowUpRight,
              Trend.falling => LucideIcons.arrowDownRight,
              Trend.steady => LucideIcons.arrowRight,
            },
            size: 18,
            // THE GLYPH CARRIES THE DIRECTION and the hue only carries the
            // judgement, because roughly one man in twelve cannot read the
            // hue at all. Green/orange is the pair TrendCard already spends on
            // this judgement — red in this system is the heart's category
            // colour, not a verdict.
            color: _trendHue(p, trend, rising),
          );
    return Pressable(
      onTap: onTap,
      // WHAT THE ROW SHOWS IS WHAT IT SAYS. `status` REPLACES the arrow in the
      // trailing slot, so announcing the trend under it described a glyph that
      // is not on screen — a row reading 'ON TRACK' told a screen reader
      // 'trending up'.
      semanticLabel:
          '$name, $value $displayUnit ${status ?? (series.isEmpty ? '' : uiText(c, _trendWord(trend)))}'
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim(),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x2),
        child: big
            // A dense row cannot stay one line at accessibility sizes without
            // truncating the measurement, and a truncated measurement is worse
            // than a taller row.
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(icon, size: 18, color: p.on(color)),
                  const SizedBox(width: S.x3),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        title,
                        const SizedBox(height: S.x1),
                        Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: S.x3,
                          runSpacing: S.x1,
                          children: [amount, trailing],
                        ),
                      ],
                    ),
                  ),
                ],
              )
            // THE ROW RULE, and it holds for every label→value row in the app:
            // the name is the only flexible part, so the measurement keeps its
            // natural width and every row in a list ends on one right edge.
            // Two flex children split the width by ratio instead, which left
            // each value block starting and ending at its own x — a column of
            // readings that did not read as a column.
            : Row(
                children: [
                  Icon(icon, size: 18, color: p.on(color)),
                  const SizedBox(width: S.x3),
                  Expanded(child: title),
                  const SizedBox(width: S.x2),
                  amount,
                  const SizedBox(width: S.x3),
                  trailing,
                ],
              ),
      ),
    );
  }
}

/// Related numbers that belong on one line, not in four cards.
class InlineMetrics extends StatelessWidget {
  final List<(String, String, Color)> items;
  final Object? section;
  const InlineMetrics(this.items, {super.key, this.section});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Row(
      children: [
        for (final e in items)
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(e.$1, style: F.over.copyWith(color: p.ink3)),
                const SizedBox(height: S.x1),
                // scaleDown, NOT ellipsis. These are measurements sharing
                // one row, so the slot is a third of a card and a two-digit
                // fixture fits where a real one does not: at 2x text the
                // journey summary printed '+642…' and '−618…' where the
                // numbers are +642 m and −618 m. A shrunk measurement is
                // still the measurement; a truncated one is a different
                // number.
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: AlignmentDirectional.centerStart,
                  child: Slow(section: section, child: Figure(
                    e.$2,
                    style: F.n17.copyWith(color: p.on(e.$3)),
                    maxLines: 1,
                  ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

// ══════════════════ BEHAVIOURAL RULES ══════════════════

/// Recommendation → reason → action. Never a recommendation on its own; an
/// instruction the user cannot audit is an instruction they stop trusting.
class Recommendation extends StatelessWidget {
  final String rec, reason, action;
  final Color color;
  final VoidCallback? onTap;

  const Recommendation(
    this.rec,
    this.reason,
    this.action, {
    super.key,
    this.color = C.green,
    this.onTap,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Pressable(
      onTap: onTap,
      semanticLabel: '$rec. $reason. $action',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(rec, style: F.t2.copyWith(color: p.ink)),
          const SizedBox(height: S.x2),
          Text(reason, style: F.body.copyWith(color: p.ink2, height: 1.5)),
          const SizedBox(height: S.x3),
          Row(
            children: [
              Flexible(
                child: Text(
                  action,
                  style: F.body.copyWith(
                    color: p.on(color),
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 2,
                ),
              ),
              const SizedBox(width: S.x1),
              Icon(LucideIcons.arrowRight, size: 15, color: p.on(color)),
            ],
          ),
        ],
      ),
    );
  }
}

/// Current → target → the rate that connects them.
class GoalTrajectory extends StatelessWidget {
  final String label, current, target, rate;
  final double frac;
  final Color color;

  /// Which way the rate points. Purely presentational — the caller knows
  /// whether its own metric going down is good news.
  final bool rateDown;

  const GoalTrajectory(
    this.label,
    this.current,
    this.target,
    this.rate,
    this.frac,
    this.color, {
    super.key,
    this.rateDown = true,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final ink = p.on(color);
    return Surface(
      semanticLabel:
          AppLocalizations.of(
            c,
          )?.supplementGoalSemantic(label, current, target, rate) ??
          '$label, $current toward $target. $rate',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: F.cap.copyWith(color: p.ink2)),
          const SizedBox(height: S.x3),
          // Wrap, not Row: at large text scales the goal label drops to its own
          // line rather than pushing the number off the card. A truncated
          // measurement is worse than a taller card.
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.end,
            spacing: S.x3,
            runSpacing: S.x1,
            children: [
              Text(current, style: F.n34.copyWith(color: p.ink)),
              Text(
                AppLocalizations.of(c)?.supplementGoalValue(target) ??
                    'Goal $target',
                style: F.cap.copyWith(color: p.ink3),
              ),
            ],
          ),
          const SizedBox(height: S.x3),
          _Bar(frac: frac, color: color),
          const SizedBox(height: S.x2),
          Row(
            children: [
              Icon(
                rateDown ? LucideIcons.trendingDown : LucideIcons.trendingUp,
                size: 14,
                color: ink,
              ),
              const SizedBox(width: S.x1),
              Flexible(
                child: Text(rate, style: F.cap.copyWith(color: ink)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// A health observation that may deserve a clinician. Not gamification, not a
/// diagnosis — a statement of what was measured and what it might be worth.
class Observation extends StatelessWidget {
  final String headline, detail, advice;
  final VoidCallback? onTap;

  const Observation(
    this.headline,
    this.detail, {
    super.key,
    this.advice = '',
    this.onTap,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final ink = p.on(C.orange);
    return Pressable(
      onTap: onTap,
      semanticLabel:
          (AppLocalizations.of(
                    c,
                  )?.supplementObservationSemantic(headline, detail, advice) ??
                  'Health observation. $headline. $detail. $advice')
              .trim(),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(S.x4),
        decoration: BoxDecoration(
          color: p.card,
          borderRadius: R.rLg,
          border: Border(left: BorderSide(color: ink, width: 3)),
          boxShadow: p.el(1),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(LucideIcons.stethoscope, size: 15, color: ink),
                const SizedBox(width: S.x2),
                Flexible(
                  child: Text(
                    uiText(c, 'HEALTH OBSERVATION'),
                    style: F.over.copyWith(color: ink),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: S.x3),
            Text(
              headline,
              style: F.body.copyWith(
                color: p.ink,
                fontWeight: FontWeight.w600,
                height: 1.45,
              ),
            ),
            const SizedBox(height: S.x2),
            Text(detail, style: F.cap.copyWith(color: p.ink2, height: 1.5)),
            if (advice.isNotEmpty) ...[
              const SizedBox(height: S.x2),
              Text(advice, style: F.cap.copyWith(color: p.ink3, height: 1.5)),
            ],
            if (onTap != null) ...[
              const SizedBox(height: S.x3),
              _Cta(uiText(c, 'View data'), ink),
            ],
          ],
        ),
      ),
    );
  }
}

/// Consistency: "18 of 24 days". It cannot reset to zero, so a missed day costs
/// a day rather than costing everything. The activity streak is a separate
/// widget; see ui2/README.md.
class Consistency extends StatelessWidget {
  final int have, of;
  final String label;
  final Color color;

  /// What the segments COUNT. Days for a habit, doses for a medication — the
  /// adherence card fed this a dose count while the widget printed "of N days"
  /// and drew one segment per day, so 10 of 14 doses read as 10 of 14 days.
  final String unit;

  const Consistency(this.have, this.of, this.label, this.color,
      {super.key, this.unit = 'days',
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final n = of <= 0 ? 0 : of;
    return Semantics(
      label:
          '${presentationText(AppLocalizations.of(c), '$have of $n $unit')}. $label',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.end,
            spacing: S.x1,
            children: [
              Text('$have', style: F.n24.copyWith(color: p.ink)),
              Text(
                consistencyOf(AppLocalizations.of(c), n, unit),
                style: F.cap.copyWith(color: p.ink3),
              ),
            ],
          ),
          const SizedBox(height: S.x2),
          Row(
            children: [
              for (var i = 0; i < n; i++)
                Expanded(
                  child: Container(
                    margin: EdgeInsets.only(right: i == n - 1 ? 0 : 2),
                    height: 6,
                    decoration: BoxDecoration(
                      color: i < have ? p.on(color) : p.track,
                      borderRadius: const BorderRadius.all(Radius.circular(2)),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: S.x2),
          Text(label, style: F.cap.copyWith(color: p.ink3)),
        ],
      ),
    );
  }
}

// ══════════════════ FORM INPUT ══════════════════

/// What a typed number actually was. THREE answers, not two.
///
/// Every form in the app folded "nothing typed" and "cannot read that" into
/// the same null and then saved: a weight typed as "78 kg" cleared the stored
/// weight, an energy typed as "1,200" turned a costed meal into an uncosted
/// occasion, and a lab value with its unit on it dropped the whole result —
/// each of them under a screen that closed as if it had saved.
///
/// Nothing here guesses. A decimal comma is read only where it cannot be a
/// thousands separator ("4,5"); "1,200" is 1.2 to half of Europe and 1200 to
/// the other half, so it is [bad] and the user is asked, never averaged into a
/// number they did not type. See [parseTypedNumber].
class Typed {
  const Typed._(this.value, this.bad);

  /// The parsed number, or null when the field was left blank.
  final double? value;

  /// Something was typed and it is not a number. Never save one of these.
  final bool bad;

  bool get blank => value == null && !bad;

  static Typed of(String text) {
    final s = text.trim();
    if (s.isEmpty) return const Typed._(null, false);
    final v = parseTypedNumber(s);
    return v == null ? const Typed._(null, true) : Typed._(v, false);
  }
}

/// Say what could not be read, naming the fields. One line, no ceremony —
/// the point is that the form stops instead of saving a hole.
void sayUnreadable(BuildContext c, List<String> fields) {
  if (fields.isEmpty) return;
  ScaffoldMessenger.of(c)
      .showSnackBar(SnackBar(content: Text(unreadableText(c, fields))));
}

/// [sayUnreadable]'s line, for a sheet that has to show it itself.
String unreadableText(BuildContext c, List<String> fields) =>
    fields.length == 1
        ? AppLocalizations.of(c)?.supplementUnreadableField(fields.first) ??
            '${fields.first} is not a number. Nothing was saved.'
        : AppLocalizations.of(c)
                ?.supplementUnreadableFields(fields.join(', ')) ??
            '${fields.join(', ')} are not numbers. Nothing was saved.';

/// Say which fields hold a number that cannot be a real body — a birth year
/// in the age box, feet.inches in an inches box. Same contract as
/// [sayUnreadable]: the form stops and nothing is saved.
void sayImplausible(BuildContext c, List<String> fields) {
  if (fields.isEmpty) return;
  final joined = fields.join(', ');
  ScaffoldMessenger.of(c).showSnackBar(
    SnackBar(
      content: Text(
        AppLocalizations.of(c)?.profileImplausibleFields(joined) ??
            'Check $joined: out of range, so nothing was saved.',
      ),
    ),
  );
}

/// The one destructive confirm. Names what goes and what stays, and there is
/// no undo behind any caller of it.
///
/// On-system rather than an `AlertDialog`: this package bans `fontSize:` and
/// `Colors.white` in its own tests and a Material dialog smuggles both in.
Future<bool> confirmRemove(
  BuildContext c, {
  required String title,
  required String body,
  String? remove,
  String? keep,
  IconData icon = LucideIcons.trash2,
}) async {
  final ok = await showModalBottomSheet<bool>(
    context: c,
    isScrollControlled: true,
    sheetAnimationStyle: sheetMotion(c),
    backgroundColor: P.of(c).card,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
    ),
    builder: (s) => SafeArea(
      child: SingleChildScrollView(
       child: Padding(
        padding: const EdgeInsets.all(S.x5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(title, style: F.head.copyWith(color: P.of(s).ink)),
            const SizedBox(height: S.x2),
            Text(body, style: F.cap.copyWith(color: P.of(s).ink2, height: 1.5),
              ),
            const SizedBox(height: S.x5),
            BigButton(
              remove != null
                  ? uiText(s, remove)
                  : AppLocalizations.of(s)?.voiceCuesRemove ?? 'Remove',
              icon: icon,
              color: C.red,
              onTap: () => Navigator.of(s).pop(true),
            ),
            const SizedBox(height: S.x3),
            BigButton(
              keep != null
                  ? uiText(s, keep)
                  : AppLocalizations.of(s)?.confirmKeepIt ?? 'Keep it',
              soft: true,
              onTap: () => Navigator.of(s).pop(false),
            ),
          ],
        ),
       ),
      ),
    ),
  );
  return ok == true;
}

/// A few mutually exclusive choices as equal-width tiles on one row — the
/// sex picker in onboarding and in Edit profile. Fill, border and weight
/// say which is picked; [Semantics.selected] says it to a screen reader.
/// Labels wrap inside their tile rather than pushing the row wider.
class ChoiceTiles<T> extends StatelessWidget {
  final List<(T, String)> options;
  final T? selected;
  final ValueChanged<T> onPick;
  final Color color;

  const ChoiceTiles({
    super.key,
    required this.options,
    required this.selected,
    required this.onPick,
    this.color = C.green,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return IntrinsicHeight(
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (var i = 0; i < options.length; i++) ...[
          if (i > 0) const SizedBox(width: S.x2),
          Expanded(
            child: Builder(builder: (_) {
              final (key, label) = options[i];
              final on = key == selected;
              return Semantics(
                selected: on,
                child: Pressable(
                  onTap: () => onPick(key),
                  semanticLabel: label,
                  child: Container(
                    constraints: const BoxConstraints(minHeight: S.tap),
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(
                        horizontal: S.x2, vertical: S.x2,
                        ),
                    decoration: BoxDecoration(
                      color: on ? p.wash(color) : p.card,
                      borderRadius: R.rMd,
                      border: Border.all(color: on ? p.on(color) : p.line),
                    ),
                    child: Text(label,
                        textAlign: TextAlign.center,
                        style: F.cap.copyWith(
                            color: on ? p.on(color) : p.ink2,
                            fontWeight:
                                on ? FontWeight.w600 : FontWeight.w500,
                          ),
                        ),
                  ),
                ),
              );
            },
              ),
          ),
        ],
      ],
      ),
    );
  }
}

// ══════════════════ CHROME ══════════════════

/// Contextual sub-navigation inside a domain. Never a bottom tab — the bottom
/// bar has five destinations and will not grow a sixth.
class SubTabs extends StatefulWidget {
  final List<String> items;
  final int index;
  final ValueChanged<int> onTap;
  final Color color;

  /// Indices that are shown but not tappable — a device that physically cannot
  /// supply this metric (final-plan §6.3). Drawn, because an option that
  /// silently is not there is the thing users hunt for; untappable, because
  /// there is nothing behind it.
  final Set<int> disabled;

  const SubTabs(
    this.items,
    this.index,
    this.onTap, {
    super.key,
    this.color = C.green,
    this.disabled = const {},
  });

  @override
  State<SubTabs> createState() => _SubTabsState();
}

class _SubTabsState extends State<SubTabs> {
  final _keys = <int, GlobalKey>{};
  final _scroll = ScrollController();

  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final selected = _keys[widget.index]?.currentContext?.findRenderObject();
      if (selected != null) {
        final viewport = RenderAbstractViewport.maybeOf(selected);
        if (viewport == null) return;
        final position = _scroll.position;
        final offset = viewport
            .getOffsetToReveal(selected, 0.4, axis: Axis.horizontal)
            .offset
            .clamp(position.minScrollExtent, position.maxScrollExtent)
            .toDouble();
        _scroll.jumpTo(offset);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _reveal();
  }

  // Chip widths follow the text scale; re-reveal only when it changes.
  TextScaler? _scaler;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final s = MediaQuery.textScalerOf(context);
    if (_scaler != null && _scaler != s) _reveal();
    _scaler = s;
  }

  // Parents rebuild the items list on every setState, so compare contents:
  // an identity check would snap the row back under the user's finger.
  @override
  void didUpdateWidget(SubTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index ||
        !listEquals(oldWidget.items, widget.items)) {
      _reveal();
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final items = widget.items;
    final index = widget.index;
    final disabled = widget.disabled;
    final color = widget.color;
    return SizedBox(
      height: MediaQuery.textScalerOf(c).scale(S.tap),
      // The fifth tab is off the edge on every phone we ship to — at 360 pt
      // it is entirely off-screen in both tab sets, and above 1.0x text every
      // set overflows even a 430 pt screen. ScrollHint draws nothing at all
      // while the row fits, and scales with how much is left to scroll.
      child: ScrollHint(
        child: SingleChildScrollView(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.only(right: S.x10),
          child: Row(
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0) const SizedBox(width: S.x2),
                Builder(
                  builder: (_) {
                    final off = disabled.contains(i);
                    final on = i == index && !off;
                    // The active pill differs from the rest only by fill and
                    // weight, so without the flag a screen reader read every
                    // pill as the same plain button and there was no way to
                    // hear which range or section was showing.
                    return Semantics(
                      selected: on,
                      inMutuallyExclusiveGroup: true,
                      child: Pressable(
                      key: _keys.putIfAbsent(i, () => GlobalKey()),
                      onTap: off ? null : () => widget.onTap(i),
                      // `Pressable` drops `Semantics(button: true)` when `onTap` is
                      // null, so without this a screen reader announced a disabled
                      // pill exactly like a working one.
                      semanticLabel: off
                          ? (AppLocalizations.of(
                                  c,
                                )?.supplementUnavailable(items[i]) ??
                                '${items[i]}, unavailable')
                          : null,
                      child: AnimatedContainer(
                        duration: motion(c, Motion.base),
                        constraints: const BoxConstraints(minWidth: S.tap),
                        padding: const EdgeInsets.symmetric(horizontal: S.x4),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          // THREE STATES, THREE LOOKS. A disabled pill used to compute
                          // `on == false` and render exactly like a selectable-but-
                          // unselected one — transparent, same ink — so the user
                          // tapped it and nothing happened. An inert `card2` slot
                          // reads as filled-but-dead against both the accent wash of
                          // the active pill and the empty ground of a live one, and
                          // `ink3` is solved for 4.5:1 ON `card2` (see theme.dart), so
                          // this cue costs no contrast the way dimming would.
                  color: off
                      ? p.card2
                      : on
                          ? p.wash(color)
                          : const Color(0x00000000),
                  borderRadius: R.rPill,
                ),
                child: Text(
                  items[i],
                  style: F.cap.copyWith(
                    color: on ? p.on(color) : p.ink3,
                    fontWeight: on ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
                      ),
                      ),
                    );
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class ScreenTitle extends StatelessWidget {
  final String title;
  final Widget? trailing;
  const ScreenTitle(this.title, {super.key, this.trailing});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Padding(
      padding: const EdgeInsets.fromLTRB(S.x1, S.x2, S.x1, S.x3),
      // A Wrap, so the buttons drop under a title that needs the line: a long
      // translation or large text pushed 'Aktivit…' off beside two of them.
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: S.x3,
        runSpacing: S.x1,
        children: [
          Text(title, style: F.t1.copyWith(color: p.ink)),
          ?trailing,
        ],
      ),
    );
  }
}

/// Something waits for an answer behind this control. The words are on the
/// control itself; this is only the mark.
class ReviewDot extends StatelessWidget {
  const ReviewDot({super.key});

  @override
  Widget build(BuildContext c) => Container(
        width: 8,
        height: 8,
        decoration:
            BoxDecoration(color: P.of(c).fill(C.red), shape: BoxShape.circle),
      );
}

/// A small labelled chip. Status, tag, category.
class Pill extends StatelessWidget {
  final String text;
  final Color color;
  final IconData? icon;
  final bool wrap;
  const Pill(this.text, this.color, {super.key, this.icon, this.wrap = false});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final ink = p.on(color);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: S.x3, vertical: 5),
      decoration: BoxDecoration(color: p.wash(color), borderRadius: R.rPill),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: ink),
            const SizedBox(width: S.x1),
          ],
          Flexible(
            child: Text(
              text,
              style: F.cap.copyWith(color: ink, fontWeight: FontWeight.w600),
              maxLines: wrap ? null : 1,
              overflow: wrap ? TextOverflow.visible : TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

/// The primary commitment button. [soft] is the secondary form.
class BigButton extends StatelessWidget {
  final String label;
  final IconData? icon;
  final Color color;
  final bool soft;

  /// Shows a small spinner in place of [icon] (work in progress).
  final bool busy;

  /// At least; it grows with the label.
  final double height;
  final VoidCallback? onTap;

  const BigButton(
    this.label, {
    super.key,
    this.icon,
    this.color = C.green,
    this.soft = false,
    this.busy = false,
    this.height = 52,
    this.onTap,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final ink = soft ? p.on(color) : p.inkOnFill;
    return Pressable(
      onTap: onTap,
      semanticLabel: label,
      // A dead button must not look live. Busy keeps full strength: the
      // spinner is the state.
      child: Opacity(
        opacity: onTap == null && !busy ? 0.4 : 1,
        child: Container(
          // A minimum, never a fixed height — at accessibility text sizes the
          // label is taller than 52 and a fixed box would clip it.
          constraints: BoxConstraints(minHeight: height),
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x3),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: soft ? p.wash(color) : p.fill(color),
            borderRadius: R.rMd,
            boxShadow: soft ? null : p.el(2),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy) ...[
                SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2, color: ink),
                ),
                const SizedBox(width: S.x2),
              ] else if (icon != null) ...[
                Icon(icon, size: 18, color: ink),
                const SizedBox(width: S.x2),
              ],
              Flexible(
                child: Text(
                  label,
                  style: F.head.copyWith(color: ink),
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ══════════════════ CHART FRAME ══════════════════
/// Everything a chart needs in order to be read: what it is, what it is
/// measured in, what the heights mean, what the colours mean, and what the
/// horizontal axis covers.
///
/// A painter draws a shape. The shape is only information once something says
/// `bpm` next to it and puts a `56` beside a gridline, and until this existed
/// lib/ui2 drew forty charts and printed neither. The rules it enforces:
///
///   • THE UNIT IS ALWAYS IN THE HEADER. Not in a caption under the card, not
///     implied by the metric name. [unit] is required, and there is no variant
///     without it.
///   • THE LABELS AND THE CURVE SHARE ONE [AxisSpec]. Pass the same instance to
///     [yAxis] and to the painter (`LineChart(d, colour, axis: spec)`). The
///     frame prints [AxisSpec.format] at each gridline and the painter maps
///     values through [AxisSpec.t], so they cannot disagree. A painter left to
///     auto-scale is a chart whose gridlines are decoration.
///   • ABSENCE IS NOT AN EMPTY AXIS. Pass [empty] — normally `const NoData()` —
///     when there is no series. The frame keeps the title and the unit and
///     drops the axis entirely, because an axis with nothing on it reads as a
///     measurement of zero.
///   • MORE THAN ONE COLOUR MEANS A [legend]. `Hypnogram.legend` and
///     `IntervalLadder.legend` are derived from the painters' own palettes — pass those rather than
///     retyping them, so a recolour can never orphan its key.
///
/// [xLabels] are laid out first-flush-left, last-flush-right and the rest
/// centred, on cells that line up with the data: with three labels they mark
/// the start, middle and end of what is actually drawn. They must describe the
/// range on screen — a fixed `['30 days ago', '15', 'Today']` under a
/// seven-day window is worse than no labels at all.
class ChartFrame extends StatelessWidget {
  final String title;
  final Object? section;

  /// `bpm`, `ms`, `min`, `°`. Always rendered.
  final String unit;

  /// The painter, normally a `CustomPaint(size: Size.infinite, painter: …)`.
  final Widget child;

  /// Plot height in logical pixels. Text scale does not stretch it; the tick
  /// labels thin themselves instead (see the note in `build`).
  final double height;

  /// [Poincare] draws a centred square: [height] is lowered to the plot's
  /// width when that is narrower, so the tick labels line up with it.
  bool get _square => switch (child) {
        CustomPaint(painter: Poincare()) => true,
        _ => false,
      };

  final AxisSpec? yAxis;
  final List<String> xLabels;
  final List<(String, Color)> legend;
  final String? footnote;

  /// The series behind [child], for the SPOKEN version of the chart. A painter
  /// is a picture and a picture has no screen-reader form, so before this a
  /// fully-specified frame read out its title, its unit and then the three bare
  /// axis tick numbers — and not one value from the data.
  ///
  /// Pass the same list the painter draws. The frame says the latest value,
  /// the range and which way it moved; it never reads thirty numbers aloud.
  /// Empty means the chart genuinely has no series to summarise (a hypnogram,
  /// a route), and the legend and x range carry it instead.
  final List<double?> series;

  /// Non-null means THERE IS NO DATA: rendered in place of the plot, axis and
  /// x-labels. `const NoData()` is the house form.
  final Widget? empty;

  /// Vertical marks at 0…1 across the plot. NOT data — a mark says the days
  /// either side of it are not strictly comparable, and the only thing that can
  /// say WHY is [footnote], which is also the mark's only screen-reader form.
  /// Pass one without the other and the picture gains a line nobody can read.
  ///
  /// Drawn dotted, in the axis's own muted ink, so it can never be mistaken for
  /// a measured line. It does not take taps.
  final List<double> xMarks;

  /// Your usual range, drawn behind [child] on [yAxis] and spoken as part of
  /// the summary. Ignored without a [yAxis]: a band needs the scale it sits on.
  /// Build the axis with [UsualRange.axis] so the band is always on screen.
  final UsualRange? band;

  /// The band's ink. Defaults to a wash of the muted ink.
  final Color? bandColor;

  const ChartFrame({
    super.key,
    required this.title,
    this.section,
    required this.unit,
    required this.child,
    this.height = 120,
    this.yAxis,
    this.xLabels = const [],
    this.legend = const [],
    this.footnote,
    this.empty,
    this.series = const [],
    this.xMarks = const [],
    this.band,
    this.bandColor,
  });

  /// Width and height of [s] as it will actually be laid out — including the
  /// user's text scale. Estimating this from a character count is how axis
  /// gutters end up clipping `7h 30m` at 2× on exactly the devices whose
  /// owners chose 2× because they need it.
  static Size _measure(String s, TextStyle st, TextScaler sc, TextDirection d) {
    final tp = TextPainter(
      text: TextSpan(text: s, style: st),
      textDirection: d,
      textScaler: sc,
      maxLines: 1,
    )..layout();
    final size = tp.size;
    tp.dispose();
    return size;
  }

  /// The chart in a sentence: what it ends on, what it spanned, and which way
  /// it went. Null when there is nothing to say.
  ///
  /// A summary, deliberately — not a reading of the series. Thirty numbers read
  /// aloud is the same non-information as a picture, and a screen reader cannot
  /// skim. The shape and the extremes are what a sighted glance takes from it,
  /// so they are what this says.
  String? _spoken(BuildContext c) {
    final l = AppLocalizations.of(c);
    // No plot, nothing to summarise. The [empty] child says why in the
    // caller's own words and is left in the tree to say it — a 'No data' here
    // would be a second, blunter announcement of the same absence.
    if (empty != null) return null;
    final v = [
      for (final x in series)
        if (x != null && x.isFinite) x,
    ];
    if (v.isEmpty) return null;
    final fmt = yAxis?.format ?? axisFixedOrInt;
    var lo = v.first, hi = v.first;
    for (final x in v) {
      if (x < lo) lo = x;
      if (x > hi) hi = x;
    }
    final last = v.last;
    // No unit here: the sentence has already said "measured in $unit", and a
    // formatter like [axisHm] writes its own — which is how this read out
    // "Latest 7h 42m min".
    final parts = [
      l?.supplementChartLatest(presentationText(l, fmt(last))) ??
          'Latest ${fmt(last)}',
    ];
    if (v.length > 1) {
      if (hi > lo) {
        parts.add(
          l?.supplementChartRange(
                presentationText(l, fmt(lo)),
                presentationText(l, fmt(hi)),
              ) ??
              'ranging ${fmt(lo)} to ${fmt(hi)}',
        );
      }
      final delta = last - v.first;
      // A move smaller than a twentieth of the range is not a direction.
      final noise = (hi - lo) / 20;
      parts.add(
        delta.abs() <= noise
            ? l?.supplementChartSteady(v.length) ??
                  'roughly level across ${v.length} readings'
            : l?.supplementChartChange(
                    uiText(c, delta > 0 ? 'up' : 'down'),
                    presentationText(l, fmt(delta.abs())),
                    v.length,
                  ) ??
                  '${delta > 0 ? 'up' : 'down'} ${fmt(delta.abs())} '
                  'across ${v.length} readings',
      );
    }
    return parts.join(', ');
  }

  Widget _header(BuildContext c, P p, bool stacked) {
    final name = Text(
      title,
      style: F.cap.copyWith(color: p.ink, fontWeight: FontWeight.w600),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
    final measure = Text(
      uiText(c, unit),
      style: F.over.copyWith(color: p.ink3),
    );
    if (!stacked) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(child: name),
          const SizedBox(width: S.x2),
          measure,
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [name, measure],
    );
  }

  @override
  Widget build(BuildContext c) {
    if (!_square) return _frame(c, double.infinity);
    return LayoutBuilder(builder: (c, box) => _frame(c, box.maxWidth));
  }

  Widget _frame(BuildContext c, double maxWidth) {
    var height = this.height;
    final p = P.of(c);
    final scaler = MediaQuery.textScalerOf(c);
    final dir = Directionality.of(c);
    // ink3 is the muted token that is *solved* to 4.5:1 on every surface — the
    // axis is the smallest type on the card, so it gets the floor, not a
    // lighter grey chosen by eye.
    final tick = F.over.copyWith(color: p.ink3);

    final a = empty == null ? yAxis : null;
    var labels = const <String>[];
    var gutter = 0.0, lineH = 0.0;
    if (a != null) {
      lineH = _measure('0', tick, scaler, dir).height;
      if (_square) {
        for (final v in a.tickValues) {
          final w = _measure(a.format(v), tick, scaler, dir).width;
          height = math.max(0, math.min(height, maxWidth - w - S.x2));
        }
      }
      // At 2× text a 120 pt plot fits three labels; a 60 pt one fits two. Thin
      // the LABELS rather than the axis — min and max are unchanged, so the
      // curve keeps the exact scale the caller pinned and the remaining
      // gridlines still sit on real values.
      final fits = (height / (lineH * 1.35)).floor();
      final n = a.ticks.clamp(2, fits < 2 ? 2 : fits);
      labels = [
        for (final v in AxisSpec(
          min: a.min,
          max: a.max,
          ticks: n,
          format: a.format,
        ).tickValues)
          a.format(v),
      ];
      for (final s in labels) {
        final w = _measure(s, tick, scaler, dir).width;
        if (w > gutter) gutter = w;
      }
    }
    final inset = a == null ? 0.0 : gutter + S.x2;

    return Semantics(
      container: true,
      // Keeps `child` as its own node. Without it a container merges every
      // descendant into itself, so an interactive child's label is swallowed
      // by the frame's sentence and the control is unreachable — the same
      // outcome `excludeSemantics` had, by a different route.
      explicitChildNodes: true,
      // NOT `excludeSemantics: true`. That suppressed the bare axis ticks and
      // the doubled header — which was the point — but it deletes EVERY
      // descendant semantics node, and `child` is a descendant. On the sleep
      // screen the child is the `Scrubber`, so the one interactive control in
      // the chart vanished from the accessibility tree entirely. The
      // decoration is excluded piece by piece below instead, and `child` is
      // left reachable.
      label: [
        title,
        AppLocalizations.of(c)?.supplementMeasuredIn(uiText(c, unit)) ??
            'measured in $unit',
        // A keyed chart is masked by its section: what the plot hides, the
        // summary does not read out.
        if (!(section != null && Shown.waiting(c, section!))) ...[
        ?_spoken(c),
        if (band != null && a != null)
          usualRangeText(
            AppLocalizations.of(c),
            presentationText(AppLocalizations.of(c), a.format(band!.lo)),
            presentationText(AppLocalizations.of(c), a.format(band!.hi)),
            '',
          ),
        if (xLabels.length > 1)
          AppLocalizations.of(
                c,
              )?.supplementChartFromTo(xLabels.first, xLabels.last) ??
              'from ${xLabels.first} to ${xLabels.last}',
        if (legend.isNotEmpty)
          AppLocalizations.of(c)?.supplementChartLegend(
                [for (final (l, _) in legend) l].join(', '),
              ) ??
              'Key: ${[for (final (l, _) in legend) l].join(', ')}',
        ?footnote,
        ],
      ].join('. '),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // ── header: what it is, and what it is measured in ──
          // Title and unit share a line until the text scale makes that a
          // choice between truncating the title and dropping the unit — at
          // which point the unit moves under it. Neither is ever dropped.
          ExcludeSemantics(child: _header(c, p, scaler.scale(1) > 1.3)),
          const SizedBox(height: S.x3),

          Slow(section: section,
            child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          // ── plot, or the honest absence of one ──
          if (empty != null)
            ConstrainedBox(
              constraints: BoxConstraints(minHeight: height),
              child: Center(child: empty),
            )
          else
            SizedBox(
              height: height,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (a != null) ...[
                    // Tick numbers, spoken already as part of the frame's sentence.
                    ExcludeSemantics(
                      child: SizedBox(
                        width: gutter,
                        child: Stack(
                          children: [
                            for (var i = 0; i < labels.length; i++)
                              Positioned(
                                left: 0,
                                right: 0,
                                // Centred on its gridline, then clamped inside the
                                // plot so the top and bottom labels are not half cut.
                                top:
                                    (i / (labels.length - 1) * height -
                                            lineH / 2)
                                        .clamp(
                                          0.0,
                                          (height - lineH).clamp(0.0, height,
                                                ),
                                        ),
                                child: Text(
                                  labels[i],
                                  style: tick,
                                  textAlign: TextAlign.right,
                                  maxLines: 1,
                                  softWrap: false,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: S.x2),
                  ],
                  Expanded(
                    child: Stack(
                      children: [
                        if (a != null)
                          Positioned.fill(
                            child: CustomPaint(
                              painter: _Gridlines(labels.length, p.line),
                            ),
                          ),
                        if (band != null && a != null)
                          Positioned.fill(
                            child: BandLayer(
                              band!,
                              a,
                              bandColor ?? p.wash(p.ink3),
                            ),
                          ),
                        Positioned.fill(child: child),
                        // Above the curve, because a fill would swallow it —
                        // and it never absorbs a pointer, so the scrub
                        // underneath still works.
                        if (xMarks.isNotEmpty)
                          Positioned.fill(
                            child: CustomPaint(
                              painter: _XMarks(xMarks, p.ink3),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

          // ── x axis ──
          if (empty == null && xLabels.isNotEmpty)
            ExcludeSemantics(
              child: Padding(
                padding: EdgeInsets.only(top: S.x1, left: inset),
                child: Row(
                  children: [
                    for (var i = 0; i < xLabels.length; i++)
                      Expanded(
                        child: Text(
                          xLabels[i],
                          style: tick,
                          textAlign: i == 0
                              ? TextAlign.start
                              : i == xLabels.length - 1
                              ? TextAlign.end
                              : TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
              ),
            ),

          // ── legend ──
          // The band gets a visible key of its own; it is spoken once
          // already, in the frame's label above.
          if (legend.isNotEmpty || (band != null && a != null))
            ExcludeSemantics(
              child: Padding(
                padding: const EdgeInsets.only(top: S.x3),
                child: Wrap(
                  spacing: S.x3,
                  runSpacing: S.x1,
                  children: [
                    for (final (label, colour) in legend)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 9,
                            height: 9,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: colour,
                              // The swatch is the mark's real colour so the two match,
                              // and a pale mark still needs an edge to be findable.
                              border: Border.all(color: p.line, width: .5,
                                    ),
                            ),
                          ),
                          const SizedBox(width: S.x1),
                          // Flexible, because `Wrap` hands each item the frame's full
                          // width and no more: a key like "Breathing (br/min)" is wider
                          // than a 390 pt card at 2× text and overflowed the item
                          // rather than wrapping inside it.
                          Flexible(child: Text(label, style: tick)),
                        ],
                      ),
                    if (band != null && a != null)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 14,
                            height: 9,
                            decoration: BoxDecoration(
                              color: bandColor ?? p.wash(p.ink3),
                              borderRadius: R.rSm,
                              border: Border.all(color: p.line, width: .5,
                                    ),
                            ),
                          ),
                          const SizedBox(width: S.x1),
                          Flexible(
                            child: Text(
                              usualRangeText(
                                AppLocalizations.of(c),
                                presentationText(
                                    AppLocalizations.of(c), a.format(band!.lo),
                                      ),
                                presentationText(
                                    AppLocalizations.of(c), a.format(band!.hi),
                                      ),
                                '',
                              ),
                              style: tick,
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),

          if (footnote != null)
            ExcludeSemantics(
              child: Padding(
                padding: const EdgeInsets.only(top: S.x2),
                child: Text(footnote!, style: F.cap.copyWith(color: p.ink3),
                      ),
              ),
            ),
          ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The horizontal rules behind a plot, at the same fractions [ChartFrame]
/// prints its labels — one count, passed to both, so they cannot drift.
class _Gridlines extends CustomPainter implements GuideDecoration {
  final int n;
  final Color color;
  const _Gridlines(this.n, this.color);

  @override
  void paint(Canvas cv, Size s) {
    if (n < 2 || s.height <= 0) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    for (var i = 0; i < n; i++) {
      // Inset half a stroke so the first and last rules are drawn, not clipped.
      final y = (i / (n - 1) * s.height).clamp(.5, s.height - .5);
      cv.drawLine(Offset(0, y), Offset(s.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _Gridlines o) => o.n != n || o.color != color;
}

/// A break in the x direction — where the days on one side were not produced
/// the same way as the days on the other. Dotted and hairline-thin: provenance
/// is worth seeing and is not worth alarming anybody about.
class _XMarks extends CustomPainter implements GuideDecoration {
  final List<double> at;
  final Color color;
  const _XMarks(this.at, this.color);

  @override
  void paint(Canvas cv, Size s) {
    if (s.width <= 0 || s.height <= 0) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    for (final f in at) {
      final x = (f.clamp(0.0, 1.0) * s.width).clamp(.5, s.width - .5);
      for (var y = 0.0; y < s.height; y += 6) {
        final end = y + 3 > s.height ? s.height : y + 3;
        cv.drawLine(Offset(x, y), Offset(x, end), paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _XMarks o) => o.color != color || o.at != at;
}

/// The body of an empty [ChartFrame]. Says what is missing in words.
///
/// This is not a replacement for [StatusCard] — a metric that has no value
/// still renders one, with its why and its fix. This is the smaller case: the
/// number exists, the SERIES behind the picture does not.
class NoData extends StatelessWidget {
  final String? message;
  const NoData({super.key, this.message});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(LucideIcons.chartLine, size: 15, color: p.ink3),
        const SizedBox(width: S.x2),
        Flexible(
          child: Text(
            message ?? AppLocalizations.of(c)?.chartNoDataYet ?? 'No data yet',
            style: F.cap.copyWith(color: p.ink3),
            textAlign: TextAlign.center,
          ),
        ),
      ],
    );
  }
}

/// The pushed-screen header. Back → title → one optional action.
class NavBar extends StatelessWidget {
  final String title;
  final String sub;
  final Widget? trailing;
  final VoidCallback? onBack;

  /// Width of the trailing slot. Only [ActivitySummary] widens it, to fit a
  /// share icon beside an edit-type one — every other caller keeps the
  /// one-icon default.
  final double trailingWidth;

  const NavBar(
    this.title, {
    super.key,
    this.sub = '',
    this.trailing,
    this.onBack,
    this.trailingWidth = S.tap,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      child: Row(
        children: [
          Pressable(
            onTap: onBack ?? () => Navigator.maybePop(c),
            semanticLabel: AppLocalizations.of(c)?.supplementNavBack ?? 'Back',
            child: Icon(LucideIcons.chevronLeft, size: 24, color: p.ink),
          ),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  title,
                  style: F.head.copyWith(color: p.ink),
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                if (sub.isNotEmpty)
                  Text(
                    sub,
                    style: F.over.copyWith(color: p.ink3),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
          SizedBox(
            width: trailingWidth,
            child: Align(alignment: Alignment.centerRight, child: trailing),
          ),
        ],
      ),
    );
  }
}
