// Pure route analytics — distance, splits, and HR-zone segmentation.
//
// Everything here is a pure function of its inputs (no DB, no I/O, no clock),
// so it is directly unit-testable and shared by the repository (splits) and the
// UI (zone-coloured polylines). Distance is latlong2's haversine great-circle
// calculator (WGS84 equatorial radius, not our old mean-radius constant — a
// ~0.1% difference, well under GPS fix noise); good to well under a metre at
// running scale.

import 'dart:math' as math;

import 'package:latlong2/latlong.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;

import 'route_models.dart';

const double kMetersPerKm = 1000.0;
const double kMetersPerMile = 1609.344;

/// Fastest plausible sustained ground speed for any route-eligible activity
/// (run / walk / cycle) — ~90 km/h covers a hard cycling descent with margin.
const double kMaxPlausibleSpeedMps = 25.0;

/// Floor for the per-segment jump allowance: a 1 s GPS jitter spike is still
/// rejected even though 1 s × max speed would only allow 25 m.
const double kMinJumpAllowanceM = 200.0;

/// True when a segment of [meters] covered in [dtMs] is a GPS artifact rather
/// than plausible travel: the allowance scales with the TIME between the fixes
/// (gap seconds × plausible max speed, floored at [minJumpM]) — so a genuine
/// 5-minute signal gap allows the kilometres the athlete could really have
/// covered, while a 1 s teleport is still rejected.
bool isImplausibleSegment(
  double meters,
  int dtMs, {
  double minJumpM = kMinJumpAllowanceM,
  double maxSpeedMps = kMaxPlausibleSpeedMps,
}) {
  final gapSec = dtMs <= 0 ? 1.0 : dtMs / 1000.0;
  final allowed = math.max(minJumpM, gapSec * maxSpeedMps);
  return meters > allowed;
}

/// Exponential moving average for instantaneous speed. Raw GPS speed (even
/// the platform's Doppler-derived value) jitters fix-to-fix; a live "current
/// pace" readout built straight off it visibly flickers. [alpha] is the
/// weight given to the new sample — lower = smoother but slower to react to a
/// genuine pace change. 0.15 settles a step change in ~6-7 fixes while
/// damping single-fix Doppler/multipath noise harder than 0.25 did — a real
/// user report of transient implausible live-pace readings (e.g. "1:45/km"
/// for a jog) showed 0.25 still let a single noisy fix swing the displayed
/// pace too far for one fix's worth of real signal.
double emaSpeed(double? prevSmoothed, double raw, {double alpha = 0.15}) {
  if (prevSmoothed == null) return raw;
  return prevSmoothed + alpha * (raw - prevSmoothed);
}

/// Instantaneous speed (m/s) derived from two consecutive fixes, for when the
/// platform doesn't report `Position.speed` (some Android devices, or the
/// first fix). Less accurate than a real Doppler speed — position-fix jitter
/// is amplified by dividing a short distance by a short time — so callers
/// should prefer [GpsSample.speed] when present and only fall back to this.
double? fallbackSpeedMps(RoutePoint? prev, RoutePoint cur) {
  if (prev == null) return null;
  final dtSec = (cur.tsMs - prev.tsMs) / 1000.0;
  if (dtSec <= 0) return null;
  final m = haversineMeters(prev.lat, prev.lng, cur.lat, cur.lng);
  return m / dtSec;
}

/// Great-circle distance in metres between two lat/lng points.
const _distance = DistanceHaversine(roundResult: false);
double haversineMeters(double lat1, double lng1, double lat2, double lng2) =>
    _distance.distance(LatLng(lat1, lng1), LatLng(lat2, lng2));

/// Total path length in metres over an ordered list of route points.
/// Implausible segments (a teleport across a recording gap — see
/// [isImplausibleSegment]) are treated as SEGMENT BREAKS and contribute no
/// distance, so a signal gap can't inflate the total. [breakBefore] is as for
/// [computeSplits].
double totalDistanceMeters(List<RoutePoint> pts,
    {Set<int> breakBefore = const {}}) {
  var sum = 0.0;
  for (var i = 1; i < pts.length; i++) {
    if (breakBefore.contains(i)) continue;
    final m = haversineMeters(
        pts[i - 1].lat, pts[i - 1].lng, pts[i].lat, pts[i].lng);
    if (isImplausibleSegment(m, pts[i].tsMs - pts[i - 1].tsMs)) continue;
    sum += m;
  }
  return sum;
}

