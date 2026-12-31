// Read workouts — and, on Apple, their routes — out of the platform health
// store into a table this app does not derive from.
//
// WHAT THIS IS ALLOWED TO BECOME — the line moved once, deliberately, and this
// is where it now sits.
//
// ALLOWED: a list, a map, and a COUNT. An imported workout appears in Workout ›
// History beside the band's own sessions, in date order, with the app or watch
// that recorded it named on the row, and it counts toward "This week". A
// session you did is a session you did, and a history that silently omits your
// Sunday run is wrong in a way a user can see.
//
// REFUSED: weekly load, CTL/ATL/TSB, the day's strain, the personal records,
// and every personal baseline. Not out of caution — there is nothing to put in
// them. Training load here is TRIMP, which is minutes weighted by heart rate,
// and an imported workout arrives with no heart-rate series at all; the only
// way to give it a load number is to invent one from its duration and call it
// measured. The calories and distance the source app recorded are shown as ITS
// numbers, next to its name, and are never summed into ours: two devices'
// calorie models added together is one number neither of them would agree with.
//
// The one way across (#325): tapping an import re-logs its window as a band
// session scored from our own 1 Hz heart rate, and that session REPLACES the
// import (`LocalDb.supersedeImportedWorkout`), so nothing is counted twice.
//
// The refusal is structural, not a filter someone has to remember: these rows
// live in their own table (see db.dart `_createImportedWorkout`), so nothing
// that reads `sessions` can reach them by accident. The screen opts a row IN,
// one surface at a time, and each surface that takes one says whose it was.
//
// PLATFORM ASYMMETRY, and it is load-bearing:
//   workouts — both platforms.
//   routes   — APPLE ONLY, and via our own method channel, because the pinned
//              `health` 12.2.1 has no route API at all (the string "route"
//              does not occur anywhere in its lib/, ios/ or android/ sources).
//              Health Connect gates routes behind READ_EXERCISE_ROUTES, a
//              restricted permission needing a Google declaration or a
//              per-route system consent dialog; neither is wired, so Android
//              imports workouts WITHOUT coordinates and the UI says so. A half
//              path that silently returned no points would be indistinguishable
//              from a user who simply never records outdoors.

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:health/health.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../data/db.dart';

/// Apple-only bridge to `HKWorkoutRoute`. Implemented in
/// ios/Runner/HealthRoutes.swift; absent on Android by design.
const MethodChannel kHealthRoutesChannel = MethodChannel(
  'openstrap/health_routes',
);

/// How far back an import reaches.
///
/// 90 days on Apple: it is the project's standing ceiling for how much history
/// is worth carrying, and a route-bearing import is the most row-expensive
/// thing this app ingests. Health Connect caps third-party reads at 30 days
/// without `READ_HEALTH_DATA_HISTORY`, which the pinned `health` 12.2.1 cannot
/// request — so Android asks for what it will actually be given rather than
/// asking for 90 and quietly receiving 30.
const int kImportWindowDaysApple = 90;
const int kImportWindowDaysAndroid = 30;

/// A workout that survived filtering, before it becomes a row.
///
/// Every field but the identity ones is nullable on purpose: HealthKit records
/// energy and distance only for the workout types that measured them, and an
/// absent distance is absent — never a zero, which on a map screen reads as a
/// workout that went nowhere.
@immutable
class ImportedWorkoutRow {
  const ImportedWorkoutRow({
    required this.uuid,
    required this.startTs,
    required this.endTs,
    required this.kind,
    required this.source,
    this.energyKcal,
    this.distanceM,
    this.steps,
  });

  final String uuid;
  final int startTs, endTs;
  final String kind, source;
  final double? energyKcal, distanceM;
  final int? steps;

  Map<String, Object?> toRow() => {
        'uuid': uuid,
        'start_ts': startTs,
        'end_ts': endTs,
        'kind': kind,
        'energy_kcal': energyKcal,
        'distance_m': distanceM,
        'steps': steps,
        'source': source,
      };
}

