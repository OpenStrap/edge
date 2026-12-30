// Replaces content at paint time. Decorations keep their own paint; there is
// no erase/fill over the card, so gradients, images and icon controls survive.
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../guides/guide_accordion.dart';
import '../grammar.dart' show ChartFrame;
import '../theme.dart';
import '../guides/guide_dim.dart' show GuideKeepsControls;
import 'guide_plot.dart';
import 'load_memory.dart' show PendingFillRender;
import 'skeleton.dart';

class GuidePlaceholderPaint {
  final Set<RenderParagraph> paragraphs;
  final Map<RenderParagraph, Color> inks;
  final Set<RenderParagraph> hidden;
  final Set<RenderCustomPaint> plots;
  final Set<RenderCustomPaint> framePaint;
  final RenderParagraph? title;
  final P palette;
  final double fade, pulse;
  final bool maskValues;

  /// Paint the real content, with only its leaves at [fade]. Used when a
  /// value arrives or leaves: the card it sits on never fades with it.
  final bool revealContent;

  /// A reveal that runs down the region instead of one uniform alpha.
  final bool directional;
  final Set<RenderImage> images;
  GuidePlaceholderPaint._(
    this.paragraphs,
    this.inks,
    this.hidden,
    this.plots,
    this.framePaint,
    this.title,
    this.palette,
    this.fade,
    this.pulse, {
    this.maskValues = false,
    this.revealContent = false,
    this.directional = false,
    this.images = const {},
  });

  /// The real content under [unit] with its text, plots and images at [fade].
  /// Surfaces, outlines and icons keep full opacity: the same leaves the
  /// placeholder substitutes are the only ones that fade.
  factory GuidePlaceholderPaint.reveal(Element unit,
          {required double fade, bool directional = true}) =>
      GuidePlaceholderPaint.of(unit, fade: fade, pulse: 1, maskValues: true,
          revealContent: true, directional: directional);

  factory GuidePlaceholderPaint.of(
    Element unit, {
    required double fade,
    required double pulse,
    GuideKeepsControls? keeps,
    bool maskValues = false,
    bool revealContent = false,
    bool directional = false,
  }) {
    final paragraphs = <RenderParagraph>{};
    final images = <RenderImage>{};
    final inks = <RenderParagraph, Color>{};
    final hidden = <RenderParagraph>{};
    final plots = <RenderCustomPaint>{};
    final framePaint = <RenderCustomPaint>{};
    var card = isGuideCard(unit.widget);
    final palette = paletteOf(unit);
    // [frame] is the nearest ChartFrame above [e], carried down the walk so it is
    // not searched for from every leaf on every tick.
    void visit(Element e, ChartFrame? frame) {
      final w = e.widget;
      if (w is GuideNavigationHeader || isGuideChromeWidget(w)) return;
      if (w is Icon || w is ImageIcon ||
          !maskValues && (w is Image || w is RawImage)) {
        return;
      }
      // A control the guide keeps real (the previous or next step's target and the buttons beside
      // it) keeps its own labels inside a placeholder card [guide_r5_scenes_test R5-7].
      if (!identical(e, unit) && keeps != null && keeps.keepsControl(e)) return;
      if (isGuideCard(w)) card = true;
      final ro = e is RenderObjectElement ? e.renderObject : null;
      if (maskValues && ro is RenderImage) images.add(ro);
      if (ro is RenderCustomPaint &&
          (ro.painter is GuidePlot || ro.foregroundPainter is GuidePlot)) {
        plots.add(ro);
        return; // axes/labels belong to the plot too
      }
      // A chart frame's own paint is axes and gridlines; a painter that never declared
      // itself ([guide_plot.dart]) or that marks data over a plot is hidden too. Only
      // its child is painted. CLAIM(guide-painters-classified).
      if (ro is RenderCustomPaint &&
          (frame != null ||
              !guideKeepsPainter(ro.painter) ||
              !guideKeepsPainter(ro.foregroundPainter))) {
        framePaint.add(ro);
      }
      if (ro is RenderParagraph) {
        if (frame != null && ro.text.toPlainText() != frame.title) {
          hidden.add(ro);
          return;
        }
        paragraphs.add(ro);
        inks[ro] = placeholderBarColor(placeholderSurfaceOf(e, palette.bg));
        return;
      }
      final below = w.runtimeType == ChartFrame ? w as ChartFrame : frame;
      e.debugVisitOnstageChildren((child) => visit(child, below));
    }

    visit(unit, unit.findAncestorWidgetOfExactType<ChartFrame>());
    return GuidePlaceholderPaint._(
      paragraphs,
      inks,
      hidden,
      plots,
      framePaint,
      !maskValues && card ? paragraphs.firstOrNull : null,
      palette,
      fade,
      pulse,
      maskValues: maskValues,
      revealContent: revealContent,
      directional: directional,
      images: images,
    );
  }

