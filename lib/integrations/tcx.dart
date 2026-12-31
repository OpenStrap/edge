// TCX (TrainingCenterDatabase v2) writer for a saved workout: one Activity,
// one Lap, one Track. HR-only (indoor) workouts get trackpoints with time +
// HeartRateBpm and no Position. Pure string building; reused by intervals.icu
// upload and the Strava file upload.

import 'dart:convert';

import '../compute/manual_session.dart' show pauseSpansOf, pausedSecIn;
import '../data/db.dart';
import '../data/series_codec.dart';
import '../gps/route_models.dart';

class TcxHr {
  final DateTime time;
  final int bpm;
  /// Seconds this sample stands for: 1 for a 1 Hz row, up to 60 for a frozen
  /// minute-mean point.
  final int weightSec;
  const TcxHr(this.time, this.bpm, [this.weightSec = 1]);
}

class TcxPoint {
  final DateTime time;
  final double lat, lon;
  final double? alt;
  const TcxPoint(this.time, this.lat, this.lon, [this.alt]);
}

class TcxActivity {
  /// TCX Sport: `Running`, `Biking` or `Other`.
  final String sport;
  final DateTime start;
  final int durationSec;
  final double? distanceM;
  final int? calories;
  /// Stored session peak (spike-suppressed); preferred over the max of [hr].
  final int? maxHr;
  final List<TcxHr> hr;
  final List<TcxPoint> gps;
  const TcxActivity({
    required this.sport,
    required this.start,
    required this.durationSec,
    this.distanceM,
    this.calories,
    this.maxHr,
    this.hr = const [],
    this.gps = const [],
  });
}

/// App `sessions.type` key to TCX Sport.
String tcxSport(String type) {
  if (type.contains('running') || type == 'run') return 'Running';
  if (type.contains('cycling') || type.contains('biking') || type.contains('bike') || type == 'cycle') return 'Biking';
  return 'Other';
}

String _t(DateTime d) => d.toUtc().toIso8601String().replaceFirst(RegExp(r'\.\d+Z$'), 'Z');

