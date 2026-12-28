// Critical speed for a run's summary, from the user's own stored GPS runs.
// The maths is `ana.bestEfforts` / `ana.criticalSpeed`; this only gathers the
// runs. Nothing is stored and nothing leaves the phone.

import 'package:flutter/foundation.dart' show compute;
import 'package:openstrap_analytics/onehz.dart' as ana;

import '../../data/db.dart';
import '../../data/local_repository.dart';
import '../../gps/route_math.dart' show haversineMeters;
import '../../gps/route_models.dart';

const _windowSec = 84 * 86400;
const _maxRuns = 40;
const _maxAccuracyM = 30.0;

/// Whether critical speed applies to a `sessions.type`.
bool isRunType(String? type) => const {'running', 'trail_running'}
    .contains(type?.toLowerCase().replaceAll(' ', '_'));

/// Best efforts inside one route. Runs in an isolate: top level, plain values.
List<ana.BestEffort> routeEfforts(List<RoutePoint> points) {
  final t = <double>[], d = <double>[];
  RoutePoint? last;
  var metres = 0.0;
  for (final p in points) {
    if ((p.accuracy ?? 0) > _maxAccuracyM) continue;
    if (last != null) {
      metres += haversineMeters(last.lat, last.lng, p.lat, p.lng);
    }
    t.add(p.tsMs / 1000);
    d.add(metres);
    last = p;
  }
  return ana.bestEfforts(t, d);
}

/// Critical speed in m/s over this run and the GPS runs of the 84 days before
/// it, so an old run is read against the runner of that time. Null when this
/// run has no route or the runs do not support an estimate. Stops early, with
/// null, once [wanted] turns false.
Future<double?> readCriticalSpeed(
    LocalRepository repo, String sessionId, DateTime start,
    {bool Function()? wanted}) async {
  final efforts = <ana.BestEffort>[];
  var runs = 0;
  bool stopped() => !(wanted?.call() ?? true);
  Future<bool> add(String id) async {
    final points = (await repo.getWorkoutRoute(id))?.points ?? const [];
    if (points.length < 2 || stopped()) return false;
    efforts.addAll(await compute(routeEfforts, points));
    runs++;
    return true;
  }

  if (!await add(sessionId) || stopped()) return null;
  final end = start.millisecondsSinceEpoch ~/ 1000;
  // Newest first, so the cap keeps the most recent runs.
  for (final row in await LocalDb.sessionsInRange(end - _windowSec, end)) {
    if (runs >= _maxRuns) break;
    if (stopped()) return null;
    final id = row['id'] as String?;
    if (id == null || id == sessionId || row['status'] == 'live') continue;
    if (isRunType(row['type'] as String?)) await add(id);
  }
  if (stopped()) return null;
  return ana.criticalSpeed(efforts).value?.speedMps;
}