/// Moving time in seconds: the sum of inter-fix intervals, EXCLUDING gaps
/// longer than [maxGapSec] (paused at a light, screen off, signal lost — the
/// distance filter means standing still produces no fixes, so long gaps are
/// non-moving time and must not dilute the pace).
int movingSeconds(List<RoutePoint> pts, {int maxGapSec = 60}) {
  if (pts.length < 2) return 0;
  var ms = 0;
  for (var i = 1; i < pts.length; i++) {
    final dt = pts[i].tsMs - pts[i - 1].tsMs;
    if (dt <= 0 || dt > maxGapSec * 1000) continue;
    ms += dt;
  }
  return (ms / 1000).round();
}

/// HR → zone 0..5 via THE app's zone set ([ana.HeartRateZoneSet], built by
/// `hr_max.dart`'s `trainingZones`) so the map agrees with the Heart Rate
/// screen, live zone alerts and a workout's zone bands for the same bpm —
/// never a route-local percent ladder that can drift from karvonen/manual
/// zones (see hr_max.dart's header on why there must be only one of these).
int zoneForHr(int hr, ana.HeartRateZoneSet zoneSet) {
  if (hr <= 0) return 0;
  return zoneSet.zoneNumber(hr.toDouble());
}

/// Find the HR (bpm) nearest in time to [tsMs], or null if [hr] is empty or the
/// nearest sample is further than [maxGapMs] away. `hr` must be sorted by tsMs.
int? nearestHr(List<HrSample> hr, int tsMs, {int maxGapMs = 15000}) {
  if (hr.isEmpty) return null;
  // Binary search for the insertion point.
  var lo = 0, hi = hr.length - 1;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (hr[mid].tsMs < tsMs) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  // Compare the candidate at `lo` and its predecessor.
  var best = hr[lo];
  var bestGap = (hr[lo].tsMs - tsMs).abs();
  if (lo > 0) {
    final prevGap = (hr[lo - 1].tsMs - tsMs).abs();
    if (prevGap < bestGap) {
      best = hr[lo - 1];
      bestGap = prevGap;
    }
  }
  if (bestGap > maxGapMs) return null;
  return best.hr;
}

/// Build map vertices, colouring each by the HR zone nearest it in time.
/// `hr` must be sorted ascending by tsMs. A vertex that follows an implausible
/// segment (recording gap) is flagged `gapBefore` so the map breaks the
/// polyline instead of drawing a straight line across the gap.
List<RouteVertex> buildVertices(
    List<RoutePoint> pts, List<HrSample> hr, ana.HeartRateZoneSet? zoneSet) {
  return [
    for (var i = 0; i < pts.length; i++)
      RouteVertex(
        pts[i].latLng,
        () {
          final bpm = nearestHr(hr, pts[i].tsMs);
          return bpm == null || zoneSet == null
              ? null
              : zoneForHr(bpm, zoneSet);
        }(),
        gapBefore: i > 0 &&
            isImplausibleSegment(
              haversineMeters(pts[i - 1].lat, pts[i - 1].lng, pts[i].lat,
                  pts[i].lng),
              pts[i].tsMs - pts[i - 1].tsMs,
            ),
      ),
  ];
}