/// A record may start or end this far outside its session and still be part of
/// it. A whole-day total never fits, so it is never counted as one workout.
const Duration _kPartSlack = Duration(minutes: 1);

/// Whether [q] covers any of [w]. The slack alone would also take a short
/// record belonging to the session right before or after it.
bool _overlaps(HealthDataPoint q, HealthDataPoint w) =>
    q.dateTo.isAfter(w.dateFrom) && q.dateFrom.isBefore(w.dateTo);

// An empty id would match every Health Connect point (its sourceId is always
// ""), so it never counts as ours.
bool _isOwn(HealthDataPoint p, String? ownApp) =>
    ownApp != null &&
    ownApp.isNotEmpty &&
    (p.sourceId == ownApp || p.sourceName == ownApp);

/// Turn raw health-store points into workout rows, dropping anything unusable.
/// Pure, so the filtering is testable without a store.
///
/// [ownApp] is this app's bundle id / package name. Our own exported sessions
/// are skipped: they are already in History as band sessions, and the export
/// rewrites them under a fresh uuid on every pass, so importing them would add
/// one more copy each time. HealthKit names the app in `sourceId`, Health
/// Connect in `sourceName`, so either matching counts.
///
/// [parts] (Health Connect only) are the distance, calorie and step records
/// around the workouts. The plugin's own totals there add up EVERY app's
/// records in the session, so when [parts] is given the totals come from it,
/// from the workout's own app only, and are absent when that app wrote none.
@visibleForTesting
List<ImportedWorkoutRow> workoutsFrom(List<HealthDataPoint> points,
    {String? ownApp, Iterable<HealthDataPoint>? parts}) {
  final out = <ImportedWorkoutRow>[];
  final seen = <String>{};
  for (final p in points) {
    if (p.type != HealthDataType.WORKOUT) continue;
    if (_isOwn(p, ownApp)) continue;
    final v = p.value;
    if (v is! WorkoutHealthValue) continue;
    // A record with no uuid cannot be deduplicated or matched to its route, and
    // the table's idempotence rests on it. Skipping beats minting a synthetic
    // key that re-inserts the same run on every import.
    if (p.uuid.isEmpty || !seen.add(p.uuid)) continue;
    final start = p.dateFrom.millisecondsSinceEpoch ~/ 1000;
    final end = p.dateTo.millisecondsSinceEpoch ~/ 1000;
    // A workout that ends before it starts, or runs longer than a day, is a bad
    // record. Dropped rather than repaired — we did not measure it and have no
    // standing to decide what it should have said.
    if (end <= start || end - start > 24 * 60 * 60) continue;
    double? own(HealthDataType type) {
      double? sum;
      for (final q in parts!) {
        final n = q.value;
        if (q.type != type ||
            q.sourceName != p.sourceName ||
            n is! NumericHealthValue ||
            !_overlaps(q, p) ||
            q.dateFrom.isBefore(p.dateFrom.subtract(_kPartSlack)) ||
            q.dateTo.isAfter(p.dateTo.add(_kPartSlack))) {
          continue;
        }
        sum = (sum ?? 0) + n.numericValue;
      }
      return sum == 0 ? null : sum;
    }

    out.add(ImportedWorkoutRow(
      uuid: p.uuid,
      startTs: start,
      endTs: end,
      kind: v.workoutActivityType.name,
      // MANDATORY. A workout whose source we cannot name is one we cannot
      // honestly display, because the entire claim is "we did not measure this".
      source: p.sourceName.trim().isEmpty ? 'Unknown app' : p.sourceName,
      energyKcal: parts == null
          ? v.totalEnergyBurned?.toDouble()
          : own(HealthDataType.TOTAL_CALORIES_BURNED),
      distanceM: parts == null
          ? v.totalDistance?.toDouble()
          : own(HealthDataType.DISTANCE_DELTA),
      steps: parts == null
          ? v.totalSteps
          : own(HealthDataType.STEPS)?.round(),
    ));
  }
  return out;
}

