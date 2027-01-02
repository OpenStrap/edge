// live_splits.dart — PURE: the splits of a route still being recorded, with
// paused time taken out of every split's clock, and the same rule for a saved
// route ([withoutPauses]).
//
// A thin wrapper over [computeSplits]. Pauses (manual and auto) are removed by
// sliding every later fix back by the paused time before it, and any segment
// that touches a pause counts no distance, so walking about while paused does
// not land in a split with no time attached. Saved splits do the same with the
// spans on the session row; a session saved without them runs on wall time.

import 'route_math.dart';
import 'route_models.dart';

class LiveSplitView {
  const LiveSplitView({
    this.completed = const [],
    this.currentMeters = 0,
    this.currentSec = 0,
    this.paceSecPerUnit,
  });

  /// Whole splits, oldest first.
  final List<Split> completed;

  /// Distance and moving time into the split in progress.
  final double currentMeters;
  final int currentSec;

  /// Seconds per split unit over the split in progress. Null until there is
  /// enough of it (100 m and 20 s) for a pace that is not GPS jitter.
  final double? paceSecPerUnit;

  static const empty = LiveSplitView();
}

/// [pausedMs] are (start, end) epoch-ms spans. Fewer than two fixes (no GPS,
/// no permission, just started) is an empty view, never a made-up pace.
LiveSplitView liveSplits(
  List<RoutePoint> pts, {
  required double unitMeters,
  List<(int, int)> pausedMs = const [],
}) {
  if (pts.length < 2 || unitMeters <= 0) return LiveSplitView.empty;
  final active = withoutPauses(pts, const [], pausedMs);
  final all = computeSplits(active.pts, const [],
      unitMeters: unitMeters, breakBefore: active.breaks);
  final done = [for (final s in all) if (s.meters >= unitMeters) s];
  final cur = all.isNotEmpty && all.last.meters < unitMeters ? all.last : null;
  final m = cur?.meters ?? 0.0;
  final t = cur?.durationSec ?? 0;
  return LiveSplitView(
    completed: done,
    currentMeters: m,
    currentSec: t,
    paceSecPerUnit: m >= 100 && t >= 20 ? t / m * unitMeters : null,
  );
}

/// A route and its heart rate on the session's own clock: [spans] cut out of
/// the timestamps, no heart rate from inside them, and [breaks] for the
/// `breakBefore` of [computeSplits] and [totalDistanceMeters].
({List<RoutePoint> pts, List<HrSample> hr, Set<int> breaks}) withoutPauses(
    List<RoutePoint> pts, List<HrSample> hr, List<(int, int)> spans) {
  if (spans.isEmpty) return (pts: pts, hr: hr, breaks: const {});
  final sorted = [...spans]..sort((a, b) => a.$1.compareTo(b.$1));
  return (
    pts: [
      for (final p in pts)
        RoutePoint(
          seq: p.seq,
          tsMs: p.tsMs - _pausedBefore(p.tsMs, sorted),
          lat: p.lat,
          lng: p.lng,
          alt: p.alt,
          accuracy: p.accuracy,
          speed: p.speed,
        ),
    ],
    hr: [
      for (final h in hr)
        if (!sorted.any((s) => h.tsMs >= s.$1 && h.tsMs < s.$2))
          HrSample(tsMs: h.tsMs - _pausedBefore(h.tsMs, sorted), hr: h.hr),
    ],
    breaks: touchingPause(pts, spans),
  );
}

int _pausedBefore(int ts, List<(int, int)> sorted) {
  var sum = 0;
  for (final (a, b) in sorted) {
    if (a >= ts) break;
    sum += (b < ts ? b : ts) - a;
  }
  return sum;
}

/// Indexes of fixes whose segment from the previous fix overlaps a pause.
Set<int> touchingPause(List<RoutePoint> pts, List<(int, int)> spans) {
  if (spans.isEmpty) return const {};
  return {
    for (var i = 1; i < pts.length; i++)
      if (spans.any((s) => pts[i - 1].tsMs < s.$2 && pts[i].tsMs > s.$1)) i,
  };
}