  factory GuidePlaceholderPaint.paragraphs(
    Set<RenderParagraph> paragraphs,
    P palette, {
    required double fade,
    required double pulse,
  }) => GuidePlaceholderPaint._(
    paragraphs,
    {for (final p in paragraphs) p: placeholderBarColor(palette.bg)},
    {},
    {},
    {},
    null,
    palette,
    fade,
    pulse,
  );

  void paint(
    PaintingContext context,
    RenderBox child,
    Offset offset,
    Size size,
  ) {
    final layer = OffsetLayer();
    context.pushLayer(layer, (_, at) {
      final content = _PlaceholderContext(layer, at & size, this, at & size);
      content.paintContents(child, at);
    }, offset);
  }
}

/// A paint context is propagated through clips, opacity and transforms. Nested
/// repaint boundaries are painted here while a guide replaces their leaves;
/// their cached original pictures must not reintroduce hidden data/axes.
class _PlaceholderContext extends PaintingContext {
  final GuidePlaceholderPaint treatment;

  /// The whole region being painted, which a reveal's direction spans.
  final Rect region;
  _PlaceholderContext(
    super.containerLayer,
    super.estimatedBounds,
    this.treatment,
    this.region,
  );

  void paintContents(RenderBox child, Offset offset) {
    try {
      paintChild(child, offset);
    } finally {
      stopRecordingIfNeeded();
    }
  }

  @override
  PaintingContext createChildContext(ContainerLayer childLayer, Rect bounds) =>
      _PlaceholderContext(childLayer, bounds, treatment, region);

  void _paintShapes(Iterable<SkeletonShape> shapes, Rect bounds) {
    final t = treatment;
    // Guide fades dim titles; value fades instead apply to every substitute leaf.
    if (t.maskValues) {
      canvas.saveLayer(
        bounds,
        Paint()..color = Color.fromRGBO(255, 255, 255, t.fade),
      );
    }
    paintSkeletonShapes(
      canvas,
      shapes,
      t.palette,
      fade: t.maskValues ? 1 : t.fade,
      pulse: t.pulse,
    );
    if (t.maskValues) canvas.restore();
  }