/// Turn one channel route payload into `workout_route` rows.
///
/// Shape from Swift: `{uuid: String, points: [[lat, lng, alt, tsMs], …]}`.
/// Anything malformed is skipped rather than defaulted — a (0, 0) coordinate is
/// a real place in the Gulf of Guinea and would draw a line to it.
///
/// The rows carry `session_id` themselves: `LocalDb.appendRoutePoints` inserts
/// the maps verbatim and does NOT stamp its `sessionId` argument onto them
/// (see `RoutePoint.toRow`, which supplies it the same way).
@visibleForTesting
List<Map<String, Object?>> routeRowsFrom(Object? payload) {
  if (payload is! Map) return const [];
  final uuid = payload['uuid'];
  if (uuid is! String || uuid.isEmpty) return const [];
  final pts = payload['points'];
  if (pts is! List) return const [];
  final out = <Map<String, Object?>>[];
  var seq = 0;
  for (final raw in pts) {
    if (raw is! List || raw.length < 4) continue;
    final lat = (raw[0] as num?)?.toDouble();
    final lng = (raw[1] as num?)?.toDouble();
    final ts = (raw[3] as num?)?.toInt();
    if (lat == null || lng == null || ts == null) continue;
    if (lat.isNaN || lng.isNaN || lat.abs() > 90 || lng.abs() > 180) continue;
    out.add({
      'session_id': uuid,
      'seq': seq++,
      'ts_ms': ts,
      'lat': lat,
      'lng': lng,
      'alt': (raw[2] as num?)?.toDouble(),
      'accuracy': null,
    });
  }
  return out;
}

/// The routes from one channel payload worth storing, keyed by workout uuid.
///
/// Only uuids in [keep] — the workouts this pass actually stored — get a route.
/// The Swift side returns the route of EVERY workout in the window, including
/// ones `workoutsFrom` dropped (over 24 h, ending before they start), our own
/// exports and tombstoned deletes. A route stored for any of those sits under a
/// session_id with no `imported_workout` row: never shown, and out of reach of
/// every delete path, which all start from that row. That is precise location
/// history kept for a workout the app says it did not import.
@visibleForTesting
Iterable<MapEntry<String, List<Map<String, Object?>>>> routesToStore(
    List<Object?> payload, Set<String> keep) sync* {
  for (final entry in payload) {
    if (entry is! Map) continue;
    final uuid = entry['uuid'];
    if (uuid is! String || uuid.isEmpty) continue;
    if (!keep.contains(uuid)) continue;
    final rows = routeRowsFrom(entry);
    if (rows.isEmpty) continue;
    yield MapEntry(uuid, rows);
  }
}

/// Settled workouts the Swift side checked and found no route for (an entry
/// with an empty `points` list). Remembered so the next pass skips them instead
/// of re-querying HealthKit for every gym or yoga session in the window.
@visibleForTesting
Set<String> routelessFrom(List<Object?> payload, Set<String> settled) => {
      for (final entry in payload)
        if (entry is Map &&
            entry['points'] is List &&
            (entry['points'] as List).isEmpty &&
            settled.contains(entry['uuid']))
          entry['uuid'] as String,
    };

const _kRoutelessPref = 'health_routeless_workout_uuids';

/// "RUNNING" → "Running". The health store's own enum name, title-cased and
/// de-underscored.
///
/// Not mapped through a lookup table on purpose: a map would need an entry for
/// every one of ~80 activity types and would print a blank for whatever the
/// next OS version adds. Here rather than on a screen because both the Workout
/// history and the receipt list have to say the same word for the same row.
String importedWorkoutTitle(Object? kind) {
  // Checked, not cast. It reads a `Map<String, dynamic>` straight off sqflite,
  // and a cast that throws here would take a whole history screen down over a
  // column that was the wrong type.
  final raw = kind is String ? kind.trim() : '';
  if (raw.isEmpty) return 'Workout';
  return raw
      .split('_')
      .where((w) => w.isNotEmpty)
      .map((w) => w[0].toUpperCase() + w.substring(1).toLowerCase())
      .join(' ');
}

/// What one import did, so the screen can report it rather than guess.
@immutable
class WorkoutImportResult {
  const WorkoutImportResult({
    this.workouts = 0,
    this.withRoutes = 0,
    this.routesSupported = false,
  });

