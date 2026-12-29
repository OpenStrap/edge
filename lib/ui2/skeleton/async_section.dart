import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import '../../l10n/app_localizations.dart';
import '../theme.dart';
import 'placeholder_paint.dart';
import 'settling_height.dart';
import 'load_memory.dart';
import 'loading_status.dart';
import 'load_motion.dart';
export 'load_motion.dart';
export 'loading_status.dart';
export 'load_cause.dart';
export 'shown.dart';

abstract interface class AsyncSectionContent<T> {
  Widget loaded(BuildContext context, T value);
  Widget pending(BuildContext context);
  Widget empty(BuildContext context);
  Widget failed(BuildContext context);
}

/// Presentation only. The caller owns requests and supplies complete query identities.
class AsyncSection<T> extends StatelessWidget {
  const AsyncSection({
    super.key,
    required this.pending,
    required this.value,
    required this.content,
    this.failed = false,
    this.query,
    this.valueQuery,
    this.structure,
  });
  final bool pending, failed;
  final T? value;
  final AsyncSectionContent<T> content;
  final Object? query, valueQuery;
  final Widget? structure;
  @override
  Widget build(BuildContext context) {
    final supported = query == valueQuery;
    final shown = supported ? value : null;
    final Widget body;
    if (failed && !pending) {
      body = content.failed(context);
    } else if (!supported || pending && shown == null) {
      body = content.pending(context);
    } else if (shown == null) {
      body = content.empty(context);
    } else {
      body = content.loaded(context, shown);
    }
    final mask = !(failed && !pending) && (!supported || pending);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ?structure,
        PendingContent(
          pending: mask,
          refreshing: supported && shown != null && pending,
          query: query,
          child: body,
        ),
      ],
    );
  }
}

/// The loading regions below say nothing to a screen reader: one beside them
/// already speaks for the whole section, which is read once.
class SilentLoading extends InheritedWidget {
  const SilentLoading({super.key, required super.child});
  @override
  bool updateShouldNotify(SilentLoading old) => false;
}

/// Masks a complete real-value region; keep retained structure outside this widget.
class PendingContent extends StatefulWidget {
  const PendingContent({
    super.key,
    required this.pending,
    required this.child,
    this.query,
    this.refreshing = false,
    this.memoryId,
    this.memoryScope,
    this.knownShape = true,
    this.pendingLabel,
    this.userInitiated = false,
  });

  /// Discards only presentation-memory RAM, simulating process reconstruction.
  @visibleForTesting
  static void resetMemoryForTesting() => LoadMemory.reset();

  LoadMotion get motion => LoadMotionRegion.of(child);
  final String? memoryId, memoryScope, pendingLabel;
  final bool knownShape, userInitiated;
  final Object? query;

  /// True only for a caller-witnessed accepted value of this same query.
  final bool refreshing;
  final bool pending;
  final Widget child;

  @override
  State<PendingContent> createState() => _PendingContentState();
}

// One eligible-region clock, inherited from the fork's _PendingPulse.
// Render listeners repaint without rebuilding their value widgets.
class _PendingPulse extends ChangeNotifier {
  static final shared = _PendingPulse();
  late final _ticker = Ticker((elapsed) {
    final phase = elapsed.inMicroseconds / 1100000 % 2;
    value = .78 + .22 * (phase <= 1 ? phase : 2 - phase);
    notifyListeners();
  });
  double value = .78;
  bool get running => hasListeners;
  void join(VoidCallback listener) {
    if (!hasListeners) {
      value = .78;
      _ticker.start();
    }
    addListener(listener);
  }

  void leave(VoidCallback listener) {
    removeListener(listener);
    if (!hasListeners) _ticker.stop();
  }
}