  // A leaf painted for real, then masked by the reveal. The reveal runs down
  // the whole region, so upper content arrives a little before lower content
  // even when they sit in different leaves.
  void _revealLeaf(Rect bounds, void Function() paint) {
    final fade = treatment.fade;
    if (!treatment.directional) {
      // One alpha operation, rounded as an opacity layer rounds it.
      canvas.saveLayer(
        null,
        Paint()..color = Color.fromARGB((fade * 255).round(), 255, 255, 255),
      );
      paint();
      canvas.restore();
      return;
    }
    final travel = .2 * fade * (1 - fade);
    canvas.saveLayer(null, Paint());
    paint();
    canvas.drawRect(
      bounds.inflate(16),
      Paint()
        ..blendMode = BlendMode.dstIn
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            C.white.withValues(alpha: fade + travel),
            C.white.withValues(alpha: fade - travel),
          ],
        ).createShader(region),
    );
    canvas.restore();
  }

  void _paintReal(RenderObject child, Offset offset) {
    if (child.isRepaintBoundary) {
      child.paint(this, offset);
    } else {
      super.paintChild(child, offset);
    }
  }

  void _reveal(RenderObject child, Offset offset) {
    final t = treatment;
    if (child is RenderParagraph &&
            (t.paragraphs.contains(child) || t.hidden.contains(child)) ||
        child is RenderImage && t.images.contains(child) ||
        child is RenderCustomPaint && t.plots.contains(child)) {
      _revealLeaf(offset & (child as RenderBox).size,
          () => _paintReal(child, offset));
      return;
    }
    if (child is RenderCustomPaint && t.framePaint.contains(child)) {
      // A chart frame's own marks fade; whatever it wraps is visited, so a
      // card inside it keeps its paint.
      void painted(CustomPainter? painter) {
        if (painter == null) return;
        _revealLeaf(offset & child.size, () {
          canvas.save();
          canvas.translate(offset.dx, offset.dy);
          painter.paint(canvas, child.size);
          canvas.restore();
        });
      }
      painted(child.painter);
      final content = child.child;
      if (content != null) paintChild(content, offset);
      painted(child.foregroundPainter);
      return;
    }
    _paintReal(child, offset);
  }

  @override
  void paintChild(RenderObject child, Offset offset) {
    final t = treatment;
    if (t.revealContent) {
      _reveal(child, offset);
      return;
    }
    if (t.maskValues && child is PendingFillRender && child is RenderBox) {
      canvas.saveLayer(
        offset & child.size,
        Paint()..color = Color.fromRGBO(255, 255, 255, t.fade),
      );
      (child as PendingFillRender).paintPendingFill(this, offset, t.pulse);
      canvas.restore();
    }
    if (child is RenderImage && t.images.contains(child)) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(offset & child.size, const Radius.circular(4)),
        Paint()
          ..color = HSVColor.fromColor(placeholderBarColor(t.palette.bg))
              .withValue(
                HSVColor.fromColor(placeholderBarColor(t.palette.bg)).value *
                    t.pulse,
              )
              .toColor()
              .withValues(alpha: t.fade),
      );
      return;
    }
    if (child is RenderParagraph && t.hidden.contains(child)) return;
    if (child is RenderParagraph && t.paragraphs.contains(child)) {
      if (identical(child, t.title)) {
        // Tint the title's glyphs, not the rectangle behind them. A placeholder
        // cannot replace or darken a patch of the card's own surface.
        canvas.saveLayer(
          offset & child.size,
          Paint()
            ..colorFilter = ColorFilter.mode(
              t.palette.bg.withValues(alpha: kDimOpacity * t.fade),
              BlendMode.srcATop,
            ),
        );
        super.paintChild(child, offset);
        canvas.restore();
      } else {
        final pigment = t.inks[child] ?? placeholderBarColor(t.palette.bg);
        final shapes = skeletonOfParagraph(child, t.palette.bg);
        canvas.save();
        canvas.translate(offset.dx, offset.dy);
        _paintShapes([
          for (final s in shapes)
            SkeletonShape(
              kind: s.kind,
              rect: s.rect,
              section: s.section,
              color: pigment,
            ),
        ], Offset.zero & child.size);
        canvas.restore();
      }
      return;
    }
    if (child is RenderCustomPaint && t.plots.contains(child)) {
      final plot =
          guidePlotOf(child.painter) ?? guidePlotOf(child.foregroundPainter);
      if (plot == null) return;
      _paintShapes([
        SkeletonShape(
          // A dial is an empty ring track, a chart one wave: neither carries a value.
          kind: skeletonKindOfPlot(plot),
          rect: offset & child.size,
          section: 0,
          color: mutedGuideColor(plot.guideLineColor),
          stroke: plot is GuideRingStroke
              ? (plot as GuideRingStroke).stroke
              : null,
        ),
      ], offset & child.size);
      if (t.maskValues && plot is PlaceholderMark) {
        canvas.save();
        canvas.translate(offset.dx, offset.dy);
        (plot as PlaceholderMark).paintMark(canvas, child.size);
        canvas.restore();
      }
      return;
    }
    if (child is RenderCustomPaint && t.framePaint.contains(child)) {
      final content = child.child;
      if (content != null) paintChild(content, offset);
      return;
    }
    if (child.isRepaintBoundary) {
      child.paint(this, offset);
    } else {
      super.paintChild(child, offset);
    }
  }
}