  /// Workouts stored (new or updated).
  final int workouts;

  /// How many of them came with coordinates.
  final int withRoutes;

  /// Whether routes were even askable on this platform. False on Android, so
  /// "no routes" can be reported as "not supported here" rather than as "none
  /// found" — two very different sentences for the user.
  final bool routesSupported;
}

const String _kTombstonesPref = 'health_workout_import_deleted';

/// Health-store workout uuids the user has DELETED here. The source still has
/// them, so without this list the next import would bring each one back.
Future<Set<String>> deletedUuids() async {
  final prefs = await SharedPreferences.getInstance();
  return {...(prefs.getStringList(_kTombstonesPref) ?? const [])};
}

// Serialized: each write replaces the whole list, so two overlapping calls
// would each drop the other's uuid.
Future<void> _tombstoneWrites = Future.value();

Future<void> rememberDeletedUuid(String uuid) => _tombstoneWrites =
    _tombstoneWrites.catchError((_) {}).then((_) => _remember(uuid));

Future<void> _remember(String uuid) async {
  final prefs = await SharedPreferences.getInstance();
  final set = await deletedUuids();
  if (set.contains(uuid)) return;
  await prefs.setStringList(_kTombstonesPref, [...set, uuid]);
}


class HealthWorkoutImporter {
  HealthWorkoutImporter({Health? health, bool? isApple})
      : _health = health ?? Health(),
        _isApple = isApple ?? (Platform.isIOS || Platform.isMacOS);

  final Health _health;
  final bool _isApple;

  /// READ only. The export half writes workouts; this never does.
  static const List<HealthDataType> types = [HealthDataType.WORKOUT];

  /// What the read needs granted. On Health Connect the plugin reads each
  /// session's distance, total calories and steps alongside it, and one
  /// missing read permission makes the whole call come back empty.
  List<HealthDataType> get _readTypes => _isApple
      ? types
      : const [
          HealthDataType.WORKOUT,
          HealthDataType.DISTANCE_DELTA,
          HealthDataType.TOTAL_CALORIES_BURNED,
          HealthDataType.STEPS,
        ];

  bool get routesSupported => _isApple;

