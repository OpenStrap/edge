// What it was like outside, for a finished workout: heat and altitude.
//
// CONTEXT ONLY. Heat and thin air can both raise heart rate for the same effort,
// so a hot or high session reads harder than it was. This says so in a line.
// It never touches a stored zone, strain, calorie or score: those stay what the
// band measured, and the note is the reader's reason to weigh them.

import '../../gps/route_models.dart';
import '../../integrations/weather.dart';

/// Feels-like at which the note appears. A population threshold, a candidate
/// for personalization (heat tolerance differs a lot between people).
const kHeatFeelsLikeC = 28.0;

/// Median route altitude from which the note appears. Heart rate is measurably
/// higher for the same pace from roughly this height up.
const kAltitudeNoteM = 1500.0;

/// GPS altitude is noisy; fewer points than this is not a reading.
const _minAltitudePoints = 10;

typedef Conditions = ({double? altitudeM, double? feelsLikeC});

const kNoConditions = (altitudeM: null, feelsLikeC: null);

/// Median of the route's altitudes, or null with too few to trust.
double? medianAltitudeM(List<RoutePoint> points) {
  final a = [for (final p in points) ?p.alt]..sort();
  if (a.length < _minAltitudePoints) return null;
  final mid = a.length ~/ 2;
  return a.length.isOdd ? a[mid] : (a[mid - 1] + a[mid]) / 2;
}

({bool hot, bool high}) conditionFlags(Conditions c) => (
      hot: c.feelsLikeC != null && c.feelsLikeC! >= kHeatFeelsLikeC,
      high: c.altitudeM != null && c.altitudeM! >= kAltitudeNoteM,
    );

/// Altitude from the stored route; feels-like from the route's start point at
/// the workout's hour, and only when the weather integration is already on
/// (an indoor session has no route, so heat never applies to it). Only the
/// rounded start point leaves the phone, the same as the coach's weather tool.
Future<Conditions> workoutConditions(WorkoutRoute? route, DateTime start,
    {Future<bool> Function()? weatherOn,
    Future<double?> Function(DateTime, double, double)? feelsLike}) async {
  final pts = route?.points ?? const <RoutePoint>[];
  if (pts.isEmpty) return kNoConditions;
  double? feels;
  if (await (weatherOn ?? weatherEnabled)()) {
    feels = await (feelsLike ?? feelsLikeAt)(
        start, roundCoord(pts.first.lat), roundCoord(pts.first.lng));
  }
  return (altitudeM: medianAltitudeM(pts), feelsLikeC: feels);
}
