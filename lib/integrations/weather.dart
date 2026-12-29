// Weather, air quality and pollen around the user's days, so the coach can
// name a likely outside cause for an HRV dip or a rough night. Open-Meteo:
// no key, no account. Only a rounded location (~11 km) leaves the phone.
// Data by Open-Meteo.com, CC BY 4.0.

import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

const kWeatherAttribution = 'Weather data by Open-Meteo.com (CC BY 4.0)';
const _kOn = 'integration_weather_on';

final _on = ValueNotifier<bool>(false);

/// The switch, on until the user turns it off, as last read or set, for a card that comes and goes with it.
/// Call [weatherEnabled] once to fill it in.
ValueListenable<bool> get weatherSwitch => _on;

Future<bool> weatherEnabled() async =>
    _on.value = (await SharedPreferences.getInstance()).getBool(_kOn) ?? true;

/// False when the phone did not store it: it holds until the app closes, and
/// an "off" is on again after that.
Future<bool> setWeatherEnabled(bool on) async {
  _on.value = on;
  try {
    return await (await SharedPreferences.getInstance()).setBool(_kOn, on);
  } catch (_) {
    return false;
  }
}

/// One decimal place: about 11 km, enough for weather, not enough to find a home.
double roundCoord(double v) => (v * 10).round() / 10;

Uri weatherUri(double lat, double lon, int pastDays) =>
    Uri.https('api.open-meteo.com', '/v1/forecast', {
      'latitude': '$lat',
      'longitude': '$lon',
      'daily': 'temperature_2m_max,temperature_2m_min,precipitation_sum,uv_index_max,sunrise,sunset',
      'past_days': '$pastDays',
      'forecast_days': '2',
      'timezone': 'auto',
    });

Uri airUri(double lat, double lon, int pastDays) =>
    Uri.https('air-quality-api.open-meteo.com', '/v1/air-quality', {
      'latitude': '$lat',
      'longitude': '$lon',
      'hourly': 'us_aqi,pm2_5,grass_pollen,birch_pollen,ragweed_pollen',
      'past_days': '$pastDays',
      'forecast_days': '2',
      'timezone': 'auto',
    });

/// Open-Meteo keeps this many past days of hourly values.
const kPastDaysMax = 92;

/// Hourly PM2.5 for every past day the service keeps. Unix times, because the
/// service writes local times with today's UTC offset for the whole period, an
/// hour out on every day before a clock change.
Uri pm25Uri(double lat, double lon) =>
    Uri.https('air-quality-api.open-meteo.com', '/v1/air-quality', {
      'latitude': '$lat',
      'longitude': '$lon',
      'hourly': 'pm2_5',
      'past_days': '$kPastDaysMax',
      'forecast_days': '1',
      'timezone': 'auto',
      'timeformat': 'unixtime',
    });

/// The US AQI by the hour, for a workout that is already over. UTC hours, as
/// [feelsLikeUri].
Uri aqiUri(double lat, double lon, int pastDays) =>
    Uri.https('air-quality-api.open-meteo.com', '/v1/air-quality', {
      'latitude': '$lat',
      'longitude': '$lon',
      'hourly': 'us_aqi',
      'past_days': '$pastDays',
      'forecast_days': '1',
      'timezone': 'GMT',
    });

/// One reading of what it felt like outside, for a workout that is already
/// over. UTC hours, so the workout's own instant picks the row whatever zone
/// the phone is in now.
Uri feelsLikeUri(double lat, double lon, int pastDays) =>
    Uri.https('api.open-meteo.com', '/v1/forecast', {
      'latitude': '$lat',
      'longitude': '$lon',
      'hourly': 'apparent_temperature',
      'past_days': '$pastDays',
      'forecast_days': '1',
      'timezone': 'GMT',
    });

/// The feels-like (°C) in [reply] for [when]'s UTC hour, or null when the
/// service has no reading for that hour. Never a zero.
double? feelsLikeFrom(Map reply, DateTime when) =>
    _hourFrom(reply, 'apparent_temperature', when);

double? _hourFrom(Map reply, String key, DateTime when) {
  final h = reply['hourly'] as Map?;
  final times = (h?['time'] as List?)?.cast<String>();
  final vals = h?[key] as List?;
  if (times == null || vals == null) return null;
  final u = when.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  final i = times.indexOf(
      '${u.year}-${two(u.month)}-${two(u.day)}T${two(u.hour)}:00');
  final v = i >= 0 && i < vals.length ? vals[i] : null;
  return v is num ? v.toDouble() : null;
}

Future<double?> feelsLikeAt(DateTime when, double lat, double lon,
        {http.Client? client, DateTime? now}) =>
    _hourAt((days) => feelsLikeUri(lat, lon, days), 'apparent_temperature',
        when, client, now);

/// The US AQI for [when]'s hour, under the same rules as [feelsLikeAt].
Future<double?> aqiAt(DateTime when, double lat, double lon,
        {http.Client? client, DateTime? now}) =>
    _hourAt((days) => aqiUri(lat, lon, days), 'us_aqi', when, client, now);