// Owner: each value boundary owns its debounce, fade and pulse eligibility.
class _PendingContentState extends State<PendingContent>
    with SingleTickerProviderStateMixin {
  late final _fade = AnimationController(
    vsync: this,
    duration: Motion.loadingFade,
  );
  Timer? _delay, _minimumInk;
  Widget? _oldChild;
  bool _presenting = false;
  final _positions = <ScrollPosition>[];
  bool _ink = false, _enabled = false, _reduced = false, _pulsing = false;
  bool _visibilityQueued = false, _nested = false;
  bool _dependenciesReady = false, _warmStarted = false;
  // A ring region (see [LoadMotion.ownsMask]) paints its own handoff. It is told
  // each decision here, skips the mask once it is told, and holds its arc through
  // a same-query refresh instead of fading it out: [_handedOff] drops the mask,
  // [_ringRefresh] is that hold, [_ringPulseJoined] its share of the pulse clock.
  // It keeps the timers of every other region: [_ringResolved] once it knows the
  // value is here. [_valueShown]: an accepted value of this query has been on
  // screen, so a new read has something to hold.
  bool _handedOff = false, _ringRefresh = false, _ringPulseJoined = false;
  bool _ringResolved = false, _valueShown = false;
  double? _lastRingPulse;
  bool get _ring => widget.motion.ownsMask;

  // A failed read leaves a ring on screen too, but one with nothing to hold.
  bool get _ringHolds =>
      _ring &&
      _valueShown &&
      (widget.refreshing || widget.motion.reading != null);

  @override
  void initState() {
    super.initState();
    // A parent that is loading could mask or fade this region a second time, so a
    // ring slot under any enclosing boundary is refused, active or not.
    assert(
      !_ring || context.findAncestorStateOfType<_PendingContentState>() == null,
      'A ring loading motion cannot sit under another PendingContent.',
    );
    _fade.value = 1;
    _fade.addListener(_onFade);
    _valueShown = !widget.pending ||
        widget.refreshing ||
        widget.motion.reading != null;
    if (widget.pending) {
      _begin();
    } else if (widget.motion.syncing) {
      _holdRing();
    }
  }

  void _begin({Widget? previous}) {
    _presenting = true;
    if (_ringHolds) {
      _showInk();
      return;
    }
    _handedOff = false;
    _oldChild = widget.refreshing ? previous ?? widget.child : null;
    if (_oldChild == null) {
      _showInk();
    } else {
      _ink = false;
      _fade.value = 1;
      _startExit();
    }
  }

  void _startExit() {
    // A held ring whose new reading is not a ring leaves by the default fade.
    if (!_ring) _ringRefresh = false;
    if (_delay != null) return;
    // Text that changes in place ([_presenting] is false) also lands at once then.
    if ((_ink || !_presenting) && (_reduced || !_enabled || _nested)) {
      _release();
      return;
    }
    if (!_ring) {
      _oldChild ??= widget.child;
    } else if (_presenting &&
        !widget.pending &&
        !(_ringRefresh && widget.motion.syncing)) {
      // Not under a Sync: more may arrive, so the dim outlasts this value.
      _tellResolved(revealed: false);
    }
    _warmStarted = false;
    _delay = Timer(Motion.loadingFade, () {
      _delay = null;
      if (!mounted) return;
      setState(() {
        _oldChild = null;
        if (widget.pending) {
          _showInk(incoming: true);
        } else {
          _release();
        }
      });
    });
    if (_dependenciesReady) _startExitAnimation();
  }

  void _startExitAnimation() {
    if (_warmStarted || _delay == null) return;
    _warmStarted = true;
    if (!_ring && !_reduced && _enabled && !_nested) {
      _fade.animateTo(0, duration: Motion.loadingFade);
    }
  }

  void _showInk({bool incoming = false}) {
    _ink = true;
    final held = _ringHolds;
    if (held) {
      _holdRing();
    } else {
      _handedOff = _ringResolved = false;
    }
    if (incoming && !held) {
      _playFade();
    } else {
      _fade.value = 1;
    }
    _minimumInk = Timer(Motion.loadingMinimum, () {
      _minimumInk = null;
      if (mounted && !widget.pending) setState(_startExit);
    });
  }

  // The ring keeps its arc, unmasked, while the reading it shows is read again.
  void _holdRing() {
    _handedOff = _ringRefresh = true;
    _ringResolved = false;
    // Joined here, not after the frame, so the pulse starts with the dimming
    // and with the ink of the text beside it. This can run mid-build, before a
    // list item has a position, so an off-screen ring leaves after the frame.
    _syncRingPulse(true);
    _queueVisibility();
    _tell(LoadMotionPhase.refresh, pulse: _lastRingPulse = _ringPulse);
  }

  void _release() {
    if (_ring) {
      _revealRing();
      return;
    }
    _valueShown = true;
    _presenting = false;
    _ink = false;
    _oldChild = null;
    _playFade();
    _queueVisibility();
  }

  void _playFade() {
    if (_reduced || !_enabled || _nested) {
      _fade.value = 1;
    } else {
      _fade.forward(from: 0);
    }
  }

  // The pulse is the shared placeholder clock, so rings that refresh together
  // beat together. Reduced motion and idle tickers keep it still.
  double get _ringPulse => _reduced || !_enabled ? 1 : _PendingPulse.shared.running ? _PendingPulse.shared.value : .78;

  // The brightness of the placeholder ink on screen, as [_RenderPending] draws it.
  double get _inkPulse => !_ink || _reduced
      ? 1
      : _pulsing ? _PendingPulse.shared.value : .78;

  void _tell(LoadMotionPhase phase,
          {double pulse = 1,
          double? fade,
          bool held = false,
          bool revealed = false}) =>
      widget.motion.onFrame?.call(LoadMotionFrame(phase,
          pulse: pulse,
          fade: fade ?? _fade.value,
          held: held,
          revealed: revealed,
          inked: _ringRefresh));

  // Only a moved pulse is sent: the clock's first tick repeats the value the
  // refresh frame already carried.
  void _onRingPulse() {
    final pulse = _ringPulse;
    if (pulse == _lastRingPulse) return;
    _lastRingPulse = pulse;
    _tell(LoadMotionPhase.refresh, pulse: pulse);
  }

  void _syncRingPulse(bool visible) {
    final wanted = _ringRefresh && visible && _enabled && !_reduced;
    if (wanted == _ringPulseJoined) return;
    _ringPulseJoined = wanted;
    wanted ? _PendingPulse.shared.join(_onRingPulse) : _PendingPulse.shared.leave(_onRingPulse);
  }

  // The value is here: the ring takes over from the mask and settles its own
  // placeholder ink while the text beside it fades out.
  void _tellResolved({required bool revealed}) {
    // Read before the ink is retired.
    final pulse = _inkPulse, held = _valueShown, fade = _ink ? _fade.value : 1.0;
    _ringRefresh = false;
    _syncRingPulse(false);
    _fade.value = 1;
    _handedOff = _ringResolved = true;
    _tell(LoadMotionPhase.resolve,
        pulse: pulse, fade: fade, held: held, revealed: revealed);
  }

  // The exit is over, or there was none to wait for. A ring is always told, also
  // one that took over a region whose default exit was still running: it holds
  // back what it has until it is.
  void _revealRing() {
    final held = _valueShown, resolved = _ringResolved;
    if (!resolved) _tellResolved(revealed: true);
    _retire();
    _fade.value = 1;
    _handedOff = _valueShown = true;
    if (resolved) _tell(LoadMotionPhase.reveal, held: held);
    // More may arrive: the ring moves to this value under the dim.
    if (widget.motion.syncing) _holdRing();
    _queueVisibility();
  }

  void _retire() {
    _ringRefresh = _ringResolved = false;
    _syncRingPulse(false);
    _delay?.cancel();
    _minimumInk?.cancel();
    _delay = _minimumInk = null;
    _oldChild = null;
    _ink = _presenting = _pulsing = false;
    _fade.stop();
  }

  @override
  void didUpdateWidget(PendingContent old) {
    super.didUpdateWidget(old);
    if (old.query != widget.query) {
      _retire();
      // Different identities cannot retain readings or callbacks from the old query.
      if (widget.pending) {
        _handedOff = _valueShown = false;
        // The old day is gone at once everywhere; a ring's ink then fades in, so
        // the dial does not swap one full ring for another in a frame.
        _showInk(incoming: _ring);
        _presenting = true;
        _tell(LoadMotionPhase.leave);
      } else {
        // A cached day has nothing to leave: it loads in on this frame.
        _valueShown = false;
        if (_ring) {
          _revealRing();
        } else {
          _fade.value = 1;
        }
      }
    } else if (!old.pending && widget.pending && !_presenting) {
      final previous = old.child;
      _retire();
      _begin(previous: previous);
    } else if (old.pending &&
        !widget.pending &&
        _delay == null &&
        _minimumInk == null) {
      _startExit();
    } else if (!_presenting && old.motion.syncing != widget.motion.syncing) {
      if (widget.motion.syncing) {
        _holdRing();
        // A new reading in the same rebuild still moves the ring, under the dim.
        if (old.motion.reading != widget.motion.reading &&
            widget.motion.reading != null) {
          _startExit();
        }
      } else if (_ring) {
        _tellResolved(revealed: false);
        _startExit();
      } else {
        _retire();
      }
    } else if (_ring &&
        !_presenting &&
        old.motion.reading != widget.motion.reading &&
        widget.motion.reading != null) {
      _startExit();
    }
    _queueVisibility();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _nested =
        context.dependOnInheritedWidgetOfExactType<_PendingScope>()?.active ??
        false;
    _dependenciesReady = true;
    _enabled = TickerMode.valuesOf(context).enabled;
    _reduced = !Motion.enabled(context);
    if (!_enabled || _reduced || _nested) {
      _pulsing = false;
      _fade.value = 1;
    }
    _startExitAnimation();
    for (final position in _positions) {
      position.removeListener(_queueVisibility);
    }
    _positions.clear();
    context.visitAncestorElements((element) {
      if (element is StatefulElement && element.state is ScrollableState) {
        final position = (element.state as ScrollableState).position;
        _positions.add(position);
        position.addListener(_queueVisibility);
      }
      return true;
    });
    _queueVisibility();
  }

  // A fade set from didUpdateWidget runs mid-build, where render geometry is
  // not yet valid (a sliver child has no position); check after the frame.
  void _onFade() => SchedulerBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks
      ? _queueVisibility()
      : _checkVisibility();

  void _queueVisibility() {
    if (_visibilityQueued) return;
    _visibilityQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityQueued = false;
      if (mounted) _checkVisibility();
    });
  }

  bool _inViewport() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    var bounds = MatrixUtils.transformRect(
      box.getTransformTo(null),
      Offset.zero & box.size,
    );
    RenderObject? ancestor = box;
    while (ancestor != null) {
      if (ancestor is RenderOffstage && ancestor.offstage) return false;
      final parent = ancestor.parent;
      final clip = parent?.describeApproximatePaintClip(ancestor);
      if (clip != null) {
        bounds = bounds.intersect(
          MatrixUtils.transformRect(parent!.getTransformTo(null), clip),
        );
      }
      if (bounds.isEmpty) return false;
      ancestor = ancestor.parent;
    }
    final view = View.of(context);
    return bounds.overlaps(
      Offset.zero & (view.physicalSize / view.devicePixelRatio),
    );
  }

  void _checkVisibility() {
    if (!mounted) return;
    // Geometry only matters for the pulses and for an in-flight fade.
    if (!_pulsing && !_ringRefresh && !_fade.isAnimating &&
        !(_presenting && _ink)) {
      return;
    }
    final visible = _inViewport();
    final wanted =
        _presenting && _ink && _enabled && !_reduced && !_nested && visible;
    if (_pulsing != wanted) setState(() => _pulsing = wanted);
    _syncRingPulse(visible);
    // An empty region is not off screen, and what lands in it may be text: its
    // fade keeps time with the regions beside it.
    final box = context.findRenderObject();
    final empty = box is RenderBox && box.hasSize && box.size.isEmpty;
    if (!visible && !empty && _fade.isAnimating) {
      _fade.value = _oldChild != null ? 0 : 1;
    }
  }

  @override
  void dispose() {
    _retire();
    for (final position in _positions) {
      position.removeListener(_queueVisibility);
    }
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _fade,
    child: _oldChild ?? widget.child,
    builder: (context, child) {
      final value = widget.memoryId == null
          ? child!
          : RememberedLayout(
              id: widget.memoryId!,
              scope: widget.memoryScope,
              pending: _presenting && _ink,
              knownShape: widget.knownShape,
              child: child!,
            );
      final bypass = _ring && _handedOff;
      final body = _PendingScope(
        active: _nested || _presenting || _fade.isAnimating,
        child: Semantics(
          label: _presenting &&
                  !_nested &&
                  widget.pendingLabel == null &&
                  context.getInheritedWidgetOfExactType<SilentLoading>() == null
              ? (widget.refreshing
                  ? AppLocalizations.of(context)?.loadingUpdating ?? 'Updating'
                  : AppLocalizations.of(context)?.loadingPlain ?? 'Loading')
              : null,
          child: ExcludeFocus(
            excluding: _presenting,
            child: ExcludeSemantics(
              excluding: _presenting,
              child: IgnorePointer(
                ignoring: _presenting,
                child: SettlingHeight(
                  child: _PendingMask(
                    pending: _ink && !_nested && !bypass,
                    outgoing: _oldChild != null && !bypass,
                    onComposition: _queueVisibility,
                    fade: _nested || bypass ? 1 : _fade.value,
                    pulse: _reduced ? 1 : .78,
                    pulseActive: _pulsing,
                    child: value,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      return widget.pendingLabel == null
          ? body
          : LoadingStatus(
              pending: _presenting,
              query: widget.query,
              label: widget.pendingLabel!,
              userInitiated: widget.userInitiated,
              child: body,
            );
    },
  );
}

// The outer active boundary owns painting and announcements for nested values.
class _PendingScope extends InheritedWidget {
  const _PendingScope({required this.active, required super.child});
  final bool active;
  @override
  bool updateShouldNotify(_PendingScope oldWidget) =>
      active != oldWidget.active;
}

class _PendingMask extends SingleChildRenderObjectWidget {
  const _PendingMask({
    required this.pending,
    required this.outgoing,
    required this.onComposition,
    required this.fade,
    required this.pulse,
    required this.pulseActive,
    required super.child,
  });
  final VoidCallback onComposition;
  final double fade, pulse;
  final bool pending, outgoing, pulseActive;
  @override
  RenderObject createRenderObject(BuildContext context) => _RenderPending(
    context as Element,
    pending,
    outgoing,
    fade,
    pulse,
    pulseActive,
    onComposition,
  );
  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderPending renderObject,
  ) {
    renderObject
      ..pending = pending
      ..outgoing = outgoing
      ..fade = fade
      ..pulse = pulse
      ..pulseActive = pulseActive;
  }
}

class _RenderPending extends RenderProxyBox {
  _RenderPending(
    this.element,
    this._pending,
    this._outgoing,
    this._fade,
    this._pulse,
    this._pulseActive,
    VoidCallback onComposition,
  ) {
    final layer = OffsetLayer();
    _removeComposition = layer.addCompositionCallback((_) => onComposition());
    _visibility.layer = layer;
  }
  final _visibility = LayerHandle<OffsetLayer>();

  /// [paint] always pushes a layer. Without this an ancestor that scales or
  /// clips does it on a canvas the layer does not inherit, and it is lost.
  @override
  bool get alwaysNeedsCompositing => true;
  late final VoidCallback _removeComposition;

  bool _pulseActive, _listening = false;
  set pulseActive(bool active) {
    _pulseActive = active;
    _updatePulse();
  }

  void _updatePulse() {
    final wanted = attached && _pending && _pulseActive;
    if (wanted == _listening) return;
    _listening = wanted;
    if (wanted) {
      _PendingPulse.shared.join(markNeedsPaint);
    } else {
      _PendingPulse.shared.leave(markNeedsPaint);
    }
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _updatePulse();
  }

  @override
  void detach() {
    super.detach();
    _updatePulse();
  }

  @override
  void dispose() {
    _removeComposition();
    _visibility.layer = null;
    super.dispose();
  }

  bool _outgoing;
  set outgoing(bool value) {
    if (_outgoing == value) return;
    _outgoing = value;
    markNeedsPaint();
  }

  double _fade, _pulse;
  set fade(double value) {
    if (_fade == value) return;
    _fade = value;
    markNeedsPaint();
  }

  set pulse(double value) {
    if (_pulse == value) return;
    _pulse = value;
    markNeedsPaint();
  }

  final Element element;
  bool _pending;
  set pending(bool value) {
    if (_pending == value) return;
    _pending = value;
    _updatePulse();
    child?.clearSemantics();
    markNeedsSemanticsUpdate();
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    context.pushLayer(_visibility.layer!, _paintValue, offset);
  }

  void _paintValue(PaintingContext context, Offset offset) {
    if (child == null) return;
    if (!_pending) {
      if (_fade == 1) {
        super.paint(context, offset);
      } else {
        // Content fades in and out; the card it sits on does not. Text, plots
        // and images take the fade while surfaces, outlines and icons keep
        // full opacity. Arrival runs down the region; departure is uniform.
        GuidePlaceholderPaint.reveal(element, fade: _fade,
                directional: !_outgoing)
            .paint(context, child!, offset, size);
      }
      return;
    }
    GuidePlaceholderPaint.of(
      element,
      fade: _fade,
      pulse: _listening ? _PendingPulse.shared.value : _pulse,
      maskValues: true,
    ).paint(context, child!, offset, size);
  }
}
/// A single accepted, formatted field. The section supplies identity and cause;
/// this widget never starts a request or compares unformatted health values.
class AcceptedText extends StatefulWidget {
  const AcceptedText({super.key, required this.text, required this.query,
    this.semanticsLabel, this.style, this.textAlign, this.animate = true,
    this.maxLines, this.overflow});
  final String text;
  final Object query;
  final String? semanticsLabel;
  final TextStyle? style;
  final TextAlign? textAlign;
  final bool animate;
  final int? maxLines;
  final TextOverflow? overflow;
  @override
  State<AcceptedText> createState() => _AcceptedTextState();
}

// Owner: this field owns its accepted display and one transition clock.
class _AcceptedTextState extends State<AcceptedText>
    with SingleTickerProviderStateMixin {
  late final _clock = AnimationController(vsync: this,
    duration: Motion.loadingFade * 2)..addListener(_tick);
  late String _text = widget.text;
  late String? _spoken = widget.semanticsLabel;
  bool _settle = false;
  bool get _changed => _text != widget.text || _spoken != widget.semanticsLabel;
  void _accept() {
    _text = widget.text;
    _spoken = widget.semanticsLabel;
  }
  void _tick() {
    if (!mounted) return;
    setState(() { if (_clock.value >= .5) _accept(); });
  }
  @override
  void didUpdateWidget(AcceptedText old) {
    super.didUpdateWidget(old);
    if (old.query != widget.query || !old.animate || !widget.animate || _settle) {
      _clock.stop();
      _clock.value = 1;
      _accept();
    } else if ((old.text != widget.text || old.semanticsLabel != widget.semanticsLabel)
        && _changed && (!_clock.isAnimating || _clock.value >= .5)) {
      _clock.forward(from: 0);
    }
  }
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settle = !TickerMode.valuesOf(context).enabled || !Motion.enabled(context);
    if (_settle) { _clock.stop(); _clock.value = 1; _accept(); }
  }
  @override
  void dispose() { _clock.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) {
    final phase = _clock.value;
    return _PendingMask(pending: false, outgoing: true,
      onComposition: () {}, pulse: 1, pulseActive: false,
      fade: !_clock.isAnimating ? 1 : (phase < .5 ? 1 - phase * 2 : phase * 2 - 1),
      child: Text(_text, style: widget.style, textAlign: widget.textAlign,
        maxLines: widget.maxLines, overflow: widget.overflow, semanticsLabel: _spoken));
  }
}
