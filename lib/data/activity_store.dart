import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:openstrap_analytics/onehz.dart' show napNightContinuationSec;
import 'package:sqflite/sqflite.dart';

import '../compute/manual_session.dart';
import '../compute/derivation_engine.dart' show kAlgoVersion;
import '../compute/nap_edits.dart';
import '../models/activity_suggestion.dart';
import 'day_label.dart';

enum _MergeSaved { no, same, otherType }

/// The single persistence seam for proposals and review decisions. Computing a
/// proposal never writes a session or credits sleep. All actions are atomic.
class ActivityStore {
  ActivityStore(this.db);
  final Database db;

  static Future<void> create(DatabaseExecutor db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS activity_suggestions (
      id TEXT PRIMARY KEY, kind TEXT NOT NULL, day_id TEXT NOT NULL,
      start_ts INTEGER NOT NULL, end_ts INTEGER NOT NULL,
      detection_start INTEGER NOT NULL, detection_end INTEGER NOT NULL,
      details_json TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
      revision INTEGER NOT NULL DEFAULT 0, linked_id TEXT,
      created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
    )''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS activity_pending '
      'ON activity_suggestions(status, start_ts)',
    );
    await db.execute('''CREATE TABLE IF NOT EXISTS activity_review_meta (
      id INTEGER PRIMARY KEY CHECK(id = 1), activated_at INTEGER NOT NULL,
      revision INTEGER NOT NULL DEFAULT 0, legacy_migrated INTEGER NOT NULL DEFAULT 0,
      alert_after_ts INTEGER NOT NULL DEFAULT 0
    )''');
    final metaCols = await db.rawQuery(
      'PRAGMA table_info(activity_review_meta)',
    );
    if (!metaCols.any((r) => r['name'] == 'alert_after_ts')) {
      await db.execute(
        'ALTER TABLE activity_review_meta ADD COLUMN alert_after_ts INTEGER NOT NULL DEFAULT 0',
      );
    }
    await _ensureMeta(db);
    await db.execute('''CREATE TABLE IF NOT EXISTS activity_review_days (
      day_id TEXT PRIMARY KEY, revision INTEGER NOT NULL
    )''');
    final cols = await db.rawQuery('PRAGMA table_info(sleep_nap)');
    if (cols.isNotEmpty && !cols.any((r) => r['name'] == 'payload_json')) {
      await db.execute('ALTER TABLE sleep_nap ADD COLUMN payload_json TEXT');
    }
  }

  static Future<void> _ensureMeta(DatabaseExecutor tx) async {
    await tx.insert('activity_review_meta', {
      'id': 1,
      'activated_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  /// Small, resumable legacy transfer outside the schema upgrade transaction.
  Future<void> migrateLegacy() async {
    await _ensureMeta(db);
    while (true) {
      final finished = await db.transaction((tx) async {
        final meta = (await tx.query('activity_review_meta')).single;
        if (meta['legacy_migrated'] == 1) return true;
        final rows = await tx.rawQuery('''SELECT w.* FROM workout_suggestions w
          WHERE NOT EXISTS (SELECT 1 FROM activity_suggestions a WHERE a.id=w.id)
          ORDER BY w.created_at, w.id LIMIT 100''');
        for (final row in rows) {
          final s = row['start_ts'] as int, e = row['end_ts'] as int;
          final saved = await _overlappingSessions(tx, s, e);
          await tx.insert('activity_suggestions', {
            'id': row['id'],
            'kind': 'workout',
            'day_id': row['date'],
            'start_ts': s,
            'end_ts': e,
            'detection_start': s,
            'detection_end': e,
            'details_json': jsonEncode(row),
            'status': e <= s || saved.isNotEmpty
                ? 'superseded'
                : row['dismissed'] == 1
                ? 'discarded'
                : 'pending',
            'created_at': row['created_at'],
            'updated_at': row['created_at'],
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        if (rows.length < 100) {
          await tx.update('activity_review_meta', {'legacy_migrated': 1});
          return true;
        }
        return false;
      });
      if (finished) return;
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// How long an unanswered suggestion stays in the review list. Nearly half
  /// of all suggestions were never answered and piled up; past a week nobody
  /// remembers whether a bout was a workout. The rows stay, unchanged.
  static const int pendingShownForSec = 7 * 86400;

  static int _pendingFloorTs([int? nowTs]) =>
      (nowTs ?? DateTime.now().millisecondsSinceEpoch ~/ 1000) -
      pendingShownForSec;

  Future<List<ActivitySuggestion>> pending({int? nowTs}) async {
    await migrateLegacy();
    return [
      for (final r in await db.query(
        'activity_suggestions',
        where: "status = 'pending' AND end_ts >= ?",
        whereArgs: [_pendingFloorTs(nowTs)],
        orderBy: 'start_ts DESC, id ASC',
      ))
        ActivitySuggestion.fromRow(r),
    ];
  }

  Future<int> pendingCount({int? nowTs}) async {
    await migrateLegacy();
    return Sqflite.firstIntValue(
          await db.rawQuery(
            "SELECT COUNT(*) FROM activity_suggestions "
            "WHERE status = 'pending' AND end_ts >= ?",
            [_pendingFloorTs(nowTs)],
          ),
        ) ??
        0;
  }

  Future<ActivitySuggestion?> get(String id) async {
    final rows = await db.query(
      'activity_suggestions',
      where: 'id = ?',
      whereArgs: [id],
    );
    return rows.isEmpty ? null : ActivitySuggestion.fromRow(rows.single);
  }

  /// A later normal derive can encounter rows restored by an import. Those
  /// detections still belong in the list, but must not alert about the import.
  static Future<void> suppressImportedAlerts(DatabaseExecutor tx) async {
    await _ensureMeta(tx);
    await tx.update('activity_review_meta', {
      'alert_after_ts': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    });
  }

  Future<bool> mayNotifyNew(ActivitySuggestion suggestion, {int? nowTs}) async {
    // The row as it stands: a removed nap can come back under the same id with
    // other times, and it is that one the prompt would open. Read together with
    // the import cutoff, so nothing is stored between the two.
    final rows = await db.rawQuery(
      'SELECT s.*, m.alert_after_ts FROM activity_suggestions s, '
      'activity_review_meta m WHERE s.id = ?',
      [suggestion.id],
    );
    if (rows.isEmpty) return false;
    final s = ActivitySuggestion.fromRow(rows.single);
    if (s.status != ActivityReviewStatus.pending) return false;
    final age =
        (nowTs ?? DateTime.now().millisecondsSinceEpoch ~/ 1000) - s.endTs;
    // A nap can be held back this long before it is first asked about (see
    // DerivationEngine._openNightFrom), so its two hours start after that.
    final held = s.kind == ActivityKind.nap ? napNightContinuationSec : 0;
    if (age < 0 || age >= 2 * 3600 + held) return false;
    return s.endTs > (rows.single['alert_after_ts'] as int);
  }

  /// Returns only genuinely NEW pending proposals, for one-time notification.
  Future<List<ActivitySuggestion>> reconcile(
    ActivityKind kind,
    List<Map<String, dynamic>> candidates,
  ) async {
    await migrateLegacy();
    return db.transaction((tx) async {
      final meta = (await tx.query('activity_review_meta')).single;
      final cutoff = meta['activated_at'] as int;
      final created = <ActivitySuggestion>[];
      for (final c in candidates) {
        final start = ((c['start_ts'] ?? c['start']) as num).toInt();
        final end = ((c['end_ts'] ?? c['end']) as num).toInt();
        if (end <= start) continue;
        // Longer than a confirmation could save: never offer it for review —
        // retire any pending rows it overlaps instead of keeping or
        // re-creating them.
        if (kind == ActivityKind.nap && end - start > kMaxSecondSleepSec) {
          await tx.rawUpdate(
            "UPDATE activity_suggestions SET status = 'superseded' "
            "WHERE kind = ? AND status = 'pending' AND start_ts < ? AND end_ts > ?",
            [kind.name, end, start],
          );
          continue;
        }
        final matches = await tx.query(
          'activity_suggestions',
          where:
              "kind = ? AND detection_start < ? AND detection_end > ? "
              "AND NOT (status = 'superseded' AND linked_id IS NOT NULL)",
          whereArgs: [kind.name, end, start],
          orderBy: 'created_at ASC, id ASC',
        );
        // A decided interval wins over every re-detection, including a merger
        // that now covers both a decided and a still-pending fragment.
        final decided = matches.where((m) => m['status'] != 'pending').toList();
        if (decided.isNotEmpty || await _overlapsSleep(tx, start, end)) {
          for (final m in matches) {
            await tx.update(
              'activity_suggestions',
              {
                'detection_start': math.min(m['detection_start'] as int, start),
                'detection_end': math.max(m['detection_end'] as int, end),
                if (m['status'] == 'pending') 'status': 'superseded',
              },
              where: 'id = ?',
              whereArgs: [m['id']],
            );
          }
          continue;
        }
        if (matches.isEmpty && start < cutoff) continue;
        final now = DateTime.now().millisecondsSinceEpoch;
        final id = matches.isEmpty
            ? (c['id'] as String? ?? '${kind.name}:$start')
            : matches.first['id'] as String;
        final details = jsonEncode(c);
        if (matches.isEmpty) {
          final row = <String, dynamic>{
            'id': id,
            'kind': kind.name,
            'day_id': dayLabelOf(
              DateTime.fromMillisecondsSinceEpoch(start * 1000),
            ),
            'start_ts': start,
            'end_ts': end,
            'detection_start': start,
            'detection_end': end,
            'details_json': details,
            'status': 'pending',
            // A proposal removed and made again keeps its id, and a screen
            // still holding the old one must not match it: removing it put
            // this above any revision it had.
            'revision': meta['revision'],
            'created_at': now,
            'updated_at': now,
          };
          await tx.insert('activity_suggestions', row);
          created.add(ActivitySuggestion.fromRow(row));
        } else {
          final first = matches.first;
          // A slower pass from another engine can land after a newer one; a
          // same-start bout only grows, so it never moves the end back.
          // Workouts only: a nap's end can legitimately move back once more
          // of the day is staged.
          if (kind == ActivityKind.workout &&
              first['start_ts'] == start &&
              (first['end_ts'] as int) > end) {
            continue;
          }
          final changed =
              first['start_ts'] != start ||
              first['end_ts'] != end ||
              first['details_json'] != details;
          await tx.update(
            'activity_suggestions',
            {
              'start_ts': start,
              'end_ts': end,
              'day_id': dayLabelOf(
                DateTime.fromMillisecondsSinceEpoch(start * 1000),
              ),
              'details_json': details,
              'detection_start': matches.fold<int>(
                start,
                (int a, m) => math.min(a, m['detection_start'] as int),
              ),
              'detection_end': matches.fold<int>(
                end,
                (int a, m) => math.max(a, m['detection_end'] as int),
              ),
              'revision': (first['revision'] as int) + (changed ? 1 : 0),
              'updated_at': now,
            },
            where: 'id = ?',
            whereArgs: [id],
          );
          for (final duplicate in matches.skip(1)) {
            await tx.update(
              'activity_suggestions',
              {'status': 'superseded', 'linked_id': id},
              where: 'id = ?',
              whereArgs: [duplicate['id']],
            );
          }
        }
      }
      return created;
    });
  }

  static Future<List<Map<String, dynamic>>> _overlappingSessions(
    DatabaseExecutor tx,
    int s,
    int e,
  ) => tx.query(
    'sessions',
    where: 'start_ts < ? AND COALESCE(end_ts, ?) > ?',
    whereArgs: [e, DateTime.now().millisecondsSinceEpoch ~/ 1000, s],
  );

  static Future<bool> _overlapsSleep(DatabaseExecutor tx, int s, int e) async {
    final naps = await tx.query(
      'sleep_nap',
      where: "source != 'rejected' AND start_ts < ? AND end_ts > ?",
      whereArgs: [e, s],
    );
    if (naps.isNotEmpty) return true;
    for (final b in await _nightsAround(tx, s, e)) {
      // Before its first recompute, a pre-upgrade nap still lives only in the
      // day bundle. It is already logged and takes precedence just as a nap
      // that has been copied into the accepted-record table does.
      final legacy = (b['naps'] as Map?)?['value'];
      if (legacy is List) {
        for (final nap in legacy.whereType<Map>()) {
          final ns = nap['start'] as num?, ne = nap['end'] as num?;
          if (ns != null && ne != null && s < ne && e > ns) return true;
        }
      }
      if (_mainSleepOverlaps(b, s, e)) return true;
    }
    return (await _overlappingSessions(tx, s, e)).isNotEmpty;
  }

  /// Whether [s, e) overlaps a main sleep the derived history already holds —
  /// the night that ends on [s]'s date, or the one that begins that evening
  /// and belongs to tomorrow. A nap logged inside one is time the night's TST
  /// already counts, and every reader sums naps on top of it.
  static Future<bool> overlapsMainSleep(
    DatabaseExecutor tx,
    int s,
    int e,
  ) async {
    for (final b in await _nightsAround(tx, s, e)) {
      if (_mainSleepOverlaps(b, s, e)) return true;
    }
    return false;
  }

  /// The main-sleep windows (epoch ms) of the nights around [s, e) — the
  /// night ending on [s]'s date and the one beginning that evening. Used to
  /// PROTECT night samples when a nap window is deleted from the health
  /// store after the night shifted onto it.
  static Future<List<({int onsetMs, int offsetMs})>> mainSleepWindowsAround(
    DatabaseExecutor tx,
    int s,
    int e,
  ) async {
    final out = <({int onsetMs, int offsetMs})>[];
    for (final b in await _nightsAround(tx, s, e)) {
      final w = ((b['sleep'] as Map?)?['window'] as Map?)?['value'];
      if (w is Map) {
        final on = w['onset_ms'], off = w['offset_ms'];
        if (on is num && off is num && off > on) {
          out.add((onsetMs: on.toInt(), offsetMs: off.toInt()));
        }
      }
    }
    return out;
  }

  /// The main-sleep window (epoch ms) of the night stored under the date after
  /// [dayId], which is the one that can cover an evening nap filed under
  /// [dayId]. [dayId]'s own night is left out on purpose: composition reads it
  /// from the incoming bundle, and the stored row may be the one it replaces.
  static Future<List<({int onsetMs, int offsetMs})>> nextNightWindows(
    DatabaseExecutor tx,
    String dayId,
  ) async {
    // A restored backup can carry a day id or a payload that will not parse; the
    // neighbour then simply has no readable window, and the write goes on.
    final d = DateTime.tryParse(dayId);
    if (d == null) return const [];
    final next = dayLabelOf(DateTime(d.year, d.month, d.day + 1, 12));
    final rows = await tx.query(
      'day_result',
      columns: ['payload_json'],
      where: 'day_id = ? AND algo_version <= ?',
      whereArgs: [next, kAlgoVersion],
      orderBy: 'algo_version DESC',
      limit: 1,
    );
    if (rows.isEmpty) return const [];
    try {
      final w = _storedWindow(jsonDecode(rows.single['payload_json'] as String));
      return w == null ? const [] : [w];
    } catch (_) {
      return const [];
    }
  }

  static ({int onsetMs, int offsetMs})? _storedWindow(Object? bundle) {
    final value = ((bundle is Map ? bundle['sleep'] : null) is Map
        ? ((bundle as Map)['sleep'] as Map)['window']
        : null);
    final w = value is Map ? value['value'] : null;
    if (w is! Map) return null;
    final on = w['onset_ms'], off = w['offset_ms'];
    if (on is! num || off is! num || off <= on) return null;
    return (onsetMs: on.toInt(), offsetMs: off.toInt());
  }

  static final Set<void Function()> _napQueuedListeners = {};

  /// Whoever can run review processing (a derive coordinator) listens here. A
  /// queued review job is durable but only runs when processing starts, so every
  /// path that queues one, whether a derive, a rescan, an import or a deletion,
  /// reaches it through this one signal instead of each wiring its own start.
  /// More than one coordinator can be alive, so it is a set, not one slot.
  static void addNapDaysQueuedListener(void Function() listener) =>
      _napQueuedListeners.add(listener);
  static void removeNapDaysQueuedListener(void Function() listener) =>
      _napQueuedListeners.remove(listener);

  /// Once a night is stored, queues every earlier day whose auto-logged nap that
  /// night covers, or covered before it changed, for a recompose, so the nap
  /// stops counting a second time or comes back when the night moved off it. A
  /// nap is filed under the date it started on, which for a sleep begun before
  /// midnight is not the date the night is stored under. [previous] is the
  /// bundle this one replaces.
  ///
  /// Also removes the pending nap suggestions the night overlaps. They were made
  /// from a sync while the night was still open; now that it holds them the
  /// detector no longer finds them, so [reconcile] never reaches them, and
  /// [confirm] could only refuse them (#1431). Removed rather than superseded:
  /// nobody decided them, and a night later corrected off a nap must be able to
  /// bring it back.
  static Future<void> queueNapsCoveredBy(
    DatabaseExecutor tx,
    String dayId,
    Map bundle, {
    Map? previous,
  }) async {
    final night = _storedWindow(bundle);
    if (night != null) {
      const covered =
          "kind = 'nap' AND status = 'pending' AND start_ts < ? AND end_ts > ?";
      final args = [night.offsetMs ~/ 1000, night.onsetMs ~/ 1000];
      final last = (await tx.rawQuery(
        'SELECT MAX(revision) AS r FROM activity_suggestions WHERE $covered',
        args,
      )).single['r'] as int?;
      if (last != null) {
        await _ensureMeta(tx);
        await tx.rawUpdate(
          'UPDATE activity_review_meta SET revision = MAX(revision, ?) + 1',
          [last],
        );
        await tx.delete('activity_suggestions', where: covered, whereArgs: args);
      }
    }
    final windows = [?night, ?_storedWindow(previous)];
    if (windows.isEmpty) return;
    final days = <String>{};
    for (final w in windows) {
      final rows = await tx.query(
        'sleep_nap',
        where: "source = 'confirmed' AND day_id != ? AND start_ts < ? AND end_ts > ?",
        whereArgs: [dayId, w.offsetMs ~/ 1000, w.onsetMs ~/ 1000],
      );
      for (final r in rows) {
        final payload = r['payload_json'];
        if (payload is! String) continue;
        Object? m;
        try {
          m = jsonDecode(payload);
        } catch (_) {
          continue; // an unreadable snapshot is not an auto-logged nap
        }
        if (m is! Map || m['auto_logged'] != true) continue;
        final s = (r['start_ts'] as int) * 1000, e = (r['end_ts'] as int) * 1000;
        final inside = (e < w.offsetMs ? e : w.offsetMs) - (s > w.onsetMs ? s : w.onsetMs);
        if (e > s && inside * 2 >= e - s) days.add(r['day_id'] as String);
      }
    }
    for (final day in days) {
      await _changed(tx, day);
    }
    // After the caller's transaction, not inside it.
    if (days.isNotEmpty) {
      Timer.run(() {
        for (final listener in [..._napQueuedListeners]) {
          listener();
        }
      });
    }
  }

  /// Queues every day that holds an auto-logged nap for a recompose. The
  /// recompose is idempotent and reads the nights stored NOW, so it settles each
  /// nap either way: absorbed where a stored night covers it, counted again where
  /// none does. That makes it the right tool where the windows that changed are
  /// no longer on disk, after an upgrade or a restore that replaced a night.
  /// Returns how many days it queued.
  static Future<int> queueAutoLoggedNapDays(DatabaseExecutor tx) async {
    final rows = await tx.query(
      'sleep_nap',
      columns: ['day_id', 'payload_json'],
      where: "source = 'confirmed'",
    );
    final days = <String>{};
    for (final r in rows) {
      final payload = r['payload_json'];
      if (payload is! String) continue;
      Object? m;
      try {
        m = jsonDecode(payload);
      } catch (_) {
        continue;
      }
      if (m is Map && m['auto_logged'] == true) days.add(r['day_id'] as String);
    }
    for (final day in days) {
      await _changed(tx, day);
    }
    if (days.isNotEmpty) {
      Timer.run(() {
        for (final listener in [..._napQueuedListeners]) {
          listener();
        }
      });
    }
    return days.length;
  }

  static Future<List<Map>> _nightsAround(
    DatabaseExecutor tx,
    int s,
    int e,
  ) async {
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(s * 1000));
    final end = DateTime.fromMillisecondsSinceEpoch(e * 1000);
    // An evening interval can overlap the main sleep owned by tomorrow's
    // wake date. Walk calendar dates rather than adding a fixed 24 hours.
    final next = dayLabelOf(DateTime(end.year, end.month, end.day + 1));
    final nights = await tx.rawQuery(
      '''SELECT d.payload_json FROM day_result d
      WHERE d.day_id BETWEEN ? AND ? AND d.algo_version =
        (SELECT MAX(r.algo_version) FROM day_result r WHERE r.day_id = d.day_id AND r.algo_version <= ?)''',
      [day, next, kAlgoVersion],
    );
    // A restored backup can leave a payload that is not JSON or not an object.
    final out = <Map>[];
    for (final r in nights) {
      try {
        final b = jsonDecode(r['payload_json'] as String);
        if (b is Map) out.add(b);
      } catch (_) {}
    }
    return out;
  }

  static bool _mainSleepOverlaps(Map bundle, int s, int e) {
    final value = ((bundle['sleep'] as Map?)?['window'] as Map?)?['value'];
    // Absent metric envelopes store '—', not a window object.
    final w = value is Map ? value : null;
    final ns = w?['onset_ms'] as num?, ne = w?['offset_ms'] as num?;
    return ns != null && ne != null && s * 1000 < ne && e * 1000 > ns;
  }

  /// Retires every pending [kind] row overlapping [s, e). Returns the days of
  /// the rows it retired, for callers that mark them changed.
  static Future<Set<String>> supersede(
    DatabaseExecutor tx,
    ActivityKind kind,
    int s,
    int e,
  ) async {
    const where =
        "kind = ? AND status = 'pending' AND start_ts < ? AND end_ts > ?";
    final args = [kind.name, e, s];
    final days = {
      for (final r in await tx.query('activity_suggestions',
          columns: ['day_id'], distinct: true, where: where, whereArgs: args))
        r['day_id'] as String,
    };
    if (days.isEmpty) return days;
    await tx.rawUpdate(
      "UPDATE activity_suggestions SET status = 'superseded' WHERE $where",
      args,
    );
    return days;
  }

  Future<void> discard(ActivitySuggestion expected) =>
      db.transaction((tx) async {
        final row = await _check(tx, expected, 'discarded');
        if (row == null) return;
        await tx.update(
          'activity_suggestions',
          {
            'status': 'discarded',
            'updated_at': DateTime.now().millisecondsSinceEpoch,
          },
          where: 'id = ?',
          whereArgs: [expected.id],
        );
        await _changed(tx, row['day_id'] as String);
      });

  /// Null when the row is already [done] (a repeated tap). Any other decided
  /// status means it changed underneath the caller, which must not report
  /// success for a write it never made.
  static Future<Map<String, dynamic>?> _check(
    DatabaseExecutor tx,
    ActivitySuggestion expected,
    String done,
  ) async {
    final rows = await tx.query(
      'activity_suggestions',
      where: 'id = ?',
      whereArgs: [expected.id],
    );
    if (rows.isEmpty) {
      throw const ActivityReviewException(
        'This suggestion is no longer available.',
      );
    }
    final row = rows.single;
    if (row['status'] == done) return null;
    if (row['status'] != 'pending') {
      throw const ActivityReviewException(
        'This suggestion is no longer available.',
      );
    }
    if (row['revision'] != expected.revision) {
      throw const ActivityReviewException(
        'This suggestion changed as more data arrived. Review its updated times and try again.',
      );
    }
    return row;
  }

  /// Whether this exact merge is already committed: the session over the same
  /// window exists and every later detection is already folded into it.
  /// [_MergeSaved.otherType] is the same merge saved under a different type: a
  /// retry must not rewrite it, and the caller says why.
  static Future<_MergeSaved> _mergeAlreadySaved(
    DatabaseExecutor tx,
    Map<String, dynamic>? session,
    List<ActivitySuggestion> mergeWith,
    int startTs,
    int endTs,
  ) async {
    if (session == null) return _MergeSaved.no;
    final ids = {for (final m in mergeWith) m.id};
    final saved = await tx.query(
      'sessions',
      columns: ['start_ts', 'end_ts', 'type'],
      where: 'id = ?',
      whereArgs: [session['id']],
    );
    if (saved.isEmpty ||
        saved.single['start_ts'] != startTs ||
        saved.single['end_ts'] != endTs) {
      return _MergeSaved.no;
    }
    final later = await tx.query(
      'activity_suggestions',
      columns: ['status'],
      where: 'id IN (${List.filled(ids.length, '?').join(',')})',
      whereArgs: [...ids],
    );
    if (later.length != ids.length ||
        later.any((r) => r['status'] != 'superseded')) {
      return _MergeSaved.no;
    }
    return saved.single['type'] == session['type']
        ? _MergeSaved.same
        : _MergeSaved.otherType;
  }

  Future<bool> confirm(
    ActivitySuggestion expected, {
    required int startTs,
    required int endTs,
    Map<String, dynamic>? session,
    bool edited = false,
    bool auto = false,
    // A merge: the later detections this confirm joins in, oldest first. Each
    // must still be pending at the revision the user saw, or the window they
    // saved could retire a detection that has since grown past it.
    List<ActivitySuggestion> mergeWith = const [],
  }) => db.transaction((tx) async {
    // Storing a night removes a nap suggestion it covers, maybe while its
    // editor is open. Times the user moved are their own entry, so they are
    // still saved if the checks below allow them. A row gone for any other
    // reason, like an erased day, saves nothing.
    final gone = edited &&
        expected.kind == ActivityKind.nap &&
        (await tx.query('activity_suggestions',
            where: 'id = ?', whereArgs: [expected.id])).isEmpty;
    // With no row left to say so, the nap itself tells a repeated save, also
    // after the night has moved off it.
    if (gone &&
        (await tx.query('sleep_nap',
            where: "start_ts = ? AND end_ts = ? AND source = 'manual'",
            whereArgs: [startTs, endTs])).isNotEmpty) {
      return false;
    }
    final napDay = dayLabelOf(
      DateTime.fromMillisecondsSinceEpoch(expected.startTs * 1000),
    );
    // The night can be the next day's, so it alone does not say the nap's own
    // day is still there: an erased day has no result left.
    final removed = gone &&
        (await tx.query('day_result',
            columns: ['day_id'],
            where: 'day_id = ?',
            whereArgs: [napDay],
            limit: 1)).isNotEmpty &&
        await overlapsMainSleep(tx, expected.startTs, expected.endTs);
    final row = removed
        ? <String, dynamic>{'day_id': napDay}
        : await _check(tx, expected, 'confirmed');
    if (row == null) {
      // A repeated tap on a single confirm is a no-op. A merge may only repeat
      // itself exactly (a retry after the follow-up work failed). Any other
      // merge that finds its first detection already confirmed saved nothing,
      // and the caller's cleanup would still retire the later ones: refuse.
      if (mergeWith.isNotEmpty) {
        switch (await _mergeAlreadySaved(tx, session, mergeWith, startTs, endTs)) {
          case _MergeSaved.same:
            break;
          case _MergeSaved.otherType:
            throw const ActivityReviewException(
              'This workout is already saved with its first type. Change the type from the saved workout.',
              code: ActivityReviewError.mergeSavedOtherType,
            );
          case _MergeSaved.no:
            throw const ActivityReviewException(
              'This suggestion is no longer available.',
            );
        }
      }
      return false;
    }
    if (mergeWith.isNotEmpty) {
      // Each bout against the one before it: the chain must run forward in
      // time, every stop at most kMergeMaxGapSec.
      var prev = expected;
      for (final next in mergeWith) {
        if (await _check(tx, next, 'superseded') == null) {
          throw const ActivityReviewException(
            'This suggestion is no longer available.',
          );
        }
        if (prev.kind != ActivityKind.workout ||
            next.kind != ActivityKind.workout) {
          throw const ActivityReviewException(
            'Only workouts can be merged. Review these one at a time.',
            code: ActivityReviewError.mergeNotWorkouts,
          );
        }
        final gap = next.startTs - prev.endTs;
        if (gap < 0) {
          throw const ActivityReviewException(
            'These workouts now overlap, so they cannot be merged. Review them one at a time.',
            code: ActivityReviewError.mergeOverlapping,
          );
        }
        if (gap > kMergeMaxGapSec) {
          throw const ActivityReviewException(
            'These workouts are now too far apart to merge.',
            code: ActivityReviewError.mergeTooFar,
          );
        }
        prev = next;
      }
      // A window trimmed off the first or last bout entirely would leave that
      // one pending under the workout (the bouts between are inside it).
      if (!mergeWindowKeepsBoth(expected, mergeWith.last, startTs, endTs)) {
        throw const ActivityReviewException(
          'Keep part of the first and last workouts inside these times to merge them.',
          code: ActivityReviewError.mergeWindowMissesOne,
        );
      }
      final ids = [expected.id, for (final m in mergeWith) m.id];
      final otherWorkouts = await tx.query(
        'activity_suggestions',
        columns: ['id'],
        where: "kind = 'workout' AND status = 'pending' "
            'AND id NOT IN (${List.filled(ids.length, '?').join(',')}) '
            'AND start_ts < ? AND end_ts > ?',
        whereArgs: [...ids, endTs, startTs],
        limit: 1,
      );
      if (otherWorkouts.isNotEmpty) {
        throw const ActivityReviewException(
          'That overlaps another pending workout. Trim the times to the workouts you are merging and try again.',
          code: ActivityReviewError.mergeOverlapsPendingWorkout,
        );
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (endTs > now ~/ 1000) {
      throw const ActivityReviewException('The end time is in the future.');
    }
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(startTs * 1000));
    String linked;
    final retiredDays = <String>{};
    if (expected.kind == ActivityKind.workout) {
      final overlap = await _overlappingSessions(tx, startTs, endTs);
      final invalid = validateManualWindow(
        startSec: startTs,
        endSec: endTs,
        nowSec: now ~/ 1000,
        existing: [
          for (final r in overlap)
            SessionSpan(
              r['id'] as String,
              r['start_ts'] as int,
              (r['end_ts'] as int?) ?? now ~/ 1000,
            ),
        ],
      );
      if (invalid != null) throw ManualWindowException(invalid);
      if (await _overlapsSleep(tx, startTs, endTs)) {
        throw const ActivityReviewException(
          'That overlaps sleep already in your history.',
        );
      }
      if (session == null) {
        throw StateError('Workout must be scored before commit');
      }
      linked = session['id'] as String;
      await tx.insert('sessions', session);
      // Every row retired here changes its own day's review state: a merge's
      // later bout or a nap can sit on another day than the first detection
      // (a ride over midnight).
      retiredDays
        ..addAll(await supersede(tx, ActivityKind.workout, startTs, endTs))
        // A pending nap under the saved workout could never be confirmed now
        // (_overlapsSleep counts sessions); retire it as re-detection would.
        ..addAll(await supersede(tx, ActivityKind.nap, startTs, endTs));
    } else {
      if (!manualNapWindowIsValid(startTs, endTs,
          secondSleep: expected.isSecondSleep)) {
        throw ActivityReviewException(
          expected.isSecondSleep
              ? 'A second sleep must last between 5 minutes and 6 hours.'
              : 'A nap must last between 5 minutes and 3 hours.',
        );
      }
      final secondSleep = endTs - startTs > kMaxNapSec;
      if (await _overlapsSleep(tx, startTs, endTs)) {
        throw const ActivityReviewException(
          'That overlaps sleep or a workout already in your history.',
        );
      }
      linked = '$day:$startTs';
      await tx.insert('sleep_nap', {
        'day_id': day,
        'start_ts': startTs,
        'end_ts': endTs,
        'source': edited ? 'manual' : 'confirmed',
        'created_at': now ~/ 1000,
        'payload_json': edited
            // As for a logged nap: the user's own window, no measured split.
            ? (secondSleep
                ? jsonEncode({
                    'start': startTs,
                    'end': endTs,
                    'duration_min': ((endTs - startTs) / 60).round(),
                    'in_bed_min': ((endTs - startTs) / 60).round(),
                    'source': 'manual',
                    'confidence': null,
                    'second_sleep': true,
                  })
                : null)
            : jsonEncode({
                ...expected.details,
                'start': startTs,
                'end': endTs,
                'source': 'confirmed',
                if (secondSleep) 'second_sleep': true,
                // Logged by the opt-in setting, not by a tap (#625).
                if (auto) 'auto_logged': true,
              }),
      });
      await _changed(tx, day);
    }
    await tx.update(
      'activity_suggestions',
      {'status': 'confirmed', 'linked_id': linked, 'updated_at': now},
      where: 'id = ?',
      whereArgs: [expected.id],
    );
    for (final d in {row['day_id'] as String, ...retiredDays}) {
      await _changed(tx, d);
    }
    return true;
  });

  /// The bar for logging a nap without asking (#625). The detector's
  /// confidence is a composite of HR coverage, HR dip, stillness and wear,
  /// in [0.2, 0.85]; it is not a probability and 0.8 is not a validated cut.
  /// ponytail: one fixed bar, the value the issue asked for. Make it a user
  /// choice if people want it looser or stricter.
  static const double napAutoLogMinConfidence = 0.8;

  /// Whether the opt-in setting would log [s] without asking. [sinceSec] is
  /// when the setting was turned on (null = off): a nap that ended before
  /// that is never logged behind the user's back.
  static bool napAutoLoggable(ActivitySuggestion s, int? sinceSec) {
    final c = s.details['confidence'];
    return sinceSec != null &&
        s.kind == ActivityKind.nap &&
        // A clear nap, never hours of sleep: that one is always asked.
        !s.isSecondSleep &&
        s.status == ActivityReviewStatus.pending &&
        c is num &&
        c >= napAutoLogMinConfidence &&
        // Strictly after: the switch is stored in whole seconds, and a nap
        // that ended in that same second ended before it was turned on.
        s.endTs > sinceSec;
  }

  /// Confirms every [napAutoLoggable] pending nap exactly as detected, once
  /// the data edge is [settleSec] past its end, so sleep that resumes after a
  /// short arousal can still be bridged into it first. A nap that cannot be
  /// confirmed (it overlaps saved sleep, or changed underneath) stays pending.
  /// Returns how many were logged.
  ///
  /// [current] is the nap candidates this pass detected. Only a pending row
  /// that overlaps one of them is a candidate: [reconcile] only retires rows
  /// that overlap a re-detection, so a nap a later pass no longer finds stays
  /// pending, and must not be confirmed behind the user's back.
  Future<int> autoLogNaps({
    required int? sinceSec,
    required int dataEdgeSec,
    required int settleSec,
    required List<Map<String, dynamic>> current,
  }) async {
    if (sinceSec == null) return 0;
    final spans = <(int, int)>[
      for (final c in current)
        (
          ((c['start_ts'] ?? c['start']) as num).toInt(),
          ((c['end_ts'] ?? c['end']) as num).toInt(),
        ),
    ];
    if (spans.isEmpty) return 0;
    await migrateLegacy();
    // Imported history is never logged for the user: the same line
    // [mayNotifyNew] draws for prompts.
    final importedThrough =
        (await db.query('activity_review_meta')).single['alert_after_ts']
            as int;
    // Not [pending]: its seven-day floor is for what the review list shows. A
    // band that syncs after a longer gap still has naps to log.
    final rows = await db.query(
      'activity_suggestions',
      where: "status = 'pending' AND kind = 'nap' AND end_ts > ?",
      whereArgs: [math.max(sinceSec, importedThrough)],
      orderBy: 'start_ts ASC, id ASC',
    );
    var logged = 0;
    for (final s in rows.map(ActivitySuggestion.fromRow)) {
      if (!napAutoLoggable(s, sinceSec) || s.endTs + settleSec > dataEdgeSec) {
        continue;
      }
      if (!spans.any((c) => s.startTs < c.$2 && s.endTs > c.$1)) continue;
      try {
        if (await confirm(s, startTs: s.startTs, endTs: s.endTs, auto: true)) {
          logged++;
        }
      } on ActivityReviewException {
        // Left for the user to review.
      }
    }
    return logged;
  }

  static Future<void> _changed(DatabaseExecutor tx, String day) async {
    await _ensureMeta(tx);
    await tx.rawUpdate(
      'UPDATE activity_review_meta SET revision = revision + 1',
    );
    final rev = (await tx.query('activity_review_meta')).single['revision'];
    await tx.insert('activity_review_days', {
      'day_id': day,
      'revision': rev,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> markDayChanged(DatabaseExecutor tx, String day) =>
      _changed(tx, day);

  /// Capture only previously LOGGED pre-upgrade naps, never newly detected old
  /// history. Called before replacing a day's result, outside the migration.
  static Future<void> preserveLegacyNaps(
    DatabaseExecutor tx,
    String day,
    Map<String, dynamic> bundle,
  ) async {
    await _ensureMeta(tx);
    final cutoff =
        (await tx.query('activity_review_meta')).single['activated_at'] as int;
    final naps = (bundle['naps'] as Map?)?['value'];
    if (naps is! List) return;
    for (final n in naps.whereType<Map>()) {
      final s = (n['start'] as num?)?.toInt(), e = (n['end'] as num?)?.toInt();
      if (s == null ||
          e == null ||
          s >= cutoff ||
          e <= s ||
          n['source'] == 'manual' ||
          n['source'] == 'confirmed') {
        continue;
      }
      if ((await tx.query(
        'sleep_nap',
        where: 'start_ts < ? AND end_ts > ?',
        whereArgs: [e, s],
      )).isNotEmpty) {
        continue;
      }
      await tx.insert('sleep_nap', {
        'day_id': day,
        'start_ts': s,
        'end_ts': e,
        'source': 'legacy',
        'created_at': cutoff,
        'payload_json': jsonEncode({...n, 'source': 'legacy'}),
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
  }

  static Future<List<NapEdit>> napEdits(
    DatabaseExecutor tx,
    String day,
  ) async => [
    for (final row in await tx.query(
      'sleep_nap',
      where: 'day_id = ?',
      whereArgs: [day],
    ))
      NapEdit(
        kind: row['source'] == 'rejected'
            ? NapEditKind.rejected
            : NapEditKind.added,
        startSec: row['start_ts'] as int,
        endSec: row['end_ts'] as int,
        snapshot: snapshotOf(row['payload_json']),
      ),
  ];

  /// The stored nap snapshot, or null for an absent or unreadable one. A restored
  /// row can carry JSON that will not parse; the nap keeps its window and the
  /// review batch it sits in still completes.
  static Map<String, dynamic>? snapshotOf(Object? payload) {
    if (payload is! String) return null;
    try {
      final m = jsonDecode(payload);
      return m is Map ? Map<String, dynamic>.from(m) : null;
    } catch (_) {
      return null;
    }
  }
}