/// Null for anything older than the service keeps, anything in the future, or
/// any failure: a note about the weather is never worth an error.
Future<double?> _hourAt(Uri Function(int pastDays) uri, String key,
    DateTime when, http.Client? client, DateTime? now) async {
  final age = (now ?? DateTime.now()).difference(when);
  if (age.isNegative || age.inDays + 1 > kPastDaysMax) return null;
  final c = client ?? http.Client();
  try {
    final r = await c
        .get(uri(age.inDays + 1))
        .timeout(const Duration(seconds: 20));
    if (r.statusCode != 200) return null;
    return _hourFrom(jsonDecode(r.body) as Map, key, when);
  } catch (_) {
    return null;
  } finally {
    if (client == null) c.close();
  }
}

/// Folds the two replies into one row per day. Hourly air values become the
/// day's maximum. A value the service has no reading for is left out, never
/// zeroed (pollen exists only for some regions).
List<Map<String, Object?>> summarizeWeather(Map forecast, Map? air) {
  final d = forecast['daily'] as Map? ?? const {};
  final dates = (d['time'] as List?)?.cast<String>() ?? const [];
  final airMax = <String, Map<String, num>>{};
  final h = air?['hourly'] as Map?;
  final hours = (h?['time'] as List?)?.cast<String>() ?? const [];
  for (final key in const ['us_aqi', 'pm2_5', 'grass_pollen', 'birch_pollen', 'ragweed_pollen']) {
    final vals = h?[key] as List?;
    if (vals == null) continue;
    for (var i = 0; i < hours.length && i < vals.length; i++) {
      final v = vals[i];
      if (v is! num) continue;
      final day = airMax.putIfAbsent(hours[i].substring(0, 10), () => {});
      if (v > (day[key] ?? double.negativeInfinity)) day[key] = v;
    }
  }
  Object? at(String key, int i) {
    final l = d[key] as List?;
    return l != null && i < l.length ? l[i] : null;
  }

  return [
    for (var i = 0; i < dates.length; i++)
      {
        'date': dates[i],
        'temp_max_c': ?at('temperature_2m_max', i),
        'temp_min_c': ?at('temperature_2m_min', i),
        'precip_mm': ?at('precipitation_sum', i),
        'uv_max': ?at('uv_index_max', i),
        'sunrise': ?at('sunrise', i),
        'sunset': ?at('sunset', i),
        for (final e in (airMax[dates[i]] ?? const <String, num>{}).entries) '${e.key}_max': e.value,
      },
  ];
}

/// One coarse reading of where the phone is, already rounded, or null without
/// location permission. Asks for it when it was never answered: the switch is
/// on by default, and both callers run because of something the user just did.
Future<({double lat, double lon})?> _roundedHere() async {
  var perm = await Geolocator.checkPermission();
  if (perm == LocationPermission.denied) {
    perm = await Geolocator.requestPermission();
  }
  if (perm != LocationPermission.always && perm != LocationPermission.whileInUse) {
    return null;
  }
  // A cached fix from an earlier outing is the wrong place's weather.
  final last = await Geolocator.getLastKnownPosition();
  final recent = last != null && DateTime.now().difference(last.timestamp).inHours < 6;
  final pos = (recent ? last : null) ??
      await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.low, timeLimit: Duration(seconds: 10)));
  return (lat: roundCoord(pos.latitude), lon: roundCoord(pos.longitude));
}

/// Hourly PM2.5 here for the past [kPastDaysMax] days, or null when the
/// integration is off. Throws when there is no location or no answer, so the
/// screen can say so and offer a retry.
Future<Map?> pm25History(
    {http.Client? client,
    Future<({double lat, double lon})?> Function() where =
        _roundedHere}) async {
  if (!await weatherEnabled()) return null;
  final here = await where();
  // The location can take seconds; the switch may have gone off meanwhile.
  if (!await weatherEnabled()) return null;
  if (here == null) throw StateError('no location permission');
  final c = client ?? http.Client();
  try {
    final r = await c
        .get(pm25Uri(here.lat, here.lon))
        .timeout(const Duration(seconds: 20));
    if (r.statusCode != 200) throw http.ClientException('air ${r.statusCode}');
    return jsonDecode(r.body) as Map;
  } finally {
    if (client == null) c.close(); // also ends a request that timed out
  }
}

/// The coach tool's reply: JSON, or a sentence saying why there is none.
Future<String> weatherForCoach({int pastDays = 7, http.Client? client}) async {
  if (!await weatherEnabled()) {
    return 'Weather is off. The user can turn it on in Profile > Connections.';
  }
  final here = await _roundedHere();
  // The location can take seconds; the switch may have gone off meanwhile.
  if (!await weatherEnabled()) {
    return 'Weather is off. The user can turn it on in Profile > Connections.';
  }
  if (here == null) {
    return 'No location permission, so no weather. Do not guess the weather.';
  }
  final (:lat, :lon) = here;
  final days = pastDays.clamp(1, 30);
  final c = client ?? http.Client();
  try {
    final f = await c.get(weatherUri(lat, lon, days)).timeout(const Duration(seconds: 20));
    if (f.statusCode != 200) return 'Weather service error ${f.statusCode}. Do not guess the weather.';
    Map? air;
    try {
      final a = await c.get(airUri(lat, lon, days)).timeout(const Duration(seconds: 20));
      if (a.statusCode == 200) air = jsonDecode(a.body) as Map;
    } catch (_) {} // weather alone is still worth answering with
    return jsonEncode({
      'days': summarizeWeather(jsonDecode(f.body) as Map, air),
      'location': 'rounded to about 11 km',
      'source': kWeatherAttribution,
    });
  } finally {
    if (client == null) c.close();
  }
}