String buildTcx(TcxActivity a) {
  final start = a.start.toUtc();
  // Trackpoints: GPS fixes (each with the nearest HR within 3 s) when there
  // is a route, otherwise one point per HR sample.
  final pts = <(DateTime, int?, TcxPoint?)>[];
  final hr = [...a.hr]..sort((x, y) => x.time.compareTo(y.time));
  if (a.gps.isNotEmpty) {
    var i = 0, k = 0;
    for (final p in a.gps) {
      int? bpm;
      if (hr.isNotEmpty) {
        while (i + 1 < hr.length &&
            (hr[i + 1].time.difference(p.time)).abs() <= (hr[i].time.difference(p.time)).abs()) {
          i++;
        }
        if (hr[i].time.difference(p.time).abs().inSeconds <= 3) {
          bpm = hr[i].bpm;
        } else {
          // A frozen minute point covers its whole bucket: use the latest
          // sample at or before the fix if the fix falls inside its span.
          while (k + 1 < hr.length && !hr[k + 1].time.isAfter(p.time)) {
            k++;
          }
          final c = hr[k];
          final off = p.time.difference(c.time).inSeconds;
          if (off >= 0 && off < c.weightSec) bpm = c.bpm;
        }
      }
      pts.add((p.time, bpm, p));
    }
    // Heart rate where the route has no fix (GPS lost under cover, or a
    // route that only covers part of the session) stays in as HR-only points.
    final fixes = a.gps.map((p) => p.time).toList()..sort();
    var j = 0;
    for (final h in hr) {
      while (j + 1 < fixes.length && fixes[j + 1].isBefore(h.time)) {
        j++;
      }
      final near = [fixes[j], if (j + 1 < fixes.length) fixes[j + 1]]
          .any((t) => t.difference(h.time).abs().inSeconds <= 3);
      if (!near) pts.add((h.time, h.bpm, null));
    }
    pts.sort((x, y) => x.$1.compareTo(y.$1));
  } else {
    for (final h in hr) {
      pts.add((h.time, h.bpm, null));
    }
  }

  final b = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
    ..writeln('<TrainingCenterDatabase '
        'xmlns="http://www.garmin.com/xmlschemas/TrainingCenterDatabase/v2">')
    ..writeln('<Activities><Activity Sport="${a.sport}">')
    ..writeln('<Id>${_t(start)}</Id>')
    ..writeln('<Lap StartTime="${_t(start)}">')
    ..writeln('<TotalTimeSeconds>${a.durationSec}</TotalTimeSeconds>')
    ..writeln('<DistanceMeters>${(a.distanceM ?? 0).toStringAsFixed(1)}</DistanceMeters>');
  // Calories is left out when unknown rather than written as a made-up 0;
  // importers accept a lap without it.
  if (a.calories != null) b.writeln('<Calories>${a.calories}</Calories>');
  if (hr.isNotEmpty) {
    // Duration-weighted so a few minute-mean points and a long 1 Hz tail
    // average by time covered, not by point count.
    final w = hr.fold<int>(0, (t, h) => t + h.weightSec);
    final avg = (hr.fold<int>(0, (t, h) => t + h.bpm * h.weightSec) / w).round();
    b.writeln('<AverageHeartRateBpm><Value>$avg</Value></AverageHeartRateBpm>');
    b.writeln('<MaximumHeartRateBpm><Value>${a.maxHr ?? hr.map((h) => h.bpm).reduce((x, y) => x > y ? x : y)}</Value></MaximumHeartRateBpm>');
  }
  b
    ..writeln('<Intensity>Active</Intensity>')
    ..writeln('<TriggerMethod>Manual</TriggerMethod>')
    ..writeln('<Track>');
  for (final (time, bpm, p) in pts) {
    b.write('<Trackpoint><Time>${_t(time)}</Time>');
    if (p != null) {
      b.write('<Position><LatitudeDegrees>${p.lat}</LatitudeDegrees>'
          '<LongitudeDegrees>${p.lon}</LongitudeDegrees></Position>');
      if (p.alt != null) b.write('<AltitudeMeters>${p.alt}</AltitudeMeters>');
    }
    if (bpm != null) b.write('<HeartRateBpm><Value>$bpm</Value></HeartRateBpm>');
    b.writeln('</Trackpoint>');
  }
  b
    ..writeln('</Track>')
    ..writeln('</Lap>')
    ..writeln('</Activity></Activities>')
    ..writeln('</TrainingCenterDatabase>');
  return b.toString();
}

