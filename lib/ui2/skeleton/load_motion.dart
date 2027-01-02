import 'package:flutter/widgets.dart';

/// A loading decision, delivered by the same boundary that owns its mask.
///
/// [resolve]: the value is here and the placeholder starts to go. [reveal]: the
/// default exit is over and the text beside the region starts to fade in; the
/// region may show what arrived. A resolve that has nothing to wait for says so
/// itself ([LoadMotionFrame.revealed]) and no reveal follows.
enum LoadMotionPhase { resolve, reveal, refresh, leave }

@immutable
class LoadMotionFrame {
  const LoadMotionFrame(this.phase,
      {this.pulse = 1, this.fade = 1, this.held = false,
      this.revealed = false, this.inked = false});
  final LoadMotionPhase phase;

  /// The placeholder clock's value on this frame: while a refresh holds, and on
  /// a resolve that ends placeholder ink, so the region can start from exactly
  /// the ink that was on screen.
  final double pulse, fade;

  /// On a resolve: it ends a refresh, so the region still shows its last reading
  /// of the same thing and may move on from it. False means a load-in: nothing
  /// on screen is about what arrived.
  final bool held;

  /// On a resolve: the region may show what arrived on this same frame.
  final bool revealed;

  /// On a refresh: the reading is held while it is read again, so it should look
  /// unsettled.
  final bool inked;
}

/// A region's loading presentation. Unspecified regions retain the usual fade.
@immutable
sealed class LoadMotion {
  const LoadMotion();
  static const LoadMotion fade = _FadeLoadMotion();
  ValueChanged<LoadMotionFrame>? get onFrame;

  /// The region paints its own handoff, so the loading mask stays out of it once
  /// the region has been told.
  bool get ownsMask => false;

  /// See [RingLoadMotion.reading].
  Object? get reading => null;

  /// See [RingLoadMotion.syncing].
  bool get syncing => false;
}

/// The child of a loading region that does not load with the usual fade: it says
/// how instead, so the region takes no option for it. It must be the region's own
/// child; deeper down it is only its [child].
class LoadMotionRegion extends StatelessWidget {
  const LoadMotionRegion({super.key, required this.motion, required this.child});
  final LoadMotion motion;
  final Widget child;

  /// How a region with this [child] loads.
  static LoadMotion of(Widget child) =>
      child is LoadMotionRegion ? child.motion : LoadMotion.fade;

  @override
  Widget build(BuildContext context) => child;
}

class _FadeLoadMotion extends LoadMotion {
  const _FadeLoadMotion();
  @override
  ValueChanged<LoadMotionFrame>? get onFrame => null;
}

/// A ring consumes the shared loading clock and paints its own handoff.
@immutable
final class RingLoadMotion extends LoadMotion {
  const RingLoadMotion({ValueChanged<LoadMotionFrame>? onFrame, this.reading, this.syncing = false}) : _onFrame = onFrame;
  final ValueChanged<LoadMotionFrame>? _onFrame;

  /// What the ring should show, compared with ==. A change with no read to wait
  /// for still takes the default exit, as the changed text beside it does. A ring
  /// that mounts while it is read again holds this one. Null for a ring with
  /// nothing to hold, and for one that shows changes at once.
  @override
  final Object? reading;

  /// A Sync may still replace [reading]. The ring dims as through a refresh,
  /// though the region is not pending: the text beside it does not change. What
  /// arrives meanwhile moves the ring under the dim.
  @override
  final bool syncing;
  @override
  bool get ownsMask => true;
  @override
  ValueChanged<LoadMotionFrame>? get onFrame => _onFrame;
}