/// Partition the path into fixed-length splits ([unitMeters] each; the final
/// split is whatever distance remains). Each split reports its covered
/// distance, elapsed time, and the average of the HR samples that fall inside
/// its time window. `hr` must be sorted ascending by tsMs. [breakBefore] lists
/// indexes of fixes whose segment from the previous fix counts no distance (a
/// pause the caller knows about); time still elapses across it.
List<Split> computeSplits(
  List<RoutePoint> pts,
  List<HrSample> hr, {
  required double unitMeters,
  Set<int> breakBefore = const {},
}) {
  if (pts.length < 2 || unitMeters <= 0) return const [];

  final splits = <Split>[];
  var splitStartTsMs = pts.first.tsMs;
  var accum = 0.0; // metres accumulated in the current split
  var splitIndex = 1;

  void emit(int endTsMs, double meters) {
    final avg = _avgHrInWindow(hr, splitStartTsMs, endTsMs);
    splits.add(Split(
      index: splitIndex,
      meters: meters,
      durationSec: ((endTsMs - splitStartTsMs) / 1000).round(),
      avgHr: avg,
      startTsMs: splitStartTsMs,
      endTsMs: endTsMs,
    ));
    splitIndex++;
  }

  for (var i = 1; i < pts.length; i++) {
    final prev = pts[i - 1];
    final cur = pts[i];
    final segStartTs = prev.tsMs;
    final segEndTs = cur.tsMs;
    var segLen = haversineMeters(prev.lat, prev.lng, cur.lat, cur.lng);
    // SAME filter as [totalDistanceMeters]: a teleport across a recording gap
    // (tunnel, screen-off, signal loss) is a SEGMENT BREAK, not distance.
    // Without this, a 55 km jump made the headline `distanceMeters` read ~5 km
    // while `splitsKm` emitted ~60 mostly-phantom splits on the same screen.
    // Time still elapses across the break, so the split it lands in keeps its
    // real duration — only the bogus distance is dropped.
    if (isImplausibleSegment(segLen, segEndTs - segStartTs) ||
        breakBefore.contains(i)) {
      segLen = 0.0;
    }

    // A single segment may cross one or more split boundaries. Walk the
    // boundaries, interpolating the crossing time linearly along the segment.
    var segConsumed = 0.0;
    while (accum + (segLen - segConsumed) >= unitMeters) {
      final need = unitMeters - accum; // metres to complete this split
      segConsumed += need;
      final frac = segLen <= 0 ? 1.0 : segConsumed / segLen;
      final crossTs =
          (segStartTs + (segEndTs - segStartTs) * frac).round();
      emit(crossTs, unitMeters);
      splitStartTsMs = crossTs;
      accum = 0.0;
    }
    accum += segLen - segConsumed;
  }

  // Trailing partial split.
  if (accum > 0.5) {
    emit(pts.last.tsMs, accum);
  }
  return splits;
}

double? _avgHrInWindow(List<HrSample> hr, int fromMs, int toMs) {
  if (hr.isEmpty || toMs <= fromMs) return null;
  var sum = 0;
  var n = 0;
  for (final s in hr) {
    if (s.tsMs < fromMs) continue;
    if (s.tsMs > toMs) break;
    if (s.hr <= 0) continue;
    sum += s.hr;
    n++;
  }
  return n == 0 ? null : sum / n;
}

/// A steady stretch of consecutive full splits to rate a submax VO2max on.
class SteadyBout {
  /// 1-based index of the first and last split in the stretch.
  final int firstIndex;
  final int lastIndex;
  final double meters;
  final int durationSec;

  /// Duration-weighted mean of the splits' own average HR.
  final double avgHr;

  const SteadyBout({
    required this.firstIndex,
    required this.lastIndex,
    required this.meters,
    required this.durationSec,
    required this.avgHr,
  });

  double get speedMps => meters / durationSec;
}

/// Largest ratio of fastest to slowest split allowed inside a joined stretch.
/// 1.10 means no split's AVERAGE speed is more than 10 % above the slowest
/// one's. An internal choice, not a published constant. It compares whole-km
/// averages, so it keeps out a km slowed by a stop or a warm-up and a km sped
/// up by a sustained surge, but not pace swings that average out inside a km
/// (500 m fast + 500 m slow reads as steady).
const double kSteadyBoutMaxSpeedRatio = 1.10;