/// Loads a saved session (string id, as in `sessions.id`) as a [TcxActivity]:
/// HR from `decoded_onehz`, route from `workout_route`. Null when the session
/// is missing, unfinished, or has neither HR nor GPS to write.
// Where decoded_onehz is pruned, HR falls back to the session's frozen minute
// curve (sessions.trace_json), so about one trackpoint per minute there.
Future<TcxActivity?> tcxActivityForSession(
  String id, {
  Future<WorkoutRoute?> Function(String id)? routeOf,
}) async {
  final raw = await LocalDb.session(id);
  // Same flag-off mask the other exports use: blanks trace_json when only a
  // flagged-off device measured the window.
  final s = raw == null ? null : (await LocalDb.withoutFlagOffScores([raw])).first;
  final st = (s?['start_ts'] as num?)?.toInt();
  final en = (s?['end_ts'] as num?)?.toInt();
  if (raw == null || s == null || st == null || en == null || en <= st) return null;
  final rows = await LocalDb.hrSamplesInRange(st, en - 1); // [st,en) like the other session reads
  // Pauses count in neither the lap's time nor its average, as in the app.
  final pauses = pauseSpansOf(s['pauses_json']);
  final hr = [
    for (final r in rows)
      if (!pauses.any((p) =>
          (r['rec_ts'] as num) * 1000 >= p.$1 && (r['rec_ts'] as num) * 1000 < p.$2))
        TcxHr(DateTime.fromMillisecondsSinceEpoch((r['rec_ts'] as num).toInt() * 1000, isUtc: true),
          (r['hr'] as num).toInt()),
  ];
  // Retention prunes by rec_ts, so a workout can keep only its tail of 1 Hz
  // rows; the frozen curve covers the minutes before the first survivor.
  final first = hr.isEmpty ? null : hr.map((h) => h.time).reduce((a, b) => a.isBefore(b) ? a : b);
  hr.insertAll(0, [
    for (final h in _frozenHr(s['trace_json'], st, en))
      if (first == null || h.time.isBefore(first))
        TcxHr(h.time, h.bpm,
            first == null ? h.weightSec : first.difference(h.time).inSeconds.clamp(1, h.weightSec)),
  ]);
  if (pauses.isNotEmpty) {
    // A frozen minute stands only for its seconds outside the pauses, one
    // sample per active stretch so a fix after the pause still finds it.
    final all = [...hr];
    hr.clear();
    for (final h in all) {
      final start = h.time.millisecondsSinceEpoch ~/ 1000;
      var t = start;
      final end = start + h.weightSec;
      void active(int to) {
        if (to > t) {
          hr.add(TcxHr(DateTime.fromMillisecondsSinceEpoch(t * 1000, isUtc: true), h.bpm, to - t));
        }
      }

      for (final p in pauses) {
        final sec = pausedSecIn([p], start, end);
        if (sec == 0) continue;
        final from = (p.$1 / 1000).ceil();
        active(from);
        t = (from > t ? from : t) + sec;
      }
      active(end);
    }
  }
  final route = routeOf == null ? null : await routeOf(id);
  final gps = [
    for (final p in route?.points ?? const <RoutePoint>[])
      if (!p.lat.isNaN && !p.lng.isNaN && p.lat.abs() <= 90 && p.lng.abs() <= 180)
        TcxPoint(DateTime.fromMillisecondsSinceEpoch(p.tsMs, isUtc: true), p.lat, p.lng, p.alt),
  ];
  // A rescore/retime between the first read and now would mix old and new data.
  final now = await LocalDb.session(id);
  if (now == null ||
      now['start_ts'] != raw['start_ts'] ||
      now['end_ts'] != raw['end_ts'] ||
      (now['trace_json'] == null) != (raw['trace_json'] == null)) {
    return tcxActivityForSession(id, routeOf: routeOf);
  }
  if (hr.isEmpty && gps.isEmpty) return null;
  return TcxActivity(
    sport: tcxSport((s['type'] as String?) ?? 'other'),
    start: DateTime.fromMillisecondsSinceEpoch(st * 1000, isUtc: true),
    durationSec: en - st - pausedSecIn(pauses, st, en),
    distanceM: route?.distanceMeters ?? (s['entered_distance_m'] as num?)?.toDouble(),
    calories: (s['calories'] as num?)?.round(),
    maxHr: (s['max_hr'] as num?)?.round(),
    hr: hr,
    gps: gps,
  );
}

/// Minute HR curve out of a session's `trace_json`; empty when absent/unreadable.
List<TcxHr> _frozenHr(Object? json, int st, int en) {
  if (json is! String || json.isEmpty) return const [];
  try {
    final curve = SeriesCodec.decodeCurve((jsonDecode(json) as Map)['hr']);
    return [
      if (curve is List)
        for (final e in curve)
          if (e is Map && e['t'] is num && e['v'] is num && (e['t'] as num) + 60 > st && (e['t'] as num) <= en)
            // Only the part of the minute inside the session counts.
            TcxHr(
                DateTime.fromMillisecondsSinceEpoch(((e['t'] as num).toInt() < st ? st : (e['t'] as num).toInt()) * 1000, isUtc: true),
                (e['v'] as num).toInt(),
                ((((e['t'] as num).toInt() + 60 < en + 1) ? (e['t'] as num).toInt() + 60 : en + 1) -
                        ((e['t'] as num).toInt() > st ? (e['t'] as num).toInt() : st))
                    .clamp(1, 60)),
    ];
  } catch (_) {
    return const [];
  }
}
