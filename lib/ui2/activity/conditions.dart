// What it was like outside, for a finished workout: heat, altitude and air.
//
// CONTEXT ONLY. Heat, thin air and poor air can each raise heart rate for the
// same effort, so such a session reads harder than it was. This says so in a line.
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

/// US AQI from which the note appears: the EPA's "unhealthy for sensitive
/// groups" band starts here.
const kPoorAirAqi = 101;

/// GPS altitude is noisy; fewer points than this is not a reading.
const _minAltitudePoints = 10;

typedef Conditions = ({double? altitudeM, double? feelsLikeC, double? aqi});

const kNoConditions = (altitudeM: null, feelsLikeC: null, aqi: null);

/// Median of the route's altitudes, or null with too few to trust.
double? medianAltitudeM(List<RoutePoint> points) {
  final a = [for (final p in points) ?p.alt]..sort();
  if (a.length < _minAltitudePoints) return null;
  final mid = a.length ~/ 2;
  return a.length.isOdd ? a[mid] : (a[mid - 1] + a[mid]) / 2;
}

({bool hot, bool high, bool poorAir}) conditionFlags(Conditions c) => (
      hot: c.feelsLikeC != null && c.feelsLikeC! >= kHeatFeelsLikeC,
      high: c.altitudeM != null && c.altitudeM! >= kAltitudeNoteM,
      poorAir: c.aqi != null && c.aqi! >= kPoorAirAqi,
    );

/// Altitude from the stored route; feels-like and air quality from the route's
/// start point at the workout's hour, and only when the weather integration is already on
/// (an indoor session has no route, so neither applies to it). Only the
/// rounded start point leaves the phone, the same as the coach's weather tool.
Future<Conditions> workoutConditions(WorkoutRoute? route, DateTime start,
    {Future<bool> Function()? weatherOn,
    Future<double?> Function(DateTime, double, double)? feelsLike,
    Future<double?> Function(DateTime, double, double)? airQuality}) async {
  final pts = route?.points ?? const <RoutePoint>[];
  if (pts.isEmpty) return kNoConditions;
  double? feels, aqi;
  if (await (weatherOn ?? weatherEnabled)()) {
    final lat = roundCoord(pts.first.lat), lon = roundCoord(pts.first.lng);
    (feels, aqi) = await (
      (feelsLike ?? feelsLikeAt)(start, lat, lon),
      (airQuality ?? aqiAt)(start, lat, lon),
    ).wait;
  }
  return (altitudeM: medianAltitudeM(pts), feelsLikeC: feels, aqi: aqi);
}