/// Picks the stretch of the session a submax VO2max is rated on.
///
/// Candidates are FULL splits ([fullMeters] or more) at or above
/// [minSpeedMps] with an average HR. A stretch is a run of candidates with
/// consecutive indexes whose fastest/slowest speed ratio is at most
/// [maxSpeedRatio] and whose total duration reaches [minDurationSec].
///
/// The stretch with the FEWEST splits wins; ties go to the longest duration,
/// then the earliest. So when any single split lasts [minDurationSec] the
/// answer is the longest such split, exactly the one-split choice this
/// replaces. Only a session whose every split is shorter (any pace faster than
/// 1000 m per [minDurationSec]) now gets a stretch of two or more splits
/// instead of nothing. Null when no stretch qualifies.
///
/// The choice is made before the physiological gates in
/// `vo2maxSubmaxEstimate` (%HRR band) and the HR-coverage check the caller
/// applies, so a chosen stretch that fails them gives no estimate even if
/// another stretch would have passed.
SteadyBout? selectSteadyBout(
  List<Split> splits, {
  required double minSpeedMps,
  required int minDurationSec,
  double fullMeters = 999,
  double maxSpeedRatio = kSteadyBoutMaxSpeedRatio,
}) {
  bool ok(Split s) =>
      s.meters >= fullMeters &&
      s.durationSec > 0 &&
      s.avgHr != null &&
      s.meters / s.durationSec >= minSpeedMps;

  SteadyBout? best;
  int bestCount = 0;
  for (var i = 0; i < splits.length; i++) {
    if (!ok(splits[i])) continue;
    var meters = 0.0, hrSec = 0.0;
    var dur = 0;
    var vMin = double.infinity, vMax = 0.0;
    for (var j = i; j < splits.length; j++) {
      final s = splits[j];
      if (!ok(s) || (j > i && s.index != splits[j - 1].index + 1)) break;
      final v = s.meters / s.durationSec;
      vMin = math.min(vMin, v);
      vMax = math.max(vMax, v);
      if (vMax / vMin > maxSpeedRatio) break;
      meters += s.meters;
      dur += s.durationSec;
      hrSec += s.avgHr! * s.durationSec;
      if (dur < minDurationSec) continue;
      final count = j - i + 1;
      if (best == null ||
          count < bestCount ||
          (count == bestCount && dur > best.durationSec)) {
        best = SteadyBout(
          firstIndex: splits[i].index,
          lastIndex: s.index,
          meters: meters,
          durationSec: dur,
          avgHr: hrSec / dur,
        );
        bestCount = count;
      }
      break; // the fewest splits from this start; longer stretches lose
    }
  }
  return best;
}

/// Mean HR and how much of a window the HR samples cover.
class HrWindowStats {
  final double meanHr;

  /// Share of the window's [binSec]-second bins holding at least one valid
  /// (> 0) sample, 0..1. Counting bins rather than samples keeps a source that
  /// samples every few seconds from reading as sparse.
  final double coverage;

  const HrWindowStats(this.meanHr, this.coverage);
}

/// Mean of the valid HR samples in [fromMs, toMs] and their bin coverage, or
/// null when the window is empty or holds no valid sample. `hr` must be sorted
/// ascending by tsMs, as for [computeSplits].
HrWindowStats? hrStatsInWindow(
  List<HrSample> hr,
  int fromMs,
  int toMs, {
  int binSec = 10,
}) {
  if (hr.isEmpty || toMs <= fromMs || binSec <= 0) return null;
  final binMs = binSec * 1000;
  final nBins = ((toMs - fromMs) / binMs).ceil();
  final seen = <int>{};
  var sum = 0, n = 0;
  for (final s in hr) {
    if (s.tsMs < fromMs) continue;
    if (s.tsMs > toMs) break;
    if (s.hr <= 0) continue;
    sum += s.hr;
    n++;
    seen.add(math.min((s.tsMs - fromMs) ~/ binMs, nBins - 1));
  }
  if (n == 0) return null;
  return HrWindowStats(sum / n, seen.length / nBins);
}

/// [points] clipped to their session row's CURRENT window, or null when fewer
/// than two remain.
///
/// A route point outside its session's window is not part of that session:
/// retiming a run that was stopped late keeps every stored fix, so the
/// distance and splits would otherwise describe the original recording.
/// Widening cannot conjure GPS that was never recorded, so the route simply
/// stays as long as it is. A row with no valid end clips nothing.
///
/// [padSec]: GPS fixes are millisecond-stamped while the window is whole
/// seconds, so the very first and last fix can land a hair outside it.
List<RoutePoint>? clipRouteToSession(
  List<RoutePoint> points,
  Map<String, Object?>? session, {
  int padSec = 5,
}) {
  final startTs = (session?['start_ts'] as num?)?.toInt();
  final endTs = (session?['end_ts'] as num?)?.toInt();
  if (startTs != null && endTs != null && endTs > startTs) {
    final lo = (startTs - padSec) * 1000;
    final hi = (endTs + padSec) * 1000;
    points = [
      for (final p in points)
        if (p.tsMs >= lo && p.tsMs <= hi) p,
    ];
  }
  return points.length < 2 ? null : points;
}