  /// NON-PROMPTING read-permission probe for the auto path: true when the
  /// store granted WORKOUT read, or (Apple) when it cannot say. Never shows a
  /// dialog — the manual Import button's tap is the only place that question
  /// gets asked.
  ///
  /// HealthKit never reveals a READ grant: `hasPermissions` answers null for
  /// READ whether or not the user allowed it, so `== true` kept the auto path
  /// off on every iPhone. A read without a grant returns an empty list (no
  /// prompt, no error), and sync() writes nothing on an empty read, so the
  /// throttled read is safe to just try.
  Future<bool> hasReadPermission() async {
    try {
      await _health.configure();
      final ok = await _health.hasPermissions(_readTypes,
          permissions: [for (final _ in _readTypes) HealthDataAccess.READ]);
      return ok == true || (_isApple && ok == null);
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestPermission() async {
    try {
      await _health.configure();
      final perms = [for (final _ in _readTypes) HealthDataAccess.READ];
      final already =
          await _health.hasPermissions(_readTypes, permissions: perms);
      if (already == true) return true;
      return await _health.requestAuthorization(_readTypes, permissions: perms);
    } catch (e) {
      debugPrint('[imported_workout] permission: $e');
      return false;
    }
  }

  /// Read the window, store the workouts, then fetch each one's route on Apple.
  ///
  /// An empty store (and, on Apple, a denied read, which HealthKit hands back
  /// as an empty list) is a zero result. A read that THROWS — a Health Connect
  /// quota or SecurityException, the provider updating mid-read — propagates:
  /// swallowing it into the same zero told the user the store held no
  /// workouts when it was never read at all.
  ///
  /// [prompt] is true only from the manual Import tap: it lets the route
  /// fetch ask for the separate workoutRoute grant. The auto path leaves it
  /// false so a cadence pass never pops a HealthKit sheet.
  Future<WorkoutImportResult> sync({DateTime? now, bool prompt = false}) async {
    final end = now ?? DateTime.now();
    final start = end.subtract(Duration(
      days: _isApple ? kImportWindowDaysApple : kImportWindowDaysAndroid,
    ));
    final List<ImportedWorkoutRow> rows;
    final ownSources = <String>{};
    await _health.configure();
    final points = await _health.getHealthDataFromTypes(
      types: types,
      startTime: start,
      endTime: end,
    );
    String? ownApp;
    try {
      ownApp = (await PackageInfo.fromPlatform()).packageName;
    } catch (_) {}
    final unread = <String, Set<String>>{};
    rows = workoutsFrom(points,
        ownApp: ownApp,
        parts: _isApple ? null : await _parts(points, ownApp, unread));
    for (final p in points) {
      if (p.type != HealthDataType.WORKOUT || !_isOwn(p, ownApp)) continue;
      ownSources.add(p.sourceName);
    }
    // Imports from before the own-app filter stored one copy of every band
    // session per export pass, each under a uuid the store no longer has, so
    // they can only be found by the source name our own workouts carry.
    await LocalDb.deleteImportedWorkoutsFrom(ownSources);
    if (points.isEmpty) {
      return WorkoutImportResult(routesSupported: routesSupported);
    }
    // A workout the user DELETED must not resurrect on the next read: the
    // uuid goes onto a tombstone list at delete time, and anything on it is
    // dropped here (workout row AND its route) before it can come back.
    final tombstones = await deletedUuids();
    final alive = [
      for (final r in rows)
        if (!tombstones.contains(r.uuid)) r,
    ];
    await LocalDb.putImportedWorkouts([for (final r in alive) r.toRow()],
        unread: unread);
    // A workout deleted in the health app simply stops coming back, so the
    // upsert above never removes it. Anything stored in this window that the
    // read no longer returns goes. Without the read grant both stores still
    // return the workouts we wrote ourselves, so a read holding nothing else
    // may be a denied one and must not wipe the history. Health Connect can
    // say whether the read is granted (HealthKit can't), and requestPermission
    // passes on a partial grant, so ask here.
    if ((ownApp != null &&
            points.any((p) =>
                p.type == HealthDataType.WORKOUT && !_isOwn(p, ownApp))) ||
        (!_isApple && await hasReadPermission())) {
      await LocalDb.deleteImportedWorkoutsMissing(
        start.millisecondsSinceEpoch ~/ 1000,
        end.millisecondsSinceEpoch ~/ 1000,
        {
          for (final p in points)
            if (p.type == HealthDataType.WORKOUT) p.uuid,
        },
      );
    }
    // A route can still be filling in shortly after a workout ends (watch
    // sync), so only older workouts count as final.
    final settledBefore =
        DateTime.now().millisecondsSinceEpoch ~/ 1000 - 6 * 3600;
    final withRoutes = await _importRoutes(start, end,
        keep: {for (final r in alive) r.uuid},
        settled: {
          for (final r in alive)
            if (r.endTs < settledBefore) r.uuid,
        },
        prompt: prompt);
    // Re-read: a workout scored or deleted while this pass was in flight, or
    // one an interrupted pass tombstoned without removing, must not stay
    // listed (or keep a route) beside the session that replaced it.
    final dead = await deletedUuids();
    for (final r in rows) {
      if (dead.contains(r.uuid)) await LocalDb.deleteImportedWorkout(r.uuid);
    }
    return WorkoutImportResult(
      workouts: alive.length,
      withRoutes: withRoutes,
      routesSupported: routesSupported,
    );
  }

  /// The distance, calorie and step records around each foreign workout. Read
  /// per workout: a month of steps from every app is far more rows. A workout
  /// whose read fails is still imported, and [unread] gets the totals no app had
  /// a record for: the plugin answers a failed read with an empty list too.
  Future<Iterable<HealthDataPoint>> _parts(List<HealthDataPoint> workouts,
      String? ownApp, Map<String, Set<String>> unread) async {
    // By uuid: two overlapping workouts return the same record twice.
    final out = <String, HealthDataPoint>{};
    final wanted = {
      for (final r in workoutsFrom(workouts, ownApp: ownApp)) r.uuid,
    };
    for (final w in workouts) {
      if (!wanted.remove(w.uuid)) continue;
      var got = const <HealthDataPoint>[];
      try {
        got = await _health.getHealthDataFromTypes(
          types: [for (final t in _readTypes) if (!types.contains(t)) t],
          startTime: w.dateFrom.subtract(_kPartSlack),
          endTime: w.dateTo.add(_kPartSlack),
        );
      } catch (e) {
        debugPrint('[imported_workout] totals: $e');
      }
      for (final p in got) {
        out[p.uuid] = p;
      }
      final read = {
        for (final p in got)
          if (_overlaps(p, w)) p.type,
      };
      unread[w.uuid] = {
        if (!read.contains(HealthDataType.TOTAL_CALORIES_BURNED)) 'energy_kcal',
        if (!read.contains(HealthDataType.DISTANCE_DELTA)) 'distance_m',
        if (!read.contains(HealthDataType.STEPS)) 'steps',
      };
    }
    return out.values;
  }

  /// Pull every route in the window in ONE channel call and file each under its
  /// workout's uuid. Returns how many workouts got coordinates.
  ///
  /// One call rather than one per workout: each `HKWorkoutRoute` query is an
  /// async round trip, and 90 days of running is a lot of them to serialise
  /// across the channel one at a time.
  Future<int> _importRoutes(DateTime start, DateTime end,
      {required Set<String> keep,
      required Set<String> settled,
      bool prompt = false}) async {
    if (!routesSupported) return 0;
    // A settled workout's route is final, so one already stored is not
    // fetched or rewritten again: the hourly auto pass would otherwise move
    // and re-insert every point of the whole window each time.
    final have = <String>{};
    for (final u in settled) {
      if (await LocalDb.sessionHasRoute(u)) have.add(u);
    }
    // Settled workouts already checked and found route-less. Only a
    // user-started import (prompt) records them, since an auto pass may read
    // with an undecided route grant and see empty for every workout. A prompt
    // also re-checks the window and clears its entries up front, so a failed
    // call still leaves them retryable.
    final prefs = await SharedPreferences.getInstance();
    var stored = prefs.getStringList(_kRoutelessPref) ?? const <String>[];
    if (prompt && stored.any(keep.contains)) {
      stored = stored.where((u) => !keep.contains(u)).toList();
      await prefs.setStringList(_kRoutelessPref, stored);
    }
    final skip = {...have, ...settled.intersection(stored.toSet())};
    final want = keep.difference(skip);
    if (want.isEmpty) return have.length;
    List<Object?> payload;
    try {
      final res = await kHealthRoutesChannel.invokeMethod<List<Object?>>(
        'routes',
        {
          'fromMs': start.millisecondsSinceEpoch,
          'toMs': end.millisecondsSinceEpoch,
          'prompt': prompt,
          'skip': skip.toList(),
        },
      );
      payload = res ?? const [];
    } catch (e) {
      // A missing channel (a build without the Swift file) or a refused
      // HealthKit read must not lose the workouts already stored above.
      debugPrint('[imported_workout] routes: $e');
      return have.length;
    }
    final fresh = prompt ? routelessFrom(payload, settled) : <String>{};
    if (fresh.isNotEmpty) {
      // Re-read: another pass may have written while the channel call ran.
      // ponytail: capped list, not a table; an evicted uuid is just re-queried once.
      final cur = prefs.getStringList(_kRoutelessPref) ?? const <String>[];
      final merged = {...cur, ...fresh}.toList();
      await prefs.setStringList(_kRoutelessPref,
          merged.length > 2000 ? merged.sublist(merged.length - 2000) : merged);
    }
    var n = have.length;
    for (final route in routesToStore(payload, want)) {
      await LocalDb.appendRoutePoints(route.key, route.value);
      n++;
    }
    return n;
  }
}
