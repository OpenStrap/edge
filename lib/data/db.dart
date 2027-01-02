// Local raw-first storage (SQLite via sqflite).
//
// Durable storage layers:
//   decoded_onehz — canonical per-second decoded substrate, keyed
//                   (device_id, ts_ms) since v47 (ts_ms = rec_ts * 1000).
//   decoded_rr    — sparse RR beats for that substrate, keyed
//                   (device_id, ts_ms, beat_index).
//   samples       — legacy header cache kept only for backward-compat fallback.
//
// `counter` (u32 @[3:7]) is still kept as the strap's record id, but analytics
// read from canonical decoded tables keyed by physiological time so replayed or
// duplicated historical seconds cannot bloat compute.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha1;
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../compute/inputs/canonical.dart' show kWorkoutArmedSensors;
import '../compute/substrate.dart' show beatTimesMs;
// The ONE thing this layer takes from compute/: the running build's algo
// version, which every day_result read applies as a CEILING (see [dayResult]).
// `show` keeps the rest of the engine out of this namespace.
import '../coach/coach_db.dart' show CoachDb;
import '../compute/derivation_engine.dart'
    show
        kAlgoVersion,
        runCancellableIsolate,
        kOvernightGiveUpSec,
        kPinWakeToleranceSec,
        pinnableNight,
        overnightSettled,
        recoveryStateOf,
        RecoveryStateWire;
import '../compute/sleep_profile_policy.dart' show SleepProfilePolicy;
import '../ble/adapters/_registry.dart' show kAdapterSignals;
import '../ble/adapters/adapter.dart' show NeutralSample;
import '../ble/adapters/signals.dart' show InputSignal;
import '../import/import_container.dart';
import 'coverage_resolver.dart' show CoverageInterval;
import 'day_label.dart';
import 'storage_operation.dart';
import 'json_fallback.dart';
import 'activity_store.dart';
import 'attach_copy.dart';
import 'backup_extras.dart';
import '../models/activity_suggestion.dart';
import '../compute/accepted_naps.dart';
import '../compute/nap_edits.dart' show NapEdit, NapEditKind;
import '../compute/inputs/garmin_inputs.dart' show kHrCadenceSec;
import '../compute/inputs/raw_inputs.dart' show kRawFamilies;
import '../compute/manual_session.dart' show sampleSpansSec;
import '../compute/vendor_sleep.dart' show VendorEpoch, VendorNight;
import 'journal_fields.dart';
import 'live_coverage_policy.dart';
import '../compute/step_calibration_fit.dart';
import 'step_calibration.dart';
import '../sync/reset_gate.dart';
import '../sync/sync_policy.dart' show maxDataEdgeSec;
import 'hyrox_store.dart';
import 'triathlon_store.dart';
import 'med_store.dart';
import 'models.dart';
import 'nutrition_store.dart';
import 'observation.dart';
import 'series_codec.dart';
import 'substrate_archive.dart';
import 'year_wrap_rows.dart';

part 'db_input_revisions.dart';
part 'db_session_ceiling_revisions.dart';

/// The outcome of a database rebuild: why the old file would not open, where it
/// was parked, and how many rows came back per table.
typedef DbRebuild = ({
  String cause,
  String quarantinePath,
  Map<String, int> salvaged,
});

typedef SessionHrReads = ({
  Map<String, Map<String, num>> stats,
  Map<String, List<int>> samples,
  // Parallel to [samples]: the seconds each sample stands for, by its source
  // (a wearable's minute HR vs a 1 Hz strap). Absent for a session whose
  // samples are all 1 Hz.
  Map<String, List<int>> caps,
});

// ── SUBSTRATE ADMISSION — the one predicate that decides what may become a
//    number ───────────────────────────────────────────────────────────────────
//
// THE THREE PROVENANCE COLUMNS ON `decoded_onehz` / `decoded_rr`, AND THE RULE
// THAT THEY DO NOT OVERLAP:
//
//   device_id      WHICH UNIT.       '' is the primary band, permanently
//                                    (see [_createDecodedStore]); a real id
//                                    belongs to a secondary.
//   device_family  THE CALIBRATION KEY. Which sensor's constants a metric must
//                                    look itself up under. NULL = unknown, and
//                                    unknown is its own case, never gen4.
//   source         THE ADMISSION FLAG. NULL = the primary band. Non-NULL names
//                                    the adapter that wrote the row.
//
// None of the three is a stand-in for another. `source` in particular is NOT a
// provenance id you may read to find out what a row came from — `device_id` and
// `device_family` are — it exists so this file can answer ONE question in SQL:
// may this row become a number?
//
// Why an adapter's rows are stored but not derived by default: correctness of a
// community decoder cannot be enforced by review, and a decoder with a 2x scale
// error reads a resting 50 bpm as 100 and passes every generic physiological
// bound. So an unverified adapter's seconds bank, sync, back up and show up in
// diagnostics — and produce no metric at all until the owner has held that
// hardware in his own hands (ASSUMPTIONS R6/E5/E6). Silent, on purpose: the
// alternative is a plausible wrong number, which is the one failure this
// project treats as worse than an absent one.
//
// NOTE THE DIFFERENCE FROM MULTIBAND_PLAN §3.3, which said a verified adapter
// would write `source IS NULL` and so need no read-side change. It is written
// the other way round here — every non-band writer stamps its id, always, and
// ADMISSION IS A READ-SIDE DECISION — for two reasons that only show up later:
// verification is then REVOCABLE (a decoder bug found in v3 of an adapter is
// one edit to [kDerivableSources], not a data migration over rows that can no
// longer be told apart), and `source` keeps meaning something after a strap is
// verified, which is what lets [kPrimaryBandSourceSql] below still exist.

/// Non-NULL `source` values admitted to derivation: adapters the OWNER has
/// personally held and cross-confirmed (ASSUMPTIONS R6).
///
/// EMPTY TODAY, AND CORRECTLY SO. The only owner-confirmed band is the WHOOP 4,
/// which is the primary band and therefore writes `source IS NULL` — so the set
/// of *non-NULL* sources that may be derived from is genuinely empty, and
/// [derivableSourceSql] renders byte-identical SQL to the bare predicate it
/// replaced. It becomes non-empty the first time a strap earns it.
///
/// NOT the same set as `kOwnerConfirmedBandIds` in `ui2/profile/devices.dart`,
/// and deliberately not shared with it: that one holds BAND FAMILY ids
/// (`device_family`) and decides whether a badge says EXPERIMENTAL; this one
/// holds SOURCE values and decides whether a row may become a number. They
/// answer different questions off different columns and will diverge the moment
/// a family is decoded but its adapter is not yet trusted. Both are `ponytail:`
/// placeholders for the CODEOWNERS-gated `_verified.dart` (ASSUMPTIONS E5) —
/// when that lands it owns the owner-confirmation fact and BOTH of these read
/// from it. It must never become a CI rule, which hands the key to the PR
/// author.
const Set<String> kDerivableSources = <String>{};

/// SQL fragment for every read whose rows may become a NUMBER — a metric, a
/// baseline, a session aggregate, a day that gets derived.
///
/// [col] is the column expression, so a joined query passes `'d.source'`.
///
/// Interpolates [kDerivableSources] directly rather than binding parameters:
/// these are compile-time `const` identifiers from this repo's own source, and
/// the callers are `rawQuery` strings assembled at every call site. The
/// admission test pins the ids to `[a-z0-9_]` so this cannot become an
/// injection seam by accident.
String derivableSourceSql([String col = 'source']) => kDerivableSources.isEmpty
    ? '$col IS NULL'
    : '($col IS NULL OR $col IN '
          "(${kDerivableSources.map((s) => "'$s'").join(', ')}))";

/// The rows a read INSIDE one session window keeps, out of [rows]: every row
/// of the window (`source`, `rec_ts`, `hr`), in any order. With no flagged-on
/// workout sensor ([LocalDb.sessionSensorSources]) in the window, the
/// [derivableSourceSql] rows, or (no band row either) the active wearable's
/// ([LocalDb.sessionWearableSource]). With one, the session override as the derive
/// lays it over a wearable's day (`withStrapSessions`): the sensor that
/// recorded most of the window (one, never two blended) from its first worn
/// row to its last, and outside that span the active wearable's rows
/// ([LocalDb.sessionWearableSource]), so a strap put on late leaves the
/// minutes before it to the wrist, on the workout card as in the day.
///
/// Never over the primary band: a window the band has rows in stays the
/// band's, as the day's strain, zones and recovery are, so a band's workout
/// and its day agree. The check is per window, not per day: on a band day, a
/// window the band has NO rows in (taken off to charge mid-workout) is the
/// strap's, while the day's strain and zones still read the band substrate,
/// which leaves that gap empty.
///
/// ponytail: on that gap the workout screen and the day disagree; give the
/// band day the strap's window too (or drop the override there) once the
/// owner decides whether a strap may fill a band gap.
List<T> sessionWindowRows<T extends Map<String, Object?>>(List<T> rows) =>
    _sessionWindowRowsFor(rows, sensors: LocalDb.sessionSensorSources,
        wearable: LocalDb.sessionWearableSource,
        wearableId: LocalDb.sessionWearableDeviceId);

// Workers receive the flags explicitly; isolate-local statics start empty.
List<T> _sessionWindowRowsFor<T extends Map<String, Object?>>(
    List<T> rows,
    {required Set<String> sensors,
    required String? wearable,
    String? wearableId}) {
  bool derivable(Object? s) => s == null || kDerivableSources.contains(s);
  // The ACTIVE wearable's rows, by device: a forgotten device of the same
  // adapter keeps its rows (`deleteDevice` leaves measurements), and its
  // family alone would blend them in. A read that carries no device id
  // (older callers) matches on the family as before.
  bool isWearable(T r) =>
      wearable != null &&
      r['source'] == wearable &&
      (wearableId == null ||
          r['device_id'] == null ||
          r['device_id'] == wearableId);
  List<T> plain() => [
        for (final r in rows)
          if (derivable(r['source'])) r,
      ];
  bool worn(T r) => ((r['hr'] as num?) ?? 0) > 0;
  final n = <Object?, int>{};
  for (final r in rows) {
    final s = r['source'];
    if (s == null) return plain();
    if (sensors.contains(s) && worn(r)) {
      n[s] = (n[s] ?? 0) + 1;
    }
  }
  // No band row and no workout sensor in the window: the active wearable's
  // own rows score it, as they score the day it sits in (the wearable's
  // substrate). Before this a wearable-only session read nothing at all.
  if (n.isEmpty) {
    return [
      for (final r in rows)
        if (derivable(r['source']) || isWearable(r)) r,
    ];
  }
  final owner = n.entries
      .reduce((a, b) => b.value > a.value ||
              (b.value == a.value && '${b.key}'.compareTo('${a.key}') < 0)
          ? b
          : a)
      .key;
  int? lo, hi;
  for (final r in rows) {
    if (r['source'] != owner || !worn(r)) continue;
    final t = (r['rec_ts'] as num).toInt();
    if (lo == null || t < lo) lo = t;
    if (hi == null || t > hi) hi = t;
  }
  return [
    for (final r in rows)
      if (r['source'] == owner ||
          ((derivable(r['source']) || isWearable(r)) &&
              ((r['rec_ts'] as num) < lo! || (r['rec_ts'] as num) > hi!)))
        r,
  ];
}

/// SQL fragment for the reads that mean THE PRIMARY BAND SPECIFICALLY, not
/// "admitted to derive" — they look identical today and they are not the same
/// question, which is the whole reason both have names.
///
/// Three sites, one meaning each: where the band's own data starts and ends,
/// how far the band has synced, and what we are willing to write into the
/// operating system's health store under our name. A verified chest strap must
/// widen [derivableSourceSql] and must NOT widen this one.
const String kPrimaryBandSourceSql = 'source IS NULL';

/// The keyset cursor's start when a restore pages a backup table by rowid.
/// Below every rowid, not 0: a table keyed on its own INTEGER column has that
/// column as its rowid, so a row can sit at 0 or below (alarm_schedule's
/// Monday is weekday 0, and a legacy table can hold a zero counter), and a
/// cursor that starts at `rowid > 0` never reads it.
const int _kBeforeEveryRowid = -0x8000000000000000;

class LocalDb {
  static Database? _db;
  static String dbName = 'openstrap.db';

  /// Workout sensors (adapter ids) whose rule-R6 flag is on, admitted inside
  /// a session window only ([sessionWindowRows]). Loaded from the flags by
  /// `refreshSessionSensorSources` (compute/inputs/canonical.dart); empty
  /// until one is turned on, which leaves every read as it was.
  static Set<String> sessionSensorSources = const {};

  /// The active wearable's adapter id (flag on), loaded with
  /// [sessionSensorSources]: its rows fill a session window around the
  /// strap's span ([sessionWindowRows]). Null with none.
  static String? sessionWearableSource;

  /// The active wearable's DEVICE id beside its adapter
  /// ([sessionWearableSource]): a session reads that device's rows only.
  static String? sessionWearableDeviceId;

  static Future<Database> get instance async {
    final db = _db;
    // `_db != null` is NOT enough: Android can close the underlying
    // SQLiteDatabase on background teardown without our close() ever nulling
    // `_db`. A plain `_db ??=` then keeps handing back that dead handle, and
    // every write throws `DatabaseException(attempt to re-open an already-closed
    // object)` — a sustained crash burst (seen in the wild on background event
    // ingest). Reopen whenever the cached handle isn't actually open.
    if (db != null && db.isOpen) return db;
    return _writerOpening ??= _openWriter();
  }

  static Future<Database>? _writerOpening;

  static Future<Database> _openWriter() async {
    try {
      // A reader must never retain a handle to a closed/replaced writer's file.
      await _retireReader(drainAll: false);
      return _db = await _openOrRebuild();
    } finally {
      _writerOpening = null;
    }
  }

  /// Set when [_openOrRebuild] had to quarantine an unopenable database and
  /// rebuild. Null on every normal launch. AppState reads it so the user is
  /// TOLD what happened and what survived — a rebuild that happens silently is
  /// indistinguishable from data vanishing.
  static DbRebuild? lastRebuild;

  /// What a rebuild tries to save, in the order it tries — most irreplaceable
  /// first, so a salvage that gets cut short (a genuinely corrupt file gives up
  /// partway) has already banked the rows nothing can regenerate.
  ///
  /// Everything in the first block was typed by a human. Nothing re-measures
  /// it, nothing re-derives it, and it is not in the band's flash. The second
  /// block is measured-once data whose raw substrate is pruned at
  /// `rawRetentionDays`, so it is equally unrecoverable in practice. The third
  /// is the 1 Hz substrate: re-syncable in principle, but the band trims its
  /// flash as we ACK, so in practice this is the only copy of those days too.
  static const _salvageTables = [
    // Secondary devices first: tiny, and every device-keyed row below needs
    // its device to still have a name if the salvage stops partway. The
    // primary row is skipped by the merge, as on a restore.
    'device',
    // Hand-entered. The only copy that exists anywhere.
    'journal',
    'journal_metric',
    'journal_field_def',
    'lab_result',
    'lab_marker_def',
    'strength_set',
    'exercise_def',
    'food_entry',
    'food_def',
    'med_def',
    'med_dose',
    'cycle_log',
    'cycle_symptom',
    'stress_note',
    'sleep_override',
    'sleep_nap',
    // The alarm schedule the user chose; a rebuild re-arms it like a restore.
    'alarm_schedule',
    'alarms',
    // A ring's own hypnogram. Nothing here can re-derive it.
    'vendor_sleep_epoch',
    'workout_suggestions',
    'breathing_session',
    // Vendor, typed-in and imported scalars: a `reports` band trims its own
    // history and the source app may be gone.
    'observation',
    // Owners before their routes: `workout_route` is keyed by a session id
    // or an imported workout's uuid. Saved activities also merge before
    // their ledger so local decisions can guard incoming records before an
    // imported confirmation becomes local too.
    'sessions',
    'session_sensor',
    'activity_suggestions',
    'activity_review_meta',
    'activity_review_days',
    'imported_workout',
    'workout_route',
    'workout_split',
    // A HYROX race is hand-marked at the band: the round boundaries exist
    // nowhere else, and the plan was typed by the athlete.
    'hyrox_session',
    'hyrox_segment',
    // A triathlon is hand-marked at the band: the boundaries exist nowhere
    // else, and the plan (incl. indoor/outdoor) was typed by the athlete.
    'triathlon_session',
    'triathlon_segment',
    // The only copy of what a paired sensor measured during a session.
    'external_hr',
    'imported_measurement',
    // User-initiated ECG readings and the band's raw ECG records recovered
    // through history — the band trims its flash on ACK, so these too are
    // the only copy. Parent before child.
    'ecg_reading',
    'ecg_reading_packet',
    'ecg_raw_packet',
    // Derived once, from raw that no longer exists.
    'day_result',
    'metric_series',
    'metric_series_version',
    'metric_method',
    'baselines',
    'step_calibration',
    'step_calibration_day',
    'live_step_calibration',
    'live_step_calibration_run',
    'raw_archive',
    'device_coverage',
    // Step windows. Every day's steps are read from here, and the band's live
    // pedometer windows exist nowhere else.
    'live_coverage',
    'signal_priority',
    'sync_cursor',
    // The retention window. Big, and last for that reason.
    'decoded_onehz',
    'decoded_rr',
    'samples',
    'events',
    'band_events',
    'band_battery',
    // Pruned decoded substrate: the only copy of every day older than the
    // retention window — and the biggest table, merged bucket by bucket, so
    // dead last: nothing above waits on it.
    'substrate_archive',
  ];

  /// [_open], plus the one recovery that exists for a database that will not
  /// open at all.
  ///
  /// `onUpgrade` runs inside ONE exclusive transaction, so a step that throws
  /// rolls the whole ladder back, the on-disk `user_version` never advances,
  /// and the SAME step throws on the next launch, and the next. Every guard in
  /// the ladder above was added reactively, after a build shipped that bricked
  /// somebody — so the ladder will trip again. What was missing was what
  /// happens next: the app sat on the loading screen forever and reinstalling
  /// was the only way out, which takes the hand-typed entries with it.
  ///
  /// So: never delete, never wipe. Move the unopenable file aside, create a
  /// fresh one at the current schema, and merge back everything the old file
  /// will still hand over — [_salvageTables] order, each table guarded on its
  /// own, so one unreadable table costs that table and nothing else. The
  /// quarantined file STAYS on disk: if the salvage got less than everything,
  /// the rest is still in there and can be handed to a human.
  static Future<Database> _openOrRebuild() async {
    try {
      return await _open();
    } catch (e) {
      // A lock held by another isolate, a full disk or an IO hiccup says
      // nothing about the file. Quarantining on one renames the database out
      // from under whoever still has it open, and on low disk the salvage
      // fails too. Let the caller retry; the file is fine.
      if (isTransientOpenError(e)) rethrow;
      final dir = await getDatabasesPath();
      final path = p.join(dir, dbName);
      // A UNIQUE quarantine name every time. A fixed one would let a SECOND
      // rebuild overwrite the first rebuild's file — the one holding whatever
      // the tolerant salvage could not read — which is the one outcome this
      // whole path exists to prevent. Disk is the cheaper thing to spend here.
      final quarantine = p.join(
        dir,
        '$dbName.unopenable-${DateTime.now().millisecondsSinceEpoch}',
      );
      // The -wal/-shm siblings belong to the file being moved. Leaving them
      // beside a FRESH database of the same name hands that database someone
      // else's journal, which is how a recovery corrupts the thing it just
      // created. All three move together or none of them do — a rebuild that
      // cannot quarantine cleanly must fail loudly rather than half-destroy.
      final moved = <String>[];
      for (final suffix in const ['', '-wal', '-shm']) {
        final f = File('$path$suffix');
        if (!f.existsSync()) continue;
        await f.rename('$quarantine$suffix');
        moved.add(suffix);
      }
      final Database fresh;
      try {
        fresh = await _open();
      } catch (_) {
        // A FRESH database at the current schema will not open either, so this
        // is not something a rebuild fixes. Put the user's file back exactly
        // where it was — leaving them with the quarantine and no database is
        // strictly worse than leaving them where they started.
        for (final suffix in moved) {
          await File('$quarantine$suffix').rename('$path$suffix');
        }
        rethrow;
      }
      // Published BEFORE the salvage so `_mergeFromDbFile`'s own `instance`
      // resolves to the new file instead of re-entering this method.
      _db = fresh;
      var salvaged = const <String, int>{};
      try {
        // `_`-prefixed keys (`_days`, `_substrate_archive_skipped`) are the
        // importer's bookkeeping, not tables. The rebuild card prints this map
        // verbatim, so it read "Recovered: … _days 312 …" as though a table by
        // that name had survived — or "Empty: _days" as though one had been
        // lost. Drop them here; the card is the one surface whose whole job is
        // telling the truth about a data-loss event.
        salvaged = Map.of(
          await _mergeFromDbFileImpl(
            quarantine,
            only: _salvageTables,
            tolerant: true,
          ),
        )..removeWhere((k, _) => k.startsWith('_'));
      } catch (_) {
        // The quarantined file gave us nothing. The app still opens, and the
        // file is still there — that is the whole point of not deleting it.
      }
      lastRebuild = (
        cause: '$e',
        quarantinePath: quarantine,
        salvaged: salvaged,
      );
      return fresh;
    }
  }

  /// True for an open failure that is about the moment (lock, busy, full
  /// disk, IO, can't open the file right now), not about the file's contents.
  /// Those must never trigger the quarantine-and-rebuild in [_openOrRebuild].
  @visibleForTesting
  static bool isTransientOpenError(Object e) {
    if (e is FileSystemException) return true;
    return _transientOpenError.hasMatch('$e'.toLowerCase());
  }

  static final _transientOpenError = RegExp(
    r'database is locked|database table is locked|sqlite_busy|sqlite_locked'
    r'|disk is full|sqlite_full|disk i/o error|sqlite_ioerr'
    // sqflite replaces the can't-open text with its own `open_failed <path>`.
    r'|unable to open database file|sqlite_cantopen|open_failed',
  );

  static Future<void> close() => _withReaderInvalidated(() async {
    // A cold open may have started before close, even without a screen lease.
    try {
      await _writerOpening;
    } catch (_) {
      // The opener's caller owns the error. Still close any live handle below.
    }
    final db = _db;
    if (db != null) {
      await db.close();
      if (identical(_db, db)) _db = null;
    }
  });

  static Database? _reader;
  static Database? _readerWriter;
  static Future<Database?>? _readerOpening;
  static Database? _readerFailedFor;
  static bool _foreground = false;
  static int _readerEpoch = 0;
  static Future<void>? _screenBarrier;
  static Future<void>? _readerClosing;
  static final _readLeases = <Completer<void>>{};
  static final _readerLeases = <Completer<void>>{};

  /// Bare acquisition for diagnostics. Screen queries use [withReadExecutor]
  /// so teardown can wait across all awaits in a read.
  static Future<Database> readExecutor() async {
    while (_screenBarrier != null) {
      await _screenBarrier;
    }
    return _acquireReadExecutor();
  }

  static Future<Database> _acquireReadExecutor() async {
    final writer = await (_writerOpening ?? instance);
    // Includes migrations, repair and any rebuild salvage. Existing leases may
    // fall back to this writer while a store change waits for them to finish.
    if (!_foreground || _screenBarrier != null) return writer;
    final current = _reader;
    if (current != null && current.isOpen && identical(_readerWriter, writer)) {
      return current;
    }
    if (identical(_readerFailedFor, writer)) return writer;
    final epoch = _readerEpoch;
    final opening = _readerOpening ??= _openReader(writer, epoch);
    final opened = await opening;
    if (identical(_readerOpening, opening)) _readerOpening = null;
    return _foreground && epoch == _readerEpoch &&
            identical(_db, writer) && identical(opened, _reader)
        ? opened ?? writer
        : writer;
  }

  static Future<Database?> _openReader(Database writer, int epoch) async {
    Database? candidate;
    try {
      candidate = await (debugReaderOpener?.call(writer.path) ??
          openDatabase(writer.path, singleInstance: false));
      await candidate.execute('PRAGMA query_only=ON');
      // Read, never change, journal mode. A rollback-journal connection cannot
      // provide the concurrent committed reads this connection exists for.
      final mode = await candidate.rawQuery('PRAGMA journal_mode');
      if (mode.isEmpty || '${mode.first.values.first}'.toLowerCase() != 'wal') {
        throw StateError('reader requires WAL');
      }
      if (!_foreground || epoch != _readerEpoch ||
          !identical(_db, writer) || !writer.isOpen) {
        await candidate.close();
        return null;
      }
      _reader = candidate;
      _readerWriter = writer;
      return candidate;
    } catch (_) {
      if (candidate != null) {
        try { await candidate.close(); } catch (_) {}
      }
      if (epoch == _readerEpoch && identical(_db, writer)) {
        _readerFailedFor = writer;
      }
      return null;
    }
  }

  static Future<T> withReadExecutor<T>(
    Future<T> Function(DatabaseExecutor db) read,
  ) async {
    while (_screenBarrier != null) {
      await _screenBarrier;
    }
    // Register BEFORE acquisition: close also drains a read awaiting its opener
    // and keeps the writer alive if that opener must fall back after invalidation.
    final lease = Completer<void>();
    _readLeases.add(lease);
    try {
      var db = await _acquireReadExecutor();
      if (!db.isOpen || (!identical(db, _db) && !identical(db, _reader))) {
        db = await instance;
      }
      if (identical(db, _reader)) _readerLeases.add(lease);
      return await read(db);
    } finally {
      _readerLeases.remove(lease);
      _readLeases.remove(lease);
      lease.complete();
    }
  }

  static Future<void> setForeground(bool foreground) {
    _foreground = foreground;
    return foreground ? Future<void>.value() : _retireReader();
  }

  static Future<void> _retireReader({bool drainAll = true}) {
    _readerEpoch++;
    _readerFailedFor = null;
    final reader = _reader;
    final opening = _readerOpening;
    final previousClose = _readerClosing;
    _reader = null;
    _readerWriter = null;
    final readerLeases = _readerLeases.toList();
    final allLeases = drainAll ? _readLeases.toList() : readerLeases;
    // Track handle retirement separately from acquisition leases: a cold
    // writer open can itself be awaited by a lease that close is draining.
    final closing = () async {
      await previousClose;
      await Future.wait(readerLeases.map((lease) => lease.future));
      await opening;
      if (identical(_readerOpening, opening)) _readerOpening = null;
      // Read-only handle: Android may already have closed it natively. A failed
      // close must not block a store change or surface from setForeground.
      if (reader != null) {
        try { await reader.close(); } catch (_) {}
      }
    }();
    _readerClosing = closing;
    return () async {
      try {
        await Future.wait([
          closing,
          ...allLeases.map((lease) => lease.future),
        ]);
      } finally {
        if (identical(_readerClosing, closing)) _readerClosing = null;
      }
    }();
  }

  /// Block new screen leases while a reset/merge/close changes the store.
  /// Existing acquisitions finish on the writer if their reader open goes stale.
  static Future<T> _withReaderInvalidated<T>(Future<T> Function() action) async {
    final previous = _screenBarrier;
    final done = Completer<void>();
    _screenBarrier = done.future;
    try {
      if (previous != null) await previous;
      await _retireReader();
      return await action();
    } finally {
      if (identical(_screenBarrier, done.future)) _screenBarrier = null;
      done.complete();
    }
  }

  /// Replaces only the second connection's open, never the writer's open.
  @visibleForTesting
  static Future<Database> Function(String path)? debugReaderOpener;

  /// Runs a write against a guaranteed-open handle, reopening ONCE if the
  /// cached handle was closed under us mid-write.
  ///
  /// `instance` validates `isOpen` at acquisition, but Android can tear the
  /// SQLiteDatabase down in the window between acquiring the handle and the
  /// write actually executing (a TOCTOU race — worst on background ingest that
  /// awaits non-DB work, e.g. event parsing, between acquiring `db` and using
  /// it). That surfaced as a sustained `DatabaseException(attempt to re-open an
  /// already-closed object)` burst on the `events` insert (Crashlytics 0.9.13,
  /// processState=BACKGROUND). On that exception we drop the dead handle so the
  /// retry reopens. For best-effort ingest ([bestEffort]) a still-closed DB
  /// after the retry is swallowed — the band re-sends these rows and crashing
  /// the app over a non-durable event write is never the right trade. The
  /// durable sync-commit path leaves it false so a genuine failure still throws
  /// and the HISTORY_END ACK is withheld (safe-trim invariant).
  static Future<T?> _guardedWrite<T>(
    Future<T> Function(Database db) op, {
    bool bestEffort = false,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      Database? handle;
      try {
        handle = await instance;
        return await op(handle);
      } on DatabaseException catch (e) {
        final closed =
            e.toString().contains('closed') || !(handle?.isOpen ?? false);
        if (closed && attempt == 0) {
          // Drop only the dead handle we actually used. A concurrent caller may
          // have already reopened `_db` to a fresh handle between our failure
          // and here — keep that one so `instance` reuses it on the retry
          // instead of forcing a redundant reopen.
          if (identical(_db, handle)) _db = null;
          continue;
        }
        if (bestEffort && closed) return null;
        rethrow;
      }
    }
    return null;
  }

  /// The live schema version — the ONE place it is declared. Every
  /// `openDatabase` this class performs (the app DB and the day-export DB) must
  /// pass it: sqflite throws `ArgumentError('onCreate must be null if no
  /// version is specified')` BEFORE opening anything when `onCreate` is given
  /// without `version` (sqflite_common database_mixin.dart).
  static const int schemaVersion = 69;

  /// In-memory cache identity, advanced after open, wipe or committed import.
  /// It is local to this isolate; no cache survives a process restart.
  static int _storeGeneration = 0;
  static int get storeGeneration => _storeGeneration;

  static void _markStoreReplaced() => _storeGeneration++;

  /// Revisions over every absolute 15-minute bucket intersecting the local
  /// calendar day. Legacy/missing buckets read zero without a raw-row backfill.
  /// RR-only days participate, and all devices share these conservative buckets.
  static Future<({int revisionSum, int revisionMax, int generation})>
      inputDayFingerprint(String dayId) async {
    final (lo, hi) = _localDayWindow(dayId);
    final db = await instance;
    final generation = storeGeneration;
    final rows = await db.rawQuery(
      'SELECT COALESCE(SUM(rev), 0) AS revision_sum, '
      'COALESCE(MAX(rev), 0) AS revision_max FROM input_rev '
      'WHERE bucket >= ? AND bucket <= ?',
      [lo ~/ 900, (hi - 1) ~/ 900],
    );
    return (
      revisionSum: (rows.single['revision_sum'] as num).toInt(),
      revisionMax: (rows.single['revision_max'] as num).toInt(),
      generation: generation,
    );
  }

  /// Session identity/window writes invalidate ceiling reuse, including an
  /// identical REPLACE or UPDATE. Derived score writes do not affect it.
  static Future<int> sessionCeilingRevision() async {
    final rows = await (await instance).query('session_ceiling_rev');
    return rows.isEmpty ? 0 : (rows.single['rev'] as num).toInt();
  }

  @visibleForTesting
  static Future<void> repairOpenSchemaForTest(Database db) =>
      _repairOpenSchema(db);

  /// SQLite caps host parameters per statement (`SQLITE_MAX_VARIABLE_NUMBER` —
  /// only 999 on the builds shipped with older Android/iOS). Any `IN (?, ?, …)`
  /// built from row data MUST be chunked below this; a single day of
  /// `decoded_onehz` is 86 400 counters. Same reason `commitSyncBatch` chunks.
  static const int _maxSqlVars = 500;

  /// HYROX day-window predicate, shared by day export and day delete so the
  /// two paths cannot drift apart. A race belongs to a day when it STARTS that
  /// day, or when one of its segments STARTS that day or OVERLAPS it. The
  /// segment-start branch matters for a finalized DNF whose open cut segment
  /// starts on the later day: its session start and closed-segment ends are
  /// all on the earlier day, so without it the race would survive a privacy
  /// delete of the later day. An open segment of a LIVE session only overlaps
  /// the window while the session was written at or after the window start
  /// (updated_at is epoch MILLISECONDS, window bounds are seconds); a
  /// FINALIZED race (incl. an abandoned DNF) keeps the end-time bound
  /// COALESCE(session.end_ts, session.start_ts) for the open branch.
  /// Args: [startSec, endSec, endSec, startSec, startSec, startSec, startSec].
  static const String _hyroxInWindowSql = '(SELECT id FROM hyrox_session '
      'WHERE start_ts >= ? AND start_ts < ? '
      'UNION SELECT session_id FROM hyrox_segment '
      'WHERE start_ts IS NOT NULL AND start_ts < ? '
      'AND ( start_ts >= ? '
      '   OR (end_ts IS NOT NULL AND end_ts > ?) '
      '   OR (end_ts IS NULL '
      '   AND EXISTS (SELECT 1 FROM hyrox_session s '
      '        WHERE s.id = hyrox_segment.session_id '
      '        AND ( (s.status = \'finalized\' '
      '               AND COALESCE(s.end_ts, s.start_ts, 0) > ?) '
      '             OR (s.status <> \'finalized\' '
      '               AND s.updated_at >= ? * 1000))))) )';

  /// The same window rule for a triathlon, args as [_hyroxInWindowSql]. Its
  /// own copy used to accept ANY open segment of a non-finalized race, so an
  /// abandoned race with an open segment matched every later day: deleting
  /// one November day took a March race with it.
  static final String _triathlonInWindowSql =
      _hyroxInWindowSql.replaceAll('hyrox_', 'triathlon_');

  /// A vendor night belongs to the day its last epoch ends in, the same
  /// "the sleep that ended that morning" rule the day model uses. Whole
  /// nights only. The key is concatenated, not a row value, so it runs on
  /// old platform SQLite too.
  /// Args: [endSec, endSec, startSec, endSec].
  static const String _vendorNightInWindowSql =
      "night_onset_ts < ? AND device_id || '|' || night_onset_ts IN "
      "(SELECT device_id || '|' || night_onset_ts FROM vendor_sleep_epoch "
      'WHERE night_onset_ts < ? GROUP BY device_id, night_onset_ts '
      'HAVING MAX(end_ts) > ? AND MAX(end_ts) <= ?)';

  /// THE PRIMARY BAND'S `device_id`, and it is reserved permanently.
  ///
  /// Not a migration default — a standing rule, load-bearing twice over:
  ///  * The newest-wins dedupe on `decoded_onehz` only works while every row
  ///    from the one physical band shares one key value, so a post-reboot
  ///    counter reset and a re-drained record still collide.
  ///  * A BLE `remoteId` is NOT a stable identity (per-app CBPeripheral UUID
  ///    on iOS, a rotating RPA on Android). Letting one reach the key would
  ///    fragment one band into N identities across reinstalls.
  ///
  /// A SECONDARY device gets a real id, issued by its adapter from something
  /// the band emits across the handshake — never from the link.
  static const String kPrimaryDeviceId = '';

  /// Prefs key holding `[remoteId, wearing, wearing_set_ts]`, repeated once per
  /// band: a wearing choice waiting for a primary pairing to adopt it. A
  /// forgotten band leaves its own remoteId; a restore onto an install with
  /// no band yet leaves `''`, which whichever band pairs next takes.
  static const String kPendingWornOnPref = 'paired_worn_on';

  /// Prefs key holding `[remoteId, sinceSec]`: the last band paired and when
  /// it took over from a different one (0 = never replaced one). Survives a
  /// forget, so re-pairing the same band keeps its charge history.
  static const String kBandSincePref = 'paired_band_since';

  /// The `sync_cursor` name for a per-offloading-device bookmark.
  ///
  /// THE PRIMARY KEEPS THE BARE KEY, FOREVER. This is not cosmetic and it is
  /// not a transitional shim. Every install on disk today stores `counter_hw`,
  /// `rec_ts_hw` and `strap_trim` under those exact names; a naive
  /// `'$base:$deviceId'` renders `'rec_ts_hw:'` for the primary ('' is its id —
  /// see [kPrimaryDeviceId]), which is a NEW, EMPTY key. `RecordGate` would
  /// then seed its frontier from 0, the band would re-offer its whole flash,
  /// and `strap_trim` would echo nothing — the "Groundhog Day" re-flood,
  /// delivered by a migration.
  ///
  /// There is deliberately no migration step for this: the primary's keys are
  /// already correct, and only a device that has never had a cursor gets a
  /// suffixed one.
  static String cursorKeyFor(String base, String deviceId) =>
      deviceId == kPrimaryDeviceId ? base : '$base:$deviceId';

  /// Split [items] into `_maxSqlVars`-sized chunks for `IN (…)` binding.
  static Iterable<List<T>> _sqlVarChunks<T>(List<T> items) sync* {
    for (var i = 0; i < items.length; i += _maxSqlVars) {
      yield items.sublist(
        i,
        i + _maxSqlVars > items.length ? items.length : i + _maxSqlVars,
      );
    }
  }

  /// The most the -wal keeps once a checkpoint has emptied it. See [_open].
  static const int walSizeLimitBytes = 32 << 20;

  /// How long a blocked writer waits for the write lock before SQLite returns
  /// SQLITE_BUSY ("database is locked"). See the busy_timeout PRAGMA in [_open].
  static const int busyTimeoutMs = 5000;

  static Future<Database> _open() async {
    final dir = await getDatabasesPath();
    final path = p.join(dir, dbName);
    final opened = await openDatabase(
      path,
      onConfigure: (db) async {
        // WRITE PERFORMANCE. The default rollback journal (journal_mode=delete)
        // with synchronous=FULL fsyncs the whole DB on every commit — brutal for
        // the high-volume sync-ingest and the raw re-decode migration on a large
        // ledger. WAL + synchronous=NORMAL is the standard mobile config: writers
        // append to a -wal file and don't block readers, with one fsync per
        // checkpoint instead of per commit. journal_mode is persistent per-file;
        // synchronous/cache_size are per-connection so we set them every open.
        // Durability trade-off under NORMAL: a crash/power-loss can lose only the
        // last uncheckpointed transactions, never corrupt the DB — fine here since
        // raw is re-syncable from the band and derived is recomputable.
        //
        // CRITICAL: a perf PRAGMA must NEVER prevent the DB from opening (a throw
        // here fails openDatabase → the app is stuck on the loading screen). And
        // `PRAGMA journal_mode=WAL` RETURNS A ROW ("wal"), so on the iOS sqflite
        // Darwin backend it MUST be issued via rawQuery — `execute()` on a
        // value-returning pragma throws DatabaseException("not an error") and
        // bricks the open (confirmed on device). So: rawQuery + try/catch.
        try {
          await db.rawQuery('PRAGMA journal_mode=WAL');
        } catch (_) {
          /* keep the default journal — this is a perf tweak, not a requirement */
        }
        // DISK. A checkpoint copies the -wal into the database and the next
        // write starts over at its head, but the FILE keeps its high-water
        // mark. One big transaction (a VACUUM writes every page through it, a
        // backlog drain) left a -wal as large as the database for good. With
        // a limit the file is truncated back each time it restarts, on this
        // connection and on an existing install's oversized -wal alike.
        // Per-connection, and it returns a row: rawQuery, never fatal.
        try {
          await db.rawQuery('PRAGMA journal_size_limit=$walSizeLimitBytes');
        } catch (_) {
          /* non-fatal */
        }
        // CONCURRENCY. WAL lets readers run alongside one writer, but there is
        // still only ONE writer: the foreground connection and the background
        // sync isolate each open their own handle to this file (both through
        // here), so when one holds the write lock the other's write contends for
        // it. busy_timeout defaults to 0, so the loser fails INSTANTLY with
        // SQLITE_BUSY ("database is locked") instead of waiting — the exact crash
        // a user hit importing a backup while a sync was mid-drain (#1048). A
        // timeout makes the blocked writer retry for up to this long first, which
        // is enough to ride out a sync's batched commits. Per-connection, and it
        // returns a row (the value): rawQuery, never fatal — same rules as above.
        // ponytail: ceiling — a SINGLE transaction that holds the write lock
        // longer than this still loses; the upgrade path if that ever bites is a
        // real import/sync mutex, not a bigger number.
        try {
          await db.rawQuery('PRAGMA busy_timeout=$busyTimeoutMs');
        } catch (e) {
          // Non-fatal, but say so: without it a contended write fails at once.
          debugPrint('[db] busy_timeout not applied: $e');
        }
        try {
          await db.execute('PRAGMA synchronous=NORMAL');
          // ~40 MB page cache (negative = KiB) so hot b-tree pages stay resident
          // on a 150 MB+ DB instead of being re-read from disk each query.
          await db.execute('PRAGMA cache_size=-40000');
        } catch (_) {
          /* non-fatal */
        }
      },
      onCreate: (db, version) async {
        await _createSamples(db);
        await _createDecodedStore(db);
        await db.execute('CREATE INDEX idx_samples_ts ON samples(ts)');
        await _createEvents(db);
        await _createBandSignals(db);
        await _ensureRawArchiveStore(db);
        await _createDerived(db);
        await _createDayResult(db);
        await _createUserTables(db);
        await _createSyncState(db);
        await _createSyncCursor(db);
        await _createComputeState(db);
        await _createPrimitiveArtifacts(db);
        await _createLiveCoverage(db);
        await _createDevice(db);
        await _createDeviceCoverage(db);
        await _createSignalPriority(db);
        await _createEcgTables(db);
        await _createWorkoutSuggestions(db);
        await _createSleepOverride(db);
        await _createSleepNap(db);
        await _createVendorSleepEpoch(db);
        await ActivityStore.create(db);
        await _createWorkoutRoute(db);
        await _createNotifFired(db);
        await _createNotifSlots(db);
        await _createAlarmSchedule(db);
        await _createAlarms(db);
        await _ensureCoachViews(db);
      },
      onUpgrade: (db, oldV, newV) async {
        if (oldV < 2) await _createEvents(db);
        if (oldV < 3) {
          // Re-key raw_records by frame hex so LIVE packets (0x28/0x33) — which
          // have no per-record counter — can be queued without PK collisions.
          // Pending unuploaded raw is re-syncable from the band, so a clean
          // rebuild is acceptable.
          await db.execute('DROP TABLE IF EXISTS raw_records');
          await _createRaw(db);
        }
        if (oldV < 4) {
          // The old samples table cached decoded sensor fields (spo2/skin_temp) that
          // (a) were read from MISIDENTIFIED offsets and (b) nothing ever read. The
          // edge no longer decodes sensors — drop + recreate as a header-only index.
          await db.execute('DROP TABLE IF EXISTS samples');
          await _createSamples(db);
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_samples_ts ON samples(ts)',
          );
        }
        if (oldV < 5) {
          // LOCAL-FIRST re-layer: the on-device DerivationEngine now computes the
          // full 1 Hz analytics family from raw and stores PERMANENT derived rows.
          // Purely additive — raw tables are untouched.
          await _createDerived(db);
        }
        if (oldV < 6) {
          // BUCKET-BY-REAL-TIME fix. Add `rec_ts` (epoch SECONDS, the decoded
          // record time) to raw_records and backfill it for every existing row by
          // decoding the stored hex once. The DerivationEngine now buckets days by
          // rec_ts (not captured_at), so a multi-day flash backfill received in one
          // sync no longer collapses into a single "today" bucket. Additive + safe
          // on a populated DB.
          // GUARDED add: an oldV <= 2 DB already had raw_records DROPped and
          // re-created by the step-3 block above using the CURRENT `_createRaw`
          // DDL — which already carries rec_ts. A bare ALTER … ADD COLUMN then
          // threw "duplicate column name: rec_ts", and because onUpgrade runs
          // inside ONE exclusive transaction the whole ladder rolled back and
          // openDatabase rethrew → app stuck on the loading screen, forever.
          await _addRecTsColumn(db);
          await _backfillRecTs(db);
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_raw_rects ON raw_records(rec_ts)',
          );
        }
        if (oldV < 7) {
          // LOCAL-FIRST user-data layer: journal, menstrual cycle log, workout
          // sessions, and the notifications feed — all on-device, additive.
          await _createUserTables(db);
        }
        if (oldV < 8) {
          // RE-KEY raw_records by `counter` (drop the hex PRIMARY KEY, which
          // roughly DOUBLED on-disk size) and PURGE the live high-rate bloat
          // (0x28/0x2B/0x33). CRITICAL: we must NOT drop the 1 Hz historical
          // substrate (0x2F / R24) — the band will not re-send records its read
          // cursor has already passed, and they may not be derived yet, so a
          // blind rebuild would lose real data. Instead: rename aside, create the
          // new counter-keyed table, migrate the historical rows across (their
          // counters are unique), and discard only the live frames + the old
          // hex-PK overhead.
          await db.execute('ALTER TABLE raw_records RENAME TO _raw_old');
          await _createRaw(db);
          await db.execute(
            'INSERT OR IGNORE INTO raw_records '
            '(counter, hex, packet_type, captured_at, rec_ts, uploaded) '
            'SELECT counter, hex, packet_type, captured_at, rec_ts, uploaded '
            'FROM _raw_old WHERE packet_type = 47 AND counter IS NOT NULL',
          );
          await db.execute('DROP TABLE _raw_old');
        }
        if (oldV < 9) {
          // VERSIONED IMMUTABLE DERIVED STORE (ARCHITECTURE_V2 invariant 6).
          // Replace the single-row `derived_day` (PK date) with
          // `day_result(day_id, algo_version)` so an algo bump writes a NEW
          // version instead of mutating, and the serve seam reads the latest
          // version per day. Additive: create the new table and best-effort
          // migrate any existing derived_day rows across at the prior version, so
          // history survives the upgrade (raw is the source of truth regardless).
          await _createDayResult(db);
          try {
            await db.execute(
              'INSERT OR IGNORE INTO day_result '
              '(day_id, algo_version, payload_json, window_json, computed_at, '
              ' finalized, rhr, rmssd, readiness) '
              "SELECT date, 1, payload_json, '{}', computed_at, 0, rhr, rmssd, readiness "
              'FROM derived_day',
            );
          } catch (_) {
            /* derived_day may be absent — fine, raw rebuilds it */
          }
        }
        if (oldV < 10) {
          await _createSyncState(db);
          // RESUMABLE SYNC. Durable key→value cursor store so the historical
          // offload survives app restarts / disconnects: we persist the strap's
          // continuation token + counter/rec_ts high-water BEFORE ACKing a
          // HISTORY_END (the safe-trim invariant), and reconnect detectors read
          // it to tell a stalled cursor from a healthy one. Additive.
          await _createSyncCursor(db);
        }
        if (oldV < 11) {
          await _createDecodedStore(db);
          await _backfillDecodedStore(db);
          // Live workout steps (Tier-A pedometer over the session's 100 Hz
          // R10 accel). Additive nullable column — old rows read null.
          //
          // GUARDED add: an oldV <= 6 DB gets `sessions` from the step-7
          // `_createUserTables` block above, which uses the CURRENT DDL — and
          // that already declares `steps`. A bare ALTER … ADD COLUMN then threw
          // "duplicate column name: steps", rolling back the whole (single,
          // exclusive) onUpgrade transaction so openDatabase rethrew → app
          // permanently stuck on the loading screen.
          await _addColumnIfMissing(db, 'sessions', 'steps', 'INTEGER');
        }
        if (oldV < 12) {
          // PURGE the old 1 Hz step ESTIMATE. 1 Hz can't count steps (Nyquist),
          // and the prior ambulatory-minutes×cadence estimate inflated badly
          // (resting noise cleared the floor → ~100k/day). `steps` is recomputed
          // by the new hybrid (live 100 Hz real count + bounded 1 Hz estimate);
          // wipe the bogus history so trends don't carry it.
          await db.execute("DELETE FROM metric_series WHERE key = 'steps'");
        }
        if (oldV < 13) {
          // 100 Hz step coverage: the device-time windows the live pedometer
          // actually counted, so the 1 Hz estimate can EXCLUDE them (prefer the
          // real count, never double-count). Also drop the stale 'active_min'
          // trend — active-minutes was replaced by the steps hybrid.
          await _createBandSignals(db);
          await _ensureSyncStateSchema(db);
          await _createLiveCoverage(db);
          await db.execute(
            "DELETE FROM metric_series WHERE key = 'active_min'",
          );
          await db.execute("DELETE FROM metric_series WHERE key = 'steps'");
        }
        if (oldV < 14) {
          await _createComputeState(db);
        }
        if (oldV < 16) {
          // Historically both the v15 and v16 steps called this (idempotent
          // CREATE IF NOT EXISTS); collapsed into one call — any pre-v16 DB
          // gets the primitive_artifacts table exactly once here.
          await _createPrimitiveArtifacts(db);
        }
        if (oldV < 17) {
          await _rebuildCanonicalDecodedStore(db);
        }
        if (oldV < 18) {
          // Menstrual symptom log (full cycle screen) — one row per date, a JSON
          // list of symptom tags + optional note. Separate from cycle_log (whose
          // `date` PK is a period-start marker) so a date can carry both.
          await _createCycleSymptom(db);
        }
        if (oldV < 19) {
          // The v17 step (or a v11-16 origin) may leave OLD counter-keyed decoded
          // tables here; the backfill below writes through the rec_ts-keyed
          // _queueDecodedOneHz, so convert to the current schema first (preserving
          // any existing rows), then reconstruct the rest from raw_records.
          await _rekeyDecodedStoreByRecTs(db);
          await _backfillDecodedStore(db);
          await _dropRawStore(db);
          await _ensureSessionSchema(db); // adds hrr_bpm
          await _createWorkoutSuggestions(db);
        }
        if (oldV < 20) {
          await _createSleepOverride(db);
        }
        if (oldV < 21) {
          // FIRMWARE RESILIENCE: durable archive of historical records we could
          // NOT decode (unknown/unsupported version). They used to be dropped
          // unseen — lost forever. Now they land in raw_archive (kept, except
          // the thinning in [thinRawArchiveBefore]) so a future firmware's
          // records can be re-decoded. Also add `millivolts` to band_battery
          // for the battery-health series. Both additive.
          await _createLegacyRawArchive(db);
          await _ensureBandBatteryMillivolts(db);
        }
        if (oldV < 22) {
          // GPS workout routes (run/ride/walk). Additive, on-device only —
          // never uploaded, never touches derivation output (no kAlgoVersion
          // bump). Pruned with its session.
          await _createWorkoutRoute(db);
        }
        if (oldV < 23) {
          // Additive: per-point smoothed instantaneous speed (m/s), captured
          // for the live speed/pace readout and kept with the point for a
          // future finished-route speed graph. Existing rows get null (no
          // speed was ever recorded for them) — never backfilled/guessed.
          await _ensureWorkoutRouteSpeed(db);
        }
        if (oldV < 24) {
          // day_result rows written by _markDaySkipped (a day whose
          // derivation threw) look identical to a real derived day to
          // anything just checking "is there a row at this algo_version" -
          // which is exactly what the raw-pruning guard does. that let a day
          // that failed to derive get treated as safe-to-prune, deleting its
          // raw substrate for good. this column lets the guard tell the two
          // apart. existing rows default to 0 (not skipped) - can't know in
          // hindsight which old rows were skip markers, but going forward
          // this is right.
          await _ensureDayResultSkippedColumn(db);
        }
        if (oldV < 25) {
          // Same class of bug as `skipped` above, different failure mode: the
          // offloaded second-half day-blocks compute (naps/workouts/HRR/wear/
          // curves/wake-features) can throw or time out AFTER the first-half
          // headline scalars (readiness/RHR/RMSSD) already succeeded. That
          // path is non-fatal by design (the day still gets a real,
          // non-skipped day_result row so headline scalars display), but the
          // raw-pruning guard only excluded `skipped` rows - a headline-only
          // partial row still counted as "derived" and let the raw substrate
          // it would need to fill in those missing blocks get pruned for
          // good. This column lets the guard exclude partial rows too.
          // Existing rows default to 0 (not partial) - can't know in
          // hindsight which old rows were partial, but going forward this is
          // right.
          await _ensureDayResultPartialColumn(db);
        }
        if (oldV < 26) {
          // Cross-isolate fire-once for notifications. The dedupe guard used to
          // live entirely in SharedPreferences, where a check and a record are
          // two separate operations — so the foreground and WorkManager derive
          // isolates could both read "not fired" and both alert (issue #136's
          // tail). This table makes the claim a single atomic INSERT OR IGNORE.
          // Purely additive; the legacy prefs keys are migrated lazily on first
          // use by FiredKeyStore, so nothing is lost on upgrade.
          await _createNotifFired(db);
        }
        if (oldV < 27) {
          // `live_coverage` gains a `source` column so a phone-pedometer count
          // can be told apart from the band's 100 Hz wrist count. Existing rows
          // default to 'band', which is what they are.
          //
          // This matters because the two sources must NEVER be summed: they
          // both count the same walk from different places on the body. The
          // reader prefers phone rows for a day when any exist (a
          // pocket-carried pedometer sees gait; a wrist one confuses arm work
          // for steps), and falls back to band rows otherwise.
          await _ensureLiveCoverageSource(db);
        }
        if (oldV < 28) {
          // The numeric half of a journal entry, plus definitions for
          // user-invented fields. Purely new tables — the existing `journal`
          // row for a day is untouched, so an upgrade loses no tags and no
          // notes, and a day with only tags simply has no metric rows.
          await _createJournalMetric(db);
          await _createJournalFieldDef(db);
        }
        if (oldV < 29) {
          // Hand-entered blood work. Purely new tables; nothing existing is
          // read or rewritten.
          await _createLabTables(db);
        }
        if (oldV < 30) {
          // Paced-breathing history. New table only.
          await _createBreathingSessions(db);
        }
        if (oldV < 31) {
          // User edits to a day's naps. New table only — the detector's own
          // output is untouched and the edits replay over it.
          await _createSleepNap(db);
        }
        if (oldV < 32) {
          // Re-key raw_archive off the volatile `counter` onto frame `hex`.
          // `counter INTEGER PRIMARY KEY` + IGNORE silently DROPPED a distinct
          // undecodable frame whenever a post-reboot counter (reset to ~0)
          // collided with a still-present pre-reboot row — data loss in the
          // "never lose" table. Rebuild keyed by content. Existing rows have
          // unique counters, so the copy loses nothing; at most it collapses an
          // exact-duplicate hex, which is the dedup we want.
          //
          // raw_archive is normally created lazily in onOpen (_repairOpenSchema),
          // NOT in this ladder, so on an old DB it may not exist yet here — in
          // which case there is nothing to migrate and a fresh (hex-keyed) create
          // is all that's needed. DROP the old index name before the fresh CREATE
          // so it can't collide on the name the rename carried onto the aside
          // table (the leaked-`_new`-index footgun documented on the decoded
          // rebuild).
          final hasArchive = (await db.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='raw_archive'",
          )).isNotEmpty;
          if (hasArchive) {
            await db.execute(
              'ALTER TABLE raw_archive RENAME TO _raw_archive_old',
            );
            await db.execute('DROP INDEX IF EXISTS idx_raw_archive_captured');
            await _createLegacyRawArchive(db);
            await db.execute(
              'INSERT OR IGNORE INTO raw_archive '
              '(hex, counter, packet_type, rec_ts, captured_at, reason) '
              'SELECT hex, counter, packet_type, rec_ts, captured_at, reason '
              'FROM _raw_archive_old',
            );
            await db.execute('DROP TABLE _raw_archive_old');
          } else {
            await _createLegacyRawArchive(db);
          }
        }
        if (oldV < 33) {
          // RE-KEY the decoded ledger off the volatile record `counter` onto
          // rec_ts. The counter resets to ~0 on every reboot, so counter-as-PK
          // let a post-reboot second REPLACE-evict a pre-reboot one — silently,
          // unrecoverably deleting a 1 Hz row (raw_records is dropped).
          await _rekeyDecodedStoreByRecTs(db);
        }
        if (oldV < 34) {
          // Keep the per-second fields the band computes itself instead of
          // decoding and discarding them. Additive columns only — see
          // _ensureDecodedOneHzBandFields. MUST run after the v33 re-key, which
          // rebuilds decoded_onehz from an explicit column list.
          await _ensureDecodedOneHzBandFields(db);
        }
        if (oldV < 35) {
          // Nutrition. Purely new tables — nothing existing is read or
          // rewritten, and water stays in journal_metric.water_ml rather than
          // being duplicated here.
          await createNutritionTables(db);
        }
        if (oldV < 36) {
          // Medication and supplements. New tables only.
          await createMedTables(db);
        }
        if (oldV < 38) {
          // Strength sets. New tables only — `sessions` is untouched and the
          // sets hang off its id. (37 is reserved for symptoms, UI_WIRING §5.3;
          // skipping it costs nothing, and _repairOpenSchema creates these
          // idempotently anyway if the ladder lands out of order.)
          await _createStrengthTables(db);
        }
        if (oldV < 39) {
          // Make ABSENCE representable in the decoded ledger: the six sensor
          // columns lose their NOT NULL so a record that carried no accel /
          // no optical / no thermal reading stops being written as a real zero.
          await _relaxDecodedSensorNulls(db);
        }
        if (oldV < 40) {
          // `sessions.private` — the per-workout "keep this off the shared
          // surfaces" flag. Existing rows read 0, which is what they have
          // always meant. ADD COLUMN only, deliberately NOT the whole
          // `_ensureSessionSchema`: that also creates an index, which throws on
          // a DB whose `sessions` table this ladder has not created yet — and a
          // throw in here rolls the ENTIRE ladder back and quarantines the
          // user's database. `_addColumnIfMissing` is a no-op on a missing
          // table, and `_repairOpenSchema` does the rest at onOpen.
          await _addColumnIfMissing(
            db,
            'sessions',
            'private',
            'INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (oldV < 41) {
          // Which strap measured the row (see _ensureDeviceFamilyColumns).
          // ADD COLUMN only, idempotent, and a no-op on a table this ladder has
          // not created yet — a throw in here rolls the WHOLE ladder back.
          await _ensureDeviceFamilyColumns(db);
        }
        if (oldV < 42) {
          // ADDITIVE ONLY, and every step is a no-op on a table this ladder has
          // not created yet — a throw in here rolls the WHOLE ladder back.
          //
          //  * decoded_onehz.ambient_raw — the gen4 ambient-light channel,
          //    which until now was decoded and thrown away on every record.
          //  * sessions.trace_json / trace_samples — the frozen session trace.
          //  * metric_series_version — which build's maths wrote each day's
          //    scalars, backfilled from the version day_result already carries.
          //  * band_backlog — the strap's ring-buffer bookkeeping.
          //
          // No rewrite pass and no delete: `onUpgrade` runs inside openDatabase
          // under iOS's CPU watchdog (invariant 11). The raw_archive thinning
          // that lands with this version is deliberately NOT here — it runs on
          // the retention path, off the launch path, where a 500 MB back
          // catalogue can be cleared without a launch hang.
          await _ensureDecodedOneHzBandFields(db);
          await _ensureSessionTraceColumns(db);
          await _createMetricSeriesVersion(db);
          await _backfillMetricSeriesVersion(db);
          await _createBandBacklog(db);
        }
        if (oldV < 43) {
          // `decoded_onehz.source` / `decoded_rr.source` — which SENSOR produced
          // the row (see _ensureSourceColumns), plus the session-scoped landing
          // table for a standard Bluetooth heart-rate sensor. Both are ADD
          // COLUMN / CREATE TABLE only and no-ops on a table this ladder has not
          // created yet — a throw in here rolls the WHOLE ladder back.
          await _ensureSourceColumns(db);
          await _createExternalHr(db);
          await _createImportedMeasurement(db);
          // ADD COLUMN / CREATE TABLE only, each a no-op on a table this ladder
          // has not created yet:
          //  * decoded_onehz.temp_ch2_c / temp_ch3_c / signal_quality_logvar —
          //    the gen5 channels the mapper decoded and dropped (MT-12).
          //  * sessions.rpe — session-level self-reported exertion (TS-09).
          //  * metric_series_version.source — measured vs imported, in every
          //    export (export-provenance), on L13's existing side table.
          //  * workout_split — per-km splits frozen at finalize (CV-01/TS-07),
          //    because `decoded_onehz` is gone at `rawRetentionDays` and
          //    cannot be re-read.
          await _ensureDecodedOneHzBandFields(db);
          await _addColumnIfMissing(db, 'sessions', 'rpe', 'REAL');
          await _addColumnIfMissing(db, 'sessions', 'cadence_spm', 'INTEGER');
          await _addColumnIfMissing(
            db,
            'metric_series_version',
            'source',
            'TEXT',
          );
          await _createWorkoutSplit(db);
          // LAST, and the only rewrite in this rung: `decoded_onehz.hr` loses
          // its NOT NULL. Runs after every ADD COLUMN above so the rebuild
          // carries them across.
          await _relaxDecodedHrNull(db);
        }
        if (oldV < 44) {
          // GATES 4b — NO SCHEMA CHANGE. The one rung on this ladder that is a
          // data recovery rather than a DDL step: archived records that this
          // build's decoders can now read are replayed into `decoded_onehz`.
          //
          // Here and not on the retention path (where `thinRawArchiveBefore`
          // runs) for two reasons: the recovered seconds are OLDER than the
          // retention edge, so a prune-time replay would insert them and delete
          // them in the same pass; and derivation has to see them, which means
          // landing before the next derive, not after it.
          //
          // Bounded by `_ladderRedriveReasons` precisely so it is not the
          // heavy pass the v42 rung refuses to do here: it is 1,035 short
          // frames on the largest real export, not the 492 MB of v20 hex
          // sitting beside them.
          //
          // The replay writes `beat_ts_ms`, which otherwise only arrives in
          // the on-open repair, after this ladder.
          await _ensureBeatTimeColumn(db);
          await redriveArchivedRecords(db, reasons: _ladderRedriveReasons);
        }
        if (oldV < 45) {
          // `band_battery.charge_units` — ADD COLUMN, idempotent, a no-op on a
          // table this ladder has not created yet — plus the one-time replay of
          // stored band events into the series that had a reader, a widget and
          // no writer. Both bounded; see _backfillBandBatteryFromEvents for why
          // the replay is safe to run on the launch path and the v42 rung's
          // rewrite was not.
          await _ensureBandBatteryChargeUnits(db);
          await _backfillBandBatteryFromEvents(db);
        }
        if (oldV < 46) {
          // Retire the disproven gen5 columns that v34-era dev builds banked
          // (`on_wrist` / `hr_valid`, plus the -50.00 °C skin-temp sentinel).
          // Data-only: the DDL is untouched, so this does NOT diverge an
          // upgraded install's schema from a fresh one. See
          // _retireDisprovenOneHzColumns for the evidence.
          await _retireDisprovenOneHzColumns(db);
        }
        if (oldV < 47) {
          // Put `device_id` in front of the key of the three stores whose
          // identity was a WHOOP-shaped quantity (a record second, the band's
          // flash counter). The one item on the band-agnostic list that cannot
          // be done after a second device has written — see
          // [_rekeyStoresByDeviceId]. Rewrites no value and moves no derived
          // number, so it ships without a kAlgoVersion bump.
          //
          // LAST on the ladder, after every ADD COLUMN above, because the
          // rebuild reconstructs its DDL from `PRAGMA table_info` and so
          // carries across exactly the columns that exist when it runs.
          await _rekeyStoresByDeviceId(db);
        }
        if (oldV < 48) {
          // The observation store — vendor-computed, typed-in and imported
          // scalars. CREATE TABLE IF NOT EXISTS + two indexes and NOTHING
          // else: no backfill, no rewrite, no ADD COLUMN, nothing read. It is
          // a new empty table, so the CHECK and the UNIQUE index have no
          // existing row to fail on — which matters, because a throw in here
          // rolls the WHOLE ladder back and quarantines the user's database
          // (invariant 11), and this rung runs after the v47 re-key that every
          // upgrading install is already paying for on the launch path.
          //
          // Ships without a kAlgoVersion bump, deliberately: nothing writes
          // this table, nothing reads it, and no derived number can move.
          await _createObservation(db);
        }
        if (oldV < 49) {
          // The device store, and the `live_coverage` column that lets the step
          // ladder tell two sensors apart. CREATE TABLE IF NOT EXISTS + ONE
          // guarded ADD COLUMN: no backfill, no rewrite, nothing read, and both
          // are no-ops on a table this ladder has not created yet — which is
          // what keeps it off the wrong side of invariant 11 (a throw in here
          // rolls the WHOLE ladder back and quarantines the user's database).
          //
          // ADD COLUMN with a constant DEFAULT does not rewrite the table, so
          // this rung is O(1) in `live_coverage` rows rather than O(n) — unlike
          // the v47 re-key every upgrading install is already paying for.
          //
          // Ships without a kAlgoVersion bump: every existing row takes
          // `device_id = ''`, one id is one sensor, and [resolveDaySteps]
          // returns exactly the totals it returned yesterday.
          await _createDevice(db);
          await _ensureLiveCoverageDeviceId(db);
        }
        if (oldV < 50) {
          // The weekly alarm schedule — one row per weekday (0=Mon..6=Sun,
          // matching the 0-indexed convention `workout_screen.dart` already
          // uses for weekday array positions; DateTime.weekday itself stays
          // 1=Mon..7=Sun everywhere else). CREATE TABLE IF NOT EXISTS and
          // NOTHING else: a new empty table has no existing row for the PK to
          // reject, so a throw here has nothing to roll back onto — which
          // matters, because a throw in here rolls the WHOLE ladder back and
          // quarantines the user's database (invariant 11). The legacy
          // single-alarm value (`alarm_epoch` in SharedPreferences) is seeded
          // into this table from AppState at startup, not here — this layer
          // never touches SharedPreferences (see the doc on _createDevice's
          // neighbours), and a plugin-channel read has no place inside a
          // migration ladder step running under iOS's CPU watchdog.
          //
          // Ships without a kAlgoVersion bump: the alarm is not a health
          // metric and nothing here changes a derived number.
          await _createAlarmSchedule(db);
        }
        if (oldV < 51) {
          // MULTI-DEVICE ATTRIBUTION, commit 1 of 7 (M3). Two new empty
          // tables only in this commit — device_coverage / signal_priority —
          // no backfill, nothing read. Rewrites no existing row's value, so
          // this ships without a kAlgoVersion bump. Later M3 commits add
          // steps 2-7 to this SAME rung (device.role/.wearing, the four
          // rekeys, the coverage backfill); do not add a new `if (oldV < 51)`
          // block for them.
          await _createDeviceCoverage(db);
          await _createSignalPriority(db);
          // Step 2: device.role / .wearing. ADD COLUMN with a constant
          // DEFAULT does not rewrite the table, so this is O(1) in device
          // rows. The primary band's row IS the primary, permanently — that
          // is what `id = ''` (kPrimaryDeviceId) means. Roles move, keys do
          // not. A no-op on a database with no device row yet.
          await _addColumnIfMissing(
            db, 'device', 'role', "TEXT NOT NULL DEFAULT 'paired'",
          );
          await _addColumnIfMissing(
            db, 'device', 'wearing', 'INTEGER NOT NULL DEFAULT 1',
          );
          // A rung must no-op on a table this ladder has not created yet
          // (the same rule _addColumnIfMissing follows above).
          if ((await _columnsOf(db, 'device')).isNotEmpty) {
            await db.execute(
              "UPDATE device SET role = 'primary' WHERE id = ?",
              [kPrimaryDeviceId],
            );
          }
          // Step 3 (metric_series_version.coverage_devices/.priority_hash)
          // needs NO rung code: _createMetricSeriesVersion adds them with its
          // own guarded ALTERs and is already reached from _createDerived,
          // which _repairOpenSchema calls on every open.

          // Step 4: band_backlog. Keyed by one epoch second, so two devices
          // connecting in the same second overwrite each other. Re-keyed, NOT
          // dropped: the series is what establishes the records-per-day
          // divisor (see _createBandBacklog, which is why it is exempt from
          // retention), and `_recordPagesBehind` reads the newest row back to
          // see whether `wrap_count` moved — a drop loses the history and
          // blinds that check for a connect. Same helper as step 5, one rung
          // earlier so the table exists for a database that never had it.
          await _createBandBacklog(db);
          await _rekeyByDeviceIdV51(db, 'band_backlog', keyTail: const ['ts']);

          // Step 5: the four re-keys. LAST of the DDL, self-skipping,
          // idempotent. raw_archive first because it is the expensive one
          // and a crash after it means the rest re-runs cheaply; the temp
          // table is dropped up front so a re-run is clean either way.
          await _rekeyByDeviceIdV51(db, 'raw_archive', keyTail: const ['hex']);
          await _rekeyByDeviceIdV51(db, 'band_events', keyTail: const ['hex']);
          await _rekeyByDeviceIdV51(db, 'events', keyTail: const ['hex']);
          await _rekeyByDeviceIdV51(
            db, 'band_battery', keyTail: const ['ts', 'source'],
          );

          // Step 6: coverage for the days the substrate still holds. Bounded,
          // minute-bucketed, and it claims nothing about pruned days.
          await _backfillDeviceCoverage(db);

          // Step 7: signal_priority is DELIBERATELY NOT SEEDED. An empty
          // table IS the physics ladder (rankSources()), and a seeded copy
          // of it is a second source of truth that goes stale against the
          // adapter.
        }
        if (oldV < 52) {
          // Smart Wake Window: one additive column, default 0 (off), on an
          // existing per-weekday row — every existing alarm keeps firing at
          // exactly its configured time, unchanged. No kAlgoVersion bump:
          // this is not a health metric.
          await _addColumnIfMissing(
            db, 'alarm_schedule', 'smart_window_minutes',
            'INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (oldV < 53) {
          // Cross-isolate atomic OS-notification-id slot allocation — the
          // same TOCTOU hazard `_createNotifFired` fixed for the fire-once
          // guard, but for id allocation: two isolates could allocate a slot
          // for two different dedupeKeys in the same category band at nearly
          // the same instant and land on the same id. Purely additive; the
          // legacy SharedPreferences-allocated ids are left as-is and simply
          // stop being consulted for new allocations going forward.
          await _createNotifSlots(db);
        }
        if (oldV < 54) {
          // The WHOOP MG ECG store: three new tables, CREATE TABLE IF NOT
          // EXISTS and NOTHING else — no backfill, no rewrite, no ADD COLUMN,
          // nothing read — so a throw here has nothing to roll back onto
          // (invariant 11). The coach view over ecg_reading is created by
          // _ensureCoachViews on the onOpen repair pass, after every table
          // exists. Ships without a kAlgoVersion bump: nothing derived moves.
          //
          // This rung is 54: main took 51 for multi-device attribution (M3),
          // 52 for Smart Wake Window and 53 for notif-slot allocation while
          // this feature was on its own branch, so the store moved up to the
          // next free rung rather than collide with any of them.
          await _createEcgTables(db);
        }
        if (oldV < 55) {
          // One-time heal of the °C skin_temp_z older WHOOP imports wrote.
          // Here, not on the onOpen repair pass: it reads every day_result
          // payload, and new imports no longer write the key, so once is enough.
          await _scrubImportedSkinTempZ(db);
        }
        if (oldV < 56) {
          // Step calibration tables, plus when `device.wearing` was last
          // changed (NULL = never; that column has had DEFAULT 1 since v51).
          await _addColumnIfMissing(
            db, 'device', 'wearing_set_ts', 'INTEGER',
          );
          await _createStepCalibration(db);
        }
        if (oldV < 57) {
          await _createSleepNap(db);
          await ActivityStore.create(db);
        }
        if (oldV < 58) {
          // A band's own hypnogram (`vendor_staged`). New table only.
          await _createVendorSleepEpoch(db);
        }
        if (oldV < 59) {
          // Triathlon/multisport: parent session + per-segment boundaries.
          // New tables only, no backfill — there is no older data to move.
          await createTriathlonTables(db);
        }
        if (oldV < 60) {
          // HYROX: parent session + per-round boundaries. New tables only,
          // no backfill — there is no older data to move. The reconcile
          // exclusion column is part of the table from the start.
          await createHyroxTables(db);
        }
        if (oldV < 61) {
          // Additive revision counters only: no decoded scan or backfill.
          // Attach after any earlier rung that rebuilds decoded tables.
          await _createInputRev(db);
          await _createSessionCeilingRev(db);
        }
        if (oldV < 62) {
          await _createStoreIdentity(db);
          await _createDayCheckpoint(db);
        }
        if (oldV < 63) {
          // Two nullable columns, no backfill: no earlier session knew its
          // pack weight.
          await _ensureSessionLoadColumns(db);
        }
        if (oldV < 64) {
          // skinTempRaw coverage was built from skin_temp_raw (u16@68) until
          // the predicate moved to skin_temp_cand; those intervals claim
          // windows with no candidate. Drop only: rows written before the
          // column hold no candidate, so a rebuild would find nothing, and an
          // upgrade must not scan decoded input.
          if ((await _columnsOf(db, 'device_coverage')).isNotEmpty) {
            await db.delete('device_coverage',
                where: 'signal = ?', whereArgs: ['skinTempRaw']);
          }
        }
        if (oldV < 65) {
          await _ensureSessionEnteredDistanceColumn(db);
        }
        if (oldV < 66) {
          // Habit weekday scheduling: which weekdays a habit is expected on,
          // as a bitmask (0 = every day). Additive, no backfill — every
          // existing habit keeps its "every day" behaviour.
          await _addColumnIfMissing(
              db, 'journal_field_def', 'weekdays', 'INTEGER NOT NULL DEFAULT 0');
        }
        if (oldV < 67) {
          // Nullable, no backfill: no earlier session kept its pauses.
          await _ensureSessionPausesColumn(db);
        }
        if (oldV < 68) {
          // Additive, no backfill: every stored start stays the start of a
          // period whose end was never said.
          await _createCycleLog(db);
          await _createCycleSymptom(db);
        }
        if (oldV < 69) {
          await _createStressNote(db);
        }
      },
      onOpen: (db) async {
        await _repairOpenSchema(db);
        // This phone's own database only: [_repairOpenSchema] also opens
        // export copies, where it would write a setting the user never chose.
        // Best effort — a failure must not get the database quarantined; the
        // next open retries it.
        try {
          await SubstrateArchive.keepLegacyWindowOnce(db);
        } catch (e) {
          debugPrint('[db] archive window check skipped: $e');
        }
      },
      version: schemaVersion,
    );
    _markStoreReplaced();
    return opened;
  }

  static Future<void> _repairOpenSchema(Database db) async {
    // Same-version merged builds can still need additive schema repair on an
    // existing install. Keep this idempotent and cheap: create missing tables,
    // indexes, and additive columns the current code assumes are present.
    await _createSamples(db);
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_samples_ts ON samples(ts)',
    );
    await _createEvents(db);
    await _createBandSignals(db);
    await _ensureBandBatteryMillivolts(db);
    await _ensureBandBatteryChargeUnits(db);
    await _ensureRawArchiveStore(db);
    await _createDerived(db);
    await _createDayResult(db);
    await _ensureDayResultImportedColumn(db);
    await _createDeriveFingerprint(db);
    await _createUserTables(db);
    await _createSyncState(db);
    await _createSyncCursor(db);
    await _createComputeState(db);
    await _createPrimitiveArtifacts(db);
    await _createDecodedStore(db);
    // The compressed copy of what the retention prune deletes from the decoded
    // store. CREATE IF NOT EXISTS here and NO schema version bump, for the
    // reason given at _createImportedWorkout below: additive, no backfill —
    // days already pruned are gone, so there is nothing to backfill.
    await _createSubstrateArchive(db);
    // Drop leftover DUPLICATE indexes from an old canonical-store rebuild. When
    // `_rebuildCanonicalDecodedStore` renamed `_decoded_*_new` → `decoded_*`, the
    // temp `_new`-named indexes rode along and now shadow the canonical ones on
    // the SAME columns — so every decoded insert (the hottest write path) updated
    // twice as many b-trees as needed. The canonical indexes are (re)created by
    // _createDecodedStore just above; these `_new` duplicates are pure write tax.
    //
    // Plus `idx_decoded_onehz_counter`, which was never on a read path at all —
    // see _createDecodedStore for why it is gone rather than merely unused.
    for (final ix in const [
      'idx_decoded_onehz_new_rects',
      'idx_decoded_onehz_new_rec_ts_unique',
      'idx_decoded_rr_new_counter',
      'idx_decoded_rr_new_ts',
      'idx_decoded_rr_new_ts_beat_unique',
      'idx_decoded_onehz_counter',
    ]) {
      await db.execute('DROP INDEX IF EXISTS $ix');
    }
    await _createLiveCoverage(db);
    await _ensureLiveCoverageSource(db);
    await _ensureLiveCoverageDeviceId(db);
    await _createDevice(db);
    await _createDeviceCoverage(db);
    await _createSignalPriority(db);
    await _createExternalHr(db);
    await _createImportedMeasurement(db);
    // CREATE TABLE IF NOT EXISTS on the every-open repair path, and NO schema
    // version bump: this table is additive with no backfill, so the repair pass
    // creates it on a fresh install and on an existing one alike. Spending a
    // version number here would collide with the other branches reaching for
    // the next one, and buy nothing a no-op CREATE does not already do.
    await _createImportedWorkout(db);
    await _createObservation(db);
    await _createCycleSymptom(db);
    await _createStressNote(db);
    await _ensureSessionSchema(db);
    await _ensureSyncStateSchema(db);
    await _createWorkoutSuggestions(db);
    await _createSleepOverride(db);
    await _createSleepNap(db);
    await _createVendorSleepEpoch(db);
    await ActivityStore.create(db);
    await _createWorkoutRoute(db);
    await _ensureWorkoutRouteSpeed(db);
    await _createWorkoutSplit(db);
    await _ensureBreathingWindowColumns(db);
    // Self-skipping (one PRAGMA) unless the table really is still NOT NULL —
    // the same-version merged-build case this whole method exists for.
    await _relaxDecodedHrNull(db);
    await _ensureDayResultSkippedColumn(db);
    await _ensureDayResultPartialColumn(db);
    await _createNotifFired(db);
    await _createNotifSlots(db);
    await _createAlarmSchedule(db);
    await _createAlarms(db);
    // CREATE TABLE IF NOT EXISTS on the every-open repair path, no schema
    // version bump needed — additive, no backfill (see _createImportedWorkout
    // just above for the same reasoning).
    await _createLiveWorkoutTally(db);
    await _addColumnIfMissing(
      db, 'alarm_schedule', 'smart_window_minutes',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _createEcgTables(db);
    await _addColumnIfMissing(
      db, 'device', 'wearing_set_ts', 'INTEGER',
    );
    // A paired device's last reported battery and when — additive, no
    // version bump (same reasoning as the columns above).
    await _addColumnIfMissing(db, 'device', 'battery_pct', 'INTEGER');
    await _addColumnIfMissing(db, 'device', 'battery_ts', 'INTEGER');
    // Habit weekday scheduling (v66). Self-heal for same-version merged builds;
    // a no-op once present, and harmless before the field-def table exists.
    await _addColumnIfMissing(
        db, 'journal_field_def', 'weekdays', 'INTEGER NOT NULL DEFAULT 0');
    await _createStepCalibration(db);
    await _ensureLiveStepCalibrationCounterVersion(db);
    // A decoded-table rebuild above drops its triggers; attach them last.
    await _createInputRev(db);
    await _createSessionCeilingRev(db);
    await _createStoreIdentity(db);
    await _createDayCheckpoint(db);
    // Views LAST — they depend on metric_series / day_result / baselines / sessions
    // / notifications all existing. DROP+CREATE so a shape change takes effect.
    await _ensureCoachViews(db);
    await _dropRawStore(db);
  }

  // Stable across opens, unique to this file's current input history. Neither
  // restore nor salvage imports it: input_rev is local and can repeat on reset.
  static Future<void> _createStoreIdentity(DatabaseExecutor db) async {
    await db.execute('CREATE TABLE IF NOT EXISTS store_identity ('
      'singleton INTEGER PRIMARY KEY CHECK(singleton = 1), id TEXT NOT NULL)');
    await db.execute('INSERT OR IGNORE INTO store_identity(singleton, id) '
      'VALUES(1, lower(hex(randomblob(16))))');
  }

  static Future<String> storeIdentity({DatabaseExecutor? executor}) async =>
      (await (executor ?? await instance).rawQuery(
        'SELECT id FROM store_identity WHERE singleton = 1')).single['id'] as String;

  static Future<void> _rotateStoreIdentity(DatabaseExecutor db) async {
    await db.execute('INSERT OR REPLACE INTO store_identity(singleton, id) '
      'VALUES(1, lower(hex(randomblob(16))))');
    await db.delete('day_checkpoint');
  }

  static Future<void> _createDayCheckpoint(Database db) async {
    await db.execute('CREATE TABLE IF NOT EXISTS day_checkpoint ('
      'day_id TEXT NOT NULL, algo_version INTEGER NOT NULL, '
      'fmt INTEGER NOT NULL, ctx_sig TEXT NOT NULL, cp_rec_ts INTEGER NOT NULL, '
      'rev_vec BLOB NOT NULL, state BLOB NOT NULL, night_ref TEXT, '
      'computed_at INTEGER NOT NULL, PRIMARY KEY(day_id, algo_version))');
  }

  /// Chunk the disposable blob like substrate_archive: a whole night can
  /// exceed Android's cursor window. A racing replacement fails codec checks.
  static Future<Map<String, Object?>?> dayCheckpoint(
      String day, int algorithm, {required int maxBytes}) async {
    final db = await instance;
    const where = 'day_id = ? AND algo_version = ?';
    final rows = await db.rawQuery('SELECT day_id, algo_version, fmt, ctx_sig, '
      'cp_rec_ts, rev_vec, night_ref, computed_at, length(state) AS state_length '
      'FROM day_checkpoint WHERE $where', [day, algorithm]);
    if (rows.isEmpty) return null;
    final row = Map<String, Object?>.of(rows.single);
    final length = row.remove('state_length') as int;
    final bytes = Uint8List(length <= maxBytes ? length : 0);
    row['state'] = bytes;
    if (length > maxBytes) return row;
    // substr() loads the whole blob on every call, so take few slices; 1 MB
    // stays under Android's 2 MB CursorWindow.
    const chunk = 1024 * 1024;
    for (var off = 0; off < length; off += chunk) {
      final parts = await db.rawQuery(
        'SELECT substr(state, ?, ?) AS part FROM day_checkpoint WHERE $where',
        [off + 1, chunk, day, algorithm]);
      if (parts.isEmpty) return null;
      final part = parts.single['part'] as Uint8List;
      if (part.length > length - off) return null;
      bytes.setRange(off, off + part.length, part);
    }
    return row;
  }

  /// One revision counter per absolute 15-minute input bucket, shared by the
  /// canonical 1 Hz rows and sparse beats. Triggers cover every write path and
  /// roll back with the input transaction. No raw rows are read at creation.
  static Future<void> _createInputRev(Database db) => _ldbCreateInputRev(db);

  /// Older WHOOP CSV imports filed the export's absolute skin temp (°C) under
  /// `scalars.skin_temp_z`, which every reader treats as SDs off baseline, so
  /// 33 °C read as +33 SD in the cross-day temp inputs and the skin temp card.
  /// Imported days are finalized with no raw behind them and never re-derive,
  /// so the import fix alone can't heal them: drop the key from those rows.
  /// Best-effort: a failed heal must never fail the open (that quarantines
  /// the database), it just leaves the stale key behind.
  @visibleForTesting
  static Future<void> scrubImportedSkinTempZForTest(Database db) =>
      _scrubImportedSkinTempZ(db);

  static Future<void> _scrubImportedSkinTempZ(Database db) async {
    try {
      if (!await hasJson1(db)) {
        // No JSON1 on this phone: the SQL below would throw and the rung
        // never reruns, so do the same rewrite in Dart.
        final rows = await db.rawQuery(
          'SELECT rowid AS rid, payload_json FROM day_result '
          "WHERE payload_json LIKE '%skin_temp_z%' "
          "AND payload_json LIKE '%whoop_export%'",
        );
        for (final r in rows) {
          try {
            final doc = jsonDecode(r['payload_json'] as String);
            if (doc is! Map || doc['source'] != 'whoop_export') continue;
            final sc = doc['scalars'];
            if (sc is! Map || !sc.containsKey('skin_temp_z')) continue;
            sc.remove('skin_temp_z');
            await db.update(
              'day_result',
              {'payload_json': jsonEncode(doc)},
              where: 'rowid = ?',
              whereArgs: [r['rid']],
            );
          } catch (_) {
            // malformed row: leave it, like json_valid() would
          }
        }
        return;
      }
      await db.execute(
        "UPDATE day_result SET payload_json = "
        "json_remove(payload_json, '\$.scalars.skin_temp_z') "
        "WHERE payload_json LIKE '%skin_temp_z%' "
        "AND payload_json LIKE '%whoop_export%' "
        'AND json_valid(payload_json) '
        "AND json_extract(payload_json, '\$.source') = 'whoop_export' "
        "AND json_type(payload_json, '\$.scalars.skin_temp_z') IS NOT NULL",
      );
    } catch (_) {
      // best-effort, see above
    }
  }

  /// Periodic snapshot of a LIVE workout's per-second tallies (per-minute HR
  /// series, zone-seconds, the calorie bpm histogram, the spike-suppressed
  /// peak) — written every ~30s by `AppState._tickWorkout` while a session is
  /// live. On a hard-kill relaunch mid-workout, `_reconcileOrphanedLiveWorkout`
  /// restores from the newest row instead of zeroing strain/calories/zone
  /// minutes back to nothing. Deleted once the workout finishes or is
  /// cancelled — this is scratch state for one in-progress session, never a
  /// historical record.
  static Future<void> _createLiveWorkoutTally(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS live_workout_tally (
        workout_id     TEXT PRIMARY KEY,
        updated_ts     INTEGER NOT NULL,
        per_minute_hr  TEXT NOT NULL,
        zone_seconds   TEXT NOT NULL,
        seconds_by_bpm TEXT NOT NULL,
        max_hr_seen    INTEGER NOT NULL DEFAULT 0
      )
    ''');
  }

  /// Upsert the latest tally snapshot for [workoutId]. Best-effort — a failed
  /// write just means the NEXT periodic tick tries again; it must never take
  /// down the live tick loop itself.
  static Future<void> saveLiveWorkoutTally(Map<String, Object?> row) async {
    final db = await instance;
    await db.insert(
      'live_workout_tally',
      row,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// The persisted tally row for [workoutId], or null if this session was
  /// never ticked long enough to be snapshotted (or predates this feature).
  static Future<Map<String, Object?>?> liveWorkoutTally(
    String workoutId,
  ) async {
    final db = await instance;
    final rows = await db.query(
      'live_workout_tally',
      where: 'workout_id = ?',
      whereArgs: [workoutId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// Drop the tally row for [workoutId] once it is no longer live (finished,
  /// cancelled, or reconciled as stale). Best-effort.
  static Future<void> deleteLiveWorkoutTally(String workoutId) async {
    try {
      final db = await instance;
      await db.delete(
        'live_workout_tally',
        where: 'workout_id = ?',
        whereArgs: [workoutId],
      );
    } catch (_) {
      /* scratch state — a failed cleanup is not worth surfacing */
    }
  }

  /// The column names [table] currently has (empty if the table is absent).
  static Future<Set<String>> _columnsOf(
      DatabaseExecutor db, String table) async {
    final info = await db.rawQuery('PRAGMA table_info($table)');
    return {
      for (final c in info)
        if (c['name'] is String) c['name'] as String,
    };
  }

  /// THE ONLY sanctioned way to add a column in a migration step.
  ///
  /// A bare `ALTER TABLE … ADD COLUMN` in the ladder is a latent brick: the
  /// `_create*` helpers are MODERNIZED IN PLACE (they always emit the current
  /// DDL), so any DB old enough to have a table created by a LATER-numbered
  /// step already has the column an EARLIER-numbered ALTER tries to add. That
  /// throws "duplicate column name", and since `onUpgrade` runs inside ONE
  /// exclusive transaction the entire ladder rolls back and `openDatabase`
  /// rethrows — the app is stuck on the loading screen on EVERY launch, with no
  /// way out. Check first; swallow a lost race (SQLite does statement-level
  /// rollback, so a caught failure never poisons the surrounding transaction).
  static Future<void> _addColumnIfMissing(
    Database db,
    String table,
    String column,
    String ddlType,
  ) async {
    if ((await _columnsOf(db, table)).contains(column)) return;
    try {
      await db.execute('ALTER TABLE $table ADD COLUMN $column $ddlType');
    } catch (_) {
      // A losing race leaves the column present, so swallow that. The helper
      // is also a documented no-op when the TABLE is absent (a later-numbered
      // _create* owns it) — keep that. But if the table exists and the column
      // is STILL missing, the ALTER failed for a real reason; pretending it
      // succeeded would let reads default the column while inserts and edits
      // that write it fail later with a confusing error, so surface it here.
      final cols = await _columnsOf(db, table);
      if (cols.isNotEmpty && !cols.contains(column)) rethrow;
    }
  }

  /// v34: the per-second fields a gen5 band computes on its own and reports in
  /// every record — its pedometer's cumulative step count and cadence, its
  /// activity class, a calibrated skin temperature in °C, its on-wrist
  /// determination, and the HR-validity flag plus the second HR byte that
  /// corroborates the primary one. They used to be decoded and dropped.
  ///
  /// v42 adds `ambient_raw` here rather than in its own helper. It is the other
  /// direction (gen4-only — gen5 has no per-second equivalent), but it needs
  /// the exact same treatment for the exact same reason: the mid-ladder
  /// `_backfillDecodedStore` writes through `_queueDecodedOneHz`, which names
  /// the column, so every rebuild path has to hand it back before the backfill
  /// runs or the whole exclusive ladder rolls back. That is what this helper is
  /// for, and every rebuild already calls it.
  ///
  /// Additive and safe on a populated DB: eight nullable columns, no rewrite of
  /// the (million-row) table, no backfill. Existing rows read NULL — which is
  /// the truth for them, since the values were never stored. `skin_temp_raw`,
  /// `skin_contact` and the `spo2_*` columns are deliberately left alone; they
  /// hold real historical data regardless of what the names now suggest.
  static Future<void> _ensureDecodedOneHzBandFields(Database db) async {
    const cols = {
      'step_count': 'INTEGER',
      'step_cadence': 'INTEGER',
      'activity_class': 'INTEGER',
      'skin_temp_c': 'REAL',
      'on_wrist': 'INTEGER',
      'hr_valid': 'INTEGER',
      'hr_alt': 'INTEGER',
      // Ambient-light ADC, u16 @inner[70] on a gen4 R24 record. A RELATIVE
      // count on the user's own scale, never lux — and one-sided: bright means
      // bright, dark means nothing (a sleeve or a duvet reads dark in a lit
      // room). 0 is the absent sentinel, not a reading — see _queueDecodedOneHz.
      'ambient_raw': 'INTEGER',
      // Gen4 v24 u16 @inner[72], a relative temperature CANDIDATE (see
      // Sample.skinTempCand). The channel gen4's `skin_temp_adc` is built from;
      // `skin_temp_raw` (u16 @68) stays as stored and is no longer read as one.
      // Rows written before this column read NULL, which is the truth for them.
      'skin_temp_cand': 'INTEGER',
      // v43 (MT-12): the gen5 record's SECOND and THIRD temperature channels
      // (i16 ÷10 °C), decoded by protocol and dropped by the mapper until now.
      //
      // DELIBERATELY NOT NAMED AFTER A BODY PART. protocol itself calls their
      // semantics loose, and naming one of them is exactly how gen4's
      // `skin_temp_raw` came to feed readiness as if it were a skin
      // temperature. `temp_ch2` / `temp_ch3` is the channel index and nothing
      // else. If they turn out to be die or battery temperature they are not
      // body signals and stay unread — persisting them claims NOTHING, which
      // is the entire point of the column. Assume dual-heat-flux core temp is
      // UNAVAILABLE: that method needs two characterised sensors and a known
      // thermal resistance, and we have neither.
      'temp_ch2_c': 'REAL',
      'temp_ch3_c': 'REAL',
      // The band's own per-second signal-quality figure (log-variance, f32).
      // Its scale is the band's, so it can only ever be a WITHIN-NIGHT rank or
      // a weight — never a percentage, never a bar, never "HRV confidence 82%".
      'signal_quality_logvar': 'REAL',
      // MT-12's last channel: the band's own gravity-removed motion magnitude
      // for this second (f32 g). Named for what protocol says it is and
      // nothing more. It is NOT our ENMO — we do not know the band's window,
      // filter or statistic — so it may not be substituted for one, and
      // nothing reads it. Same contract as the two temp channels: persisting
      // claims nothing, and that is what makes it possible to find out later
      // whether it agrees with the ENMO we compute over the same seconds.
      //
      // Not a ladder rung. `_ensureDecodedOneHzBandFields` runs from
      // `_createDecodedStore`, which `_repairOpenSchema` calls on EVERY open,
      // so an existing install gets the column for one PRAGMA without
      // spending a schema version other branches are also reaching for.
      'dyn_accel_g': 'REAL',
      // The record's own sub-second, u16 in units of 1/32768 s. BOTH
      // GENERATIONS SEND IT and both decoders have always read it; nothing
      // carried it past the decoder, so every record in this table was pinned
      // to a whole second. Stored as the strap's own ticks, NOT converted to
      // ms: the conversion is lossy and the raw count is what the strap said.
      // See Sample.tsSubsec and beatTimesMs.
      'ts_subsec': 'INTEGER',
      // The band's own coarse wake/sleep code (2 bits: 0 wake, 1 still,
      // 2 sleep, 3 up) — gen5/MG, and gen4 v24 records (inner[80] bits 4-5).
      // Null on records that do not carry it.
      //
      // AN ENVELOPE, NOT A STAGE, and the column may only ever be read as one:
      // deep, light and REM all read `sleep`, and it lags true onset by ~10
      // minutes. It cannot improve a hypnogram and must never be written into
      // one. Its value is that it is an OUTSIDE OPINION on a staging pipeline
      // that is otherwise single-source — the disagreement between our sleep
      // window and the band's is a thing this app currently cannot even see.
      // Stored as the raw code rather than a name: a name freezes a meaning.
      // See Sample.bandSleepState for the evidence that it varies and means
      // what it says.
      'band_sleep_state': 'INTEGER',
      // A wearable's OWN RMSSD (ms) and breathing-rate (breaths/min)
      // readings, as raw timestamped samples ([NeutralSample.deviceRmssdMs]).
      // Policy exception PE-1: read ONLY by device_night_samples.dart, for an
      // admitted family. Nullable, no default: a row without one did not
      // report it.
      'dev_rmssd_ms': 'REAL',
      'dev_resp_brpm': 'REAL',
    };
    final have = await _columnsOf(db, 'decoded_onehz');
    if (have.isEmpty) return; // table not created yet — the DDL carries them
    for (final e in cols.entries) {
      if (have.contains(e.key)) continue;
      await _addColumnIfMissing(db, 'decoded_onehz', e.key, e.value);
    }
  }

  /// v41: `device_family` — WHICH STRAP MEASURED THIS ROW.
  ///
  /// Stamped AT INGEST from the link that produced it (`ble_engine` pins the
  /// generation at service discovery), because that is the only moment anyone
  /// actually knows. It is never inferred from the data afterwards and never
  /// backfilled with a guess: a gen4 skin-temp ADC count and a gen5 centi-°C
  /// reading share `decoded_onehz`'s columns, so a wrong stamp is worse than no
  /// stamp. Existing rows — and anything imported, which came from no link at
  /// all — read NULL, meaning UNKNOWN PROVENANCE, which readers must treat as
  /// its own case (analytics: `calibrationFor` → null → refuse) rather than as
  /// gen4.
  ///
  /// Nullable TEXT, no DEFAULT, ever: a default would turn "we don't know" into
  /// a claim about the sensor.
  static Future<void> _ensureDeviceFamilyColumns(Database db) async {
    for (final t in const ['decoded_onehz', 'decoded_rr', 'sessions']) {
      await _addColumnIfMissing(db, t, 'device_family', 'TEXT');
    }
  }

  /// v43: `source` — WHICH SENSOR PRODUCED THIS ROW, as distinct from which
  /// strap generation ([_ensureDeviceFamilyColumns]).
  ///
  /// NULL means the band — every row ever written before this column existed,
  /// every import, every raw replay, and every byte the WHOOP link will ever
  /// deliver. A non-NULL value means a peripheral that is NOT the band (today:
  /// a standard Bluetooth heart-rate sensor, `0x180D`).
  ///
  /// This lands BEFORE the first 0x180D byte does, and it exists for exactly
  /// one reason: resting HR from a chest strap and resting HR from wrist PPG
  /// differ SYSTEMATICALLY. Quietly folding both into one baseline puts a step
  /// change into every long-horizon number the app keeps, which surfaces to the
  /// user as readiness reading wrong with no visible cause and no way to find
  /// it. So every read that feeds a baseline, a derive page or the data edge
  /// filters on provenance, and the filter is in place while the answer is
  /// still trivially "all of them".
  ///
  /// THE COLUMN IS AN ADMISSION FLAG, NOT A PROVENANCE ID — see the
  /// SUBSTRATE ADMISSION block at the top of this file, which states the
  /// non-overlap rule for all three provenance columns and owns the two SQL
  /// fragments ([derivableSourceSql], [kPrimaryBandSourceSql]) that every
  /// reader must use instead of writing the predicate by hand.
  ///
  /// Nullable TEXT, no DEFAULT: the same reason `device_family` has none.
  static Future<void> _ensureSourceColumns(Database db) async {
    for (final t in const ['decoded_onehz', 'decoded_rr']) {
      await _addColumnIfMissing(db, t, 'source', 'TEXT');
    }
  }

  /// `decoded_rr.beat_ts_ms` — where the beat actually was, beside the
  /// whole-second `rr_ts_ms` rather than instead of it. NULL on every row
  /// written before this column existed, and that NULL is the honest value: the
  /// sub-second it is built from was never stored and the frames it could be
  /// re-read from are pruned. See [beatTimesMs].
  ///
  /// Not a ladder rung, same as `dyn_accel_g`: `_ensureDecodedStore` runs from
  /// `_repairOpenSchema` on every open, so an existing install gets the column
  /// for one PRAGMA without spending a schema version.
  static Future<void> _ensureBeatTimeColumn(Database db) =>
      _addColumnIfMissing(db, 'decoded_rr', 'beat_ts_ms', 'INTEGER');


  /// v46: retire what v34 banked into `on_wrist` / `hr_valid`, and any
  /// `skin_temp_c` that is really the sensor's unavailable sentinel.
  ///
  /// v34 filled `on_wrist` from gen5 v18 body 60 bits 0-1 and `hr_valid` from
  /// body 15 bit7. Both readings are disproven: bits 0-1 are the primary-flags
  /// bit-8 snapshot (not wear), and bit7 toggles ~50/50 independently of HR
  /// presence across 1,587,671 retained records (not validity). `skin_temp_c`
  /// could likewise hold the AS6221 -50.00 °C unavailable/error code, which is
  /// not a temperature. The writer stopped emitting all three
  /// (`sampleFromGen5Historical`); this clears what it already stored, so no
  /// future reader can pick up a confident answer the data never supported.
  ///
  /// DDL-NEUTRAL on purpose: the columns stay, nullable, exactly as v34 created
  /// them, so a fresh install and an upgraded one still end at the same schema
  /// (the fields remain the right shape should an honest source ever appear).
  /// Idempotent — a second run matches no rows. Cheap enough for the iOS
  /// open-database watchdog: `decoded_onehz` is bounded by `rawRetentionDays`,
  /// this is one scan, and it writes only the rows that carry a value.
  static Future<void> _retireDisprovenOneHzColumns(Database db) async {
    final have = await _columnsOf(db, 'decoded_onehz');
    // Pre-v34 tables never had the columns; nothing to retire.
    if (!have.contains('on_wrist')) return;
    await db.execute(
      'UPDATE decoded_onehz SET '
      'on_wrist = NULL, '
      'hr_valid = NULL, '
      'skin_temp_c = CASE WHEN skin_temp_c <= -49.995 THEN NULL '
      'ELSE skin_temp_c END '
      'WHERE on_wrist IS NOT NULL OR hr_valid IS NOT NULL '
      'OR skin_temp_c <= -49.995',
    );
  }

  static Future<void> _ensureDayResultSkippedColumn(Database db) =>
      _addColumnIfMissing(
        db,
        'day_result',
        'skipped',
        'INTEGER NOT NULL DEFAULT 0',
      );

  static Future<void> _ensureDayResultPartialColumn(Database db) =>
      _addColumnIfMissing(
        db,
        'day_result',
        'partial',
        'INTEGER NOT NULL DEFAULT 0',
      );

  // ── STRESS NOTES ───────────────────────────────────────────────────────────
  /// What the user said about one stressed stretch of a day. Keyed by where
  /// the stretch starts; `tags_json` holds stable keys, never display text.
  static Future<void> _createStressNote(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS stress_note (
        start_sec INTEGER PRIMARY KEY,
        end_sec INTEGER NOT NULL,
        date TEXT NOT NULL,
        mood INTEGER,
        tags_json TEXT NOT NULL DEFAULT '[]',
        updated_at INTEGER NOT NULL
      )
    ''');
  }

  /// Save the note on [startSec]..[endSec]; nothing said clears it. A note
  /// that overlaps the stretch is this same note, its stretch redrawn.
  static Future<void> putStressNote({
    required int startSec,
    required int endSec,
    required String date,
    int? mood,
    List<String> tags = const [],
  }) async {
    final db = await instance;
    await db.transaction((txn) async {
      await txn.delete('stress_note',
          where: 'end_sec > ? AND start_sec < ?',
          whereArgs: [startSec, endSec]);
      if (mood == null && tags.isEmpty) return;
      await txn.insert('stress_note', {
        'start_sec': startSec,
        'end_sec': endSec,
        'date': date,
        'mood': mood,
        'tags_json': jsonEncode(tags),
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      });
    });
  }

  static Future<List<Map<String, dynamic>>> stressNotesSince(
          String date) async =>
      (await instance).query('stress_note',
          where: 'date >= ?', whereArgs: [date], orderBy: 'start_sec');

  /// `(day_id, daytime_beats, sleep periods)`, the last two as JSON text, of the
  /// newest [limit] served days, oldest first. Extracted in SQLite so no whole bundle crosses the channel.
  static Future<List<(String, String?, String?)>> recentDaytimeBeats(int limit) async {
    final db = await instance;
    if (!await hasJson1(db)) {
      final rows = await db.rawQuery(
        'SELECT r.day_id, r.payload_json FROM day_result r '
        '$_servedNewestDaysJoin ORDER BY r.day_id',
        [limit],
      );
      final payloads = [for (final r in rows) r['payload_json']];
      final beats = await Isolate.run(
          () => [for (final p in payloads) daytimeBeatsOf(p)]);
      return [
        for (var i = 0; i < rows.length; i++)
          (rows[i]['day_id'] as String, beats[i].$1, beats[i].$2),
      ];
    }
    final rows = await db.rawQuery(
      'SELECT r.day_id, CASE WHEN json_valid(r.payload_json) THEN '
      "json_extract(r.payload_json, '\$.daytime_beats') END AS beats, "
      'CASE WHEN json_valid(r.payload_json) THEN '
      "json_extract(r.payload_json, '\$.sleep_periods.periods') END AS periods "
      'FROM day_result r $_servedNewestDaysJoin ORDER BY r.day_id',
      [limit],
    );
    return [
      for (final r in rows)
        (
          r['day_id'] as String,
          r['beats'] as String?,
          r['periods'] as String?,
        ),
    ];
  }

  // ── MENSTRUAL SYMPTOM LOG ──────────────────────────────────────────────────
  static Future<void> _createCycleSymptom(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS cycle_symptom (
        date TEXT PRIMARY KEY,
        symptoms_json TEXT NOT NULL,
        note TEXT,
        updated_at INTEGER,
        bleeding TEXT
      )
    ''');
    await _addColumnIfMissing(db, 'cycle_symptom', 'bleeding', 'TEXT');
  }

  /// Her periods, one row per start (`kind` 'start'). `end_date` only when she
  /// said when it ended; `after_gap` when a pause or a missed period came
  /// before it. Imported sheets may also hold 'end' rows.
  static Future<void> _createCycleLog(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS cycle_log (
        date TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        note TEXT,
        end_date TEXT,
        after_gap INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await _addColumnIfMissing(db, 'cycle_log', 'end_date', 'TEXT');
    await _addColumnIfMissing(
        db, 'cycle_log', 'after_gap', 'INTEGER NOT NULL DEFAULT 0');
  }

  /// Flip one symptom on [date] against what is STORED, inside one
  /// transaction. The screen used to toggle against its last loaded snapshot
  /// and hand the whole list to be saved; a second chip tapped before
  /// the reload landed was computed from the same snapshot, and its REPLACE
  /// wiped the first. It also passed no note, so every tap erased the day's
  /// note. Returns the list now stored.
  static Future<List<String>> toggleCycleSymptom(
    String date,
    String symptom,
  ) async {
    final db = await instance;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'cycle_symptom',
        columns: ['symptoms_json', 'note', 'bleeding'],
        where: 'date = ?',
        whereArgs: [date],
        limit: 1,
      );
      final row = rows.isEmpty ? null : rows.first;
      final now = <String>[];
      final raw = row?['symptoms_json'];
      if (raw is String) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is List) now.addAll(decoded.whereType<String>());
        } catch (_) {
          // A corrupt list is treated as empty rather than blocking the tap.
        }
      }
      final note = row?['note'] as String?;
      now.contains(symptom) ? now.remove(symptom) : now.add(symptom);
      final bleeding = row?['bleeding'] as String?;
      if (now.isEmpty && (note == null || note.isEmpty) && bleeding == null) {
        await txn.delete('cycle_symptom', where: 'date = ?', whereArgs: [date]);
      } else {
        await txn.insert('cycle_symptom', {
          'date': date,
          'symptoms_json': jsonEncode(now),
          'note': note,
          'bleeding': bleeding,
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      return now;
    });
  }

  /// All symptom rows (newest first): {date, symptoms_json, note, bleeding}.
  static Future<List<Map<String, dynamic>>> cycleSymptoms() async {
    final db = await instance;
    return db.query('cycle_symptom', orderBy: 'date DESC');
  }

  // ── RESUMABLE-SYNC CURSOR (durable KV) ──────────────────────────────────────
  // A tiny key→value store for sync bookkeeping that must survive process death.
  // Keys we use (durable resumable-sync cursor semantics):
  //   strap_trim       — hex of the last ACKed HISTORY_END 8-byte token
  //   counter_hw       — highest record `counter` we have durably persisted
  //   rec_ts_hw        — highest record `rec_ts` (epoch sec) durably persisted
  //   data_range_lo/hi — strap's own oldest/newest banked record unix (GET_DATA_RANGE)
  // The "safe-trim invariant" is: persist decoded+raw → persist this cursor →
  // ACK with-response. The band only trims its flash once the ACK is link-layer
  // confirmed, so a crash anywhere before the ACK re-delivers the batch.
  static Future<void> _createSyncCursor(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_cursor (
        name TEXT PRIMARY KEY,
        value TEXT,
        updated_at INTEGER NOT NULL
      )
    ''');
  }

  // ── SLEEP OVERRIDE (manual / confirmed sleep windows) ───────────────────────
  // The user's word on when they slept — either typed in manually (Approach 1)
  // or a confirmation of the HR-led fallback's proposal (Approach 2). Stored
  // SEPARATELY from the derived day_result so it survives finalization AND any
  // kAlgoVersion bump: the engine re-applies it on every derive of that day.
  //   source: 'manual'    — user typed the times
  //           'confirmed' — user accepted the fallback's proposed window
  // Times are epoch SECONDS (phone clock; raw rec_ts is SET_CLOCK'd to match).
  /// The cross-isolate fire-once claim ledger for notification dedupeKeys.
  ///
  /// SharedPreferences CANNOT enforce fire-once across isolates, however fresh
  /// its reads: a check and a record are two independent operations, so the
  /// foreground derive isolate and the WorkManager background derive isolate
  /// can both read "not fired" before either writes, and both alert. SQLite
  /// can: `INSERT OR IGNORE` against a PRIMARY KEY is ONE atomic statement, and
  /// writers are serialised (a single native handle per process, and SQLite's
  /// own write lock across handles), so for a given key exactly one caller ever
  /// observes `changes() == 1`. That caller owns the fire; everyone else backs
  /// off. See [claimNotifFired] and lib/notify/fired_keys.dart.
  static Future<void> _createNotifFired(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS notif_fired (
        key TEXT PRIMARY KEY,
        fired_at INTEGER NOT NULL
      )
    ''');
  }

  /// The cross-isolate OS-notification-id slot allocator (see
  /// [claimNotifSlot] and lib/notify/notification_ids.dart).
  ///
  /// Same root cause as [_createNotifFired]: SharedPreferences' read-then-write
  /// has no atomicity across isolates, so two derivation isolates allocating a
  /// slot for two different dedupeKeys in the same category band at nearly the
  /// same instant can both read the same free candidate and both write it,
  /// producing the same OS notification id and silently dropping one alert.
  /// The UNIQUE index on `(category, slot)` is what makes an allocation
  /// atomic: `INSERT OR IGNORE` either claims the slot or fails, there is no
  /// window where two writers both believe they own it.
  static Future<void> _createNotifSlots(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS notif_slots (
        category TEXT NOT NULL,
        dedupe_key TEXT NOT NULL,
        slot INTEGER NOT NULL,
        PRIMARY KEY (category, dedupe_key)
      )
    ''');
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_notif_slots_owner '
      'ON notif_slots(category, slot)',
    );
  }

  /// Atomically claim [key] for a one-time OS notification fire.
  ///
  /// Returns true iff THIS caller won the claim (the row did not exist and we
  /// inserted it). A concurrent claimant — in this isolate or the other
  /// derivation isolate — gets false and MUST NOT present.
  ///
  /// Throws if the claim can't be decided, deliberately: the caller falls back
  /// to the best-effort store rather than treating an unusable DB as "already
  /// fired", which would silently swallow every notification on the device.
  static Future<bool> claimNotifFired(String key, {int? firedAtMs}) async {
    final now = firedAtMs ?? DateTime.now().millisecondsSinceEpoch;
    final won = await _guardedWrite<bool>((db) async {
      return db.transaction<bool>((txn) async {
        await txn.rawInsert(
          'INSERT OR IGNORE INTO notif_fired(key, fired_at) VALUES(?, ?)',
          [key, now],
        );
        // changes() reports rows touched by the statement just executed on this
        // connection; inside the transaction that is unambiguously our INSERT.
        final n = Sqflite.firstIntValue(await txn.rawQuery('SELECT changes()'));
        return n == 1;
      });
    });
    if (won == null) throw StateError('notif_fired: claim undecided');
    return won;
  }

  /// Give back a claim taken by [claimNotifFired] — used when the present did
  /// NOT actually happen (permission denied, OS error), so a later attempt can
  /// still fire. Best-effort: never throws into the notification path.
  static Future<void> releaseNotifFired(String key) async {
    await _guardedWrite<int>(
      (db) => db.delete('notif_fired', where: 'key = ?', whereArgs: [key]),
      bestEffort: true,
    );
  }

  /// Whether [key] has already been claimed (read-only; does not claim).
  static Future<bool> notifFiredExists(String key) async {
    final db = await instance;
    final rows = await db.query(
      'notif_fired',
      columns: ['key'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Atomically get-or-allocate the OS notification id slot for
  /// `(category, dedupeKey)`. Returns the existing slot if one is already
  /// owned; otherwise probes `bandSize` candidates starting at [startAt] and
  /// claims the first free one via `INSERT OR IGNORE` against the
  /// `(category, slot)` UNIQUE index. [startAt] is only a hint for where to
  /// start probing; correctness comes from the UNIQUE index, not from it
  /// being fresh — a stale hint just means a few wasted probes, never a
  /// collision.
  ///
  /// Throws if the claim can't be decided — same contract as
  /// [claimNotifFired] — so the caller falls back to the best-effort
  /// SharedPreferences scheme rather than silently misallocating.
  static Future<int> claimNotifSlot(
    String category,
    String dedupeKey, {
    required int startAt,
    required int bandSize,
    int maxProbes = 1024,
  }) async {
    if (bandSize <= 0) throw ArgumentError('bandSize must be > 0');
    // maxProbes beyond bandSize can only re-probe candidates already tried
    // (the modulo wraps), so cap it — this also bounds the DB round-trips a
    // single transaction can make.
    final probes = maxProbes < bandSize ? maxProbes : bandSize;
    final start = startAt % bandSize;
    final slot = await _guardedWrite<int>((db) async {
      return db.transaction<int>((txn) async {
        final existing = await txn.query(
          'notif_slots',
          columns: ['slot'],
          where: 'category = ? AND dedupe_key = ?',
          whereArgs: [category, dedupeKey],
          limit: 1,
        );
        if (existing.isNotEmpty) return existing.first['slot'] as int;

        for (var i = 0; i < probes; i++) {
          final candidate = (start + i) % bandSize;
          await txn.rawInsert(
            'INSERT OR IGNORE INTO notif_slots(category, dedupe_key, slot) '
            'VALUES(?, ?, ?)',
            [category, dedupeKey, candidate],
          );
          final n =
              Sqflite.firstIntValue(await txn.rawQuery('SELECT changes()'));
          if (n == 1) return candidate;
        }
        throw StateError('notif_slots: no free slot within $probes probes');
      });
    });
    if (slot == null) throw StateError('notif_slots: claim undecided');
    return slot;
  }

  /// Seed claims for [keys] without taking ownership — used once to carry the
  /// legacy SharedPreferences fired-key list over, so keys that already fired
  /// under the old store don't re-fire on the upgrade.
  static Future<void> seedNotifFired(
    Iterable<String> keys, {
    int? firedAtMs,
  }) async {
    if (keys.isEmpty) return;
    final now = firedAtMs ?? DateTime.now().millisecondsSinceEpoch;
    await _guardedWrite<void>((db) async {
      final batch = db.batch();
      for (final k in keys) {
        batch.rawInsert(
          'INSERT OR IGNORE INTO notif_fired(key, fired_at) VALUES(?, ?)',
          [k, now],
        );
      }
      await batch.commit(noResult: true);
    }, bestEffort: true);
  }

  /// Drop dated claims whose leading "YYYY-MM-DD" is before [cutoffDate].
  ///
  /// Undated keys (e.g. `alarm_fired:<epoch>`) are left alone: they have no day
  /// to expire against, and they're rare enough to be self-limiting. Matches
  /// the retention semantics of the SharedPreferences fallback exactly.
  ///
  /// [keep] is the key being emitted right now: its slot row survives, so a
  /// backfilled event with an old date keeps its OS id and a repeat replaces
  /// the first notification instead of stacking (same exemption as
  /// NotificationIds._prune). Freed slots are only reusable after the 100k
  /// band wraps, so a stale in-memory memo in another isolate can't collide
  /// in practice.
  static Future<void> pruneNotifFired(String cutoffDate, {String? keep}) async {
    const date = "'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'";
    // same expiry rule for the claim table and the slot allocator, so the
    // slot rows get freed on the same schedule as the prefs mirror.
    String expired(String c) =>
        "(substr($c, 1, 10) GLOB $date AND substr($c, 1, 10) < ?) "
        // The morning briefing's guards carry their date after a fixed prefix
        // (FiredKeyStore.datedAfterPrefixes): 24 and 19 characters long.
        "OR ($c GLOB 'morning_brief_announced:*' "
        "AND substr($c, 25, 10) GLOB $date AND substr($c, 25, 10) < ?) "
        "OR ($c GLOB 'morning_brief_slot:*' "
        "AND substr($c, 20, 10) GLOB $date AND substr($c, 20, 10) < ?)";
    final args = [cutoffDate, cutoffDate, cutoffDate];
    await _guardedWrite<int>(
      (db) => db.transaction<int>((txn) async {
        await txn.rawDelete(
            'DELETE FROM notif_slots WHERE (${expired('dedupe_key')}) '
            'AND dedupe_key IS NOT ?',
            [...args, keep]);
        return txn.rawDelete(
            'DELETE FROM notif_fired WHERE ${expired('key')}', args);
      }),
      bestEffort: true,
    );
  }

  /// Delete every claim whose key starts with [prefix]. See
  /// [FiredKeyStore.releasePrefix].
  static Future<void> releaseNotifFiredPrefix(String prefix) async {
    await _guardedWrite<int>(
      (db) => db.rawDelete(
        'DELETE FROM notif_fired WHERE substr(key, 1, ?) = ?',
        [prefix.length, prefix],
      ),
      bestEffort: true,
    );
  }

  // ── alarm_schedule — the weekly wake-alarm schedule ─────────────────────

  static Future<void> _createAlarmSchedule(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS alarm_schedule (
        weekday INTEGER NOT NULL,
        hour    INTEGER NOT NULL,
        minute  INTEGER NOT NULL,
        enabled INTEGER NOT NULL DEFAULT 1,
        smart_window_minutes INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (weekday)
      )
    ''');
  }

  /// Every configured weekday row, in no particular order — callers that care
  /// about weekday order (the UI, [nextAlarmOccurrence]) sort/fill it
  /// themselves. A weekday absent from this list has never been configured;
  /// it is NOT the same as a row with `enabled = 0`, and callers must not
  /// collapse the two (see `AlarmScheduleEntry` / `fillDefaultAlarmSchedule`
  /// in state/alarm_schedule.dart, which is where that distinction is made).
  static Future<List<Map<String, Object?>>> alarmScheduleRows() async {
    final db = await instance;
    return db.query('alarm_schedule');
  }

  // ── alarms — unified repeating + one-time band alarms ───────────────────
  // Additive table on the every-open repair path (no schemaVersion bump —
  // see _createImportedWorkout above). Replaces the 7-slot alarm_schedule +
  // SharedPreferences alarm_once split so users can create multiple alarms,
  // pick multiple weekdays in one rule, or add specific one-time alarms.
  static Future<void> _createAlarms(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS alarms (
        id                   TEXT PRIMARY KEY,
        hour                 INTEGER NOT NULL,
        minute               INTEGER NOT NULL,
        weekdays_mask        INTEGER NOT NULL DEFAULT 0,
        once_date            TEXT,
        label                TEXT NOT NULL DEFAULT '',
        enabled              INTEGER NOT NULL DEFAULT 1,
        smart_window_minutes INTEGER NOT NULL DEFAULT 0,
        updated_at           INTEGER NOT NULL DEFAULT 0
      )
    ''');
  }

  static Future<List<Map<String, Object?>>> alarmRows() async {
    final db = await instance;
    return db.query('alarms', orderBy: 'hour ASC, minute ASC, id ASC');
  }

  static Future<Map<String, Object?>?> alarmRow(String id) async {
    final db = await instance;
    final rows = await db.query(
      'alarms',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.single;
  }

  static const String _kAlarmDeletedPrefix = 'alarm_deleted:';
  static const String _kAlarmDeletedWeekdaysCursor =
      'alarm_deleted_weekdays_mask';

  static DateTime? _parseOneTimeAlarmInstant(
    String? onceDate,
    int hour,
    int minute,
  ) {
    if (onceDate == null || onceDate.length != 10) return null;
    final parts = onceDate.split('-');
    if (parts.length != 3) return null;
    final y = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    final d = int.tryParse(parts[2]);
    if (y == null || m == null || d == null) return null;
    final day = DateTime(y, m, d);
    if (day.year != y || day.month != m || day.day != d) return null;
    return DateTime(y, m, d, hour, minute);
  }

  static const alarmSnapshot = 'alarm_legacy_snapshot_v1';
  static const alarmPendingMirror = 'alarm_legacy_pending_v1';

  static Future<T> alarmTransaction<T>(
    int generation,
    Future<T> Function(Transaction) action,
  ) => _withCommitGate(() async {
    _refuseAfterReset(generation);
    final db = await instance;
    return db.transaction(action);
  });

  static Future<void> _updateDeletedWeekdays(
    Transaction txn, {
    int addMask = 0,
    int clearMask = 0,
  }) async {
    if (addMask == 0 && clearMask == 0) return;
    final cur = await txn.query(
      'sync_cursor',
      columns: ['value'],
      where: 'name = ?',
      whereArgs: [_kAlarmDeletedWeekdaysCursor],
      limit: 1,
    );
    final prev =
        cur.isEmpty ? 0 : (int.tryParse('${cur.single['value']}') ?? 0);
    final next = (prev | addMask) & ~clearMask;
    if (next == prev) return;
    if (next == 0) {
      await txn.delete(
        'sync_cursor',
        where: 'name = ?',
        whereArgs: [_kAlarmDeletedWeekdaysCursor],
      );
    } else {
      await setCursor(_kAlarmDeletedWeekdaysCursor, '$next', txn: txn);
    }
  }

  /// The upsert itself, so a caller already inside a transaction can run it
  /// with its other writes (also clears the alarm's delete tombstones).
  static Future<void> upsertAlarmInTransaction(
    Transaction txn,
    Map<String, Object?> row,
  ) async {
    await txn.insert(
      'alarms',
      row,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    final id = row['id'] as String?;
    if (id != null && id.isNotEmpty) {
      await txn.delete(
        'sync_cursor',
        where: 'name = ?',
        whereArgs: ['$_kAlarmDeletedPrefix$id'],
      );
    }
    final mask = ((row['weekdays_mask'] as num?)?.toInt() ?? 0) & 0x7F;
    if (mask != 0) {
      await _updateDeletedWeekdays(txn, clearMask: mask);
    }
  }

  static Future<void> upsertAlarm(
    Map<String, Object?> row, {
    Map<String, Object?>? splitRemainder,
    int? resetGeneration,
  }) async {
    Future<void> write() async {
      final db = await instance;
      await db.transaction((txn) async {
        final ids = {
          if (row['id'] is String && (row['id'] as String).isNotEmpty)
            row['id'] as String,
          if (splitRemainder?['id'] is String &&
              (splitRemainder!['id'] as String).isNotEmpty)
            splitRemainder['id'] as String,
        };
        var prevMask = 0;
        for (final id in ids) {
          final existing = await txn.query(
            'alarms',
            columns: ['weekdays_mask'],
            where: 'id = ?',
            whereArgs: [id],
            limit: 1,
          );
          if (existing.isNotEmpty) {
            prevMask |=
                ((existing.single['weekdays_mask'] as num?)?.toInt() ?? 0) &
                    0x7F;
          }
        }
        if (splitRemainder != null) {
          await upsertAlarmInTransaction(txn, splitRemainder);
        }
        await upsertAlarmInTransaction(txn, row);
        final nextMask =
            (((row['weekdays_mask'] as num?)?.toInt() ?? 0) |
                    ((splitRemainder?['weekdays_mask'] as num?)?.toInt() ??
                        0)) &
                0x7F;
        final removedMask = prevMask & ~nextMask;
        if (removedMask != 0) {
          await _updateDeletedWeekdays(txn, addMask: removedMask);
        }
        await setCursor('alarms_migrated_v1', '1', txn: txn);
      });
    }
    if (resetGeneration == null) return write();
    return _withCommitGate(() {
      _refuseAfterReset(resetGeneration);
      return write();
    });
  }

  static Future<void> deleteAlarmInTransaction(
    Transaction txn,
    String id, {
    required int deletedAtMs,
    bool recordTombstone = true,
  }) async {
    var deletedMask = 0;
    if (recordTombstone) {
      final existing = await txn.query(
        'alarms',
        columns: ['weekdays_mask'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        deletedMask =
            ((existing.single['weekdays_mask'] as num?)?.toInt() ?? 0) & 0x7F;
      }
    }
    await txn.delete('alarms', where: 'id = ?', whereArgs: [id]);
    if (!recordTombstone) return;
    await setCursor('$_kAlarmDeletedPrefix$id', '$deletedAtMs', txn: txn);
    if (deletedMask != 0) {
      await _updateDeletedWeekdays(txn, addMask: deletedMask);
    }
  }

  static Future<void> _deleteAlarmImpl(
    String id, {
    required int deletedAtMs,
    required bool recordTombstone,
  }) async {
    final db = await instance;
    await db.transaction((txn) => deleteAlarmInTransaction(
          txn,
          id,
          deletedAtMs: deletedAtMs,
          recordTombstone: recordTombstone,
        ));
  }

  static Future<void> deleteAlarm(
    String id, {
    int? deletedAtMs,
    bool recordTombstone = true,
    int? resetGeneration,
  }) {
    final ts = deletedAtMs ?? DateTime.now().millisecondsSinceEpoch;
    if (resetGeneration == null) {
      return _deleteAlarmImpl(
        id,
        deletedAtMs: ts,
        recordTombstone: recordTombstone,
      );
    }
    return _withCommitGate(() {
      _refuseAfterReset(resetGeneration);
      return _deleteAlarmImpl(
        id,
        deletedAtMs: ts,
        recordTombstone: recordTombstone,
      );
    });
  }

  static Future<void> _setAllAlarmsEnabledImpl(
    bool enabled, {
    required int updatedAtMs,
  }) async {
    final db = await instance;
    await db.update(
      'alarms',
      {'enabled': enabled ? 1 : 0, 'updated_at': updatedAtMs},
    );
  }

  static Future<void> setAllAlarmsEnabled(
    bool enabled, {
    required int updatedAtMs,
    int? resetGeneration,
  }) {
    if (resetGeneration == null) {
      return _setAllAlarmsEnabledImpl(enabled, updatedAtMs: updatedAtMs);
    }
    return _withCommitGate(() {
      _refuseAfterReset(resetGeneration);
      return _setAllAlarmsEnabledImpl(enabled, updatedAtMs: updatedAtMs);
    });
  }

  static Future<void> clearAlarms() async {
    final db = await instance;
    await db.transaction((txn) async {
      await txn.delete('alarms');
      await txn.delete('alarm_schedule');
      await txn.delete('sync_cursor', where: 'name = ?', whereArgs: [alarmSnapshot]);
      await txn.delete('sync_cursor', where: 'name = ?', whereArgs: [alarmPendingMirror]);
    });
  }

  /// Atomically disable enabled one-time alarms whose scheduled local instant
  /// is at or before [now]. Evaluates each enabled one-time row's constructed
  /// local [DateTime] inside one transaction so skipped spring-forward DST
  /// times (e.g. 02:30 → 03:30) and [preserveArmedEpoch] compare against the
  /// exact epoch the scheduler armed, while conditional `UPDATE` keeps
  /// concurrent edits or deletions intact.
  static Future<int> _disableSpentOneTimeAlarmsImpl(
    DateTime now, {
    int? preserveArmedEpoch,
  }) async {
    final db = await instance;
    final stamp = now.millisecondsSinceEpoch;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'alarms',
        columns: ['id', 'once_date', 'hour', 'minute', 'updated_at'],
        where: 'enabled != 0 AND (weekdays_mask & 127) = 0',
      );
      var disabled = 0;
      for (final r in rows) {
        final id = r['id'] as String?;
        if (id == null) continue;
        final hour = (r['hour'] as num?)?.toInt() ?? 0;
        final minute = (r['minute'] as num?)?.toInt() ?? 0;
        final at = _parseOneTimeAlarmInstant(r['once_date'] as String?, hour, minute);
        if (at != null) {
          if (at.isAfter(now)) continue;
          if (preserveArmedEpoch != null &&
              (at.millisecondsSinceEpoch ~/ 1000) == preserveArmedEpoch) {
            continue;
          }
        }
        final updatedAt = (r['updated_at'] as num?)?.toInt() ?? 0;
        disabled += await txn.rawUpdate(
          '''
          UPDATE alarms
             SET enabled = 0, updated_at = ?
           WHERE id = ?
             AND enabled != 0
             AND (weekdays_mask & 127) = 0
             AND updated_at = ?
          ''',
          [stamp, id, updatedAt],
        );
      }
      return disabled;
    });
  }

  static Future<int> disableSpentOneTimeAlarms(
    DateTime now, {
    int? preserveArmedEpoch,
    int? resetGeneration,
  }) {
    if (resetGeneration == null) {
      return _disableSpentOneTimeAlarmsImpl(
        now,
        preserveArmedEpoch: preserveArmedEpoch,
      );
    }
    return _withCommitGate(() {
      _refuseAfterReset(resetGeneration);
      return _disableSpentOneTimeAlarmsImpl(
        now,
        preserveArmedEpoch: preserveArmedEpoch,
      );
    });
  }

  static Future<void> _replaceLegacyWeekdayImpl({
    required Map<String, Object?> scheduleRow,
    required List<String> deleteAlarmIds,
    required List<Map<String, Object?>> upsertAlarmRows,
  }) async {
    final db = await instance;
    await db.transaction((txn) async {
      await txn.insert(
        'alarm_schedule',
        scheduleRow,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      for (final id in deleteAlarmIds) {
        await txn.delete('alarms', where: 'id = ?', whereArgs: [id]);
      }
      for (final row in upsertAlarmRows) {
        await upsertAlarmInTransaction(txn, row);
      }
      await setCursor('alarms_migrated_v1', '1', txn: txn);
    });
  }

  /// One weekday's legacy slot, the migrated-group edits that keep that
  /// weekday from being represented twice, and its `legacy_wd_*` row, all in
  /// one transaction: a failed write leaves the previous occurrence intact.
  static Future<void> replaceLegacyWeekday({
    required Map<String, Object?> scheduleRow,
    required List<String> deleteAlarmIds,
    required List<Map<String, Object?>> upsertAlarmRows,
    int? resetGeneration,
  }) {
    if (resetGeneration == null) {
      return _replaceLegacyWeekdayImpl(
        scheduleRow: scheduleRow,
        deleteAlarmIds: deleteAlarmIds,
        upsertAlarmRows: upsertAlarmRows,
      );
    }
    return _withCommitGate(() {
      _refuseAfterReset(resetGeneration);
      return _replaceLegacyWeekdayImpl(
        scheduleRow: scheduleRow,
        deleteAlarmIds: deleteAlarmIds,
        upsertAlarmRows: upsertAlarmRows,
      );
    });
  }

  /// Convert imported legacy `alarm_schedule` rows (read from the backup
  /// itself, never from stale destination `alarm_schedule` rows) into `alarms`
  /// when a backup predates the `alarms` table on an already-migrated install.
  /// Respects existing local recurring rules and locally deleted weekdays by
  /// skipping weekdays already covered or deleted, uses content-addressed IDs
  /// so independent backups never collide, and returns the exact number of
  /// newly inserted `alarms` rows.
  static Future<int> _importLegacyScheduleIntoAlarms(
    Database db,
    List<Map<String, Object?>> legacy,
  ) async {
    return db.transaction((txn) async {
      final existing = await txn.query('alarms', columns: ['weekdays_mask']);
      var coveredMask = 0;
      for (final r in existing) {
        coveredMask |= ((r['weekdays_mask'] as num?)?.toInt() ?? 0) & 0x7F;
      }
      final deletedCur = await txn.query(
        'sync_cursor',
        columns: ['value'],
        where: 'name = ?',
        whereArgs: [_kAlarmDeletedWeekdaysCursor],
        limit: 1,
      );
      if (deletedCur.isNotEmpty) {
        coveredMask |=
            (int.tryParse('${deletedCur.single['value']}') ?? 0) & 0x7F;
      }
      final groups = <(int, int, bool, int), int>{};
      for (final r in legacy) {
        final w = (r['weekday'] as num?)?.toInt() ?? -1;
        if (w < 0 || w > 6) continue;
        if (((coveredMask >> w) & 1) == 1) continue;
        final hour = (r['hour'] as num?)?.toInt() ?? 7;
        final minute = (r['minute'] as num?)?.toInt() ?? 0;
        final enabled = ((r['enabled'] as num?)?.toInt() ?? 0) != 0;
        final smart = (r['smart_window_minutes'] as num?)?.toInt() ?? 0;
        if (!enabled && hour == 7 && minute == 0 && smart == 0) continue;
        final key = (hour, minute, enabled, smart);
        groups[key] = (groups[key] ?? 0) | (1 << w);
      }
      if (groups.isEmpty) return 0;
      final before = Sqflite.firstIntValue(
            await txn.rawQuery('SELECT COUNT(*) FROM alarms'),
          ) ??
          0;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      for (final entry in groups.entries) {
        final (hour, minute, enabled, smart) = entry.key;
        final mask = entry.value;
        final hh = hour.toString().padLeft(2, '0');
        final mm = minute.toString().padLeft(2, '0');
        await txn.insert(
          'alarms',
          {
            'id': 'migrated_rec_${mask}_$hh${mm}_s$smart',
            'hour': hour,
            'minute': minute,
            'weekdays_mask': mask,
            'once_date': null,
            'label': '',
            'enabled': enabled ? 1 : 0,
            'smart_window_minutes': smart,
            'updated_at': nowMs,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      final after = Sqflite.firstIntValue(
            await txn.rawQuery('SELECT COUNT(*) FROM alarms'),
          ) ??
          before;
      return after > before ? after - before : 0;
    });
  }

  /// Atomically commit rows migrated from legacy `alarm_schedule` + `alarm_once`
  /// and mark `alarms_migrated_v1` in `sync_cursor` so migration runs at most
  /// once across foreground and headless isolates.
  static Future<void> _commitMigratedAlarmsImpl(
      List<Map<String, Object?>> rows) async {
    final db = await instance;
    await db.transaction((txn) async {
      final done = await txn.query(
        'sync_cursor',
        columns: ['value'],
        where: 'name = ?',
        whereArgs: ['alarms_migrated_v1'],
        limit: 1,
      );
      if (done.isNotEmpty) return;
      for (final row in rows) {
        await txn.insert(
          'alarms',
          row,
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      await setCursor('alarms_migrated_v1', '1', txn: txn);
    });
  }

  static Future<void> commitMigratedAlarms(
    List<Map<String, Object?>> rows, {
    int? resetGeneration,
  }) {
    if (resetGeneration == null) return _commitMigratedAlarmsImpl(rows);
    return _withCommitGate(() {
      _refuseAfterReset(resetGeneration);
      return _commitMigratedAlarmsImpl(rows);
    });
  }

  // ── WHOOP MG ECG ────────────────────────────────────────────────────────────
  // Three tables. `ecg_reading` is one user-initiated Labrador reading — the
  // band-reported result, not a phone-side diagnosis. `ecg_reading_packet` is
  // the accepted R17 window, one row per accepted packet in order, with the
  // exact signed-i16-LE samples as a BLOB (the first BLOB column in this
  // schema — every other payload is hex TEXT; the sample block is the one
  // place a compact binary earns it) plus the exact inner hex, and a
  // placeholder row for the ONE empty segment the official accumulator
  // inserts at a sequence jump. `ecg_raw_packet` is the raw R16 record the
  // band saved and ordinary history later delivered — kept byte-exact, keyed
  // by its bytes, never decoded here.
  //
  // UNITS. start_ts / end_ts / strap_terminal_ts / strap_seconds are SECONDS
  // (epoch or strap); created_at / captured_at are epoch MILLISECONDS — the
  // same split raw_archive / RawRecord already use. `sample_unit` names what
  // the samples are (filtered, input-referred integer microvolts); no lead or
  // polarity is claimed anywhere.
  //
  // NO FOREIGN KEYS: this database never enables PRAGMA foreign_keys, so a
  // REFERENCES clause would be inert. The reading→packet cascade is manual,
  // inside one transaction ([deleteEcgReading]) — the same discipline
  // decoded_onehz/decoded_rr use.
  static Future<void> _createEcgTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS ecg_reading (
        id                    TEXT PRIMARY KEY,
        device_id             TEXT NOT NULL,
        source                TEXT NOT NULL,
        wrist                 TEXT NOT NULL,
        start_ts              INTEGER NOT NULL,
        end_ts                INTEGER NOT NULL,
        strap_terminal_ts     INTEGER,
        strap_terminal_subsec INTEGER,
        result_code           INTEGER NOT NULL,
        category              TEXT NOT NULL,
        avg_hr                INTEGER,
        quality               INTEGER,
        unreadable_mask       INTEGER NOT NULL DEFAULT 0,
        interruptions         INTEGER NOT NULL DEFAULT 0,
        sample_rate_hz        INTEGER NOT NULL DEFAULT 100,
        sample_unit           TEXT NOT NULL DEFAULT 'filtered_input_referred_uv',
        sample_count          INTEGER NOT NULL,
        min_uv                INTEGER,
        max_uv                INTEGER,
        rms_uv                REAL,
        missing_segments      INTEGER NOT NULL DEFAULT 0,
        status                TEXT NOT NULL,
        notes                 TEXT,
        created_at            INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_ecg_reading_start '
      'ON ecg_reading(start_ts DESC)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS ecg_reading_packet (
        reading_id     TEXT NOT NULL,
        ordinal        INTEGER NOT NULL,
        sequence       INTEGER NOT NULL,
        strap_seconds  INTEGER,
        strap_subsec   INTEGER,
        sample_count   INTEGER NOT NULL,
        samples        BLOB NOT NULL,
        inner_hex      TEXT NOT NULL,
        is_placeholder INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (reading_id, ordinal)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS ecg_raw_packet (
        hex           TEXT PRIMARY KEY,
        device_id     TEXT NOT NULL,
        sequence      INTEGER,
        strap_seconds INTEGER,
        strap_subsec  INTEGER,
        captured_at   INTEGER NOT NULL,
        reading_id    TEXT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_ecg_raw_packet_strap '
      'ON ecg_raw_packet(strap_seconds)',
    );
  }

  /// Step calibration: one profile per (device_family, wearing), and the
  /// per-day observations it is fitted from.
  static Future<void> _createStepCalibration(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS step_calibration (
        device_family TEXT NOT NULL,
        wearing       INTEGER NOT NULL,
        factor        REAL NOT NULL,
        n_days        INTEGER NOT NULL,
        version       INTEGER NOT NULL,
        updated_ts    INTEGER NOT NULL,
        PRIMARY KEY (device_family, wearing)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS step_calibration_day (
        day           TEXT NOT NULL,
        device_family TEXT NOT NULL,
        wearing       INTEGER NOT NULL,
        reference_steps INTEGER,
        counter_ticks   INTEGER,
        PRIMARY KEY (day, device_family, wearing)
      )
    ''');
    // Live 100 Hz pedometer calibration — a DIFFERENT model from
    // `step_calibration*` above and deliberately in its own tables.
    //
    // That pair calibrates the gen5 ON-CHIP counter: a multiplicative factor on
    // raw ticks, per (device family, wearing). These calibrate the LIVE 100 Hz
    // pedometer `pedometer()` feeds: a scale per ACTIVITY family (slow / brisk
    // / jog against the wearer's own count, everyday against the phone), with
    // its own version namespace. Sharing a table would let one model overwrite
    // the other's stored value — the same reasoning that keeps
    // `kLiveStepGainVersion` away from `kStepCalibrationVersion`.
    //
    // `live_step_calibration_run` keeps the individual runs, not just the fit,
    // because re-calibrating is meant to REFINE: the estimator is a ratio of
    // sums, so a stored history is what lets a second walk outweigh the first
    // by the steps it carried. Same shape as `step_calibration_day`.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS live_step_calibration (
        category   TEXT NOT NULL,
        gain       REAL NOT NULL,
        n_runs     INTEGER NOT NULL,
        version    INTEGER NOT NULL,
        updated_ts INTEGER NOT NULL,
        PRIMARY KEY (category)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS live_step_calibration_run (
        category       TEXT NOT NULL,
        run_ts         INTEGER NOT NULL,
        reference      TEXT NOT NULL,
        expected_steps INTEGER NOT NULL,
        raw_steps      INTEGER NOT NULL,
        cadence_spm    REAL NOT NULL,
        -- Nullable on purpose: a routine whose caller never measured these
        -- stores NULL rather than a fabricated 0.0, which would be
        -- indistinguishable from a real still reading.
        p2p_g          REAL,
        confidence     REAL,
        -- `kLiveStepCounterVersion` that produced raw_steps. NULL = a row
        -- banked before runs were tagged, i.e. the original counter.
        counter_version INTEGER,
        PRIMARY KEY (category, run_ts)
      )
    ''');
  }

  /// Tag column for calibration runs, and drop the runs and profiles the
  /// current step counter did not produce.
  ///
  /// On the every-open repair path rather than behind a schema version: the
  /// column is additive, and the clear has to run again after a restore, which
  /// can merge an older backup's untagged runs back in. Both tables hold a
  /// handful of rows, so this is cheap.
  ///
  /// Cleared rather than kept-and-ignored because a stale run is not evidence
  /// for anything this build computes, and leaving it would make the
  /// calibration screen count routines that no longer contribute to the fit.
  static Future<void> _ensureLiveStepCalibrationCounterVersion(
    Database db,
  ) async {
    await _addColumnIfMissing(
      db,
      'live_step_calibration_run',
      'counter_version',
      'INTEGER',
    );
    await db.delete(
      'live_step_calibration_run',
      where: 'counter_version IS NULL OR counter_version != ?',
      whereArgs: [kLiveStepCounterVersion],
    );
    await db.delete(
      'live_step_calibration',
      where: 'version IS NULL OR version != ?',
      whereArgs: [kLiveStepGainVersion],
    );
  }

  /// Idempotent by key. NULL reference_steps = the phone did not cover the day.
  static Future<void> putStepCalibrationDay({
    required String day,
    required String deviceFamily,
    required int wearing,
    int? referenceSteps,
    int? counterTicks,
  }) async {
    final db = await instance;
    await db.insert(
      'step_calibration_day',
      {
        'day': day,
        'device_family': deviceFamily,
        'wearing': wearing,
        'reference_steps': referenceSteps,
        'counter_ticks': counterTicks,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Observed days for one (family, wearing) pair, most recent first.
  static Future<List<Map<String, Object?>>> stepCalibrationDays(
    String deviceFamily,
    int wearing, {
    int limit = 30,
  }) async {
    final db = await instance;
    return db.query(
      'step_calibration_day',
      where: 'device_family = ? AND wearing = ?',
      whereArgs: [deviceFamily, wearing],
      orderBy: 'day DESC',
      limit: limit,
    );
  }

  /// Sets `device.wearing` and stamps `wearing_set_ts` only on a real change
  /// (re-picking the same location must not invalidate learned days).
  /// Returns rows updated; 0 means the device row is gone.
  static Future<int> setDeviceWearing(
    int wearing, [
    String id = kPrimaryDeviceId,
  ]) async {
    final db = await instance;
    return db.rawUpdate(
      'UPDATE device SET wearing = ?, wearing_set_ts = '
      'CASE WHEN wearing = ? THEN wearing_set_ts ELSE ? END '
      'WHERE id = ?',
      [
        wearing,
        wearing,
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
        id,
      ],
    );
  }

  /// Carry an EARLIER explicit wearing choice onto a row that has none of its
  /// own (`wearing_set_ts IS NULL`: fresh after a forget/re-pair, or a restore
  /// target nobody has set yet). The stamp is kept, not renewed — the days
  /// before it stay refused exactly as they were. Without this the row's
  /// DEFAULT silently says wrist while the arm profile survives, and wrist
  /// days start learning from arm-worn data.
  static const String _adoptWearingSql =
      'UPDATE device SET wearing = ?, wearing_set_ts = ? '
      'WHERE id = ? AND wearing_set_ts IS NULL';

  /// [executor] includes adoption in the caller's pairing transaction.
  static Future<int> adoptDeviceWearing(
    int wearing,
    int setTs, [
    String id = kPrimaryDeviceId,
    DatabaseExecutor? executor,
  ]) async {
    final db = executor ?? await instance;
    return db.rawUpdate(_adoptWearingSql, [wearing, setTs, id]);
  }

  /// Raw `device.wearing`, null when there is no device row.
  static Future<int?> deviceWearingRaw([String id = kPrimaryDeviceId]) async {
    final row = await deviceRow(id);
    return (row?['wearing'] as num?)?.toInt();
  }

  /// The stored profile for a (family, wearing) pair, or null when none was
  /// learned or the stored version is not this code's.
  static Future<StepCalibrationProfile?> stepCalibrationProfile(
    String deviceFamily,
    int wearing,
  ) async {
    final db = await instance;
    final r = await db.query(
      'step_calibration',
      where: 'device_family = ? AND wearing = ?',
      whereArgs: [deviceFamily, wearing],
      limit: 1,
    );
    if (r.isEmpty) return null;
    final row = r.first;
    final version = (row['version'] as num?)?.toInt() ?? 0;
    if (version != kStepCalibrationVersion) return null;
    return StepCalibrationProfile(
      deviceFamily: deviceFamily,
      wearing: wearing,
      factor: (row['factor'] as num?)?.toDouble() ?? 1.0,
      nDays: (row['n_days'] as num?)?.toInt() ?? 0,
      version: version,
    );
  }

  static Future<void> putStepCalibrationProfile(
    StepCalibrationProfile p,
  ) async {
    final db = await instance;
    await db.insert(
      'step_calibration',
      {
        'device_family': p.deviceFamily,
        'wearing': p.wearing,
        'factor': p.factor,
        'n_days': p.nDays,
        'version': p.version,
        'updated_ts': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // ── live 100 Hz pedometer calibration (per activity family) ───────────────

  /// Admitted calibration runs, newest first. Read back into the pure fit; the
  /// stored rows are the evidence the gain is a ratio of sums over.
  static Future<List<StepCalibrationRun>> liveStepCalibrationRuns({
    DatabaseExecutor? exec,
  }) async {
    final db = exec ?? await instance;
    // Only runs the CURRENT counter scored. The open-time clear removes the
    // rest, but a restore can merge untagged rows in after that ran, and a
    // refit in between must not read them. See [kLiveStepCounterVersion].
    final rows = await db.query(
      'live_step_calibration_run',
      where: 'counter_version = ?',
      whereArgs: [kLiveStepCounterVersion],
      orderBy: 'run_ts DESC',
    );
    final out = <StepCalibrationRun>[];
    for (final r in rows) {
      final category = StepCategory.parse(r['category']);
      // A row whose category or reference this build does not know is SKIPPED,
      // not guessed: attaching a run to the wrong family would corrupt that
      // family's fit with another one's evidence.
      if (category == null) continue;
      final reference = switch (r['reference']) {
        'wearerCount' => StepReference.wearerCount,
        'phonePedometer' => StepReference.phonePedometer,
        _ => null,
      };
      if (reference == null) continue;
      out.add(StepCalibrationRun(
        category: category,
        reference: reference,
        expectedSteps: (r['expected_steps'] as num?)?.toInt() ?? 0,
        rawSteps: (r['raw_steps'] as num?)?.toInt() ?? 0,
        cadenceSpm: (r['cadence_spm'] as num?)?.toDouble() ?? 0,
        // NULL PASSES THROUGH AS NULL. These two columns are nullable precisely
        // so a routine whose caller never measured them stores an ABSENCE — and
        // a `?? 0` here would turn that absence back into a real still reading at
        // the bottom of the scale, which is the fabrication the nullable column
        // exists to prevent. `cadence_spm` above keeps its `?? 0` because it is
        // NOT NULL and 0 there means "no cadence measurable", not a measurement.
        peakToPeakG: (r['p2p_g'] as num?)?.toDouble(),
        confidence: (r['confidence'] as num?)?.toDouble(),
      ));
    }
    return out;
  }

  /// Bank one run. The caller must have admitted it first — a refused run is a
  /// claim about the routine, not evidence, and storing it would let it weigh on
  /// every later refit.
  ///
  /// Idempotent by (category, run_ts): re-banking the same routine replaces its
  /// row rather than counting it twice.
  static Future<void> putLiveStepCalibrationRun(
    StepCalibrationRun r, {
    required int runTs,
    DatabaseExecutor? exec,
  }) async {
    final db = exec ?? await instance;
    await db.insert(
      'live_step_calibration_run',
      {
        'category': r.category.key,
        'run_ts': runTs,
        'reference': switch (r.reference) {
          StepReference.wearerCount => 'wearerCount',
          StepReference.phonePedometer => 'phonePedometer',
        },
        'expected_steps': r.expectedSteps,
        'raw_steps': r.rawSteps,
        'cadence_spm': r.cadenceSpm,
        'p2p_g': r.peakToPeakG,
        'confidence': r.confidence,
        'counter_version': kLiveStepCounterVersion,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Bank one accepted calibration run and refit the family it belongs to.
  ///
  /// ONE call from the calibration screen, because the two writes must not be
  /// performed by hand in two places: a run stored without the profile it
  /// implies — or the reverse — leaves the app correcting with a gain that does
  /// not match the evidence that produced it, and nothing downstream could tell.
  ///
  /// The caller must clear [AppState.invalidateLiveStepCalibration] afterwards,
  /// or a walk already in progress would bank with the previous gain.
  ///
  /// Returns the refitted profile, so the screen can show the wearer the number
  /// their routine just produced instead of a generic acknowledgement.
  static Future<LiveStepGainProfile> bankLiveStepCalibrationRun(
    StepCalibrationRun run, {
    required int runTs,
    DateTime? now,
  }) {
    // SERIALISED, because two routines for the same category banking at once can
    // each read a different history snapshot and write their profiles in the
    // opposite order — leaving the older result in place while the newer run is
    // already durable. One lock rather than one per category: a save is three
    // writes and the contention case is a user tapping two routines, so the
    // simpler invariant is worth more than the parallelism.
    // ONE transaction: a run that is durable without the profile it implies
    // (the refit read or the profile write failing after the insert) would be
    // reported to the wearer as a failed save while later fits quietly used it.
    final chained = _liveStepGainLock.then((_) async {
      final db = await instance;
      return db.transaction((txn) async {
        await putLiveStepCalibrationRun(run, runTs: runTs, exec: txn);
        return refitLiveStepGain(run.category, now: now, exec: txn);
      });
    });
    // The chain must survive this save's own failure, or one bad routine would
    // block every later one.
    _liveStepGainLock = chained.then((_) {}, onError: (_) {});
    return chained;
  }

  /// Serialises calibration saves — see [bankLiveStepCalibrationRun].
  static Future<void> _liveStepGainLock = Future<void>.value();

  /// Recompute and store one family's gain from every admitted run on record.
  ///
  /// Separate from the banking call so a torn state is REPAIRABLE: if a save
  /// ever leaves a run durable without the profile it implies — a process kill
  /// between the two writes, a failed refit — running this again derives the
  /// right answer from the rows, because both sides are idempotent by key and
  /// the fit is a pure function of the stored evidence.
  static Future<LiveStepGainProfile> refitLiveStepGain(
    StepCategory category, {
    DateTime? now,
    DatabaseExecutor? exec,
  }) async {
    final rows = await liveStepCalibrationRuns(exec: exec);
    final profile = estimateLiveStepGain(
      category,
      rows,
      now: now ?? DateTime.now(),
    );
    await putLiveStepGainProfile(profile, exec: exec);
    return profile;
  }

  /// Refit every family that has stored runs. A restore merges the backup's
  /// runs into this phone's and its profile rows over this phone's, so neither
  /// side's stored gain describes the combined evidence until this runs.
  static Future<void> refitAllLiveStepGains({DateTime? now}) {
    final chained = _liveStepGainLock.then((_) async {
      final db = await instance;
      await db.transaction((txn) async {
        final runs = await liveStepCalibrationRuns(exec: txn);
        final categories = {for (final r in runs) r.category};
        for (final c in categories) {
          await putLiveStepGainProfile(
            estimateLiveStepGain(c, runs, now: now ?? DateTime.now()),
            exec: txn,
          );
        }
      });
    });
    _liveStepGainLock = chained.then((_) {}, onError: (_) {});
    return chained;
  }

  /// The stored gain for one family, or null when none was fitted or the stored
  /// version is not this code's. Null means "behave exactly as before" — never
  /// a fabricated 1.0 that hides a mismatch.
  static Future<LiveStepGainProfile?> liveStepGainProfile(
    StepCategory category,
  ) async {
    final db = await instance;
    final rows = await db.query(
      'live_step_calibration',
      where: 'category = ?',
      whereArgs: [category.key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    if ((row['version'] as num?)?.toInt() != kLiveStepGainVersion) return null;
    final gain = (row['gain'] as num?)?.toDouble();
    // The row's own clamp is re-checked here: a hand-edited or restored row must
    // not be able to present a gain the fit would never have produced.
    if (gain == null || !gain.isFinite) return null;
    if (gain < gainFloor(category) || gain > gainCeiling(category)) return null;
    return LiveStepGainProfile(
      version: kLiveStepGainVersion,
      category: category,
      gain: gain,
      nRuns: (row['n_runs'] as num?)?.toInt() ?? 0,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        ((row['updated_ts'] as num?)?.toInt() ?? 0) * 1000,
      ),
    );
  }

  static Future<void> putLiveStepGainProfile(
    LiveStepGainProfile p, {
    DatabaseExecutor? exec,
  }) async {
    final db = exec ?? await instance;
    await db.insert(
      'live_step_calibration',
      {
        'category': p.category.key,
        'gain': p.gain,
        'n_runs': p.nRuns,
        'version': p.version,
        'updated_ts': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Persist one accepted reading and its packets ATOMICALLY. Throws on any
  /// failure (including an id collision — a re-save of the same reading is a
  /// bug, not a merge), and the caller must not present a completed reading
  /// unless this returned. [packets] are inserted in list order as ordinals
  /// 0..n-1; a placeholder packet carries an empty BLOB and empty inner_hex.
  static Future<void> insertEcgReading(
    Map<String, Object?> reading,
    List<Map<String, Object?>> packets,
  ) async {
    final db = await instance;
    await db.transaction((txn) async {
      await txn.insert(
        'ecg_reading',
        reading,
        conflictAlgorithm: ConflictAlgorithm.fail,
      );
      final batch = txn.batch();
      for (var i = 0; i < packets.length; i++) {
        batch.insert(
          'ecg_reading_packet',
          {...packets[i], 'reading_id': reading['id'], 'ordinal': i},
          conflictAlgorithm: ConflictAlgorithm.fail,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  /// Saved readings, newest first, WITHOUT packets.
  static Future<List<Map<String, Object?>>> listEcgReadings({
    int limit = 200,
    int? fromTs,
    int? toTs,
  }) async {
    final db = await instance;
    final where = [if (fromTs != null) 'start_ts >= ?', if (toTs != null) 'start_ts < ?'];
    return db.query('ecg_reading',
        where: where.isEmpty ? null : where.join(' AND '),
        whereArgs: [?fromTs, ?toTs],
        orderBy: 'start_ts DESC',
        limit: limit);
  }

  /// One reading row, or null.
  static Future<Map<String, Object?>?> ecgReading(String id) async {
    final db = await instance;
    final r = await db.query('ecg_reading', where: 'id = ?', whereArgs: [id]);
    return r.isEmpty ? null : r.first;
  }

  /// The accepted packets of [id] in ordinal order (placeholders included).
  static Future<List<Map<String, Object?>>> ecgReadingPackets(
    String id,
  ) async {
    final db = await instance;
    return db.query(
      'ecg_reading_packet',
      where: 'reading_id = ?',
      whereArgs: [id],
      orderBy: 'ordinal ASC',
    );
  }

  /// Delete a reading and ITS packets in one transaction (manual cascade —
  /// see [_createEcgTables]). Raw R16 rows are independent history evidence
  /// and are not deleted with a reading; their association is cleared.
  static Future<void> deleteEcgReading(String id) async {
    final db = await instance;
    await db.transaction((txn) async {
      await txn.delete(
        'ecg_reading_packet',
        where: 'reading_id = ?',
        whereArgs: [id],
      );
      await txn.update(
        'ecg_raw_packet',
        {'reading_id': null},
        where: 'reading_id = ?',
        whereArgs: [id],
      );
      await txn.delete('ecg_reading', where: 'id = ?', whereArgs: [id]);
    });
  }

  /// How many raw R16 records history has recovered (diagnostics).
  static Future<int> ecgRawPacketCount() async {
    final db = await instance;
    final r = await db.rawQuery('SELECT COUNT(*) AS n FROM ecg_raw_packet');
    return (r.first['n'] as num?)?.toInt() ?? 0;
  }

  /// Upsert one weekday's slot. [weekday] is 0=Mon..6=Sun (see
  /// `_createAlarmSchedule`'s doc); out-of-range values are the caller's bug,
  /// not something this layer silently clamps.
  static Future<void> setAlarmScheduleDay({
    required int weekday,
    required int hour,
    required int minute,
    required bool enabled,
    int smartWindowMinutes = 0,
  }) async {
    final db = await instance;
    await db.insert(
      'alarm_schedule',
      {
        'weekday': weekday,
        'hour': hour,
        'minute': minute,
        'enabled': enabled ? 1 : 0,
        'smart_window_minutes': smartWindowMinutes,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Wipe the whole weekly schedule — the "Cancel-all" half of disabling the
  /// alarm (see AppState.disableAlarm), so a cancelled alarm cannot silently
  /// re-arm itself from a schedule the user thought they'd cleared.
  static Future<void> clearAlarmSchedule() async {
    final db = await instance;
    await db.delete('alarm_schedule');
  }

  /// `decoded_onehz` rows with `rec_ts` (unix seconds) in
  /// `[sinceEpochSec, untilEpochSec]`, oldest first — hr + accel only. Used by
  /// the Smart Wake Window check (state/smart_wake.dart) to read a short
  /// recent slice and the resting baseline that precedes it. No LIMIT: every
  /// call site passes a window measured in single-digit minutes to ~90
  /// minutes, at 1 row/sec that is at most a few thousand rows.
  ///
  /// Rows with a null hr/ax/ay/az are excluded: those columns are legitimately
  /// nullable (a v25 record with no usable gravity vector, see the
  /// v25-exclusion note near `FirmwareAwareR24Decoder().decode`'s call site),
  /// and `SmartWakeSample.fromRow` requires all four non-null.
  static Future<List<Map<String, Object?>>> onehzHrAccelBetween(
    int sinceEpochSec,
    int untilEpochSec,
  ) async {
    final db = await instance;
    return db.query(
      'decoded_onehz',
      columns: const ['rec_ts', 'hr', 'ax', 'ay', 'az'],
      where: 'rec_ts >= ? AND rec_ts <= ? '
          'AND hr IS NOT NULL AND ax IS NOT NULL AND ay IS NOT NULL AND az IS NOT NULL',
      whereArgs: [sinceEpochSec, untilEpochSec],
      orderBy: 'rec_ts ASC',
    );
  }

  /// How many of the [onehzHrAccelBetween] rows hold each heart rate, lowest
  /// first: the same rows, a few dozen groups instead of one map a second.
  static Future<List<({double hr, int n})>> onehzHrCountsBetween(
    int sinceEpochSec,
    int untilEpochSec,
  ) async {
    final db = await instance;
    final rows = await db.rawQuery(
      'SELECT hr, COUNT(*) AS n FROM decoded_onehz '
      'WHERE rec_ts >= ? AND rec_ts <= ? '
      'AND hr IS NOT NULL AND ax IS NOT NULL AND ay IS NOT NULL AND az IS NOT NULL '
      'GROUP BY hr ORDER BY hr',
      [sinceEpochSec, untilEpochSec],
    );
    return [
      for (final r in rows)
        (hr: (r['hr'] as num).toDouble(), n: (r['n'] as num).toInt()),
    ];
  }

  /// Retrospective Auto Wake onset input: one aggregate row per minute over
  /// `decoded_onehz` (`rec_ts` in `[sinceEpochSec, untilEpochSec]`), instead of
  /// pulling ~28,800 raw 1 Hz rows onto the UI isolate. Valid rows only
  /// (realistic HR, all three accel axes present). `accel_dev` is the mean
  /// absolute deviation from 1 g (`|ax²+ay²+az²-1|`), `accel_var` is the sum of
  /// the per-axis variances. Pure SQL arithmetic — no math extensions.
  static Future<List<Map<String, Object?>>> onehzMinuteBucketsBetween(
    int sinceEpochSec,
    int untilEpochSec,
  ) async {
    final db = await instance;
    return db.rawQuery(
      'SELECT (rec_ts / 60) * 60 AS min_ts, '
      'COUNT(*) AS n, '
      'AVG(hr) AS hr_mean, '
      'AVG(ABS(ax * ax + ay * ay + az * az - 1.0)) AS accel_dev, '
      '(AVG(ax * ax) - AVG(ax) * AVG(ax)) + '
      '(AVG(ay * ay) - AVG(ay) * AVG(ay)) + '
      '(AVG(az * az) - AVG(az) * AVG(az)) AS accel_var '
      'FROM decoded_onehz '
      'WHERE device_id = ? AND rec_ts >= ? AND rec_ts <= ? '
      'AND hr IS NOT NULL AND hr > 30 AND hr < 200 '
      'AND ax IS NOT NULL AND ay IS NOT NULL AND az IS NOT NULL '
      'GROUP BY (rec_ts / 60) '
      'ORDER BY min_ts ASC',
      [kPrimaryDeviceId, sinceEpochSec, untilEpochSec],
    );
  }

  /// sleep_nap — the user's edits to a day's naps.
  ///
  /// Separate from `sleep_override` on purpose: that table means "the main
  /// sleep window for this day", which is one thing, while naps are a list.
  /// Widening its primary key would have made "the main sleep" and "a nap"
  /// indistinguishable in storage.
  ///
  /// Edits are stored SEPARATELY from the detector's output and replayed over
  /// it on every derivation. The detector improves; a day re-derived under a
  /// better stager should still respect "there was no nap here", and baking
  /// the edit into the result would freeze the old detection alongside it.
  ///
  /// `source` is 'manual' (a nap the user logged) or 'rejected' (a detected
  /// one they removed — the window is stored so it keeps suppressing that nap
  /// even after the detector's bounds shift by a minute).
  static Future<void> _createSleepNap(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sleep_nap (
        day_id TEXT NOT NULL,
        start_ts INTEGER NOT NULL,
        end_ts INTEGER NOT NULL,
        source TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (day_id, start_ts)
      )
    ''');
  }

  /// A band's own hypnogram, one row per epoch, stages already in our
  /// `stages4` words. `night_onset_ts` chains an epoch onto the night of the
  /// same device's epoch that ended at most [_kVendorNightChainSec] before it.
  /// Read only by the `vendor_staged` sleep rung, after its plausibility gate.
  static Future<void> _createVendorSleepEpoch(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS vendor_sleep_epoch (
        device_id TEXT NOT NULL,
        night_onset_ts INTEGER NOT NULL,
        start_ts INTEGER NOT NULL,
        end_ts INTEGER NOT NULL,
        stage TEXT NOT NULL,
        source TEXT NOT NULL,
        decoded_at INTEGER NOT NULL,
        PRIMARY KEY (device_id, start_ts)
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_vendor_sleep_epoch_night '
        'ON vendor_sleep_epoch(night_onset_ts)');
    // The overlap and chain lookups in [_putVendorSleepEpochs] range on
    // end_ts: through the PK the newest night would walk every older row.
    await db.execute('CREATE INDEX IF NOT EXISTS idx_vendor_sleep_epoch_end '
        'ON vendor_sleep_epoch(device_id, end_ts)');
  }

  static const int _kVendorNightChainSec = 30 * 60;

  /// Bank [epochs] for [deviceId]. REPLACE on (device, start): a re-read page
  /// overwrites itself. A night re-read with its epochs moved (a ring that
  /// anchors its night at the end, re-closing it later) replaces every epoch
  /// of the device's that the new ones overlap, so the two never stack. With
  /// [wholeNights] (a band that only ever sends whole nights) the overlapped
  /// stored night goes entire, its epochs outside the new ones included.
  ///
  /// With [resetGeneration] (a sensor session's writes) this runs on the
  /// commit gate and is refused there once a "delete everything" has started
  /// since, exactly as [commitSyncBatch] is: [wipeAll] is on the same gate, so
  /// nothing checked before the reset can land after the wipe.
  static Future<void> putVendorSleepEpochs(
    List<VendorEpoch> epochs, {
    required String deviceId,
    required String source,
    bool wholeNights = false,
    int? resetGeneration,
  }) {
    if (resetGeneration == null) {
      return _putVendorSleepEpochs(epochs,
          deviceId: deviceId, source: source, wholeNights: wholeNights);
    }
    return _withCommitGate(() {
      _refuseAfterReset(resetGeneration);
      return _putVendorSleepEpochs(epochs,
          deviceId: deviceId, source: source, wholeNights: wholeNights);
    });
  }

  static void _refuseAfterReset(int resetGeneration) {
    if (ResetGate.changedSince(resetGeneration)) {
      throw StateError('data reset in progress');
    }
  }

  static Future<void> _putVendorSleepEpochs(
    List<VendorEpoch> epochs, {
    required String deviceId,
    required String source,
    required bool wholeNights,
  }) async {
    if (epochs.isEmpty) return;
    final sorted = [...epochs]..sort((a, b) => a.startSec.compareTo(b.startSec));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final db = await instance;
    // Contiguous epochs merge into one span: a stored row overlaps the span
    // exactly when it overlaps one of its epochs, so one delete per span.
    final spans = <(int, int)>[];
    for (final e in sorted) {
      if (spans.isNotEmpty && e.startSec <= spans.last.$2) {
        final (a, b) = spans.removeLast();
        spans.add((a, e.endSec > b ? e.endSec : b));
      } else {
        spans.add((e.startSec, e.endSec));
      }
    }
    await db.transaction((txn) async {
      // `+start_ts` keeps these on idx_vendor_sleep_epoch_end (bounded by
      // the span) instead of the PK, whose start_ts range is open below.
      final deletes = txn.batch();
      for (final (lo, hi) in spans) {
        // A re-reported whole night that starts later would otherwise keep
        // the old report's leading epochs, chained in by onset.
        if (wholeNights) {
          deletes.rawDelete(
              'DELETE FROM vendor_sleep_epoch WHERE device_id = ? AND '
              'night_onset_ts IN (SELECT night_onset_ts FROM '
              'vendor_sleep_epoch WHERE device_id = ? AND +start_ts < ? '
              'AND end_ts > ?)',
              [deviceId, deviceId, hi, lo]);
        }
        deletes.delete('vendor_sleep_epoch',
            where: 'device_id = ? AND +start_ts < ? AND end_ts > ?',
            whereArgs: [deviceId, hi, lo]);
      }
      await deletes.commit(noResult: true);
      int? onset;
      var prevEnd = 0;
      var inserts = txn.batch();
      for (final e in sorted) {
        if (onset == null || e.startSec - prevEnd > _kVendorNightChainSec) {
          // The chain lookup must see the epochs queued so far.
          await inserts.commit(noResult: true);
          inserts = txn.batch();
          final prior = await txn.rawQuery(
            'SELECT night_onset_ts FROM vendor_sleep_epoch '
            'WHERE device_id = ? AND end_ts >= ? AND +start_ts < ? '
            'ORDER BY end_ts DESC LIMIT 1',
            [deviceId, e.startSec - _kVendorNightChainSec, e.startSec],
          );
          onset = prior.isEmpty
              ? e.startSec
              : (prior.first['night_onset_ts'] as num).toInt();
        }
        inserts.insert('vendor_sleep_epoch', {
          'device_id': deviceId,
          'night_onset_ts': onset,
          'start_ts': e.startSec,
          'end_ts': e.endSec,
          'stage': e.stage,
          'source': source,
          'decoded_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        prevEnd = e.endSec;
      }
      await inserts.commit(noResult: true);
    });
  }

  /// `{device id -> end of its newest banked vendor sleep epoch}`.
  static Future<Map<String, int>> lastVendorSleepEndTsByDevice() async {
    final db = await instance;
    return {
      for (final r in await db.rawQuery('SELECT device_id, MAX(end_ts) AS t '
          'FROM vendor_sleep_epoch GROUP BY device_id'))
        r['device_id'] as String: (r['t'] as num).toInt(),
    };
  }

  /// Every banked vendor night whose onset is in [[fromSec], [toSec]).
  static Future<List<VendorNight>> vendorSleepNights(
      int fromSec, int toSec) async {
    final db = await instance;
    final rows = await db.rawQuery(
      'SELECT * FROM vendor_sleep_epoch '
      'WHERE night_onset_ts >= ? AND night_onset_ts < ? '
      'ORDER BY device_id, night_onset_ts, start_ts',
      [fromSec, toSec],
    );
    final out = <VendorNight>[];
    String? key;
    for (final r in rows) {
      final k = '${r['device_id']}|${r['night_onset_ts']}';
      final ep = VendorEpoch((r['start_ts'] as num).toInt(),
          (r['end_ts'] as num).toInt(), r['stage'] as String);
      final decodedAt = (r['decoded_at'] as num).toInt();
      if (k != key) {
        key = k;
        out.add(VendorNight(
          deviceId: r['device_id'] as String,
          source: r['source'] as String,
          decodedAtSec: decodedAt,
          epochs: [ep],
        ));
      } else {
        final n = out.removeLast();
        out.add(VendorNight(
          deviceId: n.deviceId,
          source: n.source,
          decodedAtSec:
              decodedAt > n.decodedAtSec ? decodedAt : n.decodedAtSec,
          epochs: n.epochs..add(ep),
        ));
      }
    }
    return out;
  }

  static Future<void> _createSleepOverride(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sleep_override (
        day_id TEXT PRIMARY KEY,
        onset_ts INTEGER NOT NULL,
        offset_ts INTEGER NOT NULL,
        source TEXT NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
  }

  /// Upsert the user's sleep window for [dayId] (local date label). [source] is
  /// 'manual' or 'confirmed'. Replaces any prior override for that day.
  static Future<void> putSleepOverride({
    required String dayId,
    required int onsetTs,
    required int offsetTs,
    required String source,
  }) async {
    final db = await instance;
    await db.insert('sleep_override', {
      'day_id': dayId,
      'onset_ts': onsetTs,
      'offset_ts': offsetTs,
      'source': source,
      'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await releaseFrozenHeadline(dayId);
  }

  /// A sleep correction to the pinned day is the user's word, not drift: drop
  /// the morning pin so the re-derive pins the corrected readiness instead of
  /// holding the old night's value until midnight.
  static Future<void> releaseFrozenHeadline(String dayId) async {
    if ((await frozenHeadline())?.day == dayId) {
      await deleteCursor(kFrozenHeadlineCursor);
    }
  }

  /// The user's sleep window for [dayId], or null if none.
  static Future<Map<String, dynamic>?> getSleepOverride(String dayId) async {
    final db = await instance;
    final rows = await db.query(
      'sleep_override',
      where: 'day_id = ?',
      whereArgs: [dayId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// The day of an override row that begins at [onsetTs] (epoch seconds), or
  /// null when none does.
  static Future<String?> sleepOverrideDayAt(int onsetTs) async {
    final db = await instance;
    final rows = await db.query('sleep_override',
        columns: ['day_id'],
        where: 'onset_ts = ?',
        whereArgs: [onsetTs],
        limit: 1);
    return rows.isEmpty ? null : rows.first['day_id'] as String?;
  }

  /// Remove the override for [dayId] (revert to auto detection).
  static Future<void> deleteSleepOverride(String dayId) async {
    final db = await instance;
    await db.delete('sleep_override', where: 'day_id = ?', whereArgs: [dayId]);
    await releaseFrozenHeadline(dayId);
  }

  /// Every day that currently has a user override — these must be force-derived
  /// even when finalized, so an edit to a locked day actually takes effect.
  static Future<Set<String>> sleepOverrideDays() async {
    final db = await instance;
    final rows = await db.query('sleep_override', columns: ['day_id']);
    return {for (final r in rows) r['day_id'] as String};
  }

  // ── IMPORTED MEASUREMENTS FROM DEVICES WE ARE NOT ───────────────────────────
  /// Readings a CLEARED device took and wrote to the phone's health store: a
  /// blood-pressure cuff, a CGM, a thermometer.
  ///
  /// THE WHOLE VALUE IS THAT OPENSTRAP DID NOT MEASURE IT. The source name is
  /// mandatory and travels with every row, and these never blend into a
  /// composite of ours — there is no "combined" anything, and no derived number
  /// takes one of these as an input.
  ///
  /// ⚠️ READ-ONLY INPUTS TO DISPLAY. NEVER TRAINING TARGETS. ⚠️
  /// The moment a cuff series exists in the same database as a wrist PPG
  /// series, someone will want to fit a wrist→blood-pressure mapping on it.
  /// That is a cuffless-blood-pressure claim from a device cleared for nothing
  /// of the kind, and that path ends at a regulator's warning letter. These
  /// rows may be SHOWN next to ours and may never be REGRESSED against ours.
  /// This comment lives here, at the table, and not only in a document,
  /// because the document is not what the next person reads.
  ///
  /// Keyed by the store's own record uuid, so re-reading the same window is
  /// idempotent and an edit made in the source app lands as an update.
  /// Readings taken by a device that is CLEARED to take them — a BP cuff, a
  /// CGM, a thermometer. `source` is NOT NULL because the whole value of these
  /// rows is that OpenStrap did not measure them.
  ///
  /// READ-ONLY INPUTS TO DISPLAY. NEVER TRAINING TARGETS. the moment a cuff
  /// series and a wrist PPG series live in one database, the obvious next idea
  /// is to fit one to the other — and a wrist→BP mapping is a cuffless blood
  /// pressure claim from an uncleared device, which is the exact category that
  /// earned WHOOP an FDA Warning Letter in Jul 2025 (trend-only, no units, and
  /// the general-wellness defence was rejected anyway). so: this table may be
  /// JOINed for display. it may not be joined to `decoded_onehz`, `decoded_rr`
  /// or `metric_series` to fit, calibrate, validate or regress anything of
  /// ours, and no derived value may take one of these rows as an input.
  ///
  /// NEVER BLENDED either — no combined series, no averaging an imported
  /// reading with one of ours, no "your blood pressure" without the cuff's name
  /// attached. see health/health_measurement_import.dart, which states the same
  /// guard on the write side; it is in both places on purpose.
  static Future<void> _createImportedMeasurement(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS imported_measurement (
        uuid TEXT PRIMARY KEY,
        ts INTEGER NOT NULL,
        kind TEXT NOT NULL,
        value REAL NOT NULL,
        unit TEXT NOT NULL,
        source TEXT NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_imported_measurement_kind '
      'ON imported_measurement(kind, ts)',
    );
  }

  /// Upsert imported readings. Idempotent on the source store's uuid.
  static Future<int> putImportedMeasurements(
    List<Map<String, Object?>> rows,
  ) async {
    if (rows.isEmpty) return 0;
    final db = await instance;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final r in rows) {
        batch.insert(
          'imported_measurement',
          r,
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
    return rows.length;
  }

  /// Drop every imported reading of one of [kinds] whose ts is inside
  /// [[startSec], [endSec]] but whose uuid is not in [present]. Same idea as
  /// [deleteImportedWorkoutsMissing]: a reading deleted (or edited, which
  /// gives it a new uuid) in the health app stops coming back, and the upsert
  /// alone would keep showing it. Returns how many went.
  static Future<int> deleteImportedMeasurementsMissing(
    int startSec,
    int endSec,
    Set<String> kinds,
    Set<String> present,
  ) async {
    if (kinds.isEmpty) return 0;
    final db = await instance;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'imported_measurement',
        columns: ['uuid'],
        where: 'ts >= ? AND ts <= ? '
            'AND kind IN (${List.filled(kinds.length, '?').join(',')})',
        whereArgs: [startSec, endSec, ...kinds],
      );
      final gone = [
        for (final r in rows)
          if (!present.contains(r['uuid'])) r['uuid'] as String,
      ];
      for (final u in gone) {
        await txn.delete('imported_measurement',
            where: 'uuid = ?', whereArgs: [u]);
      }
      return gone.length;
    });
  }

  /// Imported readings of one kind, newest first. The caller renders the
  /// `source` with the value; a row without its source is not renderable.
  /// With [fromTs] (epoch seconds) only readings at or after it, filtered
  /// before [limit] applies; a null [limit] returns them all.
  static Future<List<Map<String, dynamic>>> importedMeasurements(
    String kind, {
    int? limit = 200,
    int? fromTs,
  }) async {
    final db = await instance;
    return db.query(
      'imported_measurement',
      where: fromTs == null ? 'kind = ?' : 'kind = ? AND ts >= ?',
      whereArgs: [kind, ?fromTs],
      orderBy: 'ts DESC',
      limit: limit,
    );
  }

  /// Imported readings of several [kinds] at or after [fromTs] (epoch
  /// seconds), newest first, in one query: one snapshot of the table, so
  /// rows an import writes together (the two halves of a blood-pressure
  /// reading) are read together or not at all.
  static Future<List<Map<String, dynamic>>> importedMeasurementsOfKinds(
    List<String> kinds, {
    required int fromTs,
  }) async {
    if (kinds.isEmpty) return const [];
    final db = await instance;
    return db.query(
      'imported_measurement',
      where: 'kind IN (${List.filled(kinds.length, '?').join(', ')}) '
          'AND ts >= ?',
      whereArgs: [...kinds, fromTs],
      orderBy: 'ts DESC',
    );
  }

  // ── DEVICES (the things that measure) ─────────────────────────────────────
  /// The devices this phone knows about, one row each.
  ///
  /// Until now a "device" was TWO SharedPreferences scalars (`paired_remote_id`
  /// / `paired_serial`), which can hold exactly one band, carries no state
  /// beside the id, and cannot be joined to anything. `decoded_onehz`,
  /// `decoded_rr` and `samples` have been keyed by `device_id` since v47 with
  /// nothing on the other end of that key — this is the other end.
  ///
  /// `id` IS the `device_id` those tables carry, so [kPrimaryDeviceId] (`''`)
  /// is this table's primary row, permanently (ASSUMPTIONS A1). That is what
  /// keeps an unstable BLE `remoteId` — a per-app CBPeripheral UUID on iOS, a
  /// rotating RPA on Android — out of the key: it lives in `remote_id`, a plain
  /// column that may change under the same row as often as the OS likes.
  ///
  ///  * `adapter_id` — the `BandEntry.id` from the registry (`gen4`/`gen5`), or
  ///    NULL when the link has not said yet. NULL is a refusal, not a default:
  ///    every metric that looks its constants up per family abstains on it
  ///    rather than borrowing gen4's numbers, and the device screen says so.
  ///  * `label` — the band's own advertising name / serial, already passed
  ///    through `cleanDeviceLabel`. Never junk, never a placeholder.
  ///  * `tier` — the `SourceTier` enum NAME (measurement quality, which is the
  ///    only thing that decides precedence between two sources).
  ///  * `first_seen` / `last_seen` — epoch seconds.
  ///
  /// ponytail: no `UPSERT`. `INSERT … ON CONFLICT DO UPDATE` needs SQLite 3.24
  /// and minSdk 26 ships 3.18 (the same floor the `observation` index reasons
  /// about), so [upsertDevice] is INSERT OR IGNORE + UPDATE.
  static Future<void> _createDevice(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS device (
        id          TEXT PRIMARY KEY,
        adapter_id  TEXT,
        remote_id   TEXT,
        label       TEXT,
        tier        TEXT,
        first_seen  INTEGER NOT NULL,
        last_seen   INTEGER NOT NULL,
        role        TEXT NOT NULL DEFAULT 'paired',
        wearing     INTEGER NOT NULL DEFAULT 1
      )
    ''');
  }

  /// Record that [id] exists and was seen now. Every field except [id] is
  /// COALESCED, so a caller that only knows the remote id cannot blank out a
  /// label or an adapter another caller already established.
  ///
  /// [clearAdapterId] is the one deliberate exception, and it exists because
  /// COALESCE is wrong in exactly one case: this row is the PRIMARY band
  /// permanently (`id` is `''`), so pairing a DIFFERENT band reuses it, and a
  /// null [adapterId] would then leave the FORGOTTEN band's family on the new
  /// one. `PairedDevice.save` passes it when the remote id changed and the
  /// caller does not know the new band's family. It is ignored when
  /// [adapterId] is non-null — a caller that knows wins over one that clears.
  /// Fires whenever a paired device's row changes after pairing (a sync
  /// committed data, or the device reported its battery), so the screens
  /// listing devices can re-read them.
  static final StreamController<String> deviceRowChanged =
      StreamController<String>.broadcast();

  /// A sync with [id] committed data: stamp `last_seen` now.
  static Future<void> markDeviceSynced(String id) async {
    if (id == kPrimaryDeviceId) return;
    final db = await instance;
    final n = await db.rawUpdate('UPDATE device SET last_seen = ? WHERE id = ?',
        [DateTime.now().millisecondsSinceEpoch ~/ 1000, id]);
    if (n > 0) deviceRowChanged.add(id);
  }

  /// [id] reported its battery level.
  static Future<void> setDeviceBattery(String id, int pct) async {
    if (id == kPrimaryDeviceId || pct < 0 || pct > 100) return;
    final db = await instance;
    final n = await db.rawUpdate(
        'UPDATE device SET battery_pct = ?, battery_ts = ? WHERE id = ?',
        [pct, DateTime.now().millisecondsSinceEpoch ~/ 1000, id]);
    if (n > 0) deviceRowChanged.add(id);
  }

  /// [executor] includes the upsert in the caller's persistence transaction.
  static Future<void> upsertDevice({
    String id = kPrimaryDeviceId,
    String? adapterId,
    String? remoteId,
    String? label,
    String? tier,
    bool clearAdapterId = false,
    DatabaseExecutor? executor,
  }) async {
    if (executor == null) {
      final db = await instance;
      // A failed UPDATE must not leave the initial INSERT behind.
      await db.transaction((txn) => upsertDevice(id: id, adapterId: adapterId,
          remoteId: remoteId, label: label, tier: tier,
          clearAdapterId: clearAdapterId, executor: txn));
      return;
    }
    final db = executor;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await db.insert('device', {
      'id': id,
      'adapter_id': adapterId,
      'remote_id': remoteId,
      'label': label,
      'tier': tier,
      'first_seen': now,
      'last_seen': now,
      // NAMED, not left to the column DEFAULT. `id == ''` IS the primary band
      // permanently, and the v51 rung stamps that row `'primary'` on every
      // UPGRADED database — so taking the `'paired'` default here would give a
      // FRESH install a different role for the same row than an upgraded one,
      // and the first reader of this column would be wrong on exactly the
      // installs that never migrated. Insert-only (the conflict algorithm is
      // IGNORE), so it can never demote a row that already exists.
      'role': id == kPrimaryDeviceId ? 'primary' : 'paired',
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    // ONE flag decides both the placeholder and its argument. It is a local
    // and not the expression twice because the two must never disagree: a
    // statement whose `?` count differs from the argument list binds every
    // value one column to the left, which SQLite accepts silently.
    final blankAdapter = adapterId == null && clearAdapterId;
    await db.rawUpdate(
      'UPDATE device SET '
      '${blankAdapter ? 'adapter_id = NULL, ' : 'adapter_id = COALESCE(?, adapter_id), '}'
      'remote_id = COALESCE(?, remote_id), label = COALESCE(?, label), '
      'tier = COALESCE(?, tier), '
      // A re-pair or relabel of a paired sensor is not a sync: only
      // markDeviceSynced moves its last_seen, so "recent data" stays honest.
      'last_seen = CASE WHEN id = \'$kPrimaryDeviceId\' THEN ? ELSE last_seen END '
      'WHERE id = ?',
      [
        if (!blankAdapter) adapterId,
        remoteId,
        label,
        tier,
        now,
        id,
      ],
    );
  }

  /// A number no other `device` row has, or null when [id] has no row.
  static Future<int?> deviceRowNumber(String id) async => Sqflite.firstIntValue(
      await (await instance)
          .rawQuery('SELECT rowid FROM device WHERE id = ?', [id]));

  /// One device row, or null when this phone has never seen it.
  static Future<Map<String, Object?>?> deviceRow([
    String id = kPrimaryDeviceId,
  ]) async {
    final db = await instance;
    final r = await db.query('device', where: 'id = ?', whereArgs: [id]);
    return r.isEmpty ? null : r.first;
  }

  /// Every device this phone knows about, most recently seen first.
  static Future<List<Map<String, Object?>>> deviceRows() async {
    final db = await instance;
    return db.query('device', orderBy: 'last_seen DESC');
  }

  /// Forget one device. The MEASUREMENTS it wrote are untouched — "this
  /// removes the source, not the data", which is what the forget dialog
  /// promises and what `decoded_*` keeping its `device_id` makes possible.
  ///
  /// Its `signal_priority` rows go with it, in the same transaction. The
  /// resolver's band-day filter drops a paired non-derivable device by its
  /// adapter, and a forgotten id has no row to read an adapter from, so a
  /// surviving user-set rank would make the forgotten device a candidate
  /// again: it would own every window its `device_coverage` spans, masking
  /// the band's HR/RR there while its own rows never load on a band day.
  /// The primary slot keeps its rows — it is refilled by whichever band
  /// pairs next and is always a candidate anyway.
  static Future<void> deleteDevice([String id = kPrimaryDeviceId]) async {
    final db = await instance;
    await db.transaction((txn) async {
      await txn.delete('device', where: 'id = ?', whereArgs: [id]);
      if (id != kPrimaryDeviceId) {
        await txn.delete(
          'signal_priority',
          where: 'device_id = ?',
          whereArgs: [id],
        );
      }
    });
  }

  // ── OBSERVATIONS (vendor-computed / typed-in / imported scalars) ───────────
  /// Everything that is NOT a raw sensor sample and NOT computed by us:
  /// a `reports` band's own conclusions, the user's typed-in numbers, and
  /// another app's history. See docs/OBSERVATION_SPEC.md.
  ///
  /// THE SINGLE INVARIANT, and it is the whole safety story: **nothing reads
  /// this table into a baseline, into a trend that also carries derived
  /// values, or into any input to a derivation.** Held the same way
  /// `imported_measurement` holds its own version of the rule — a SEPARATE
  /// table, so the only way to violate it is to name it somewhere new, and
  /// `observation_isolation_test.dart` fails the moment anyone does. If it is
  /// ever violated the failure is SILENT: an unexplained step change in a
  /// long-horizon number, months later, with no way to tell which day broke it.
  ///
  /// IDENTITY IS AN EXPRESSION INDEX, NOT A PRIMARY KEY, and that is not a
  /// stylistic choice. The spec's key is
  /// `(device_id, ts_ms, source_kind, COALESCE(vendor_key, key))`, and SQLite
  /// takes no expression in a table-level PRIMARY KEY. The two obvious repairs
  /// both fail:
  ///
  ///  * A `GENERATED ALWAYS AS (COALESCE(...)) STORED` column is rejected
  ///    outright — "generated columns cannot be part of the PRIMARY KEY" — and
  ///    generated columns need SQLite 3.31 (2020) besides, which minSdk 26
  ///    (Android 8 ships 3.18) does not have.
  ///  * A plain composite `PRIMARY KEY (…, vendor_key, key)` COMPILES AND IS
  ///    WRONG. A PRIMARY KEY on a rowid table is a UNIQUE INDEX, and SQLite
  ///    treats NULLs in one as DISTINCT — so two rows with the same
  ///    `vendor_key` and a NULL `key` do not collide, `INSERT OR REPLACE` does
  ///    not replace, and a re-import silently doubles every composite it
  ///    carries. Proven, not assumed.
  ///
  /// A UNIQUE INDEX may hold an expression (SQLite 3.9, 2015 — safely below
  /// the Android 8 floor), `INSERT OR REPLACE` resolves against it exactly as
  /// it would against a PRIMARY KEY, and `COALESCE` is non-NULL whenever the
  /// CHECK holds, so the NULL-distinctness trap never arms. The CHECK is what
  /// makes that true, which is why it is a DB constraint and not a Dart assert.
  ///
  /// `device_id = ''` is the primary band, permanently — the standing rule
  /// established for `decoded_onehz` at v47, and for the same reason: a BLE
  /// remoteId is not a stable identity.
  ///
  /// ponytail: scalars only (`value REAL` + `unit TEXT`). A vendor hypnogram
  /// or a vendor GPS track is not a scalar and has no consumer — give it a
  /// table of its own when something is actually going to read it.
  static Future<void> _createObservation(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS observation (
        device_id    TEXT NOT NULL DEFAULT '',
        ts_ms        INTEGER NOT NULL,
        date         TEXT NOT NULL,
        source_kind  TEXT NOT NULL,
        vendor_key   TEXT,
        key          TEXT,
        value        REAL,
        unit         TEXT,
        attribution  TEXT NOT NULL,
        CHECK (vendor_key IS NOT NULL OR key IS NOT NULL)
      )
    ''');
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_observation_identity '
      'ON observation(device_id, ts_ms, source_kind, COALESCE(vendor_key, key))',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_observation_date '
      'ON observation(date, source_kind)',
    );
  }

  /// Upsert observations. Idempotent on `(device_id, ts_ms, source_kind, name)`
  /// so re-running an import re-states rather than duplicates.
  ///
  /// `date` comes from [dayLabelOf] and nowhere else — the day model is LOCAL
  /// calendar days, and a label computed any other way is wrong for 23 h/25 h
  /// DST days and for every user whose local date differs from UTC's.
  ///
  /// There is deliberately NO reader here yet. Nothing writes observations
  /// either: the adapter seam that will is phase 4, and wiring an existing
  /// importer into this table today would move numbers users already see.
  ///
  /// [resetGeneration]: as for [putVendorSleepEpochs], on the commit gate.
  static Future<int> putObservations(
    List<Observation> rows, {
    String deviceId = kPrimaryDeviceId,
    Map<String, String> cursors = const {},
    int? resetGeneration,
  }) {
    if (resetGeneration == null) {
      return _putObservations(rows, deviceId: deviceId, cursors: cursors);
    }
    return _withCommitGate(() {
      _refuseAfterReset(resetGeneration);
      return _putObservations(rows, deviceId: deviceId, cursors: cursors);
    });
  }

  static Future<int> _putObservations(
    List<Observation> rows, {
    required String deviceId,
    required Map<String, String> cursors,
  }) async {
    if (rows.isEmpty && cursors.isEmpty) return 0;
    final db = await instance;
    await db.transaction((txn) async {
      for (final c in cursors.entries) {
        await setCursor(c.key, c.value, txn: txn);
      }
      final batch = txn.batch();
      for (final o in rows) {
        batch.insert('observation', {
          'device_id': deviceId,
          'ts_ms': o.at.millisecondsSinceEpoch,
          'date': o.date,
          'source_kind': o.sourceKind.name,
          'vendor_key': o.vendorKey,
          'key': o.key,
          'value': o.value.toDouble(),
          'unit': o.unit,
          'attribution': o.attribution,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
    return rows.length;
  }

  /// One observation. [putObservations] is the batch this delegates to.
  static Future<int> putObservation(
    Observation o, {
    String deviceId = kPrimaryDeviceId,
  }) => putObservations([o], deviceId: deviceId);

  /// VENDOR SCALARS FOR ONE DAY, for DISPLAY ONLY.
  ///
  /// The first reader this table has ever had. Read
  /// `test/observation_isolation_test.dart` before adding a second: nothing may
  /// read `observation` into a baseline, into a trend that also holds derived
  /// values, or into any input to a derivation (OBSERVATION_SPEC §3). This
  /// returns rows carrying their own `attribution` precisely so a caller
  /// CANNOT render one as ours — the vendor's name travels with the number
  /// and the UI has no shape for it without one.
  ///
  /// Ordered by `attribution, name` so the same day renders in the same order
  /// on every build.
  /// [deviceId]'s own step count for [date] (`observation` key 'steps'), or
  /// null. The one observation a derive reads: a wearable's pedometer total,
  /// served as the day's steps by owner decision 2026-11-22
  /// (ADDING_A_DEVICE.md §4.2). Never a baseline input.
  static Future<int?> deviceDaySteps(String deviceId, String date) async {
    final rows = await (await instance).query(
      'observation',
      columns: ['value'],
      where: "device_id = ? AND date = ? AND key = 'steps' AND value > 0",
      whereArgs: [deviceId, date],
      // A day total only grows, and a time-zone change leaves two rows whose
      // timestamps do not say which is newer: the larger one is.
      orderBy: 'value DESC',
      limit: 1,
    );
    final v = rows.isEmpty ? null : rows.first['value'];
    return v is num ? v.round() : null;
  }

  static Future<List<Map<String, Object?>>> observationsForDay(
    String date,
  ) async {
    final db = await instance;
    return db.query(
      'observation',
      where: 'date = ?',
      whereArgs: [date],
      orderBy: 'attribution ASC, COALESCE(vendor_key, key) ASC',
    );
  }

  /// One device's own stored values under [key] from [fromMs] on, keyed by
  /// timestamp — for a link carrying a running total forward across
  /// sessions (a watch that never re-sends what it already delivered). Reads
  /// back only what that same device wrote; never an input to a derivation.
  static Future<Map<int, num>> deviceObservationValues(
    String deviceId,
    String key, {
    int fromMs = 0,
  }) async {
    final db = await instance;
    final rows = await db.query(
      'observation',
      columns: ['ts_ms', 'value'],
      where: 'device_id = ? AND key = ? AND ts_ms >= ?',
      whereArgs: [deviceId, key, fromMs],
    );
    return {
      for (final r in rows)
        if (r['value'] != null) r['ts_ms'] as int: r['value'] as num,
    };
  }

  // ── IMPORTED WORKOUTS (Apple Health / Health Connect) ──────────────────────
  /// A workout some OTHER app recorded, held in its own table for the same
  /// reason `imported_measurement` is: so that it CANNOT become one of ours.
  ///
  /// It is deliberately NOT a row in `sessions`. Everything that reads
  /// `sessions` treats what it finds as measured — strain, the day rollup, the
  /// workout list, the personal records — and a table this app does not own is
  /// the wrong input to every one of them. A separate table makes that
  /// structural instead of a flag someone has to remember to check: there is no
  /// WHERE clause to forget, because the rows are not there.
  ///
  /// DISPLAY ONLY, and `source` is NOT NULL for it — a workout shown without
  /// the app that recorded it is a workout this app is implicitly claiming.
  ///
  /// `uuid` is the health store's own identifier, so a re-import updates in
  /// place rather than stacking duplicates of the same run.
  ///
  /// ROUTES REUSE `workout_route`, keyed by this uuid as its `session_id`. That
  /// table is an opaque-id → lat/lng store with no notion of who measured it,
  /// and a coordinate is not an input to any metric, so there is nothing to
  /// keep apart. What it buys is the existing map: no second route table, no
  /// second reader, no second renderer. [deleteImportedWorkout] cascades, since
  /// [deleteSession] never sees these ids.
  static Future<void> _createImportedWorkout(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS imported_workout (
        uuid TEXT PRIMARY KEY,
        start_ts INTEGER NOT NULL,
        end_ts INTEGER NOT NULL,
        kind TEXT NOT NULL,
        energy_kcal REAL,
        distance_m REAL,
        steps INTEGER,
        source TEXT NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_imported_workout_start '
      'ON imported_workout(start_ts)',
    );
  }

  /// Upsert imported workouts. Idempotent on the health store's uuid.
  /// [unread] names the columns of a workout this read got nothing for: they
  /// stay as stored, or empty. A sum of records an overlapping workout's read
  /// happened to return is not this one's total.
  static Future<int> putImportedWorkouts(
    List<Map<String, Object?>> rows, {
    Map<String, Set<String>> unread = const {},
  }) async {
    if (rows.isEmpty) return 0;
    final db = await instance;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final r in rows) {
        final keep = unread['${r['uuid']}'] ?? const {};
        final old = keep.isEmpty
            ? null
            : (await txn.query('imported_workout',
                    where: 'uuid = ?', whereArgs: [r['uuid']]))
                .firstOrNull;
        batch.insert(
          'imported_workout',
          {...r, for (final c in keep) c: old?[c]},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
    return rows.length;
  }

  /// Imported workouts, newest first.
  static Future<List<Map<String, dynamic>>> importedWorkouts({
    int limit = 200,
    int? sinceTs,
  }) async {
    final db = await instance;
    return db.query(
      'imported_workout',
      where: sinceTs == null ? null : 'start_ts >= ?',
      whereArgs: sinceTs == null ? null : [sinceTs],
      orderBy: 'start_ts DESC',
      limit: limit,
    );
  }

  /// Drop one imported workout AND its route. `deleteSession` cannot do this —
  /// these ids are never in `sessions` — so without the cascade here every
  /// lat/lng point of a removed import would stay on disk unreachable.
  static Future<void> deleteImportedWorkout(String uuid) async {
    final db = await instance;
    // One transaction: a kill between the two deletes left the route behind
    // with nothing pointing at it.
    await db.transaction((txn) async {
      await txn.delete('imported_workout',
          where: 'uuid = ?', whereArgs: [uuid]);
      await txn.delete('workout_route',
          where: 'session_id = ?', whereArgs: [uuid]);
    });
  }

  /// Replace an imported workout with the band session scored over its window
  /// (#325). Its route, if the store had one, moves to [sessionId] instead of
  /// being dropped; the row itself goes, so the workout is listed once. The
  /// distance and steps the band did not measure go onto the session; the
  /// source app's calories do not, since the session has its own.
  static Future<void> supersedeImportedWorkout(
    String uuid,
    String sessionId,
  ) async {
    final db = await instance;
    await db.transaction((txn) async {
      await txn.rawUpdate(
          'UPDATE sessions SET '
          'entered_distance_m = COALESCE(entered_distance_m, '
          '(SELECT distance_m FROM imported_workout WHERE uuid = ?)), '
          'steps = COALESCE(steps, '
          '(SELECT steps FROM imported_workout WHERE uuid = ?)) '
          'WHERE id = ?',
          [uuid, uuid, sessionId]);
      // A session that already has its own route keeps it whole: moving only
      // the non-colliding points would splice two routes into one.
      await txn.rawUpdate(
          'UPDATE workout_route SET session_id = ? WHERE session_id = ? '
          'AND NOT EXISTS (SELECT 1 FROM workout_route WHERE session_id = ?)',
          [sessionId, uuid, sessionId]);
      await txn.delete('workout_route',
          where: 'session_id = ?', whereArgs: [uuid]);
      await txn.delete('imported_workout',
          where: 'uuid = ?', whereArgs: [uuid]);
    });
  }

  /// Drop every imported workout whose source is one of [sources], AND its
  /// route, like [deleteImportedWorkout].
  static Future<void> deleteImportedWorkoutsFrom(Set<String> sources) async {
    if (sources.isEmpty) return;
    final db = await instance;
    final marks = List.filled(sources.length, '?').join(',');
    await db.transaction((txn) async {
      await txn.delete(
        'workout_route',
        where: 'session_id IN (SELECT uuid FROM imported_workout '
            'WHERE source IN ($marks))',
        whereArgs: [...sources],
      );
      await txn.delete(
        'imported_workout',
        where: 'source IN ($marks)',
        whereArgs: [...sources],
      );
    });
  }

  /// Drop every imported workout that starts inside [[startSec], [endSec]]
  /// but whose uuid is not in [present], AND its route, like
  /// [deleteImportedWorkout]. Returns how many went.
  ///
  /// The window is the one the store was just read over: a uuid it no longer
  /// returns there was deleted in the health app, and the upsert alone would
  /// keep listing it (and counting it toward the week) forever. Rows outside
  /// the window are left alone, since the read says nothing about them.
  static Future<int> deleteImportedWorkoutsMissing(
    int startSec,
    int endSec,
    Set<String> present,
  ) async {
    final db = await instance;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'imported_workout',
        columns: ['uuid'],
        where: 'start_ts >= ? AND start_ts <= ?',
        whereArgs: [startSec, endSec],
      );
      final gone = [
        for (final r in rows)
          if (!present.contains(r['uuid'])) r['uuid'] as String,
      ];
      for (final u in gone) {
        await txn.delete('imported_workout',
            where: 'uuid = ?', whereArgs: [u]);
        await txn.delete('workout_route',
            where: 'session_id = ?', whereArgs: [u]);
      }
      return gone.length;
    });
  }

  // ── EXTERNAL HEART-RATE SENSOR (0x180D) ─────────────────────────────────────
  /// What a standard Bluetooth heart-rate sensor delivered during ONE workout.
  ///
  /// A SCRATCH LEDGER, deliberately: this is not the substrate. Nothing derives
  /// from it, no baseline reads it, no daily number is computed from it. It
  /// exists so a session can show the sensor's HR and RR *durations* next to
  /// the band's, and so the first question — does a second GATT link fight the
  /// band's? — can be answered against real rows.
  ///
  /// `source` is NOT NULL and carries the peripheral's advertised name, because
  /// the whole point is that the reader always knows this did not come from the
  /// wrist. `rr_ms` is a JSON list of BEAT DURATIONS in milliseconds as the
  /// sensor reported them in one notification — durations, not beat times: a
  /// sub-second beat timeline is a change to `decoded_rr`'s key and to every
  /// consumer of beat times, and is out of scope here.
  ///
  /// One row per (second, sensor). A sensor notifies about once per second; two
  /// notifications inside the same second REPLACE, which loses a beat count but
  /// never invents one.
  static Future<void> _createExternalHr(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS external_hr (
        ts INTEGER NOT NULL,
        source TEXT NOT NULL,
        hr INTEGER NOT NULL,
        rr_ms TEXT,
        session_id TEXT,
        PRIMARY KEY (ts, source)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_external_hr_session '
      'ON external_hr(session_id)',
    );
  }

  /// Append one notification's worth of external-sensor HR. Batched by the
  /// caller: a sensor notifies ~1 Hz and a one-insert-per-beat transaction on
  /// the UI isolate is the same mistake `commitSyncBatch` chunks around.
  static Future<void> appendExternalHr(List<Map<String, Object?>> rows) async {
    if (rows.isEmpty) return;
    final db = await instance;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final r in rows) {
        batch.insert(
          'external_hr',
          r,
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  /// Everything an external sensor logged for one session, in time order.
  static Future<List<Map<String, dynamic>>> externalHrForSession(
    String sessionId,
  ) async {
    final db = await instance;
    return db.query(
      'external_hr',
      where: 'session_id = ?',
      whereArgs: [sessionId],
      orderBy: 'ts ASC',
    );
  }

  // ── 100 Hz STEP COVERAGE ────────────────────────────────────────────────────
  // Device-time windows the live AN-2554 pedometer actually counted (real steps).
  // The 1 Hz estimate excludes any minute that falls inside one of these windows
  // — 100 Hz is the real count and always wins; we never count a minute twice.
  // Times are device epoch SECONDS (same clock as raw_records.rec_ts, since the
  // band's RTC is SET_CLOCK'd to phone time on connect). `day` = local date label
  // of the window start (for per-day step attribution).
  //
  // HISTORICAL ROWS. Databases written before the window derivation was fixed
  // contain ZERO-WIDTH rows (`end_ts == start_ts`) — the old writer took both
  // ends from a band record timestamp that does not advance during a live
  // session. They are left as they are: their real durations were never
  // recorded, and widening them after the fact would replace one wrong extent
  // with another while silently changing already-derived days. Readers must
  // tolerate them — `coverageWindowsOverlapping` matches them (`end_ts >= lo`)
  // and the derivation's minute test (`s + 60 > start && s < end`) still
  // excludes the minute containing the row, so such a row under-excludes but
  // never crashes or double-adds its steps.
  static Future<void> _createLiveCoverage(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS live_coverage (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        start_ts INTEGER NOT NULL,
        end_ts INTEGER NOT NULL,
        steps INTEGER NOT NULL,
        day TEXT NOT NULL,
        source TEXT NOT NULL DEFAULT '$kStepSourceBand',
        device_id TEXT NOT NULL DEFAULT '$kPrimaryDeviceId'
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_live_coverage_day ON live_coverage(day)',
    );
  }

  /// device_coverage — WHEN a device was physically emitting a signal. NEVER a
  /// conclusion, never a value, never physiology: five integers saying "this
  /// device produced `signal` rows across [start_ts, end_ts)".
  ///
  /// WHY IT IS A TABLE AND NOT A DERIVE-TIME COMPUTATION. The 1 Hz substrate is
  /// pruned at `rawRetentionDays`, so "what was recording last March" cannot
  /// be reconstructed from rows — they are gone. This is written at INGEST and
  /// survives the prune, which makes it the only artifact that can answer the
  /// question at all. Five integers per few hours per device: a decade of two
  /// devices is well under a megabyte.
  ///
  /// NOT PRUNED by retention, for the `band_battery` reason
  /// (`pruneDecodedBeforeRecTs`): a retention cap on a series whose only use is
  /// comparing a day to the days around it destroys it.
  ///
  /// `signal` is an `InputSignal.name` — an INPUT the device emits, never a
  /// metric key. See `ble/adapters/signals.dart`: a metric key here would make
  /// this a capability table, which is the thing that file exists to refuse.
  ///
  /// INTERVALS FROM ONE DEVICE MAY OVERLAP. The key is only `start_ts`, and
  /// `mergeFrom` can import a foreign export's intervals over local ones. Every
  /// reader must union same-device intervals rather than assume disjointness.
  static Future<void> _createDeviceCoverage(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS device_coverage (
        device_id TEXT NOT NULL,
        signal    TEXT NOT NULL,
        start_ts  INTEGER NOT NULL,
        end_ts    INTEGER NOT NULL,
        PRIMARY KEY (device_id, signal, start_ts)
      )
    ''');
    // The resolver's only query shape: every device's coverage for ONE signal
    // over ONE window. `signal` leads because it is always an equality, then
    // start_ts for the range scan.
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_coverage_window '
      'ON device_coverage(signal, start_ts, end_ts)',
    );
    // The ingest writer's query: the OPEN interval for one (device, signal),
    // which is the one with the highest start_ts. Without this, extending an
    // interval on every commit is a scan of the whole table.
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_coverage_device '
      'ON device_coverage(device_id, signal, start_ts DESC)',
    );
  }

  /// signal_priority — the user's explicit per-signal device order.
  ///
  /// SPARSE BY CONSTRUCTION, and that is the whole design. No row for a
  /// (signal, device) means "use the physics ladder" — `rankSources()` in
  /// `ui2/profile/devices.dart`. A user who never touches a control has ZERO
  /// rows here and gets exactly today's behaviour, which is what makes this
  /// table free for every single-device install.
  ///
  /// `user_set = 1` means the user reordered this signal. It is what the
  /// one-tap reset deletes and what `priority_hash` hashes. Rows are written
  /// only from the point of evidence (the filter row under a chart) or the
  /// device screen's per-signal reorder list — never as an N x M settings grid.
  ///
  /// `signal` is an `InputSignal.name`, same as `device_coverage.signal`.
  /// Priority for a METRIC has no meaning: readiness has four inputs.
  static Future<void> _createSignalPriority(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS signal_priority (
        signal    TEXT NOT NULL,
        device_id TEXT NOT NULL,
        rank      INTEGER NOT NULL,
        user_set  INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (signal, device_id)
      )
    ''');
  }

  /// v51 step 6: coverage intervals for the substrate rows that survive.
  ///
  /// WHAT IT CLAIMS, AND WHAT IT REFUSES TO CLAIM. Only the days
  /// `decoded_onehz` / `decoded_rr` still hold, which is `rawRetentionDays`
  /// plus whatever `_maxRawHoldDays` has held back. A day already pruned gets
  /// NO coverage row. That is correct and it is the honest answer: we do not
  /// know what was recording, so we do not claim.
  ///
  /// NO WINDOW FUNCTIONS. minSdk 26 ships SQLite 3.18; ROW_NUMBER() landed in
  /// 3.25, so the textbook gaps-and-islands query throws `no such function`
  /// inside onUpgrade's ONE exclusive transaction and quarantines the
  /// database. Instead: GROUP BY a 60-second bucket server-side (the
  /// resolver's own grid, so nothing is lost), then coalesce adjacent buckets
  /// in Dart.
  ///
  /// BOUNDED, which is what makes it safe on the launch path:
  /// `rawRetentionDays` days x 1,440 minutes x 5 signals rows worst case, and
  /// in practice far fewer.
  ///
  /// SIGNALS ARE READ OFF COLUMNS, one predicate each, and each predicate says
  /// only what the column says. There is deliberately no `ppgGreen` and no
  /// `accelHighRate`: neither has a `decoded_onehz` column, so there is
  /// nothing to read and a claim would be invented. `vendorScalars` is not a
  /// raw signal and lives in `observation`.
  static Future<void> _backfillDeviceCoverage(Database db) async {
    // A DB whose ladder has not created these must no-op rather than throw.
    for (final t in const ['decoded_onehz', 'device_coverage']) {
      final present = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [t],
      );
      if (present.isEmpty) return;
    }
    // Pre-v47 shape has no device_id; every row is the primary by definition.
    final cols = await _columnsOf(db, 'decoded_onehz');
    final dev = cols.contains('device_id') ? 'device_id' : "'$kPrimaryDeviceId'";

    const kBucket = 60; // seconds — the resolver's grid
    // One interval may absorb a gap of up to this many buckets and stay open.
    // Two buckets, not one: a 1 Hz stream that drops a single second must not
    // split an interval, and anything longer is a real gap the resolver
    // should see. ponytail: fixed at 2; make it cadence-derived only if a
    // real capture shows 2 is wrong.
    const kMaxGapBuckets = 2;

    final specs = <String, String>{
      // hr = 0 is the off-skin sentinel pre-v43 rows still carry, not a
      // reading. Same rule as the ingest writer's `s.hr > 0`.
      'hr1Hz': 'hr IS NOT NULL AND hr > 0',
      'accel1Hz': 'ax IS NOT NULL AND ay IS NOT NULL AND az IS NOT NULL',
      'ppgRedIr': 'spo2_red_raw IS NOT NULL OR spo2_ir_raw IS NOT NULL',
      'skinTempRaw': 'skin_temp_cand IS NOT NULL',
    };

    final batch = db.batch();
    var queued = 0;

    Future<void> emit(String signal, List<Map<String, Object?>> buckets) async {
      String? openDev;
      int? openStart, openEnd;
      void flush() {
        if (openDev == null) return;
        batch.insert('device_coverage', {
          'device_id': openDev,
          'signal': signal,
          'start_ts': openStart,
          'end_ts': openEnd,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        queued++;
        openDev = null;
      }

      for (final r in buckets) {
        final d = (r['d'] as String?) ?? kPrimaryDeviceId;
        final b = (r['b'] as num).toInt() * kBucket;
        final oe = openEnd;
        if (openDev == d && oe != null && b - oe <= kMaxGapBuckets * kBucket) {
          openEnd = b + kBucket;
          continue;
        }
        flush();
        openDev = d;
        openStart = b;
        openEnd = b + kBucket;
      }
      flush();
    }

    for (final e in specs.entries) {
      // A pre-column table has no temperature candidate to claim.
      if (e.key == 'skinTempRaw' && !cols.contains('skin_temp_cand')) continue;
      // ORDER BY device THEN bucket: the coalescer is a single pass and must
      // see one device's buckets contiguously.
      final rows = await db.rawQuery(
        'SELECT $dev AS d, rec_ts / $kBucket AS b FROM decoded_onehz '
        'WHERE rec_ts > 0 AND (${e.value}) '
        'GROUP BY d, b ORDER BY d ASC, b ASC',
      );
      await emit(e.key, rows);
    }
    // RR beats live in their own table, one row per beat.
    final rrCols = await _columnsOf(db, 'decoded_rr');
    if (rrCols.isNotEmpty) {
      final rrDev =
          rrCols.contains('device_id') ? 'device_id' : "'$kPrimaryDeviceId'";
      final rows = await db.rawQuery(
        'SELECT $rrDev AS d, rec_ts / $kBucket AS b FROM decoded_rr '
        'WHERE rec_ts > 0 GROUP BY d, b ORDER BY d ASC, b ASC',
      );
      await emit('rrIntervals', rows);
    }
    if (queued > 0) await batch.commit(noResult: true);
  }

  /// The ingest-time writer §6.5 describes: extend or open a coverage
  /// interval for every signal THIS BATCH actually carried a non-null value
  /// for — never off an adapter's declared capability, because a declared
  /// signal that arrived absent must not produce a coverage claim (the
  /// "declared-but-absent is worse than missing" rule).
  ///
  /// Runs inside the SAME transaction [commitSyncBatch] durably commits the
  /// rows in, so an interval can never claim a second whose row did not
  /// commit — the safe-trim invariant covers both.
  ///
  /// PER-SIGNAL SPANS, NOT THE BATCH SPAN. Each signal's interval is built
  /// from the SECONDS THAT SIGNAL WAS ACTUALLY IN, the way
  /// [_backfillDeviceCoverage] builds its intervals off each predicate's own
  /// rows. Giving every "present somewhere in this batch" signal the whole
  /// `[first, last)` span is the bug that shape avoids: one RR-bearing record
  /// followed by ten HR-only minutes claimed ten minutes of `rrIntervals`
  /// coverage, and `resolveOwnership` would then hand this device seconds it
  /// never measured that signal in.
  ///
  /// [sampleSecs] is parallel to [samples] and carries each record's `rec_ts`
  /// — the same value [_queueDecodedOneHz] keys its row on, so an interval and
  /// the rows it describes are on one clock. Neutrals carry their own.
  static Future<void> _extendCoverageVia(
    DatabaseExecutor txn, {
    required String deviceId,
    required List<Sample?> samples,
    required List<int> sampleSecs,
    Set<int> rrOnly = const {},
    List<NeutralSample>? neutrals,
    Map<String, int>? toleranceSec,
    String? deviceFamily,
  }) async {
    assert(samples.length == sampleSecs.length,
        'sampleSecs must be parallel to samples');
    final seen = <String, List<int>>{};
    void observe(String signal, int sec) =>
        (seen[signal] ??= <int>[]).add(sec);
    for (var i = 0; i < samples.length; i++) {
      final s = samples[i];
      if (s == null) continue;
      final sec = sampleSecs[i];
      // A record with no usable timestamp describes no second, so it can
      // found no interval. `_queueDecodedOneHz` refuses the same rows.
      if (sec <= 0) continue;
      // Gen4 R10-lite banks only its beats, no decoded_onehz row, so it may
      // claim rrIntervals and nothing else.
      if (rrOnly.contains(i)) {
        if (s.rrIntervalsMs.isNotEmpty) observe('rrIntervals', sec);
        continue;
      }
      if (s.hr > 0) observe('hr1Hz', sec);
      if (s.ax != null && s.ay != null && s.az != null) {
        observe('accel1Hz', sec);
      }
      if (s.spo2RedRaw != null || s.spo2IrRaw != null) {
        observe('ppgRedIr', sec);
      }
      if (s.skinTempCand != null) observe('skinTempRaw', sec);
      if (s.rrIntervalsMs.isNotEmpty) observe('rrIntervals', sec);
    }
    // A wearable storing HR a minute or more apart covers `hrSparse`, never
    // `hr1Hz`: its rows must not be spliced into a 1 Hz substrate. Its spans
    // tolerate two of its own gaps, or every reading would be its own row.
    final sparseSec =
        kAdapterSignals[deviceFamily]?[InputSignal.hrSparse]?.inSeconds ?? 0;
    final hrSignal = sparseSec > 1 ? 'hrSparse' : 'hr1Hz';
    if (sparseSec > 1) {
      toleranceSec = {'hrSparse': 2 * sparseSec, ...?toleranceSec};
    }
    if (neutrals != null) {
      for (final n in neutrals) {
        if (n.tsEpoch <= 0) continue;
        if (n.hr != null) observe(hrSignal, n.tsEpoch);
        if (n.rrMs.isNotEmpty) observe('rrIntervals', n.tsEpoch);
      }
    }
    if (seen.isEmpty) return;

    const kBucket = 60; // seconds — the resolver's grid, same as the backfill
    for (final e in seen.entries) {
      final signal = e.key;
      final tolerance = toleranceSec?[signal] ?? (2 * kBucket);
      // ONE TOLERANCE, TWO JOBS: it splits this batch's seconds into spans AND
      // decides whether the first span extends the stored open interval. The
      // same number for both is what makes the result independent of where the
      // batch boundaries happened to fall — the run of seconds a device was
      // emitting is the same fact whether it arrived in one commit or five.
      final secs = e.value..sort();
      final spans = <(int, int)>[]; // [start, end) — end exclusive
      var spanStart = secs.first;
      var prev = secs.first;
      for (final sec in secs.skip(1)) {
        if (sec - prev > tolerance) {
          spans.add((spanStart, prev + 1));
          spanStart = sec;
        }
        prev = sec;
      }
      spans.add((spanStart, prev + 1));

      for (var i = 0; i < spans.length; i++) {
        final (firstSec, lastSec) = spans[i];
        // THE INTERVAL THIS SPAN CAN EXTEND, not just the newest one. A live
        // commit opens an interval at "now"; if only the newest-start row were
        // a candidate, every older history-drain chunk would fail the extend
        // test against it and insert a fresh row, one per signal per chunk,
        // forever (nothing prunes this table). Looking up the row that starts
        // at or before this span and ends within tolerance of it lets chunk
        // N+1 extend chunk N.
        final open = await txn.query(
          'device_coverage',
          columns: ['start_ts', 'end_ts'],
          where: 'device_id = ? AND signal = ? AND start_ts <= ? '
              'AND end_ts >= ?',
          whereArgs: [deviceId, signal, firstSec, firstSec - tolerance],
          orderBy: 'start_ts DESC',
          limit: 1,
        );
        final startTs =
            open.isEmpty ? null : (open.single['start_ts'] as num).toInt();
        final endTs =
            open.isEmpty ? null : (open.single['end_ts'] as num).toInt();
        // EXTEND ONLY A SPAN THAT STARTS AT OR AFTER THE OPEN INTERVAL and is
        // within tolerance of its end. `firstSec - endTs <= tolerance` on its
        // own is also true when the whole span PREDATES the interval (the
        // difference is negative), and the `lastSec > endTs` body then wrote
        // nothing at all. That is the normal WHOOP path: a live commit opens an
        // interval at "now", the historical drain then commits records from
        // hours earlier, and those hours got no coverage row — after which
        // `resolveOwnership` reports no owner for them and the substrate load
        // can drop the matching rows. Same-device intervals may overlap (see
        // `_createDeviceCoverage`) and every reader unions them, so the safe
        // repair is a separate interval.
        if (startTs != null &&
            endTs != null &&
            firstSec >= startTs &&
            firstSec - endTs <= tolerance) {
          if (lastSec > endTs) {
            await txn.update(
              'device_coverage',
              {'end_ts': lastSec},
              where: 'device_id = ? AND signal = ? AND start_ts = ?',
              whereArgs: [deviceId, signal, startTs],
            );
          }
        } else {
          await txn.insert(
            'device_coverage',
            {
              'device_id': deviceId,
              'signal': signal,
              'start_ts': firstSec,
              'end_ts': lastSec,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
      }
    }
  }

  /// Ensure `live_coverage.source` exists (v27).
  ///
  /// Uses the shared guarded helper — an unguarded ALTER TABLE on an
  /// already-migrated db bricks the upgrade (that has bitten this file twice).
  static Future<void> _ensureLiveCoverageSource(Database db) async {
    await _addColumnIfMissing(
      db,
      'live_coverage',
      'source',
      "TEXT NOT NULL DEFAULT '$kStepSourceBand'",
    );
  }

  /// Ensure `live_coverage.device_id` exists (v49).
  ///
  /// WHICH SENSOR counted, not which KIND of sensor — `source` already says
  /// band-or-phone. Without it two straps on the same 3,000-step walk both
  /// rank 2 in [resolveDaySteps], skip each other's overlap subtraction, and
  /// the day publishes 6,000: the resolver has handled that since the ladder
  /// gained `CoverageSpan.deviceId`, and could never fire because this column
  /// did not exist. Existing rows take the DEFAULT — the primary band — which
  /// is exactly what they have always meant, so no day's total moves.
  static Future<void> _ensureLiveCoverageDeviceId(Database db) async {
    await _addColumnIfMissing(
      db,
      'live_coverage',
      'device_id',
      "TEXT NOT NULL DEFAULT '$kPrimaryDeviceId'",
    );
  }

  /// Step-count provenance for a `live_coverage` row.
  ///
  /// These are never summed together — see [liveStepsForDay].
  static const String kStepSourceBand = 'band'; // band 100 Hz AN-2554 (wrist)
  static const String kStepSourcePhone = 'phone'; // phone pedometer (pocket)

  /// Record a real 100 Hz step window (device-time seconds) + its step count.
  ///
  /// The window is normalised by [sanitizeCoverageWindow] first: a zero-width
  /// window that claims steps is REPAIRED (widened to the duration those steps
  /// physically imply) rather than dropped, because dropping it would lose a
  /// real 100 Hz count; an inverted window is rejected. See that function for
  /// the reasoning. This is a guard, not the derivation — the caller is
  /// expected to have measured a real window (see
  /// `deriveLiveCoverageWindow`); it exists so an upstream regression cannot
  /// silently reintroduce degenerate rows.
  static Future<void> addLiveCoverage(
    int startTs,
    int endTs,
    int steps,
    String day, {
    String source = kStepSourceBand,
    // WHICH physical sensor counted (see [_ensureLiveCoverageDeviceId]). The
    // phone is the primary device's own pedometer, so it keeps `''` too —
    // `source` is what tells wrist from pocket.
    String deviceId = kPrimaryDeviceId,
    // The generation when the caller's session began, before async reads.
    int? resetGeneration,
  }) async {
    final generation = resetGeneration ?? ResetGate.generation;
    final w = sanitizeCoverageWindow(startTs, endTs, steps);
    if (w == null) return;
    // The wipe uses this gate too: a check before queuing can still race it.
    await _withCommitGate(() async {
      _refuseAfterReset(generation);
      final db = await instance;
      await db.insert('live_coverage', {
        'start_ts': w.startTs,
        'end_ts': w.endTs,
        'steps': steps,
        'day': day,
        'source': source,
        'device_id': deviceId,
      });
    });
  }

  /// Replace ALL phone-pedometer rows for [day] with [windows], atomically.
  ///
  /// Phone step data is a re-readable snapshot, not an append-only stream: the
  /// same day can be synced repeatedly as it fills in. So the phone sync is
  /// delete-then-insert scoped to `source = 'phone'`, which is idempotent by
  /// construction and needs no window-clipping. Band rows are untouched.
  ///
  /// A `steps == 0` window IS stored, deliberately — it is not "nothing to
  /// say", it is the phone confirming it saw no motion over that hour, which
  /// `resolveDaySteps`'s confirmed-still check uses to veto a wrist
  /// false-positive over the same window. Only a negative count (never
  /// produced by the reader) or an inverted window is dropped.
  static Future<bool> replacePhoneCoverageForDay(
    String day,
    List<({int startTs, int endTs, int steps})> windows, {
    bool Function()? stillValid,
  }) {
    // Through the commit gate the wipe also uses, and re-checked INSIDE it:
    // a reset queued while this write waited for the database finishes first,
    // and the check then refuses the write instead of repopulating the store.
    return _withCommitGate(() async {
      if (stillValid != null && !stillValid()) return false;
      final db = await instance;
      if (stillValid != null && !stillValid()) return false;
      await db.transaction((txn) async {
        await txn.delete(
          'live_coverage',
          where: 'day = ? AND source = ?',
          whereArgs: [day, kStepSourcePhone],
        );
        for (final w in windows) {
          if (w.steps < 0 || w.endTs <= w.startTs) continue;
          await txn.insert('live_coverage', {
            'start_ts': w.startTs,
            'end_ts': w.endTs,
            'steps': w.steps,
            'day': day,
            'source': kStepSourcePhone,
          });
        }
      });
      return true;
    });
  }

  /// True when a [source] coverage row already covers this window. Contained, not
  /// equal: the run a checkpoint caught half-way is banked at its full length.
  ///
  /// `live_coverage` is an append-only SUM (no uniqueness on the window), so a
  /// replayed write double-counts the day's real steps. The orphaned-session
  /// recovery uses this to stay idempotent: a process killed AFTER
  /// `_finalizeLivePedometer` wrote coverage but BEFORE it cleared the
  /// checkpoint would otherwise re-add the same bout on the next launch.
  static Future<bool> hasLiveCoverageWindow(
    int startTs,
    int endTs, {
    required String source,
  }) async {
    final db = await instance;
    final r = await db.rawQuery(
      'SELECT 1 FROM live_coverage WHERE start_ts <= ? AND end_ts >= ? '
      'AND source = ? AND device_id = ? LIMIT 1',
      [startTs, endTs, source, kPrimaryDeviceId],
    );
    return r.isNotEmpty;
  }

  /// Phone-sourced steps already banked for [day].
  ///
  /// Used by the pedometer sync to tell "this day really had no steps" from
  /// "this read came back empty" before it replaces a day wholesale — see
  /// [replacePhoneCoverageForDay], which is delete-then-insert.
  ///
  /// Also the UI's source discriminator: it is the same quantity
  /// [liveStepsForDay] tests to decide which source owns the day, so a screen
  /// can ask "did the phone actually cover today?" instead of approximating it
  /// with "is the toggle on". Those differ exactly when the toggle is on and
  /// the phone has no data, where the band still owns the day.
  static Future<int> phoneStepsForDay(String day) async {
    final db = await instance;
    final r = await db.rawQuery(
      'SELECT COALESCE(SUM(steps),0) s FROM live_coverage '
      'WHERE day = ? AND source = ?',
      [day, kStepSourcePhone],
    );
    return (r.first['s'] as num?)?.toInt() ?? 0;
  }

  /// [day]'s banked phone windows, so a re-sync can keep the ones for an hour
  /// the sensor no longer covers (see `PhonePedometer.syncDay`).
  static Future<List<({int startTs, int endTs, int steps})>>
      phoneCoverageForDay(String day) async {
    final db = await instance;
    final rows = await db.query(
      'live_coverage',
      columns: ['start_ts', 'end_ts', 'steps'],
      where: 'day = ? AND source = ?',
      whereArgs: [day, kStepSourcePhone],
    );
    return [
      for (final r in rows)
        (
          startTs: (r['start_ts'] as num).toInt(),
          endTs: (r['end_ts'] as num).toInt(),
          steps: (r['steps'] as num).toInt(),
        ),
    ];
  }

  /// Drop every phone-sourced coverage row (the user turned phone steps off).
  /// Band rows are untouched, so days fall back to the band count.
  static Future<int> clearPhoneCoverage() async {
    final db = await instance;
    return db.delete(
      'live_coverage',
      where: 'source = ?',
      whereArgs: [kStepSourcePhone],
    );
  }

  /// [day]'s real pedometer steps, resolved PER WINDOW and split by sensor.
  ///
  /// Phone and band counts are never blindly added: both count the same walk,
  /// one from the pocket and one from the wrist, so summing a day whole doubles
  /// it. But they are not alternatives either — the strap streams only while a
  /// session runs, so it can only ever cover workout minutes, and letting
  /// either source take a whole day it only partly covered is the bug this
  /// replaces (it reported 622 steps against the phone's 18,856 on a real
  /// export). Each SPAN goes to the best source that actually covered it, and
  /// the spans sum. [resolveDaySteps] owns that decision, including why a wide
  /// band span with no gait in it does NOT outrank the phone (a wrist counter
  /// is documented emitting 22-27 false steps/min during dishes, reaching and
  /// driving while missing slow walking — O'Connell 2017,
  /// doi:10.1371/journal.pone.0169616).
  static Future<ResolvedDaySteps> resolvedStepsForDay(String day) async {
    final db = await instance;
    final rows = await db.query(
      'live_coverage',
      columns: ['start_ts', 'end_ts', 'steps', 'source', 'device_id'],
      where: 'day = ?',
      whereArgs: [day],
    );
    return resolveDaySteps([
      for (final r in rows)
        CoverageSpan(
          startTs: (r['start_ts'] as num).toInt(),
          endTs: (r['end_ts'] as num).toInt(),
          steps: (r['steps'] as num).toInt(),
          // Anything not explicitly 'phone' is band — pre-v27 rows default to
          // it, and relabelling them would suppress a real band count.
          fromBand: r['source'] != kStepSourcePhone,
          // WHICH sensor, so two equal-ranked spans from two different straps
          // compete instead of both being credited in full (see
          // [_ensureLiveCoverageDeviceId]). Pre-v49 rows take the column
          // default — the primary band — so a single-device install resolves
          // exactly as it did before the column existed.
          deviceId: (r['device_id'] as String?) ?? kPrimaryDeviceId,
        ),
    ]);
  }

  /// [day]'s resolved step TOTAL. See [resolvedStepsForDay] for the split.
  static Future<int> liveStepsForDay(String day) async =>
      (await resolvedStepsForDay(day)).total;

  /// Coverage windows ([startSec, endSec]) overlapping [loSec, hiSec), for ONE
  /// [source] (band by default).
  ///
  /// The 1 Hz-estimate exclusion this originally served is gone along with the
  /// estimator. Its only remaining caller is the NOOP importer, which reads back
  /// the spans it has already banked so `stepRuns` can clip them out and a
  /// re-import over an overlapping span cannot double-count.
  ///
  /// THE SOURCE FILTER IS LOAD-BEARING for that caller. Phone-pedometer rows now
  /// share this table and cover the same wall-clock hours, so an unfiltered read
  /// let a user with phone steps enabled import a NOOP backup whose BAND step
  /// runs were clipped against the PHONE's windows and silently dropped — the
  /// import reporting success while banking nothing for those days. Band clips
  /// against band. Phone coverage needs no clipping at all: it is replaced
  /// wholesale per day (see [replacePhoneCoverageForDay]).
  @visibleForTesting
  static Future<void> Function()? debugAfterCoverageRead;

  static Future<List<List<int>>> coverageWindowsOverlapping(
    int loSec,
    int hiSec, {
    String source = kStepSourceBand,
  }) async {
    final db = await instance;
    final rows = await db.query(
      'live_coverage',
      where: 'end_ts >= ? AND start_ts < ? AND source = ?',
      whereArgs: [loSec, hiSec, source],
    );
    await debugAfterCoverageRead?.call();
    return [
      for (final r in rows)
        [(r['start_ts'] as num).toInt(), (r['end_ts'] as num).toInt()],
    ];
  }

  /// Spans ([startSec, endSec]) in [loSec, hiSec) during which the band was NOT
  /// on the wrist, from the strap's own WRIST_OFF/WRIST_ON events.
  ///
  /// A band sitting on a table is PERFECTLY still and reads as deep rest to any
  /// motion-based detector — it is the dominant nap false positive. The strap
  /// already tells us; these events have been decoded and persisted all along,
  /// and `AdvancedSleepStager.detectSleep` has always accepted a `wristOff`
  /// argument, but nothing ever supplied one.
  ///
  /// State is carried in from BEFORE [loSec] so a window that opens mid-removal
  /// is still covered, and an unterminated removal extends to [hiSec] rather
  /// than being dropped (absent evidence of return is not evidence of return).
  static Future<List<List<int>>> wristOffSpans(
    int loSec,
    int hiSec, {
    required String deviceId,
  }) =>
      _toggleSpans(
        loSec,
        hiSec,
        onId: proto.EventId.wristOn,
        offId: proto.EventId.wristOff,
        deviceId: deviceId,
      );

  /// Spans ([startSec, endSec]) in [loSec, hiSec) during which the band was on
  /// the charger — off-wrist by definition, and motionless.
  static Future<List<List<int>>> chargingSpans(
    int loSec,
    int hiSec, {
    required String deviceId,
  }) =>
      _toggleSpans(
        loSec,
        hiSec,
        onId: proto.EventId.chargingOff,
        offId: proto.EventId.chargingOn,
        deviceId: deviceId,
      );

  /// Build "state active" spans from a pair of toggle events, clipped to
  /// [loSec, hiSec). [offId] opens a span; [onId] closes it.
  ///
  /// [deviceId] is required, not optional-with-default: without it, one
  /// device's charging spans mask a DIFFERENT device's worn night — put band
  /// B on the charger and band A's real sleep gets excluded as "charging",
  /// silently, and it survives the raw prune into the baselines.
  static Future<List<List<int>>> _toggleSpans(
    int loSec,
    int hiSec, {
    required int onId,
    required int offId,
    required String deviceId,
  }) async {
    if (hiSec <= loSec) return const [];
    final db = await instance;
    // `+device_id` keeps these on the ts index; the planner otherwise walks the
    // device's whole history off the primary key. That walk ran in `hex` order,
    // so `hex` settles two toggles on one second the way it always has.
    // One row before the window establishes the state we open in.
    final prior = await db.query(
      'band_events',
      columns: ['ts', 'event_id'],
      where: '+device_id = ? AND ts < ? AND event_id IN (?, ?)',
      whereArgs: [deviceId, loSec, onId, offId],
      orderBy: 'ts DESC, hex ASC',
      limit: 1,
    );
    final rows = await db.query(
      'band_events',
      columns: ['ts', 'event_id'],
      where: '+device_id = ? AND ts >= ? AND ts < ? AND event_id IN (?, ?)',
      whereArgs: [deviceId, loSec, hiSec, onId, offId],
      orderBy: 'ts ASC, hex ASC',
    );

    final spans = <List<int>>[];
    int? openAt =
        (prior.isNotEmpty && (prior.first['event_id'] as num).toInt() == offId)
        ? loSec
        : null;
    for (final r in rows) {
      final ts = (r['ts'] as num).toInt();
      final id = (r['event_id'] as num).toInt();
      if (id == offId) {
        openAt ??= ts;
      } else if (openAt != null) {
        if (ts > openAt) spans.add([openAt, ts]);
        openAt = null;
      }
    }
    if (openAt != null && hiSec > openAt) spans.add([openAt, hiSec]);
    return spans;
  }

  /// Read a sync-cursor value (null if unset).
  static Future<String?> getCursor(String name, {DatabaseExecutor? txn}) async {
    final db = txn ?? await instance;
    final rows = await db.query(
      'sync_cursor',
      columns: ['value'],
      where: 'name = ?',
      whereArgs: [name],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  static Future<int?> getCursorInt(String name) async {
    final v = await getCursor(name);
    return v == null ? null : int.tryParse(v);
  }

  /// Whether the raw prune has already deleted [day]'s decoded recordings:
  /// the whole day lies before the [kDecodedPrunedBeforeCursor] cut, which the
  /// prune only ever sets at a local midnight (a day straddling it is not). False when nothing has been
  /// pruned yet, so "no recordings" on a fresh install or an unworn night is
  /// not mistaken for "deleted", and false for a day that was imported.
  static Future<bool> decodedPrunedFor(String day) async {
    final cut = await getCursorInt(kDecodedPrunedBeforeCursor);
    final end = localDayEndSec(day);
    if (cut == null || end == null || end > cut) return false;
    // An imported day sits before the cut without ever having had recordings
    // here, so there was nothing for the prune to remove.
    return !(await importedDates()).contains(day);
  }

  /// The primary device's durable record frontier (`rec_ts_hw`), or null when
  /// no record has been banked. Builds before the commit guard could persist
  /// '0' from a record-less commit, so a non-positive value reads as unset.
  static Future<int?> getRecordFrontier() async {
    final v = await getCursorInt('rec_ts_hw');
    return (v == null || v <= 0) ? null : v;
  }

  /// The primary band banked records the ingest gate refused for their time
  /// (archived, never decoded, so `rec_ts_hw` never moved): data exists, its
  /// timestamp does not. What a strap with a never-set clock leaves behind.
  static Future<bool> hasGateDroppedArchive() async {
    final db = await instance;
    final rows = await db.rawQuery(
      'SELECT 1 FROM $rawArchiveView WHERE reason = ? AND device_id = ? '
      'LIMIT 1',
      [kGateDroppedReason, kPrimaryDeviceId],
    );
    return rows.isNotEmpty;
  }

  /// Read a cursor int through a specific executor (used inside a transaction so
  /// the read shares the open txn instead of contending on the global handle).
  static Future<int?> _cursorIntVia(DatabaseExecutor ex, String name) async {
    final rows = await ex.query(
      'sync_cursor',
      columns: ['value'],
      where: 'name = ?',
      whereArgs: [name],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return int.tryParse(rows.first['value'] as String? ?? '');
  }

  /// Upsert a sync-cursor value. Caller may pass a [txn] so the cursor write
  /// shares the SAME transaction as the raw batch — keeping "persist raw then
  /// persist cursor" atomic before the band is ACKed.
  static Future<void> setCursor(
    String name,
    String value, {
    DatabaseExecutor? txn,
  }) async {
    final ex = txn ?? await instance;
    await ex.insert('sync_cursor', {
      'name': name,
      'value': value,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static const _heldSuggestion = 'held_suggestion:';

  /// [day] has a workout that may still be going, as of data up to [edgeSec].
  static Future<void> holdSuggestion(String day, int edgeSec) =>
      setCursor('$_heldSuggestion$day', '$edgeSec');

  /// Nothing on [day] waits any more, unless a pass with newer data than
  /// [edgeSec] says so.
  static Future<void> releaseSuggestion(String day, int edgeSec) async {
    await (await instance).delete('sync_cursor',
        where: 'name = ? AND CAST(value AS INTEGER) <= ?',
        whereArgs: ['$_heldSuggestion$day', edgeSec]);
  }

  /// The days whose workout suggestion waits for the workout to be over.
  static Future<Set<String>> heldSuggestionDays() async => {
        for (final r in await (await instance).query('sync_cursor',
            columns: ['name'],
            where: 'name LIKE ?',
            whereArgs: ['$_heldSuggestion%']))
          (r['name'] as String).substring(_heldSuggestion.length),
      };

  /// Garmin vendor rows stored before the FIT range checks (a 200 byte in
  /// spo2_avg, a 0 resting_hr); dropped once so the files are rebuilt. Value
  /// only: a day mean skewed by one bad byte but still in range is left, and
  /// so is a day whose samples were all invalid when an old skewed mean for it
  /// is itself in range (nothing re-emits that day to replace it).
  /// No [deviceId] cleans every device (used right after a restore).
  static Future<void> deleteOutOfRangeGarminObservations(
      [String? deviceId]) async {
    final db = await instance;
    await db.delete('observation',
        where: "${deviceId == null ? '1 = 1' : 'device_id = ?'} "
            "AND source_kind = 'vendor' AND attribution = 'Garmin' AND ("
            "(vendor_key = 'resting_hr' AND (value < 25 OR value > 230)) OR "
            "(vendor_key = 'spo2_avg' AND (value < 1 OR value > 100)) OR "
            "(vendor_key = 'respiration_avg' AND value > 60) OR "
            "(vendor_key = 'stress_avg' AND value > 100))",
        whereArgs: deviceId == null ? null : [deviceId]);
  }

  /// Drop a sync-cursor row so a later [getCursor] sees it as unset again.
  /// Used when forgetting a device whose cursor must not outlive the row it
  /// was tracking — a re-paired device otherwise inherits stale progress.
  static Future<void> deleteCursor(String name, {DatabaseExecutor? txn}) async {
    final db = txn ?? await instance;
    await db.delete('sync_cursor', where: 'name = ?', whereArgs: [name]);
  }

  /// Cursor holding the FROZEN morning readiness headline (see #128): the
  /// day-tagged value pinned once today's overnight first settles on a genuinely
  /// complete night, so the Today hero + recovery story stop drifting through
  /// the day. Day-tagged so it survives restarts and is ignored on a new day.
  static const String kFrozenHeadlineCursor = 'frozen_headline';

  /// Cursor holding the highest `rec_ts` cutoff the raw prune has applied.
  /// Only ever raised; the derive engine refuses to re-derive a day whose
  /// window reaches below it.
  static const String kDecodedPrunedBeforeCursor = 'decoded_pruned_before';
  static const Set<String> _kHealthStoreCursors = {
    'health_export_through',
    'health_export_retry_state',
    'health_sleep_export_epoch',
    // The steps-purge cursors and the pending retry map are NOT listed: they
    // carry over together, so a same-phone restore (store intact) neither
    // re-runs the purge nor loses a refused day's retry (a day under the
    // carried cursor with no retry entry counts as purged). On a new phone a
    // carried entry is clipped to its day and harmless.
    // health_nap_pending_* stay: a retried nap export is wanted.
  };

  /// The pinned morning readiness headline (day + value), or null if unset /
  /// unparseable. The `day` must be compared to today's label by the caller — a
  /// pin left over from a previous day must NOT be surfaced.
  ///
  /// Null, too, when the pinned day has no `day_result`: the pin is a cursor,
  /// not a day row, and an orphan (its day deleted) would put a deleted day's
  /// readiness back on the ring, the recovery chart, the log and the push.
  /// `deleteDays` clears a matching pin; an orphan found here however it arose
  /// (an older build's delete, say) is removed, not just masked, so it cannot
  /// come back as the pin once that day is derived again.
  static Future<({String day, int value, int? wakeSec})?> frozenHeadline() async {
    final raw = await getCursor(kFrozenHeadlineCursor);
    final pin = _parseFrozenHeadline(raw);
    if (pin == null) return null;
    final db = await instance;
    final dayExists = (await db.rawQuery(
      'SELECT 1 FROM day_result WHERE day_id = ? LIMIT 1',
      [pin.day],
    )).isNotEmpty;
    if (dayExists) return pin;
    await debugBeforeOrphanPinClear?.call();
    // Compare-and-delete: only the orphan read above. A derive can pin a new
    // headline between that read and here, and that pin must survive.
    await db.delete(
      'sync_cursor',
      where: 'name = ? AND value = ?',
      whereArgs: [kFrozenHeadlineCursor, raw],
    );
    return null;
  }

  /// Test seam: awaited between [frozenHeadline] finding an orphan pin and
  /// clearing it, so a test can land a new pin in that gap.
  @visibleForTesting
  static Future<void> Function()? debugBeforeOrphanPinClear;

  /// The one reader of the frozen-headline cursor's JSON.
  static ({String day, int value, int? wakeSec})? _parseFrozenHeadline(
    Object? raw,
  ) {
    if (raw is! String || raw.isEmpty) return null;
    try {
      final d = jsonDecode(raw);
      if (d is Map && d['day'] is String && d['value'] is num) {
        final wake = d['wake_sec'];
        return (
          day: d['day'] as String,
          value: (d['value'] as num).round(),
          wakeSec: wake is num ? wake.toInt() : null,
        );
      }
    } catch (_) {
      /* malformed → treat as unset */
    }
    return null;
  }

  /// The pinned headline for [day], or null unless the pin describes [day]'s
  /// CURRENT night: its wake within [kPinWakeToleranceSec] of the stored
  /// window's. A pin with no wake (older builds) never qualifies, so the live
  /// final value shows instead of a possibly partial-night pin.
  static Future<int?> headlinePinFor(String day) async {
    final pin = await frozenHeadline();
    final pinWake = pin?.wakeSec;
    if (pin == null || pin.day != day || pinWake == null) return null;
    int? wake, onset;
    try {
      final raw = jsonDecode(await sleepWindowJsonFor(day) ?? '{}');
      // Bare SleepWindow JSON today; older rows wrap it in a `value` envelope.
      final w = raw is Map && raw['value'] is Map ? raw['value'] : raw;
      final ms = w is Map ? w['offset_ms'] : null;
      final on = w is Map ? w['onset_ms'] : null;
      wake = ms is num ? ms ~/ 1000 : null;
      onset = on is num ? on ~/ 1000 : null;
    } catch (_) {/* malformed window → no wake → no pin */}
    if (wake == null ||
        (wake - pinWake).abs() >= kPinWakeToleranceSec ||
        !pinnableNight(wakeSec: wake, onsetSec: onset)) {
      return null;
    }
    return pin.value;
  }

  /// Cursor holding the last FINAL headline readiness shown for a day, plus the
  /// one it replaced, so a changed number is announced instead of silently
  /// swapped ("Updated 8:12 · 2 → 28").
  static const String kHeadlineShownCursor = 'headline_shown';

  /// Record that [value] is the final headline served for [day]; returns the
  /// day's latest change `{from, to, at}` (at = epoch ms) or null if the number
  /// has not changed since it was first shown.
  static Future<Map<String, int>?> noteHeadlineShown(
          String day, int value) async =>
      // One transaction: overlapping getToday calls must not write back a
      // stale read and walk the "from" side of the note backwards.
      (await instance).transaction((txn) async {
    Map? cur;
    try {
      final d = jsonDecode(
          await getCursor(kHeadlineShownCursor, txn: txn) ?? 'null');
      if (d is Map && d['day'] == day && d['value'] is num) cur = d;
    } catch (_) {/* malformed → start over */}
    if (cur != null && (cur['value'] as num).round() == value) {
      final prev = cur['prev'], at = cur['at'];
      return prev is num && at is num
          ? {'from': prev.round(), 'to': value, 'at': at.toInt()}
          : null;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    await setCursor(
      kHeadlineShownCursor,
      jsonEncode({
        'day': day,
        'value': value,
        if (cur != null) 'prev': (cur['value'] as num).round(),
        if (cur != null) 'at': now,
      }),
      txn: txn,
    );
    return cur == null
        ? null
        : {'from': (cur['value'] as num).round(), 'to': value, 'at': now};
  });

  /// Pin [value] as the frozen readiness headline for [day] (overwrites any
  /// prior pin — first-complete-settle-per-day is enforced by the caller).
  /// [wakeSec] is the wake of the night it was pinned on.
  static Future<void> setFrozenHeadline(String day, int value, {int? wakeSec}) =>
      setCursor(
        kFrozenHeadlineCursor,
        jsonEncode({
          'day': day,
          'value': value,
          'wake_sec': ?wakeSec,
        }),
      );

  /// Persist a sync batch atomically: the raw records, their samples, AND the
  /// continuation cursor in ONE transaction. This is the durable half of the
  /// safe-trim invariant — it MUST return before the engine writes the ACK frame.
  /// Advances counter_hw / rec_ts_hw to the batch max so a restart resumes cleanly.
  ///
  /// [onCheckpoint], if given, is called synchronously at each of the three
  /// phases (decoded+archive queued, decoded+archive committed, cursor
  /// advanced) — field diagnosability without giving up the single-txn
  /// atomicity: the checkpoint calls are pure logging, wrapped so a
  /// misbehaving callback can never abort a real commit. db.dart itself stays
  /// logging-framework-free (no Flutter dependency); callers pass their own
  /// logger (e.g. ble_engine.dart's `_log`, background_sync.dart's `debugPrint`).
  /// Times the ACK-gating commit ran at a weaker durability level than
  /// intended, because `PRAGMA synchronous=FULL` was refused or did not stick.
  /// Not fatal (see the pragma block below) but never silent.
  static int _syncFullDowngrades = 0;

  /// Serialises the ACK-gating commit process-wide.
  ///
  /// `PRAGMA synchronous` is PER-CONNECTION and there is one sqflite
  /// connection per isolate, so two overlapping [commitSyncBatch] calls
  /// interleave their FULL/NORMAL brackets: the inner one's `finally` restores
  /// NORMAL while the outer transaction is still open, and the outer commit —
  /// the one an ACK is about to be written for — silently runs at NORMAL. Two
  /// bands offloading at once is the concurrency this exists for; today the
  /// offload processor is single-flight and BandOwnership yields the headless
  /// drain, which is the serialization this replaces with a mechanism.
  ///
  /// Same shape as `withScanLock` (`lib/ble/ble_state.dart`), copied rather
  /// than imported because that file depends on Flutter and this one must not.
  ///
  /// ponytail: ONE global lock, so two bands' commits queue rather than run
  /// concurrently. That is correct anyway — they share one SQLite write lock —
  /// and per-device locks would not help. Revisit only if a measured
  /// throughput problem appears, which needs two simultaneously-offloading
  /// bands and has never been observed.
  // No refcount: the gate serialises, so the bracket is never nested. A count
  // would be dead code whose only reachable state is a leak.
  static Future<void> _commitGate = Future.value();

  static Future<T> _withCommitGate<T>(Future<T> Function() body) {
    final completer = Completer<T>();
    _commitGate = _commitGate.then((_) async {
      try {
        completer.complete(await body());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  static Future<void> commitSyncBatch(
    List<RawRecord> raws,
    List<Sample?> samples, {
    String? trimToken,
    Map<String, String>? extraCursors,
    List<ArchiveRecord>? archives,
    /// Rows from a band with no framed record to decode — a notify sensor's
    /// beats, a ring's stamped temperature. Queued into the SAME transaction
    /// as [raws], so a source with no flash still gets the one durable write
    /// path and the one conflict policy. Null on every WHOOP commit, where it
    /// costs exactly one null check.
    List<NeutralSample>? neutrals,
    /// `SampleBatch.beatSpans`: stretches whose stored beats [neutrals] replace.
    List<(int, int)> beatSpans = const [],
    // WHOOP MG raw ECG (R16) records recovered by this burst. Same
    // transaction as everything else here — they have no other durable home.
    List<EcgRawPacket>? ecgRawPackets,
    void Function(String)? onCheckpoint,
    String? deviceFamily,
    String deviceId = kPrimaryDeviceId,
    // Per-signal (InputSignal.name) tolerance for the coverage writer's
    // "still the same interval" gap check. db.dart cannot read a
    // BandAdapter's declared cadence (it imports nothing from lib/ble/), so
    // the host supplies it; a signal absent from the map defaults to
    // 2*kBucket (120s) inside [_extendCoverageVia].
    Map<String, int>? coverageToleranceSec,
    // [ResetGate.generation] when the writing session began. Checked inside
    // the commit gate, where it cannot be raced: a batch from a session that
    // started before a "delete everything" is refused even once the reset has
    // finished and the gate is down again. Null checks only that no reset is
    // running right now.
    int? resetGeneration,
  }) =>
      _withCommitGate(() => _commitSyncBatchLocked(
            raws,
            samples,
            trimToken: trimToken,
            extraCursors: extraCursors,
            archives: archives,
            neutrals: neutrals,
            beatSpans: beatSpans,
            ecgRawPackets: ecgRawPackets,
            onCheckpoint: onCheckpoint,
            deviceFamily: deviceFamily,
            deviceId: deviceId,
            coverageToleranceSec: coverageToleranceSec,
            resetGeneration: resetGeneration,
          ));

  static Future<void> _commitSyncBatchLocked(
    List<RawRecord> raws,
    List<Sample?> samples, {
    String? trimToken,
    Map<String, String>? extraCursors,
    List<ArchiveRecord>? archives,
    List<NeutralSample>? neutrals,
    List<(int, int)> beatSpans = const [],
    // WHOOP MG raw ECG (R16) records recovered by this burst. Same
    // transaction as everything else here — they have no other durable home.
    List<EcgRawPacket>? ecgRawPackets,
    void Function(String)? onCheckpoint,
    // Which strap this batch came off, from the LIVE LINK (the engine pins it at
    // service discovery). Null = the caller could not name it, which lands as
    // NULL = unknown provenance. Never defaulted to gen4.
    String? deviceFamily,
    // WHICH PHYSICAL DEVICE these rows belong to (see [kPrimaryDeviceId]).
    String deviceId = kPrimaryDeviceId,
    Map<String, int>? coverageToleranceSec,
    int? resetGeneration,
  }) async {
    // A batch queued on the gate before "delete everything" started reaches
    // here only after the wipe ([wipeAll] runs on the same gate). Every
    // caller re-checks ResetGate before calling, but this one runs LATER than
    // any of those checks, so it is the one that cannot be raced. Thrown, so
    // the caller keeps its buffer and never ACKs.
    if (resetGeneration == null
        ? ResetGate.active
        : ResetGate.changedSince(resetGeneration)) {
      throw StateError('data reset in progress');
    }
    // NEUTRAL ROWS BELONG TO A NON-PRIMARY DEVICE. "" is the primary band
    // permanently (see kPrimaryDeviceId); a neutral-sample writer is by
    // definition a band with no framed record, which the primary is not.
    assert(
      neutrals == null || neutrals.isEmpty || deviceId != kPrimaryDeviceId,
      'neutral rows belong to a non-primary device; "" is the primary band '
      'permanently (see kPrimaryDeviceId).',
    );
    // AND THEY MUST NAME THEIR SOURCE. `source` is what separates a secondary
    // band's rows from the primary's: NULL there IS the primary band
    // (kPrimaryBandSourceSql) and is admitted by derivableSourceSql(), so an
    // unnamed neutral row would not merely lose provenance — it would be read
    // as the strap's own. Refused rather than asserted: a release build must
    // not be the one place this can happen, and the caller (BandHost) already
    // re-buffers a failed batch. Every writer today passes `adapter.id`.
    if (neutrals != null && neutrals.isNotEmpty && deviceFamily == null) {
      throw ArgumentError.notNull('deviceFamily');
    }
    void checkpoint(String msg) {
      try {
        onCheckpoint?.call(msg);
      } catch (_) {
        /* a logging callback must never affect the commit */
      }
    }

    final db = await instance;
    // POWER-LOSS DURABILITY WINDOW. This is the ACK-gating commit: once it
    // returns, the caller writes the BLE batch-ACK and the band trims its flash.
    // Under WAL + synchronous=NORMAL (the default this connection opens with) a
    // commit is durable only at the next checkpoint — so a kernel panic /
    // battery-yank AFTER the ACK but BEFORE the -wal is checkpointed loses these
    // just-committed rows from the phone while they are already gone from the
    // band. Raise durability to FULL (fsync AT commit) for THIS commit only,
    // leaving every other path at NORMAL — they are all recomputable and FULL
    // everywhere is brutally slow. `synchronous` is per-connection and CANNOT be
    // changed mid-transaction, so it is set on the connection BEFORE
    // db.transaction opens and reset AFTER it commits. The reset lives in a
    // finally: a leaked FULL from a throwing commit would fsync every subsequent
    // write on this connection forever. `PRAGMA synchronous=FULL/NORMAL` returns
    // NO rows → execute() (not rawQuery), kept non-fatal like the open-time
    // PRAGMAs so a PRAGMA throw can never fail a durable commit. Every ACK-gating
    // commit — the foreground drain AND the headless iOS-restore recovery drain
    // (background_sync.dart) — funnels through here, so this one choke point
    // covers them all. `synchronous` is per-connection, so the bracket is only
    // safe because these drains never OVERLAP on a shared connection: the offload
    // processor is single-flight (ble_engine.dart) and BandOwnership makes the
    // headless drain yield when the foreground owns the band. Do not add a second
    // concurrent caller of commitSyncBatch on the main-isolate connection without
    // reinstating that serialization — a mid-window reset would silently
    // downgrade this commit back to NORMAL.
    // Best-effort, and deliberately NOT fatal. Failing the commit when the
    // upgrade is refused would mean never committing, therefore never ACKing,
    // therefore never trimming — the strap re-floods the same backlog forever
    // and sync is dead on any platform that rejects the pragma. NORMAL under
    // WAL still commits atomically; FULL narrows the power-loss window, it is
    // not itself the safe-trim invariant.
    //
    // What it must not do is fail SILENTLY, which is what "best-effort" meant
    // before: read it back, so a downgrade shows up in the log and the counter
    // instead of being invisible for the life of the install.
    try {
      await db.execute('PRAGMA synchronous=FULL');
      final got = await db.rawQuery('PRAGMA synchronous');
      final level = got.isEmpty ? null : got.first.values.firstOrNull;
      // 2 == FULL. sqflite reports the numeric level.
      if (level is num && level.toInt() != 2) {
        _syncFullDowngrades++;
        checkpoint(
          '[DB] synchronous=FULL did not take (reads back as '
          '$level) — the ACK-gating commit is running at a weaker '
          'durability level (downgrades_total=$_syncFullDowngrades).',
        );
      }
    } catch (e) {
      _syncFullDowngrades++;
      checkpoint(
        '[DB] PRAGMA synchronous=FULL was refused ($e) — the '
        'ACK-gating commit is running at NORMAL '
        '(downgrades_total=$_syncFullDowngrades).',
      );
    }
    try {
      await db.transaction((txn) async {
        // Read the existing high-water THROUGH the txn — never via the global db
        // handle, which would deadlock against this same open transaction.
        final kCounter = cursorKeyFor('counter_hw', deviceId);
        final kRecTs = cursorKeyFor('rec_ts_hw', deviceId);
        var maxCounter = await _cursorIntVia(txn, kCounter) ?? 0;
        var maxRecTs = await _cursorIntVia(txn, kRecTs) ?? 0;
        // For the coverage writer (§6.5): each record's OWN second, parallel to
        // `samples`, never the cursor high-water (which predates the batch and
        // would claim coverage for seconds this commit never touched) and never
        // a single batch-wide span (which would claim every signal for every
        // second any signal appeared in — see [_extendCoverageVia]).
        // Sized off `samples`, not `raws`: the raws loop only walks
        // `raws.length`, and a caller that passed a longer sample list must not
        // trip the parallel-length assert. An unvisited slot stays 0, which
        // [_extendCoverageVia] reads as "no second", so it claims nothing.
        final sampleSecs = List<int>.filled(samples.length, 0);
        final rrOnly = <int>{};
        // CHUNKED BATCH: sqflite serialises an ENTIRE batch's operations+args into
        // ONE platform-channel message, and the native side builds a single
        // ArrayList of every argument. A large backlog offload (raws in the
        // hundreds-of-thousands) blew the native heap in SqlCommand.getSqlArguments
        // → OutOfMemoryError (Crashlytics 0.9.13). Committing in bounded chunks
        // flushes and frees each message's args. These commits all happen INSIDE
        // the single `db.transaction` below, so the safe-trim invariant holds: the
        // whole offload (raw_archive + samples + decoded_onehz + decoded_rr +
        // cursor) is still one atomic transaction — every row is durable before the
        // caller echoes the HISTORY_END trim token, or none is.
        const chunkOps = 4000;
        var batch = txn.batch();
        var ops = 0;
        Future<void> flushChunk() async {
          if (ops == 0) return;
          await batch.commit(noResult: true);
          batch = txn.batch();
          ops = 0;
        }

        // SAFE-TRIM INVARIANT: archive the undecodable records in the SAME
        // transaction as the raw records + trim cursor, so they are durably set
        // aside BEFORE the caller writes the batch-ACK that lets the band trim.
        if (archives != null) {
          for (final a in archives) {
            batch.insert(
              rawArchiveTable,
              rawArchiveRow(
                deviceId: deviceId,
                hex: a.hex,
                counter: a.counter,
                packetType: a.packetType,
                recTs: a.recTs,
                capturedAt: a.capturedAt,
                reason: a.reason,
              ),
              conflictAlgorithm: ConflictAlgorithm.ignore,
            );
            if (++ops >= chunkOps) await flushChunk();
          }
        }
        // SAFE-TRIM INVARIANT, same rule: the raw ECG records land in this
        // transaction, before the ACK that lets the band trim them.
        if (ecgRawPackets != null) {
          for (final e in ecgRawPackets) {
            batch.insert('ecg_raw_packet', {
              'hex': e.hex,
              'device_id': e.deviceId,
              'sequence': e.sequence,
              'strap_seconds': e.strapSeconds,
              'strap_subsec': e.strapSubsec,
              'captured_at': e.capturedAt,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
            if (++ops >= chunkOps) await flushChunk();
          }
        }
        for (var i = 0; i < raws.length; i++) {
          final raw = raws[i];
          final recTs = _recTsFor(raw);
          final sample = samples[i];
          if (sample != null) {
            batch.insert('samples', {
              'device_id': deviceId,
              // From `ts`, not `recTs`: `toDbMap` writes `ts: sample.tsEpoch`
              // and the migration derives `ts_ms` from `ts`, so the key and the
              // column it is built from must not be allowed to disagree.
              'ts_ms': sample.tsEpoch * 1000,
              'counter': raw.counter,
              ...sample.toDbMap(),
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
            ops++;
          }
          ops += _queueDecodedOneHz(
            batch,
            raw,
            sample,
            deviceFamily: deviceFamily,
            deviceId: deviceId,
          );
          if (raw.counter > maxCounter) maxCounter = raw.counter;
          if (recTs > maxRecTs) maxRecTs = recTs;
          sampleSecs[i] = recTs;
          if (_isGen4R10LiteHistorical(raw.hex)) rrOnly.add(i);
          if (ops >= chunkOps) await flushChunk();
        }
        // NEUTRAL ROWS. No flash counter to advance maxCounter from — both
        // current writers (ble_hrs, oura) hard-code counter: 0 and leave a
        // ponytail note saying so; maxCounter stays a WHOOP-only concept.
        for (final (from, to) in beatSpans) {
          batch.rawDelete(
            'DELETE FROM decoded_rr '
            'WHERE device_id = ? AND ts_ms BETWEEN ? AND ?',
            [deviceId, from * 1000, to * 1000],
          );
          ops++;
        }
        if (neutrals != null) {
          for (final n in neutrals) {
            ops += _queueNeutralOneHz(
              batch,
              n,
              // Non-null by the refusal at the top of this method.
              deviceFamily: deviceFamily!,
              deviceId: deviceId,
            );
            if (n.tsEpoch > maxRecTs) maxRecTs = n.tsEpoch;
            if (ops >= chunkOps) await flushChunk();
          }
        }
        checkpoint(
          'decoded_archive_queued raws=${raws.length} '
          'archives=${archives?.length ?? 0} '
          'ecg_raw=${ecgRawPackets?.length ?? 0}',
        );
        await flushChunk();
        checkpoint('decoded_archive_committed');
        // COVERAGE, in the same transaction as the rows it describes — so an
        // interval can never claim a second whose row did not commit, and the
        // safe-trim invariant covers both. See _extendCoverageVia.
        await _extendCoverageVia(
          txn,
          deviceId: deviceId,
          samples: samples,
          sampleSecs: sampleSecs,
          rrOnly: rrOnly,
          neutrals: neutrals,
          toleranceSec: coverageToleranceSec,
          deviceFamily: deviceFamily,
        );
        // Only a real record moves the frontier. A commit that banked none (a
        // bare HISTORY_END token, gate-dropped archives) on an install with no
        // cursor yet would otherwise persist '0', which every `?? fallback`
        // reader takes as a real frontier at the 1970 epoch.
        if (maxCounter > 0) {
          await setCursor(kCounter, '$maxCounter', txn: txn);
        }
        if (maxRecTs > 0) {
          await setCursor(kRecTs, '$maxRecTs', txn: txn);
        }
        if (trimToken != null) {
          await setCursor(cursorKeyFor('strap_trim', deviceId), trimToken,
              txn: txn);
        }
        if (extraCursors != null) {
          for (final e in extraCursors.entries) {
            await setCursor(e.key, e.value, txn: txn);
          }
        }
        checkpoint(
          'cursor_advanced counter_hw=$maxCounter rec_ts_hw=$maxRecTs '
          'trim=${trimToken != null}',
        );
        // Freshness must roll back with the rows and cursor on failure.
        await _writeCaptureFreshness(txn, raws);
      });
    } finally {
      // ALWAYS restore NORMAL — even if the commit threw — so a leaked FULL does
      // not fsync every subsequent write on this connection. Non-fatal.
      try {
        await db.execute('PRAGMA synchronous=NORMAL');
      } catch (_) {
        /* non-fatal — see open-time PRAGMA discipline */
      }
    }
  }

  // ── DERIVED STORE (permanent, rich) ────────────────────────────────────────
  // The on-device analytics output, keyed by physiological day (wake-to-wake;
  // the `date` label is edge-supplied, display-only). These rows are PERMANENT —
  // raw is pruned after derivation (rawRetentionDays) but the derived bundle is
  // the long-term system of record the UI reads from. See lib/compute/.
  static Future<void> _createDerived(Database db) async {
    // derived_day — one row per physiological day. `payload_json` is the full
    // result bundle (all clinical/sleep/respiration/motion/wellness/human metrics,
    // each keeping its tier/confidence/inputs_used) PLUS the per-minute/curve
    // series the UI needs (HR curve, HRV timeline, hypnogram). Frequently queried
    // scalars are indexed into columns for cheap trends.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS derived_day (
        date TEXT PRIMARY KEY,
        payload_json TEXT NOT NULL,
        version INTEGER NOT NULL,
        last_raw_ts INTEGER NOT NULL,
        computed_at INTEGER NOT NULL,
        rhr REAL,
        rmssd REAL,
        readiness REAL
      )
    ''');
    // baselines — rolling personal baselines, so a derivation pass reuses stored
    // state instead of refolding full history each time.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS baselines (
        key TEXT PRIMARY KEY,
        payload_json TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    // metric_series — long-format scalars for trends / sparklines.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS metric_series (
        date TEXT NOT NULL,
        key TEXT NOT NULL,
        value REAL,
        PRIMARY KEY (date, key)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_metric_series_key ON metric_series(key, date)',
    );
    await _createMetricSeriesVersion(db);
  }

  /// metric_series_version — which build's maths produced a day's scalars.
  ///
  /// `day_result` is versioned (PK day_id, algo_version); `metric_series` is
  /// not, and cannot become so — `v_metric` and `v_daily` are pivots over it
  /// and `v_daily` is in the coach's allow-list, so widening the PK changes
  /// what the coach sees. So the stamp lives beside it, one row per day.
  ///
  /// WHAT IT IS FOR. Days lock at finalized ~48 h after wake and are never
  /// recomputed on a bump, and the 1 Hz substrate is gone at
  /// `rawRetentionDays`, so a March day physically cannot be re-derived in
  /// December. `kAlgoVersion` moved 65 → 66 → 68 inside two weeks. A 12-month
  /// chart therefore splices values from several different algorithms with
  /// nothing marking the seams. This does NOT make those values comparable —
  /// nothing can. It makes the incomparability VISIBLE, so a change-point
  /// search can refuse to run across a seam instead of reporting the day the
  /// maths changed as a finding about the user.
  static Future<void> _createMetricSeriesVersion(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS metric_series_version (
        date TEXT PRIMARY KEY,
        algo_version INTEGER NOT NULL,
        source TEXT
      )
    ''');
    // v43 (export-provenance): `source` — WHO produced this day's scalars.
    // ONE table with L13, not two: same day key, same write, same read.
    //
    // `v_daily` is a pure pivot over `metric_series` with no source and no
    // version, so an imported vendor snapshot day and a 1 Hz-derived day are
    // BYTE-IDENTICAL in an export. A file presenting another vendor's derived
    // score beside your band's measured one, unlabelled, is the export
    // surface's version of the fabricated-number law.
    //
    // 'band' means this app derived the day from 1 Hz records. NULL means
    // UNKNOWN and is NEVER retro-filled with a guess — every day written before
    // this column existed reads NULL, and `csvField` already renders that as an
    // empty cell rather than a claim.
    //
    // Hand it back on a table an older build created without it. This helper
    // takes a `DatabaseExecutor` (it is called from inside a transaction), so
    // it cannot use `_addColumnIfMissing`; the throw when the column is already
    // there is the check.
    try {
      await db.execute(
        'ALTER TABLE metric_series_version ADD COLUMN source TEXT',
      );
    } catch (_) {
      /* already present */
    }
    // WHICH BAND'S UNITS this day's scalars are in (B5). Same table, same
    // write, same read as `source` — and the same rules: nullable, no DEFAULT,
    // NEVER retro-filled, because a guessed provenance is worse than none.
    //
    // This is live TODAY on a gen4→gen5 swap, with no second device involved:
    // `skin_temp_adc` holds gen4 ADC COUNTS on one side of the swap and gen5
    // CENTI-DEGREES on the other, under one `metric_series` key, feeding one
    // 28-day baseline that every nightly z-score is taken against. The seam is
    // a step change in the units, not in the person.
    //
    // NOT the same as [_importedDatesSql]'s question. Imported days are ANOTHER
    // ALGORITHM'S OUTPUT and are masked out of every baseline. A foreign family
    // is this app's own maths over a different sensor, so it is masked
    // PER-METRIC — only where the seam makes the number WRONG (different
    // units), never merely noisier. See [foreignFamilyDates].
    try {
      await db.execute(
        'ALTER TABLE metric_series_version ADD COLUMN device_family TEXT',
      );
    } catch (_) {
      /* already present */
    }
    // v51: WHICH DEVICES contributed to this day at all, and WHICH PRIORITY
    // ORDER was in force when it derived.
    //
    // Same rules as `source` and `device_family` above, and they matter more
    // here: nullable, NO DEFAULT, and NEVER retro-filled. A day derived before
    // this column existed has no recorded contributor set, and the honest
    // answer is "not recorded" — attributing it to the primary by assumption
    // would fabricate the one fact this column exists to carry.
    //
    // `coverage_devices` is a comma-joined device_id list, not JSON: it is read
    // as a set for a label ("Ring + Band") and written once per day. A day with
    // one contributor writes that one id, so a single-device install's column
    // reads '' — which is the primary, and is not the same as NULL.
    //
    // `priority_hash` is a short hash of the priority order, for the same
    // reason `algo_version` is here: a change-point search must refuse to run
    // across a priority seam rather than report the day the arbitration
    // changed as a finding about the user.
    for (final c in const ['coverage_devices TEXT', 'priority_hash TEXT']) {
      try {
        await db.execute('ALTER TABLE metric_series_version ADD COLUMN $c');
      } catch (_) {
        /* already present */
      }
    }
    // PER-(date, key) METHOD AND CLASS, beside the per-day stamp above and
    // NOT a column of it or of `metric_series`: both are pivoted into views
    // (and pinned by the band's freeze goldens), so a new column would move
    // every existing day's row. `method` is the method that produced the
    // value; `family` its method family (`hr_1hz`, `hr_1min`, `hr_5min`, or
    // `device`); `class` is ours / device / estimated. Baselines are kept per
    // method family off `family`.
    // Additive, no backfill: a day written before it has no row here, which
    // reads as unknown and is never guessed at.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS metric_method (
        date TEXT NOT NULL,
        key TEXT NOT NULL,
        method TEXT NOT NULL,
        family TEXT NOT NULL,
        class TEXT NOT NULL,
        PRIMARY KEY (date, key)
      )
    ''');
  }

  /// Backfill the stamp from `day_result`, which has carried the version all
  /// along. `INSERT OR IGNORE`, so a stamp already written by [putDayResult]
  /// wins — that one is exact, this one infers.
  ///
  /// `skipped`/`partial` rows are excluded because those passes do not write
  /// `metric_series` at all (see [putDayResult]), so their version never
  /// produced the values being stamped. MAX per day is the same rule the serve
  /// seam uses; it is only wrong for a day last written by a ROLLED-BACK build,
  /// and going forward [putDayResult] records that case exactly.
  static Future<void> _backfillMetricSeriesVersion(Database db) async {
    // `day_result` may not exist yet on an upgrade path that has not reached
    // the rung which creates it (or on a DB that never had it). A SELECT from a
    // missing table throws, and a throw inside onUpgrade rolls the WHOLE ladder
    // back and quarantines the user's database — the standing trap this file is
    // full of guards against. Nothing to infer from, so infer nothing.
    if ((await _columnsOf(db, 'day_result')).isEmpty) return;
    await db.execute(
      'INSERT OR IGNORE INTO metric_series_version (date, algo_version) '
      'SELECT day_id, MAX(algo_version) FROM day_result '
      'WHERE skipped = 0 AND partial = 0 GROUP BY day_id',
    );
  }

  /// `{date -> method family}` for [key]'s stored values (`metric_method`).
  /// A day with no row is absent: unknown, never guessed.
  static Future<Map<String, String>> metricFamilies(String key) async {
    final db = await instance;
    return {
      for (final r in await db.query('metric_method',
          columns: ['date', 'family'], where: 'key = ?', whereArgs: [key]))
        r['date'] as String: r['family'] as String,
    };
  }

  /// The dates whose stored [key] is a wearable's estimate, or a row its
  /// column serves as unavailable (`metric_method.class`): not a measurement
  /// a plain trend line may draw.
  static Future<Set<String>> metricNotOursDates(String key, {DatabaseExecutor? executor}) async {
    final db = executor ?? await instance;
    return {
      for (final r in await db.query('metric_method',
          columns: ['date'],
          where: "key = ? AND class IN ('estimated', 'unavailable')",
          whereArgs: [key]))
        r['date'] as String,
    };
  }

  /// The algo version behind each day's `metric_series` scalars, oldest first.
  /// Days with no stamp are simply absent — never guessed at.
  static Future<List<Map<String, dynamic>>> metricSeriesVersions({DatabaseExecutor? executor}) async {
    final db = executor ?? await instance;
    return db.query('metric_series_version', orderBy: 'date ASC');
  }

  // ── VERSIONED IMMUTABLE DERIVED STORE (ARCHITECTURE_V2 invariant 6) ─────────
  // day_result — one row per (physiological day, algo_version). Derived rows are
  // IMMUTABLE per version: an algo_version bump writes a NEW row (never mutates).
  // The serve seam reads the LATEST algo_version per day_id. A day stays
  // recomputable for ~48 h after its wake (finalized=0); then it LOCKS
  // (finalized=1) and is no longer recomputed even on a version bump.
  static Future<void> _createDayResult(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS day_result (
        day_id TEXT NOT NULL,
        algo_version INTEGER NOT NULL,
        payload_json TEXT NOT NULL,
        window_json TEXT NOT NULL DEFAULT '{}',
        computed_at INTEGER NOT NULL,
        finalized INTEGER NOT NULL DEFAULT 0,
        rhr REAL,
        rmssd REAL,
        readiness REAL,
        skipped INTEGER NOT NULL DEFAULT 0,
        partial INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day_id, algo_version)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_day_result_day ON day_result(day_id, algo_version)',
    );
  }

  /// journal_metric — the numeric half of a journal entry.
  ///
  /// The `journal` table holds a tag set and a note, which can only ever
  /// answer "did this happen today". A field that carries a NUMBER — three
  /// coffees, 700 ml of water, mood 4 out of 5 — carries a dose, and that is
  /// usually the actual question. Kept in its own table rather than as columns
  /// on `journal` so a user-defined field costs a row, not a migration.
  ///
  /// One row per (day, field): the value is the day's TOTAL for a dose-like
  /// field and the day's single reading for a rating.
  ///
  /// `at_min` is local minutes past midnight for the LATEST occurrence, and is
  /// null for anything without a meaningful time. It exists because when a
  /// dose landed can matter more than its size — the sleep-relevant fact about
  /// caffeine is the last cup, not the total.
  static Future<void> _createJournalMetric(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS journal_metric (
        date TEXT NOT NULL,
        field TEXT NOT NULL,
        value REAL NOT NULL,
        at_min INTEGER,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (date, field)
      )
    ''');
    // Correlations read one field across every day, so the index is on the
    // field first — the primary key already covers day-scoped reads.
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_journal_metric_field '
      'ON journal_metric(field, date)',
    );
  }

  /// journal_field_def — definitions for USER-INVENTED numeric fields only.
  ///
  /// Built-in fields live in `lib/data/journal_fields.dart` as code, because a
  /// definition that ships with the app should not be editable data. A custom
  /// field has nowhere else to record what its number means, and without a
  /// unit and a ceiling its values render as bare numbers and its entry has no
  /// bounds — so it gets a row.
  ///
  /// Deleting a definition deliberately does NOT delete its history: those
  /// readings were still real. They render unlabelled until the field is
  /// defined again.
  static Future<void> _createJournalFieldDef(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS journal_field_def (
        key TEXT PRIMARY KEY,
        label TEXT NOT NULL,
        kind TEXT NOT NULL,
        unit TEXT NOT NULL DEFAULT '',
        max_value REAL NOT NULL,
        step REAL NOT NULL,
        has_time INTEGER NOT NULL DEFAULT 0,
        weekdays INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');
  }

  /// lab_result — hand-entered blood work, and definitions for user-defined
  /// markers.
  ///
  /// Keyed on (marker, taken_on) so re-entering the same draw corrects it
  /// rather than stacking duplicates; two genuinely different draws on one day
  /// are rare enough that correcting a typo is the case worth optimising for.
  ///
  /// `unit` is stored per row rather than looked up from the catalogue, so a
  /// value keeps the unit it was entered under even if a later release changes
  /// the marker's canonical unit. Silently reinterpreting 400 ng/mL as
  /// 400 nmol/L would be a fabrication of the worst kind.
  ///
  /// NOT day-scoped, NOT pruned, and deliberately NOT removed by `deleteDays`.
  /// A lab result belongs to the date the blood was drawn, not to a band-data
  /// day. "Delete this day" in the data manager is about reclaiming space from
  /// sensor data; a blood test is neither sensor data nor large, it was typed
  /// in by hand on a different screen, and it has its own delete there. Losing
  /// a year-old blood panel because the band data from that date was cleared
  /// would be a genuinely surprising deletion.
  ///
  /// Indexed by its PRIMARY KEY alone — `(marker, taken_on)` already gives
  /// SQLite an implicit index on exactly the columns every read here filters
  /// and orders by, so a second one would only be another b-tree to maintain.
  static Future<void> _createLabTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS lab_result (
        marker TEXT NOT NULL,
        taken_on TEXT NOT NULL,
        value REAL NOT NULL,
        unit TEXT NOT NULL,
        note TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (marker, taken_on)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS lab_marker_def (
        key TEXT PRIMARY KEY,
        label TEXT NOT NULL,
        unit TEXT NOT NULL,
        category TEXT NOT NULL,
        decimals INTEGER NOT NULL DEFAULT 1,
        ref_low REAL,
        ref_high REAL,
        created_at INTEGER NOT NULL
      )
    ''');
  }

  /// breathing_session — one row per completed paced-breathing session.
  ///
  /// The coherence score was computed live and then thrown away, so the
  /// feature could tell you how a session went and never whether it was going
  /// anywhere. A score is only meaningful for a pattern that is TRYING to
  /// drive heart-rate oscillation at the paced frequency, so `coherence` is
  /// null for the others rather than a number that grades box breathing on
  /// resonance breathing's exam.
  ///
  /// `pre_rmssd` / `post_rmssd` (MIND-06) are RMSSD over the two QUIET windows
  /// either side of the paced block — never during it. RMSSD rises during slow
  /// breathing as a mechanical consequence of respiratory sinus arrhythmia, so
  /// a during-session number measures the pacing, not any effect of it. Only
  /// the pre→post pair carries information, and only across many sessions.
  /// Both null on every session run without the windows, which is the default.
  static Future<void> _createBreathingSessions(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS breathing_session (
        started_at INTEGER PRIMARY KEY,
        ended_at INTEGER NOT NULL,
        pattern TEXT NOT NULL,
        seconds INTEGER NOT NULL,
        coherence REAL,
        confidence REAL,
        pre_rmssd REAL,
        post_rmssd REAL
      )
    ''');
  }

  /// The MIND-06 window columns on an existing `breathing_session`.
  ///
  /// Additive only, and NOT a ladder rung: `_addColumnIfMissing` is a no-op on
  /// a table this build has not created yet and costs one PRAGMA at open, so
  /// the onOpen repair covers every existing install without spending a schema
  /// version that three other branches are also reaching for.
  static Future<void> _ensureBreathingWindowColumns(Database db) async {
    await _addColumnIfMissing(db, 'breathing_session', 'pre_rmssd', 'REAL');
    await _addColumnIfMissing(db, 'breathing_session', 'post_rmssd', 'REAL');
  }

  /// strength_set / exercise_def — the sets a lift is made of.
  ///
  /// Nothing measures a bench press, so this is the one part of a workout the
  /// user types, and until now there was nowhere to put it: `sessions` has no
  /// exercise, set, rep, load or RPE column, which made every number on the
  /// strength screens unbacked. Hangs off `sessions.id` so strain, calories,
  /// zones and heart rate keep coming from the existing pipeline rather than
  /// being duplicated here.
  ///
  /// `load_kg` is NULLABLE and that is the whole point: a bodyweight pull-up
  /// stored as 0 would make session volume (Σ load × reps) report zero for a
  /// real session. Volume is derived on read and excludes null-load sets,
  /// which the UI states in as many words.
  ///
  /// Derived on read, never stored: total volume, set/rep counts, 1RM
  /// estimates, "vs last session", PR detection.
  static Future<void> _createStrengthTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS strength_set (
        session_id TEXT NOT NULL,
        seq INTEGER NOT NULL,
        exercise_key TEXT NOT NULL,
        set_index INTEGER NOT NULL,
        reps INTEGER,
        load_kg REAL,
        rpe INTEGER,
        hold_sec INTEGER,
        rest_sec INTEGER,
        at_ts INTEGER,
        note TEXT NOT NULL DEFAULT '',
        PRIMARY KEY (session_id, seq)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_strength_set_ex '
      'ON strength_set(exercise_key, at_ts)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS exercise_def (
        key TEXT PRIMARY KEY,
        label TEXT NOT NULL,
        muscles_json TEXT NOT NULL DEFAULT '{}',
        equipment TEXT NOT NULL DEFAULT '',
        unilateral INTEGER NOT NULL DEFAULT 0,
        custom INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');
  }

  /// Append the sets of one strength session, in log order. Idempotent by
  /// (session_id, seq) so a re-save of the same session replaces rather than
  /// duplicates.
  static Future<void> saveStrengthSets(
    String sessionId,
    List<Map<String, Object?>> sets,
  ) async {
    if (sets.isEmpty) return;
    final db = await instance;
    await db.transaction((txn) async {
      for (var i = 0; i < sets.length; i++) {
        await txn.insert('strength_set', {
          ...sets[i],
          'session_id': sessionId,
          'seq': i,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  /// Replace the sets of one strength session, in log order. Deletes any
  /// prior rows for this session before inserting the new list.
  static Future<void> replaceStrengthSets(
    String sessionId,
    List<Map<String, Object?>> sets,
  ) async {
    final db = await instance;
    await db.transaction((txn) async {
      await txn.delete('strength_set',
          where: 'session_id = ?', whereArgs: [sessionId]);
      for (var i = 0; i < sets.length; i++) {
        await txn.insert('strength_set', {
          ...sets[i],
          'session_id': sessionId,
          'seq': i,
        });
      }
    });
  }

  static Future<List<Map<String, Object?>>> strengthSets(
    String sessionId,
  ) async {
    final db = await instance;
    return db.query(
      'strength_set',
      where: 'session_id = ?',
      whereArgs: [sessionId],
      orderBy: 'seq ASC',
    );
  }

  /// Every logged set of the finished sessions, oldest session first, with the
  /// time its session started as `session_ts` (the set's own time when the
  /// session row is gone). The open session is left out: a workout still
  /// running is not a point on a history. [exerciseKey] narrows it to one lift;
  /// a [limit] of 1 asks whether there is anything to show.
  static Future<List<Map<String, Object?>>> strengthProgressRows(
      {String? exerciseKey, int? limit}) async {
    final db = await instance;
    return db.rawQuery('''
      SELECT s.*, se.body_kg,
             COALESCE(se.start_ts, NULLIF(s.at_ts, 0)) AS session_ts
      FROM strength_set s
      LEFT JOIN sessions se ON se.id = s.session_id
      WHERE se.status IS NOT 'live'
        AND (s.reps > 0 OR s.hold_sec > 0)
        AND COALESCE(se.start_ts, NULLIF(s.at_ts, 0)) IS NOT NULL
        ${exerciseKey == null ? '' : 'AND s.exercise_key = ?'}
      ORDER BY session_ts ASC, s.session_id ASC, s.seq ASC
      ${limit == null ? '' : 'LIMIT ?'}
    ''', [?exerciseKey, ?limit]);
  }

  /// Exercises with a set logged since [since] (epoch seconds), newest first.
  static Future<List<String>> exercisesLoggedSince(int since) async {
    final db = await instance;
    final rows = await db.rawQuery('''
      SELECT s.exercise_key,
             MAX(COALESCE(NULLIF(s.at_ts, 0), se.start_ts)) AS last_ts
      FROM strength_set s
      LEFT JOIN sessions se ON se.id = s.session_id
      GROUP BY s.exercise_key
      HAVING last_ts >= ?
      ORDER BY last_ts DESC
    ''', [since]);
    return [for (final r in rows) r['exercise_key'] as String];
  }

  /// Newest-set and best-set candidates per logged exercise. The best is the
  /// longest hold where there is one, else the heaviest set. The caller keeps
  /// the first row per key (most reps wins a tie).
  /// Sets of the open session are left out: they are not last time's.
  /// No window functions: minSdk 26 can ship SQLite older than 3.25.
  static Future<({
    List<Map<String, Object?>> previous,
    List<Map<String, Object?>> best,
  })> strengthHistoryCandidates() async {
    final db = await instance;
    const logged = '''
      WITH logged AS (
        SELECT s.* FROM strength_set s
        LEFT JOIN sessions se ON se.id = s.session_id
        WHERE se.status IS NOT 'live'
      )''';
    final previous = await db.rawQuery('''
      $logged
      SELECT s.*
      FROM logged s
      JOIN (
        SELECT exercise_key, MAX(COALESCE(at_ts, 0)) AS newest_at
        FROM logged
        GROUP BY exercise_key
      ) newest
        ON newest.exercise_key = s.exercise_key
       AND newest.newest_at = COALESCE(s.at_ts, 0)
      ORDER BY s.exercise_key ASC, COALESCE(s.at_ts, 0) DESC,
               s.session_id DESC, s.seq DESC
    ''');
    final best = await db.rawQuery('''
      $logged
      SELECT s.*
      FROM logged s
      JOIN (
        SELECT exercise_key, MAX(load_kg) AS best_load
        FROM logged
        WHERE load_kg IS NOT NULL
        GROUP BY exercise_key
      ) heaviest
        ON heaviest.exercise_key = s.exercise_key
       AND heaviest.best_load = s.load_kg
      ORDER BY s.exercise_key ASC, COALESCE(s.reps, 0) DESC,
               COALESCE(s.at_ts, 0) DESC, s.session_id DESC, s.seq DESC
    ''');
    final holds = await db.rawQuery('''
      $logged
      SELECT s.*
      FROM logged s
      JOIN (
        SELECT exercise_key, MAX(hold_sec) AS longest_sec
        FROM logged
        WHERE hold_sec > 0
        GROUP BY exercise_key
      ) longest
        ON longest.exercise_key = s.exercise_key
       AND longest.longest_sec = s.hold_sec
      ORDER BY s.exercise_key ASC, COALESCE(s.load_kg, 0) DESC,
               COALESCE(s.at_ts, 0) DESC, s.session_id DESC, s.seq DESC
    ''');
    return (previous: previous, best: [...holds, ...best]);
  }

  // ── USER-DATA STORE (journal / cycle / workouts / notifications) ────────────
  // On-device user-entered + locally-generated data. All keyed for idempotent
  // upserts; none of it round-trips to a server (cloud excised).
  static Future<void> _createUserTables(Database db) async {
    // journal — one row per day; tags is a JSON string list, note free text.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS journal (
        date TEXT PRIMARY KEY,
        tags_json TEXT NOT NULL DEFAULT '[]',
        note TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      )
    ''');
    await _createJournalMetric(db);
    await _createJournalFieldDef(db);
    await _createLabTables(db);
    await _createBreathingSessions(db);
    await _createStrengthTables(db);
    // Nutrition (food_entry + food_def) and medication (med_def + med_dose).
    // Both live in their own files with their models and rollup logic — the
    // DDL belongs next to the code that reads it, not two thousand lines away.
    await createNutritionTables(db);
    await createMedTables(db);
    // HYROX sessions and their round segments: hand-recorded race data, so
    // the creator lives here where onCreate, the onOpen repair pass and the
    // export database all run it. CREATE IF NOT EXISTS, so re-running is free.
    await createHyroxTables(db);
    // Triathlon sessions and their segments, same reasoning.
    await createTriathlonTables(db);
    await _createCycleLog(db);
    // sessions — manual/live/auto workouts; status 'live'|'done', zone tallies JSON.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sessions (
        id TEXT PRIMARY KEY,
        start_ts INTEGER NOT NULL,
        end_ts INTEGER,
        type TEXT NOT NULL,
        status TEXT NOT NULL,
        calories REAL,
        strain REAL,
        max_hr INTEGER,
        duration_min INTEGER,
        zone_min_json TEXT,
        steps INTEGER,
        cadence_spm INTEGER,
        hrr_bpm REAL,
        source TEXT NOT NULL DEFAULT 'manual',
        private INTEGER NOT NULL DEFAULT 0,
        device_family TEXT,
        trace_json TEXT,
        trace_samples INTEGER,
        rpe REAL,
        created_at INTEGER NOT NULL
      )
    ''');
    // workout_suggestions — opt-in "did you work out?" auto-detections. Never a
    // real session until the user confirms; `dismissed` hides a rejected one.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS workout_suggestions (
        id TEXT PRIMARY KEY,
        date TEXT NOT NULL,
        start_ts INTEGER NOT NULL,
        end_ts INTEGER NOT NULL,
        avg_bpm INTEGER,
        peak_bpm INTEGER,
        duration_min INTEGER,
        sport TEXT,
        dismissed INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');
    // notifications — locally-generated insight feed (illness/anomaly/temp/readiness).
    await db.execute('''
      CREATE TABLE IF NOT EXISTS notifications (
        id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        title TEXT NOT NULL,
        body TEXT NOT NULL,
        date TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        read INTEGER NOT NULL DEFAULT 0
      )
    ''');
  }

  // Schema 61 and every-open repair; no session scan or backfill.
  static Future<void> _createSessionCeilingRev(Database db) =>
      _ldbCreateSessionCeilingRev(db);

  static Future<void> _createSyncState(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_ledger (
        chunk_id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        status TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        acked_at INTEGER,
        last_error TEXT,
        meta_json TEXT NOT NULL DEFAULT '{}'
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_quarantine (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        kind TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        reason TEXT NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_sync_quarantine_created ON sync_quarantine(created_at)',
    );
  }

  static Future<void> _createComputeState(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS compute_freshness (
        key TEXT PRIMARY KEY,
        payload_json TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS compute_jobs (
        id TEXT PRIMARY KEY,
        type TEXT NOT NULL,
        scope TEXT NOT NULL,
        priority INTEGER NOT NULL DEFAULT 0,
        state TEXT NOT NULL,
        reason TEXT,
        depends_on TEXT,
        input_from_ts INTEGER,
        input_to_ts INTEGER,
        algo_version INTEGER,
        attempts INTEGER NOT NULL DEFAULT 0,
        next_run_at INTEGER,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_compute_jobs_state_pri ON compute_jobs(state, priority DESC, updated_at ASC)',
    );
  }

  static Future<void> _createPrimitiveArtifacts(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sleep_session_candidates (
        day_id TEXT NOT NULL,
        algo_version INTEGER NOT NULL,
        payload_json TEXT NOT NULL,
        computed_at INTEGER NOT NULL,
        PRIMARY KEY(day_id, algo_version)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS wake_day_features (
        day_id TEXT NOT NULL,
        algo_version INTEGER NOT NULL,
        payload_json TEXT NOT NULL,
        computed_at INTEGER NOT NULL,
        PRIMARY KEY(day_id, algo_version)
      )
    ''');
  }

  static Future<void> _ensureSyncStateSchema(Database db) async {
    await _ensureSyncCursorSchema(db);
    await _ensureSyncLedgerSchema(db);
    await _ensureSyncQuarantineSchema(db);
  }

  static Future<void> _dropRawStore(Database db) async {
    await db.execute('DROP TABLE IF EXISTS raw_records');
  }

  /// v42 — THE FROZEN SESSION TRACE. Everything the detail screen draws that is
  /// rebuilt from the 1 Hz substrate on every open: the minute HR curve, the
  /// zone bands, drift, time-to-peak, the recovery curve. `decoded_onehz` is
  /// pruned at `rawRetentionDays`, so every one of those went permanently blank
  /// on a session's fourth day — the summary scalars survived in their own
  /// columns and the whole chart half of the screen did not.
  ///
  /// `trace_samples` is the 1 Hz sample COUNT the trace was built from, kept
  /// with it so a session the band only partly handed over reads as partial
  /// instead of drawing a confident thin line over a sync gap. NOT backfilled —
  /// those seconds are gone; a session that aged out before this shipped has no
  /// trace and never will.
  ///
  /// Its own helper, and NOT [_ensureSessionSchema], because the ladder rung
  /// must not run that one: it also creates an index, which throws on a DB
  /// whose `sessions` table this ladder has not created yet, and a throw inside
  /// onUpgrade quarantines the whole database. `_addColumnIfMissing` is a no-op
  /// on a missing table.
  static Future<void> _ensureSessionTraceColumns(Database db) async {
    await _addColumnIfMissing(db, 'sessions', 'trace_json', 'TEXT');
    await _addColumnIfMissing(db, 'sessions', 'trace_samples', 'INTEGER');
  }

  /// `body_kg` is also kept by strength sessions, for the 1RM of a pull-up or
  /// dip, see `keepsBodyWeight`.
  ///
  /// The weight carried on a ruck (v63), and the body weight it was carried
  /// at, both in kg and both typed by the user: `load_kg` on the setup screen,
  /// `body_kg` in the profile, as the setup screen read it when the session
  /// began. Both reach the row when the session ends. NULL is "not
  /// entered" on every other session and every import. `body_kg` is banked
  /// with the load rather than read from the profile later because a share of
  /// body weight worked out against next year's weight describes a different
  /// outing.
  static Future<void> _ensureSessionLoadColumns(Database db) async {
    await _addColumnIfMissing(db, 'sessions', 'load_kg', 'REAL');
    await _addColumnIfMissing(db, 'sessions', 'body_kg', 'REAL');
  }

  /// A distance the user read off a machine and typed in (v65), in metres.
  /// Its own column, and named for where it came from, so it is never read as
  /// a measurement: a measured distance lives in `workout_route` and this app
  /// has no other way to know one. NULL on every session nobody typed it for.
  static Future<void> _ensureSessionEnteredDistanceColumn(Database db) async {
    await _addColumnIfMissing(db, 'sessions', 'entered_distance_m', 'REAL');
  }

  /// The pauses of a live session (v67): a JSON list of [startMs, endMs],
  /// written at stop. Kept whole through a retime, so undoing one finds them
  /// again. NULL is "not known": no pause, or a session from before this.
  static Future<void> _ensureSessionPausesColumn(Database db) async {
    await _addColumnIfMissing(db, 'sessions', 'pauses_json', 'TEXT');
  }

  static Future<void> _ensureSessionSchema(Database db) async {
    await _addColumnIfMissing(db, 'sessions', 'steps', 'INTEGER');
    await _addColumnIfMissing(db, 'sessions', 'hrr_bpm', 'REAL');
    // Mean HR over the session window. Stored rather than recomputed because
    // the 1 Hz substrate it comes from is pruned at `rawRetentionDays`: without
    // a column every workout older than that permanently loses its average,
    // while `max_hr` (already a column) survives. Additive + nullable, so old
    // rows read NULL — the truth for them — and the read path still recomputes
    // from the substrate while it is there.
    await _addColumnIfMissing(db, 'sessions', 'avg_hr', 'INTEGER');
    // Submax VO2max estimate (ml/kg/min), backfilled from completed km
    // route splits — see `_submaxVo2maxFromSplits` in local_repository_impl.
    // ESTIMATE tier always; absent (NULL) is the honest default, not 0.
    await _addColumnIfMissing(db, 'sessions', 'vo2max_estimate', 'REAL');
    // v43 (TS-09) — SESSION RPE. A SELF-REPORT, and labelled as one everywhere
    // it is ever shown. It exists to score the sessions heart rate cannot see
    // (lifting, climbing, anything intermittent) and its real value is the
    // DISAGREEMENT with TRIMP — a feeling compared against a measurement.
    //
    // NULLABLE WITH NO DEFAULT, and that is load-bearing: the set-level picker
    // already defaults to 7, which is a garbage-data mechanism already running.
    // A session nobody rated must read as UNRATED, not as a 7 somebody typed.
    // Skippable forever.
    await _addColumnIfMissing(db, 'sessions', 'rpe', 'REAL');
    // Private session (v40): the user's "don't surface this one" flag. NOT NULL
    // DEFAULT 0 because every session that already exists was not marked
    // private — absence here is a real answer, not a missing measurement.
    await _addColumnIfMissing(
      db,
      'sessions',
      'private',
      'INTEGER NOT NULL DEFAULT 0',
    );
    // Which strap measured this workout (v41) — see _ensureDeviceFamilyColumns.
    // NULL on every existing row, on a hand-entered session, and on an import:
    // no link produced them, so their provenance is genuinely unknown.
    await _addColumnIfMissing(db, 'sessions', 'device_family', 'TEXT');
    // Measured walking cadence for the session (v43, steps/min) — the median of
    // the gait-like minutes the live 100 Hz pedometer counted (see
    // `ble/live_cadence.dart`). NULL means the session had no walking to have a
    // cadence for, which is most of them: it is an absence, never a 0.
    await _addColumnIfMissing(db, 'sessions', 'cadence_spm', 'INTEGER');
    // Set only by `_reconcileOrphanedLiveWorkout` on a stale `status='live'`
    // row it finalizes without ever having seen the real finish: `end_ts` there
    // is reconcile-time, not a measurement. `_writeOneWorkout` skips any row
    // with this set so that fabricated duration never reaches Apple
    // Health/Health Connect on the next periodic export pass. NOT NULL DEFAULT
    // 0: every existing/normal row really did finish for real.
    await _addColumnIfMissing(
      db,
      'sessions',
      'end_ts_fabricated',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _ensureSessionTraceColumns(db);
    await _ensureSessionLoadColumns(db);
    await _ensureSessionEnteredDistanceColumn(db);
    await _ensureSessionPausesColumn(db);
    // Which workout sensors scored a session ([stampSessionSensor]), one row
    // each: a strap serving both heart-rate services can hand the live
    // source from one to the other mid-workout. A side table, not a
    // `sessions` column: the stamp outlives the sensor's raw rows, which are
    // pruned at `rawRetentionDays`.
    await db.execute(
      'CREATE TABLE IF NOT EXISTS session_sensor '
      '(session_id TEXT NOT NULL, source TEXT NOT NULL, '
      'PRIMARY KEY (session_id, source))',
    );
    // A pre-release build keyed it by session alone; rebuild that shape so a
    // second sensor stops replacing the first. Every open, so a no-op after.
    // One transaction (joined to onUpgrade's from the ladder, real from
    // onOpen), and an orphaned `session_sensor_v1` left by a kill mid-rebuild
    // in an older build is resumed, same as [_migrateLegacyTable].
    await db.transaction((txn) async {
      final orphan = (await txn.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' "
        "AND name = 'session_sensor_v1'",
      )).isNotEmpty;
      if (!orphan) {
        final pk = await txn.rawQuery('PRAGMA table_info(session_sensor)');
        if (pk.any((c) => c['name'] == 'source' && (c['pk'] as int? ?? 0) > 0)) {
          return;
        }
        await txn
            .execute('ALTER TABLE session_sensor RENAME TO session_sensor_v1');
      }
      await txn.execute(
        'CREATE TABLE IF NOT EXISTS session_sensor (session_id TEXT NOT NULL, '
        'source TEXT NOT NULL, PRIMARY KEY (session_id, source))',
      );
      await txn.execute('INSERT OR IGNORE INTO session_sensor '
          'SELECT session_id, source FROM session_sensor_v1');
      await txn.execute('DROP TABLE session_sensor_v1');
    });
    // `sessions` is keyed by a TEXT id, so every read that matters — the
    // workouts list, the activity tab, both `decoded_onehz` HR joins,
    // [sessionsInRange], [liveSessions] — was a full table scan plus a full
    // sort on an unindexed column. Nothing prunes `sessions` either (only an
    // explicit day delete), so the scan grows for the life of the install.
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_sessions_start ON sessions(start_ts)',
    );
  }

  // ── WORKOUT SUGGESTIONS (opt-in auto-detect) ───────────────────────────────
  static Future<void> _createWorkoutSuggestions(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS workout_suggestions (
        id TEXT PRIMARY KEY,
        date TEXT NOT NULL,
        start_ts INTEGER NOT NULL,
        end_ts INTEGER NOT NULL,
        avg_bpm INTEGER,
        peak_bpm INTEGER,
        duration_min INTEGER,
        sport TEXT,
        dismissed INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');
  }

  static Future<void> putWorkoutSuggestion(Map<String, dynamic> row) async {
    await ActivityStore(await instance).reconcile(ActivityKind.workout, [row]);
  }

  static Future<List<Map<String, dynamic>>> activeWorkoutSuggestions() async => [
    for (final s in await ActivityStore(await instance).pending())
      if (s.kind == ActivityKind.workout) {
        ...s.details, 'id': s.id, 'start_ts': s.startTs, 'end_ts': s.endTs,
      },
  ];

  static Future<void> dismissWorkoutSuggestion(String id) async {
    final store = ActivityStore(await instance);
    final suggestion = await store.get(id);
    if (suggestion != null) await store.discard(suggestion);
  }

  // ── COACH READ-ONLY SQL VIEWS (derived-only) ───────────────────────────────
  // Re-created on every open (DROP+CREATE) so a view-shape change takes effect on
  // upgrade. These flatten DERIVED data only; the coach's read-only SQL layer is
  // allow-listed to these views and can never reach raw_records / decoded_*.
  // Every view over day_result selects the LATEST algo_version per day_id.
  // CREATE ... IF NOT EXISTS: two isolates opening at once share one native
  // connection, so their drops and creates can interleave, and a plain CREATE
  // then throws from onOpen and quarantines the file. Each opener's creates
  // follow its own drops, so every view still ends up present.
  static Future<void> _ensureCoachViews(Database db) async {
    const views = [
      'v_metric',
      'v_daily',
      'v_series',
      'v_hypnogram',
      'v_sessions',
      'v_baselines',
      'v_insights',
      'v_ecg_readings',
    ];
    for (final v in views) {
      await db.execute('DROP VIEW IF EXISTS $v');
    }
    // Long-form scalar trends — the natural per-metric time series.
    await db.execute('''
      CREATE VIEW IF NOT EXISTS v_metric AS
      SELECT date, key, value FROM metric_series
      WHERE key <> 'spo2' OR (key = 'spo2'${_validSql('spo2')})
    ''');
    // One row per day, common scalars pivoted from metric_series (no JSON path
    // drift; metric_series is the canonical scalar store).
    await db.execute('''
      CREATE VIEW IF NOT EXISTS v_daily AS
      SELECT date,
        MAX(CASE WHEN key='rhr' THEN value END)            AS resting_hr,
        MAX(CASE WHEN key='rmssd' THEN value END)          AS hrv,
        MAX(CASE WHEN key='sdnn' THEN value END)           AS sdnn,
        MAX(CASE WHEN key='readiness' THEN value END)      AS readiness,
        MAX(CASE WHEN key='strain' THEN value END)         AS strain,
        MAX(CASE WHEN key='resp_rate' THEN value END)      AS resp_rate,
        MAX(CASE WHEN key='stress' THEN value END)         AS stress,
        MAX(CASE WHEN key='efficiency' THEN value END)     AS sleep_efficiency,
        MAX(CASE WHEN key='tst_min' THEN value END)        AS sleep_min,
        MAX(CASE WHEN key='deep_min' THEN value END)       AS deep_min,
        MAX(CASE WHEN key='rem_min' THEN value END)        AS rem_min,
        MAX(CASE WHEN key='light_min' THEN value END)      AS light_min,
        MAX(CASE WHEN key='nap_min' THEN value END)        AS nap_min,
        MAX(CASE WHEN key='steps' THEN value END)          AS steps,
        MAX(CASE WHEN key='calories' THEN value END)       AS active_calories,
        MAX(CASE WHEN key='calories_total' THEN value END) AS total_calories,
        MAX(CASE WHEN key='skin_temp_z' THEN value END)    AS skin_temp_z,
        MAX(CASE WHEN key='lf_hf' THEN value END)          AS lf_hf,
        MAX(CASE WHEN key='hrv_cv' THEN value END)         AS hrv_cv,
        MAX(CASE WHEN key='dip_pct' THEN value END)        AS dip_pct,
        MAX(CASE WHEN key='odi_per_hour' THEN value END)   AS odi_per_hour,
        MAX(CASE WHEN key='worn_min' THEN value END)       AS worn_min,
        MAX(CASE WHEN key='hrr_bpm' THEN value END)        AS hrr_bpm,
        MAX(CASE WHEN key='brv_cv' THEN value END)         AS brv_cv,
        MAX(CASE WHEN key='irregular_rhythm_flag' THEN value END) AS irregular_flag
      FROM metric_series GROUP BY date
    ''');
    // Intra-day curves UNNESTED from the latest day_result bundle. HEAVY — always
    // filter by date AND series. zone_timeline uses 'z'; activity_curve is root.
    //
    // THREE SHAPES, one row each. A curve is stored either legacy
    // (`[{t,v},…]`), grid (`{t0,dt,v[]}`) or offset (`{t0,to[],v[]}`) — see
    // data/series_codec.dart for why. Old rows keep their legacy shape forever,
    // so this view must read all three, and the branch guards are what keep a
    // row from being emitted twice: legacy requires an `array`, grid requires
    // `.dt`, offset requires `.to` AND no `.dt`. The codec never writes both,
    // but "never" is not enforced by the storage layer — a foreign or corrupted
    // curve carrying both fields matched the grid and offset branches at once
    // and silently doubled the curve. The `.dt` precedence also matches
    // SeriesCodec.decodeCurve, so SQL and Dart resolve an ambiguous curve the
    // same way rather than disagreeing.
    //
    // `latest` filters on json_valid first: json_extract raises on a malformed
    // document, and without the guard ONE corrupt payload fails the entire
    // v_series query instead of dropping that one day. Same guard, same reason,
    // as daysWithSleepTst.
    //
    // The grid branch needs no running sum because json_each exposes an array's
    // index as `key`, so t = t0 + key*dt. Verified row-for-row against the
    // pre-codec view on the three tracked bundle fixtures, including a database
    // holding both shapes at once (test/coach_views_series_shapes_test.dart).
    //
    // The offset branch walks `.v` ONCE and indexes into `.to` by that key. The
    // obvious form — json_each over `.to` joined to json_each over `.v` on
    // `key` — is quadratic: SQLite cannot index a table-valued function, so the
    // join degrades to a full cross product of the two and the cost grows with
    // the SQUARE of the curve length. hrv_day, hrv_timeline and resp_day are
    // all irregularly sampled and therefore all offset-encoded, so this is the
    // hot path, not a corner: on 365 real days a `SELECT AVG(v)` measured 877 ms
    // against 89 ms, and on 1440-point curves a 30-day slice took 2.1 s. The
    // `e.key < json_array_length(.to)` bound is what keeps the rewrite
    // row-for-row identical rather than merely equivalent on well-formed data —
    // the join emitted min(len(to), len(v)) rows, and without the bound a `to`
    // shorter than `v` would gain rows with a NULL `t`. Pinned by a query-plan
    // assertion in test/coach_views_series_shapes_test.dart: two nested virtual
    // table scans in this branch is the regression.
    await db.execute('''
      CREATE VIEW IF NOT EXISTS v_series AS
      WITH latest AS (
        SELECT r.day_id, r.payload_json FROM day_result r
        $_servedDayJoin
        WHERE json_valid(r.payload_json)
      ),
      curve(sk, pth, vk) AS (
        SELECT 'hr_curve','\$.series.hr_curve','\$.v'
        UNION ALL SELECT 'strain_curve','\$.series.strain_curve','\$.v'
        UNION ALL SELECT 'hrv_timeline','\$.series.hrv_timeline','\$.v'
        UNION ALL SELECT 'hrv_day','\$.series.hrv_day','\$.v'
        UNION ALL SELECT 'resp_day','\$.series.resp_day','\$.v'
        UNION ALL SELECT 'skin_temp_day','\$.series.skin_temp_day','\$.v'
        UNION ALL SELECT 'zone_timeline','\$.series.zone_timeline','\$.z'
        UNION ALL SELECT 'activity_curve','\$.activity_curve','\$.v'
      )
      SELECT l.day_id AS date, c.sk AS series,
             json_extract(e.value,'\$.t') AS t,
             json_extract(e.value, c.vk) AS v
      FROM latest l JOIN curve c
      JOIN json_each(json_extract(l.payload_json, c.pth)) e
      WHERE json_type(json_extract(l.payload_json, c.pth)) = 'array'
      UNION ALL
      SELECT l.day_id, c.sk,
             json_extract(l.payload_json, c.pth||'.t0')
               + e.key * json_extract(l.payload_json, c.pth||'.dt'),
             e.value
      FROM latest l JOIN curve c
      JOIN json_each(json_extract(l.payload_json, c.pth||'.v')) e
      WHERE json_extract(l.payload_json, c.pth||'.dt') IS NOT NULL
      UNION ALL
      SELECT l.day_id, c.sk,
             json_extract(l.payload_json, c.pth||'.t0')
               + json_extract(l.payload_json, c.pth||'.to['||e.key||']'),
             e.value
      FROM latest l JOIN curve c
      JOIN json_each(json_extract(l.payload_json, c.pth||'.v')) e
      WHERE json_extract(l.payload_json, c.pth||'.dt') IS NULL
        AND json_extract(l.payload_json, c.pth||'.to') IS NOT NULL
        AND e.key < json_array_length(json_extract(l.payload_json, c.pth||'.to'))
    ''');
    // Sleep stage segments (different element shape from the {t,v} curves).
    // Same json_valid guard as v_series and for the same reason: without it one
    // malformed payload_json anywhere in day_result makes this view THROW, so a
    // single corrupt row takes every day's sleep stages away from the coach
    // instead of just its own.
    await db.execute('''
      CREATE VIEW IF NOT EXISTS v_hypnogram AS
      WITH latest AS (
        SELECT r.day_id, r.payload_json FROM day_result r
        $_servedDayJoin
        WHERE json_valid(r.payload_json)
      )
      SELECT l.day_id AS date,
             json_extract(e.value,'\$.start') AS start_ts,
             json_extract(e.value,'\$.end')   AS end_ts,
             json_extract(e.value,'\$.stage') AS stage
      FROM latest l, json_each(json_extract(l.payload_json,'\$.series.hypnogram')) e
    ''');
    // Workouts (incl. HRR + steps). `date` is the session's LOCAL calendar day
    // (device-local, same 'localtime' pattern as dataHistoryDays()) — added so
    // "today's workout" can be resolved with `WHERE date = 'YYYY-MM-DD'`
    // instead of the coach having to convert a local day back into a raw
    // start_ts/end_ts epoch range itself, which silently drifted to UTC
    // (issue #129: coach mis-dated workouts near local-midnight boundaries).
    // Private sessions stay out: this view is what the coach and the CSV
    // export read, and private means hidden from both.
    // A session only a now flag-off device measured serves its scores empty
    // here too (rule R6); [refreshSessionScoreMask] keeps the mask current.
    await db.execute(
      'CREATE TABLE IF NOT EXISTS session_score_mask '
      '(session_id TEXT PRIMARY KEY)',
    );
    await db.execute('''
      CREATE VIEW IF NOT EXISTS v_sessions AS
      SELECT id, start_ts, end_ts,
             strftime('%Y-%m-%d', start_ts, 'unixepoch', 'localtime') AS date,
             type, status,
             CASE WHEN m.session_id IS NULL THEN calories END AS calories,
             CASE WHEN m.session_id IS NULL THEN strain END AS strain,
             CASE WHEN m.session_id IS NULL THEN max_hr END AS max_hr,
             duration_min, steps,
             CASE WHEN m.session_id IS NULL THEN hrr_bpm END AS hrr_bpm,
             source,
             CASE WHEN m.session_id IS NULL THEN zone_min_json END
               AS zone_min_json
      FROM sessions
      LEFT JOIN session_score_mask m ON m.session_id = sessions.id
      WHERE private = 0
    ''');
    // Rolling personal baselines (json_extract; missing paths return NULL safely).
    // Stored in milliseconds; the coach is told every timestamp is in seconds.
    await db.execute('''
      CREATE VIEW IF NOT EXISTS v_baselines AS
      SELECT key,
             json_extract(payload_json,'\$.value')           AS value,
             json_extract(payload_json,'\$.mean')            AS mean,
             json_extract(payload_json,'\$.z')               AS z,
             json_extract(payload_json,'\$.delta')           AS delta,
             json_extract(payload_json,'\$.ratio')           AS ratio,
             json_extract(payload_json,'\$.n')               AS n,
             updated_at / 1000                               AS updated_at
      FROM baselines
    ''');
    // Locally-generated insight / notification feed.
    await db.execute('''
      CREATE VIEW IF NOT EXISTS v_insights AS
      SELECT id, kind, title, body, date, created_at, read FROM notifications
    ''');
    // WHOOP MG ECG readings — SUMMARY ONLY, and from `ecg_reading` ALONE.
    // The coach's structural (btree) guard admits every base table a view
    // reads, so joining ecg_reading_packet or ecg_raw_packet here would make
    // the exact sample bytes / raw frames reachable through run_sql. The
    // bounded waveform envelope is served by the typed get_ecg_reading tool
    // instead. No device_id (band identity) and no free-text notes. `date` is
    // the LOCAL day like v_sessions; start_ts/end_ts are epoch SECONDS.
    await db.execute('''
      CREATE VIEW IF NOT EXISTS v_ecg_readings AS
      SELECT id, start_ts, end_ts,
             strftime('%Y-%m-%d', start_ts, 'unixepoch', 'localtime') AS date,
             wrist, status, category, result_code, avg_hr, quality,
             unreadable_mask, interruptions,
             (end_ts - start_ts) AS duration_s,
             sample_count, sample_rate_hz, sample_unit,
             min_uv, max_uv, rms_uv, missing_segments
      FROM ecg_reading
    ''');
  }

  /// Run a rename → recreate → copy legacy-shape migration ATOMICALLY and
  /// IDEMPOTENTLY.
  ///
  /// The three callers below used to do `ALTER … RENAME`, then `CREATE`, then a
  /// row-by-row copy, then `DROP` — all OUTSIDE any transaction. That is fine
  /// under `onUpgrade` (sqflite wraps the whole ladder in one exclusive txn) but
  /// these also run from `_repairOpenSchema` in `onOpen`, which is NOT wrapped.
  /// A crash / OS kill between the rename and the end of the copy left
  /// `<table>` present AND correctly shaped, so the next open hit the
  /// "already current" early-return and `<table>_legacy` sat there orphaned with
  /// its rows never migrated — losing `strap_trim` / `counter_hw` / `rec_ts_hw`,
  /// i.e. the whole resumable-sync cursor and the safe-trim high-water.
  ///
  /// Now: one transaction — which sqflite JOINS to the already-open `onUpgrade`
  /// transaction when called from the ladder, and opens for real from `onOpen`
  /// — plus an explicit RESUME of an orphan left behind by any older build.
  ///
  /// [isCurrent] decides whether an existing `<table>` is already the new shape.
  /// [copy] must be idempotent (INSERT OR REPLACE on a natural key); set
  /// [copyOnlyIntoEmpty] for a destination with no natural key (autoincrement
  /// id), where re-running a resume would otherwise duplicate rows.
  static Future<void> _migrateLegacyTable(
    Database db, {
    required String table,
    required bool Function(Set<String> columns) isCurrent,
    required Future<void> Function(DatabaseExecutor ex) create,
    required Future<void> Function(
      DatabaseExecutor ex,
      List<Map<String, Object?>> legacyRows,
      int nowMs,
    )
    copy,
    bool copyOnlyIntoEmpty = false,
  }) async {
    final legacy = '${table}_legacy';
    await db.transaction((txn) async {
      Future<bool> exists(String t) async => (await txn.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
        [t],
      )).isNotEmpty;
      Future<Set<String>> columnsOf(String t) async {
        final info = await txn.rawQuery('PRAGMA table_info($t)');
        return {
          for (final c in info)
            if (c['name'] is String) c['name'] as String,
        };
      }

      if (!await exists(legacy)) {
        // Normal path.
        if (!await exists(table)) {
          await create(txn);
          return;
        }
        if (isCurrent(await columnsOf(table))) return;
        await txn.execute('ALTER TABLE $table RENAME TO $legacy');
      }
      // From here on `<table>_legacy` holds the rows of record. `<table>` is
      // either absent (crash between RENAME and CREATE) or the new shape
      // (possibly half-copied, or fully copied by an older build that then
      // died before the DROP) — create it if needed and re-copy; the copy is
      // idempotent, so a repeat is a no-op rather than a duplication.
      if (!await exists(table)) await create(txn);
      final skipCopy =
          copyOnlyIntoEmpty &&
          (Sqflite.firstIntValue(
                    await txn.rawQuery('SELECT COUNT(*) FROM $table'),
                  ) ??
                  0) >
              0;
      if (!skipCopy) {
        await copy(
          txn,
          await txn.query(legacy),
          DateTime.now().millisecondsSinceEpoch,
        );
      }
      await txn.execute('DROP TABLE $legacy');
    });
  }

  static Future<void> _ensureSyncCursorSchema(Database db) =>
      _migrateLegacyTable(
        db,
        table: 'sync_cursor',
        isCurrent: (c) =>
            c.contains('name') &&
            c.contains('value') &&
            c.contains('updated_at'),
        create: _createSyncCursor,
        copy: (ex, legacyRows, now) async {
          for (final row in legacyRows) {
            final name = row['name'] as String?;
            if (name == null || name.isEmpty) continue;
            await ex.insert('sync_cursor', {
              'name': name,
              'value': row['value']?.toString(),
              'updated_at': (row['updated_at'] as num?)?.toInt() ?? now,
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
        },
      );

  static Future<void> _ensureSyncLedgerSchema(Database db) =>
      _migrateLegacyTable(
        db,
        table: 'sync_ledger',
        isCurrent: (c) => c.contains('chunk_id'),
        create: _createSyncState,
        copy: (ex, legacyRows, now) async {
          for (final row in legacyRows) {
            final meta = <String, dynamic>{
              'last_batch_token': row['last_batch_token'],
              'last_batch_id': row['last_batch_id'],
              'last_batch_records': row['last_batch_records'],
              'last_history_complete_at': row['last_history_complete_at'],
              'last_trim_cutoff_ms': row['last_trim_cutoff_ms'],
              'last_trimmed_at': row['last_trimmed_at'],
              if (row['note'] != null) 'legacy_note': row['note'],
            };
            await ex.insert('sync_ledger', {
              'chunk_id': (row['id'] as String?) ?? 'capture',
              'kind': 'historical',
              'status': row['last_history_complete_at'] != null
                  ? 'complete'
                  : row['last_batch_acked_at'] != null
                  ? 'acknowledged'
                  : 'legacy',
              'created_at': (row['updated_at'] as num?)?.toInt() ?? now,
              'updated_at': (row['updated_at'] as num?)?.toInt() ?? now,
              'acked_at': (row['last_batch_acked_at'] as num?)?.toInt(),
              'last_error': null,
              'meta_json': jsonEncode(meta),
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
        },
      );

  static Future<void> _ensureSyncQuarantineSchema(Database db) =>
      _migrateLegacyTable(
        db,
        table: 'sync_quarantine',
        isCurrent: (c) => c.contains('payload_json'),
        create: _createSyncState,
        // `id INTEGER PRIMARY KEY AUTOINCREMENT` — no natural key to REPLACE
        // on, so a resume must not re-copy into a destination that already has
        // rows or the quarantine log would double on every retry.
        copyOnlyIntoEmpty: true,
        copy: (ex, legacyRows, now) async {
          for (final row in legacyRows) {
            await ex.insert('sync_quarantine', {
              'kind': (row['source_role'] as String?) ?? 'legacy',
              'payload_json': jsonEncode({
                'fingerprint': row['fingerprint'],
                'packet_type': row['packet_type'],
                'hex': row['hex'],
                'counter': row['counter'],
                'captured_at': row['captured_at'],
              }),
              'reason': (row['reason'] as String?) ?? 'legacy_migrated',
              'created_at': (row['created_at'] as num?)?.toInt() ?? now,
            });
          }
        },
      );

  // samples — LEGACY header-only record index (counter, ts, hr). Retained only
  // so pre-v11 databases stay readable if decoded_onehz backfill was partial.
  // New writes should go to decoded_onehz instead.
  //
  // v47: re-keyed off `counter` for the same reason decoded_onehz was re-keyed
  // off it at v33 and off rec_ts now — `counter` is a WHOOP FLASH RECORD
  // COUNTER, so a second offloading band's counter 500 is a different reading
  // that collides with the first band's. The insert is IGNORE, so the collision
  // DROPPED the newer row rather than replacing the older one, and
  // [latestSample]'s fallback then served a stale second.
  static Future<void> _createSamples(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS samples (
        device_id TEXT NOT NULL DEFAULT '',
        ts_ms INTEGER NOT NULL DEFAULT 0,
        counter INTEGER,
        ts INTEGER NOT NULL,
        hr INTEGER,
        PRIMARY KEY (device_id, ts_ms)
      )
    ''');
  }

  // decoded_onehz / decoded_rr — durable canonical decoded substrate. This is
  // the canonical query surface for on-device analytics: one row per real
  // second (`rec_ts`) plus sparse RR beats for that second, keyed
  // `(device_id, ts_ms)` since v47. raw_records was dropped at v19, so no
  // complete raw-record replay ledger remains behind this store — the v44
  // [redriveArchivedRecords] pass re-decodes only selected, previously
  // undecodable `raw_archive` records — and it is pruned at
  // `rawRetentionDays`.
  static Future<void> _createDecodedStore(Database db) async {
    // KEYED BY rec_ts, NOT the band's record `counter`. The strap resets its
    // per-record counter to ~0 on every reboot, so `counter INTEGER PRIMARY KEY`
    // let a post-reboot record (counter=c, rec_ts=T2) REPLACE-evict a still-present
    // pre-reboot row (counter=c, rec_ts=T1) — silently and UNRECOVERABLY deleting
    // T1's only decoded 1 Hz row (raw_records is DROPped, so this store is the sole
    // system of record). rec_ts is unique per real second, so newest-wins REPLACE
    // on rec_ts is safe. `counter` is demoted to a NOT NULL forensic column (also
    // the keyset-cursor tiebreak in decodedOneHzBatchByRecTsRange, which never
    // fires now that rec_ts is unique).
    //
    // v47: KEYED BY (device_id, ts_ms), NOT rec_ts alone. `rec_ts` stays as the
    // indexed READ key — every query in this file and in health_export ranges
    // over it — but it can no longer be the identity, because a second device
    // measuring the same second is a DIFFERENT reading, and REPLACE on a
    // shared rec_ts silently deletes the first one (and no raw copy is kept
    // to rebuild it, so that loss is permanent). See [_rekeyTableByDevice].
    //
    // `device_id = ''` IS RESERVED PERMANENTLY FOR THE PRIMARY BAND. Not a
    // migration default — a standing rule, and it is load-bearing twice over:
    //  * The newest-wins dedupe above only works if every row from the one
    //    physical band shares one key value. A post-reboot counter reset and a
    //    re-drained record must still collide on (device_id, ts_ms).
    //  * A BLE `remoteId` is NOT STABLE (per-app CBPeripheral UUID on iOS, a
    //    rotating RPA on Android). Letting one reach this column would
    //    fragment one band into N identities across reinstalls, each with its
    //    own baseline. Only a SECONDARY device gets a real id, and only one an
    //    adapter issues from something the band emits across the handshake.
    //
    // `ts_ms` is `rec_ts * 1000` for every WHOOP row and for every row this
    // migration rewrites, so the key is EXACTLY as unique as it was — no
    // number moves. The millisecond resolution is there so a source faster
    // than 1 Hz has somewhere to land instead of REPLACE-ing itself down to
    // one row per second, which is the same defect in a different table.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS decoded_onehz (
        device_id TEXT NOT NULL DEFAULT '',
        ts_ms INTEGER NOT NULL DEFAULT 0,
        -- NOT re-asserted NOT NULL, deliberately: [_rekeyTableByDevice] copies
        -- this column verbatim out of a table where SQLite never enforced it
        -- (a declared PRIMARY KEY on a legacy rowid table does not imply NOT
        -- NULL), and a constraint failure inside onUpgrade's one exclusive
        -- transaction quarantines the whole database (invariant 11).
        rec_ts INTEGER,
        counter INTEGER NOT NULL,
        hr INTEGER,
        ax REAL,
        ay REAL,
        az REAL,
        spo2_red_raw INTEGER,
        spo2_ir_raw INTEGER,
        skin_temp_raw INTEGER,
        step_count INTEGER,
        step_cadence INTEGER,
        activity_class INTEGER,
        skin_temp_c REAL,
        on_wrist INTEGER,
        hr_valid INTEGER,
        hr_alt INTEGER,
        ambient_raw INTEGER,
        skin_temp_cand INTEGER,
        device_family TEXT,
        source TEXT,
        temp_ch2_c REAL,
        temp_ch3_c REAL,
        signal_quality_logvar REAL,
        dyn_accel_g REAL,
        PRIMARY KEY (device_id, ts_ms)
      )
    ''');
    // v43: `hr` IS NULLABLE TOO, and it is the last sensor column to get there.
    //
    // `hr == 0` is this app's OFF-SKIN SENTINEL, and the NOT NULL forced every
    // record carrying no heart-rate field at all to be written as one. That is
    // a different claim — "the band was off your wrist" instead of "this record
    // has no HR" — and it is the reason the gen4 v25 record is archived instead
    // of banked: a 24 Hz PPG burst with a decoder-validated gravity vector and
    // genuinely no beat anywhere in it (ble_engine's own note says so), ~50 000
    // seconds per real export. NULL says the honest thing, and the app already
    // agrees with it everywhere: every SQL read of this column is gated
    // `hr > 0` (which NULL fails) or is an aggregate (which skips NULL), and
    // every Dart read lands NULL on the same 0 the substrate has always used
    // for "no heart rate this second".
    //
    // What it does NOT buy: a NULL-hr second is observed for the REST window
    // and UNOBSERVED for staging. It carries no beat, so it can never
    // contribute to a stage, an RHR, an HRV or the cardiac-evidence test —
    // analytics' observed mask is `sampled[i] && hrNear[i]` and only `sampled`
    // flips. Expect a 1-5 pp lift in observed fraction plus denser gravity.
    //
    // Every band-computed column above is NULLABLE ON PURPOSE: only a gen5 band
    // sends them, and a gen4 row must read back as "not reported", not as zero
    // steps / 0 °C / "off wrist". No DEFAULT, ever.
    //
    // v39: the SENSOR columns (ax/ay/az, spo2_*, skin_temp_raw) are nullable for
    // the same reason. They were `NOT NULL`, so `commitSyncBatch` coerced an
    // absent reading to `?? 0` and the ledger stored a fabricated measurement —
    // a real 0 g gravity vector and a real ADC count of 0. A record can
    // legitimately carry HR without accel (gen5 v18, and the gen4 R10-historical
    // path decodes HR/counter only), and gen5 has no equivalent of the gen4
    // optical/thermal ADCs at all, so those three are ALWAYS absent there.
    // Absence now lands as NULL. `_relaxDecodedSensorNulls` (v39) rebuilds the
    // table on existing installs.
    // `on_wrist` and `hr_valid` currently have NO honest writer at all — the
    // gen5 v18 bits once mapped onto them are disproven (see
    // `sampleFromGen5Historical` and _retireDisprovenOneHzColumns), so every
    // row written since that mapping change stores NULL. The columns are kept, nullable and
    // correctly shaped, for a source that can actually supply them; they are
    // NOT a place to park a plausible-looking bit.
    await _ensureDecodedOneHzBandFields(db);
    // NO index on `counter`. There was one, described as a forensic-only
    // lookup — and nothing in the app ever filtered or ordered by `counter`
    // alone (every decoded read is `ORDER BY rec_ts, counter`, which a
    // single-column counter index cannot serve). It cost a b-tree insert per
    // 1 Hz record on the hottest write path in the app, ~1.7 MB/day of disk,
    // and the inserts were NON-SEQUENTIAL because `counter` resets to ~0 on a
    // band reboot — so it was paying page splits on the ingest path for a
    // query nobody makes. Dropped for existing installs in _repairOpenSchema.
    // decoded_rr shares its parent's key EXACTLY, one level deeper: PRIMARY KEY
    // (device_id, ts_ms, beat_index) against the parent's (device_id, ts_ms).
    // Parent and child still delete/replace by the SAME key, so no orphan guard
    // is needed — and that is the whole reason the two keys must move together.
    // Before v47 `_queueRrBeats` cleared the second with an unscoped
    // `DELETE ... WHERE rec_ts = ?`, which for a second device deleted the
    // FIRST band's beats for that second and could not be undone.
    // rr_ts_ms (= rec_ts*1000) stays as the per-beat timestamp the compute
    // worker reads; `rec_ts` stays as the indexed range key.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS decoded_rr (
        device_id TEXT NOT NULL DEFAULT '',
        ts_ms INTEGER NOT NULL DEFAULT 0,
        rec_ts INTEGER NOT NULL,
        beat_index INTEGER NOT NULL,
        rr_ts_ms INTEGER NOT NULL,
        rr_ms INTEGER NOT NULL,
        device_family TEXT,
        source TEXT,
        PRIMARY KEY (device_id, ts_ms, beat_index)
      )
    ''');
    // rec_ts USED TO BE THE KEY, and the key was the only index — every read in
    // this file and in health_export ranges over it. Without these the v47
    // re-key turns each of them into a full table scan.
    //
    // GUARDED ON THE COLUMN, not on IF NOT EXISTS. This helper runs MID-LADDER
    // too (`_rekeyDecodedStoreByRecTs`, oldV<33), where `decoded_rr` is still
    // the counter-keyed shape and has no `rec_ts` at all — and an index on a
    // missing column throws inside onUpgrade's one exclusive transaction and
    // quarantines the whole database (invariant 11).
    //
    // TWO COLUMNS EACH, matching each table's `ORDER BY` exactly — `rec_ts,
    // counter` on the parent and `rec_ts, beat_index` on the child — so the
    // ordering comes out of the index and the planner needs no temp b-tree.
    //
    // ponytail: rec_ts kept as a second, indexed time axis. `ts_ms` is
    // `rec_ts * 1000` for every row this app writes, so these reads COULD range
    // on ts_ms and ride the PK for free — measured ~4.5 MB per 3-day store per
    // index, on the hottest write path. Not done here because ~20 call sites in
    // this file plus health_export range on rec_ts, and phase 2 is meant to
    // change no read. Fold it in when a reader is being touched anyway.
    for (final t in const {
      'decoded_onehz': 'rec_ts, counter',
      'decoded_rr': 'rec_ts, beat_index',
    }.entries) {
      if ((await _columnsOf(db, t.key)).contains('rec_ts')) {
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_${t.key}_rects ON ${t.key}(${t.value})',
        );
      }
    }
    // Existing installs get these here (ADD COLUMN, idempotent).
    await _ensureDeviceFamilyColumns(db);
    await _ensureSourceColumns(db);
    await _ensureBeatTimeColumn(db);
  }

  /// Rebuild the decoded substrate into noop-style canonical time-keyed rows:
  /// keep exactly one decoded row per record second and one RR beat per
  /// (second, beat_index). (When this ran, older duplicate counters stayed in
  /// raw_records for forensics; that table was dropped at v19.)
  static Future<void> _rebuildCanonicalDecodedStore(Database db) async {
    // FROZEN v17 step: it dedups the OLD counter-keyed decoded tables by rec_ts
    // via a `decoded_rr.counter` join. If the store is ALREADY rec_ts-keyed (the
    // ladder created it fresh at v11 with the current schema, so decoded_rr has
    // no `counter` column), it is already canonical — this rebuild is impossible
    // and unnecessary, so skip it. A genuinely old (counter-keyed) store still
    // gets the original rebuild here, and the v33 re-key converts it afterward.
    final rrCols = await db.rawQuery('PRAGMA table_info(decoded_rr)');
    if (rrCols.isNotEmpty && !rrCols.any((c) => c['name'] == 'counter')) return;
    // Guarantee the OLD-schema source tables exist before we SELECT from them.
    // On upgrade paths from before the decoded store landed they were never
    // created, so this rebuild threw "no such table" and bricked openDatabase.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS decoded_onehz (
        counter INTEGER PRIMARY KEY, rec_ts INTEGER NOT NULL,
        hr INTEGER NOT NULL, ax REAL NOT NULL, ay REAL NOT NULL, az REAL NOT NULL,
        spo2_red_raw INTEGER NOT NULL, spo2_ir_raw INTEGER NOT NULL,
        skin_temp_raw INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS decoded_rr (
        counter INTEGER NOT NULL, beat_index INTEGER NOT NULL,
        rr_ts_ms INTEGER NOT NULL, rr_ms INTEGER NOT NULL,
        PRIMARY KEY (counter, beat_index)
      )
    ''');
    await db.execute('DROP TABLE IF EXISTS _decoded_onehz_new');
    await db.execute('DROP TABLE IF EXISTS _decoded_rr_new');
    // Drop any leftover temp-named indexes BEFORE recreating them. SQLite index
    // names are database-GLOBAL, and a prior rebuild's `ALTER TABLE _decoded_*_new
    // RENAME TO decoded_*` leaks these `_new` index names onto the FINAL tables
    // (a renamed table keeps its indexes, names and all). On a re-run the plain
    // `CREATE INDEX idx_decoded_onehz_new_rects ...` then throws "index already
    // exists", which fails openDatabase → the upgrade never commits → the rebuild
    // re-runs every launch → app stuck on the loading screen. Dropping the names
    // first makes this rebuild fully idempotent and breaks that loop.
    for (final ix in const [
      'idx_decoded_onehz_new_rects',
      'idx_decoded_onehz_new_rec_ts_unique',
      'idx_decoded_rr_new_counter',
      'idx_decoded_rr_new_ts',
      'idx_decoded_rr_new_ts_beat_unique',
    ]) {
      await db.execute('DROP INDEX IF EXISTS $ix');
    }
    await db.execute('''
      CREATE TABLE _decoded_onehz_new (
        counter INTEGER PRIMARY KEY,
        rec_ts INTEGER NOT NULL,
        -- `hr` IS NULLABLE ON EVERY INTERMEDIATE TABLE OF THE LADDER, not just
        -- the final one. These rebuilds are copy TARGETS for rows an EARLIER
        -- rung already wrote, and since v43 `_queueDecodedOneHz` writes NULL
        -- for a record with no heart rate (`hr == 0` was the off-skin
        -- sentinel — ordinary, not rare). A NOT NULL here fails the copy,
        -- throws inside the one exclusive onUpgrade transaction, and
        -- quarantines the database. See _relaxDecodedHrNull.
        hr INTEGER,
        ax REAL NOT NULL,
        ay REAL NOT NULL,
        az REAL NOT NULL,
        spo2_red_raw INTEGER NOT NULL,
        spo2_ir_raw INTEGER NOT NULL,
        skin_temp_raw INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_decoded_onehz_new_rects ON _decoded_onehz_new(rec_ts, counter)',
    );
    await db.execute(
      'CREATE UNIQUE INDEX idx_decoded_onehz_new_rec_ts_unique '
      'ON _decoded_onehz_new(rec_ts)',
    );
    await db.execute('''
      CREATE TABLE _decoded_rr_new (
        counter INTEGER NOT NULL,
        beat_index INTEGER NOT NULL,
        rr_ts_ms INTEGER NOT NULL,
        rr_ms INTEGER NOT NULL,
        PRIMARY KEY (counter, beat_index)
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_decoded_rr_new_counter ON _decoded_rr_new(counter, beat_index)',
    );
    await db.execute(
      'CREATE INDEX idx_decoded_rr_new_ts ON _decoded_rr_new(rr_ts_ms)',
    );
    await db.execute(
      'CREATE UNIQUE INDEX idx_decoded_rr_new_ts_beat_unique '
      'ON _decoded_rr_new(rr_ts_ms, beat_index)',
    );
    await db.execute(
      'INSERT OR IGNORE INTO _decoded_onehz_new '
      '(counter, rec_ts, hr, ax, ay, az, spo2_red_raw, spo2_ir_raw, skin_temp_raw) '
      'SELECT d.counter, d.rec_ts, d.hr, d.ax, d.ay, d.az, '
      'd.spo2_red_raw, d.spo2_ir_raw, d.skin_temp_raw '
      'FROM decoded_onehz d '
      'JOIN ('
      '  SELECT rec_ts, MIN(counter) AS keep_counter '
      '  FROM decoded_onehz GROUP BY rec_ts'
      ') k '
      'ON k.rec_ts = d.rec_ts AND k.keep_counter = d.counter '
      'ORDER BY d.rec_ts ASC, d.counter ASC',
    );
    await db.execute(
      'INSERT OR IGNORE INTO _decoded_rr_new(counter, beat_index, rr_ts_ms, rr_ms) '
      'SELECT rr.counter, rr.beat_index, rr.rr_ts_ms, rr.rr_ms '
      'FROM decoded_rr rr '
      'JOIN _decoded_onehz_new onehz ON onehz.counter = rr.counter '
      'ORDER BY rr.rr_ts_ms ASC, rr.beat_index ASC, rr.counter ASC',
    );
    await db.execute('DROP TABLE IF EXISTS decoded_rr');
    await db.execute('DROP TABLE IF EXISTS decoded_onehz');
    await db.execute('ALTER TABLE _decoded_onehz_new RENAME TO decoded_onehz');
    await db.execute('ALTER TABLE _decoded_rr_new RENAME TO decoded_rr');
  }

  /// v33: re-key the decoded store off the volatile record `counter` onto rec_ts.
  ///
  /// Rebuilds BOTH decoded tables FROM THE EXISTING decoded tables ONLY. It must
  /// NOT backfill from raw_records (that table is DROPped — a raw-backfill would
  /// zero the store, total loss). Existing rows have a unique rec_ts, so the copy
  /// loses nothing; any pre-fix duplicate counters collapse to newest-wins per
  /// rec_ts. Idempotent: a crash mid-migration re-runs cleanly (the temp tables
  /// are dropped up front, and every write is INSERT OR REPLACE keyed on identity).
  ///
  /// All copies are INSERT ... SELECT (server-side, ZERO host-bound variables),
  /// so the iOS SQLITE_MAX_VARIABLE_NUMBER (999) never applies — no chunking is
  /// needed. Mirrors [_rebuildCanonicalDecodedStore]'s rename-aside shape.
  /// v39: drop `NOT NULL` from the six SENSOR columns of `decoded_onehz`.
  ///
  /// SQLite cannot relax a constraint in place, so this is the standard
  /// rebuild — same shape as [_rekeyDecodedStoreByRecTs], but `decoded_rr` is
  /// untouched and no row is rewritten: the copy is a straight column-for-column
  /// SELECT, so it is safe on a populated table and existing values (including
  /// the historical fabricated zeros, which readers already treat as absent)
  /// survive verbatim. A pre-v34 DB reaching this step has already had the band
  /// columns added by the v34 rung above, so the explicit column list is valid.
  static Future<void> _relaxDecodedSensorNulls(Database db) async {
    // No table yet (fresh-ish upgrade path) ⇒ the current DDL already carries
    // the nullable columns and there is nothing to rebuild.
    if ((await _columnsOf(db, 'decoded_onehz')).isEmpty) return;
    await _ensureDecodedOneHzBandFields(db);
    await db.execute('DROP TABLE IF EXISTS _decoded_onehz_v39');
    await db.execute('''
      CREATE TABLE _decoded_onehz_v39 (
        rec_ts INTEGER PRIMARY KEY,
        counter INTEGER NOT NULL,
        hr INTEGER, -- nullable on every intermediate: see _decoded_onehz_new
        ax REAL,
        ay REAL,
        az REAL,
        spo2_red_raw INTEGER,
        spo2_ir_raw INTEGER,
        skin_temp_raw INTEGER,
        step_count INTEGER,
        step_cadence INTEGER,
        activity_class INTEGER,
        skin_temp_c REAL,
        on_wrist INTEGER,
        hr_valid INTEGER,
        hr_alt INTEGER
      )
    ''');
    const cols =
        'rec_ts, counter, hr, ax, ay, az, spo2_red_raw, spo2_ir_raw, '
        'skin_temp_raw, step_count, step_cadence, activity_class, skin_temp_c, '
        'on_wrist, hr_valid, hr_alt';
    await db.execute(
      'INSERT OR REPLACE INTO _decoded_onehz_v39 ($cols) '
      'SELECT $cols FROM decoded_onehz ORDER BY rec_ts ASC',
    );
    await db.execute('DROP TABLE IF EXISTS decoded_onehz');
    await db.execute('ALTER TABLE _decoded_onehz_v39 RENAME TO decoded_onehz');
  }

  /// One `CREATE TABLE (…)` body reconstructed from a live `PRAGMA
  /// table_info`, for the rebuild-aside migrations in this file.
  ///
  /// DERIVED, NEVER HARDCODED. These tables' column sets are genuinely in flux
  /// (`ambient_raw` v42, `device_family` v41, `source` + the MT-12 channels
  /// v43, `ts_subsec` / `band_sleep_state` off-ladder), and a hardcoded list
  /// silently DROPS every column added after it was written — data loss, in a
  /// rung that runs once and cannot be re-run.
  ///
  /// THE PRIMARY KEY IS THE PART THAT NEEDS CARE. `PRAGMA table_info.pk` is a
  /// 1-based POSITION, not a flag, so a composite key reports several columns.
  /// A one-column key is emitted INLINE (`x INTEGER PRIMARY KEY`) because that
  /// is the only spelling that keeps SQLite's rowid-alias behaviour; anything
  /// wider must be a table-level `PRIMARY KEY (a, b)` clause, and emitting the
  /// inline form for each of them instead throws "table has more than one
  /// primary key".
  ///
  /// [prepend] columns are emitted first, verbatim, and are NOT in [info] — a
  /// re-key adds its new key columns that way. [primaryKey] replaces the old
  /// key entirely; omit it to carry the table's own key across.
  /// [dropNotNull] relaxes named columns. Nothing here ever ADDS a constraint:
  /// a constraint failure inside `onUpgrade`'s single exclusive transaction
  /// rolls the whole ladder back and quarantines the database (invariant 11),
  /// so a rebuild may only ever loosen.
  static String _rebuildDdlBody(
    List<Map<String, Object?>> info, {
    Set<String> dropNotNull = const {},
    List<String> prepend = const [],
    List<String>? primaryKey,
  }) {
    final own = [
      for (final c in info)
        if ((((c['pk'] as num?)?.toInt()) ?? 0) > 0) c,
    ]..sort(
        (a, b) => ((a['pk'] as num).toInt()).compareTo((b['pk'] as num).toInt()),
      );
    final key = primaryKey ?? [for (final c in own) c['name'] as String];
    final inline = key.length == 1 ? key.first : null;
    final defs = <String>[...prepend];
    for (final c in info) {
      final name = c['name'] as String;
      final dflt = c['dflt_value'];
      final notNull =
          (((c['notnull'] as num?)?.toInt()) ?? 0) == 1 &&
          !dropNotNull.contains(name);
      defs.add(
        '$name ${(c['type'] as String?) ?? ''}'
        '${name == inline ? ' PRIMARY KEY' : ''}'
        '${notNull ? ' NOT NULL' : ''}'
        '${dflt == null ? '' : ' DEFAULT $dflt'}',
      );
    }
    if (inline == null && key.isNotEmpty) {
      defs.add('PRIMARY KEY (${key.join(', ')})');
    }
    return defs.join(', ');
  }

  /// v47: put `device_id` in front of the key of every table whose identity was
  /// a WHOOP-shaped quantity — a record second, or the band's flash counter.
  ///
  /// WHY THIS ONE IS NOT DEFERRABLE. `decoded_onehz` was `rec_ts INTEGER
  /// PRIMARY KEY` written with REPLACE and `decoded_rr` was cleared by an
  /// unscoped `DELETE … WHERE rec_ts = ?`, so a second device measuring the
  /// same second did not merge with the first — it DELETED it, row and beats.
  /// No ledger keeps the raw bytes a decoded row came from (`raw_records` was
  /// dropped at v19), so an evicted row could not be rebuilt (only seconds the
  /// v44 pass re-drove from `raw_archive` still have their source bytes).
  /// Every other item on the band-agnostic roadmap can be done after a second
  /// device has written; this one cannot.
  ///
  /// WHAT IT DOES NOT CHANGE. Every existing row is copied under
  /// `device_id = ''` with `ts_ms = rec_ts * 1000`, which is exactly as unique
  /// as `rec_ts` was — one row per second per device, same newest-wins REPLACE,
  /// same dedupe. No stored value is rewritten and no derived number moves, so
  /// there is no `kAlgoVersion` bump with it.
  ///
  /// Cheap enough for the launch-path CPU watchdog `onUpgrade` runs inside:
  /// the decoded store is retention-capped at `rawRetentionDays`, ~86 k rows a
  /// day, and every copy is a server-side `INSERT … SELECT` with zero
  /// host-bound variables (so the iOS `SQLITE_MAX_VARIABLE_NUMBER` never
  /// applies and no chunking is needed).
  static Future<void> _rekeyStoresByDeviceId(Database db) async {
    await _rekeyTableByDevice(db, 'decoded_onehz');
    await _rekeyTableByDevice(db, 'decoded_rr', keyTail: const ['beat_index']);
    await _rekeyTableByDevice(db, 'samples', timeCol: 'ts');
  }

  /// The rename-aside rebuild behind [_rekeyStoresByDeviceId], for one table.
  ///
  /// Self-skipping and idempotent: a table that already carries `device_id` is
  /// left alone (so a fresh install at v47+ does no work at all), the temp
  /// table is dropped up front so a crash mid-migration re-runs cleanly, and
  /// the copy is keyed on identity.
  static Future<void> _rekeyTableByDevice(
    Database db,
    String table, {
    String timeCol = 'rec_ts',
    List<String> keyTail = const [],
  }) async {
    final info = await db.rawQuery('PRAGMA table_info($table)');
    // Table absent on this upgrade path ⇒ the current DDL already carries the
    // new key and there is nothing to rebuild.
    if (info.isEmpty) return;
    final names = [for (final c in info) c['name'] as String];
    if (names.contains('device_id')) return;
    final tmp = '_${table}_v47';
    await db.execute('DROP TABLE IF EXISTS $tmp');
    await db.execute(
      'CREATE TABLE $tmp (${_rebuildDdlBody(
        info,
        prepend: const [
          "device_id TEXT NOT NULL DEFAULT ''",
          'ts_ms INTEGER NOT NULL DEFAULT 0',
        ],
        primaryKey: ['device_id', 'ts_ms', ...keyTail],
      )})',
    );
    final cols = names.join(', ');
    // COALESCE because a declared PRIMARY KEY on a legacy rowid table does NOT
    // enforce NOT NULL — a NULL time column would put a NULL in the new key,
    // where it compares unequal to itself and escapes the retention prune
    // forever. 0 is behind every cutoff, so such a row is pruned on the next
    // pass instead of leaking.
    await db.execute(
      'INSERT OR REPLACE INTO $tmp (device_id, ts_ms, $cols) '
      "SELECT '', COALESCE($timeCol, 0) * 1000, $cols "
      'FROM $table ORDER BY $timeCol ASC',
    );
    // The COPIED column is normalised too, or the row escapes anyway:
    // `pruneDecodedBeforeRecTs` and `deleteDays` both filter the ORIGINAL
    // time column (`rec_ts < ?`), never the key, and `NULL < ?` is NULL.
    // Without this the row is immortal AND invisible — every read gates > 0.
    await db.execute('UPDATE $tmp SET $timeCol = 0 WHERE $timeCol IS NULL');
    await db.execute('DROP TABLE IF EXISTS $table');
    await db.execute('ALTER TABLE $tmp RENAME TO $table');
  }

  /// v51: put `device_id` in front of a content-keyed or time-keyed table's PK.
  ///
  /// Self-skipping and idempotent, the same three ways [_rekeyTableByDevice]
  /// is: a table that already carries `device_id` is left alone (so a fresh
  /// install at v51+ does no work), an absent table returns early (its
  /// current DDL already carries the new key), and the temp table is dropped
  /// up front so a crash mid-migration re-runs cleanly.
  ///
  /// Every existing row is copied under `device_id = ''` (kPrimaryDeviceId) —
  /// the primary band, which is exactly what those rows have always meant. No
  /// value is rewritten and no derived number can move, which is why this
  /// ships without a kAlgoVersion bump.
  ///
  /// INSERT OR IGNORE, not REPLACE: the old key was already unique, so the
  /// copy cannot collide, and IGNORE is the conflict policy every one of
  /// these tables is written with in production (`insertEvent`,
  /// `archiveRawRecord`, `insertBandBatterySample`). Matching it means a
  /// re-run cannot evict a row.
  static Future<void> _rekeyByDeviceIdV51(
    Database db,
    String table, {
    required List<String> keyTail,
  }) async {
    final info = await db.rawQuery('PRAGMA table_info($table)');
    if (info.isEmpty) return;
    final names = [for (final c in info) c['name'] as String];
    if (names.contains('device_id')) return;
    final tmp = '_${table}_v51';
    await db.execute('DROP TABLE IF EXISTS $tmp');
    await db.execute(
      'CREATE TABLE $tmp (${_rebuildDdlBody(
        info,
        prepend: ["device_id TEXT NOT NULL DEFAULT '$kPrimaryDeviceId'"],
        primaryKey: ['device_id', ...keyTail],
      )})',
    );
    final cols = names.join(', ');
    await db.execute(
      "INSERT OR IGNORE INTO $tmp (device_id, $cols) SELECT '', $cols FROM $table",
    );
    await db.execute('DROP TABLE IF EXISTS $table');
    await db.execute('ALTER TABLE $tmp RENAME TO $table');
  }

  /// v43 (SLP-05): drop `NOT NULL` from `decoded_onehz.hr`.
  ///
  /// See [_createDecodedStore] for WHY. This is the same rebuild shape as
  /// [_relaxDecodedSensorNulls] with one difference: the new table's DDL is
  /// DERIVED from the old table's `PRAGMA table_info` rather than hardcoded.
  /// That column set is genuinely in flux (`ambient_raw` at v42, `device_family`
  /// at v41, `source` and the MT-12 channels at v43, and whatever lands next),
  /// and a hardcoded list here silently DROPS any column added after it was
  /// written — data loss, in a rung that runs once and cannot be re-run. The
  /// copy is column-for-column with no row rewritten, so it is safe on a
  /// populated table and existing values (including the historical `hr = 0`
  /// rows, which every reader already treats as absent) survive verbatim.
  ///
  /// Self-skipping: a database whose `hr` is already nullable — every fresh
  /// create at v43+ — does no work at all. That also keeps it cheap under the
  /// launch-path CPU watchdog `onUpgrade` runs inside (invariant 11); the table
  /// is retention-capped at `rawRetentionDays`, so the one-time copy is
  /// bounded.
  static Future<void> _relaxDecodedHrNull(Database db) async {
    final info = await db.rawQuery('PRAGMA table_info(decoded_onehz)');
    // No table yet on this upgrade path ⇒ the current DDL already carries a
    // nullable `hr` and there is nothing to rebuild.
    if (info.isEmpty) return;
    final hr = info.where((c) => c['name'] == 'hr');
    if (hr.isEmpty || (hr.first['notnull'] as num?)?.toInt() != 1) return;

    final names = [for (final c in info) c['name'] as String];
    await db.execute('DROP TABLE IF EXISTS _decoded_onehz_v43');
    await db.execute(
      'CREATE TABLE _decoded_onehz_v43 '
      '(${_rebuildDdlBody(info, dropNotNull: const {'hr'})})',
    );
    final cols = names.join(', ');
    await db.execute(
      'INSERT OR REPLACE INTO _decoded_onehz_v43 ($cols) '
      'SELECT $cols FROM decoded_onehz ORDER BY rec_ts ASC',
    );
    await db.execute('DROP TABLE IF EXISTS decoded_onehz');
    await db.execute('ALTER TABLE _decoded_onehz_v43 RENAME TO decoded_onehz');
  }

  static Future<void> _rekeyDecodedStoreByRecTs(Database db) async {
    // The source tables may not exist on a pre-decoded-store upgrade path; a
    // create (new schema, IF NOT EXISTS) makes the copy a safe no-op there. On a
    // normal path the OLD-schema tables already exist and this is a no-op — the
    // columns we SELECT (rec_ts, counter, hr, …; beat_index, rr_ts_ms, rr_ms)
    // are present in both the old and new decoded schemas.
    await _createDecodedStore(db);
    await db.execute('DROP TABLE IF EXISTS _decoded_onehz_v33');
    await db.execute('DROP TABLE IF EXISTS _decoded_rr_v33');
    await db.execute('''
      CREATE TABLE _decoded_onehz_v33 (
        rec_ts INTEGER PRIMARY KEY,
        counter INTEGER NOT NULL,
        hr INTEGER, -- nullable on every intermediate: see _decoded_onehz_new
        ax REAL,
        ay REAL,
        az REAL,
        spo2_red_raw INTEGER,
        spo2_ir_raw INTEGER,
        skin_temp_raw INTEGER
      )
    ''');
    // Sensor columns nullable from the start (the v39 shape). They used to be
    // NOT NULL here, which bricked step 19: the rung backfills straight into
    // this rebuilt table via _queueDecodedOneHz, which writes a real NULL for
    // an absent reading. Same reason as _relaxDecodedSensorNulls — absence is
    // not a zero g vector and not an ADC count of 0.
    await db.execute('''
      CREATE TABLE _decoded_rr_v33 (
        rec_ts INTEGER NOT NULL,
        beat_index INTEGER NOT NULL,
        rr_ts_ms INTEGER NOT NULL,
        rr_ms INTEGER NOT NULL,
        PRIMARY KEY (rec_ts, beat_index)
      )
    ''');
    // Deterministic newest-wins: ORDER BY rec_ts, counter so INSERT OR REPLACE on
    // the rec_ts PK keeps the highest-counter (latest-offloaded) row per second.
    await db.execute(
      'INSERT OR REPLACE INTO _decoded_onehz_v33 '
      '(rec_ts, counter, hr, ax, ay, az, spo2_red_raw, spo2_ir_raw, skin_temp_raw) '
      'SELECT rec_ts, counter, hr, ax, ay, az, spo2_red_raw, spo2_ir_raw, skin_temp_raw '
      'FROM decoded_onehz ORDER BY rec_ts ASC, counter ASC',
    );
    // rec_ts derived from rr_ts_ms (= rec_ts*1000 by construction). Pre-fix orphan
    // beats (owning row evicted) re-home onto their real second here.
    await db.execute(
      'INSERT OR REPLACE INTO _decoded_rr_v33 (rec_ts, beat_index, rr_ts_ms, rr_ms) '
      'SELECT rr_ts_ms / 1000, beat_index, rr_ts_ms, rr_ms '
      'FROM decoded_rr ORDER BY rr_ts_ms ASC, beat_index ASC',
    );
    await db.execute('DROP TABLE IF EXISTS decoded_rr');
    await db.execute('DROP TABLE IF EXISTS decoded_onehz');
    await db.execute('ALTER TABLE _decoded_onehz_v33 RENAME TO decoded_onehz');
    await db.execute('ALTER TABLE _decoded_rr_v33 RENAME TO decoded_rr');
    // The rebuild drops the band-computed columns, so put them straight back.
    // Step 33 got away with it because step 34 re-adds them on the next rung;
    // step 19 does NOT — it backfills through _queueDecodedOneHz on the very
    // next line, which names step_count/…/hr_alt, so SQLite threw `no such
    // column: step_count`, the whole exclusive ladder rolled back, and every
    // upgrade from schema <= 18 went down the quarantine-and-rebuild path.
    // Idempotent (ADD COLUMN only when missing), so step 34 stays a no-op.
    await _ensureDecodedOneHzBandFields(db);
    // The rec_ts PK auto-indexes and nothing reads by `counter`, so the rebuilt
    // tables carry no secondary index at all.
  }

  // raw_records — keyed by the band's per-record u32 `counter` (the natural
  // idempotency key; re-draining the same flash region inserts nothing new). Only
  // the 1 Hz historical substrate (0x2F / R24) is persisted here — LIVE high-rate
  // frames are ephemeral (routed to an in-memory sink, never stored). Keying by
  // counter instead of the full hex string roughly HALVES on-disk size.
  static Future<void> _createRaw(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS raw_records (
        counter INTEGER PRIMARY KEY,
        hex TEXT NOT NULL,
        packet_type INTEGER,
        captured_at INTEGER NOT NULL,
        rec_ts INTEGER NOT NULL DEFAULT 0,
        uploaded INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_raw_unuploaded ON raw_records(uploaded, captured_at) WHERE uploaded = 0',
    );
    // rec_ts is the bucketing/window key for the DerivationEngine.
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_raw_rects ON raw_records(rec_ts)',
    );
  }

  /// Add the additive `rec_ts` column to an EXISTING raw_records table (upgrade
  /// path only). NOT NULL with a DEFAULT 0 so legacy rows are well-formed until
  /// the backfill rewrites them.
  /// GUARDED (see [_addColumnIfMissing]): the step-3 rebuild already creates
  /// raw_records from the CURRENT `_createRaw` DDL, which carries rec_ts — so on
  /// an oldV <= 2 upgrade this column is already there.
  static Future<void> _addRecTsColumn(Database db) => _addColumnIfMissing(
    db,
    'raw_records',
    'rec_ts',
    'INTEGER NOT NULL DEFAULT 0',
  );

  /// Backfill `rec_ts` for every existing raw row by decoding its hex once. Runs
  /// inside the migration on a populated DB. Falls back to captured_at/1000 when a
  /// frame is undecodable or yields a non-positive ts — rec_ts is never left at 0.
  static Future<void> _backfillRecTs(Database db) async {
    final rows = await db.query(
      'raw_records',
      columns: ['hex', 'captured_at'],
      where: 'rec_ts = 0 OR rec_ts IS NULL',
    );
    if (rows.isEmpty) return;
    final batch = db.batch();
    for (final r in rows) {
      final hex = r['hex'] as String;
      final capturedSec = ((r['captured_at'] as int?) ?? 0) ~/ 1000;
      final ts = decodeRecTs(hex, fallbackSec: capturedSec);
      batch.update(
        'raw_records',
        {'rec_ts': ts},
        where: 'hex = ?',
        whereArgs: [hex],
      );
    }
    await batch.commit(noResult: true);
  }

  /// Decode a frame's REAL record timestamp (epoch seconds) from its inner hex.
  /// Cheap (reads the ts field only via the protocol decoders). Returns
  /// [fallbackSec] when undecodable or the decoded ts is non-positive — so callers
  /// never store a 0/negative rec_ts. Used at insert and during the v6 backfill.
  static int decodeRecTs(String hex, {required int fallbackSec}) {
    // Historical type-24 carries the canonical ts; decodeRecord covers 0x28/R10/R24.
    try {
      final s = proto.decodeRecord(hex);
      if (s != null && s.ts > 0) return s.ts;
    } catch (_) {
      /* fall through */
    }
    // RR-bearing live frames (0x28) as a secondary path.
    try {
      final rr = proto.realtimeRr(hex);
      if (rr != null && rr.ts > 0) return rr.ts;
    } catch (_) {
      /* fall through */
    }
    return fallbackSec;
  }

  static Future<void> _writeCaptureFreshness(
    DatabaseExecutor txn,
    List<RawRecord> raws,
  ) async {
    if (raws.isEmpty) return;
    var latest = 0;
    for (final raw in raws) {
      final recTs = _recTsFor(raw);
      if (recTs > latest) latest = recTs;
    }
    if (latest <= 0) return;
    final prevRows = await txn.query(
      'compute_freshness',
      where: 'key = ?',
      whereArgs: ['capture'],
      limit: 1,
    );
    Map<String, dynamic> payload = const {};
    final rawJson = prevRows.isEmpty ? null : prevRows.first['payload_json'];
    if (rawJson is String && rawJson.isNotEmpty) {
      try {
        final d = jsonDecode(rawJson);
        if (d is Map) payload = d.cast<String, dynamic>();
      } catch (_) {
        payload = const {};
      }
    }
    payload = {
      ...payload,
      'latest_raw_rec_ts': latest,
      'latest_raw_day': _localDayLabelFromEpoch(latest),
    };
    await putComputeFreshness('capture', jsonEncode(payload), txn: txn);
  }

  // Canonical LOCAL day label — shared with the UI/coach via day_label.dart so
  // every layer computes "today" identically (never in UTC).
  static String _localDayLabel(DateTime dt) => dayLabelOf(dt);

  static String _localDayLabelFromEpoch(int epochSec) =>
      _localDayLabel(DateTime.fromMillisecondsSinceEpoch(epochSec * 1000));

  /// Gen4 historical R10-lite (hr-only, no accel/optical) must stay out of
  /// `decoded_onehz` — they belong in the legacy `samples` table only.
  ///
  /// Matched on the hex prefix rather than decoded bytes: this runs once per
  /// record inside the offload transaction, and parsing 240 hex chars to read
  /// two of them costs ~13 ms per 50k records plus a Uint8List of garbage each.
  static final _gen4R10LitePrefix =
      '${proto.PacketType.historicalData.toRadixString(16).padLeft(2, '0')}'
      '${proto.Record.r10.toRadixString(16).padLeft(2, '0')}';
  static bool _isGen4R10LiteHistorical(String hex) =>
      hex.length >= 4 &&
      hex.substring(0, 4).toLowerCase() == _gen4R10LitePrefix;

  static Sample? _decodeOneHzSample(RawRecord raw, {Sample? preferred}) {
    // Reject Gen4 R10-lite even when a complete preferred Sample is supplied.
    // Invalid/placeholder hex (test fixtures, corrupt imports) must NOT abort
    // before the preferred paths — commit 1f85b10 returned null on hexToBytes
    // failure and zeroed decoded_onehz for every insertRecord that used non-hex
    // placeholders. The bytes are now parsed lazily, below, for that reason too.
    if (_isGen4R10LiteHistorical(raw.hex)) return null;
    if (preferred != null && preferred.hasDecodedOneHz) return preferred;
    // The band's OWN decode outranks the other generation's decoder. A gen5 v18
    // has no gen4 optics so hasDecodedOneHz is false, and feeding it to the v24
    // map is not harmless: HR sits at byte 14 in both layouts and gravity is
    // exactly one byte off, so whenever an axis lands in |g| ∈ [0.746, 0.75)
    // the misread collapses into a believable vector instead of failing the
    // plausibility gate — about 0.6% of records, ~550 rows a day. Those rows
    // keep the right hr and ts (so they look fine) while carrying a fabricated
    // gravity vector, fabricated optics, and none of the gen5 RR beats.
    if (preferred != null && preferred.tsEpoch > 0) return preferred;
    Uint8List? bytes;
    try {
      bytes = proto.hexToBytes(raw.hex);
    } catch (_) {}
    if (bytes != null) {
      // GEN5 FIRST — and only on a full gen5 decode. This whole fallback used
      // to be gen4-only, so any gen5 frame arriving without a pre-decoded
      // sample (a raw replay, an archive re-drive, a raw-hex import) was fed
      // to the R24 map, which is precisely the misread the comment above
      // describes: same HR byte, gravity one byte off, a believable-looking
      // fabricated vector.
      //
      // Order is safe in this direction and not the other:
      // `parseGen5Historical` dispatches off the record version and returns
      // null for anything it does not recognise, so a gen4 R24/R12 frame
      // (version 24/12) falls straight through to the chain below.
      try {
        final g = proto.parseGen5Historical(bytes);
        // Only the per-second v18 record maps onto a 1 Hz Sample; the deep
        // buffers (v20/v21/v26) are correctly identified and deliberately not
        // storable here — same contract as the live drain's mapper in
        // ble_engine.dart, which this duplicates because lib/data must not
        // depend on lib/ble.
        if (g is proto.Gen5HistorySample && g.unix > 0) {
          return Sample(
            tsEpoch: g.unix,
            counter: g.recordIndex,
            hr: g.heartRate,
            rrIntervalsMs: List<int>.from(g.rrIntervalsMs),
            ax: g.gravityG.isNotEmpty ? g.gravityG[0] : null,
            ay: g.gravityG.length > 1 ? g.gravityG[1] : null,
            az: g.gravityG.length > 2 ? g.gravityG[2] : null,
            stepCount: g.stepMotionCounter,
            stepCadence: g.stepCadence,
            activityClass: g.activityClassKnown,
            // Same honesty contract as the live mapper: the -50.00 °C code is
            // the sensor's unavailable sentinel, and body-60 bits 0-1 / body-15
            // bit7 are disproven as wear / HR-validity (see
            // sampleFromGen5Historical) — a replay must not resurrect them.
            skinTempC: g.skinTempCOrNull,
            hrAlt: g.heartRateAlt,
            // MT-12's three columns exist (v43) and the write below names
            // them. Carried here because they are free and the point of
            // storing them is to make it possible to find out later whether
            // they mean anything — see Sample.tempCh2C for why they are not
            // named after a body part.
            tempCh2C: g.tempAux1C,
            tempCh3C: g.tempAux2C,
            signalQualityLogVar: g.signalQualityLogVariance,
            dynAccelG: g.dynamicAccelerationG,
            tsSubsec: g.tsSubsec,
            bandSleepState: g.sleepStateRawNibble,
          );
        }
      } catch (_) {}
      try {
        // Legacy decoder first, firmware-fallback chain second — see
        // FirmwareAwareR24Decoder. This path only runs when no pre-decoded
        // `preferred` sample was supplied (e.g. a raw-hex import/merge), so a
        // fresh per-call instance is fine — no session state to preserve.
        final r = proto.FirmwareAwareR24Decoder().decode(bytes);
        // v25 NEVER BECOMES A SECOND, on any path into this table.
        //
        // The live drain already excludes it (see `_ingestHistoricalFrame`),
        // but this seam is the one every OTHER path shares — the mid-ladder
        // `_backfillDecodedStore` replay of `raw_records`, `insertRecord` with
        // no pre-decoded sample, a raw-hex import, `redriveArchivedRecords` —
        // and `FirmwareAwareR24Decoder` routes v25 straight to `_parseV25`,
        // which returns a gravity vector that ISN'T ONE: measured across all
        // 28,395 v25 records in `whoop-4.db`, its "z" takes three distinct
        // values, its "y" seventeen, its "x" is the high half of an f32, and
        // the median angle to the real v24 gravity at the SAME second is 83°.
        // A near-constant vector reads downstream as a perfectly still wrist,
        // which is the one thing the nullable accel columns exist to prevent.
        //
        // Banking it would also REPLACE (the second is the PK) the v24 row for
        // that second on 49% of records, deleting real HR and R-R. Refused at
        // the seam so no future caller can reintroduce it by accident. The
        // bytes stay in `raw_archive`, whole and unpruned.
        if (r != null && r.histVersion == 25) return null;
        if (r != null && r.tsEpoch > 0) {
          final v24 = proto.parseV24Status(bytes);
          return Sample(
            tsEpoch: r.tsEpoch,
            counter: r.counter,
            hr: r.hr,
            rrIntervalsMs: List<int>.from(r.rrIntervalsMs),
            // ABSENT ACCEL STAYS ABSENT. These used to coalesce to 0, which is
            // a reading — a perfectly still wrist — and it is the same
            // fabricated stillness the nullable columns and the v25 refusal
            // above exist to prevent. protocol now returns an empty `accelG`
            // for a record whose accelerometer it will not vouch for, so the
            // fallback is null, exactly as the gen5 `gravityG` path above does.
            ax: r.accelG.isNotEmpty ? r.accelG[0] : null,
            ay: r.accelG.length > 1 ? r.accelG[1] : null,
            az: r.accelG.length > 2 ? r.accelG[2] : null,
            spo2RedRaw: r.spo2RedRaw,
            spo2IrRaw: r.spo2IrRaw,
            // raw column passthrough, same as the ble path. not read as a temp.
            // ignore: deprecated_member_use
            skinTempRaw: r.skinTempRaw,
            // gen4 ambient-light ADC. 0 (unconfirmed optical block) is turned
            // into NULL at the write, not here — see _queueDecodedOneHz.
            ambientRaw: r.ambientRaw,
            skinTempCand: v24?.temperatureCandidateRaw,
            tsSubsec: r.tsSubsec,
            // The 4.0's own sleep flag, v24 inner[80] bits 4-5 — same code and
            // column as gen5's sleepStateRawNibble above, and the same mapping
            // as the live drain's sampleFromGen4Historical, which this
            // duplicates because lib/data must not depend on lib/ble.
            bandSleepState: v24?.activityState.index,
          );
        }
      } catch (_) {}
    }
    return null;
  }

  /// Queues the decoded_onehz + decoded_rr writes for one raw onto [batch].
  /// Returns the number of batch operations added, so a caller committing a
  /// large offload can chunk the batch to bound the native argument-list size
  /// (see [commitSyncBatch]).
  static int _queueDecodedOneHz(
    Batch batch,
    RawRecord raw,
    Sample? sample, {
    String? deviceFamily,
    String deviceId = kPrimaryDeviceId,
    // TRUE ONLY FROM A MID-LADDER REPLAY, and it is not a style choice. This
    // map is also written by `_backfillDecodedStore` (rungs oldV<11 / oldV<20)
    // and `redriveArchivedRecords` (rung oldV<44), both of which run BEFORE the
    // v47 rung hands `device_id` / `ts_ms` back — and naming a column that does
    // not exist yet throws inside onUpgrade's one exclusive transaction and
    // quarantines the whole database. Their rows are re-keyed by
    // [_rekeyTableByDevice] a few rungs later, from `rec_ts`, which is the same
    // value this path would have written.
    //
    // The default is FALSE and the key columns are named, deliberately: the
    // opposite default would let a forgotten argument write every row at
    // ('', 0), where REPLACE collapses the entire store to ONE row.
    bool preDeviceKey = false,
  }) {
    final decoded = _decodeOneHzSample(raw, preferred: sample);
    if (decoded == null) {
      // Gen4 R10-lite has no accel/optical, so it stays out of decoded_onehz —
      // but it DOES carry an R-R block (protocol 539a97b), and dropping it here
      // is permanent, not degraded: the record commits as decoded, so it is
      // never archived, and the band is then acked to trim it. Persist the
      // beats on their own. `samples` cannot hold them — it is (counter, ts, hr).
      if (sample != null &&
          sample.rrIntervalsMs.isNotEmpty &&
          _isGen4R10LiteHistorical(raw.hex)) {
        return _queueRrBeats(
          batch,
          _recTsFrom(raw, sample),
          sample,
          deviceFamily: deviceFamily,
          deviceId: deviceId,
          preDeviceKey: preDeviceKey,
        );
      }
      return 0;
    }
    final recTs = _recTsFrom(raw, decoded);
    final ambient = decoded.ambientRaw == 0 ? null : decoded.ambientRaw;
    // TIME-KEYED, NEWEST-WINS (dedupe records by their embedded timestamp,
    // not by the volatile counter). decoded_onehz is keyed by
    // (device_id, ts_ms) and decoded_rr by (device_id, ts_ms, beat_index),
    // with ts_ms = rec_ts * 1000; rec_ts is the indexed range field. We use
    // REPLACE, not IGNORE: a freshly-offloaded record for a given second
    // should win over a stale one. Because the second is the key, the strap's
    // per-reboot counter reset can no longer make one second's record evict
    // another's (the pre-fix counter-PK eviction that silently, unrecoverably
    // deleted 1 Hz rows).
    batch.insert('decoded_onehz', {
      // v47: WHICH DEVICE, in front of the key. '' is the primary band and
      // nothing else may ever use it — see _createDecodedStore for why an
      // unstable BLE remoteId must never reach this column.
      'device_id': ?(preDeviceKey ? null : deviceId),
      // `rec_ts * 1000` EXACTLY, never `+ tsSubsec`. The key has to stay as
      // unique as `rec_ts` was or the newest-wins dedupe splits into one row
      // per sub-second and every count in the app changes. The millisecond
      // resolution is headroom for a faster-than-1-Hz source, not a place to
      // put this record's own sub-second (which already has `ts_subsec`).
      'ts_ms': ?(preDeviceKey ? null : recTs * 1000),
      'rec_ts': recTs,
      'counter': raw.counter,
      // v43: ABSENCE IS NULL HERE TOO. `hr == 0` is the off-skin sentinel, so
      // writing a 0 for a record that simply has no heart-rate field asserts
      // the band was off the wrist. Every reader gates `hr > 0` (SQL) or maps
      // NULL to the same 0 (Dart), so this changes no number — it stops the
      // ledger from claiming something the record never said, and it is what
      // lets an accel-only record (gen4 v25) be banked at all. See
      // _createDecodedStore.
      'hr': decoded.hr > 0 ? decoded.hr : null,
      // NO `?? 0` on ANY of these (schema v39 made the sensor columns
      // nullable): a null must land in the DB as NULL. Zeroing invented a real
      // 0 g gravity vector, a real ADC count of 0, a 0-step second and a 0 °C
      // skin temperature for every record that simply did not carry the field.
      'ax': decoded.ax,
      'ay': decoded.ay,
      'az': decoded.az,
      'spo2_red_raw': decoded.spo2RedRaw,
      'spo2_ir_raw': decoded.spo2IrRaw,
      'skin_temp_raw': decoded.skinTempRaw,
      'step_count': decoded.stepCount,
      'step_cadence': decoded.stepCadence,
      'activity_class': decoded.activityClass,
      'skin_temp_c': decoded.skinTempC,
      'on_wrist': decoded.onWrist,
      'hr_valid': decoded.hrValid == null ? null : (decoded.hrValid! ? 1 : 0),
      'hr_alt': decoded.hrAlt,
      // MT-12 — gen5's second/third temperature channels and its own
      // signal-quality figure. Stored, unnamed, unread. See Sample.tempCh2C.
      'temp_ch2_c': decoded.tempCh2C,
      'temp_ch3_c': decoded.tempCh3C,
      'signal_quality_logvar': decoded.signalQualityLogVar,
      // OMITTED when null, unlike the three above: this column is newer than
      // the mid-ladder `_backfillDecodedStore`, which writes through this map
      // on the oldV<11 / oldV<20 rungs — before any step has handed the column
      // back. Naming a column that does not exist yet throws inside
      // onUpgrade's single transaction and quarantines the database. Only a
      // gen5 record carries a value, and no gen5 record is in a pre-v11
      // `raw_records`, so omitting-when-null loses nothing.
      'dyn_accel_g': ?decoded.dynAccelG,
      // The record's own sub-second. Omitted-when-null for the same
      // mid-ladder-backfill reason as `dyn_accel_g` directly above.
      'ts_subsec': ?decoded.tsSubsec,
      // The band's own wake/sleep envelope, gen5/MG and gen4 v24. A gen4
      // record CAN carry it through the mid-ladder backfill, which is safe for
      // the same reason `ambient_raw` (gen4-only) is: the column is in
      // `_ensureDecodedOneHzBandFields`, which `_createDecodedStore` and every
      // rebuild run before the backfill writes. Omitted-when-null regardless.
      'band_sleep_state': ?decoded.bandSleepState,
      // 0 IS THE ABSENT SENTINEL, NOT A READING. records.dart:501 emits
      // `ambientRaw: optical ? u16@70 : 0`, so every unconfirmed record version
      // reports 0 — writing that through would turn "we did not read the
      // channel" into a real measurement of total darkness on a one-sided
      // signal where dark already means nothing. Omitted-when-null (same form
      // as device_family) so the mid-ladder backfill can't name a column a
      // pre-v42 rebuild has not handed back yet.
      'ambient_raw': ?ambient,
      // NULL stays absent: a record without the v24 tail writes no value. Not
      // named on the mid-ladder replay: the column does not exist yet there,
      // and the later rebuilds copy an explicit column list that omits it.
      if (!preDeviceKey) 'skin_temp_cand': ?decoded.skinTempCand,
      // Which strap measured this second. Stamped from the live link; unknown
      // provenance is NULL, never a guess. See _ensureDeviceFamilyColumns.
      //
      // OMITTED when null rather than written as null — same stored value (the
      // column has no DEFAULT), but this map is also used by the MID-LADDER
      // `_backfillDecodedStore`, which runs before the v41 rung adds the
      // column. Naming a column that does not exist yet throws inside
      // onUpgrade's single transaction and quarantines the whole database.
      'device_family': ?deviceFamily,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return 1 /* the decoded_onehz insert */ +
        _queueRrBeats(
          batch,
          recTs,
          decoded,
          deviceFamily: deviceFamily,
          deviceId: deviceId,
          preDeviceKey: preDeviceKey,
        );
  }

  /// `rec_ts` for one raw+decoded pair.
  ///
  /// `??` substitutes on NULL only, and `rec_ts` determines the primary key
  /// (`ts_ms = rec_ts * 1000` under `(device_id, ts_ms)`). The
  /// legacy `raw_records.rec_ts` column is `NOT NULL DEFAULT 0`, so every
  /// undated row [_backfillDecodedStore] replays arrives here as an explicit
  /// 0 — which under the old counter PK coexisted harmlessly and under this
  /// one REPLACE-evicts all the others down to a single row. Same `> 0`
  /// fallback [_recTsFor] uses (the decoded sample already carries the
  /// timestamp, so going through it would re-decode the hex for nothing).
  static int _recTsFrom(RawRecord raw, Sample decoded) {
    final rawRecTs = raw.recTs;
    return (rawRecTs != null && rawRecTs > 0) ? rawRecTs : decoded.tsEpoch;
  }


  /// Writes one record's RR beats. Returns the ops queued.
  ///
  /// With a beat time for every beat the record's beats are merged into the
  /// second by `beat_ts_ms` (see below); otherwise the second is replaced.
  /// Clear the second before reinserting so a SHRINKING beat count can't strand
  /// stale high-index beats. The child's key extends the parent's `(device_id,
  /// ts_ms)`, so this single DELETE of the writing device's second replaces the
  /// old counter-based orphan guard. (The mid-ladder replay that runs before
  /// v47 adds the device key — [preDeviceKey] — can only clear by `rec_ts`,
  /// because no other key exists yet.)
  static int _queueRrBeats(
    Batch batch,
    int recTs,
    Sample decoded, {
    String? deviceFamily,
    String deviceId = kPrimaryDeviceId,
    bool preDeviceKey = false,
    // Queue nothing unless the beats can be merged by time: for a caller that
    // must not replace a second it did not write.
    bool mergeOnly = false,
  }) {
    final beatTs = beatTimesMs(recTs, decoded.tsSubsec, decoded.rrIntervalsMs);
    // MERGE BY BEAT TIME, when every beat of this record has one. A WHOOP 4
    // record comes every 0.9614 s, so about one in 26 shares its Unix second
    // with a neighbour, and the neighbour's beats are not this record's to
    // delete. Each beat replaces only the row at its own `beat_ts_ms` (so a
    // re-offload of the same record is idempotent and keeps its slot) or, if
    // new, takes the next free `beat_index` of the second. The indices stay
    // dense, which the restore merge relies on (it clears the tail past the
    // backup's highest index). A record re-offloaded after its neighbour is
    // unaffected: it keeps its slot, so read order is insertion order, and the
    // beat axis already holds backward placements.
    // Rows with no beat time (written before the column existed) cannot be
    // told apart from this record's beats, so they are replaced with it.
    final merge = !preDeviceKey &&
        decoded.tsSubsec != null &&
        !beatTs.contains(null);
    if (!merge && mergeOnly) return 0;
    if (merge) {
      batch.rawDelete(
        'DELETE FROM decoded_rr WHERE device_id = ? AND ts_ms = ? '
        'AND beat_ts_ms IS NULL',
        [deviceId, recTs * 1000],
      );
      var ops = 1;
      for (var i = 0; i < decoded.rrIntervalsMs.length; i++) {
        final rr = decoded.rrIntervalsMs[i];
        if (rr <= 0) continue;
        batch.rawInsert(
          'INSERT OR REPLACE INTO decoded_rr (device_id, ts_ms, rec_ts, '
          'beat_index, rr_ts_ms, rr_ms, beat_ts_ms, device_family) '
          'VALUES (?, ?, ?, COALESCE('
          '(SELECT beat_index FROM decoded_rr '
          'WHERE device_id = ? AND ts_ms = ? AND beat_ts_ms = ?), '
          '(SELECT COALESCE(MAX(beat_index) + 1, 0) '
          'FROM decoded_rr WHERE device_id = ? AND ts_ms = ?)), ?, ?, ?, ?)',
          [
            deviceId,
            recTs * 1000,
            recTs,
            deviceId,
            recTs * 1000,
            beatTs[i],
            deviceId,
            recTs * 1000,
            recTs * 1000,
            rr,
            beatTs[i],
            deviceFamily,
          ],
        );
        ops++;
      }
      return ops;
    }
    // SCOPED TO THE WRITING DEVICE (v47). Unscoped, this cleared every device's
    // beats for the second — so a second band writing one row deleted the
    // first band's R-R for that second, permanently (no raw copy is kept to
    // rebuild it). Same key prefix as the parent row, so the PK serves the
    // delete.
    if (preDeviceKey) {
      batch.rawDelete('DELETE FROM decoded_rr WHERE rec_ts = ?', [recTs]);
    } else {
      batch.rawDelete(
        'DELETE FROM decoded_rr WHERE device_id = ? AND ts_ms = ?',
        [deviceId, recTs * 1000],
      );
    }
    var ops = 1;
    for (var i = 0; i < decoded.rrIntervalsMs.length; i++) {
      final rr = decoded.rrIntervalsMs[i];
      if (rr <= 0) continue;
      batch.insert('decoded_rr', {
        // Same key prefix as the parent row — see _createDecodedStore. Omitted
        // on the mid-ladder replay for the reason _queueDecodedOneHz gives.
        'device_id': ?(preDeviceKey ? null : deviceId),
        'ts_ms': ?(preDeviceKey ? null : recTs * 1000),
        'rec_ts': recTs,
        'beat_index': i,
        // UNCHANGED, DELIBERATELY. `rr_ts_ms` stays `rec_ts * 1000` and
        // `beat_ts_ms` lands beside it instead of replacing it, for one
        // concrete reason: the sub-second is NOT RECOVERABLE for a row already
        // on disk. Nothing stores it, and the raw frames it could be re-read
        // from are pruned at the retention edge — so redefining this column
        // would leave two different quantities living in it with nothing able
        // to tell them apart. A nullable column beside it says the true thing:
        // NULL is "we did not keep the sub-second for this beat", which is
        // exactly the case for every row written before today.
        //
        // The compute layer (substrate.dart, derive_prepare.dart) now prefers
        // `beat_ts_ms` and falls back to this column, so `rr_ts_ms` stays the
        // honest answer for every row that has no sub-second — which is every
        // row written before the column existed.
        'rr_ts_ms': recTs * 1000,
        'rr_ms': rr,
        // Omitted when null — see _queueDecodedOneHz. Also newer than the
        // mid-ladder backfill, same trap.
        'beat_ts_ms': ?beatTs[i],
        'device_family': ?deviceFamily,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      ops++;
    }
    return ops;
  }

  /// Queue one [NeutralSample] — a row from a band with no framed record to
  /// decode — plus its beats. Returns the op count, same contract as
  /// [_queueDecodedOneHz]. The union of `hrs_link._flush` and
  /// `oura_link._commit`'s bodies, not new logic — see M1 spec §9.3.
  ///
  /// Newest wins, PER FIELD: a sample carries only what it measured (null =
  /// "this sample has no heart rate", not "the second had none"), so two
  /// samples for the same second (a strap's HR record and its temperature
  /// record, both stamped on the same minute) MERGE instead of the later one
  /// replacing the row and nulling the earlier one's column. A field the new
  /// sample does carry overwrites, so a re-read of the same range is still
  /// idempotent and a fresh value still beats a stale one. INSERT OR IGNORE +
  /// UPDATE COALESCE rather than an upsert: `ON CONFLICT DO UPDATE` needs
  /// SQLite 3.24 and Android 8 ships 3.18.
  ///
  /// `beat_ts_ms` is [NeutralSample.beatTsMs] when the host timed the beats
  /// (an arrival-stamped strap, off its own beat chain), NULL otherwise.
  ///
  /// `counter` is 0. It is a WHOOP flash-record number this class of band does
  /// not have; nothing reads the column except `ORDER BY rec_ts, counter`.
  /// ponytail: make it nullable when db.dart is next open for a schema
  /// change — the note was already carried in both files this merges.
  static int _queueNeutralOneHz(
    Batch batch,
    NeutralSample n, {
    // NOT nullable, unlike the framed path's: see the refusal in
    // [_commitSyncBatchLocked] — an unnamed `source` reads as the primary band.
    required String deviceFamily,
    required String deviceId,
  }) {
    final recTs = n.tsEpoch;
    batch.insert(
      'decoded_onehz',
      {
        'device_id': deviceId,
        'ts_ms': recTs * 1000,
        'rec_ts': recTs,
        'counter': 0,
        // Absent is NULL, never zeroed — same rule _queueDecodedOneHz
        // follows for hr/accel/optical.
        'hr': n.hr,
        'skin_temp_c': n.skinTempC,
        'dev_rmssd_ms': n.deviceRmssdMs,
        'dev_resp_brpm': n.deviceRespBrpm,
        'ax': n.accelG?.$1,
        'ay': n.accelG?.$2,
        'az': n.accelG?.$3,
        'device_family': deviceFamily,
        'source': deviceFamily,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    batch.rawUpdate(
      'UPDATE decoded_onehz SET hr = COALESCE(?, hr), '
      'skin_temp_c = COALESCE(?, skin_temp_c), '
      'dev_rmssd_ms = COALESCE(?, dev_rmssd_ms), '
      'dev_resp_brpm = COALESCE(?, dev_resp_brpm), '
      'ax = COALESCE(?, ax), ay = COALESCE(?, ay), az = COALESCE(?, az), '
      'rec_ts = ?, counter = 0, '
      'device_family = ?, source = ? WHERE device_id = ? AND ts_ms = ?',
      [n.hr, n.skinTempC, n.deviceRmssdMs, n.deviceRespBrpm,
          n.accelG?.$1, n.accelG?.$2, n.accelG?.$3,
          recTs, deviceFamily, deviceFamily, deviceId, recTs * 1000],
    );
    var ops = 2;
    // A sample with no heart side (a temperature record) leaves the second's
    // beats alone: they belong to the HR sample it merged with.
    // Neither does a heart rate alone from a wearable whose beats arrive by
    // themselves: its history is read again long after them.
    if (n.rrMs.isEmpty &&
        (n.hr == null || kRawFamilies.contains(deviceFamily))) {
      return ops;
    }
    // SCOPED TO THE WRITING DEVICE. Clear the second before reinserting so a
    // shrinking beat count can't strand stale high-index beats — same
    // reasoning as _queueRrBeats, and it must run even when this sample
    // carries no beats, so a later re-read with fewer beats can't leave a
    // stale tail from an earlier one.
    batch.rawDelete(
      'DELETE FROM decoded_rr WHERE device_id = ? AND ts_ms = ?',
      [deviceId, recTs * 1000],
    );
    for (var i = 0; i < n.rrMs.length; i++) {
      final rr = n.rrMs[i];
      if (rr <= 0) continue;
      batch.insert(
        'decoded_rr',
        {
          'device_id': deviceId,
          'ts_ms': recTs * 1000,
          'rec_ts': recTs,
          'beat_index': i,
          'rr_ts_ms': recTs * 1000,
          'rr_ms': rr,
          // The beat's own end time when the host kept it (a strap's chain);
          // NULL otherwise, as on every row before it was kept.
          'beat_ts_ms': ?n.beatTsMs?[i],
          'device_family': deviceFamily,
          'source': deviceFamily,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      ops++;
    }
    return ops;
  }

  static Future<void> _backfillDecodedStore(Database db) async {
    // MUST run before the first insert. This backfill writes through
    // `_queueDecodedOneHz`, which since v43 writes NULL for a record with no
    // heart rate — and it is called from the oldV<11 and oldV<20 rungs, where
    // `decoded_onehz.hr` is still `NOT NULL`. An off-skin record (hr = 0, which
    // is ordinary, not rare) would then fail the constraint, throw inside
    // `onUpgrade`, roll the WHOLE ladder back and quarantine the database — the
    // standing trap this file is full of guards against. Self-skipping (one
    // PRAGMA) once the column is already nullable.
    await _relaxDecodedHrNull(db);
    // SAME REASON, THE OTHER DIRECTION: these two columns are NEWER than this
    // backfill, and unlike `ambient_raw` / `dyn_accel_g` (which are null on
    // everything a pre-v11 `raw_records` can hold, so the omit-when-null form
    // never names them) the sub-second is present on every real gen4 record
    // being replayed here. Naming a column the ladder has not handed back yet
    // throws inside onUpgrade's single transaction and quarantines the whole
    // database. Both are ADD COLUMN, idempotent, and no-ops on a missing table.
    await _addColumnIfMissing(db, 'decoded_onehz', 'ts_subsec', 'INTEGER');
    await _ensureBeatTimeColumn(db);
    const pageSize = 1000;
    int afterCounter = -1;
    while (true) {
      final rows = await db.query(
        'raw_records',
        columns: ['counter', 'hex', 'packet_type', 'captured_at', 'rec_ts'],
        where: 'counter > ? AND packet_type = ?',
        whereArgs: [afterCounter, 47],
        orderBy: 'counter ASC',
        limit: pageSize,
      );
      if (rows.isEmpty) return;
      final batch = db.batch();
      for (final row in rows) {
        final raw = RawRecord(
          counter: (row['counter'] as num?)?.toInt() ?? 0,
          packetType: (row['packet_type'] as num?)?.toInt() ?? 0,
          hex: row['hex'] as String,
          capturedAt: (row['captured_at'] as num?)?.toInt() ?? 0,
          recTs: (row['rec_ts'] as num?)?.toInt(),
        );
        // MID-LADDER: `device_id` / `ts_ms` do not exist yet (v47 rung). See
        // _queueDecodedOneHz's `preDeviceKey`.
        _queueDecodedOneHz(batch, raw, null, preDeviceKey: true);
      }
      await batch.commit(noResult: true);
      afterCounter = (rows.last['counter'] as num?)?.toInt() ?? afterCounter;
      if (rows.length < pageSize) return;
    }
  }

  // Events (wrist on/off, charging, battery, double-tap, …) — live OR from sync.
  // Keyed by the full frame hex so re-delivered identical events dedupe. Retained
  // until uploaded, then deleted (same guarantee as raw_records).
  static Future<void> _createEvents(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS events (
        device_id TEXT NOT NULL DEFAULT '$kPrimaryDeviceId',
        hex TEXT NOT NULL,
        event_id INTEGER,
        ts INTEGER,
        captured_at INTEGER NOT NULL,
        PRIMARY KEY (device_id, hex)
      )
    ''');
    // The PK is the frame hex, so a `ts` window (the timeline's day query, and
    // the retention prune) was a full table scan. Cheap to build — `events` is
    // pruned to the retention window.
    await db.execute('CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts)');
  }

  // band_events / band_battery — structured local history for device-state
  // signals that were previously only ephemeral or raw-only. Additive beside
  // the upload-queue `events` table.
  static Future<void> _createBandSignals(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS band_events (
        device_id TEXT NOT NULL DEFAULT '$kPrimaryDeviceId',
        hex TEXT NOT NULL,
        event_id INTEGER NOT NULL,
        name TEXT NOT NULL,
        ts INTEGER NOT NULL,
        payload_json TEXT NOT NULL DEFAULT '{}',
        captured_at INTEGER NOT NULL,
        PRIMARY KEY (device_id, hex)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_band_events_ts ON band_events(ts, event_id)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS band_battery (
        device_id TEXT NOT NULL DEFAULT '$kPrimaryDeviceId',
        ts INTEGER NOT NULL,
        battery_pct REAL,
        charging INTEGER,
        wrist_on INTEGER,
        millivolts INTEGER,
        charge_units INTEGER,
        source TEXT NOT NULL,
        PRIMARY KEY (device_id, ts, source)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_band_battery_ts ON band_battery(ts DESC)',
    );
    await _createBandBacklog(db);
  }

  /// band_backlog — the strap's own ring-buffer bookkeeping, one row per
  /// connect. `pages_behind` is fully parsed by the protocol
  /// (`control.dart:652`) and arrives on a response edge already reads; until
  /// now it had zero readers anywhere in the app and was decoded and dropped.
  ///
  /// DEVICE STATE, NOT PHYSIOLOGY. It can claim exactly what it says: how much
  /// the band is still holding, and whether its ring has wrapped. That is the
  /// one distinction the app currently cannot draw — a STALLED offload versus
  /// an idle one — and `wrap_count` moving between two connects is a hard fact
  /// that data was overwritten before we ever saw it.
  ///
  /// NOT PRUNED, for the band_battery reason: a retention cap on a series whose
  /// only use is comparing today's reading to the last one destroys it. Six
  /// narrow columns per connect is not a storage problem.
  ///
  /// `device_family` rides along because a page and a record mean different
  /// things on different straps — `free_records` on gen4 and on gen5 must never
  /// be put on the same axis or divided by the same records-per-day.
  ///
  /// `batchId` is deliberately NOT stored: it is a ring wrap count, not a
  /// unique batch id, so nothing here may be used to dedupe a batch.
  static Future<void> _createBandBacklog(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS band_backlog (
        device_id TEXT NOT NULL DEFAULT '$kPrimaryDeviceId',
        ts INTEGER NOT NULL,
        written INTEGER,
        used INTEGER,
        capacity INTEGER,
        trim_page INTEGER,
        wrap_count INTEGER,
        free_records INTEGER,
        device_family TEXT,
        PRIMARY KEY (device_id, ts)
      )
    ''');
  }

  /// Record one connect's `pages_behind` reading. [ts] is epoch SECONDS.
  ///
  /// LOGGING ONLY for now, by instruction: no copy, no notification, no
  /// headroom estimate. `free_records / records-per-day` is the headroom in
  /// days and `wrap_count` moving means a loss already happened, but the
  /// records-per-day divisor is per-device and has to be established from real
  /// logged data before any number goes in front of a user. This is what
  /// establishes it.
  static Future<void> putBandBacklog({
    required int ts,
    String deviceId = kPrimaryDeviceId,
    int? written,
    int? used,
    int? capacity,
    int? trimPage,
    int? wrapCount,
    int? freeRecords,
    String? deviceFamily,
  }) async {
    final db = await instance;
    await db.insert('band_backlog', {
      'device_id': deviceId,
      'ts': ts,
      'written': written,
      'used': used,
      'capacity': capacity,
      'trim_page': trimPage,
      'wrap_count': wrapCount,
      'free_records': freeRecords,
      // Unknown provenance stays NULL — never defaulted to gen4.
      'device_family': deviceFamily,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// The most recent [limit] backlog readings, newest first. [deviceId] scopes
  /// to one device when given; the one caller (ble_engine.dart) passes none in
  /// M3, so this still returns the newest row from any device — what a
  /// single-device install has always got.
  static Future<List<Map<String, dynamic>>> bandBacklog({
    int limit = 60,
    String? deviceId,
  }) async {
    final db = await instance;
    return db.query(
      'band_backlog',
      where: deviceId == null ? null : 'device_id = ?',
      whereArgs: deviceId == null ? null : [deviceId],
      orderBy: 'ts DESC',
      limit: limit,
    );
  }

  /// Additive: add the `millivolts` column to an existing band_battery table.
  /// Guarded — the column already exists on fresh installs (see _createBandSignals)
  /// and ALTER … ADD COLUMN throws if it's already there.
  static Future<void> _ensureBandBatteryMillivolts(Database db) =>
      _addColumnIfMissing(db, 'band_battery', 'millivolts', 'INTEGER');

  /// Additive: the strap's own charge counter. Same guard, same reason as
  /// [_ensureBandBatteryMillivolts]. See [extendedChargeUnits] for what it is
  /// and — more importantly — what it is not.
  static Future<void> _ensureBandBatteryChargeUnits(Database db) =>
      _addColumnIfMissing(db, 'band_battery', 'charge_units', 'INTEGER');

  /// Replay stored band events into `band_battery`.
  ///
  /// The point of running this at all: the writer added alongside it only fills
  /// the series from here forward, and `batteryHealth` reports a full-charge
  /// voltage and a charge count that only mean anything ACROSS the life of the
  /// pack. Everything needed to fill the past is already on disk — `band_events`
  /// keeps the whole frame — so an existing install gets its history rather than
  /// starting the series at this upgrade.
  ///
  /// BOUNDED, because this runs inside `openDatabase` under iOS's CPU watchdog
  /// (invariant 11): the two ids together are ~2,400 rows over 9 days on the
  /// largest real export, and non-charge/wear band events are pruned at the
  /// retention edge anyway, so the cap is a backstop and not the normal case.
  /// INSERT OR IGNORE, so it can never overwrite a row the live writer already
  /// wrote.
  static Future<void> _backfillBandBatteryFromEvents(DatabaseExecutor db) async {
    // A DB whose ladder has not created these yet (or is mid-ladder) must
    // NO-OP rather than throw. `redriveArchivedRecords` guards the same way and
    // for the same reason: a throw in here rolls the WHOLE upgrade back and
    // quarantines the database.
    for (final t in const ['band_events', 'band_battery']) {
      final present = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
        [t],
      );
      if (present.isEmpty) return;
    }
    const cap = 20000;
    final rows = await db.query(
      'band_events',
      columns: ['hex'],
      where: 'event_id IN (?, ?)',
      whereArgs: [proto.EventId.batteryLevel, kExtendedBatteryInfoEventId],
      orderBy: 'ts DESC',
      limit: cap,
    );
    if (rows.isEmpty) return;
    final batch = db.batch();
    var queued = 0;
    for (final r in rows) {
      final hex = r['hex'] as String?;
      if (hex == null) continue;
      Map<String, Object?>? row;
      try {
        final e = proto.parseEvent(proto.hexToBytes(hex));
        row = e == null ? null : batteryRowFromEvent(e);
      } catch (_) {
        // A frame this build cannot parse is one battery row we do not get.
        // It must never take the upgrade down with it.
        continue;
      }
      if (row == null) continue;
      batch.insert(
        'band_battery',
        row,
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      queued++;
    }
    if (queued > 0) await batch.commit(noResult: true);
  }

  /// The `(device_id, hex)`-keyed table the ladder rungs below v58 build and
  /// re-key ([_rekeyByDeviceIdV51]). Only the ladder creates it now; the open
  /// pass converts it into [rawArchiveTable] ([_ensureRawArchiveStore]).
  static Future<void> _createLegacyRawArchive(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS raw_archive (
        device_id TEXT NOT NULL DEFAULT '$kPrimaryDeviceId',
        hex TEXT NOT NULL,
        counter INTEGER,
        packet_type INTEGER NOT NULL,
        rec_ts INTEGER,
        captured_at INTEGER NOT NULL,
        reason TEXT NOT NULL,
        PRIMARY KEY (device_id, hex)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_raw_archive_captured '
      'ON raw_archive(captured_at DESC)',
    );
  }

  /// Where archived frames are stored: [_createRawArchiveFrames]. Readers keep
  /// reading the `raw_archive` view, which gives the frame back as `hex`.
  static const String rawArchiveTable = 'raw_archive_frames';

  /// A pre-conversion `raw_archive` table, renamed aside on open and moved
  /// into [rawArchiveTable] in pages by [migrateLegacyRawArchive].
  static const String _rawArchiveLegacy = 'raw_archive_legacy';

  /// The view every reader goes through ([_ensureRawArchiveView]). NOT named
  /// `raw_archive`: an older build opening this file after a rollback runs
  /// `CREATE TABLE IF NOT EXISTS raw_archive` and then `CREATE INDEX IF NOT
  /// EXISTS idx_raw_archive_captured ON raw_archive`, and SQLite refuses to
  /// index a view before it looks at the name, so a view under the old name
  /// failed that open and got the database quarantined. With the name free,
  /// the old build makes itself an empty table, the index line is a no-op
  /// (the name is taken by [rawArchiveTable]'s), and the next open of this
  /// build folds whatever it wrote back in ([_ensureRawArchiveStore]).
  static const String rawArchiveView = 'raw_archive_view';

  /// The frame as the `raw_archive` view's `hex` column: the stored text for a
  /// frame kept verbatim, else the bytes in lowercase hex — exactly the
  /// string [rawArchiveRow] was handed.
  static const String _rawArchiveHexSql = 'COALESCE(hex, lower(hex(frame)))';

  /// Durable archive for historical records we received but could not decode
  /// (unknown/unsupported version). Thinned to a stated SAMPLE RATE behind the
  /// retention edge and otherwise kept forever — the point is that a future
  /// firmware's records survive until we understand the format, and a sample is
  /// what a decode needs. See [thinRawArchiveBefore] for the numbers. Keyed by
  /// frame CONTENT (`hash`), like `events`/`band_events` — NOT by `counter`.
  /// The strap resets its record counter to ~0 on every reboot, so two
  /// DISTINCT undecodable frames from different boots can collide on a reused
  /// counter; a `counter`-PK + IGNORE silently DROPPED the second, in the one
  /// table whose whole purpose is to never lose a frame. Keying on the bytes
  /// means an identical re-flood (missed-ACK redelivery) still dedups, while
  /// genuinely distinct frames both survive a counter collision. `counter` is
  /// retained as a plain forensic column.
  ///
  /// THE BYTES, NOT THEIR HEX, AND KEYED BY A HASH. The table this replaces
  /// stored each frame as hex TEXT under `PRIMARY KEY (device_id, hex)` on a
  /// rowid table, so every frame was written twice — once in the row and once
  /// in the key's autoindex — at two characters a byte: a 2,128-byte WHOOP MG
  /// v20 frame cost ~9 KB, ~10,500 of them a day. Here it is one BLOB under a
  /// 20-byte SHA-1 of it, ~4.2 KB a frame (a 2.2 KB row cannot share a 4 KB
  /// page with a second one, so each takes a page). `frame` is last so a
  /// scan of the small columns (thinning, stats) never walks its overflow
  /// pages. A rowid table still: [_mergeFromDbFile] pages restores by rowid.
  ///
  /// `hex` keeps the text verbatim, with `frame` NULL, when it is not the
  /// canonical lowercase hex of some bytes — so nothing is ever rewritten on
  /// the way in, whatever a caller handed over.
  static Future<void> _createRawArchiveFrames(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $rawArchiveTable (
        device_id TEXT NOT NULL DEFAULT '$kPrimaryDeviceId',
        hash BLOB NOT NULL,
        counter INTEGER,
        packet_type INTEGER NOT NULL,
        rec_ts INTEGER,
        captured_at INTEGER NOT NULL,
        reason TEXT NOT NULL,
        hex TEXT,
        frame BLOB,
        UNIQUE (device_id, hash)
      )
    ''');
    // Same name as the old table's index. An older build opening this file
    // runs `CREATE INDEX IF NOT EXISTS idx_raw_archive_captured ON
    // raw_archive`, which the existing name turns into a no-op instead of an
    // attempt to index a view (which fails the open).
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_raw_archive_captured '
      'ON $rawArchiveTable(captured_at DESC)',
    );
    // Every reader filters on reason (the re-drive, the vendor inputs, the
    // thinning) and most on device too.
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_raw_archive_reason '
      'ON $rawArchiveTable(reason, device_id)',
    );
  }

  /// `raw_archive` as every reader has always seen it, over [rawArchiveTable]
  /// (and the legacy table while [migrateLegacyRawArchive] is still moving
  /// it). The INSTEAD OF triggers keep plain inserts and deletes against the
  /// old name working — an older build after a rollback, a test fixture —
  /// with the text itself as the key: correct, just without the size saving.
  /// Everything in this build writes through [rawArchiveRow] instead.
  static Future<void> _ensureRawArchiveView(DatabaseExecutor db) async {
    final legacy = await _objectType(db, _rawArchiveLegacy) == 'table';
    await db.execute('DROP TRIGGER IF EXISTS raw_archive_insert');
    await db.execute('DROP TRIGGER IF EXISTS raw_archive_delete');
    // The view's old name, from a build of this layout before the rename.
    if (await _objectType(db, 'raw_archive') == 'view') {
      await db.execute('DROP VIEW raw_archive');
    }
    await db.execute('DROP VIEW IF EXISTS $rawArchiveView');
    await db.execute(
      'CREATE VIEW $rawArchiveView AS '
      'SELECT device_id, $_rawArchiveHexSql AS hex, counter, packet_type, '
      'rec_ts, captured_at, reason FROM $rawArchiveTable'
      '${legacy ? ' UNION ALL SELECT device_id, hex, counter, packet_type, '
          'rec_ts, captured_at, reason FROM $_rawArchiveLegacy' : ''}',
    );
    await db.execute(
      'CREATE TRIGGER IF NOT EXISTS raw_archive_insert '
      'INSTEAD OF INSERT ON $rawArchiveView BEGIN '
      'INSERT OR IGNORE INTO $rawArchiveTable '
      '(device_id, hash, counter, packet_type, rec_ts, captured_at, reason, hex) '
      "VALUES (COALESCE(NEW.device_id, '$kPrimaryDeviceId'), "
      "CAST('text:' || NEW.hex AS BLOB), NEW.counter, NEW.packet_type, "
      'NEW.rec_ts, NEW.captured_at, NEW.reason, NEW.hex); END',
    );
    await db.execute(
      'CREATE TRIGGER IF NOT EXISTS raw_archive_delete '
      'INSTEAD OF DELETE ON $rawArchiveView BEGIN '
      'DELETE FROM $rawArchiveTable WHERE device_id = OLD.device_id '
      'AND $_rawArchiveHexSql = OLD.hex; '
      '${legacy ? 'DELETE FROM $_rawArchiveLegacy WHERE device_id = '
          'OLD.device_id AND hex = OLD.hex; ' : ''}END',
    );
  }

  /// `'table'`, `'view'`, … for [name] in sqlite_master, or null.
  static Future<String?> _objectType(DatabaseExecutor db, String name) async {
    final rows = await db.rawQuery(
      'SELECT type FROM sqlite_master WHERE name = ? LIMIT 1',
      [name],
    );
    return rows.isEmpty ? null : rows.first['type'] as String?;
  }

  /// The archive store, on every open. A database still holding the old
  /// `raw_archive` TABLE has it renamed aside — O(1), no row touched, so safe
  /// under the launch watchdog (invariant 11) — and the rows move later, in
  /// pages, off the open path ([migrateLegacyRawArchive]). The view unions
  /// both until then, so no reader ever sees a frame missing.
  static Future<void> _ensureRawArchiveStore(Database db) async {
    if (await _objectType(db, 'raw_archive') == 'table') {
      // One transaction: a crash between the rename and the index drop would
      // leave the frames table without its captured_at index until the
      // legacy table is gone, because the index name is still taken.
      await db.transaction((txn) async {
        // A build from before the v51 rekey, rolled back to, makes this table
        // without device_id; the view and the move both read it. Filled the
        // way the v51 rekey filled it: the primary device.
        if (!(await _columnsOf(txn, 'raw_archive')).contains('device_id')) {
          await txn.execute(
            'ALTER TABLE raw_archive ADD COLUMN device_id TEXT NOT NULL '
            "DEFAULT '$kPrimaryDeviceId'",
          );
        }
        if (await _objectType(txn, _rawArchiveLegacy) == 'table') {
          // Only reachable if a file was hand-assembled with both; fold the
          // newer table into the aside one rather than lose either.
          await txn.execute(
            'INSERT OR IGNORE INTO $_rawArchiveLegacy '
            '(device_id, hex, counter, packet_type, rec_ts, captured_at, '
            'reason) SELECT device_id, hex, counter, packet_type, rec_ts, '
            'captured_at, reason FROM raw_archive',
          );
          await txn.execute('DROP TABLE raw_archive');
        } else {
          await txn
              .execute('ALTER TABLE raw_archive RENAME TO $_rawArchiveLegacy');
        }
        // Frees the name for [rawArchiveTable]'s index (see there).
        await txn.execute('DROP INDEX IF EXISTS idx_raw_archive_captured');
      });
    }
    await _createRawArchiveFrames(db);
    if (await _objectType(db, rawArchiveView) != 'view' ||
        await _objectType(db, 'raw_archive') == 'view') {
      await _ensureRawArchiveView(db);
    } else if ((await _objectType(db, _rawArchiveLegacy) == 'table') !=
        (await db.rawQuery(
          "SELECT 1 FROM sqlite_master WHERE type = 'view' "
          "AND name = '$rawArchiveView' AND sql LIKE '%$_rawArchiveLegacy%'",
        ))
            .isNotEmpty) {
      // The view and the legacy table disagree (a restore, a crash between
      // the drop and the rebuild): rebuild the view and its triggers.
      await db.execute('DROP TRIGGER IF EXISTS raw_archive_insert');
      await db.execute('DROP TRIGGER IF EXISTS raw_archive_delete');
      await _ensureRawArchiveView(db);
    }
  }

  /// [hex] as bytes when it is canonical lowercase hex (even length, 0-9a-f),
  /// else null — so `lower(hex(frame))` gives back exactly [hex].
  static Uint8List? _canonicalHexBytes(String hex) {
    final n = hex.length;
    if (n == 0 || n.isOdd) return null;
    final out = Uint8List(n >> 1);
    int nibble(int c) {
      if (c >= 0x30 && c <= 0x39) return c - 0x30;
      if (c >= 0x61 && c <= 0x66) return c - 0x61 + 10;
      return -1;
    }

    for (var i = 0; i < n; i += 2) {
      final hi = nibble(hex.codeUnitAt(i)), lo = nibble(hex.codeUnitAt(i + 1));
      if (hi < 0 || lo < 0) return null;
      out[i >> 1] = (hi << 4) | lo;
    }
    return out;
  }

  /// The [rawArchiveTable] row for one archived frame. Every writer in this
  /// build goes through here (the drain commit, the fallback path, the
  /// legacy move, a restore), so the key is always the same function of the
  /// frame: SHA-1 of the bytes, or of the text when it is kept verbatim.
  static Map<String, Object?> rawArchiveRow({
    required String deviceId,
    required String hex,
    required int? counter,
    required int packetType,
    required int? recTs,
    required int capturedAt,
    required String reason,
  }) {
    final bytes = _canonicalHexBytes(hex);
    return {
      'device_id': deviceId,
      'hash': Uint8List.fromList(
        bytes != null
            ? sha1.convert(bytes).bytes
            : sha1.convert(utf8.encode('text:$hex')).bytes,
      ),
      'counter': counter,
      'packet_type': packetType,
      'rec_ts': recTs,
      'captured_at': capturedAt,
      'reason': reason,
      'hex': bytes == null ? hex : null,
      'frame': bytes,
    };
  }

  /// Move the renamed-aside legacy archive into [rawArchiveTable], 500 rows a
  /// transaction: each page is inserted and deleted from the legacy table in
  /// the same commit, so a kill between pages loses nothing and repeats
  /// nothing. Once it is empty the legacy table is dropped and the view
  /// rebuilt over the new table alone. Returns rows moved; stops after the
  /// first page past [budget], or when [shouldStop] says a band offload has
  /// started (its commits would queue behind these pages), and resumes on
  /// the next call.
  static Future<int> migrateLegacyRawArchive({
    Duration? budget,
    bool Function()? shouldStop,
  }) async {
    final db = await instance;
    if (await _objectType(db, _rawArchiveLegacy) != 'table') return 0;
    final clock = Stopwatch()..start();
    var moved = 0;
    while (true) {
      final page = await db.rawQuery(
        'SELECT rowid AS _r, device_id, hex, counter, packet_type, rec_ts, '
        'captured_at, reason FROM $_rawArchiveLegacy ORDER BY rowid LIMIT 500',
      );
      if (page.isEmpty) {
        await db.transaction((txn) async {
          if ((await txn.rawQuery(
                  'SELECT 1 FROM $_rawArchiveLegacy LIMIT 1'))
              .isNotEmpty) {
            return; // a row landed since; the next call moves it
          }
          await txn.execute('DROP TRIGGER IF EXISTS raw_archive_insert');
          await txn.execute('DROP TRIGGER IF EXISTS raw_archive_delete');
          await txn.execute('DROP VIEW IF EXISTS $rawArchiveView');
          await txn.execute('DROP TABLE $_rawArchiveLegacy');
          // Rebuilt in the same transaction: between a commit and a rebuild
          // outside it there is no raw_archive at all, and a reader on
          // another isolate fails with "no such table".
          await _ensureRawArchiveView(txn);
        });
        return moved;
      }
      final hi = (page.last['_r'] as num).toInt();
      await db.transaction((txn) async {
        final batch = txn.batch();
        for (final r in page) {
          batch.insert(
            rawArchiveTable,
            rawArchiveRow(
              deviceId: r['device_id'] as String? ?? kPrimaryDeviceId,
              hex: r['hex'] as String,
              counter: (r['counter'] as num?)?.toInt(),
              packetType: (r['packet_type'] as num?)?.toInt() ?? 0,
              recTs: (r['rec_ts'] as num?)?.toInt(),
              capturedAt: (r['captured_at'] as num?)?.toInt() ?? 0,
              reason: r['reason'] as String? ?? 'unknown',
            ),
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
        batch.rawDelete(
          'DELETE FROM $_rawArchiveLegacy WHERE rowid <= ?',
          [hi],
        );
        await batch.commit(noResult: true);
      });
      moved += page.length;
      if (budget != null && clock.elapsed > budget) return moved;
      if (shouldStop?.call() ?? false) return moved;
    }
  }

  /// One compressed, verified bucket of pruned decoded substrate per
  /// (device_id, utc_day) — see substrate_archive.dart. `utc_day` is
  /// `rec_ts ~/ 86400`, an absolute storage partition and NEVER a day label.
  ///
  /// A rowid table on purpose (not WITHOUT ROWID): [_mergeFromDbFile] pages
  /// every restored table by rowid.
  static Future<void> _createSubstrateArchive(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS substrate_archive (
        device_id     TEXT    NOT NULL DEFAULT '',
        utc_day       INTEGER NOT NULL,
        codec         INTEGER NOT NULL,
        from_ts       INTEGER NOT NULL,
        to_ts         INTEGER NOT NULL,
        onehz_rows    INTEGER NOT NULL,
        rr_rows       INTEGER NOT NULL,
        raw_bytes     INTEGER NOT NULL,
        fingerprint   INTEGER NOT NULL,
        tz_offset_min INTEGER,
        blob          BLOB    NOT NULL,
        created_at    INTEGER NOT NULL,
        updated_at    INTEGER NOT NULL,
        PRIMARY KEY (device_id, utc_day)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_substrate_archive_day '
      'ON substrate_archive(utc_day)',
    );
  }

  /// [deviceId] is required, not defaulted — a default here is exactly how a
  /// second device's events would silently keep landing on the primary's key.
  /// Every caller names the device explicitly; see the M3 spec's call-site
  /// table for why each one is correct in M3 (a marked `kPrimaryDeviceId`
  /// today, a real per-session id from M2 onward).
  static Future<void> insertEvent(
    int eventId,
    int ts,
    String hex, {
    required String deviceId,
    // Required, not defaulted: a default of gen4 is exactly how every gen5
    // BATTERY_PACK_INFO / condition-report / haptics event was stored as a
    // bare `EVENT_<id>` with an empty payload.
    required proto.BandProfile profile,
  }) async {
    final capturedAt = DateTime.now().millisecondsSinceEpoch;
    // Parse BEFORE acquiring the handle so both inserts run back-to-back on one
    // validated `db` with no intervening await — minimizing the closed-DB race
    // window. Best-effort: a background teardown that closes the DB mid-write
    // must not crash the app (the band re-sends events).
    final parsed = () {
      try {
        return proto.parseEvent(proto.hexToBytes(hex), profile: profile);
      } catch (_) {
        return null;
      }
    }();
    final battery = parsed == null ? null : batteryRowFromEvent(parsed);
    await _guardedWrite((db) async {
      await db.insert('events', {
        'device_id': deviceId,
        'hex': hex,
        'event_id': eventId,
        'ts': ts,
        'captured_at': capturedAt,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await db.insert('band_events', {
        'device_id': deviceId,
        'hex': hex,
        'event_id': eventId,
        'name': parsed?.name ?? proto.EventId.name(eventId),
        'ts': parsed?.tsEpoch ?? ts,
        'payload_json': jsonEncode(
          parsed?.decoded ?? const <String, dynamic>{},
        ),
        'captured_at': capturedAt,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      // A gen5 row stored before the profile reached this method sits as a
      // bare `EVENT_<id>` with `{}`. When the band re-sends that frame the
      // ignored insert above leaves it so; rewrite such an undecoded row, never
      // a decoded one. INSERT OR IGNORE + UPDATE, as in [upsertDevice].
      if (profile.isGen5 && parsed != null && parsed.name != 'EVENT_$eventId') {
        await db.update(
          'band_events',
          {'name': parsed.name, 'payload_json': jsonEncode(parsed.decoded)},
          where: 'device_id = ? AND hex = ? AND name = ?',
          whereArgs: [deviceId, hex, 'EVENT_$eventId'],
        );
      }
      if (battery != null) {
        await db.insert(
          'band_battery',
          {'device_id': deviceId, ...battery},
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
    }, bestEffort: true);
  }

  /// The `band_battery` row an incoming band event carries, or null when it
  /// carries none.
  ///
  /// WHY THIS EXISTS. `band_battery.millivolts` has had a column, a reader
  /// ([batteryHealth]) and a rendered widget since it was added, and NO WRITER:
  /// the only insert was AppState's `DeviceState` tick, which has no voltage.
  /// It was 0-filled on all four real exports (0 of 433 / 413 / 626 / 171 rows),
  /// so the device screen's charge-history line has been blank on every install
  /// there has ever been. The number was on the wire the whole time — the band
  /// sends BATTERY_LEVEL every few minutes and the protocol already decodes
  /// `battery_mv` out of it; nothing carried it the last four inches into the
  /// series table. This is that write, on the funnel every event already goes
  /// through (live AND headless — see AppState._onLiveEvent and
  /// background_sync).
  ///
  /// Two events land here, under two SOURCES rather than one merged row: they
  /// arrive 1:1 at the same strap second, and `band_battery` is keyed
  /// `(ts, source)`, so one source would make each overwrite the other's
  /// columns. Split, each row states only what its own event said.
  ///
  ///  * BATTERY_LEVEL — `battery_pct` / `millivolts` / `charging`, all three
  ///    already decoded by the protocol. Source `band_event`.
  ///  * EXTENDED_BATTERY_INFORMATION — [extendedChargeUnits]. Source
  ///    `band_event_ext`.
  ///
  /// ON THE `charging` FLAG. It rides on the BATTERY_LEVEL row (the event's own
  /// byte), NOT on a chargingOn/chargingOff transition, and the strap can
  /// replay these out of its flash backlog hours late — which is exactly why
  /// [batteryHealth] counts charge edges PER SOURCE and takes the max rather
  /// than walking one interleaved series.
  @visibleForTesting
  static Map<String, Object?>? batteryRowFromEvent(proto.EventInfo e) {
    final ts = e.tsEpoch;
    if (ts == null || ts <= 0) return null;
    if (e.eventId == proto.EventId.batteryLevel) {
      final pct = e.decoded['battery_pct'];
      final mv = e.decoded['battery_mv'];
      final charging = e.decoded['charging'];
      if (pct == null && mv == null) return null;
      return {
        'ts': ts,
        'battery_pct': pct is num ? pct.toDouble() : null,
        'charging': charging is bool ? (charging ? 1 : 0) : null,
        'wrist_on': null,
        'millivolts': mv is num ? mv.toInt() : null,
        'charge_units': null,
        'source': 'band_event',
      };
    }
    if (e.eventId == kExtendedBatteryInfoEventId) {
      final units = extendedChargeUnits(e.body);
      if (units == null) return null;
      return {
        'ts': e.tsEpoch,
        'battery_pct': null,
        'charging': null,
        'wrist_on': null,
        'millivolts': null,
        'charge_units': units,
        'source': 'band_event_ext',
      };
    }
    return null;
  }

  /// EXTENDED_BATTERY_INFORMATION. Named here rather than taken from
  /// `proto.EventId` because the sealed protocol has no constant for it.
  static const int kExtendedBatteryInfoEventId = 63;

  /// The strap's own charge counter out of an EXTENDED_BATTERY_INFORMATION
  /// body, or null when the body is not one this reads.
  ///
  /// WHAT THE EVIDENCE IS. The event arrives paired 1:1 with BATTERY_LEVEL and
  /// its body was dropped whole (`payload_json = '{}'` on 3,372 stored rows
  /// across the four real exports). Decoding the stored bodies and joining each
  /// to the BATTERY_LEVEL it arrived beside:
  ///
  ///   rev 3 (gen5/MG, 12-byte body), u16 LE @ [9]:
  ///     r = +1.0000 against `battery_pct` over 263 pairs (whoop-mg) and 85
  ///     (whoop-5); range 977-1915 against 50.9-99.7 %, i.e. 977/1915 = 0.5100
  ///     against 0.5106 — the same quantity at ~19x the resolution of the
  ///     deci-percent.
  ///   rev 1 (gen4, 28-byte body), u16 LE @ [11]:
  ///     r = +0.9992 against `battery_pct` over 273 pairs; range 790-1750.
  ///     (That body ALSO carries the millivolts at [5], r = +1.0000 against
  ///     BATTERY_LEVEL's own `battery_mv`. Not read here — it is the same
  ///     number from the same second, and one source for it is enough.)
  ///
  /// WHAT IS NOT CLAIMED. THE UNIT IS UNPINNED. It is linear in state of
  /// charge and that is the whole claim — it is not mAh, not coulombs, not a
  /// capacity, and it must never be rendered with a unit or compared against a
  /// cell spec. What a ratio of two of them supports (this reading over the
  /// full-charge reading) is a fraction, which needs no unit; anything else
  /// needs a unit nobody has established. The two signed words at [1] and [3]
  /// are negative while discharging and look like instantaneous and averaged
  /// current — deliberately NOT decoded, for the same reason: a current in
  /// unknown units is a number that invites "mA" and cannot support it.
  @visibleForTesting
  static int? extendedChargeUnits(Uint8List body) {
    if (body.isEmpty) return null;
    // Offset is per BODY REVISION, never per length: a future revision that
    // happens to be 12 or 28 bytes long would otherwise be read at an offset
    // that was only ever verified for this one.
    final at = switch (body[0]) {
      3 => 9, // gen5 / MG
      1 => 11, // gen4
      _ => null,
    };
    if (at == null || body.length < at + 2) return null;
    final units = body[at] | (body[at + 1] << 8);
    // 0 is the absent/uninitialised read, not a flat pack — a strap reporting a
    // real battery level in the same second has not measured zero charge.
    return units > 0 ? units : null;
  }

  /// [deviceId] is REQUIRED and not defaulted. `band_battery` is keyed
  /// `(device_id, ts, source)` with `ConflictAlgorithm.ignore`, so a writer
  /// that omitted it let SQLite apply the primary-device default: a secondary
  /// device's sample would be stored under the band and silently dropped on
  /// the collision. Naming the originating device is the caller's job.
  static Future<void> insertBandBatterySample({
    required int ts,
    required String deviceId,
    double? batteryPct,
    bool? charging,
    bool? wristOn,
    int? millivolts,
    required String source,
  }) async {
    // Best-effort background ingest — same closed-DB teardown race as
    // insertEvent; never crash over a battery row (it re-arrives on the poll).
    await _guardedWrite((db) async {
      await db.insert('band_battery', {
        'device_id': deviceId,
        'ts': ts,
        'battery_pct': batteryPct,
        'charging': charging == null ? null : (charging ? 1 : 0),
        'wrist_on': wristOn == null ? null : (wristOn ? 1 : 0),
        'millivolts': millivolts,
        'source': source,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }, bestEffort: true);
  }

  /// Recent battery samples (newest first), for the battery-health series.
  static Future<List<Map<String, dynamic>>> recentBandBatterySamples({
    int limit = 500,
  }) async {
    final db = await instance;
    return db.query('band_battery', orderBy: 'ts DESC', limit: limit);
  }

  /// A simple, honest battery-health readout derived from the stored series.
  ///   - `full_charge_mv`: the highest millivolts ever seen while charging (a
  ///     pack's full-charge voltage sags over its life);
  ///   - `charge_cycles`: how many times the band has been put on the charger
  ///     (a coarse proxy — a top-up is not a cycle);
  ///   - `latest_pct` / `latest_mv`: the most recent sample.
  /// All fields are nullable (absent input → null, never fabricated).
  ///
  /// BOTH LIFETIME FACTS COME OUT OF SQL, NOT A ROW WINDOW. They only mean
  /// anything across the life of the pack, and the row window they used to be
  /// computed over was a `LIMIT` on a table that now takes a row every few
  /// minutes rather than every few state changes — the same window that used to
  /// span a month would span days, quietly shrinking "the highest ever seen"
  /// into "the highest this week".
  ///
  /// `charge_cycles` counts CHARGING_ON events rather than rising edges in this
  /// series, which is both cheaper and truer: the events are one of the four ids
  /// `band_events` keeps forever, so the count is lifetime; and an edge walk
  /// over a SAMPLED series misses any charge that began and ended between two
  /// samples, while double-counting one that two sources disagree about at the
  /// boundary — a real hazard now that the strap's own (replayable, possibly
  /// hours-late) battery events land in the same table as the live device tick.
  static Future<Map<String, dynamic>> batteryHealth({
    int lookback = 2000,
  }) async {
    final db = await instance;
    final rows = await recentBandBatterySamples(limit: lookback);
    // Every primary band shares one device_id, so an earlier band's rows are
    // told apart by time only.
    final since = int.tryParse((await SharedPreferences.getInstance())
                .getStringList(kBandSincePref)
                ?.last ??
            '') ??
        0;
    final fullCharge = await db.rawQuery(
      'SELECT MAX(millivolts) AS mv FROM band_battery '
      'WHERE charging = 1 AND ts >= ?',
      [since],
    );
    final cycleRows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM band_events WHERE event_id = ? AND ts >= ?',
      [proto.EventId.chargingOn, since],
    );
    final fullChargeMv = (fullCharge.first['mv'] as num?)?.toInt();
    final cycles = (cycleRows.first['n'] as num?)?.toInt() ?? 0;
    // The most recent reading of each — NOT of the newest row. The sources
    // write different columns (the device tick has no voltage, the strap's
    // extended event has no percentage), so the newest row is routinely missing
    // one of the two and reading it alone reported "no voltage" on a series
    // that had one a few seconds earlier.
    T? newest<T>(String column, T? Function(Object?) read) {
      for (final r in rows) {
        final v = read(r[column]);
        if (v != null) return v;
      }
      return null;
    }

    return {
      'samples': rows.length,
      'full_charge_mv': fullChargeMv,
      'charge_cycles': cycles,
      'latest_pct': newest('battery_pct', (v) => (v as num?)?.toDouble()),
      'latest_mv': newest('millivolts', (v) => (v as num?)?.toInt()),
    };
  }

  /// Persist an undecodable historical record to the durable archive (kept,
  /// except the thinning in [thinRawArchiveBefore]). Used by the immediate
  /// fallback path; the drain path archives inside the same commit transaction
  /// as the batch (see [commitSyncBatch]).
  ///
  /// [deviceId] is written EXPLICITLY rather than left to the column default,
  /// which is the same rule [insertEvent] states: `raw_archive` is keyed
  /// `(device_id, hex)`, so a row that lands on the primary's key when it came
  /// off another device is a frame the primary can evict. It defaults because
  /// the only wiring today is `BleEngine`'s `ArchiveSink`, and that engine
  /// drives the primary band and nothing else; a secondary
  /// device's frames go through `BandHost` → [commitSyncBatch], which already
  /// names its device.
  static Future<void> archiveRawRecord(
    ArchiveRecord a, {
    String deviceId = kPrimaryDeviceId,
  }) async {
    final db = await instance;
    await db.insert(
      rawArchiveTable,
      rawArchiveRow(
        deviceId: deviceId,
        hex: a.hex,
        counter: a.counter,
        packetType: a.packetType,
        recTs: a.recTs,
        capturedAt: a.capturedAt,
        reason: a.reason,
      ),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  /// The `raw_archive.reason` values [redriveArchivedRecords] will retry.
  ///
  /// A reason names the RECORD VERSION a build could not decode, and only the
  /// per-second records map onto 1 Hz rows at all: gen5's v20/v21/v26 and
  /// gen4's v25 are deep buffers this build IDENTIFIES correctly and
  /// deliberately does not store as seconds (see `_ingestHistoricalFrame`), so
  /// retrying them re-reads half a gigabyte of hex to re-learn the same answer.
  /// MEASURED on the real MG export: `undecodable_rec_v20` alone is 115,672
  /// rows and 492 MB. A future format that becomes re-drivable gets a line
  /// here, by name.
  static const List<String> redrivableArchiveReasons = [
    // gen5's per-second summary. 1,035 of these sit in the MG export, archived
    // before this month's decoder fixes under a gravity window that was gen4's
    // — 0.5-1.8 g on a NORMALISED vector, applied to gen5's raw per-axis means.
    // All 1,035 decode today, gravity included.
    'undecodable_rec_v18',
    // The same records under a reason string an older build wrote and nothing
    // writes any more. Both labels are stale, which is the whole point.
    'partial_decode_v18_no_gravity',
    // gen4's R24, for symmetry — a record the R24 chain rejected once may
    // decode under a later firmware fallback. Zero rows carry it on any of the
    // three real exports; it costs nothing to include and is the case this
    // would otherwise have to be rewritten for.
    'undecodable_rec_v24',
    // gen4 1 Hz records from older firmware, archived by builds that predate
    // the v12 decode path. The current decoder reads them (the 88-byte form
    // through the short-frame fallback). Can be large, so the launch-path
    // ladder rung skips it; [redriveArchiveOnce] replays it from a derive.
    'undecodable_rec_v12',
  ];

  /// What the oldV<44 ladder rung replays inside `onUpgrade`: the small,
  /// bounded reasons only. v12 can be a million rows on one install, which
  /// does not belong on the launch path.
  static const List<String> _ladderRedriveReasons = [
    'undecodable_rec_v18',
    'partial_decode_v18_no_gravity',
    'undecodable_rec_v24',
  ];

  /// `compute_freshness` key: [startSec, endSec) windows of days the user
  /// deleted, which an archive re-drive must not refill.
  static const String kRedriveExcludedKey = 'redrive_excluded_windows';

  /// `[[start, end], ...]` JSON as windows; null when unreadable.
  static List<(int, int)>? _parseWindows(Object? json) {
    try {
      return [
        for (final w in jsonDecode(json as String) as List)
          (((w as List)[0] as num).toInt(), (w[1] as num).toInt()),
      ];
    } catch (_) {
      return null;
    }
  }

  /// [windows] sorted, with overlapping or touching ones merged.
  static List<(int, int)> _mergeWindows(List<(int, int)> windows) {
    final sorted = [...windows]..sort((a, b) => a.$1.compareTo(b.$1));
    final out = <(int, int)>[];
    for (final w in sorted) {
      if (out.isNotEmpty && w.$1 <= out.last.$2) {
        if (w.$2 > out.last.$2) out[out.length - 1] = (out.last.$1, w.$2);
      } else {
        out.add(w);
      }
    }
    return out;
  }

  /// `compute_freshness` key for [redriveArchiveOnce].
  static const String kArchiveRedriveKey = 'archive_redrive_v12_v1';

  /// Marks a [_redrive] resume position that is a [rawArchiveTable] rowid.
  static const String _redriveRowidCursor = '\u0000rowid';

  /// One-shot replay of every [redrivableArchiveReasons] row, off the launch
  /// path (called from a heavy derive). Marked done only after it finishes,
  /// so an interrupted pass repeats; the replay skips seconds already decoded,
  /// so a repeat is safe.
  ///
  /// Bounded per call by [budget]: a million archived frames take minutes on a
  /// phone, and a derive holds its latch while this runs. An unfinished pass
  /// stores where it stopped and the next call resumes there.
  static Future<int> redriveArchiveOnce({
    Duration budget = const Duration(seconds: 20),
  }) async {
    final restores = dayRestores;
    Map<String, dynamic> state = {};
    if ((await computeFreshness(kArchiveRedriveKey))?['payload_json']
        case final String j) {
      final v = jsonDecode(j);
      if (v is Map) state = v.cast<String, dynamic>();
    }
    if (state['done'] == true) return 0;
    // Wait for the legacy archive to finish moving: the replay reads the new
    // store only, and marking it done over a half-moved archive would skip
    // the rest for good.
    if (await _objectType(await instance, _rawArchiveLegacy) == 'table') {
      return 0;
    }
    final row = await computeFreshness(kRedriveExcludedKey);
    final excluded =
        row == null ? const <(int, int)>[] : _parseWindows(row['payload_json']);
    // Deleted days we can no longer read back: replaying could refill one,
    // so the replay waits rather than guess.
    if (excluded == null) return 0;
    // On record before the first page commits, so a pass killed partway
    // already reads as unfinished ([archiveRedriveUnfinished]).
    if (state.isEmpty) {
      await putComputeFreshness(
          kArchiveRedriveKey, jsonEncode({'recovered': 0}));
    }
    final r = await _redrive(
      await instance,
      reasons: redrivableArchiveReasons,
      honourDeletions: true,
      startHex: state['after_hex'] as String? ?? '',
      startDevice: state['after_device'] as String? ?? '',
      budget: budget,
    );
    final total = ((state['recovered'] as num?)?.toInt() ?? 0) + r.recovered;
    await putComputeFreshness(
      kArchiveRedriveKey,
      jsonEncode({
        'recovered': total,
        if (r.resume == null) 'done': true,
        if (r.resume case (final h, final d)) ...{
          'after_hex': h,
          'after_device': d,
        },
      }),
      // Frames restored meanwhile re-armed the replay: leave that standing.
      ifRestores: restores,
    );
    return r.recovered;
  }

  /// Whether [redriveArchiveOnce] has started and not reached the end: any
  /// old day may be half filled, so none may be locked, or pruned, yet.
  ///
  /// ponytail: a replay that has not moved for 30 days counts as over, or one
  /// that fails every time would keep the raw prune off for good.
  static Future<bool> archiveRedriveUnfinished() async {
    final row = await computeFreshness(kArchiveRedriveKey);
    if (row == null) return false;
    final at = (row['updated_at'] as num?)?.toInt() ?? 0;
    if (DateTime.now().millisecondsSinceEpoch - at >
        const Duration(days: 30).inMilliseconds) {
      return false;
    }
    final v = jsonDecode(row['payload_json'] as String);
    return v is! Map || v['done'] != true;
  }

  /// Drop an unfinished [redriveArchiveOnce]'s resume point before a VACUUM.
  /// That position is a [rawArchiveTable] rowid, and the table has no
  /// INTEGER PRIMARY KEY, so VACUUM is free to renumber it: resuming there
  /// could skip frames. The replay skips seconds already decoded, so starting
  /// over from the top only costs time.
  static Future<void> _resetRedriveResume() async {
    final row = await computeFreshness(kArchiveRedriveKey);
    if (row?['payload_json'] case final String j) {
      final v = jsonDecode(j);
      if (v is! Map || v['done'] == true || v['after_hex'] == null) return;
      await putComputeFreshness(
        kArchiveRedriveKey,
        jsonEncode({'recovered': v['recovered'] ?? 0}),
      );
    }
  }

  /// GATES 4b — replay the archive through the CURRENT decoders, into
  /// `decoded_onehz` / `decoded_rr`. Returns the seconds recovered.
  ///
  /// `raw_archive` holds frames a BUILD could not turn into a [Sample]. That is
  /// a statement about the build, not about the bytes — and nothing ever went
  /// back to re-read them, so the archive silently became a graveyard rather
  /// than the recovery store it was created to be. On the real MG export that
  /// is 1,035 seconds of gen5 history the app already owns, carrying HR, R-R,
  /// steps, sleep state and a skin temperature populated on 1,035 of 1,035.
  ///
  /// Run ONCE, from the migration ladder: off the ACK-critical sync path, and
  /// never on the launch path of a DB that has already had it.
  ///
  /// THREE THINGS IT DOES NOT DO:
  ///
  ///  * It does not touch a second `decoded_onehz` already holds.
  ///    [_queueDecodedOneHz] writes REPLACE (newest-wins, for a re-offload of a
  ///    live second) and a replay is the opposite case: a frame that FAILED to
  ///    decode must never evict one that succeeded. Collisions are skipped.
  ///  * It does not stamp `device_family`. A replay has no live link to ask,
  ///    and the record version does not answer it either — v18 exists on BOTH
  ///    generations (gen4 lists v7/v9/v18 as unconfirmed field maps). NULL is
  ///    the documented value for exactly this case, and the metrics that need
  ///    the family will correctly refuse rather than assume gen4.
  ///  * It does not delete, thin or relabel the archived row. The bytes stay
  ///    exactly where they are, under the reason they were captured with.
  static Future<int> redriveArchivedRecords(
    Database db, {
    List<String> reasons = redrivableArchiveReasons,
  }) async =>
      (await _redrive(db, reasons: reasons)).recovered;

  /// [redriveArchivedRecords] from a resume point, stopping after the first
  /// page that ends past [budget]. `resume` is null once the archive is done.
  static Future<({int recovered, (String, String)? resume})> _redrive(
    Database db, {
    required List<String> reasons,
    String startHex = '',
    String startDevice = '',
    Duration? budget,
    bool honourDeletions = false,
  }) async {
    final clock = Stopwatch()..start();
    // Both are cheap and both are required: a DB whose ladder has not created
    // the archive yet (or is mid-ladder) must no-op rather than throw — a throw
    // in here rolls the WHOLE upgrade back and quarantines the database.
    // The archive is the `raw_archive` table on the ladder's older layouts,
    // and [rawArchiveView] over [rawArchiveTable] once converted.
    final framesLayout = await _objectType(db, rawArchiveView) == 'view';
    for (final t in [framesLayout ? rawArchiveView : 'raw_archive',
        'decoded_onehz']) {
      final present = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type IN ('table', 'view') "
        'AND name=?',
        [t],
      );
      if (present.isEmpty) return (recovered: 0, resume: null);
    }
    // The converted store pages on its own rowid (the hex is computed, so
    // paging on it would sort the archive every page). Its cursor travels in
    // the same (String, String) slot, marked by [_redriveRowidCursor]; a
    // position from the old hex-ordered pass restarts at the top, which the
    // replay's skip-what-is-decoded rule makes safe.
    var afterRowid = framesLayout && startDevice == _redriveRowidCursor
        ? int.tryParse(startHex) ?? 0
        : 0;
    // SELF-DETECTING, because this runs from BOTH sides of the v47 rung: from
    // the oldV<44 ladder step, where `decoded_onehz` is still keyed by rec_ts
    // alone and naming `device_id` would throw inside onUpgrade (quarantining
    // the database), and from the app/tests on a re-keyed table. One PRAGMA.
    final preDeviceKey =
        !(await _columnsOf(db, 'decoded_onehz')).contains('device_id');

    // Same self-detection as `preDeviceKey` above, for `raw_archive`'s own
    // rekey (v51): this function runs from the oldV<44 rung too, i.e. BEFORE
    // the v51 rekey, so at that point `raw_archive` is still hex-keyed and the
    // row-value comparison below must fall back to comparing `hex` alone.
    final preArchiveDeviceKey = !framesLayout &&
        !(await _columnsOf(db, 'raw_archive')).contains('device_id');

    final marks = List.filled(reasons.length, '?').join(',');
    // Paged on the primary key, (device_id, hex) post-v51 and hex before it —
    // a stable, total order that needs no extra index and no offset scan.
    // Post-v51, `hex` alone is no longer unique
    // (two devices can share a byte-identical undecodable frame), so a plain
    // `hex > ?` cursor would silently skip the second device's row.
    var afterHex = framesLayout ? '$afterRowid' : startHex;
    var afterDevice = framesLayout ? _redriveRowidCursor : startDevice;
    var recovered = 0;
    while (true) {
      final rows = framesLayout
          ? await db.rawQuery(
              'SELECT rowid AS _r, device_id, $_rawArchiveHexSql AS hex, '
              'counter, packet_type, rec_ts, captured_at '
              'FROM $rawArchiveTable WHERE reason IN ($marks) AND rowid > ? '
              'ORDER BY rowid ASC LIMIT 500',
              [...reasons, afterRowid],
            )
          : preArchiveDeviceKey
          ? await db.rawQuery(
              'SELECT hex, counter, packet_type, rec_ts, captured_at '
              'FROM raw_archive WHERE reason IN ($marks) AND hex > ? '
              'ORDER BY hex ASC LIMIT 500',
              [...reasons, afterHex],
            )
          : await db.rawQuery(
              'SELECT device_id, hex, counter, packet_type, rec_ts, captured_at '
              // Primary-key order (device_id, hex), so each page continues
              // down the key's own index instead of re-sorting the archive.
              'FROM raw_archive WHERE reason IN ($marks) AND (device_id, hex) > (?, ?) '
              'ORDER BY device_id ASC, hex ASC LIMIT 500',
              [...reasons, afterDevice, afterHex],
            );
      if (rows.isEmpty) return (recovered: recovered, resume: null);
      final pageHex = afterHex, pageDevice = afterDevice;
      if (framesLayout) {
        afterRowid = (rows.last['_r'] as num).toInt();
        afterHex = '$afterRowid';
      } else {
        afterHex = rows.last['hex'] as String;
        afterDevice =
            preArchiveDeviceKey ? '' : rows.last['device_id'] as String;
      }

      // Decode first, keyed by (device, second) each record claims. Two
      // archived frames for the SAME device and second collapse here rather
      // than fighting over the primary key inside the batch — but two
      // DIFFERENT devices sharing a second (or a byte-identical frame, the
      // exact case the v51 rekey exists to preserve) must not collapse into
      // one another.
      final byDeviceRecTs = <(String, int), List<(RawRecord, Sample)>>{};
      for (final r in rows) {
        final deviceId =
            preArchiveDeviceKey ? kPrimaryDeviceId : r['device_id'] as String;
        final raw = RawRecord(
          counter: (r['counter'] as num?)?.toInt() ?? 0,
          packetType: (r['packet_type'] as num?)?.toInt() ?? 0,
          hex: r['hex'] as String,
          capturedAt: (r['captured_at'] as num?)?.toInt() ?? 0,
          recTs: (r['rec_ts'] as num?)?.toInt(),
        );
        final s = _decodeOneHzSample(raw);
        // Still undecodable under today's decoders. Left in the archive,
        // untouched, for the build that can read it.
        if (s == null) continue;
        final recTs = _recTsFrom(raw, s);
        // `rec_ts` is NULL on every archived row on all three real exports (we
        // archive a frame precisely because we never learned its time), so this
        // is the decoded timestamp — and a record with no plausible time has
        // nowhere to land in a table keyed by one.
        if (recTs <= 0) continue;
        (byDeviceRecTs[(deviceId, recTs)] ??= []).add((raw, s));
      }
      // Oldest record first inside a second, so the newest is the one whose
      // 1 Hz row stays and every record's beats are merged in.
      for (final l in byDeviceRecTs.values) {
        l.sort((a, b) {
          final c = (a.$2.tsSubsec ?? 0).compareTo(b.$2.tsSubsec ?? 0);
          return c != 0 ? c : a.$1.counter.compareTo(b.$1.counter);
        });
      }
      if (byDeviceRecTs.isEmpty) {
        if (budget != null && clock.elapsed > budget) {
          return (recovered: recovered, resume: (afterHex, afterDevice));
        }
        continue;
      }

      // "Already decoded" must be checked PER DEVICE once decoded_onehz
      // carries device_id — otherwise device B's second looks "taken" because
      // device A already has a row at that same rec_ts.
      final taken = <(String, int)>{};
      if (preDeviceKey) {
        final keys = [for (final k in byDeviceRecTs.keys) k.$2];
        for (var i = 0; i < keys.length; i += 400) {
          final end = i + 400 < keys.length ? i + 400 : keys.length;
          final slice = keys.sublist(i, end);
          for (final e in await db.rawQuery(
            'SELECT rec_ts FROM decoded_onehz WHERE rec_ts IN '
            '(${List.filled(slice.length, '?').join(',')})',
            slice,
          )) {
            taken.add((kPrimaryDeviceId, (e['rec_ts'] as num).toInt()));
          }
        }
      } else {
        final byDevice = <String, List<int>>{};
        for (final k in byDeviceRecTs.keys) {
          (byDevice[k.$1] ??= []).add(k.$2);
        }
        for (final entry in byDevice.entries) {
          final keys = entry.value;
          for (var i = 0; i < keys.length; i += 400) {
            final end = i + 400 < keys.length ? i + 400 : keys.length;
            final slice = keys.sublist(i, end);
            for (final e in await db.rawQuery(
              'SELECT rec_ts FROM decoded_onehz WHERE +device_id = ? AND '
              'rec_ts IN (${List.filled(slice.length, '?').join(',')})',
              [entry.key, ...slice],
            )) {
              taken.add((entry.key, (e['rec_ts'] as num).toInt()));
            }
          }
        }
      }

      // Deleted days are read in the SAME transaction as the write, so a
      // deletion that commits while this page decodes cannot be refilled. An
      // unreadable list stops the replay at this page. (The ladder path runs
      // inside onUpgrade's own transaction and has nothing deleted to honour.)
      var unreadable = false;
      Future<void> write(DatabaseExecutor ex) async {
        var excluded = const <(int, int)>[];
        if (honourDeletions) {
          final row = await ex.query('compute_freshness',
              where: 'key = ?', whereArgs: [kRedriveExcludedKey], limit: 1);
          if (row.isNotEmpty) {
            final w = _parseWindows(row.first['payload_json']);
            if (w == null) {
              unreadable = true;
              return;
            }
            excluded = w;
          }
        }
        final batch = ex.batch();
        var queued = 0;
        for (final e in byDeviceRecTs.entries) {
          final t = e.key.$2;
          if (excluded.any((w) => t >= w.$1 && t < w.$2)) continue;
          for (final (raw, sample) in e.value) {
            if (taken.contains(e.key)) {
              // The second already has its 1 Hz row, which a replay never
              // evicts. A record that sits beside it keeps its own beats
              // though: they are merged by beat time, so this adds nothing
              // the second does not already hold and drops nothing it does.
              if (!preDeviceKey &&
                  sample.rrIntervalsMs.isNotEmpty &&
                  _queueRrBeats(batch, t, sample,
                      deviceId: e.key.$1, mergeOnly: true) >
                      1) {
                queued++;
              }
              continue;
            }
            // `sample` is handed back as `preferred` so the hex is decoded
            // once, not twice; `_queueDecodedOneHz` returns it straight back
            // out. `deviceFamily` is deliberately omitted, see the doc comment.
            if (_queueDecodedOneHz(
                  batch,
                  raw,
                  sample,
                  deviceId: e.key.$1,
                  preDeviceKey: preDeviceKey,
                ) >
                0) {
              queued++;
            }
          }
        }
        if (queued > 0) await batch.commit(noResult: true);
        recovered += queued;
      }

      if (honourDeletions) {
        await db.transaction(write);
      } else {
        await write(db);
      }
      if (unreadable) {
        return (recovered: recovered, resume: (pageHex, pageDevice));
      }
      if (budget != null && clock.elapsed > budget) {
        return (recovered: recovered, resume: (afterHex, afterDevice));
      }
    }
  }

  /// One in this many `undecodable_rec_v20` frames is kept behind the retention
  /// edge. A STATED RATE, not a byte budget, so what survives is auditable: a
  /// future decode gets 1 record a minute of whatever the band was banking,
  /// which is a sample, not a recording.
  ///
  /// Sampled on `counter`, which resets to ~0 on a band reboot — that makes the
  /// sample slightly uneven across reboots and does not matter at all; what it
  /// buys is a rule you can re-run and get the same rows back.
  static const int rawArchiveKeepEvery = 60;

  /// The one `reason` this thinning applies to, and the reason it exists.
  ///
  /// MEASURED on the real MG export: `undecodable_rec_v20` is 115,672 rows of
  /// 4,256-char hex = 492 MB of the 538 MB `raw_archive` holds, banked in 11
  /// days. That is ~45 MB/day, ~16 GB/year, and `auto_backup.dart` gzips the
  /// whole database on a schedule. Nothing else in the table is close: v26 is
  /// 25,804 rows for 3.9 MB and gen4's v25 is 28,395 rows for 4.3 MB — both
  /// 152-char frames, and v25 is a channel we have since identified, so
  /// thinning either would cost real evidence and save nothing. One `reason`,
  /// one WHERE clause. A future format that turns out to be this big gets its
  /// own line here, by name — the diagnostics already break the table down by
  /// reason, so it shows up before it hurts.
  static const String _thinnedArchiveReason = 'undecodable_rec_v20';

  /// Thin the undecodable archive: drop all but 1-in-[rawArchiveKeepEvery]
  /// `undecodable_rec_v20` frames captured before [beforeMs]. Returns the rows
  /// deleted.
  ///
  /// Gated on `captured_at` and NOT `rec_ts`: `rec_ts` is NULL for every row in
  /// this table on all three real exports (142,511 of 142,511), which is not an
  /// accident — we archive a frame precisely BECAUSE we could not decode it, so
  /// we never learned its record time. When we received it is the only time we
  /// have.
  ///
  /// Called only from [pruneDecodedBeforeRecTs], so full-rate frames live
  /// exactly as long as the 1 Hz substrate they arrived with, and the sample
  /// lives forever.
  static Future<int> thinRawArchiveBefore(int beforeMs) async {
    final db = await instance;
    return db.transaction((txn) => _thinRawArchiveVia(txn, beforeMs));
  }

  /// `rec_ts` in an index beside reason and device. The Ultrahuman reader asks
  /// for one device's records over one day, several times per derived day, and
  /// `idx_raw_archive_reason` alone made each of those walk the ring's whole
  /// never-pruned archive and sort it. Built from storage housekeeping, not on
  /// open: building it reads every archived row (an MG's archive runs to
  /// hundreds of MB), which the launch watchdog must not pay for. A no-op once
  /// it exists.
  static Future<void> ensureRawArchiveTimeIndex() async {
    final db = await instance;
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_raw_archive_reason_ts '
      'ON $rawArchiveTable(reason, device_id, rec_ts)',
    );
  }

  static Future<int> _thinRawArchiveVia(
    DatabaseExecutor txn,
    int beforeMs,
  ) async {
    var deleted = 0;
    // The store and, until [migrateLegacyRawArchive] has emptied it, the
    // renamed-aside legacy table: the same rule over both.
    for (final t in [
      rawArchiveTable,
      if (await _objectType(txn, _rawArchiveLegacy) == 'table')
        _rawArchiveLegacy,
    ]) {
      deleted += await txn.delete(
        t,
        // `counter` is NOT NULL in practice but the column is nullable, and
        // `NULL % 60` is NULL — so a counter-less row would never match and
        // would be kept. Keeping an unsampleable frame is the safe direction.
        where: 'reason = ? AND captured_at < ? AND counter % ? != 0',
        whereArgs: [_thinnedArchiveReason, beforeMs, rawArchiveKeepEvery],
      );
    }
    return deleted;
  }

  /// How many undecodable records we've archived, and by reason — for the sync
  /// diagnostics ("clean sync" honesty: N records set aside, not lost).
  static Future<Map<String, dynamic>> rawArchiveStats() async {
    final db = await instance;
    final count =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM $rawArchiveView'),
        ) ??
        0;
    final byReason = await db.rawQuery(
      'SELECT reason, COUNT(*) AS n FROM $rawArchiveView '
      'GROUP BY reason ORDER BY n DESC, reason ASC',
    );
    return {
      'count': count,
      'by_reason': {
        for (final row in byReason)
          (row['reason']?.toString() ?? 'unknown'):
              (row['n'] as num?)?.toInt() ?? 0,
      },
    };
  }

  static Future<Map<String, dynamic>?> latestBandBatterySample() async {
    final db = await instance;
    final rows = await db.query('band_battery', orderBy: 'ts DESC', limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  static Future<Map<String, dynamic>> bandSignalsStats() async {
    final db = await instance;
    final eventCount =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM band_events'),
        ) ??
        0;
    final batteryCount =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM band_battery'),
        ) ??
        0;
    final eventSpan = (await db.rawQuery(
      'SELECT MIN(ts) AS lo, MAX(ts) AS hi FROM band_events',
    )).first;
    final batterySpan = (await db.rawQuery(
      'SELECT MIN(ts) AS lo, MAX(ts) AS hi FROM band_battery',
    )).first;
    final eventKinds = await db.rawQuery(
      'SELECT name, COUNT(*) AS n FROM band_events GROUP BY name ORDER BY n DESC, name ASC',
    );
    return {
      'event_count': eventCount,
      'battery_count': batteryCount,
      'event_min_ts': (eventSpan['lo'] as num?)?.toInt(),
      'event_max_ts': (eventSpan['hi'] as num?)?.toInt(),
      'battery_min_ts': (batterySpan['lo'] as num?)?.toInt(),
      'battery_max_ts': (batterySpan['hi'] as num?)?.toInt(),
      'event_kinds': {
        for (final row in eventKinds)
          (row['name']?.toString() ?? 'unknown'):
              (row['n'] as num?)?.toInt() ?? 0,
      },
    };
  }

  /// The OLDEST [limit] queued events — an upload-queue drain head, and ONLY
  /// that. Never use it to answer "what happened on day X": once `events` holds
  /// more than [limit] rows the page can't reach recent days at all (the same
  /// oldest-N-vs-trailing-N shape as the `metricSeries(limit:)` outage). Use
  /// [eventsInRange] for a day/window query.
  static Future<List<Map<String, dynamic>>> unuploadedEvents({
    int limit = 500,
  }) async {
    final db = await instance;
    return db.query('events', orderBy: 'ts ASC', limit: limit);
  }

  /// Events whose `ts` (epoch SECONDS) is in the half-open window
  /// `[fromTs, toTs)`, oldest first. Bounded BY THE WINDOW, not by an unrelated
  /// global page, so a day's markers can never be crowded out by older rows.
  /// [limit] is a defensive cap on a pathological window only.
  static Future<List<Map<String, dynamic>>> eventsInRange(
    int fromTs,
    int toTs, {
    int limit = 5000,
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? await instance;
    return db.query(
      'events',
      where: 'ts >= ? AND ts < ?',
      whereArgs: [fromTs, toTs],
      orderBy: 'ts ASC',
      limit: limit,
    );
  }

  /// Whether an ALARM_SET (event 56) row landed at or after [sinceMs]
  /// (`captured_at`, device receive time — the band's own `ts` can be
  /// RTC-skewed). The headless alarm-arm path (background_sync.dart) polls
  /// this for a short grace window to confirm a SET actually latched before
  /// the background connection closes, since there's no live AppState there
  /// to catch a late event 56 the way the foreground confirmation machine
  /// does.
  static Future<bool> alarmSetConfirmedSince(int sinceMs) async {
    final db = await instance;
    final rows = await db.query(
      'events',
      where: 'event_id = ? AND captured_at >= ?',
      whereArgs: [56, sinceMs],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Store a raw record (+ optional decoded sample). Idempotent on frame hex.
  /// Raw is written FIRST (raw-first invariant). Returns true if newly inserted.
  /// LIVE packets pass sample=null — the backend field-decodes them from raw.
  /// Resolve the rec_ts (epoch sec) to store: reuse the already-decoded value from
  /// [raw] (ble_engine sets it from the record it parsed) to avoid a double-decode,
  /// else decode the hex here, else fall back to captured_at/1000.
  static int _recTsFor(RawRecord raw) {
    if (raw.recTs != null && raw.recTs! > 0) return raw.recTs!;
    return decodeRecTs(raw.hex, fallbackSec: raw.capturedAt ~/ 1000);
  }

  static Future<bool> insertRecord(RawRecord raw, Sample? sample) async {
    final db = await instance;
    var inserted = false;
    await db.transaction((txn) async {
      final batch = txn.batch();
      _queueDecodedOneHz(batch, raw, sample);
      await batch.commit(noResult: true);
      inserted = true;
    });
    return inserted;
  }

  /// Insert many records in ONE transaction. During a historical drain this is
  /// far faster than a transaction-per-record (one fsync instead of thousands).
  /// `samples` is now purely an ingest carrier for decoded fields; rows are
  /// persisted into decoded_onehz/decoded_rr, not into the legacy `samples`
  /// table. Raw-first is preserved — callers flush this before ACKing a sync batch.
  static Future<void> insertRecordsBatch(
    List<RawRecord> raws,
    List<Sample?> samples,
  ) async {
    if (raws.isEmpty) return;
    final db = await instance;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (var i = 0; i < raws.length; i++) {
        final raw = raws[i];
        final sample = samples[i];
        _queueDecodedOneHz(batch, raw, sample);
      }
      await batch.commit(noResult: true);
    });
  }

  static Future<Map<String, dynamic>?> syncLedgerEntry([
    String chunkId = 'capture',
    DatabaseExecutor? txn,
  ]) async {
    final db = txn ?? await instance;
    final rows = await db.query(
      'sync_ledger',
      where: 'chunk_id = ?',
      whereArgs: [chunkId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// Merge a diagnostic/sync snapshot into the durable capture ledger row.
  /// `meta_json` is treated as a shallow object and patched, not replaced.
  static Future<void> upsertSyncLedgerEntry({
    String chunkId = 'capture',
    String kind = 'historical',
    required String status,
    int? ackedAt,
    String? lastError,
    Map<String, dynamic>? metaPatch,
    DatabaseExecutor? txn,
  }) async {
    final db = txn ?? await instance;
    final existing = await syncLedgerEntry(chunkId, txn);
    final now = DateTime.now().millisecondsSinceEpoch;
    final meta = <String, dynamic>{};
    if (existing != null) {
      final rawMeta = existing['meta_json'];
      if (rawMeta is String && rawMeta.isNotEmpty) {
        try {
          final decoded = jsonDecode(rawMeta);
          if (decoded is Map) {
            meta.addAll(decoded.cast<String, dynamic>());
          }
        } catch (_) {
          /* keep empty */
        }
      }
    }
    if (metaPatch != null) meta.addAll(metaPatch);
    await db.insert('sync_ledger', {
      'chunk_id': chunkId,
      'kind': kind,
      'status': status,
      'created_at': (existing?['created_at'] as num?)?.toInt() ?? now,
      'updated_at': now,
      'acked_at': ackedAt ?? (existing?['acked_at'] as num?)?.toInt(),
      'last_error': lastError,
      'meta_json': jsonEncode(meta),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Commit related diagnostic ledger rows together after the trim ACK.
  static Future<void> syncLedgerTransaction(
    Future<void> Function(Transaction txn) body,
  ) async {
    final db = await instance;
    await db.transaction(body);
  }

  static Future<List<Map<String, dynamic>>> syncLedger() async {
    final db = await instance;
    return db.query('sync_ledger', orderBy: 'created_at ASC');
  }

  static Future<void> quarantineSyncChunk({
    required String kind,
    required String payloadJson,
    required String reason,
  }) async {
    final db = await instance;
    await db.insert('sync_quarantine', {
      'kind': kind,
      'payload_json': payloadJson,
      'reason': reason,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// Previously write-only: `quarantineSyncChunk` had no reader anywhere,
  /// so a persistently-stuck batch was recorded but never actually
  /// retrievable for diagnosis. Append-only audit trail (like `raw_archive`)
  /// — never pruned here, resolution is implicit once the same token finally
  /// ACKs (see the `batch:$tokenHex` sync_ledger row transitioning to
  /// `acked`), not a deletion of the quarantine record.
  static Future<List<Map<String, dynamic>>> quarantinedSyncChunks() async {
    final db = await instance;
    return db.query('sync_quarantine', orderBy: 'created_at DESC');
  }

  /// Columns [Sample.fromDecodedRow] reads. Deliberately NOT `*`: the accel /
  /// spo2 / raw-skin-temp columns are bulk and nothing on these two paths uses
  /// them (the derive path has its own wider query).
  static const List<String> _decodedSampleColumns = [
    'counter',
    'rec_ts',
    'hr',
    'step_count',
    'step_cadence',
    'activity_class',
    'skin_temp_c',
    'on_wrist',
    'hr_valid',
    'hr_alt',
  ];

  /// [kPrimaryBandSourceSql], and the `samples` fallback below is why: that
  /// table has no `source` column at all, so it can only ever hold the band's
  /// rows. Returning gated decoded rows from one branch and ungated legacy rows
  /// from the other under one [Sample] type would make the provenance of the
  /// result depend on which branch fired. (No production caller today — only
  /// tests reach this; gated with its sibling rather than left as the one
  /// decoded read whose answer changes when a strap is paired.)
  static Future<List<Sample>> samplesInRange(int fromTs, int toTs) async {
    final db = await instance;
    final decodedRows = await db.query(
      'decoded_onehz',
      columns: _decodedSampleColumns,
      where: 'rec_ts >= ? AND rec_ts <= ? AND $kPrimaryBandSourceSql',
      whereArgs: [fromTs, toTs],
      orderBy: 'rec_ts ASC, counter ASC',
    );
    if (decodedRows.isNotEmpty) {
      return decodedRows.map(Sample.fromDecodedRow).toList();
    }
    final rows = await db.query(
      'samples',
      where: 'ts >= ? AND ts <= ?',
      whereArgs: [fromTs, toTs],
      orderBy: 'ts ASC',
    );
    return rows.map(Sample.fromDbMap).toList();
  }

  /// [kPrimaryBandSourceSql], for the [samplesInRange] reason above AND for its
  /// own: its one caller keeps this as `lastSynced`, whose `tsEpoch` is the
  /// fallback frontier behind the `rec_ts_hw` cursor — i.e. "how fresh is the
  /// BAND". A peripheral sensor's second would make a band that has not synced
  /// in two days read as current.
  static Future<Sample?> latestSample() async {
    final db = await instance;
    final decodedRows = await db.query(
      'decoded_onehz',
      columns: _decodedSampleColumns,
      where: kPrimaryBandSourceSql,
      orderBy: 'rec_ts DESC, counter DESC',
      limit: 1,
    );
    final decoded =
        decodedRows.isEmpty ? null : Sample.fromDecodedRow(decodedRows.first);
    // Primary band only, same meaning as the decoded query above: without it
    // the fallback could return a peripheral sensor's row, and callers that
    // read this as "how fresh is the BAND" (e.g. the morning-briefing
    // readiness gate) would be unlocked by a sensor with no band data. The
    // samples table keys by device_id ('' = primary band), not `source`.
    final rows = await db.query(
      'samples',
      where: 'device_id = ?',
      whereArgs: [kPrimaryDeviceId],
      // ts_ms is ts * 1000 and is in the key, so this is a seek, not a sort.
      orderBy: 'ts_ms DESC',
      limit: 1,
    );
    final plain = rows.isEmpty ? null : Sample.fromDbMap(rows.first);
    // Newest across BOTH stores: decoded_onehz holding only yesterday while
    // today's records already sit in `samples` must still read as today.
    if (decoded == null) return plain;
    if (plain == null) return decoded;
    return plain.tsEpoch > decoded.tsEpoch ? plain : decoded;
  }

  static Future<Map<String, int>> counts() async {
    final db = await instance;
    final oneHz =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM decoded_onehz'),
        ) ??
        0;
    final rr =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM decoded_rr'),
        ) ??
        0;
    return {
      'raw': oneHz,
      'pending': 0,
      'decoded_onehz': oneHz,
      'decoded_rr': rr,
    };
  }

  /// `(firstRecTs, lastRecTs)` in unix seconds over canonical decoded 1 Hz rows,
  /// or `(null, null)` when nothing has been decoded yet.
  ///
  /// Its ONE production caller is [decodedRecTsMaxByDay], which uses it purely
  /// as the span to walk — so this is an ADMISSION read ([derivableSourceSql]),
  /// not a band-edge one. Band-only here would clip a verified second source's
  /// days out of derivation entirely, before any of them reached the day walk.
  /// (The old doc comment claimed the onboarding progress bar; that call site
  /// is gone.)
  static Future<(int?, int?)> firstAndLastRecordTs() async {
    final db = await instance;
    final rows = await db.rawQuery(
      // rec_ts > 0, matching rawStats()/lastDecodedRecTs() — a stray rec_ts=0
      // row (e.g. via _queueDecodedOneHz's `raw.recTs ?? decoded.tsEpoch`,
      // which only substitutes on null, not on an explicit 0) would otherwise
      // make MIN(rec_ts) return 0 and render "Data from Jan 1" (1970 epoch).
      // Two subqueries: SQLite seeks a lone MIN or MAX, but scans for both.
      'SELECT (SELECT MIN(rec_ts) FROM decoded_onehz '
      'WHERE rec_ts > 0 AND ${derivableSourceSql()}) AS lo, '
      '(SELECT MAX(rec_ts) FROM decoded_onehz '
      'WHERE rec_ts > 0 AND ${derivableSourceSql()}) AS hi',
    );
    if (rows.isEmpty) return (null, null);
    final lo = (rows.first['lo'] as num?)?.toInt();
    final hi = (rows.first['hi'] as num?)?.toInt();
    return (lo, hi);
  }

  /// `{localDayLabel -> MAX(rec_ts)}` over canonical decoded 1 Hz rows, grouped
  /// by the LOCAL calendar day of the record's real time.
  ///
  /// One bounded `MAX(rec_ts)` per local day in the retained span, NOT one
  /// `GROUP BY strftime(…, 'localtime')` over the whole table. That grouping key
  /// is a function of the column, so SQLite could use no index for it: it was a
  /// full scan of every retained second plus a temp b-tree — 91 ms on a 3-day
  /// (259 k row) table on desktop, and the derive calls this up to three times
  /// a pass. `rec_ts` leads the `idx_decoded_onehz_rects (rec_ts, counter)`
  /// index, so a bounded `MAX(rec_ts) WHERE rec_ts >= a AND rec_ts < b` is a single index seek, and
  /// the span is bounded by `rawRetentionDays` in any healthy install.
  ///
  /// The day walk goes through [localDayEndSec] rather than `+ 86400` for the
  /// reason that helper documents: a local calendar day is 23 h on a
  /// spring-forward and 25 h on a fall-back, and the old `strftime('localtime')`
  /// grouping got that right, so the replacement has to as well.
  static Future<Map<String, int>> decodedRecTsMaxByDay() async {
    final (lo, hi) = await firstAndLastRecordTs();
    if (lo == null || hi == null) return {};
    final db = await instance;
    final out = <String, int>{};
    var day = dayLabelOf(
      DateTime.fromMillisecondsSinceEpoch(lo * 1000, isUtc: true).toLocal(),
    );
    // Bounded by the number of days actually present. `localDayEndSec` returns
    // null only for a malformed label, which `dayLabelOf` cannot produce — the
    // guard is there so a future change can never spin here.
    for (var guard = 0; guard < 4000; guard++) {
      final end = localDayEndSec(day);
      if (end == null) break;
      final rows = await db.rawQuery(
        'SELECT MAX(rec_ts) AS mx FROM decoded_onehz '
        // One lower bound, never below 1: with a second `rec_ts > 0` an empty
        // day seeks on that one and walks every older row.
        'WHERE rec_ts >= ? AND rec_ts < ? AND ${derivableSourceSql()}',
        [math.max(1, localDayStartSec(day) ?? 0), end],
      );
      final mx = rows.isEmpty ? null : (rows.first['mx'] as num?)?.toInt();
      if (mx != null) out[day] = mx;
      if (end > hi) break;
      var next = end;
      if (mx == null) {
        // empty day: seek to the next row instead of stepping a day at a time,
        // so a stray old rec_ts can't burn the whole guard before real days.
        final nx = await db.rawQuery(
          'SELECT MIN(rec_ts) AS nx FROM decoded_onehz '
          'WHERE rec_ts >= ? AND ${derivableSourceSql()}',
          [end],
        );
        final n = nx.isEmpty ? null : (nx.first['nx'] as num?)?.toInt();
        if (n == null) break;
        next = n;
      }
      day = dayLabelOf(
        DateTime.fromMillisecondsSinceEpoch(next * 1000, isUtc: true).toLocal(),
      );
    }
    return out;
  }

  /// Decoded 1 Hz frames in record-time order. This is the preferred derive
  /// read path: smaller than raw hex, directly queryable, and already split into
  /// canonical columns.
  ///
  /// The keyset cursor is (rec_ts, counter, device_id, ts_ms): since v47 two
  /// devices can share a second, and every secondary device writes counter 0,
  /// so (rec_ts, counter) alone ties and a page boundary inside the tie
  /// skipped the second device's row. (device_id, ts_ms) is the table key, so
  /// the full tuple is unique and the order is total.
  static Future<List<Map<String, dynamic>>> decodedOneHzBatchByRecTsRange({
    required int limit,
    required int fromRecTs,
    required int toRecTs,
    int? afterRecTs,
    int? afterCounter,
    String? afterDeviceId,
    int? afterTsMs,
  }) async {
    final db = await instance;
    const cols = 'SELECT counter, rec_ts, hr, ax, ay, az, '
        'spo2_red_raw, spo2_ir_raw, skin_temp_raw, skin_temp_cand, '
        'step_count, step_cadence, activity_class, skin_temp_c, '
        'on_wrist, hr_valid, hr_alt, device_family, device_id, ts_ms, '
        'band_sleep_state '
        'FROM decoded_onehz ';
    const order = 'ORDER BY rec_ts ASC, counter ASC, device_id ASC, ts_ms ASC '
        'LIMIT ?';
    if (afterRecTs == null ||
        afterCounter == null ||
        afterDeviceId == null ||
        afterTsMs == null) {
      return db.rawQuery(
        '$cols'
        'WHERE rec_ts >= ? AND rec_ts <= ? AND ${derivableSourceSql()} '
        '$order',
        [fromRecTs, toRecTs, limit],
      );
    }
    return db.rawQuery(
      '$cols'
      'WHERE rec_ts >= ? AND rec_ts <= ? AND ${derivableSourceSql()} '
      'AND (rec_ts > ? OR (rec_ts = ? AND (counter > ? OR (counter = ? AND '
      '(device_id > ? OR (device_id = ? AND ts_ms > ?)))))) '
      '$order',
      [
        // The cursor second is the seek bound: the OR chain alone is only a
        // filter, so every page would re-read all the pages before it.
        math.max(fromRecTs, afterRecTs),
        toRecTs, afterRecTs, afterRecTs, afterCounter, afterCounter,
        afterDeviceId, afterDeviceId, afterTsMs, limit,
      ],
    );
  }

  /// Sparse RR beats for one contiguous decoded 1 Hz page, by its rec_ts window.
  ///
  /// [fromRecTs] / [toRecTs] are the page's first and last record seconds (the
  /// page is ordered `rec_ts ASC`, so first = min, last = max). A beat carries
  /// its decoded_onehz parent's rec_ts, so `[fromRecTs, toRecTs]` on
  /// decoded_rr's rec_ts index contains exactly the page's beats — bounded,
  /// indexed, and immune to the strap's reboot counter reset (the old counter-span read could degenerate to
  /// `counter >= high AND counter <= low` = zero rows, silently dropping a whole
  /// page's RR).
  static Future<List<Map<String, dynamic>>> decodedRrByRecTsRange({
    required int fromRecTs,
    required int toRecTs,
  }) async {
    final db = await instance;
    final lo = fromRecTs <= toRecTs ? fromRecTs : toRecTs;
    final hi = fromRecTs <= toRecTs ? toRecTs : fromRecTs;
    return db.rawQuery(
      // `beat_ts_ms` is the MEASURED beat instant (`beatTimesMs`); `rr_ts_ms` is
      // `rec_ts * 1000`, a whole-second staircase that says every beat inside
      // one record happened at the same millisecond. Both are returned because
      // `beat_ts_ms` is NULL on every row banked before the column existed and
      // on every source that carries no sub-second — the reader coalesces.
      'SELECT rec_ts, beat_index, rr_ts_ms, rr_ms, beat_ts_ms, device_id '
      'FROM decoded_rr '
      'WHERE rec_ts >= ? AND rec_ts <= ? AND ${derivableSourceSql()} '
      'ORDER BY rec_ts ASC, beat_index ASC',
      [lo, hi],
    );
  }

  // ── M5: the resolver's two reads (device_coverage / signal_priority) ───────

  /// Devices that declare [signal], highest priority first. ALSO the
  /// candidate list: a device with no row here does not declare the signal,
  /// so it is not competing (candidacy before rank).
  ///
  /// The user's explicit order and the physics-seeded order live in the same
  /// table and differ only by `user_set`, so ORDER BY rank is the whole
  /// chain — the row IS the decision. Ties broken by device_id so the order
  /// is TOTAL (a re-derive must get the same answer every run, and that only
  /// holds if the sort keys reach a total order — see
  /// live_coverage_policy.dart's steps resolver for the same lesson).
  static Future<List<String>> signalPriority(InputSignal signal) async {
    final db = await instance;
    final rows = await db.query(
      'signal_priority',
      columns: ['device_id'],
      where: 'signal = ?',
      whereArgs: [signal.name],
      orderBy: 'rank ASC, device_id ASC',
    );
    return [for (final r in rows) r['device_id'] as String];
  }

  /// THE USER'S OWN ORDER for one signal. Rewrites the whole signal's rows in
  /// one transaction: a partial order is not an order, and two writers each
  /// setting one rank is how two devices end up rank 0.
  ///
  /// `user_set = 1` on every row this writes. That flag is the ONLY thing the
  /// one-tap reset reads (it deletes the signal's `user_set = 1` rows and lets
  /// the physics ladder answer again) and the only thing that distinguishes a
  /// preference from a seeded default (final-plan §4.5).
  ///
  /// [order] is highest priority FIRST. Ranks are written 0..n-1 densely, so
  /// the stored order is readable without a second sort.
  ///
  /// Takes an [InputSignal], not a `String`, for the same reason
  /// [signalPriority] does: the stored key is `signal.name`, and a caller
  /// reaching for `signal.toString()` would write `InputSignal.hr1Hz`, which
  /// never matches what the reader binds. The table is sparse by design, so
  /// that failure is invisible — the preference simply does nothing.
  static Future<void> setSignalPriority(
    InputSignal signal,
    List<String> order,
  ) async {
    final db = await instance;
    final name = signal.name;
    await db.transaction((txn) async {
      await txn.delete('signal_priority', where: 'signal = ?', whereArgs: [name]);
      for (var i = 0; i < order.length; i++) {
        await txn.insert('signal_priority', {
          'signal': name,
          'device_id': order[i],
          'rank': i,
          'user_set': 1,
        });
      }
    });
    // AppState caches the hr1Hz order with the device rows.
    deviceRowChanged.add('');
  }

  /// Back to physics for one signal. NOT a write of the computed order — that
  /// would freeze today's ladder into the table and stop tracking the adapter
  /// declarations it is derived from.
  static Future<void> clearSignalPriority(InputSignal signal) async {
    final db = await instance;
    await db.delete(
      'signal_priority',
      where: 'signal = ? AND user_set = 1',
      whereArgs: [signal.name],
    );
    deviceRowChanged.add('');
  }

  /// The signals whose order the USER set by hand, so the editor can offer a
  /// reset for exactly those. Beside the other `signal_priority` accessors so
  /// no screen has to open the raw handle and name the `user_set` column
  /// itself — a rename would otherwise break a UI file the migration author
  /// has no reason to open.
  static Future<Set<String>> userSetSignals() async {
    final db = await instance;
    final rows = await db.query(
      'signal_priority',
      columns: ['signal'],
      where: 'user_set = 1',
      distinct: true,
    );
    return {for (final r in rows) r['signal'] as String};
  }

  /// `{signal: [deviceId, …]}`, highest first, for every signal that has rows.
  /// Sparse: an absent signal falls through to `rankSources()` (§4.5's ladder).
  static Future<Map<String, List<String>>> signalPriorities() async {
    final db = await instance;
    final rows = await db.query('signal_priority', orderBy: 'signal ASC, rank ASC, device_id ASC');
    final out = <String, List<String>>{};
    for (final r in rows) {
      (out[r['signal'] as String] ??= []).add(r['device_id'] as String);
    }
    return out;
  }

  /// Just who has [signal] rows overlapping [from]..[to], for a caller that
  /// never reads the intervals themselves.
  static Future<Set<String>> coveringDeviceIds(
    InputSignal signal,
    int from,
    int to,
  ) async {
    final rows = await (await instance).query(
      'device_coverage',
      distinct: true,
      columns: ['device_id'],
      where: 'signal = ? AND end_ts > ? AND start_ts < ?',
      whereArgs: [signal.name, from, to], // rides idx_coverage_window
    );
    return {for (final r in rows) r['device_id'] as String};
  }

  /// [signal]'s coverage intervals overlapping [from, to), every device.
  static Future<List<CoverageInterval>> coverageIntervals(
    InputSignal signal,
    int from,
    int to,
  ) async {
    final db = await instance;
    final rows = await db.query(
      'device_coverage',
      where: 'signal = ? AND end_ts > ? AND start_ts < ?',
      whereArgs: [signal.name, from, to], // rides idx_coverage_window
    );
    return [
      for (final r in rows)
        (
          deviceId: r['device_id'] as String,
          start: (r['start_ts'] as num).toInt(),
          end: (r['end_ts'] as num).toInt(),
        ),
    ];
  }

  /// WHICH DEVICES WERE PHYSICALLY RECORDING each LOCAL day in a window, per
  /// signal — from `device_coverage`, which is written at ingest and never
  /// pruned, so this answers for days whose 1 Hz substrate went at
  /// `rawRetentionDays`.
  ///
  /// NOT the same question as `metric_series_version.coverage_devices`. That
  /// says which devices FED THE NUMBER; this says which were recording. They
  /// differ whenever a device was covered but lost arbitration, and the
  /// difference is exactly what separates "your ring reported nothing for
  /// eleven minutes" from "nothing was on your body" (final-plan §6.2).
  ///
  /// [signals] are `InputSignal.name` strings. An empty list returns an empty
  /// map rather than every signal — a caller that did not say what it needs is
  /// not asking for everything.
  static Future<Map<String, List<String>>> coverageDevicesByDay({
    required List<String> signals,
    required int fromSec,
    required int toSec,
    DatabaseExecutor? executor,
  }) async {
    if (signals.isEmpty || toSec <= fromSec) return const {};
    final db = executor ?? await instance;
    final marks = List.filled(signals.length, '?').join(',');
    final rows = await db.rawQuery(
      'SELECT DISTINCT device_id, start_ts, end_ts FROM device_coverage '
      'WHERE signal IN ($marks) AND end_ts > ? AND start_ts < ?',
      [...signals, fromSec, toSec],
    );
    // Interval -> LOCAL day labels. A night's span crosses midnight, so one
    // row lands on two days; `dayLabelOf` is the only helper that gets the 23 h
    // and 25 h days right, and walking with `DateTime(y, m, d + 1)` walks the
    // calendar rather than adding 86400 s.
    final out = <String, Set<String>>{};
    for (final r in rows) {
      final id = r['device_id'] as String? ?? kPrimaryDeviceId;
      final a = ((r['start_ts'] as num).toInt()).clamp(fromSec, toSec);
      // `end_ts` is EXCLUSIVE (see the table's doc), so the last second this
      // row actually covers is one before it. Converted BEFORE the clamp: an
      // interval ending exactly at local midnight otherwise walks into the
      // next day and hands it a contributor it had no coverage in.
      final b = ((r['end_ts'] as num).toInt() - 1).clamp(fromSec, toSec);
      var d = DateTime.fromMillisecondsSinceEpoch(a * 1000);
      final last = DateTime.fromMillisecondsSinceEpoch(b * 1000);
      // Bounded by the clamp above: at most one iteration per day in the
      // window, whatever the row claims.
      while (!d.isAfter(last)) {
        (out[dayLabelOf(d)] ??= <String>{}).add(id);
        d = DateTime(d.year, d.month, d.day + 1);
      }
    }
    return {for (final e in out.entries) e.key: e.value.toList()..sort()};
  }

  // ── VERSIONED DERIVED STORE I/O (day_result; main isolate only) ─────────────

  /// Upsert one (day_id, algo_version) result + its indexed scalars in one
  /// transaction. Immutable PER VERSION: a version bump writes a new row. The
  /// `finalized` flag locks a day from further recompute (~48 h after wake).
  static Future<void> putDayResult({
    required String dayId,
    required int algoVersion,
    required String payloadJson,
    required String windowJson,
    bool finalized = false,
    bool skipped = false,
    // A day whose offloaded second-half compute (naps/workouts/HRR/wear/
    // curves/wake-features) failed or timed out AFTER the headline scalars
    // already succeeded — the row is real (not a skip marker) so headline
    // scalars still display, but it must never count as "derived" for the
    // raw-pruning guard (see dayResultIds). Callers should also avoid passing
    // `finalized: true` alongside `partial: true` unless there genuinely is
    // no raw substrate to ever retry from (e.g. the force-finalized import
    // path), since a finalized row is never revisited on a version bump.
    bool partial = false,
    double? rhr,
    double? rmssd,
    double? readiness,
    Map<String, double?> series = const {},
    Set<String> clearIfAbsent = const {},
    // Series rows to remove whether or not the row is partial. A partial row
    // writes no series, but a value that must not outlive this write (a stale
    // legacy quantity on a day just re-stamped) has to go with it, or the new
    // version stamp makes it look current.
    Set<String> dropSeries = const {},
    // Corrected values for series rows this write does not own: the value
    // changes, the stamps saying who wrote it stay. Skipped on a partial row.
    Map<String, double?> patchSeries = const {},
    // WHO produced these scalars — 'band' for a day this app derived from 1 Hz
    // records, a vendor tag for an importer. NULL is the default and means
    // UNKNOWN; it is never filled in with a guess, because the whole point of
    // the column is that a guessed provenance is worse than none. See
    // [_createMetricSeriesVersion].
    String? source,
    // Per series key: the method, method family and class behind the stored
    // value (`metric_method`). Null writes nothing.
    ({String method, String family, String cls}) Function(String key)?
        seriesMethod,
    // WHICH BAND'S UNITS these scalars are in — the substrate's own
    // `device_family` stamp, which is already null when the window spans two
    // straps or carries no stamp at all. Same rule as [source]: never guessed.
    // See [_createMetricSeriesVersion] and [foreignFamilyDates].
    String? deviceFamily,
    // M5: the day's contributor set (`daySub.deviceIds`, comma-joined,
    // sorted for determinism) — '' alone for every single-device install
    // today. Null, never guessed, same discipline as [deviceFamily].
    String? coverageDevices,
    // M5: the priority order in force when this day derived — the STRING a
    // change-point search can refuse across (`coverage_resolver.dart
    // .priorityKey`), not a hash. Column is named `priority_hash` (already
    // migrated in by M3); this stores the readable string under that name
    // rather than renaming a shipped column.
    String? priorityHash,
  }) async {
    final db = await instance;
    final now = DateTime.now().millisecondsSinceEpoch;
    // THE write seam for the compact curve format. All four callers
    // (DerivationEngine x2, whoop_import) funnel through here, so
    // no producer needs to know the wire format exists — upstream code keeps
    // merging and patching plain [{t,v}] lists in memory. Lossless or no-op:
    // SeriesCodec leaves anything it cannot encode exactly as it found it.
    await db.transaction((txn) async {
      var reviewedSeries = series;
      // The served row this write replaces and the incoming bundle, each
      // decoded once: this runs on the caller's isolate for every derived day.
      Map<String, dynamic>? old;
      final previous = await txn.query('day_result',
          columns: ['payload_json'],
          where: 'day_id = ? AND algo_version <= ?',
          whereArgs: [dayId, kAlgoVersion],
          orderBy: 'algo_version DESC',
          limit: 1);
      if (previous.isNotEmpty) {
        // a corrupt stored row must not block replacing it
        try {
          old = Map<String, dynamic>.from(jsonDecode(previous.single['payload_json'] as String) as Map);
        } catch (_) {}
      }
      Object? incoming;
      try {
        incoming = jsonDecode(payloadJson);
      } catch (_) {}
      Map<String, dynamic>? bundle;
      if (source == 'band' && old != null) {
        await ActivityStore.preserveLegacyNaps(txn, dayId, old);
      }
      // A WHOOP import replaces the whole day too, and one without recordings
      // never derives again to get a nap the user logged on it back. A day with
      // no nap edits is stored exactly as imported.
      final edits = source == 'band' || source == 'whoop_export'
          ? await ActivityStore.napEdits(txn, dayId)
          : const <NapEdit>[];
      if (source == 'band' || edits.isNotEmpty) {
        // Shallow copy: composing replaces top-level keys only, so [incoming]
        // keeps the night window as it arrived.
        bundle = Map<String, dynamic>.from(incoming as Map);
        composeAcceptedNaps(bundle, edits,
            nearbyWindows: await ActivityStore.nextNightWindows(txn, dayId));
        reviewedSeries = {...series, 'nap_min': ((bundle['scalars'] as Map?)?['nap_min'] as num?)?.toDouble()};
      }
      // Any source that stores a night window, an import included, can take or
      // hand back a neighbouring day's auto-logged nap credit.
      if (incoming is Map) {
        await ActivityStore.queueNapsCoveredBy(txn, dayId, incoming,
            previous: old);
      }
      // A bundle that cannot be encoded is stored as it came, never lost.
      final toStore = bundle ?? incoming;
      String? encodedPayload;
      if (toStore is Map) {
        try {
          encodedPayload = jsonEncode(
              SeriesCodec.encodePayload(toStore.cast<String, dynamic>()));
        } catch (_) {}
      }
      encodedPayload ??= bundle != null ? jsonEncode(bundle) : payloadJson;
      await txn.insert('day_result', {
        'day_id': dayId,
        'algo_version': algoVersion,
        'payload_json': encodedPayload,
        'window_json': windowJson,
        'computed_at': now,
        'finalized': finalized ? 1 : 0,
        'skipped': skipped ? 1 : 0,
        'partial': partial ? 1 : 0,
        'rhr': rhr,
        'rmssd': rmssd,
        'readiness': readiness,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      for (final key in dropSeries) {
        await txn.delete('metric_series',
            where: 'date = ? AND key = ?', whereArgs: [dayId, key]);
        await txn.delete('metric_method',
            where: 'date = ? AND key = ?', whereArgs: [dayId, key]);
      }
      // A `partial` row already doesn't count as "derived" for the raw-pruning
      // guard (see above) — extend the same caution to the rolling baselines:
      // don't let a day whose second-half compute failed/timed out overwrite
      // (or seed, for a brand-new day) the value tomorrow's readiness/illness
      // baseline reads via metric_series. The next successful (non-partial)
      // pass writes the real value once it lands.
      if (!partial) {
        // [clearIfAbsent]: keys this write OWNS, so absence means "no
        // longer". PE-1's device night RMSSD exists only on a day an admitted
        // device's readings produced it; a re-derive that no longer does (the
        // day now belongs to another wearable, or its readings stopped
        // passing the gate) takes the old row and its method label with it,
        // or that device's baseline keeps reading a night it no longer owns.
        // Only the full derive passes it: a backfill writing one key must not
        // clear the rest.
        for (final key in clearIfAbsent) {
          if (reviewedSeries.containsKey(key)) continue;
          await txn.delete('metric_series',
              where: 'date = ? AND key = ?', whereArgs: [dayId, key]);
          await txn.delete('metric_method',
              where: 'date = ? AND key = ?', whereArgs: [dayId, key]);
        }
        final seriesBatch = txn.batch();
        for (final e in [...reviewedSeries.entries, ...patchSeries.entries]) {
          seriesBatch.insert('metric_series', {
            'date': dayId,
            'key': e.key,
            'value': e.value,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        // Whose maths wrote those scalars (see _createMetricSeriesVersion).
        // REPLACE, not IGNORE: the last pass to write the series is the one
        // that owns the stamp, including a ROLLED-BACK build writing a lower
        // version over a higher one — that is the case a MAX() over day_result
        // gets wrong, and the reason this is a stamp and not a query.
        //
        // Inside the same transaction as the values, so the stamp and what it
        // describes can never disagree. Skipped when the series map is empty:
        // an empty map wrote nothing, so there is nothing to attribute.
        if (seriesMethod != null) {
          for (final key in reviewedSeries.keys) {
            final m = seriesMethod(key);
            seriesBatch.insert('metric_method', {
              'date': dayId,
              'key': key,
              'method': m.method,
              'family': m.family,
              'class': m.cls,
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
        } else if (reviewedSeries.isNotEmpty) {
          // No method for these values (a window spanning two straps, or an
          // unstamped one): the previous writer's class no longer describes
          // them, and an 'estimated' left behind would hide a real value.
          await txn.delete('metric_method',
              where: 'date = ? AND key IN '
                  '(${List.filled(reviewedSeries.length, '?').join(',')})',
              whereArgs: [dayId, ...reviewedSeries.keys]);
        }
        await seriesBatch.commit(noResult: true);
        if (reviewedSeries.isNotEmpty) {
          await txn.insert('metric_series_version', {
            'date': dayId,
            'algo_version': algoVersion,
            // The last pass to write the series owns the stamp — provenance
            // included, so a caller that does not know its own writes NULL
            // here rather than inheriting the previous writer's claim.
            'source': source,
            'device_family': deviceFamily,
            'coverage_devices': coverageDevices,
            'priority_hash': priorityHash,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
    });
  }

  /// The version a `day_result` read is allowed to serve at most: the algo
  /// version of the build doing the reading.
  ///
  /// `PRIMARY KEY (day_id, algo_version)` makes versions SIBLINGS, not
  /// replacements, so a day can hold several generations at once. Picking the
  /// highest one present is right on the way up and wrong on the way down: a
  /// user who rolls back a store build, or leaves TestFlight for release, has
  /// rows from a version this build no longer implements, and `MAX()` serves
  /// them forever. A re-derive does not repair it — it writes a row at the
  /// LOWER version that `MAX()` then ignores — so day-detail (reading the
  /// bundle) and trends (reading the unversioned, always-overwritten
  /// `metric_series`) disagree about the same day permanently. Worse, if the
  /// newer version reinterpreted a field under the same key, the older UI reads
  /// it as a real number.
  ///
  /// A ceiling, not an equality test: rows from OLDER versions are still
  /// served, which is the existing (correct) behaviour for a day whose raw has
  /// aged out and which therefore never gets a fresh-version row. The rows
  /// above the ceiling are not deleted either — re-upgrading brings them back.
  ///
  /// `local_repository_impl.crossDayStaleReason` applies the same discipline to
  /// the cross-day artifact, with a comment calling the ungated case "the bug".
  static const int _servedAlgoCeiling = kAlgoVersion;

  /// The served-version join, in SQL: bind a `day_result r` to its highest row
  /// at or below [_servedAlgoCeiling]. Every reader (and the coach views) uses
  /// THIS rather than writing its own `MAX(algo_version)` — the pattern had
  /// already reappeared at five readers and two views, and the ceiling has to
  /// be on all of them or it is on none of them.
  static const String _servedDayJoin = 'JOIN ($_servedVersions) m $_servedOn';
  static const String _servedVersions =
      'SELECT day_id, MAX(algo_version) AS v FROM day_result '
      'WHERE algo_version <= $_servedAlgoCeiling GROUP BY day_id';
  static const String _servedOn =
      'ON r.day_id = m.day_id AND r.algo_version = m.v';

  /// [_servedDayJoin] for the newest N days only (bind N). A LIMIT on the
  /// outer query comes after the join and its sort, so SQLite fetched and
  /// sorted EVERY day's row, bundle and all, to return N: a 30-day read went
  /// from ~60 ms to 250-600 ms between 30 and 730 days of history. Choosing
  /// the days first, from the covering index, leaves N rows to fetch.
  static const String _servedNewestDaysJoin =
      'JOIN ($_servedVersions ORDER BY day_id DESC LIMIT ?) m $_servedOn';

  /// The result row for one day_id at the highest version this build serves
  /// (see [_servedAlgoCeiling]), with a normalized `date` alias for callers.
  /// Null if absent.
  /// Minute means of `skin_temp_cand` and `ambient_raw` over the band's own
  /// rows in [fromSec, toSec), oldest first, minutes holding both only. Feeds
  /// the WHOOP 4 ambient check ([skinTempAmbientR]).
  static Future<List<(int, double, double)>> skinTempAmbientMinutes(
    int fromSec,
    int toSec,
  ) async {
    final db = await instance;
    final rows = await db.rawQuery(
      'SELECT rec_ts / 60 AS m, AVG(skin_temp_cand) AS t, AVG(ambient_raw) AS a '
      'FROM decoded_onehz WHERE rec_ts >= ? AND rec_ts < ? '
      'AND skin_temp_cand > 0 AND ambient_raw > 0 '
      // The primary band's own rows only: the same sensor the night's
      // skin_temp_z comes from, never a second band or a wearable's mix.
      // `+` keeps the read on the rec_ts index, not every row the band has.
      'AND $kPrimaryBandSourceSql AND +device_id = ? GROUP BY m ORDER BY m',
      [fromSec, toSec, kPrimaryDeviceId],
    );
    return [
      for (final r in rows)
        if (r['m'] is num && r['t'] is num && r['a'] is num)
          (
            (r['m'] as num).toInt(),
            (r['t'] as num).toDouble(),
            (r['a'] as num).toDouble(),
          ),
    ];
  }

  /// `compute_freshness` key holding the band firmware this install has seen.
  static const String kBandFirmwareKey = 'band_firmware';

  /// Record the firmware the band reported on this connection: the current
  /// version and when it was last seen, plus one entry per version change, so
  /// a firmware-specific problem in an exported database can be traced.
  /// Best-effort; never throws into the BLE path.
  static Future<void> noteBandFirmware(String fw, {int? nowSec}) =>
      _updateFreshnessJson(kBandFirmwareKey, (m) {
        final now = nowSec ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final history = [
          for (final e in (m['history'] as List?) ?? const [])
            if (e is Map) e.cast<String, dynamic>(),
        ];
        if (history.isEmpty || history.last['fw'] != fw) {
          history.add({'fw': fw, 'first_seen': now});
        }
        // Bounded: firmware changes a handful of times a year.
        final kept = history.length > 20
            ? history.sublist(history.length - 20)
            : history;
        return {'fw': fw, 'last_seen': now, 'history': kept};
      });

  /// The firmware [noteBandFirmware] last recorded, or null when no band has
  /// reported one on this install. Best-effort; never throws.
  static Future<String?> bandFirmware() async {
    try {
      final raw = (await computeFreshness(kBandFirmwareKey))?['payload_json'];
      final m = raw is String ? jsonDecode(raw) : null;
      final fw = m is Map ? m['fw'] : null;
      return fw is String && fw.isNotEmpty ? fw : null;
    } catch (_) {
      return null;
    }
  }

  /// `compute_freshness` key marking the raw-free next-night nap cleanup
  /// (compute/nap_overlap_cleanup.dart) as applied. Cleared by an import.
  /// v2: the v1 pass skipped every day the readiness backfill had restamped
  /// at v112+, so installs that already ran it run it once more.
  static const String kNapNextNightCleanupKey = 'nap_next_night_cleanup_v2';

  /// `compute_freshness` keys marking the stress and strain rescales
  /// (compute/stress_backfill.dart, compute/strain_backfill.dart) as applied.
  /// Cleared by an import. Each is bumped with a later recalibration, so that
  /// one is a new one-shot rather than a no-op.
  static const String kStressRescaleKey = 'stress_rescale_v125';
  static const String kStrainRescaleKey = 'strain_rescale_v63';

  /// Which days compute/stress_archive_fill.dart is done with. Cleared by an
  /// import, which may bring older days.
  static const String kStressArchiveKey = 'stress_archive_v167';

  /// The readiness one (compute/readiness_calibration_backfill.dart).
  static const String kReadinessCalibrationKey = 'readiness_calibration_v125';

  /// One-shot that queues every day holding an auto-logged nap for a recompose.
  static const String kNapReviewQueueKey = 'nap_review_queue_v1';

  /// `compute_freshness` key for [bumpUsageCounter]'s local counts.
  static const String kUsageCountersKey = 'usage_counters';

  /// Count one local event (`coach_open`, `health_upload_ok`, ...). Stays on
  /// the phone; it leaves only inside the database a user chose to contribute.
  /// Best-effort; never throws.
  static Future<void> bumpUsageCounter(String name) =>
      _updateFreshnessJson(kUsageCountersKey,
          (m) => {...m, name: ((m[name] as num?)?.toInt() ?? 0) + 1});

  /// Read-modify-write of one JSON `compute_freshness` row inside a single
  /// exclusive transaction, so two callers cannot overwrite each other.
  /// Best-effort; never throws.
  static Future<void> _updateFreshnessJson(
    String key,
    Map<String, dynamic> Function(Map<String, dynamic> current) update,
  ) async {
    try {
      final db = await instance;
      await db.transaction((txn) async {
        final rows = await txn.query('compute_freshness',
            where: 'key = ?', whereArgs: [key], limit: 1);
        Map<String, dynamic> m = {};
        if (rows.isNotEmpty && rows.first['payload_json'] is String) {
          final v = jsonDecode(rows.first['payload_json'] as String);
          if (v is Map) m = v.cast<String, dynamic>();
        }
        await txn.insert('compute_freshness', {
          'key': key,
          'payload_json': jsonEncode(update(m)),
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }, exclusive: true);
    } catch (_) {}
  }

  /// Replace one stored bundle's JSON in place, same version. For raw-free
  /// one-shot heals of fields that only live in the bundle.
  static Future<void> rewriteDayPayload(
    String dayId,
    int algoVersion,
    String payloadJson,
  ) async {
    final db = await instance;
    await db.update(
      'day_result',
      {'payload_json': payloadJson},
      where: 'day_id = ? AND algo_version = ?',
      whereArgs: [dayId, algoVersion],
    );
  }

  static Future<Map<String, dynamic>?> dayResult(String dayId, {DatabaseExecutor? executor}) async {
    final db = executor ?? await instance;
    final rows = await db.query(
      'day_result',
      where: 'day_id = ? AND algo_version <= ?',
      whereArgs: [dayId, _servedAlgoCeiling],
      orderBy: 'algo_version DESC',
      limit: 1,
    );
    return rows.isEmpty ? null : _withDate(rows.first);
  }

  static bool? _json1;

  /// Test seam: force the JSON1 answer (null re-probes).
  @visibleForTesting
  static set debugJson1(bool? v) => _json1 = v;

  /// Whether this phone's SQLite has JSON1 (`json_valid`, `json_type`,
  /// `json_extract`, `json_each`). sqflite on Android uses the phone's own
  /// SQLite and some builds ship without it, so every query that names a
  /// json_* function throws there. Readers on the derive, import and records
  /// paths ask this first and fall back to `json_fallback.dart`. Probed once
  /// per process.
  static Future<bool> hasJson1([DatabaseExecutor? executor]) async {
    final known = _json1;
    if (known != null) return known;
    final db = executor ?? await instance;
    try {
      await db.rawQuery("SELECT json_valid('{}') FROM json_each('[1]')");
      return _json1 = true;
    } on DatabaseException catch (e) {
      final m = e.toString();
      if (m.contains('no such function') || m.contains('no such table')) {
        return _json1 = false;
      }
      rethrow;
    }
  }

  /// Every served day's bundle, a few at a time, so a long history is never
  /// all in memory at once (a bundle carries its curves). Oldest day first.
  static Future<void> _eachServedBundleBatch(
    Database db,
    Future<void> Function(List<String> days, List<Object?> payloads) each, {
    int size = 20,
  }) async {
    final ids = [
      for (final r in await db.rawQuery(
        'SELECT r.day_id FROM day_result r $_servedDayJoin ORDER BY r.day_id',
      ))
        '${r['day_id']}',
    ];
    for (var i = 0; i < ids.length; i += size) {
      final end = i + size > ids.length ? ids.length : i + size;
      final chunk = ids.sublist(i, end);
      final rows = await db.rawQuery(
        'SELECT r.day_id, r.payload_json FROM day_result r $_servedDayJoin '
        'WHERE r.day_id IN (${List.filled(chunk.length, '?').join(',')})',
        chunk,
      );
      await each(
        [for (final r in rows) '${r['day_id']}'],
        [for (final r in rows) r['payload_json']],
      );
    }
  }

  /// The served row's `naps.value` list, read with json_extract so a re-derive
  /// never pulls and decodes the whole bundle just for it. Null when the day
  /// has no served row, the payload is malformed, or it holds no nap list.
  static Future<List<dynamic>?> storedNaps(String dayId) async {
    final db = await instance;
    if (!await hasJson1(db)) {
      final rows = await db.rawQuery(
        'SELECT payload_json FROM day_result '
        'WHERE day_id = ? AND algo_version <= ? '
        'ORDER BY algo_version DESC LIMIT 1',
        [dayId, _servedAlgoCeiling],
      );
      return rows.isEmpty ? null : storedNapsOf(rows.first['payload_json']);
    }
    final rows = await db.rawQuery(
      "SELECT CASE WHEN json_valid(payload_json) THEN "
      "json_extract(payload_json, '\$.naps.value') END AS naps "
      'FROM day_result WHERE day_id = ? AND algo_version <= ? '
      'ORDER BY algo_version DESC LIMIT 1',
      [dayId, _servedAlgoCeiling],
    );
    final raw = rows.isEmpty ? null : rows.first['naps'];
    if (raw is! String) return null;
    try {
      final v = jsonDecode(raw);
      return v is List ? v : null;
    } catch (_) {
      return null;
    }
  }

  /// The two numbers a re-derive needs to keep a stored night on the clock it
  /// was lived on: the served row's sleep onset instant (ms) and the
  /// `sleep_onset_sec` clock it froze. Read with json_extract, so the bundle is
  /// never decoded on the calling isolate — a re-derive runs this for every
  /// day. Null when the day has no served row, the row is a skip marker, or
  /// the payload is malformed.
  static Future<({num? onsetMs, num? onsetClockSec})?> storedNightClock(
      String dayId) async {
    final db = await instance;
    if (!await hasJson1(db)) {
      final rows = await db.rawQuery(
        'SELECT payload_json, skipped FROM day_result '
        'WHERE day_id = ? AND algo_version <= ? '
        'ORDER BY algo_version DESC LIMIT 1',
        [dayId, _servedAlgoCeiling],
      );
      if (rows.isEmpty) return null;
      return storedNightClockOf(
        rows.first['payload_json'],
        skippedColumn: (rows.first['skipped'] as num?)?.toInt() == 1,
      );
    }
    // Nested CASE: json_extract raises on a malformed document and only CASE
    // branches are evaluated lazily.
    final rows = await db.rawQuery(
      'SELECT '
      "CASE WHEN json_valid(payload_json) THEN CASE WHEN "
      "json_type(payload_json, '\$.skipped') = 'true' THEN 1 ELSE 0 END "
      'ELSE 1 END AS bad, '
      "CASE WHEN json_valid(payload_json) THEN "
      "json_extract(payload_json, '\$.sleep.window.value.onset_ms') END "
      'AS onset_ms, '
      "CASE WHEN json_valid(payload_json) THEN "
      "json_extract(payload_json, '\$.scalars.sleep_onset_sec') END "
      'AS onset_clock, skipped '
      'FROM day_result WHERE day_id = ? AND algo_version <= ? '
      'ORDER BY algo_version DESC LIMIT 1',
      [dayId, _servedAlgoCeiling],
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    if (r['bad'] == 1 || (r['skipped'] as num?)?.toInt() == 1) return null;
    final onset = r['onset_ms'], clock = r['onset_clock'];
    return (
      onsetMs: onset is num ? onset : null,
      onsetClockSec: clock is num ? clock : null,
    );
  }

  /// The `readiness_absent_diag` diagnostic off [day]'s stored bundle — per
  /// input `{value, baseline_n}` plus the composite's own `note`. Produced on
  /// every day readiness comes back absent; null when [day] is null, has no
  /// stored bundle, or scored normally (no diag is written on a scored day).
  ///
  /// ONE reader, not two: this used to be a private copy inside
  /// `readiness_detail.dart` (the only place that read it); Home's "not
  /// scored" card needed the exact same lookup for the exact same reason, and
  /// a second copy is how the two screens' explanations drift apart.
  ///
  /// Best effort: a failed read is null, not a throw. It only explains an
  /// absence, so it must never take down the screen load that asked for it.
  static Future<Map<String, dynamic>?> readinessAbsentDiag(String? day) async {
    if (day == null) return null;
    try {
      final payload = (await dayResult(day))?['payload_json'];
      if (payload is! String || !payload.contains('"readiness_absent_diag"')) {
        return null;
      }
      final b = jsonDecode(payload);
      final diag = b is Map ? b['readiness_absent_diag'] : null;
      return diag is Map ? diag.cast<String, dynamic>() : null;
    } catch (_) {
      return null;
    }
  }

  /// The most recent day (highest day_id label), latest version, or null.
  static Future<Map<String, dynamic>?> latestDayResult() async {
    final rows = await recentDayResults(1);
    return rows.isEmpty ? null : rows.first;
  }

  /// The N most recent days (newest day_id first), each at its LATEST version.
  static Future<List<Map<String, dynamic>>> recentDayResults(int limit, {DatabaseExecutor? executor}) async {
    final db = executor ?? await instance;
    // For each day_id pick MAX(algo_version), then join back for the full row.
    final rows = await db.rawQuery(
      'SELECT r.* FROM day_result r '
      '$_servedNewestDaysJoin '
      'ORDER BY r.day_id DESC',
      [limit],
    );
    return [for (final r in rows) _withDate(r)];
  }

  /// The N most recent days at their served version — EVERY column except the
  /// two big JSON blobs. Newest day_id first.
  ///
  /// The payload-free half of [recentDayResults]. `SELECT r.*` drags
  /// `payload_json` (~88 KB a day) for every row, so a caller that only needs
  /// "which days, at what version, finalized or not" was moving tens of MB of
  /// Dart strings to read a few scalars — measured at ~35 MB for a 400-day
  /// health-export pass, before the caller then decoded and RETAINED a bundle
  /// per day (~298 MB RSS). Fetch the bundle for one day at a time with
  /// [dayResult] and let each one go.
  static Future<List<Map<String, dynamic>>> recentDayResultsMeta(
    int limit, {
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? await instance;
    final rows = await db.rawQuery(
      'SELECT r.day_id, r.algo_version, r.computed_at, r.finalized, '
      'r.skipped, r.partial, r.rhr, r.rmssd, r.readiness '
      'FROM day_result r '
      '$_servedNewestDaysJoin '
      'ORDER BY r.day_id DESC',
      [limit],
    );
    return [for (final r in rows) _withDate(r)];
  }

  /// The N most recent days at their served version, newest day_id first,
  /// each carrying `day_id`/`date` plus the numeric `scalars.<key>` value for
  /// every name in [keys] — extracted IN SQLite, so no payload crosses the
  /// platform channel and nothing is decoded on the calling isolate.
  ///
  /// For a caller that wants a handful of scalars across months of days.
  /// Doing it with [recentDayResults] moves ~88 KB of payload per day and then
  /// expands every compact curve back into per-sample maps on the UI isolate
  /// to read three numbers — the same work that, run over 90 bundles, was
  /// measured as a multi-second main-isolate hang.
  ///
  /// Every served day comes back. A day whose payload is malformed, lacks the
  /// key, or holds a non-number there gets null for that key — what decoding
  /// the bundle and reading `scalars[key] is num` gave.
  static Future<List<Map<String, dynamic>>> recentDayScalars(
    int limit,
    List<String> keys,
  ) async {
    // The names are spliced into the SQL as JSON paths and column aliases.
    final plain = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
    for (final k in keys) {
      if (!plain.hasMatch(k)) {
        throw ArgumentError.value(k, 'keys', 'not a plain scalar name');
      }
    }
    final db = await instance;
    if (!await hasJson1(db)) {
      final rows = await db.rawQuery(
        'SELECT r.day_id, r.payload_json FROM day_result r '
        '$_servedNewestDaysJoin ORDER BY r.day_id DESC',
        [limit],
      );
      // Off the UI isolate: a bundle carries its curves, and this is the
      // slow-phone path.
      final payloads = [for (final r in rows) r['payload_json']];
      final facts = await Isolate.run(
        () => [for (final p in payloads) dayScalarsOf(p, keys)],
      );
      return [
        for (var i = 0; i < rows.length; i++)
          _withDate({'day_id': rows[i]['day_id'], ...facts[i]}),
      ];
    }
    // Nested CASE rather than AND: json_type/json_extract RAISE on a malformed
    // document, and SQLite only promises lazy evaluation for CASE branches —
    // one corrupt bundle must null its own day, not fail the whole read.
    final cols = [
      for (final k in keys)
        'CASE WHEN json_valid(r.payload_json) THEN '
            "CASE WHEN json_type(r.payload_json, '\$.scalars.$k') "
            "IN ('integer', 'real') "
            "THEN json_extract(r.payload_json, '\$.scalars.$k') END "
            'END AS "$k"',
    ];
    final rows = await db.rawQuery(
      'SELECT r.day_id${cols.isEmpty ? '' : ', ${cols.join(', ')}'} '
      'FROM day_result r '
      '$_servedNewestDaysJoin '
      'ORDER BY r.day_id DESC',
      [limit],
    );
    return [for (final r in rows) _withDate(r)];
  }

  /// `{day_id -> served algo_version}` for every day, payload-free.
  ///
  /// One query instead of a `dayResult()` per day: a caller walking history to
  /// ask "what version is this day at" was doing an N+1 that pulled a full
  /// bundle each time to read one integer.
  static Future<Map<String, int>> dayResultVersions() async {
    final db = await instance;
    final rows = await db.rawQuery(
      'SELECT day_id, MAX(algo_version) AS v FROM day_result '
      'WHERE algo_version <= ? GROUP BY day_id',
      [_servedAlgoCeiling],
    );
    return {
      for (final r in rows)
        if (r['day_id'] is String && r['v'] is num)
          r['day_id'] as String: (r['v'] as num).toInt(),
    };
  }

  /// The stored sleep WINDOW for each of the [limit] most recent days, newest
  /// first, WITHOUT touching `payload_json`.
  ///
  /// `day_result.window_json` already holds the sleep window (a bare
  /// `SleepWindow.toJson()`, `{onset_ms, offset_ms, …}`) in its own column, so
  /// onset/offset are one small projected read — no bundle decode, no per-day
  /// round trip. Rows: `{day_id, window_json}`. [before] keeps only days
  /// strictly earlier than that day_id.
  static Future<List<Map<String, dynamic>>> sleepWindowRows(int limit,
      {String? before, DatabaseExecutor? executor}) async {
    final db = executor ?? await instance;
    // Stream the served versions newest first from the covering day/version
    // index. CROSS JOIN keeps that stream outside the row lookup, so SQLite
    // can stop after N non-skipped days instead of fetching and sorting every
    // day's row (whose skipped column sits after the large payload).
    // The limit MUST follow skipped: a newer skip must neither consume a slot
    // nor fall back to an older non-skipped version of the same day.
    return db.rawQuery(
      'SELECT r.day_id AS day_id, r.window_json AS window_json, '
      // Legacy v9 rows keep window_json = '{}' and carry the offset in the
      // payload; ship the payload only for those.
      "CASE WHEN r.window_json LIKE '%offset_ms%' THEN NULL "
      'ELSE r.payload_json END AS payload_json '
      'FROM ($_servedVersions ORDER BY day_id DESC) m '
      'CROSS JOIN day_result r $_servedOn '
      'WHERE r.skipped = 0 '
      '${before == null ? '' : 'AND m.day_id < ? '}'
      'ORDER BY m.day_id DESC LIMIT ?',
      [?before, limit],
    );
  }

  /// One day's stored `window_json` (see [sleepWindowRows]), or null.
  static Future<String?> sleepWindowJsonFor(String dayId,
      {DatabaseExecutor? executor}) async {
    final db = executor ?? await instance;
    final rows = await db.rawQuery(
      'SELECT r.window_json AS window_json '
      'FROM day_result r '
      '$_servedDayJoin '
      'WHERE r.skipped = 0 AND r.day_id = ? LIMIT 1',
      [dayId],
    );
    return rows.isEmpty ? null : rows.first['window_json'] as String?;
  }

  /// Every day_id that has a `day_result` row at its LATEST algo_version, newest
  /// first — WITHOUT touching `payload_json`.
  ///
  /// `recentDayResults()` does `SELECT r.*`, which drags the whole bundle
  /// (hr_curve / hypnogram / HRV series, tens of KB a day) across the isolate
  /// boundary. Screens that only need "which days exist" must use this instead:
  /// over a multi-year history the payload variant is hundreds of MB.
  static Future<List<String>> dayResultDayIdsDesc() async {
    final db = await instance;
    final rows = await db.rawQuery(
      'SELECT day_id FROM day_result WHERE algo_version <= ? '
      'GROUP BY day_id ORDER BY day_id DESC',
      [_servedAlgoCeiling],
    );
    return [
      for (final r in rows)
        if (r['day_id'] is String) r['day_id'] as String,
    ];
  }

  /// `v_hypnogram` for a phone without JSON1: every served day's sleep stage
  /// segments, read off the bundle in Dart (off the UI isolate), ordered the
  /// way the spreadsheet export orders them.
  static Future<List<Map<String, Object?>>> hypnogramRowsNoJson1() async {
    final db = await instance;
    final rows = <Map<String, Object?>>[];
    await _eachServedBundleBatch(db, (days, payloads) async {
      rows.addAll(await Isolate.run(() => [
            for (var i = 0; i < days.length; i++)
              ...hypnogramRowsOf(days[i], payloads[i]),
          ]));
    });
    final order = {for (var i = 0; i < rows.length; i++) rows[i]: i};
    num? start(Map<String, Object?> r) => r['start_ts'] is num ? r['start_ts'] as num : null;
    rows.sort((a, b) {
      final d = (a['date'] as String).compareTo(b['date'] as String);
      if (d != 0) return d;
      final x = start(a), y = start(b);
      if (x == null || y == null) {
        if (x == null && y != null) return -1;
        if (y == null && x != null) return 1;
      } else if (x != y) {
        return x.compareTo(y);
      }
      return order[a]!.compareTo(order[b]!);
    });
    return rows;
  }

  /// Day labels whose LATEST-version bundle records a real sleep total
  /// (`sleep.accounting.value.tst_sec` present). Extracted IN SQLite via
  /// json_extract, so only the scalar crosses the boundary — never the payload.
  static Future<Set<String>> daysWithSleepTst() async {
    final db = await instance;
    if (!await hasJson1(db)) {
      final out = <String>{};
      await _eachServedBundleBatch(db, (days, payloads) async {
        final has = await Isolate.run(
          () => [for (final p in payloads) hasSleepTst(p)],
        );
        for (var i = 0; i < days.length; i++) {
          if (has[i]) out.add(days[i]);
        }
      });
      return out;
    }
    final rows = await db.rawQuery(
      'SELECT r.day_id FROM day_result r '
      '$_servedDayJoin '
      // json_valid() first: json_extract() ERRORS on a malformed payload, and a
      // corrupt bundle must degrade to "no sleep that day", never take out the
      // whole Records screen.
      'WHERE json_valid(r.payload_json) '
      "AND json_extract(r.payload_json, '\$.sleep.accounting.value.tst_sec') "
      'IS NOT NULL',
    );
    return {
      for (final r in rows)
        if (r['day_id'] is String) r['day_id'] as String,
    };
  }

  /// Every day label ('YYYY-MM-DD') the lookback screen can actually RENDER —
  /// exactly the days [dayResult]/`_bundleForDate` would return a real bundle
  /// for, newest first. That is: the LATEST-`algo_version` `day_result` row per
  /// day that is NOT a derivation skip-marker. A day whose minute-detail was
  /// pruned still qualifies (its curves live in the persisted bundle payload,
  /// so it renders a summary); but a raw-only day (`decoded_onehz` with no
  /// derived row) and a skip-marker day both render EMPTY, so neither must
  /// bound navigation. Skips are excluded via the `skipped` column, which
  /// `_markDaySkipped` sets alongside the `{skipped:true}` payload.
  static Future<List<String>> availableDayIds({DatabaseExecutor? executor}) async {
    // Only the writer builds the index: a screen read may be on the reader
    // connection, which then uses it once it exists.
    if (executor == null) await _ensureDayResultServedIndex(await instance);
    final db = executor ?? await instance;
    // Latest version per day (matches [dayResult]), then drop skip-markers.
    final rows = await db.rawQuery(
      'SELECT r.day_id FROM day_result r '
      '$_servedDayJoin '
      'WHERE r.skipped = 0 '
      'ORDER BY r.day_id DESC',
    );
    return [
      for (final r in rows)
        if (r['day_id'] is String && (r['day_id'] as String).isNotEmpty)
          r['day_id'] as String,
    ];
  }

  /// The set of day_id labels that already have a REAL, COMPLETE result at
  /// [algoVersion]. Used by the raw-pruning guard to decide what's safe to
  /// prune - a day that only ever got a skip-marker (its derivation threw)
  /// or a partial row (headline scalars only; the offloaded second-half
  /// blocks failed/timed out) must NOT count as "derived" here, or its raw
  /// substrate gets pruned with no way left to ever fill in the missing
  /// data correctly.
  static Future<Set<String>> dayResultIds(int algoVersion) async {
    final db = await instance;
    await _ensureDayResultServedIndex(db);
    final rows = await db.query(
      'day_result',
      columns: ['day_id'],
      where: 'algo_version = ? AND skipped = 0 AND partial = 0',
      whereArgs: [algoVersion],
    );
    return {for (final r in rows) r['day_id'] as String};
  }

  /// Covering index for [availableDayIds] and [dayResultIds]. `skipped` and
  /// `partial` sit after `payload_json` in the row, so filtering on them
  /// without it follows every bundle's overflow chain (tens of MB over a
  /// long history) to return a list of day labels. Built on first use, off
  /// `openDatabase`, so that one-time walk never runs under the launch
  /// watchdog. A failure leaves the reads on the table, as before.
  static Future<void> _ensureDayResultServedIndex(Database db) async {
    try {
      final have = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?",
        ['idx_day_result_served'],
      );
      if (have.isNotEmpty) return;
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_day_result_served '
        'ON day_result(algo_version, day_id, skipped, partial)',
      );
    } catch (_) {}
  }

  /// Every stored input a derive of [dayId] reads, as one string, or null
  /// when the derive can depend on the wall clock (a session with no end,
  /// which activity review treats as running until now). The derivation
  /// engine hashes this with the profile, the algorithm version, the data
  /// edge and the baseline history, and skips a day whose hash has not moved
  /// since a derive that changed nothing it reads (see
  /// `DerivationEngine._dayInputFingerprint`).
  ///
  /// CONSERVATIVE BY CONSTRUCTION: windows are wider than any one the derive
  /// loads ([fromSec]..[toSec] is the night search through the nap buffer
  /// with a day of slack either side), whole small tables are read where the
  /// derive reads part of them, and the only columns left out are write
  /// stamps (`computed_at`, `updated_at`, `updated_ts`) and the device row's
  /// battery/last-seen readings, none of which a derive reads. Over-reading
  /// costs a derive that could have been skipped; under-reading would serve
  /// a stale day, so anything in doubt is in.
  static Future<String?> dayInputSignature({
    required String dayId,
    required String prevDayId,
    required String nextDayId,
    required int fromSec,
    required int toSec,
    required String? wearableDeviceId,
  }) async {
    final db = await instance;
    final out = StringBuffer();
    String rows(List<Map<String, Object?>> rs, {Set<String> drop = const {}}) {
      final keys = rs.isEmpty
          ? const <String>[]
          : (rs.first.keys.where((k) => !drop.contains(k)).toList()..sort());
      return jsonEncode([
        for (final r in rs) [for (final k in keys) r[k]],
      ]);
    }

    Future<void> add(String label, String sql,
        [List<Object?> args = const [], Set<String> drop = const {}]) async {
      out
        ..write(label)
        ..write('=')
        ..write(rows(await db.rawQuery(sql, args), drop: drop))
        ..write(';');
    }

    Future<bool> has(String table) async =>
        (await _objectType(db, table)) != null;

    final days = [prevDayId, dayId, nextDayId];
    const stamps = {'computed_at', 'updated_at', 'updated_ts'};
    final openSession = await db.rawQuery(
      'SELECT 1 FROM sessions WHERE end_ts IS NULL AND start_ts <= ? LIMIT 1',
      [toSec + 86400],
    );
    if (openSession.isNotEmpty) return null;

    final oneHzCols = {
      for (final c in await db.rawQuery('PRAGMA table_info(decoded_onehz)'))
        c['name'] as String,
    }..removeAll(const {'device_id', 'device_family', 'source'});
    await add(
      'onehz',
      'SELECT COUNT(*), TOTAL(rowid), MAX(rowid), '
          '${[for (final c in oneHzCols.toList()..sort()) 'TOTAL($c)'].join(', ')}, '
          'TOTAL(LENGTH(device_id)), TOTAL(LENGTH(device_family)), '
          'TOTAL(LENGTH(source)) '
          'FROM decoded_onehz WHERE rec_ts BETWEEN ? AND ?',
      [fromSec, toSec],
    );
    // The neutral path updates a second IN PLACE (per-field merge), which
    // can keep the count, the rowids and every column total ([60,180] ->
    // [120,120]); the triggers' per-bucket revision counters cannot.
    if (await has('input_rev')) {
      await add(
        'input_rev',
        'SELECT bucket, rev FROM input_rev WHERE bucket BETWEEN ? AND ? '
            'ORDER BY bucket',
        [fromSec ~/ 900, toSec ~/ 900],
      );
    }
    await add(
      'rr',
      'SELECT COUNT(*), TOTAL(rowid), MAX(rowid), TOTAL(rr_ms), '
          'TOTAL(rr_ts_ms), TOTAL(LENGTH(device_id)) '
          'FROM decoded_rr WHERE rec_ts BETWEEN ? AND ?',
      [fromSec, toSec],
    );
    // The wear and charge transitions are read back past the window (the
    // state already open at its start), so all of them count.
    await add(
      'band_events',
      'SELECT COUNT(*), TOTAL(rowid), MAX(rowid) FROM band_events '
          'WHERE (ts BETWEEN ? AND ?) OR event_id IN (?, ?, ?, ?)',
      [
        fromSec,
        toSec,
        proto.EventId.chargingOn,
        proto.EventId.chargingOff,
        proto.EventId.wristOn,
        proto.EventId.wristOff,
      ],
    );
    await add('live_coverage',
        'SELECT * FROM live_coverage WHERE day = ? ORDER BY rowid', [dayId]);
    await add(
      'sessions',
      'SELECT * FROM sessions WHERE start_ts BETWEEN ? AND ? ORDER BY id',
      [fromSec - 2 * 86400, toSec + 86400],
    );
    for (final t in const [
      'session_sensor',
      'session_score_mask',
      'signal_priority',
      'step_calibration',
      'activity_review_meta',
      'activity_review_days',
    ]) {
      if (await has(t)) {
        await add(t, 'SELECT * FROM $t ORDER BY rowid', const [], stamps);
      }
    }
    final marks = List.filled(days.length, '?').join(',');
    await add('sleep_override',
        'SELECT * FROM sleep_override WHERE day_id IN ($marks) ORDER BY day_id',
        days, stamps);
    if (await has('sleep_nap')) {
      await add(
        'sleep_nap',
        'SELECT * FROM sleep_nap WHERE day_id IN ($marks) '
            'OR (start_ts < ? AND end_ts > ?) ORDER BY rowid',
        [...days, toSec, fromSec],
        stamps,
      );
    }
    if (await has('activity_suggestions')) {
      await add(
        'activity_suggestions',
        'SELECT * FROM activity_suggestions WHERE day_id IN ($marks) '
            'OR (detection_start < ? AND detection_end > ?) ORDER BY id',
        [...days, toSec + 86400, fromSec - 86400],
        stamps,
      );
    }
    await add(
      'device',
      'SELECT * FROM device ORDER BY id',
      const [],
      {...stamps, 'last_seen', 'battery_pct', 'battery_ts', 'name'},
    );
    await add(
      'cursor',
      "SELECT name, value FROM sync_cursor WHERE name IN (?, ?) "
          "OR name LIKE 'wearable_enabled:%' ORDER BY name",
      ['active_wearable', kDecodedPrunedBeforeCursor],
    );
    await add(
      'device_coverage',
      'SELECT * FROM device_coverage WHERE end_ts > ? AND start_ts < ? '
          'ORDER BY rowid',
      [fromSec, toSec],
    );
    if (await has('vendor_sleep_epoch')) {
      await add(
        'vendor_sleep',
        'SELECT COUNT(*), TOTAL(rowid), MAX(rowid) FROM vendor_sleep_epoch '
            'WHERE night_onset_ts BETWEEN ? AND ?',
        [fromSec - 86400, toSec + 86400],
      );
    }
    if (wearableDeviceId != null) {
      // A wearable's substrate is read without a window (its whole HR
      // history sets its edge) and from the archive (rings bank replies
      // there), so all of that device's rows count.
      await add(
        'wearable_rows',
        'SELECT COUNT(*), TOTAL(rowid), MAX(rowid), TOTAL(hr) '
            'FROM decoded_onehz WHERE device_id = ?',
        [wearableDeviceId],
      );
      // Read off the tables, not the view: the view's hex is built from each
      // frame's bytes, which was text per frame per day for a length. A
      // stored blob's hex is exactly twice its bytes, and the columns keep the
      // view query's names (the signature orders values by them), so the
      // value — and every stored fingerprint — is the same as before.
      final legacyArchive = await has(_rawArchiveLegacy);
      await add(
        'wearable_archive',
        'SELECT COUNT(*) AS "COUNT(*)", '
            'MAX(captured_at) AS "MAX(captured_at)", '
            'TOTAL(captured_at) AS "TOTAL(captured_at)", '
            'TOTAL(n) AS "TOTAL(LENGTH(hex))" FROM ('
            'SELECT captured_at, CASE WHEN hex IS NOT NULL THEN LENGTH(hex) '
            'ELSE LENGTH(frame) * 2 END AS n FROM $rawArchiveTable '
            'WHERE device_id = ?'
            '${legacyArchive ? ' UNION ALL SELECT captured_at, LENGTH(hex) '
                'FROM $_rawArchiveLegacy WHERE device_id = ?' : ''})',
        [wearableDeviceId, if (legacyArchive) wearableDeviceId],
      );
      // Its own daily step count is the day's steps when it counted more
      // ([deviceDaySteps]), and a sync can bring a new count with no new HR.
      await add(
        'wearable_steps',
        "SELECT ts_ms, value FROM observation WHERE device_id = ? "
            "AND date = ? AND key = 'steps' ORDER BY ts_ms",
        [wearableDeviceId, dayId],
      );
    }
    await add(
      'baselines',
      "SELECT key, payload_json FROM baselines "
          "WHERE key IN ('sleep_user_profile', 'movement_floor') ORDER BY key",
    );
    await add(
      'freshness',
      'SELECT key, payload_json FROM compute_freshness WHERE key = ?',
      ['quiet_repass:$dayId'],
    );
    // The day's own rows and its neighbours' — read back by the carry-forward
    // guards, tonight's sleep and activity review. Hashed, not inlined.
    final results = await db.rawQuery(
      'SELECT day_id, algo_version, finalized, partial, skipped, rhr, rmssd, '
      'readiness, window_json, payload_json FROM day_result '
      'WHERE day_id IN ($marks) ORDER BY day_id, algo_version',
      days,
    );
    out.write('day_result=');
    for (final r in results) {
      final payload = r['payload_json'];
      out
        ..write([
          for (final k in const [
            'day_id', 'algo_version', 'finalized', 'partial', 'skipped',
            'rhr', 'rmssd', 'readiness', 'window_json',
          ])
            r[k],
        ].join(','))
        ..write(',')
        ..write(payload is String
            ? sha1.convert(utf8.encode(payload)).toString()
            : 'null')
        ..write('|');
    }
    out.write(';');
    await add(
      'candidates',
      'SELECT day_id, algo_version, payload_json FROM sleep_session_candidates '
          'WHERE day_id = ? ORDER BY algo_version',
      [dayId],
    );
    out
      ..write('windows=')
      ..write(rows(await sleepWindowRows(60)))
      ..write(';');
    return out.toString();
  }

  /// The input fingerprint the last derive of [dayId] stored, when that
  /// derive changed nothing it reads — see `DerivationEngine`'s skip.
  static Future<String?> deriveFingerprint(String dayId) async {
    final db = await instance;
    final r = await db.query(_deriveFingerprintTable,
        columns: ['fp'], where: 'day_id = ?', whereArgs: [dayId], limit: 1);
    return r.isEmpty ? null : r.first['fp'] as String?;
  }

  /// Store (or, with null, clear) [dayId]'s fingerprint. Rows two months
  /// older than [dayId] go with it: only days still re-deriving are ever
  /// looked up. Measured from the day, not the wall clock, so a backfill of
  /// old days does not delete its own rows.
  static Future<void> putDeriveFingerprint(String dayId, String? fp) async {
    final db = await instance;
    await db.transaction((txn) async {
      if (fp == null) {
        await txn.delete(_deriveFingerprintTable,
            where: 'day_id = ?', whereArgs: [dayId]);
        return;
      }
      await txn.insert(_deriveFingerprintTable, {'day_id': dayId, 'fp': fp},
          conflictAlgorithm: ConflictAlgorithm.replace);
      final t = DateTime.tryParse(dayId);
      if (t != null) {
        await txn.delete(_deriveFingerprintTable,
            where: 'day_id < ?',
            whereArgs: [dayLabelOf(DateTime(t.year, t.month - 2, t.day))]);
      }
    });
  }

  static const String _deriveFingerprintTable = 'derive_fingerprint';

  /// One row per day: the fingerprint above. Recomputable bookkeeping —
  /// losing it costs one derive per day — so additive on the open pass with
  /// no version bump, like the other repair-path tables.
  static Future<void> _createDeriveFingerprint(Database db) async {
    await db.execute(
      'CREATE TABLE IF NOT EXISTS $_deriveFingerprintTable '
      '(day_id TEXT PRIMARY KEY, fp TEXT NOT NULL)',
    );
  }

  /// The set of day_id labels that are FINALIZED at [algoVersion] (locked). A
  /// finalized day is never recomputed even on a version bump.
  ///
  /// An imported snapshot never locks: importers finalize a date the band has
  /// no rows for yet, and band rows for it arriving later must still derive
  /// and replace the snapshot ([isMeasuredDayRow]). Every caller intersects
  /// this with days that have raw, so a raw-less import is still left alone.
  ///
  /// Read off [_dayResultFinalizedIndex] once [_ensureDayResultImportedFlag]
  /// has filled `day_result.imported`. The LIKE it replaces read every
  /// finalized day's whole bundle — and `finalized` itself sits after
  /// `payload_json` in the row, so even the plain column test walked each
  /// bundle's overflow pages — several times per derive pass.
  static Future<Set<String>> finalizedDayIds(int algoVersion) async {
    final db = await instance;
    final indexed = await _ensureDayResultImportedFlag(db);
    final rows = await db.query(
      'day_result',
      columns: ['day_id'],
      where: indexed
          ? 'algo_version = ? AND finalized = 1 AND imported = 0'
          : 'algo_version = ? AND finalized = 1 '
              'AND payload_json NOT LIKE $_importedPayloadLike',
      whereArgs: [algoVersion],
    );
    return {for (final r in rows) r['day_id'] as String};
  }

  /// The one test for "this bundle is an imported snapshot". The `imported`
  /// column is computed from it by trigger, so the column and the old scan
  /// cannot disagree about a row.
  static const String _importedPayloadLike = "'%\"imported\":true%'";

  /// A day this device finalized ITSELF, which a restore must not overwrite.
  /// Importers finalize too, but an imported snapshot is always replaceable
  /// ([isMeasuredDayRow]). The LIKE, not the `imported` column: a restore can
  /// run before that column is backfilled.
  static const String _ownFinalizedSql =
      'finalized = 1 AND payload_json NOT LIKE $_importedPayloadLike';

  /// Covering index for [finalizedDayIds]. Created only once every existing
  /// row's `imported` is filled, so its presence is also the "backfill done"
  /// marker: a database restored from a file without it backfills again.
  static const String _dayResultFinalizedIndex = 'idx_day_result_finalized';

  /// `day_result.imported` and the triggers that keep it equal to
  /// [_importedPayloadLike] on every insert and payload update — whichever
  /// path writes the row (derive, import, restore merge, raw SQL). Cheap and
  /// idempotent: ADD COLUMN with a constant default rewrites nothing, so this
  /// is safe on the every-open repair path. The backfill of existing rows is
  /// NOT here; see [_ensureDayResultImportedFlag].
  static Future<void> _ensureDayResultImportedColumn(Database db) async {
    if ((await _columnsOf(db, 'day_result')).isEmpty) return;
    await _addColumnIfMissing(
      db, 'day_result', 'imported', 'INTEGER NOT NULL DEFAULT 0',
    );
    await db.execute(
      'CREATE TRIGGER IF NOT EXISTS trg_day_result_imported_ins '
      'AFTER INSERT ON day_result BEGIN '
      'UPDATE day_result '
      'SET imported = (NEW.payload_json LIKE $_importedPayloadLike) '
      'WHERE rowid = NEW.rowid; END',
    );
    await db.execute(
      'CREATE TRIGGER IF NOT EXISTS trg_day_result_imported_upd '
      'AFTER UPDATE OF payload_json ON day_result BEGIN '
      'UPDATE day_result '
      'SET imported = (NEW.payload_json LIKE $_importedPayloadLike) '
      'WHERE rowid = NEW.rowid; END',
    );
  }

  /// True once `day_result.imported` is trustworthy for every row and
  /// [_dayResultFinalizedIndex] exists. The first call on a database that
  /// predates the column fills it in pages of 200 rows, each its own short
  /// statement, then builds the index — off `openDatabase`, so a long history
  /// never runs it under the launch watchdog. Rows written meanwhile are
  /// already right (the triggers), and re-filling one recomputes the same
  /// value, so a concurrent derive cannot race it. Any failure leaves the
  /// index absent and the caller on the old scan; the next call resumes.
  static Future<bool> _ensureDayResultImportedFlag(Database db) async {
    if (await _dayResultImportedFlagReady(db)) return true;
    try {
      if (!(await _columnsOf(db, 'day_result')).contains('imported')) {
        await _ensureDayResultImportedColumn(db);
      }
      var after = 0;
      while (true) {
        final page = await db.rawQuery(
          'SELECT rowid AS r FROM day_result WHERE rowid > ? '
          'ORDER BY rowid LIMIT 200',
          [after],
        );
        if (page.isEmpty) break;
        final hi = (page.last['r'] as num).toInt();
        await db.rawUpdate(
          'UPDATE day_result '
          'SET imported = (payload_json LIKE $_importedPayloadLike) '
          'WHERE rowid > ? AND rowid <= ?',
          [after, hi],
        );
        after = hi;
      }
      await db.execute(
        'CREATE INDEX IF NOT EXISTS $_dayResultFinalizedIndex '
        'ON day_result(algo_version, finalized, imported, day_id)',
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// True when [_ensureDayResultImportedFlag] has finished: a cheap check
  /// that never backfills, for callers that may be inside a transaction.
  static Future<bool> _dayResultImportedFlagReady(DatabaseExecutor db) async =>
      (await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?",
        [_dayResultFinalizedIndex],
      ))
          .isNotEmpty;

  /// Normalize a day_result row to also carry a `date` key (== day_id) so legacy
  /// readers that keyed on `date` keep working.
  static Map<String, dynamic> _withDate(Map<String, dynamic> row) {
    final m = Map<String, dynamic>.from(row);
    m['date'] = m['day_id'];
    return m;
  }

  /// Write a consistent, compacted snapshot of the DB to a temp file for export.
  /// Uses `VACUUM INTO` (NOT a raw file copy) so the snapshot is transactionally
  /// consistent — a plain copy of a live SQLite file can produce torn pages
  /// (a corrupt export). VACUUM INTO also defragments, so the file is small.
  /// SQLite older than 3.27 has no VACUUM INTO (Android 8-10: the framework
  /// ships 3.18/3.22 and sqflite uses it), so there the copy is built table by
  /// table through [attachCopy] instead, inside one read transaction.
  ///
  /// [includeSubstrateArchive] false empties `substrate_archive` in the COPY
  /// (never the live database). Automatic backups pass false: they keep five
  /// rotating copies, and the archive is already deflated, so gzip cannot
  /// shrink it — a year of history would cost its full size five times over.
  /// A manual export keeps it, which is the lossless copy the user asked for.
  ///
  /// [includePrefs] carries settings in export-only tables. Telemetry and
  /// support exports pass false to keep settings and key signals private.
  ///
  /// [into] puts the copy somewhere other than the temp root; the manual
  /// export uses its own folder so it can prune its old copies without
  /// touching snapshots other features are still working on.
  static Future<String> exportCopy({
    bool includeSubstrateArchive = true,
    bool includePrefs = true,
    Directory? into,
  }) => withStorageOperation(() => _exportCopy(
        includeSubstrateArchive: includeSubstrateArchive,
        includePrefs: includePrefs,
        into: into,
      ));

  static Future<String> _exportCopy({
    bool includeSubstrateArchive = true,
    bool includePrefs = true,
    Directory? into,
  }) async {
    final db = await instance;
    final tmp = into ?? await getTemporaryDirectory();
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final dest = p.join(tmp.path, 'openstrap_export_$stamp.db');
    final f = File(dest);
    if (await f.exists()) await f.delete(); // VACUUM INTO requires a fresh path
    Database? copy;
    try {
      var archiveCopied = true;
      if (!debugForceAttachExport && await _vacuumIntoSupported(db)) {
        await db.execute('VACUUM INTO ?', [dest]);
      } else {
        // Leave the archive out at copy time: copying it only to delete it
        // and VACUUM again needs roughly three times its size in free space,
        // which fails every backup on a nearly full phone.
        await attachCopy(
            db.path,
            dest,
            (_, table) async =>
                !includeSubstrateArchive && table == SubstrateArchive.table
                    ? null
                    : (!includePrefs && table == 'sync_cursor'
                        ? "WHERE name NOT IN ('$alarmSnapshot', '$alarmPendingMirror', '$_kAlarmDeletedWeekdaysCursor') "
                            "AND name NOT LIKE '$_kAlarmDeletedPrefix%'"
                        : ''));
        archiveCopied = includeSubstrateArchive;
      }
      if ((!includeSubstrateArchive && archiveCopied) || !includePrefs) {
        copy = await openDatabase(dest, singleInstance: false);
        if (debugFailExportStrip) throw StateError('test: strip failed');
        if (!includeSubstrateArchive && archiveCopied) {
          await copy.delete(SubstrateArchive.table);
        }
        if (!includePrefs) {
          await copy.delete(
            'sync_cursor',
            where: 'name IN (?, ?, ?) OR name LIKE ?',
            whereArgs: [
              alarmSnapshot,
              alarmPendingMirror,
              _kAlarmDeletedWeekdaysCursor,
              '$_kAlarmDeletedPrefix%',
            ],
          );
        }
        await copy.execute('VACUUM');
        await copy.close();
        copy = null;
      }
      if (includePrefs) await writeBackupPrefs(dest);
    } catch (_) {
      // The caller never learns the path of a failed copy, so nobody else
      // could ever delete it: a full copy of the database left in temp.
      try {
        await copy?.close();
      } catch (_) {}
      try {
        await deleteDatabase(dest);
      } catch (_) {}
      rethrow;
    }
    return dest;
  }

  /// Test seam: fail [exportCopy] after the copy exists, before it is cleaned.
  @visibleForTesting
  static bool debugFailExportStrip = false;

  /// Test seam: take the pre-3.27 [attachCopy] path even on a newer SQLite.
  @visibleForTesting
  static bool debugForceAttachExport = false;

  static bool? _vacuumInto;

  static Future<bool> _vacuumIntoSupported(Database db) async {
    final cached = _vacuumInto;
    if (cached != null) return cached;
    final v = await db.rawQuery('SELECT sqlite_version() AS v');
    return _vacuumInto = sqliteHasVacuumInto(v.first['v'] as String);
  }

  /// Whether SQLite [version] ("3.22.0") parses `VACUUM INTO` (3.27.0+).
  @visibleForTesting
  static bool sqliteHasVacuumInto(String version) {
    final parts = [
      for (final x in version.trim().split('.')) int.tryParse(x) ?? 0,
    ];
    final major = parts.isNotEmpty ? parts[0] : 0;
    final minor = parts.length > 1 ? parts[1] : 0;
    return major > 3 || (major == 3 && minor >= 27);
  }

  /// The database file plus its `-wal`: what the user's storage settings
  /// show it costing. After a VACUUM in WAL mode the WAL can be as big as the
  /// file until a checkpoint truncates it.
  static Future<int> databaseBytesOnDisk() async {
    final path = p.join(await getDatabasesPath(), dbName);
    var total = 0;
    for (final f in [File(path), File('$path-wal')]) {
      if (await f.exists()) total += await f.length();
    }
    return total;
  }

  /// Rewrite the file without its free pages, then hand the WAL's copy of
  /// that rewrite back to the filesystem. The caller gates it (free space,
  /// nothing else in flight); see [vacuumIfBloated] for why this is a one-off
  /// VACUUM and not `auto_vacuum`. The checkpoint is a `rawQuery`: the PRAGMA
  /// returns a row, which `execute` refuses on iOS's sqflite.
  ///
  /// True when the WAL was truncated too. A reader still holding a snapshot
  /// does not make the checkpoint throw: it returns busy = 1 in its first
  /// column and leaves the WAL as it was, so the row is read, and tried once
  /// more after a moment.
  static Future<bool> vacuumAndCheckpoint() =>
      withStorageOperation(_vacuumAndCheckpoint);

  static Future<bool> _vacuumAndCheckpoint() async {
    final db = await instance;
    await _resetRedriveResume();
    await db.execute('VACUUM');
    // VACUUM renumbers every btree root page; see [vacuumIfBloated].
    await CoachDb.close();
    for (var attempt = 0; attempt < 2; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      if (checkpointCompleted(
          await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)'))) {
        return true;
      }
    }
    return false;
  }

  /// Whether a `PRAGMA wal_checkpoint` result row says it finished: its first
  /// column is 1 when the checkpoint was blocked.
  @visibleForTesting
  static bool checkpointCompleted(List<Map<String, Object?>> rows) =>
      rows.isEmpty || rows.first.values.first != 1;

  static Future<int> databaseFileBytes() async {
    final dir = await getDatabasesPath();
    final path = p.join(dir, dbName);
    final f = File(path);
    if (!await f.exists()) return 0;
    return await f.length();
  }

  /// The half-open LOCAL window `[startSec, endSec)` covering day [dayId].
  ///
  /// `endSec` is the NEXT local midnight, NOT `startSec + 86400`: a local
  /// calendar day is 23 h on spring-forward and 25 h on fall-back. With the
  /// flat +86400 this returned a window that overran into the next day's first
  /// hour (deleteDays silently deleted the following day's first hour of
  /// decoded_onehz / sessions / band_* / events) or fell an hour short
  /// (fall-back left the last hour behind, and the export dropped it). Shared
  /// with the UI/coach via day_label.dart so every layer agrees.
  static (int, int) _localDayWindow(String dayId) {
    final lo = localDayStartSec(dayId);
    final hi = localDayEndSec(dayId);
    if (lo == null || hi == null) {
      throw ArgumentError.value(dayId, 'dayId', 'not a YYYY-MM-DD day label');
    }
    return (lo, hi);
  }

  static Future<String> exportDaysDb(Set<String> dayIds) async {
    final sorted = dayIds.toList()..sort();
    if (sorted.isEmpty) {
      throw ArgumentError('No days selected');
    }
    final src = await instance;
    final tmp = await getTemporaryDirectory();
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final dest = p.join(tmp.path, 'openstrap_days_$stamp.db');
    await deleteDatabase(dest);
    final out = await openDatabase(
      dest,
      // `version:` is MANDATORY here. Without it sqflite throws
      // ArgumentError('onCreate must be null if no version is specified')
      // before opening anything — so this whole export path (Profile → Data
      // history → Export) had never once produced a file.
      version: schemaVersion,
      onCreate: (db, _) async {
        await _createSamples(db);
        await _createDecodedStore(db);
        await _createSubstrateArchive(db);
        await db.execute('CREATE INDEX idx_samples_ts ON samples(ts)');
        await _createEvents(db);
        await _createBandSignals(db);
        await _createDerived(db);
        await _createDayResult(db);
        await _createUserTables(db);
        await _createSyncState(db);
        await _createSyncCursor(db);
        await _createComputeState(db);
        await _createPrimitiveArtifacts(db);
        await _createLiveCoverage(db);
        await _createSleepNap(db);
        await ActivityStore.create(db);
      },
      // Same additive repair the live DB runs on every open, so the export's
      // tables carry every column the source rows do (sessions.avg_hr etc.).
      onOpen: _repairOpenSchema,
    );

    // Every source read on the export path is PAGED on rowid. A day-ranged
    // `SELECT *` over `decoded_onehz` is 86,400 rows, and sqflite materialises
    // a whole result set as Java objects before any of it reaches Dart — the
    // same platform-heap exhaustion that OOMed the import path. Keyset, not
    // OFFSET, so paging stays linear.
    const exportPageSize = 2000;
    const rowidKey = '_rowid';

    /// Streams `table` (optionally filtered) into [out] one page at a time.
    /// The `$rowidKey` cursor column is read off the raw page here and
    /// stripped before the rows are written.
    ///
    /// [bounded]: for the big raw tables, whose filtered column is indexed.
    /// Looks the range's rowid bounds up first so the walk does not cover the
    /// whole table once per exported day.
    ///
    /// PAGING COLUMN: rowid, not the filtered column, so one helper serves
    /// every table regardless of what it is filtered on. That means a filtered
    /// page walks the rowid chain and tests the predicate per row rather than
    /// driving off the `rec_ts`/`ts` index. It stays cheap because both factors
    /// are small: `decoded_onehz` is bounded by `rawRetentionDays` (days, not
    /// years — it is pruned behind the data edge), and the never-pruned tables
    /// paged per day here are hundreds to thousands of rows. Measured on a real
    /// 435k-row ledger the worst case — the exhaustion page that scans to the
    /// end of the table — is ~10 ms. Revisit only if retention grows a lot;
    /// per-table cursors would need a composite `(ts, rowid)` key for the
    /// non-unique columns, which is not worth the complexity today.
    Future<void> copyPaged(
      String table, {
      String? where,
      List<Object?> whereArgs = const [],
      bool bounded = false,
    }) async {
      var lastRowid = 0;
      var clause = where == null ? '' : 'AND ($where) ';
      if (bounded) {
        final b = (await src.rawQuery(
          'SELECT MIN(rowid) AS lo, MAX(rowid) AS hi FROM $table WHERE $where',
          whereArgs,
        ))
            .first;
        if (b['lo'] == null) return;
        lastRowid = (b['lo'] as int) - 1;
        clause = 'AND rowid <= ${b['hi']} $clause';
      }
      while (true) {
        final page = await src.rawQuery(
          'SELECT rowid AS $rowidKey, * FROM $table '
          'WHERE rowid > ? $clause'
          'ORDER BY rowid ASC LIMIT ?',
          [lastRowid, ...whereArgs, exportPageSize],
        );
        if (page.isEmpty) return;
        final clean = [
          for (final row in page)
            <String, Object?>{
              for (final e in row.entries)
                if (e.key != rowidKey) e.key: e.value,
            },
        ];
        await out.transaction((txn) async {
          final batch = txn.batch();
          for (final row in clean) {
            batch.insert(
              table,
              row,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          await batch.commit(noResult: true);
        });
        lastRowid = (page.last[rowidKey] as num).toInt();
        if (page.length < exportPageSize) return;
      }
    }

    Future<void> copyRows(
      String table, {
      String? where,
      List<Object?> whereArgs = const [],
      bool bounded = false,
    }) => copyPaged(
          table,
          where: where,
          whereArgs: whereArgs,
          bounded: bounded,
        );

    Future<void> copyRawRange(int startSec, int endSec) async {
      // Both decoded tables are copied on their own ranges. R-R is NOT pulled
      // through its 1 Hz parents: gen4 R10-lite history banks beats with no
      // parent row, and those seconds would never be exported.
      await copyRows(
        'decoded_onehz',
        where: 'rec_ts >= ? AND rec_ts < ?',
        whereArgs: [startSec, endSec],
        bounded: true,
      );
      // By hour, on decoded_rr's rec_ts index: a rowid walk filtered on
      // rec_ts would scan the whole table once per exported day, and an hour
      // is a few thousand beats at most — a bounded page without a cursor.
      for (var from = startSec; from < endSec; from += 3600) {
        final to = from + 3600 < endSec ? from + 3600 : endSec;
        final rr = await src.rawQuery(
          'SELECT * FROM decoded_rr WHERE rec_ts >= ? AND rec_ts < ?',
          [from, to],
        );
        if (rr.isEmpty) continue;
        await out.transaction((txn) async {
          final batch = txn.batch();
          for (final row in rr) {
            batch.insert(
              'decoded_rr',
              row,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          await batch.commit(noResult: true);
        });
      }
      await copyRows(
        'samples',
        where: 'ts >= ? AND ts < ?',
        whereArgs: [startSec, endSec],
        bounded: true,
      );
      await copyRows(
        'events',
        where: 'ts >= ? AND ts < ?',
        whereArgs: [startSec, endSec],
        bounded: true,
      );
      await copyRows(
        'band_events',
        where: 'ts >= ? AND ts < ?',
        whereArgs: [startSec, endSec],
        bounded: true,
      );
      await copyRows(
        'band_battery',
        where: 'ts >= ? AND ts < ?',
        whereArgs: [startSec, endSec],
      );
      await copyRows(
        'sessions',
        where: 'start_ts >= ? AND start_ts < ?',
        whereArgs: [startSec, endSec],
      );
      // The sessions' children, the same set deleteDays removes with them:
      // a restored run without its route, splits or sets is half a record.
      for (final child in const [
        'workout_route',
        'workout_split',
        'strength_set',
        'session_sensor',
        'external_hr',
      ]) {
        await copyRows(
          child,
          where: 'session_id IN '
              '(SELECT id FROM sessions WHERE start_ts >= ? AND start_ts < ?)',
          whereArgs: [startSec, endSec],
        );
      }
      await copyRows(
        'external_hr',
        where: 'ts >= ? AND ts < ?',
        whereArgs: [startSec, endSec],
      );
      await copyRows(
        'vendor_sleep_epoch',
        where: _vendorNightInWindowSql,
        whereArgs: [endSec, endSec, startSec, endSec],
      );
      // Same midnight rule as deleteDays (shared predicate _hyroxInWindowSql):
      // a race is exported for a day when it starts that day OR one of its
      // segments starts that day or overlaps it, and always whole.
      await copyRows(
        'hyrox_session',
        where: 'id IN $_hyroxInWindowSql',
        whereArgs: [startSec, endSec, endSec, startSec, startSec, startSec, startSec],
      );
      await copyRows(
        'hyrox_segment',
        where: 'session_id IN $_hyroxInWindowSql',
        whereArgs: [startSec, endSec, endSec, startSec, startSec, startSec, startSec],
      );
      // Same midnight rule as deleteDays (shared _triathlonInWindowSql).
      await copyRows(
        'triathlon_session',
        where: 'id IN $_triathlonInWindowSql',
        whereArgs: [startSec, endSec, endSec, startSec, startSec, startSec, startSec],
      );
      await copyRows(
        'triathlon_segment',
        where: 'session_id IN $_triathlonInWindowSql',
        whereArgs: [startSec, endSec, endSec, startSec, startSec, startSec, startSec],
      );
      await copyRows(
        'live_coverage',
        where: 'end_ts > ? AND start_ts < ?',
        whereArgs: [startSec, endSec],
      );
      // ownership for the window, same overlap predicate deleteDays cuts with.
      // without it a restored day re-derives with no owner and mixes devices.
      // clipped to the window, like deleteDays cuts: a whole overlapping
      // interval would hand a neighbouring day's ownership back on restore.
      // longest-reaching last: clipped starts can collide on the PK and
      // replace keeps the last row written.
      final cov = await src.query('device_coverage',
          where: 'end_ts > ? AND start_ts < ?',
          whereArgs: [startSec, endSec],
          orderBy: 'end_ts ASC');
      await out.transaction((txn) async {
        for (final r in cov) {
          final s0 = r['start_ts'] as int, e0 = r['end_ts'] as int;
          await txn.insert(
            'device_coverage',
            {
              'device_id': r['device_id'],
              'signal': r['signal'],
              'start_ts': s0 < startSec ? startSec : s0,
              'end_ts': e0 > endSec ? endSec : e0,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      });
    }

    // A half-written export is never handed back, and never left open.
    try {
      for (final dayId in sorted) {
        final (startSec, endSec) = _localDayWindow(dayId);
        await copyRawRange(startSec, endSec);
        await copyRows('day_result', where: 'day_id = ?', whereArgs: [dayId]);
        for (final table in ['sleep_nap', 'activity_suggestions', 'activity_review_days']) {
          await copyRows(table, where: 'day_id = ?', whereArgs: [dayId]);
        }
        await copyRows('metric_series', where: 'date = ?', whereArgs: [dayId]);
        await copyRows(
          'metric_series_version',
          where: 'date = ?',
          whereArgs: [dayId],
        );
        await copyRows('metric_method', where: 'date = ?', whereArgs: [dayId]);
        // A wearable's own daily step count is a derive input
        // ([deviceDaySteps]); without it the exported day re-derives with
        // a different total. Only that row, not the rest of the device's
        // observations.
        await copyRows('observation',
            where: "date = ? AND key = 'steps' AND device_id IS NOT NULL",
            whereArgs: [dayId]);
        await copyRows('journal', where: 'date = ?', whereArgs: [dayId]);
        await copyRows('journal_metric', where: 'date = ?', whereArgs: [dayId]);
        await copyRows('cycle_log', where: 'date = ?', whereArgs: [dayId]);
        // deleteDays removes these too, so the export has to carry them.
        await copyRows('cycle_symptom', where: 'date = ?', whereArgs: [dayId]);
        await copyRows('stress_note', where: 'date = ?', whereArgs: [dayId]);
        await copyRows('workout_suggestions',
            where: 'date = ?', whereArgs: [dayId]);
        await copyRows('sleep_override',
            where: 'day_id = ?', whereArgs: [dayId]);
        await copyRows('notifications', where: 'date = ?', whereArgs: [dayId]);
        await copyRows(
          'sleep_session_candidates',
          where: 'day_id = ?',
          whereArgs: [dayId],
        );
        await copyRows(
          'wake_day_features',
          where: 'day_id = ?',
          whereArgs: [dayId],
        );
      }
      // Custom journal field definitions are not day-scoped, so they ride along
      // whole. Without them an exported day carries numbers under keys like
      // `custom_magnesium` with no label, no unit and no idea what scale they
      // are on — the values survive the export and their meaning does not.
      await copyRows('journal_field_def');
      await copyRows('activity_review_meta');
      // An old day's substrate lives in the archive, not the live tables:
      // exported as archive buckets cut to exactly these days, still
      // compressed, and merged by the ordinary restore on import.
      await SubstrateArchive.copyArchiveInto(src, out, [
        for (final dayId in sorted) _localDayWindow(dayId),
      ]);
    } catch (_) {
      await out.close();
      await deleteDatabase(dest);
      rethrow;
    }
    await out.close();
    return dest;
  }

  /// Drops what a derive wrote for [dayIds] and nothing the user or a device
  /// wrote: for a day whose only source was just switched off, so a re-derive
  /// that finds nothing leaves nothing behind.
  static Future<void> clearDerivedDays(Set<String> dayIds) async {
    final sorted = dayIds.toList()..sort();
    if (sorted.isEmpty) return;
    final db = await instance;
    await db.transaction((txn) async {
      for (final (table, column) in const [
        ('day_result', 'day_id'),
        ('metric_series', 'date'),
        ('metric_series_version', 'date'),
        ('metric_method', 'date'),
        ('sleep_session_candidates', 'day_id'),
        ('wake_day_features', 'day_id'),
      ]) {
        for (final chunk in _sqlVarChunks(sorted)) {
          await txn.rawDelete(
            'DELETE FROM $table WHERE $column IN '
            '(${List.filled(chunk.length, '?').join(',')})',
            chunk,
          );
        }
      }
    });
  }

  static Future<int> deleteDays(Set<String> dayIds) async {
    final sorted = dayIds.toList()..sort();
    if (sorted.isEmpty) return 0;
    final db = await instance;
    int deleted = 0;
    Future<void> deleteByIn(
      Transaction txn,
      String table,
      String column,
      List<String> values,
    ) async {
      // Chunked: "select all" on a multi-year history binds one day label per
      // parameter, which would blow SQLITE_MAX_VARIABLE_NUMBER.
      for (final chunk in _sqlVarChunks(values)) {
        final placeholders = List.filled(chunk.length, '?').join(',');
        deleted += await txn.rawDelete(
          'DELETE FROM $table WHERE $column IN ($placeholders)',
          chunk,
        );
      }
    }

    await db.transaction((txn) async {
      // Scratch prefixes can include an evening owned by another day label.
      // Clear every copy atomically with deletion so deleted raw stays deleted.
      await _rotateStoreIdentity(txn);
      // `raw_archive` frames are kept, but a later archive re-drive must not
      // decode them back into a day the user deleted: record the windows.
      final prevRow = await txn.query('compute_freshness',
          where: 'key = ?', whereArgs: [kRedriveExcludedKey], limit: 1);
      // An unreadable earlier list is replaced, not fatal: the deletion
      // itself must still go through.
      final excluded = _mergeWindows([
        ...?(prevRow.isEmpty
            ? null
            : _parseWindows(prevRow.first['payload_json'])),
        for (final dayId in sorted) _localDayWindow(dayId),
      ]);
      await txn.insert('compute_freshness', {
        'key': kRedriveExcludedKey,
        'payload_json': jsonEncode([
          for (final w in excluded) [w.$1, w.$2],
        ]),
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      // The archived copy of these seconds goes too — "delete this day" is a
      // privacy action, and the archive holds the same data, compressed.
      deleted += await SubstrateArchive.deleteRanges(txn, [
        for (final dayId in sorted) _localDayWindow(dayId),
      ]);
      for (final dayId in sorted) {
        final (startSec, endSec) = _localDayWindow(dayId);
        deleted += await txn.delete(
          'decoded_rr',
          where: 'rec_ts >= ? AND rec_ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'decoded_onehz',
          where: 'rec_ts >= ? AND rec_ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'samples',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'events',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'band_events',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.delete(
          'band_battery',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        // A wearable's own daily step count is a derive input now
        // ([deviceDaySteps]): deleting the day deletes it.
        deleted += await txn.delete(
          'observation',
          where: "date = ? AND key = 'steps' AND device_id IS NOT NULL",
          whereArgs: [dayId],
        );
        // CASCADE the GPS route and the typed sets BEFORE their session row
        // disappears — otherwise the join key is gone and every lat/lng point
        // of a deleted run (and every logged set) stays on disk forever. Must
        // run first: once `sessions` is deleted the subquery is empty and the
        // children are unreachable.
        for (final child in const [
          'workout_route',
          'workout_split',
          'strength_set',
          'session_sensor',
          'external_hr',
        ]) {
          deleted += await txn.rawDelete(
            'DELETE FROM $child WHERE session_id IN '
            '(SELECT id FROM sessions WHERE start_ts >= ? AND start_ts < ?)',
            [startSec, endSec],
          );
        }
        // HYROX rows are NOT children of `sessions`: their key is the hyrox
        // session id, and a segment's `workout_id` merely points at one.
        // Treating them as session children matched nothing (a privacy leak
        // on delete) and could delete a race segment whose string id collided
        // with a workout id.
        //
        // A race belongs to a day when it STARTS that day, or when one of its
        // segments OVERLAPS it. Overlap is not "starts inside": a segment that
        // began yesterday and is still open, or ends today, was recorded on
        // this day too. An open segment has no end, so it overlaps every later
        // window. Deleting either day takes the WHOLE race — half a race is a
        // record nobody can read.
        //
        // The ids are read first and deleted second: deleting the segments
        // before the parent statement would empty the very subquery the parent
        // delete is built from, which is how a cross-midnight race used to
        // survive its own deletion.
        // An open segment only overlaps later days while the session is still
        // live; a FINALIZED race (incl. an abandoned DNF with an open cut
        // segment) is bounded by COALESCE(session.end_ts, session.start_ts).
        // The predicate is the shared _hyroxInWindowSql so export and delete
        // cannot drift apart.
        final hyroxIds = <String>[
          for (final r in await txn.query(
            'hyrox_session',
            columns: ['id'],
            where: 'id IN $_hyroxInWindowSql',
            whereArgs: [startSec, endSec, endSec, startSec, startSec, startSec, startSec],
          ))
            r['id'] as String,
        ];
        for (final chunk in _sqlVarChunks(hyroxIds)) {
          final marks = List.filled(chunk.length, '?').join(',');
          // Collect the linked workouts BEFORE the segment rows go: a segment
          // deleted with its `sessions` row left behind would orphan the
          // workout's route and splits on a day the user asked to delete.
          final linked = await txn.query(
            'hyrox_segment',
            columns: ['workout_id'],
            where: 'session_id IN ($marks) AND workout_id IS NOT NULL',
            whereArgs: chunk,
          );
          for (final w in linked) {
            final wid = w['workout_id'] as String;
            await txn.delete('workout_route',
                where: 'session_id = ?', whereArgs: [wid]);
            await txn.delete('workout_split',
                where: 'session_id = ?', whereArgs: [wid]);
            await txn.delete('session_sensor',
                where: 'session_id = ?', whereArgs: [wid]);
            await txn.delete('strength_set',
                where: 'session_id = ?', whereArgs: [wid]);
            await txn.delete('external_hr',
                where: 'session_id = ?', whereArgs: [wid]);
            deleted += await txn.delete('sessions',
                where: 'id = ?', whereArgs: [wid]);
          }
          deleted += await txn.rawDelete(
            'DELETE FROM hyrox_segment WHERE session_id IN ($marks)',
            chunk,
          );
          deleted += await txn.rawDelete(
            'DELETE FROM hyrox_session WHERE id IN ($marks)',
            chunk,
          );
        }
        // Triathlon rows are NOT children of `sessions`: their key is the
        // triathlon session id, and a segment's `workout_id` merely points at
        // one. Treating them as session children matched nothing (a privacy
        // leak on delete) and could delete a race segment whose string id
        // collided with a workout id.
        //
        // A race belongs to a day when it STARTS that day, or when one of its
        // segments OVERLAPS it. Overlap is not "starts inside": a segment that
        // began yesterday and is still open, or ends today, was recorded on
        // this day too. An open segment has no end, so it overlaps every later
        // window. Deleting either day takes the WHOLE race — half a race is a
        // record nobody can read.
        //
        // The ids are read first and deleted second: deleting the segments
        // before the parent statement would empty the very subquery the parent
        // delete is built from, which is how a cross-midnight race used to
        // survive its own deletion.
        // Same predicate as the export: _triathlonInWindowSql.
        final triIds = <String>[
          for (final r in await txn.query(
            'triathlon_session',
            columns: ['id'],
            where: 'id IN $_triathlonInWindowSql',
            whereArgs: [startSec, endSec, endSec, startSec, startSec, startSec, startSec],
          ))
            r['id'] as String,
        ];
        for (final chunk in _sqlVarChunks(triIds)) {
          final marks = List.filled(chunk.length, '?').join(',');
          // Collect the linked workouts BEFORE the segment rows go: a segment
          // deleted with its `sessions` row left behind would orphan the
          // workout's route and splits on a day the user asked to delete.
          final linked = await txn.query(
            'triathlon_segment',
            columns: ['workout_id'],
            where: 'session_id IN ($marks) AND workout_id IS NOT NULL',
            whereArgs: chunk,
          );
          for (final w in linked) {
            final wid = w['workout_id'] as String;
            await txn.delete('workout_route',
                where: 'session_id = ?', whereArgs: [wid]);
            await txn.delete('workout_split',
                where: 'session_id = ?', whereArgs: [wid]);
            await txn.delete('session_sensor',
                where: 'session_id = ?', whereArgs: [wid]);
            await txn.delete('strength_set',
                where: 'session_id = ?', whereArgs: [wid]);
            await txn.delete('external_hr',
                where: 'session_id = ?', whereArgs: [wid]);
            deleted += await txn.delete('sessions',
                where: 'id = ?', whereArgs: [wid]);
          }
          deleted += await txn.rawDelete(
            'DELETE FROM triathlon_segment WHERE session_id IN ($marks)',
            chunk,
          );
          deleted += await txn.rawDelete(
            'DELETE FROM triathlon_session WHERE id IN ($marks)',
            chunk,
          );
        }
        deleted += await txn.delete(
          'sessions',
          where: 'start_ts >= ? AND start_ts < ?',
          whereArgs: [startSec, endSec],
        );
        // Kept forever elsewhere as "the only copy", which is exactly why a
        // privacy delete must take them: a chest strap's per-second HR, and
        // the night a ring or watch staged for this day (a re-derive would
        // rebuild the deleted night from it).
        deleted += await txn.delete(
          'external_hr',
          where: 'ts >= ? AND ts < ?',
          whereArgs: [startSec, endSec],
        );
        deleted += await txn.rawDelete(
          'DELETE FROM vendor_sleep_epoch WHERE $_vendorNightInWindowSql',
          [endSec, endSec, startSec, endSec],
        );
        deleted += await txn.delete(
          'live_coverage',
          where: 'end_ts > ? AND start_ts < ?',
          whereArgs: [startSec, endSec],
        );
        // when the band was worn is part of the day too. cut the window out of
        // each overlapping interval, keeping what sticks out either side.
        for (final r in await txn.query('device_coverage',
            where: 'end_ts > ? AND start_ts < ?',
            whereArgs: [startSec, endSec])) {
          final d = r['device_id'], sig = r['signal'];
          final s0 = r['start_ts'] as int, e0 = r['end_ts'] as int;
          await txn.delete('device_coverage',
              where: 'device_id = ? AND signal = ? AND start_ts = ?',
              whereArgs: [d, sig, s0]);
          deleted++;
          if (s0 < startSec) {
            await txn.insert('device_coverage',
                {'device_id': d, 'signal': sig, 'start_ts': s0, 'end_ts': startSec},
                conflictAlgorithm: ConflictAlgorithm.replace);
          }
          if (e0 > endSec) {
            // an unrelated interval may already own the key (d, sig, endSec);
            // keep whichever reaches further instead of shrinking it.
            final ex = await txn.query('device_coverage',
                columns: ['end_ts'],
                where: 'device_id = ? AND signal = ? AND start_ts = ?',
                whereArgs: [d, sig, endSec]);
            final end = (ex.isNotEmpty && (ex.first['end_ts'] as int) > e0)
                ? ex.first['end_ts'] as int
                : e0;
            await txn.insert('device_coverage',
                {'device_id': d, 'signal': sig, 'start_ts': endSec, 'end_ts': end},
                conflictAlgorithm: ConflictAlgorithm.replace);
          }
        }
      }
      // A night about to go may be the one that absorbed a neighbouring day's
      // auto-logged nap; queue that day so the nap comes back.
      for (final day in sorted) {
        final stored = await txn.query('day_result',
            columns: ['payload_json'],
            where: 'day_id = ? AND algo_version <= ?',
            whereArgs: [day, kAlgoVersion],
            orderBy: 'algo_version DESC',
            limit: 1);
        if (stored.isEmpty) continue;
        // A payload that will not parse has no readable window; the delete goes
        // on regardless.
        Object? bundle;
        try {
          bundle = jsonDecode(stored.single['payload_json'] as String);
        } catch (_) {}
        if (bundle is Map) {
          await ActivityStore.queueNapsCoveredBy(txn, day, const {}, previous: bundle);
        }
      }
      await deleteByIn(txn, 'day_result', 'day_id', sorted);
      await deleteByIn(txn, 'metric_series', 'date', sorted);
      await deleteByIn(txn, 'metric_series_version', 'date', sorted);
      await deleteByIn(txn, 'metric_method', 'date', sorted);
      await deleteByIn(txn, 'journal', 'date', sorted);
      await deleteByIn(txn, 'journal_metric', 'date', sorted);
      await deleteByIn(txn, 'cycle_log', 'date', sorted);
      await deleteByIn(txn, 'notifications', 'date', sorted);
      await deleteByIn(txn, 'sleep_session_candidates', 'day_id', sorted);
      await deleteByIn(txn, 'wake_day_features', 'day_id', sorted);
      // Day-keyed USER rows. Same class of leak as workout_route: "delete this
      // day" must not leave the user's own logged health data behind.
      await deleteByIn(txn, 'cycle_symptom', 'date', sorted);
      await deleteByIn(txn, 'stress_note', 'date', sorted);
      await deleteByIn(txn, 'workout_suggestions', 'date', sorted);
      await deleteByIn(txn, 'sleep_override', 'day_id', sorted);
      await deleteByIn(txn, 'sleep_nap', 'day_id', sorted);
      await deleteByIn(txn, 'activity_suggestions', 'day_id', sorted);
      await deleteByIn(txn, 'activity_review_days', 'day_id', sorted);
      // The frozen readiness headline is a cursor, not a day row, so nothing
      // above reaches it. A pin that outlives its day is that day's readiness
      // still on disk, and it would come back on the chart, in the log and
      // in a push.
      final pinRows = await txn.query(
        'sync_cursor',
        columns: ['value'],
        where: 'name = ?',
        whereArgs: [kFrozenHeadlineCursor],
        limit: 1,
      );
      if (pinRows.isNotEmpty) {
        final pinDay = _parseFrozenHeadline(pinRows.first['value'])?.day;
        if (pinDay != null && dayIds.contains(pinDay)) {
          deleted += await txn.delete(
            'sync_cursor',
            where: 'name = ?',
            whereArgs: [kFrozenHeadlineCursor],
          );
        }
      }
    });
    return deleted;
  }

  /// Empty EVERY table — the honest reading of "Delete everything".
  ///
  /// Enumerated from `sqlite_master`, never from a hand-written list. The
  /// hand-written list is exactly how the old reset missed about twenty tables
  /// (labs, nutrition, medication, breathing sessions, strength sets, the
  /// rolling baselines) while telling the user it had deleted them: a table
  /// added later has to be REMEMBERED here, and it never is. This way a new
  /// table cannot escape the wipe by being forgotten.
  ///
  /// `sync_cursor` IS cleared, deliberately. It is the band's "you already have
  /// everything up to here" mark, and the band trims its flash as we ACK — so
  /// the history is unrecoverable either way, cursor or no cursor. Keeping it
  /// would only leave a wiped phone silently draining nothing on the next sync,
  /// because every record the band still holds sits behind the frontier. A
  /// reset that leaves the cursor is not a reset.
  ///
  /// The SCHEMA is untouched: no DROP, no re-open, no re-migration (migrations
  /// run inside `openDatabase` on iOS's CPU watchdog — not somewhere to be on
  /// the tail of a destructive user action). Views are `type='view'` and are
  /// not matched; the sqlite/Android internal tables are skipped by name.
  ///
  /// Runs on the sync-commit gate, so it cannot interleave with a band batch
  /// that is mid-commit, and a batch queued behind it sees the reset and
  /// refuses (see [_commitSyncBatchLocked]).
  static Future<int> wipeAll() =>
      _withReaderInvalidated(() => _withCommitGate(_wipeAllLocked));

  static Future<int> _wipeAllLocked() async {
    final db = await instance;
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%' AND name != 'android_metadata' "
      // Clear revisions after the decoded/session DELETE triggers have finished.
      "ORDER BY name IN ('input_rev', 'session_ceiling_rev')",
    );
    var deleted = 0;
    await db.transaction((txn) async {
      for (final r in rows) {
        final t = r['name'];
        if (t is String) deleted += await txn.delete(t);
      }
      await _rotateStoreIdentity(txn);
    });
    _markStoreReplaced();
    return deleted;
  }

  /// Delete the old files [_openOrRebuild] parked, with their -wal/-shm. Only
  /// for "delete everything": they hold the same health record [wipeAll] just
  /// removed. Returns how many could not be deleted; [lastRebuild] stays while
  /// one is left, because the file it names may still be there.
  static Future<int> deleteQuarantinedFiles() async {
    var left = 0;
    for (final f in Directory(await getDatabasesPath()).listSync()) {
      if (f is! File ||
          !p.basename(f.path).startsWith('$dbName.unopenable-')) {
        continue;
      }
      try {
        await f.delete();
      } catch (_) {
        left++;
      }
    }
    if (left == 0) lastRebuild = null;
    return left;
  }

  /// Every table this database owns, for callers that need to reason about the
  /// whole store rather than one part of it (the reset test, [wipeAll]).
  static Future<List<String>> tableNames() async {
    final db = await instance;
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%' AND name != 'android_metadata' "
      'ORDER BY name',
    );
    return [for (final r in rows) r['name'] as String];
  }

  /// True when [dayId] holds a day this device DERIVED ITSELF from real 1 Hz —
  /// as opposed to absent, a skip marker, or an earlier import.
  ///
  /// THE guard every import must pass before writing a day. `putDayResult` is
  /// INSERT OR REPLACE and imports write `finalized: 1`, so overwriting a
  /// measured day both destroys it and locks the replacement in — the raw it
  /// came from is pruned within days, and `DerivationEngine` never revisits a
  /// finalized row. Irreversible, and there is no per-source undo.
  ///
  /// It lived as a private static inside `WhoopImporter`, which is why exactly
  /// one of the four import paths honoured it.
  static Future<bool> isMeasuredDay(String dayId) async =>
      isMeasuredDayRow(await dayResult(dayId));

  /// [isMeasuredDay] over an already-fetched row. Pure.
  static bool isMeasuredDayRow(Map<String, dynamic>? row) {
    if (row == null) return false;
    if (((row['skipped'] as num?) ?? 0).toInt() == 1) return false;
    try {
      // Only top-level flags are read; SeriesCodec only rewrites curves.
      final p = jsonDecode((row['payload_json'] as String?) ?? '{}');
      if (p is Map) {
        if (p['skipped'] == true) return false;
        // A prior import (any importer) is replaceable — all of them are
        // snapshots, none of them is measured on-device data.
        if (p['imported'] == true) return false;
      }
    } catch (_) {
      // Present but unreadable — treat as real and refuse to clobber it.
      return true;
    }
    return true;
  }

  /// SQL selecting the `date` of every day whose scalars were IMPORTED.
  /// A fragment so the mask and the filters that apply it cannot drift apart.
  ///
  /// TWO SIGNALS, because the exact one is younger than the data:
  ///
  ///  * `metric_series_version.source` — precise, but the column only exists
  ///    from schema v43 and is deliberately NEVER retro-filled (a guessed
  ///    provenance is worse than none). Every day written before v43 reads
  ///    NULL, which is most of any real user's history.
  ///  * `day_result.payload_json`'s `"imported": true` — the marker BOTH
  ///    importers have written since they existed, and the same flag
  ///    [isMeasuredDayRow] tests on the write path.
  ///
  /// The second is what makes a NULL `source` DECIDABLE rather than ambiguous:
  /// NULL means "the column did not exist yet", not "unknown vendor", and the
  /// bundle behind that day still says who wrote it. So NULL is resolved
  /// against the payload rather than treated as suspect — dropping every
  /// NULL-source day would delete the user's genuine pre-v43 history from
  /// their own baselines, i.e. fabricate a baseline out of a short recent
  /// window, which is the worse fault of the two.
  ///
  /// A substring match, not `json_extract`: `jsonEncode` emits no spaces and
  /// this app is the only writer of the flag, so the literal is exact, and it
  /// does not assume a JSON1-enabled sqlite on every platform we ship to.
  ///
  /// The `IS NOT NULL` guards are not decoration. SQLite does not enforce NOT
  /// NULL on a declared PRIMARY KEY column of a legacy rowid table, and a
  /// single NULL inside a `NOT IN (…)` list makes the whole predicate NULL for
  /// EVERY row — one stray row would silently empty every baseline in the app
  /// rather than filter one day out of it.
  /// THE SERVED VERSION ONLY on the `day_result` half, for the same reason
  /// every other reader uses [_servedDayJoin]: `PRIMARY KEY (day_id,
  /// algo_version)` makes versions siblings, so an imported day that the band
  /// LATER re-derived keeps its old imported row sitting beside the new
  /// measured one. Testing every row made that day imported FOREVER — masked
  /// out of the baselines it is now entitled to be in, with no way back
  /// short of deleting the superseded row. `metric_series_version` needs no
  /// such guard: it is `PRIMARY KEY (date)` and the last writer replaces it,
  /// which is exactly why the stamp exists.
  static String _importedDatesSql(bool flagged) =>
      'SELECT date FROM metric_series_version '
      "WHERE date IS NOT NULL AND source IS NOT NULL AND source <> 'band' "
      'UNION '
      'SELECT r.day_id FROM day_result r '
      '$_servedDayJoin '
      'WHERE r.day_id IS NOT NULL AND ${_importedTest(flagged)}';

  /// "Row r is an imported snapshot": the trigger-kept `imported` column once
  /// [_dayResultImportedFlagReady], else the LIKE over the whole bundle it is
  /// computed from (a database whose backfill has not run yet).
  static String _importedTest(bool flagged) =>
      flagged ? 'r.imported = 1' : 'r.payload_json LIKE $_importedPayloadLike';

  /// [_importedDatesSql] as a per-row test on the `metric_series` row being
  /// read: true when that row's day is NOT imported. Same two questions, same
  /// served-version rule, but asked only of the rows the query actually walks.
  /// `date NOT IN (_importedDatesSql)` built the whole imported set first, and
  /// that set is a LIKE over every stored day bundle — two baseline reads on
  /// Home went from ~2 ms at 30 days of history to ~42 ms each at 730. With
  /// the newest-first `(key, date)` index walk and a LIMIT, this touches only
  /// the days returned (plus any imported ones skipped on the way).
  @visibleForTesting
  static const String notImportedRowSql =
      '$_notImportedRowHead'
      "AND r.payload_json LIKE '%\"imported\":true%')";

  /// [notImportedRowSql] reading `day_result.imported` instead of scanning a
  /// bundle per walked row, once that column is trustworthy.
  static const String _notImportedRowFlagSql =
      '$_notImportedRowHead'
      'AND r.imported = 1)';

  static String _notImportedRowSqlFor(bool flagged) =>
      flagged ? _notImportedRowFlagSql : notImportedRowSql;

  static const String _notImportedRowHead =
      'metric_series.date IS NOT NULL '
      'AND NOT EXISTS (SELECT 1 FROM metric_series_version v '
      'WHERE v.date = metric_series.date AND v.source IS NOT NULL '
      "AND v.source <> 'band') "
      'AND NOT EXISTS (SELECT 1 FROM day_result r '
      'WHERE r.day_id = metric_series.date '
      'AND r.algo_version = (SELECT MAX(x.algo_version) FROM day_result x '
      'WHERE x.day_id = metric_series.date '
      'AND x.algo_version <= $_servedAlgoCeiling) ';

  /// Day labels whose stored scalars are ANOTHER vendor's derived numbers.
  ///
  /// THE MASK for every baseline read, and the inverse of [isMeasuredDay]:
  /// that one guards the WRITE path (an import must not clobber a measured
  /// day), and nothing guarded the read path — so imported days were feeding
  /// the readiness and illness baselines the user's own scores are measured
  /// against. A window that mixes them is not a baseline of this person.
  ///
  /// Returned as a set rather than applied inside each query on purpose: the
  /// scan behind it is over `day_result.payload_json` (whole day bundles), so
  /// a caller reading several series takes it ONCE and filters in Dart.
  /// (Once the `imported` column is backfilled the scan is an indexed read.)
  ///
  /// [executor] is for screen reads: it never runs that backfill.
  static Future<Set<String>> importedDates({DatabaseExecutor? executor}) async {
    final db = executor ?? await instance;
    final flagged = executor == null
        ? await _ensureDayResultImportedFlag(await instance)
        : await _dayResultImportedFlagReady(executor);
    return {
      for (final r in await db.rawQuery(_importedDatesSql(flagged)))
        r['date'] as String,
    };
  }

  /// The `metric_series` keys whose stored VALUES ARE IN THE BAND'S OWN UNITS,
  /// so a day measured by a different band family is not on the same scale as
  /// today's and must not sit in the same baseline.
  ///
  /// DELIBERATELY SHORT, and it is a list of UNIT MISMATCHES, not of things
  /// that got noisier. `skin_temp_adc` is a gen4 thermistor ADC COUNT on one
  /// side of a strap swap and a gen5 CENTI-DEGREE reading on the other — the
  /// same key holding two different quantities, which is a wrong number, not a
  /// less precise one. `rhr` and `rmssd` off a different wrist sensor are the
  /// same quantity measured slightly differently: masking those would delete
  /// the user's history from their own baseline to fix a bias smaller than the
  /// window it is measured over. Nothing joins this set without a measured unit
  /// difference behind it.
  static const Set<String> familySeamKeys = {'skin_temp_adc'};

  /// Day labels whose scalars were measured by a DIFFERENT band family than the
  /// most recent stamped day — the mask for [familySeamKeys] baselines.
  ///
  /// Two properties that make this safe to apply unconditionally:
  ///  * A NULL stamp is never foreign. Unknown provenance is its own case (see
  ///    [_createMetricSeriesVersion]); every day written before the column
  ///    existed reads NULL, and dropping those would delete a real user's whole
  ///    history from their own baseline.
  ///  * A single-family user gets the EMPTY SET, because nothing differs from
  ///    the newest stamp. So this changes no number until a strap actually
  ///    changes generation.
  ///
  /// [ignore] are families that take no part in the seam, neither masked nor
  /// deciding the newest stamp: the wearables, whose baselines are split by
  /// their own family instead. Without it a ring's newest day would mask a
  /// band user's whole skin-temperature history.
  static Future<Set<String>> foreignFamilyDates({
    Iterable<String> ignore = const [],
  }) async {
    final db = await instance;
    final skip = ignore.toList();
    final notIn = skip.isEmpty
        ? ''
        : 'AND device_family NOT IN '
            '(${List.filled(skip.length, '?').join(', ')}) ';
    final rows = await db.rawQuery(
      'SELECT date FROM metric_series_version '
      'WHERE date IS NOT NULL AND device_family IS NOT NULL $notIn'
      'AND device_family <> ('
      '  SELECT device_family FROM metric_series_version '
      '  WHERE device_family IS NOT NULL $notIn'
      'ORDER BY date DESC LIMIT 1'
      ')',
      [...skip, ...skip],
    );
    return {for (final r in rows) r['date'] as String};
  }

  /// Import another device's exported OpenStrap DB ([path], from [exportCopy] +
  /// share) by MERGING its rows into this one (INSERT-OR-REPLACE). Covers derived
  /// results, the metric series, user data, and the raw ledger so the receiving
  /// device has the full history (and can re-derive). Same app ⇒ same schema; a
  /// table missing in the source is skipped. Locally FINALIZED day_result rows
  /// are protected — an import never overwrites them. Returns per-table counts
  /// of rows actually copied.
  ///
  /// The picked file may be COMPRESSED. Auto-backups are written gzipped, so
  /// the file a user reinstalling onto a new phone reaches for is a `.db.gz`,
  /// and handing that straight to `openDatabase` fails with "file is not a
  /// database" — the app could write backups it could not restore. Detected by
  /// MAGIC BYTES, not by extension: a file manager or a sync client that
  /// renames on the way through is exactly the situation a restore has to
  /// survive. Plain `.db` files (older backups, and `exportCopy` output) take
  /// the same path they always did.
  ///
  /// [progress], when given, is filled as the merge runs so a caller that
  /// catches an error can say how much was already committed.
  static Future<ImportSummary> importFromDbFile(String path,
      {RestoreProgress? progress, int? resetGeneration}) {
    final gen = resetGeneration ?? ResetGate.generation;
    final acceptedBeforeReset = !ResetGate.active && !ResetGate.changedSince(gen);
    return withStorageOperation(() {
      // Reset owns the storage slot through its wipe. A restore started before
      // or queued during it must not take the next slot and repopulate the new store.
      if (!acceptedBeforeReset || ResetGate.changedSince(gen)) {
        throw StateError(
            'The restore was cancelled because app data was reset.');
      }
      return _importFromDbFile(path, progress: progress);
    });
  }

  static Future<ImportSummary> _importFromDbFile(String path,
      {RestoreProgress? progress}) async {
    if (!await File(path).exists()) {
      throw const FileSystemException('Backup file not found');
    }
    if (await sniffFile(path) != ImportContainer.gzip) {
      return _restoreFromDbFile(path, progress);
    }
    final work = await Directory.systemTemp.createTemp('openstrap_restore_');
    try {
      final inflated = await inflateGzip(path, work);
      if (inflated == null ||
          await sniffFile(inflated) != ImportContainer.sqlite) {
        throw const ImportFormatException(
          'That file unpacked to something that is not an OpenStrap database.',
        );
      }
      return await _restoreFromDbFile(inflated, progress);
    } finally {
      // The inflated copy is a full second copy of the database, so it goes
      // whether the import worked or not.
      try {
        if (work.existsSync()) await work.delete(recursive: true);
      } catch (_) {
        /* the OS reclaims the temp dir eventually */
      }
    }
  }

  /// Startup defaults alone do not establish an install. Setup, a successful
  /// prior restore, or hand-entered/history rows do, even without a band.
  static const _kSettingsImported = 'backup_settings_imported';

  /// Set when settings failed to restore after a merge failure. Committed
  /// pages make the phone look established, so a retry treats this as fresh.
  static const _kSettingsPending = 'backup_settings_pending';

  /// A restore landed its rows but still owes the settings: its retry is only
  /// honoured while no onboarding choice is on record.
  static Future<bool> settingsRestorePending() async =>
      await getCursor(_kSettingsPending) != null &&
      await getCursor(_kSettingsImported) == null;

  /// [pending] skips the table probe (a failed merge committed rows) but keeps
  /// the onboarding signals, so a user who finished setup since is not fresh.
  static Future<bool> _backupPrefsFreshInstall(Database db,
      {bool pending = false}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (prefs.getBool('onboard.completed') == true ||
        prefs.containsKey('onboarding_choice') ||
        prefs.containsKey('local_profile_json') ||
        await getCursor(_kSettingsImported) != null) {
      return false;
    }
    if (pending) return true;
    final candidates = {
      ..._restoreEditedKeys.keys,
      'decoded_onehz', 'decoded_rr', 'samples', 'day_result', 'observation',
      'sessions', 'journal', 'substrate_archive', 'raw_archive',
      'imported_workout', 'imported_measurement', 'lab_result', 'food_entry',
      'med_dose', 'strength_set', 'cycle_log', 'breathing_session', 'sleep_nap',
    };
    // Some stores, including raw_archive, are created lazily.
    final tables = {for (final row in await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table'")) row['name']};
    final probes = [for (final table in candidates)
        if (tables.contains(table)) 'EXISTS(SELECT 1 FROM $table)'];
    if (probes.isEmpty) return true;
    return (await db.rawQuery('SELECT ${probes.join(' OR ')} AS populated'))
        .single['populated'] == 0;
  }

  static Future<ImportSummary> _restoreFromDbFile(String path,
      [RestoreProgress? progress]) async {
    final db = await instance;
    // Old database-only backups need no preference store. Inspect the copy
    // before merge, which can make a new phone look established.
    final src = await openDatabase(path, readOnly: true, singleInstance: false);
    final bool hasSettings;
    final bool hasUnifiedAlarms;
    final List<Map<String, Object?>>? legacyBackupRows;
    final bool skipLegacySchedule;
    try {
      hasSettings = await _objectType(src, 'backup_prefs') == 'table';
      final hasLegacySchedule =
          await _objectType(src, 'alarm_schedule') == 'table' &&
              (await src.rawQuery('SELECT 1 FROM alarm_schedule LIMIT 1'))
                  .isNotEmpty;
      final srcHasAlarmsTable = await _objectType(src, 'alarms') == 'table';
      hasUnifiedAlarms = srcHasAlarmsTable &&
          (await src.rawQuery('SELECT 1 FROM alarms LIMIT 1')).isNotEmpty;
      final srcHasAlarmsMigrated =
          await _objectType(src, 'sync_cursor') == 'table' &&
              (await src.rawQuery(
                "SELECT 1 FROM sync_cursor WHERE name = 'alarms_migrated_v1' LIMIT 1",
              ))
                  .isNotEmpty;
      // Only treat as a legacy-only backup when `alarms` is absent or never
      // migrated yet; a modern backup with an empty `alarms` table (after
      // migration) intentionally has no alarms.
      final isLegacyOnlyBackup = hasLegacySchedule &&
          !hasUnifiedAlarms &&
          !(srcHasAlarmsTable && srcHasAlarmsMigrated);
      skipLegacySchedule = hasUnifiedAlarms ||
          (srcHasAlarmsTable && srcHasAlarmsMigrated);
      legacyBackupRows = isLegacyOnlyBackup
          ? await src.query('alarm_schedule')
          : null;
    } finally {
      await src.close();
    }
    final hasSchedule = hasUnifiedAlarms || legacyBackupRows != null;
    final fresh = hasSettings &&
        await _backupPrefsFreshInstall(db,
            pending: await getCursor(_kSettingsPending) != null);
    // Cancel-all deletes the schedule rows, so an empty table cannot tell
    // "cancelled" from "never set": the marker says which, and a cancelled
    // install keeps it empty. A fresh install has nothing to protect, and a
    // backup with no schedule rows has nothing to bring back.
    var cancelled = false;
    if (hasSchedule && !fresh) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      cancelled = prefs.getBool('alarm_schedule_cleared') == true;
    }
    // Local so recovery works for a caller that passes no progress.
    final prog = progress ?? RestoreProgress();
    final Map<String, int> counts;
    // the backup's observations may hold rows from before the garmin range
    // checks; drop the markers so the next sync re-runs that cleanup. Done
    // right after the merge, and on its failure path, not at the very end.
    Future<void> dropGarminMarkers() => db.delete('sync_cursor',
        where: "name LIKE 'garmin_range_reconciled:%'");
    // also before the merge: a kill mid-restore leaves committed pages and a
    // surviving marker otherwise.
    try {
      await dropGarminMarkers();
    } catch (_) {}
    try {
      counts = await _mergeFromDbFile(path,
          // A backup must not look like a local edit by a downgraded app.
          // Its legacy rows are already converted separately below.
          skip: {
            if (cancelled || skipLegacySchedule || await getCursor(alarmSnapshot) != null) 'alarm_schedule',
            if (cancelled) 'alarms',
          },
          dropHealthCursors: true,
          progress: prog);
      if (legacyBackupRows != null && !cancelled) {
        final converted =
            await _importLegacyScheduleIntoAlarms(db, legacyBackupRows);
        if (converted > 0) {
          prog.committed = true;
          counts['alarms'] = (counts['alarms'] ?? 0) + converted;
        }
      }
    } catch (_) {
      try {
        await dropGarminMarkers();
      } catch (_) {}
      // exportAll may have run against the half-restored day set and moved
      // the cursor past days a later page added. Nothing committed means
      // this phone's cursor is still valid, so leave it alone.
      if (prog.committed) {
        try {
          await deleteCursor('health_export_through');
        } catch (_) {}
      }
      // Pages already committed make the next attempt look established, so
      // restore settings now, while `fresh` is still true, then re-throw.
      if (prog.committed) {
        final phase = prog.phase;
        try {
          final restored = await restoreBackupPrefs(path, prog.counts,
              freshInstall: fresh, dropHealthExports: true, progress: prog);
          prog.settings = restored;
          // Bookkeeping failure must not be reported as a settings failure.
          try {
            if (hasSettings) await setCursor(_kSettingsImported, '1');
            await deleteCursor(_kSettingsPending);
          } catch (_) {}
        } catch (e) {
          // The merge error below is the one rethrown; this one rides along.
          prog.settingsError = '$e';
          try {
            if (hasSettings && fresh) await setCursor(_kSettingsPending, '1');
          } catch (_) {}
        }
        prog.phase = phase;
      }
      rethrow;
    }
    // bookkeeping only; must not turn a merged restore into a failed one.
    try {
      await dropGarminMarkers();
      // restored rows can predate the range checks; clean now, not at next sync.
      await deleteOutOfRangeGarminObservations();
    } catch (_) {}
    // A failed delete must not skip the settings restore; surface it after.
    Object? cursorErr;
    try {
      await deleteCursor('health_export_through');
    } catch (e) {
      cursorErr = e;
    }
    prog.phase = 'settings';
    final ImportSummary summary;
    try {
      summary = await restoreBackupPrefs(path, counts,
          freshInstall: fresh, dropHealthExports: true, progress: prog);
    } catch (_) {
      // The merge committed rows, so a retry sees an established phone; keep
      // the fresh-install verdict for it.
      try {
        if (hasSettings && fresh) await setCursor(_kSettingsPending, '1');
      } catch (_) {}
      rethrow;
    }
    prog.settings = summary;
    // Persist only after settings restore succeeds, including a settings-only
    // backup without an onboarding choice. A later restore keeps local edits.
    if (hasSettings) await setCursor(_kSettingsImported, '1');
    await deleteCursor(_kSettingsPending);
    if (cursorErr != null) throw cursorErr;
    return summary;
  }

  /// Merge every table [tables] names from the database file at [path] into
  /// this one.
  ///
  /// [only] overrides the table list and its ORDER — used by [_openOrRebuild],
  /// which wants the irreplaceable tables first. [tolerant] isolates each table
  /// behind its own catch: a rebuild salvaging a genuinely damaged file must
  /// lose that table and keep going, where a user-initiated restore of a file
  /// they chose must still fail loudly rather than report a partial success.
  /// Every table a backup restore (and the tolerant rebuild salvage)
  /// merges, in order: independent tables first; all use INSERT OR
  /// REPLACE so re-import is safe.
  static const List<String> _restoreTables = [
      // Hand-entered rows first. Nothing regenerates these, so if a merge is
      // ever cut short (an OOM, a damaged source) they are the ones already
      // banked. They were also simply MISSING here until now — nutrition,
      // medication, strength sets, symptoms and routes did not survive a
      // backup/restore round trip at all, the same omission `wipeAll` documents.
      'alarm_schedule',
      'alarms',
      'journal',
      'journal_metric',
      'journal_field_def',
      'lab_result',
      'lab_marker_def',
      'strength_set',
      'exercise_def',
      'food_entry',
      'food_def',
      'med_def',
      'med_dose',
      'cycle_log',
      'cycle_symptom',
      'stress_note',
      'breathing_session',
      // Vendor-computed, typed-in and imported scalars. In the hand-entered
      // block because a third of it IS hand-entered and nothing regenerates
      // any of it — a `reports` band trims its own history, and the app whose
      // export the imported rows came from may be uninstalled by now.
      'observation',
      'workout_route',
      'workout_split',
      // The user's sleep corrections. These are the ONLY copy of them — the
      // detector's output is deliberately not baked in, so a restore that
      // skipped these would silently reinstate every nap the user had deleted
      // and lose every one they logged.
      'sleep_override',
      'sleep_nap',
      // A ring's own hypnogram. Nothing here can re-derive it.
      'vendor_sleep_epoch',
      'workout_suggestions',
      // Keep the decision merge after both kinds of accepted activity.
      'sessions',
      'session_sensor',
      // The recorded round boundaries and their plans cannot be rebuilt.
      'hyrox_session',
      'hyrox_segment',
      'triathlon_session',
      'triathlon_segment',
      'activity_suggestions',
      'activity_review_meta',
      'activity_review_days',
      'samples',
      'events',
      'decoded_onehz',
      'decoded_rr',
      // The only copy of what a paired sensor measured during a session — the
      // band cannot re-deliver it, so a restore that skipped it loses it.
      'external_hr',
      // Re-readable from the health store, but only for as long as that app is
      // installed and that permission is granted — cheaper to carry.
      'imported_measurement',
      // Same reasoning, and more so: a route is thousands of points that the
      // source app may have deleted since. `workout_route` is already in this
      // list above and carries the imported routes too.
      'imported_workout',
      // The archive of frames we could not decode (kept, except the thinning
      // in [thinRawArchiveBefore]). exportCopy() is a whole-database
      // VACUUM INTO, so these rows DO leave the device —
      // leaving the table out here meant a backup/restore round trip silently
      // dropped them, in the one table whose entire purpose is that a frame is
      // never lost. Keyed by `hex`, so two same-counter frames from different
      // boots both survive the merge.
      'raw_archive',
      'band_events',
      'band_battery',
      // Before `day_result`: a finalized day is left alone by the next restore,
      // so it lands last, once its series are whole.
      'metric_series',
      'metric_series_version',
      'metric_method',
      'day_result',
      // Every day's step windows. Append-only with an AUTOINCREMENT id, so the
      // merge drops the id and skips windows already here (see below).
      'live_coverage',
      'notifications',
      'baselines',
      // Calibration observations cannot be rebuilt once raw is pruned.
      'step_calibration',
      'step_calibration_day',
      'live_step_calibration',
      'live_step_calibration_run',
      // The devices this phone knows about — so a SECONDARY device's identity
      // survives a backup/restore round trip rather than leaving its rows in
      // `decoded_onehz` pointing at a `device_id` nothing can name. The PRIMARY
      // row is deliberately skipped on the way in; see the guard below.
      'device',
      'device_coverage',
      'signal_priority',
      // WHOOP MG ECG: a user-initiated reading, its exact accepted packets
      // and the raw R16 records history recovered for it. None regenerates —
      // the band trimmed its copy on ACK. Parent before child so a restore
      // cut short never leaves packets without their reading.
      'ecg_reading',
      'ecg_reading_packet',
      'ecg_raw_packet',
      'sync_cursor',
      // The compressed copy of pruned decoded substrate. Merged, not
      // replaced: see [SubstrateArchive.restoreRows] — local wins, a restore
      // can only add seconds. Last: the biggest and slowest table, so a
      // restore cut short has already landed everything above it.
      'substrate_archive',
  ];

  /// Restore tables whose rows the user edits in place, keyed the way the
  /// app writes them, with the column that says when (null: none — the local
  /// row wins). `journal_metric` and `strength_set` are keyed by their SET
  /// (one day's fields, one session's sets), because the app rewrites each
  /// as a whole and a row-by-row merge splices two versions together.
  static const Map<String, (List<String>, String?)> _restoreEditedKeys = {
    // Keep configured weekdays; a restore fills only absent schedule slots.
    'alarm_schedule': (['weekday'], null),
    'alarms': (['id'], 'updated_at'),
    'journal': (['date'], 'updated_at'),
    'journal_metric': (['date'], 'updated_at'),
    // A habit/field DEFINITION the user edits in place (its label, and since
    // v66 its weekday schedule). No edit stamp: local wins, so restoring an
    // older backup — one taken before `weekdays` existed, or before the user
    // narrowed the schedule — keeps the live definition instead of a REPLACE
    // resetting `weekdays` to the column default (every day). A field the
    // backup has and this install has lost is still restored.
    'journal_field_def': (['key'], null),
    'lab_result': (['marker', 'taken_on'], 'updated_at'),
    'cycle_symptom': (['date'], 'updated_at'),
    'stress_note': (['start_sec'], 'updated_at'),
    'sleep_override': (['day_id'], 'created_at'),
    // A dose slot is re-marked in place (taken, skipped, cleared), so an older
    // backup would flip a dose logged since back to what it said then.
    'med_dose': (['med_key', 'date', 'slot_min'], 'updated_at'),
    // A retimed schedule moves its past doses to the new minute, so the
    // backup's old schedule would leave every dose logged since at a minute
    // no slot reads, and bring the old reminder back. No edit stamp: local wins.
    'med_def': (['key'], null),
    // A signal's device order is a SET, rewritten whole by [setSignalPriority]:
    // a row-by-row merge brings back old ranks or two devices at rank 0.
    'signal_priority': (['signal'], null),
    // Edited in place from the food log; `update` restamps `updated_at`.
    'food_entry': (['id'], 'updated_at'),
    // Refit from every admissible finalized day, so an older backup's profile
    // was fit from fewer days and would scale counter steps by a stale factor
    // until the next refit.
    'step_calibration': (['device_family', 'wearing'], 'updated_ts'),
    'cycle_log': (['date'], null),
    'sessions': (['id'], null),
    'strength_set': (['session_id'], null),
  };

  /// Adds [src]'s deleted-day windows ([kRedriveExcludedKey]) to this
  /// database's. A list that cannot be read, on either side, is kept
  /// unreadable: the replay then waits instead of refilling a deleted day.
  static Future<void> _mergeRedriveExclusions(
    Database src,
    Database db, {
    required bool tolerant,
  }) async {
    if (await _objectType(src, 'compute_freshness') != 'table') return;
    String theirs;
    try {
      final rows = await src.query('compute_freshness',
          columns: ['payload_json'],
          where: 'key = ?', whereArgs: [kRedriveExcludedKey], limit: 1);
      if (rows.isEmpty) return;
      theirs = '${rows.first['payload_json']}';
    } on DatabaseException {
      if (!tolerant) rethrow;
      theirs = 'unreadable';
    }
    final add = _parseWindows(theirs);
    await db.transaction((txn) async {
      final rows = await txn.query('compute_freshness',
          where: 'key = ?', whereArgs: [kRedriveExcludedKey], limit: 1);
      final ours = rows.isEmpty
          ? const <(int, int)>[]
          : _parseWindows(rows.first['payload_json']);
      if (ours == null) return;
      await putComputeFreshness(
        kRedriveExcludedKey,
        add == null
            ? theirs
            : jsonEncode([
                for (final w in _mergeWindows([...ours, ...add])) [w.$1, w.$2],
              ]),
        txn: txn,
      );
    });
  }

  /// `raw_archive` out of a backup, whichever layout wrote it: the frame
  /// store of this build, the hex-keyed table of an older one, or both (a
  /// file saved mid-move). Every row is rebuilt through [rawArchiveRow], so a
  /// frame already here, or in the backup twice, lands once. Paged on rowid,
  /// like every other table the merge reads. Returns rows offered.
  static Future<int> _mergeRawArchive(Database src, Database db, {
    required Future<void> Function(Transaction) beforePageCommit,
    required void Function() onPageCommitted,
    void Function(int added)? onRowsAdded,
    bool tolerant = false,
  }) async {
    // Ahead of the first frame, so no replay can refill a day deleted there.
    await _mergeRedriveExclusions(src, db, tolerant: tolerant);
    var copied = 0;
    Future<void> pageFrom(String table, String hexSql) async {
      if (await _objectType(src, table) != 'table') return;
      // Pre-v51 files have no device_id: every row is the primary band's.
      final hasDevice = (await src.rawQuery('PRAGMA table_info($table)'))
          .any((c) => c['name'] == 'device_id');
      final deviceSql =
          hasDevice ? 'device_id' : "'$kPrimaryDeviceId' AS device_id";
      var after = _kBeforeEveryRowid;
      while (true) {
        final page = await src.rawQuery(
          'SELECT rowid AS _r, $deviceSql, $hexSql AS hex, counter, '
          'packet_type, rec_ts, captured_at, reason FROM $table '
          'WHERE rowid > ? ORDER BY rowid LIMIT 500',
          [after],
        );
        if (page.isEmpty) return;
        after = (page.last['_r'] as num).toInt();
        var added = 0;
        await db.transaction((txn) async {
          await beforePageCommit(txn);
          final batch = txn.batch();
          final reasons = <Object?>[];
          for (final r in page) {
            final hex = r['hex'];
            if (hex is! String) continue;
            reasons.add(r['reason']);
            batch.insert(
              rawArchiveTable,
              rawArchiveRow(
                deviceId: r['device_id'] as String? ?? kPrimaryDeviceId,
                hex: hex,
                counter: (r['counter'] as num?)?.toInt(),
                packetType: (r['packet_type'] as num?)?.toInt() ?? 0,
                recTs: (r['rec_ts'] as num?)?.toInt(),
                capturedAt: (r['captured_at'] as num?)?.toInt() ?? 0,
                reason: r['reason'] as String? ?? 'unknown',
              ),
              conflictAlgorithm: ConflictAlgorithm.ignore,
            );
            copied++;
          }
          // An ignored insert (a frame already here) returns no row id.
          final ids = await batch.commit();
          var redrivable = false;
          for (var i = 0; i < ids.length; i++) {
            final id = ids[i];
            if (id is! int || id <= 0) continue;
            added++;
            redrivable |= redrivableArchiveReasons.contains(reasons[i]);
          }
          // The replay may already be done here. Unfinished rather than
          // absent, so no day is locked before it has run again.
          if (redrivable) {
            _dayRestores++;
            await putComputeFreshness(
                kArchiveRedriveKey, jsonEncode({'recovered': 0}), txn: txn);
          }
        });
        onPageCommitted();
        onRowsAdded?.call(added);
      }
    }

    await pageFrom('raw_archive', 'hex'); // a table only in older files
    await pageFrom(rawArchiveTable, _rawArchiveHexSql);
    await pageFrom(_rawArchiveLegacy, 'hex');
    return copied;
  }

  @visibleForTesting
  static List<String> get restoreTablesForTest => _restoreTables;

  @visibleForTesting
  static List<String> get salvageTablesForTest => _salvageTables;

  /// Forces the existing per-row merge for the bulk-restore equivalence tests.
  @visibleForTesting
  static bool debugRowByRowMerge = false;

  /// Test hook: runs inside every page's transaction of a restore, so a test
  /// can throw after the Nth page.
  @visibleForTesting
  static Future<void> Function(Transaction txn)? debugBeforePageCommit;

  @visibleForTesting
  static Future<Map<String, int>> debugMergeRowByRow(String path) async {
    final previous = debugRowByRowMerge;
    debugRowByRowMerge = true;
    try {
      return await _mergeFromDbFile(path);
    } finally {
      debugRowByRowMerge = previous;
    }
  }

  /// Where a restore keeps the rows it actually changed, apart from the
  /// per-table counts (which count every row it offered). A restore of the
  /// same backup twice changes nothing the second time, and the report must
  /// say so instead of "N entries added".
  static const String kRestoreChangedRowsKey = '_rows_changed';

  /// SQLite values compared the way the column holds them: 1 and 1.0 are the
  /// same number, a blob by its bytes.
  static bool _sameStoredValue(Object? a, Object? b) {
    if (a is num && b is num) return a == b;
    if (a is List<int> && b is List<int>) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return false;
      }
      return true;
    }
    return a == b;
  }

  static String _storedKeyPart(Object? v) => v is num
      ? 'n${v.toDouble()}'
      : v is List<int>
          ? 'b${base64.encode(v)}'
          : 's$v';

  /// How many of [rows] writing into [table] changes: a row whose primary key
  /// is new, or (when [ignore] is false for it) whose key is here holding a
  /// different value in a column the row carries. A REPLACE of an identical
  /// row and an INSERT OR IGNORE of a key already here change nothing.
  /// [before] are rows of [table] this restore removed ahead of the write (a
  /// set it replaces wholesale), read as if still there. A table with no
  /// declared primary key counts every row: each insert adds one.
  static Future<int> _countChangingRows(
    DatabaseExecutor x,
    String table,
    List<String> pk,
    List<Map<String, Object?>> rows,
    bool Function(Map<String, Object?> row) ignore, {
    Map<String, Map<String, Object?>> before = const {},
  }) async {
    // `observation` declares no key; its identity is the UNIQUE expression
    // index (device_id, ts_ms, source_kind, COALESCE(vendor_key, key)).
    final byIdentity = pk.isEmpty && table == 'observation';
    if (pk.isEmpty && !byIdentity) return rows.length;
    const obsIdentity = ['device_id', 'ts_ms', 'source_kind'];
    final width = byIdentity ? 4 : pk.length;
    Object? idPart(Map<String, Object?> r, int i) => byIdentity
        ? (i < 3 ? r[obsIdentity[i]] : r['vendor_key'] ?? r['key'])
        : r[pk[i]];
    final idSql = byIdentity
        ? const [
            '"device_id"',
            '"ts_ms"',
            '"source_kind"',
            'COALESCE("vendor_key", "key")',
          ]
        : [for (final c in pk) '"${c.replaceAll('"', '""')}"'];
    String keyOf(Map<String, Object?> r) => [
          for (var i = 0; i < width; i++) _storedKeyPart(idPart(r, i)),
        ].join('\u0000');
    var changed = 0;
    const chunk = 100;
    for (var i = 0; i < rows.length; i += chunk) {
      final part =
          rows.sublist(i, i + chunk > rows.length ? rows.length : i + chunk);
      final keyed = [
        for (final r in part)
          if (List.generate(width, (i) => i).every((i) => idPart(r, i) != null))
            r,
      ];
      changed += part.length - keyed.length;
      final here = <String, Map<String, Object?>>{};
      if (keyed.isNotEmpty) {
        final clause = '(${idSql.map((c) => '$c = ?').join(' AND ')})';
        for (final r in await x.rawQuery(
          'SELECT * FROM "${table.replaceAll('"', '""')}" WHERE '
          '${List.filled(keyed.length, clause).join(' OR ')}',
          [
            for (final r in keyed)
              for (var i = 0; i < width; i++) idPart(r, i),
          ],
        )) {
          here[keyOf(r)] = r;
        }
      }
      for (final r in keyed) {
        final k = keyOf(r);
        final old = here[k] ?? before[k];
        if (old == null) {
          changed++;
        } else if (!ignore(r) &&
            r.entries.any((e) => !_sameStoredValue(e.value, old[e.key]))) {
          changed++;
        }
      }
    }
    return changed;
  }

  static Future<List<String>> _primaryKeyColumns(
      DatabaseExecutor x, String table) async {
    final info = await x.rawQuery(
        'PRAGMA main.table_info("${table.replaceAll('"', '""')}")');
    final pk = [
      for (final c in info)
        if (((c['pk'] as num?) ?? 0) > 0) c,
    ]..sort((a, b) => (a['pk'] as num).compareTo(b['pk'] as num));
    return [for (final c in pk) c['name'] as String];
  }

  static Future<Map<String, int>> _mergeFromDbFile(
    String path, {
    List<String>? only,
    bool tolerant = false,
    Set<String> skip = const {},
    bool dropHealthCursors = false,
    RestoreProgress? progress,
  }) => _withReaderInvalidated(() => _mergeFromDbFileImpl(path,
      only: only,
      tolerant: tolerant,
      skip: skip,
      dropHealthCursors: dropHealthCursors,
      progress: progress));

  static Future<Map<String, int>> _mergeFromDbFileImpl(
    String path, {
    List<String>? only,
    bool tolerant = false,
    Set<String> skip = const {},
    bool dropHealthCursors = false,
    RestoreProgress? progress,
  }) async {
    var pageCommitted = false;
    try {
      return await _mergeFromDbFileBody(path,
        only: only,
        tolerant: tolerant,
        skip: skip,
        dropHealthCursors: dropHealthCursors,
        progress: progress,
        beforePageCommit: (txn) async {
          if (!pageCommitted) await _rotateStoreIdentity(txn);
          await debugBeforePageCommit?.call(txn);
        },
        onPageCommitted: () {
          pageCommitted = true;
          if (progress != null) {
            progress.committed = true;
            progress.days = progress.daysProbe?.call() ?? progress.days;
          }
        },
      );
    } finally {
      // A later page, source close or follow-up write can fail after a durable
      // replacement. Invalidate on every such exit, but never on a rolled-back
      // first page. Keep the flag local so concurrent merges cannot share it.
      if (pageCommitted) {
        _markStoreReplaced();
        await (await instance).delete('day_checkpoint');
      }
    }
  }

  /// Runs in a restore after its setup, just before the first read through
  /// its second connection to the file being restored, with that connection.
  @visibleForTesting
  static Future<void> Function(Database src)? debugBeforeSourceReads;

  /// Runs in a restore before each DETACH of the file being restored; a throw
  /// here stands in for a DETACH that fails.
  @visibleForTesting
  static Future<void> Function()? debugBeforeDetach;

  static Future<Map<String, int>> _mergeFromDbFileBody(
    String path, {
    List<String>? only,
    bool tolerant = false,
    required Future<void> Function(Transaction) beforePageCommit,
    required void Function() onPageCommitted,
    Set<String> skip = const {},
    bool dropHealthCursors = false,
    RestoreProgress? progress,
  }) async {
    final db = await instance;
    // Before any page commits: a restore that fails partway has still written
    // rows, and the pass that recomposes naps must run again over them.
    await deleteComputeFreshness(kNapReviewQueueKey);
    final src = await openDatabase(path, readOnly: true);
    const tables = _restoreTables;
    const bulkTables = {
      'decoded_onehz',
      'decoded_rr',
      'samples',
      // Not raw_archive: it has its own merge (_mergeRawArchive), which keeps
      // the row already on this device instead of replacing it.
      'events',
      'band_events',
      'band_battery',
      'day_result',
      'metric_series',
      'metric_series_version',
      'metric_method',
    };

    // Columns this app's schema actually has, per table — so a row from a NEWER
    // export carrying extra columns this build doesn't know about is filtered
    // down (dropped) instead of throwing "no such column". A column the source
    // LACKS simply isn't in the map → the dest default applies. Forward- and
    // backward-compatible across schema versions.
    Future<Set<String>> destCols(String t) async {
      final info = await db.rawQuery('PRAGMA table_info($t)');
      return {for (final c in info) (c['name'] as String)};
    }

    final counts = progress?.counts ?? <String, int>{};
    // Rows that changed something, committed page by page so a restore that
    // stops partway still reports what it did land. See
    // [kRestoreChangedRowsKey]. The raw archive buckets are reported apart.
    counts[kRestoreChangedRowsKey] = 0;
    void addChanged(String t, int n) {
      // activity_review_meta is folded on every restore (its revision always
      // moves), so it is bookkeeping, not something the backup brought.
      if (t == SubstrateArchive.table || t == 'activity_review_meta') return;
      counts[kRestoreChangedRowsKey] = (counts[kRestoreChangedRowsKey] ?? 0) + n;
    }
    // Rows a wholesale replace removed ahead of re-writing them (a hyrox
    // race's segments), keyed as [_countChangingRows] keys them, so writing
    // the same segments back does not count as a change.
    final removedBeforeWrite = <String, Map<String, Map<String, Object?>>>{};
    // DISTINCT DAYS ACTUALLY WRITTEN — the number the caller reports as
    // "N days imported".
    //
    // `day_result`'s primary key is (day_id, algo_version), so a row count is
    // not a day count: a history that has lived through two algo bumps has two
    // rows for the same day. This used to be a COUNT(DISTINCT day_id) asked of
    // the SOURCE before anything was copied, which over-reported the other way
    // — a re-import where every local row is finalized (all skipped by the
    // protectedKeys guard below) still claimed the full source day count. Stays
    // null when day_result could not be read at all, so the caller can tell
    // "nothing imported" from "we don't know".
    Set<String>? importedDays;
    progress?.daysProbe = () => importedDays?.length ?? 0;
    List<String>? restoredWornOn;
    // Days this device already finalized itself, read BEFORE anything merges.
    // The day_result guard below protects their bundle; their series scalars,
    // version stamp and this device's baselines are the same day's history and
    // get the same protection, or trends and the rolling baselines would be
    // rebuilt from the other export's numbers while day detail serves ours.
    final finalizedDays = <String>{};
    // Days this device holds an importer's snapshot of. The merge leaves their
    // bundle and series alone; [takeOverSnapshots] swaps in the days the backup
    // measured, whole, once everything else is in.
    final keptSnapshots = <String>{};
    // `imp` is the file being restored, ATTACHed to this connection for the
    // bulk INSERT ... SELECT copies. It is attached ONLY while one of those
    // runs (see [mergeBulkTable]), never while `src` reads the same file: a
    // transaction on this connection also locks every attached database, and
    // with the backup in rollback-journal mode a BEGIN EXCLUSIVE here (a
    // derive's `updateBaseline`, a `bumpUsageCounter`) locks `src` out of it.
    // On a phone that failed `src`'s reads with SQLITE_BUSY mid-restore.
    // `bulkAvailable` says the file can be attached at all.
    var bulkAvailable = false;
    // An import writes day_result rows with a raw batch.insert, deliberately
    // bypassing putDayResult (and therefore the curve-encode seam), so the rows
    // arrive in whatever shape the source device stored — legacy, if it was on
    // an older build. The re-encode walk is forward-only and latches `done`, so
    // once it has finished those rows would never be looked at again and the
    // growth this walk exists to remove would come straight back with the
    // import. Rewind it.
    //
    // Restored days may still be on an old score scale too. The rescales leave
    // a day already on the new one alone, so they just run again. Called with
    // every write of days, in its transaction; a pass running beside the
    // restore sees [dayRestores] move and does not mark itself done.
    Future<void> rearmDayUpgrades(DatabaseExecutor x) {
      _dayRestores++;
      return x.delete(
        'compute_freshness',
        where: 'key IN (?, ?, ?, ?, ?, ?)',
        whereArgs: const [
          kReencodeCursorKey,
          kStressArchiveKey,
          kStressRescaleKey,
          kStrainRescaleKey,
          kReadinessCalibrationKey,
          kNapNextNightCleanupKey,
        ],
      );
    }

    // A LOCAL race wins over an OLDER snapshot, but a NEWER backup must be
    // able to advance it (e.g. the final boundaries recorded on another
    // phone). `discarded` is an explicit local decision and always wins.
    // Segments follow their parent's verdict, because they arrive as separate
    // rows and would otherwise rewrite the boundaries of a skipped race.
    final protectedHyrox = <String>{};
    final hyroxLastEdit = <String, int>{};
    // Session ids whose imported hyrox_session row the merge skipped (locally
    // discarded or newer). Their segment rows must be skipped too: segments
    // follow their parent's verdict, and hyrox_session is merged before
    // hyrox_segment in _restoreTables, so the set is complete before the
    // segment pass starts.
    final skippedHyrox = <String>{};
    try {
      // A race arrives as a parent row plus its segment rows, and a replaced
      // parent has its local segments cleared first. A restore cut off between
      // the two leaves a parent with none or only some of its segments; if that
      // parent counted as "local and current" the next restore would skip the
      // segments for good. So a parent only earns the newer-than-snapshot
      // protection once every segment its plan calls for is on disk.
      final haveHyroxSegments = <String, int>{
        for (final r in await db.rawQuery(
          'SELECT session_id, COUNT(*) AS n FROM hyrox_segment '
          'GROUP BY session_id',
        ))
          '${r['session_id']}': (r['n'] as num?)?.toInt() ?? 0,
      };
      int? plannedHyroxSegments(Object? planJson) {
        try {
          final j = jsonDecode('$planJson');
          final segs = j is Map ? j['segments'] : null;
          return segs is List ? segs.length : null;
        } catch (_) {
          return null;
        }
      }

      for (final r in await db.query(
        'hyrox_session',
        columns: ['id', 'status', 'updated_at', 'finalized_at', 'plan_json'],
        distinct: true,
      )) {
        final id = '${r['id']}';
        // Finalization is one-way: a finalized local race is a record and is
        // never replaced by an import, not even a newer backup's unfinalized
        // copy. Discarded is an explicit local decision and always wins too.
        // The exception is a finalized race an interrupted import left without
        // all its segments: the next import has to be able to finish it.
        final planned = plannedHyroxSegments(r['plan_json']);
        final cutOff = planned != null && (haveHyroxSegments[id] ?? 0) < planned;
        if (r['status'] == 'discarded' ||
            (r['finalized_at'] != null && !cutOff)) {
          protectedHyrox.add(id);
        }
        if (planned == null || cutOff) continue;
        hyroxLastEdit[id] = (r['updated_at'] as num?)?.toInt() ?? 0;
      }
    } on DatabaseException {
      /* table absent in an older build of this file — nothing to protect */
    }
    // A local race is protected from an import when the athlete explicitly
    // discarded it, or when the local row was edited no earlier than the
    // imported snapshot (a newer backup may still advance the race). [row] is
    // the imported hyrox_session row, null for segment rows.
    bool isHyroxProtected(String id, Map<String, Object?>? row) {
      if (protectedHyrox.contains(id)) return true;
      if (row == null) return false;
      final local = hyroxLastEdit[id];
      if (local == null) return false;
      final theirs = (row['updated_at'] as num?)?.toInt() ?? 0;
      return local >= theirs;
    }
    // A LOCAL race wins over an OLDER snapshot, but a NEWER backup must be
    // able to advance it (e.g. the final boundaries recorded on another
    // phone). `discarded` is an explicit local decision and always wins.
    // Segments follow their parent's verdict, because they arrive as separate
    // rows and would otherwise rewrite the boundaries of a skipped race.
    final protectedTriathlons = <String>{};
    final triLastEdit = <String, int>{};
    final skippedTriathlons = <String>{};
    // A local race is protected from an import when the athlete explicitly
    // discarded it, or when the local row was edited no earlier than the
    // imported snapshot (a newer backup may still advance the race). [row] is
    // the imported triathlon_session row, null for segment rows.
    bool triProtected(String id, Map<String, Object?>? row) {
      if (protectedTriathlons.contains(id)) return true;
      if (row == null) return false;
      final local = triLastEdit[id];
      if (local == null) return false;
      final theirs = (row['updated_at'] as num?)?.toInt() ?? 0;
      return local >= theirs;
    }

    try {
      // A race arrives as a parent row and its segment rows, in separate
      // statements. A restore cut off between the two leaves a parent with
      // none or only some of its segments; if that parent counted as "local
      // and current" the next restore would skip its segments for good. So a
      // parent only earns the newer-than-snapshot protection once every
      // segment its plan calls for is on disk.
      final haveSegments = <String, int>{
        for (final r in await db.rawQuery(
          'SELECT session_id, COUNT(*) AS n FROM triathlon_segment '
          'GROUP BY session_id',
        ))
          '${r['session_id']}': (r['n'] as num?)?.toInt() ?? 0,
      };
      int? plannedSegments(Object? planJson) {
        try {
          final j = jsonDecode('$planJson');
          final segs = j is Map ? j['segments'] : null;
          return segs is List ? segs.length : null;
        } catch (_) {
          return null;
        }
      }

      for (final r in await db.query(
        'triathlon_session',
        columns: ['id', 'status', 'updated_at', 'finalized_at', 'plan_json'],
        distinct: true,
      )) {
        final id = '${r['id']}';
        // Same rule as hyrox: finalization is one-way, so a finalized local
        // race is never replaced by an import, however new.
        // The exception is a finalized race an interrupted import left without
        // all its segments: the next import has to be able to finish it.
        final planned = plannedSegments(r['plan_json']);
        final cutOff = planned != null && (haveSegments[id] ?? 0) < planned;
        if (r['status'] == 'discarded' ||
            (r['finalized_at'] != null && !cutOff)) {
          protectedTriathlons.add(id);
        }
        if (planned == null || cutOff) continue;
        triLastEdit[id] = (r['updated_at'] as num?)?.toInt() ?? 0;
      }
    } on DatabaseException {
      /* table absent in an older build of this file — nothing to protect */
    }
    var archiveSkipped = 0;
    int? archiveEdgeSec;
    var impAttached = false;
    var failed = true;
    Future<void> attachImp() async {
      await db.execute('ATTACH DATABASE ? AS imp', [path]);
      impAttached = true;
    }

    Future<void> detachImp() async {
      if (!impAttached) return;
      await debugBeforeDetach?.call();
      await db.execute('DETACH DATABASE imp');
      impAttached = false;
    }

    // Attempt every cleanup operation. Preserve the original restore error,
    // but surface a cleanup failure when the copy otherwise succeeded.
    Future<void> cleanupRestore({
      List<String> tempTables = const [],
      bool closeSource = false,
      required bool preserveError,
    }) async {
      Object? firstError;
      StackTrace? firstStack;
      Future<void> attempt(Future<void> Function() action) async {
        try {
          await action();
        } catch (error, stack) {
          firstError ??= error;
          firstStack ??= stack;
        }
      }

      for (final name in tempTables) {
        await attempt(() => db.execute('DROP TABLE IF EXISTS temp.$name'));
      }
      if (closeSource) {
        if (impAttached) {
          await attempt(() => db.execute('DETACH DATABASE imp'));
        }
        await attempt(src.close);
      }
      final error = firstError;
      if (!preserveError && error != null) {
        Error.throwWithStackTrace(error, firstStack!);
      }
    }

    String quoteSql(String name) => '"${name.replaceAll('"', '""')}"';
    String sourceColumn(String name) => 's.${quoteSql(name)}';
    String numericSql(String value) =>
        "typeof($value) IN ('integer', 'real')";

    Future<bool> mergeBulkTableAttached(String t) async {
      final exists = await db.rawQuery(
        "SELECT 1 FROM imp.sqlite_master WHERE type = 'table' AND name = ?",
        [t],
      );
      if (exists.isEmpty) return true;

      if (t == 'day_result') importedDays = <String>{};
      final destInfo = await db.rawQuery('PRAGMA main.table_info(${quoteSql(t)})');
      if (destInfo.isEmpty) return false;
      final sourceInfo = await db.rawQuery('PRAGMA imp.table_info(${quoteSql(t)})');
      final destColumns = [
        for (final column in destInfo) column['name'] as String,
      ];
      final sourceColumns = {
        for (final column in sourceInfo) column['name'] as String,
      };
      final maxRowid = Sqflite.firstIntValue(
        await db.rawQuery('SELECT MAX(rowid) FROM imp.${quoteSql(t)}'),
      );
      if (maxRowid == null) {
        counts[t] = 0;
        return true;
      }

      if (!sourceColumns.any(destColumns.contains)) return false;

      const deviceKeyed = {'samples', 'decoded_onehz', 'decoded_rr'};
      final isDeviceKeyed = deviceKeyed.contains(t);
      final sourceTsMs = sourceColumns.contains('ts_ms')
          ? sourceColumn('ts_ms')
          : 'NULL';
      final sourceDeviceId = sourceColumns.contains('device_id')
          ? sourceColumn('device_id')
          : 'NULL';
      final sourceRecTs = sourceColumns.contains('rec_ts')
          ? sourceColumn('rec_ts')
          : 'NULL';
      final sourceRrTsMs = sourceColumns.contains('rr_ts_ms')
          ? sourceColumn('rr_ts_ms')
          : 'NULL';
      final recoveredRecTs = t == 'decoded_rr'
          ? 'CASE WHEN $sourceRecTs IS NULL THEN '
              'CASE WHEN ${numericSql(sourceRrTsMs)} '
              'THEN CAST($sourceRrTsMs AS INTEGER) / 1000 ELSE NULL END '
              'ELSE $sourceRecTs END'
          : sourceRecTs;
      final keyTime = t == 'samples'
          ? (sourceColumns.contains('ts') ? sourceColumn('ts') : 'NULL')
          : t == 'decoded_rr'
              ? recoveredRecTs
              : sourceRecTs;
      final derivedTsMs =
          'CASE WHEN $sourceTsMs IS NULL THEN CAST($keyTime AS INTEGER) * 1000 '
          'ELSE $sourceTsMs END';
      final derivedDeviceId =
          'CASE WHEN $sourceTsMs IS NULL THEN COALESCE($sourceDeviceId, '
          "'$kPrimaryDeviceId') ELSE $sourceDeviceId END";

      final expressions = <String, String>{};
      for (final column in destColumns) {
        if (sourceColumns.contains(column)) {
          expressions[column] = sourceColumn(column);
        }
      }
      if (t == 'decoded_onehz') {
        if (destColumns.contains('on_wrist')) expressions['on_wrist'] = 'NULL';
        if (destColumns.contains('hr_valid')) expressions['hr_valid'] = 'NULL';
        if (destColumns.contains('skin_temp_c') &&
            sourceColumns.contains('skin_temp_c')) {
          final skinTemp = sourceColumn('skin_temp_c');
          expressions['skin_temp_c'] =
              'CASE WHEN ${numericSql(skinTemp)} AND $skinTemp <= -49.995 '
              'THEN NULL ELSE $skinTemp END';
        }
      }
      if (t == 'decoded_rr' && destColumns.contains('rec_ts')) {
        expressions['rec_ts'] = recoveredRecTs;
      }
      if (isDeviceKeyed && destColumns.contains('device_id')) {
        expressions['device_id'] = derivedDeviceId;
      }
      if (isDeviceKeyed && destColumns.contains('ts_ms')) {
        expressions['ts_ms'] = derivedTsMs;
      }
      final columns = [
        for (final column in destColumns)
          if (expressions.containsKey(column)) column,
      ];
      if (columns.isEmpty) return false;

      final filters = <String>[];
      if (t == 'decoded_rr') {
        // The oracle drops a beat with no rec_ts and no usable rr_ts_ms even
        // when ts_ms is present; letting it through fails NOT NULL for the
        // whole chunk.
        filters.add('NOT ($sourceRecTs IS NULL AND NOT (${numericSql(sourceRrTsMs)}))');
      }
      if (isDeviceKeyed) {
        filters.add('NOT ($sourceTsMs IS NULL AND NOT (${numericSql(keyTime)}))');
      }
      if (t == 'day_result') {
        // The oracle compares interpolated strings, before destination
        // affinity can coerce a foreign TEXT version such as '0100' to 100.
        filters.add('NOT EXISTS (SELECT 1 FROM temp._restore_protected_day_results p '
            'WHERE CAST(p.day_id AS TEXT) = CAST(${sourceColumn('day_id')} AS TEXT) AND '
            'CAST(p.algo_version AS TEXT) = CAST(${sourceColumn('algo_version')} AS TEXT))');
        filters.add('${sourceColumn('day_id')} NOT IN '
            '(SELECT day_id FROM temp._restore_kept_days)');
      }
      if (t == 'metric_series' ||
          t == 'metric_series_version' ||
          t == 'metric_method') {
        filters.add('NOT EXISTS (SELECT 1 FROM temp._restore_finalized_days p '
            'WHERE CAST(p.day_id AS TEXT) = CAST(${sourceColumn('date')} AS TEXT))');
        filters.add('${sourceColumn('date')} NOT IN '
            '(SELECT day_id FROM temp._restore_kept_days)');
      }
      final unbounded = filters.isEmpty ? '1' : filters.join(' AND ');
      final where = ['s.rowid > ?', 's.rowid <= ?', ...filters].join(' AND ');
      final selectSql = 'SELECT ${[
        for (final column in columns)
          '${expressions[column]} AS ${quoteSql(column)}',
      ].join(', ')} FROM imp.${quoteSql(t)} s WHERE $where';
      // Rowid order: when derived keys collide, the later source row wins, as
      // on the per-row path.
      final insertSql = 'INSERT OR REPLACE INTO main.${quoteSql(t)} '
          '(${columns.map(quoteSql).join(', ')}) $selectSql ORDER BY s.rowid';
      // Source rows whose write changes something: a key that is new here,
      // or one held with a different value in a column the copy writes.
      // changes() after the REPLACE counts an identical row too, so a second
      // restore of the same file would report every row as added.
      final pk = [
        for (final c in destInfo.where((c) => ((c['pk'] as num?) ?? 0) > 0)
            .toList()
          ..sort((a, b) => (a['pk'] as num).compareTo(b['pk'] as num)))
          c['name'] as String,
      ];
      // `observation` declares no key: what a REPLACE collides on is its
      // UNIQUE expression index, so that is the identity a row is matched by.
      final byIdentity = pk.isEmpty &&
          t == 'observation' &&
          const ['device_id', 'ts_ms', 'source_kind', 'vendor_key', 'key']
              .every(expressions.containsKey);
      final changedSql = (pk.isEmpty && !byIdentity) ||
              !pk.every(expressions.containsKey)
          ? null
          : 'SELECT COUNT(*) FROM imp.${quoteSql(t)} s WHERE $where AND '
              'NOT EXISTS (SELECT 1 FROM main.${quoteSql(t)} m WHERE ${[
              if (byIdentity) ...[
                'm.device_id = ${expressions['device_id']}',
                'm.ts_ms = ${expressions['ts_ms']}',
                'm.source_kind = ${expressions['source_kind']}',
                'COALESCE(m.vendor_key, m.key) = '
                    'COALESCE(${expressions['vendor_key']}, ${expressions['key']})',
              ] else
                for (final c in pk) 'm.${quoteSql(c)} = ${expressions[c]}',
              for (final c in columns)
                if (!pk.contains(c)) 'm.${quoteSql(c)} IS ${expressions[c]}',
            ].join(' AND ')})';

      // Small enough that a band-sync commit (which must land before the ACK)
      // never waits long behind one, and a salvage loses little to one
      // unreadable chunk.
      const chunkRows = 25000;
      var failed = true;
      var copied = 0;
      try {
        // Chunk ends by row count, not fixed rowid ranges: a legacy
        // `rec_ts INTEGER PRIMARY KEY` table has rowids near 1.8e9, which
        // fixed 25k ranges walked as ~70k mostly empty transactions.
        final ends = <int>[];
        for (var lo = _kBeforeEveryRowid;;) {
          final hi = Sqflite.firstIntValue(await db.rawQuery(
            'SELECT MAX(r) FROM (SELECT rowid AS r FROM imp.${quoteSql(t)} '
            'WHERE rowid > ? ORDER BY rowid LIMIT $chunkRows)',
            [lo],
          ));
          if (hi == null) break;
          ends.add(hi);
          lo = hi;
        }
        if (t == 'decoded_rr') {
          // The highest beat per second over the WHOLE source, not one chunk:
          // REPLACE renumbers rowids, so one second's beats can straddle
          // chunks out of order, and a per-chunk max would clear beats an
          // earlier chunk just restored.
          // Unlike the oracle's per-2k-page sweep, this also retains an earlier
          // high beat when a later oracle page carries only lower indices.
          await db.execute('DROP TABLE IF EXISTS temp._restore_rr_src_max');
          await db.execute('''CREATE TEMP TABLE _restore_rr_src_max
            (d TEXT, k INTEGER, m INTEGER, PRIMARY KEY (d, k))''');
          // Paged like the copy below, so a band-sync commit can land between
          // pages instead of waiting out a scan of the whole source.
          for (var i = 0; i < ends.length; i++) {
            // REPLACE with a LEFT JOIN rather than an UPSERT: Android 8-10
            // ship a system SQLite older than ON CONFLICT DO UPDATE.
            // GROUP BY ordinals, not d/k: a source column of the same name
            // would win over the alias.
            await db.execute('''INSERT OR REPLACE INTO temp._restore_rr_src_max
                (d, k, m)
              SELECT c.d, c.k, MAX(c.m, COALESCE(x.m, c.m))
              FROM (SELECT $derivedDeviceId AS d, $derivedTsMs AS k,
                      MAX(CAST(${sourceColumn('beat_index')} AS INTEGER)) AS m
                    FROM imp.${quoteSql(t)} s
                    WHERE s.rowid > ? AND s.rowid <= ? AND $unbounded
                      AND ${numericSql(sourceColumn('beat_index'))}
                    GROUP BY 1, 2) c
              LEFT JOIN temp._restore_rr_src_max x ON x.d = c.d AND x.k = c.k''',
                [i == 0 ? _kBeforeEveryRowid : ends[i - 1], ends[i]]);
          }
        }
        var lower = _kBeforeEveryRowid;
        for (final upper in ends) {
          final first = lower == _kBeforeEveryRowid;
          var pageChanged = 0;
          await db.transaction((txn) async {
            await beforePageCommit(txn);
            if (t == 'day_result' && first) {
              // Inside the first chunk's transaction, so a day the engine
              // finalizes while the restore runs is still protected.
              await txn.execute(
                  'DROP TABLE IF EXISTS temp._restore_protected_day_results');
              await txn.execute(
                  'CREATE TEMP TABLE _restore_protected_day_results AS '
                  'SELECT day_id, algo_version FROM main.day_result '
                  'WHERE $_ownFinalizedSql');
            }
            if (t == 'day_result') {
              await rearmDayUpgrades(txn);
              final days = await txn.rawQuery(
                'SELECT DISTINCT ${sourceColumn('day_id')} AS day_id '
                'FROM imp.${quoteSql(t)} s WHERE $where',
                [lower, upper],
              );
              importedDays?.addAll(
                days.map((row) => '${row['day_id']}'),
              );
            }
            final changing = changedSql == null
                ? null
                : Sqflite.firstIntValue(
                    await txn.rawQuery(changedSql, [lower, upper]));
            await txn.execute(insertSql, [lower, upper]);
            final wrote = Sqflite.firstIntValue(
                  await txn.rawQuery('SELECT changes()'),
                ) ??
                0;
            copied += wrote;
            pageChanged = changing ?? wrote;
            if (t == 'decoded_rr') {
              // Materialised and driven from the chunk's seconds, so the
              // delete walks decoded_rr's (device_id, ts_ms, beat_index) key
              // once per carried second. A correlated EXISTS over the CTE
              // scanned every local beat against every carried second.
              await txn.execute('DROP TABLE IF EXISTS temp._restore_rr_carried');
              await txn.execute('''CREATE TEMP TABLE _restore_rr_carried AS
                SELECT DISTINCT x.d AS d, x.k AS k, x.m AS m
                FROM (SELECT $derivedDeviceId AS d, $derivedTsMs AS k
                      FROM imp.${quoteSql(t)} s WHERE $where
                        AND ${numericSql(sourceColumn('beat_index'))}) c
                JOIN temp._restore_rr_src_max x ON x.d = c.d AND x.k = c.k''',
                  [lower, upper]);
              await txn.execute('''DELETE FROM main.decoded_rr WHERE rowid IN (
                SELECT r.rowid FROM temp._restore_rr_carried c
                JOIN main.decoded_rr r
                  ON r.device_id = c.d AND r.ts_ms = c.k AND r.beat_index > c.m)''');
              // A stale local beat removed here is a change to what is stored,
              // even when every beat the backup carries matches.
              pageChanged += Sqflite.firstIntValue(
                    await txn.rawQuery('SELECT changes()'),
                  ) ??
                  0;
              await txn.execute('DROP TABLE temp._restore_rr_carried');
            }
          });
          onPageCommitted();
          addChanged(t, pageChanged);
          lower = upper;
        }
        failed = false;
      } finally {
        await cleanupRestore(
          tempTables: [
            if (t == 'day_result') '_restore_protected_day_results',
            if (t == 'decoded_rr') ...[
              '_restore_rr_carried', '_restore_rr_src_max',
            ],
          ],
          preserveError: failed,
        );
      }
      counts[t] = copied;
      return true;
    }

    Future<bool> mergeBulkTable(String t) async {
      if (!bulkAvailable || !bulkTables.contains(t)) return false;
      await attachImp();
      try {
        return await mergeBulkTableAttached(t);
      } finally {
        // Never let a failed detach replace the table's result: after a good
        // copy its pages are committed and its count stands; after a failed
        // copy the copy's own error is the one worth reporting. `imp` stays
        // flagged attached, and the next table retries the detach before it
        // reads anything (see the loop), so no `src` read runs attached.
        try {
          await detachImp();
        } catch (e) {
          debugPrint('restore: detach after $t failed: $e');
        }
      }
    }

    // Replaces an importer's snapshot with the day the backup measured: bundle
    // and series in one transaction, so a restore cut short has either whole.
    Future<void> takeOverSnapshots() async {
      const series = ['metric_series', 'metric_series_version', 'metric_method'];
      final merged = (only ?? tables).toSet().difference(skip);
      if (keptSnapshots.isEmpty || !merged.containsAll(['day_result', ...series])) {
        return;
      }
      await detachImp();
      Future<Set<String>> srcCols(String t) async => {
            for (final c in await src.rawQuery('PRAGMA table_info($t)'))
              '${c['name']}',
          };
      final dayCols = await srcCols('day_result');
      if (dayCols.isEmpty) return;
      String flag(String c) => dayCols.contains(c) ? c : '0 AS $c';
      final cols = {
        for (final t in ['day_result', ...series])
          if ((await srcCols(t)).isNotEmpty) t: await destCols(t),
      };
      for (final day in keptSnapshots) {
        final rows = await src.rawQuery(
            'SELECT algo_version, ${flag('computed_at')}, ${flag('finalized')}, '
            '${flag('skipped')}, ${flag('partial')}, payload_json LIKE $_importedPayloadLike AS snap '
            'FROM day_result WHERE day_id = ?',
            [day]);
        if (rows.any((h) => h['algo_version'] is! int)) continue;
        // Only the row this build will serve, whole and as final as the
        // snapshot. A newer build's headline-only row stays out, and so does an
        // older import. A whole one refuses the day: a one-shot rescore there
        // changes the series and leaves the stamp.
        if (rows.any((h) =>
            (h['algo_version'] as int) > _servedAlgoCeiling &&
            h['partial'] != 1)) {
          continue;
        }
        final readable = [
          for (final h in rows)
            if ((h['algo_version'] as int) <= _servedAlgoCeiling) h,
        ];
        if (readable.isEmpty) continue;
        final served = readable.reduce((a, b) =>
            (a['algo_version'] as int) > (b['algo_version'] as int) ? a : b);
        final version = served['algo_version'] as int;
        if (served['snap'] == 1 ||
            served['finalized'] != 1 ||
            served['partial'] == 1 ||
            served['skipped'] == 1) {
          continue;
        }
        final incoming = {
          for (final MapEntry(key: t, value: dest) in cols.entries)
            t: [
              for (final row in await src.query(t,
                  where: '${t == 'day_result' ? 'day_id' : 'date'} = ?',
                  whereArgs: [day]))
                {
                  for (final e in row.entries)
                    if (dest.contains(e.key)) e.key: e.value,
                },
            ],
        };
        final carried = {
          for (final h in readable)
            if (h['snap'] != 1) h['algo_version'],
        };
        incoming['day_result']!
            .removeWhere((r) => !carried.contains(r['algo_version']));
        // The series carry no version of their own, so they must be known to be
        // that row's. A rescale writes a later row over an older stamp; a row
        // the stamp's own version was written after is not one.
        final stamp = incoming['metric_series_version']?.firstOrNull;
        final stamped = stamp?['algo_version'];
        if (stamp == null
            ? rows.length > 1
            : (stamp['source'] ?? 'band') != 'band' ||
                stamped is! int ||
                stamped > version ||
                rows.any((h) =>
                    h['algo_version'] == stamped &&
                    (h['computed_at'] as num? ?? 0) >
                        (served['computed_at'] as num? ?? 0))) {
          continue;
        }
        final changed = <String, int>{};
        await db.transaction((txn) async {
          await beforePageCommit(txn);
          // This device has its own row, maybe derived in the meantime.
          // An older empty marker is not one.
          final own = await txn.query('day_result',
              columns: ['day_id'],
              where: 'day_id = ? AND payload_json NOT LIKE $_importedPayloadLike '
                  'AND (skipped = 0 OR finalized = 1 OR algo_version >= ?)',
              whereArgs: [day, version],
              limit: 1);
          if (own.isNotEmpty) return;
          Map? bundle(List<Map<String, Object?>> from) {
            if (from.isEmpty) return null;
            try {
              return jsonDecode('${from.first['payload_json']}') as Map;
            } catch (_) {
              return null; // unreadable: no night window to compare
            }
          }

          final previous = bundle(await txn.query('day_result',
              columns: ['payload_json'],
              where: 'day_id = ? AND algo_version <= ?',
              whereArgs: [day, _servedAlgoCeiling],
              orderBy: 'algo_version DESC',
              limit: 1));
          for (final MapEntry(key: t, value: add) in incoming.entries) {
            changed[t] = await _countChangingRows(
                txn, t, await _primaryKeyColumns(txn, t), add, (_) => false);
          }
          await txn.delete('day_result',
              where: 'day_id = ? AND payload_json LIKE $_importedPayloadLike',
              whereArgs: [day]);
          for (final t in series) {
            await txn.delete(t, where: 'date = ?', whereArgs: [day]);
          }
          final batch = txn.batch();
          for (final MapEntry(key: t, value: add) in incoming.entries) {
            for (final row in add) {
              batch.insert(t, row, conflictAlgorithm: ConflictAlgorithm.replace);
            }
          }
          await batch.commit(noResult: true);
          await rearmDayUpgrades(txn);
          await ActivityStore.queueNapsCoveredBy(
              txn,
              day,
              bundle([
                    for (final row in incoming['day_result']!)
                      if (row['algo_version'] == version) row,
                  ]) ??
                  const {},
              previous: previous);
          // Naps decided here go into the new bundle too.
          if ((await txn.query('sleep_nap',
                  columns: ['day_id'],
                  where: 'day_id = ?',
                  whereArgs: [day],
                  limit: 1))
              .isNotEmpty) {
            await ActivityStore.markDayChanged(txn, day);
          }
        });
        onPageCommitted();
        if (changed.isEmpty) continue;
        importedDays?.add(day);
        changed.forEach((t, n) {
          addChanged(t, n);
          counts[t] = (counts[t] ?? 0) + incoming[t]!.length;
        });
      }
    }

    try {
      // Never for a damaged-file salvage: the bulk copy reads the whole source
      // table before its first insert, so one bad page lost all of it.
      if (!debugRowByRowMerge && !tolerant) {
        await attachImp();
        bulkAvailable = true;
      }
      await db.transaction((txn) async {
        finalizedDays.addAll({
          for (final r in await txn.query(
            'day_result',
            columns: ['day_id'],
            where: _ownFinalizedSql,
            distinct: true,
          ))
            '${r['day_id']}',
        });
        keptSnapshots.addAll({
          for (final r in await txn.query(
            'day_result',
            columns: ['day_id'],
            where: 'payload_json LIKE $_importedPayloadLike',
            distinct: true,
          ))
            '${r['day_id']}',
        });
        if (bulkAvailable) {
          await txn.execute('DROP TABLE IF EXISTS temp._restore_finalized_days');
          await txn.execute('CREATE TEMP TABLE _restore_finalized_days AS '
              'SELECT day_id FROM main.day_result WHERE $_ownFinalizedSql');
          await txn.execute('DROP TABLE IF EXISTS temp._restore_kept_days');
          await txn.execute('CREATE TEMP TABLE _restore_kept_days AS '
              'SELECT DISTINCT day_id FROM main.day_result '
              'WHERE payload_json LIKE $_importedPayloadLike');
        }
      });
      // The attach above only proved the file attaches; `src` reads next.
      await detachImp();
      await debugBeforeSourceReads?.call(src);
      if ((only ?? tables).contains(SubstrateArchive.table)) {
        try {
          await SubstrateArchive.adoptPolicy(src, db);
        } catch (_) {
          if (!tolerant) rethrow;
        }
        // The data edge this database will have once the import lands — the
        // one the next housekeeping evicts the archive against.
        int? srcEdge;
        try {
          srcEdge = Sqflite.firstIntValue(
            await src.rawQuery(
              'SELECT MAX(rec_ts) FROM decoded_onehz '
              'WHERE rec_ts > 0 AND rec_ts <= ? AND $kPrimaryBandSourceSql',
              [maxDataEdgeSec()],
            ),
          );
        } on DatabaseException {
          srcEdge = null;
        }
        final localEdge = await lastDecodedRecTs();
        archiveEdgeSec = localEdge == null
            ? srcEdge
            : (srcEdge == null || localEdge > srcEdge ? localEdge : srcEdge);
      }
      for (final t in (only ?? tables)) {
        progress?.phase = t;
        if (skip.contains(t)) {
          counts[t] = 0;
          continue;
        }
        if (t == 'raw_archive') {
          try {
            await detachImp(); // a detach a bulk table left failed
            counts[t] = await _mergeRawArchive(src, db,
                beforePageCommit: beforePageCommit,
                onPageCommitted: onPageCommitted,
                onRowsAdded: (n) => addChanged(t, n),
                tolerant: tolerant);
          } catch (_) {
            if (!tolerant) rethrow;
            counts[t] = 0;
          }
          continue;
        }
        try {
          // A bulk table whose detach failed left `imp` attached: retry it
          // first, so a still-stuck attach fails THIS table's turn instead of
          // its `src` reads running exposed to the lock.
          await detachImp();
          if (await mergeBulkTable(t)) continue;
          // The bulk copy can decline after it attached, and its own detach
          // may have failed: retry before the per-row reader touches `src`.
          await detachImp();
          // PAGED SOURCE READ — never `SELECT *` a whole table.
          //
          // This used to be a single `src.query(t)`. sqflite serialises an entire
          // result set into Java objects on the platform side BEFORE any of it
          // crosses the channel, so importing another device's `decoded_onehz`
          // (86,400 rows per day of history) materialised the whole table on the
          // 256 MB Dalvik heap at once — and then held it live for the duration
          // of the insert loop below. That is the production
          // `java.lang.OutOfMemoryError` seen on 0.9.19 from ImportScreen
          // ("target footprint 268435456, growth limit 268435456"); the OOM
          // surfaced on whichever thread happened to allocate next, which is why
          // it was blamed on a BLE binder callback.
          //
          // Keyset pagination on `rowid` (none of these tables is WITHOUT ROWID),
          // NOT LIMIT/OFFSET — OFFSET re-scans the skipped prefix on every page,
          // which is quadratic over a full history.
          // `_rowid` is aliased into the projection so the cursor can advance;
          // it is filtered straight back out when the row is rebuilt below,
          // because the `cols.contains(e.key)` guard only admits real
          // destination columns and no table has a column by that name.
          // A substrate_archive row is a whole compressed day, so it is paged
          // small, and its blob is NEVER in the page: one oversized row is
          // more than an Android cursor window holds. [restoreRows] reads each
          // blob in chunks instead (see [SubstrateArchive.readBlob]).
          final isArchive = t == SubstrateArchive.table;
          final pageSize = isArchive ? 8 : 2000;
          const rowidKey = '_rowid';
          var lastRowid = _kBeforeEveryRowid;
          final projection = isArchive
              ? SubstrateArchive.metaColumns.join(', ')
              : '*';
          // A salvage shrinks the page on a read error, to get every row up to
          // the damaged one. ponytail: rows past it stay in the quarantined
          // file; a backwards walk would reach the tail if that ever matters.
          var limit = pageSize;
          Future<List<Map<String, Object?>>> nextPage() async {
            for (;;) {
              try {
                return await src.rawQuery(
                  'SELECT rowid AS $rowidKey, $projection FROM $t '
                  'WHERE rowid > ? ORDER BY rowid ASC LIMIT ?',
                  [lastRowid, limit],
                );
              } on DatabaseException {
                if (!tolerant || limit == 1) rethrow;
                limit ~/= 2;
              }
            }
          }

          List<Map<String, Object?>> firstPage;
          try {
            firstPage = await nextPage();
          } on DatabaseException catch (e) {
            // ONLY "this export doesn't carry that table" is skippable. A blanket
            // catch here made every read failure — corruption, a truncated or
            // malformed source file, an I/O error — look identical to an absent
            // table: the table was skipped, `counts[t]` was never set, and the
            // summed total then reported a PARTIAL import as a success. Silent
            // partial success on someone's health history is the worst available
            // outcome, so anything that is not a missing table now propagates.
            if (e.isNoSuchTableError()) continue;
            rethrow;
          }
          if (t == 'day_result') importedDays = <String>{};
          if (firstPage.isEmpty) {
            counts[t] = 0;
            continue;
          }
          final cols = await destCols(t);
          if (cols.isEmpty) continue; // table absent in THIS build
          final sourceHasActivityDecisions = (t == 'sleep_nap' || t == 'sessions') &&
              (await src.query('sqlite_master', columns: ['name'],
                where: "type = 'table' AND name = 'activity_suggestions'"))
                  .isNotEmpty;
          // FINALIZED-DAY PROTECTION: a local day_result row with finalized=1 is
          // LOCKED (this device's own fully-derived history — the long-term
          // system of record). A foreign export merged with REPLACE must never
          // clobber it on a (day_id, algo_version) collision; non-finalized rows
          // keep the plain REPLACE behavior (the import may well be fresher).
          var protectedKeys = const <String>{};
          if (t == 'day_result') {
            final fin = await db.query(
              'day_result',
              columns: ['day_id', 'algo_version'],
              where: _ownFinalizedSql,
            );
            protectedKeys = {
              for (final r in fin) '${r['day_id']}|${r['algo_version']}',
            };
          }
          // v63 dropped skinTempRaw coverage built from skin_temp_raw (u16@68).
          // A backup from before decoded_onehz had skin_temp_cand carries
          // those intervals, and the migration never runs again on restore.
          final dropSkinTempRawCoverage = t == 'device_coverage' &&
              !(await src.rawQuery('PRAGMA table_info(decoded_onehz)'))
                  .any((c) => c['name'] == 'skin_temp_cand');
          // live_coverage is a SUM with no natural key, so a REPLACE on `id`
          // would clobber or double-count local windows. Key on the window.
          String coverageKey(Map<String, Object?> r) =>
              '${r['start_ts']}|${r['end_ts']}|'
              '${r['source'] ?? kStepSourceBand}|'
              '${r['device_id'] ?? kPrimaryDeviceId}';
          final haveCoverage = <String>{
            if (t == 'live_coverage')
              for (final r in await db.query(
                'live_coverage',
                columns: ['start_ts', 'end_ts', 'source', 'device_id'],
              ))
                coverageKey(r),
          };
          // Phone rows are a per-day SNAPSHOT (replacePhoneCoverageForDay), not
          // windows: a backup taken mid-hour holds a partial current-hour row
          // whose key differs from the full hour this device has since written,
          // and same-device phone rows sum. So a day this device already has a
          // phone snapshot for keeps it whole; the backup's only fills days
          // with none.
          final havePhoneDays = <String>{
            if (t == 'live_coverage')
              for (final r in await db.query(
                'live_coverage',
                columns: ['day'],
                where: 'source = ?',
                whereArgs: [kStepSourcePhone],
                distinct: true,
              ))
                '${r['day']}',
          };
          // sync_cursor is this install's own bookkeeping, so a row it already
          // has wins. A backup's older copy would otherwise lower the prune edge
          // (which is only ever raised): the derive engine would then stop
          // treating a restored day whose rows end at the backup moment as
          // truncated, and overwrite its finalized full-day result from that
          // partial substrate. The prune edge takes the higher of the two;
          // every other key the backup has that this install lacks still comes
          // across, which is what a restore onto a new phone needs.
          final localCursors = <String, String?>{
            if (t == 'sync_cursor')
              for (final r in await db.query(
                'sync_cursor',
                columns: ['name', 'value'],
              ))
                '${r['name']}': r['value'] as String?,
          };
          // sleep_user_profile is an accumulator (one fold per finalized
          // night), so the local-wins rule below would let a few local nights
          // throw away a backup's months. The side that folded more nights
          // keeps it; restored nights arrive finalized and never re-fold.
          final localProfileNights = t == 'baselines'
              ? SleepProfilePolicy.foldedDays(
                  (await LocalDb.baseline('sleep_user_profile'))?['payload_json']
                      as String?,
                ).length
              : 0;
          // Hand-entered rows the user may have edited since the backup was
          // taken. A plain REPLACE handed every colliding key back to the
          // backup's older copy: a rewritten journal note, a corrected lab
          // value or sleep window, a finished workout turned back into the
          // 'live' one a mid-workout backup caught. So the newer side keeps
          // the key; a table with no edit stamp keeps the local row, and a
          // restore only adds what this install has lost.
          //
          // Snapshotted BEFORE the table merges, so a key the backup fills in
          // on page 1 does not read as "local" on page 2.
          final edited = _restoreEditedKeys[t];
          final localEdits = <String, int>{};
          String editKey(Map<String, Object?> r) =>
              [for (final c in edited!.$1) '${r[c]}'].join('|');
          if (edited != null) {
            final keys = edited.$1.join(', ');
            final stamp = edited.$2 == null
                ? '0'
                : 'MAX(COALESCE(${edited.$2}, 0))';
            for (final r in await db.rawQuery(
              'SELECT $keys, $stamp AS f FROM $t GROUP BY $keys',
            )) {
              localEdits[editKey(r)] = (r['f'] as num?)?.toInt() ?? 0;
            }
            // Also seed deletion tombstones for `alarms` so an older unified
            // backup cannot resurrect an alarm deleted locally on this install.
            if (t == 'alarms') {
              for (final r in await db.query(
                'sync_cursor',
                columns: ['name', 'value'],
                where: "name LIKE '$_kAlarmDeletedPrefix%'",
              )) {
                final deletedId =
                    (r['name'] as String).substring(_kAlarmDeletedPrefix.length);
                final deletedAt = int.tryParse('${r['value']}') ?? 0;
                final prev = localEdits[deletedId];
                if (prev == null || deletedAt > prev) {
                  localEdits[deletedId] = deletedAt;
                }
              }
            }
          }
          // Sets already replaced wholesale by a newer backup copy — the
          // local set is cleared once, on the first row, never per page.
          final replacedSets = <String>{};
          var copied = 0;
          final pk = await _primaryKeyColumns(db, t);
          var page = firstPage;
          // ONE TRANSACTION PER PAGE, not per table. The whole-table transaction
          // this replaces could only ever commit if the entire table fit in
          // memory first, which is the bug. Per-page commits keep peak residency
          // at one page, and the import stays safe to interrupt or repeat: every
          // write is INSERT OR REPLACE keyed on the row's own identity, so a
          // re-run converges to the same state, and each decoded_onehz row's
          // orphan guard is still queued in the SAME transaction as the row it
          // guards — the invariant that matters is per-row, not per-table.
          while (page.isNotEmpty) {
            // A confirmed activity belongs to its review decision even when the
            // user moved its window. Match by that identity, not just overlap.
            // Read only the owners for this page; older backups have no ledger.
            final activityOwners = <String, List<String>>{};
            if (sourceHasActivityDecisions) {
              final kind = t == 'sleep_nap' ? 'nap' : 'workout';
              final links = [for (final r in page)
                t == 'sleep_nap' ? '${r['day_id']}:${r['start_ts']}' : r['id'] as String];
              for (final chunk in _sqlVarChunks(links)) {
                final owners = await src.query('activity_suggestions',
                  columns: ['id', 'linked_id'],
                  where: "kind = '$kind' AND status = 'confirmed' AND "
                      "linked_id IN (${List.filled(chunk.length, '?').join(',')})",
                  whereArgs: chunk);
                for (final owner in owners) {
                  activityOwners.putIfAbsent(owner['linked_id'] as String, () => [])
                      .add(owner['id'] as String);
                }
              }
            }
            var pageChanged = 0;
            await db.transaction((txn) async {
              // Rotate atomically with the first committed page. A killed
              // process must not leave old scratch valid after partial restore.
              await beforePageCommit(txn);
              if (t == 'day_result') await rearmDayUpgrades(txn);
              if (t == SubstrateArchive.table) {
                final r = await SubstrateArchive.restoreRows(
                  txn,
                  src,
                  [
                    for (final r in page)
                      {
                        for (final e in r.entries)
                          if (cols.contains(e.key)) e.key: e.value,
                      },
                  ],
                  tolerant: tolerant,
                  dataEdgeSec: archiveEdgeSec,
                );
                copied += r.copied;
                archiveSkipped += r.skipped;
                return;
              }
              // CHUNKED, for the same reason commitSyncBatch chunks: sqflite
              // serialises a whole batch's args into ONE platform message, and
              // the orphan guard below adds an op per decoded_onehz row on top.
              const chunkOps = 4000;
              var batch = txn.batch();
              var ops = 0;
              Future<void> flush() async {
                if (ops == 0) return;
                await batch.commit(noResult: true);
                batch = txn.batch();
                ops = 0;
              }

              final rows = <Map<String, Object?>>[];
              for (final r in page) {
                final row = <String, Object?>{
                  for (final e in r.entries)
                    if (cols.contains(e.key)) e.key: e.value,
                };
                if (row.isEmpty) continue;
                // An external backup's estimate may predate the running-pace
                // guard and cannot be told apart (see
                // clearPreGuardVo2maxEstimates); a rebuild of this phone's own
                // file keeps its own. Sessions already here are skipped by the
                // edit rule below, so only sessions new to this phone land.
                if (t == 'sessions' &&
                    dropHealthCursors &&
                    row.containsKey('vo2max_estimate')) {
                  row['vo2max_estimate'] = null;
                }
                if (t == 'sleep_nap' || t == 'sessions') {
                  var keepLocalDecision = false;
                  final link = t == 'sleep_nap'
                      ? '${row['day_id']}:${row['start_ts']}' : row['id'];
                  final owners = activityOwners[link];
                  for (final chunk in _sqlVarChunks(owners ?? <String>[])) {
                    final decided = await txn.query('activity_suggestions',
                      columns: ['id'],
                      where: "status != 'pending' AND "
                          "id IN (${List.filled(chunk.length, '?').join(',')})",
                      whereArgs: chunk, limit: 1);
                    if (decided.isNotEmpty) {
                      keepLocalDecision = true;
                      break;
                    }
                  }
                  if (keepLocalDecision) {
                    // The decision merge below keeps this local answer. Do not
                    // import the losing answer's activity, including after discard.
                    // Recompose any day bundle that the backup may bring back.
                    if (t == 'sleep_nap') {
                      await ActivityStore.markDayChanged(txn, row['day_id'] as String);
                    }
                    continue;
                  }
                }
                if (t == 'sleep_nap') {
                  final local = await txn.query('sleep_nap',
                    where: 'start_ts < ? AND end_ts > ? AND created_at >= ?',
                    whereArgs: [row['end_ts'], row['start_ts'], row['created_at']]);
                  // A newer local correction has already answered this window.
                  if (local.isNotEmpty) continue;
                }
                if (edited != null) {
                  final key = editKey(row);
                  var mine = localEdits[key];
                  // Re-read current alarm timestamp and deletion tombstone
                  // inside `txn` so a concurrent UI edit or deletion committed
                  // after the pre-loop snapshot cannot be undone by restore.
                  if (t == 'alarms') {
                    final alarmId = '${row['id']}';
                    final liveRow = await txn.query(
                      'alarms',
                      columns: ['updated_at'],
                      where: 'id = ?',
                      whereArgs: [alarmId],
                      limit: 1,
                    );
                    if (liveRow.isNotEmpty) {
                      final ts =
                          (liveRow.single['updated_at'] as num?)?.toInt() ?? 0;
                      if (mine == null || ts > mine) mine = ts;
                    }
                    final liveTomb = await txn.query(
                      'sync_cursor',
                      columns: ['value'],
                      where: 'name = ?',
                      whereArgs: ['$_kAlarmDeletedPrefix$alarmId'],
                      limit: 1,
                    );
                    if (liveTomb.isNotEmpty) {
                      final ts =
                          int.tryParse('${liveTomb.single['value']}') ?? 0;
                      if (mine == null || ts > mine) mine = ts;
                    }
                  }
                  if (mine != null) {
                    final stamp = edited.$2;
                    final theirs =
                        stamp == null ? null : (row[stamp] as num?)?.toInt();
                    if (theirs == null || theirs <= mine) continue;
                    // The backup's day is newer, and a day's fields are a SET:
                    // patching it row by row would keep a field the backup's
                    // version had already removed.
                    if (t == 'journal_metric' && replacedSets.add(key)) {
                      batch.delete(t, where: 'date = ?', whereArgs: [row['date']]);
                      if (++ops >= chunkOps) await flush();
                    }
                  }
                }
                if (t == 'activity_suggestions') {
                  final local = await txn.query(t, where: 'id = ?', whereArgs: [row['id']], limit: 1);
                  if (local.isNotEmpty && (local.single['status'] != 'pending' ||
                      (row['status'] == 'pending' &&
                       (local.single['updated_at'] as int) >= (row['updated_at'] as int)))) { continue; }
                }
                if (t == 'activity_review_meta') {
                  final local = await txn.query(t, limit: 1);
                  if (local.isNotEmpty) {
                    final old = local.single;
                    final a = old['activated_at'] as int, b = row['activated_at'] as int;
                    row['activated_at'] = a < b ? a : b;
                    row['revision'] = (old['revision'] as int) + (row['revision'] as int) + 1;
                  }
                }

                if (dropSkinTempRawCoverage && row['signal'] == 'skinTempRaw') {
                  continue;
                }
                if (t == 'device_coverage') {
                  // an export's open interval carries a stale end; the longer
                  // reach wins so a restore never shrinks live ownership.
                  final ex = await txn.query('device_coverage',
                      columns: ['end_ts'],
                      where: 'device_id = ? AND signal = ? AND start_ts = ?',
                      whereArgs: [row['device_id'], row['signal'], row['start_ts']]);
                  if (ex.isNotEmpty && (ex.first['end_ts'] as int) > (row['end_ts'] as int)) {
                    row['end_ts'] = ex.first['end_ts'];
                  }
                }
                if (t == 'decoded_onehz') {
                  // A pre-v46 export still carries the retired columns as
                  // VALUES (the disproven on_wrist/hr_valid reads and the
                  // -50.00 °C skin-temp error sentinel). Importing them
                  // verbatim would reinstate exactly the rows the v46
                  // data-retirement cleaned, so the same rule applies at this
                  // boundary — the migration only runs on version bumps and
                  // never sees imported rows.
                  if (cols.contains('on_wrist')) row['on_wrist'] = null;
                  if (cols.contains('hr_valid')) row['hr_valid'] = null;
                  final st = row['skin_temp_c'];
                  if (st is num && st <= -49.995) row['skin_temp_c'] = null;
                }
                // THE PRIMARY DEVICE IS NOT PORTABLE. Its `remote_id` is a
                // per-install handle — a CBPeripheral UUID that is unique to
                // the phone AND the app install on iOS, a rotating RPA on
                // Android — so a foreign export's copy names a peripheral this
                // phone cannot connect to. Importing it would REPLACE the local
                // pairing (id `''` is the primary, permanently) and leave the
                // app claiming a band that is not there. A restore onto the
                // same install needs nothing from here: the row is already
                // present, and the SharedPreferences mirror re-establishes it
                // if the database was rebuilt.
                //
                // HOW the band is worn is the person's, not the install's, and
                // `step_calibration*` (keyed by it) does come across — so the
                // explicit choice rides along onto a local row that has none.
                if (t == 'device' && row['id'] == kPrimaryDeviceId) {
                  final w = row['wearing'];
                  final ts = row['wearing_set_ts'];
                  if (w is num && ts is num) {
                    // No band paired yet (the usual new-phone restore runs at
                    // Welcome, before pairing): nothing to update, so it waits
                    // for the pairing to adopt it.
                    final local = await txn.query('device',
                        columns: ['id'],
                        where: 'id = ?',
                        whereArgs: [kPrimaryDeviceId]);
                    if (local.isEmpty) {
                      restoredWornOn = ['', '${w.toInt()}', '${ts.toInt()}'];
                    } else {
                      batch.rawUpdate(_adoptWearingSql,
                          [w.toInt(), ts.toInt(), kPrimaryDeviceId]);
                      if (++ops >= chunkOps) await flush();
                    }
                  }
                  continue;
                }
                // A SENSOR'S HANDLE IS NOT PORTABLE EITHER, for the same
                // reason, but its row is: it names the `device_id` its
                // history carries. So the row comes across WITHOUT the
                // `remote_id`. Kept verbatim, it would never connect, and
                // because a sensor's id is minted from that handle
                // (`HrsLink.mintDeviceId`) re-pairing the same strap here
                // writes a NEW row instead of overwriting it — two such rows
                // filled the sensor cap and refused every pair until each was
                // forgotten by hand. Every link already refuses to arm a row
                // with no handle, and `sensorCapReached` does not count one.
                // A row this phone already has is its own live pairing and
                // stays untouched: replacing it would blank a working handle.
                if (t == 'device') {
                  final local = await txn.query('device',
                      columns: ['id'], where: 'id = ?', whereArgs: [row['id']]);
                  if (local.isNotEmpty) continue;
                  row['remote_id'] = null;
                }
                // One-time alarms belong to the band they were set for
                // (matching backup_extras.dart's `alarm_once` policy): exclude
                // them from external backup restores (`!tolerant`), while
                // keeping them on same-install rebuild salvage (`tolerant`).
                if (t == 'alarms' &&
                    !tolerant &&
                    (((row['weekdays_mask'] as num?)?.toInt() ?? 0) & 0x7F) ==
                        0) {
                  continue;
                }
                // same bounds as deleteOutOfRangeGarminObservations; checked
                // per page so a kill mid-restore cannot leave a bad row behind.
                if (t == 'observation' &&
                    row['source_kind'] == 'vendor' &&
                    row['attribution'] == 'Garmin') {
                  final v = row['value'];
                  if (v is num) {
                    final bad = switch (row['vendor_key']) {
                      'resting_hr' => v < 25 || v > 230,
                      'spo2_avg' => v < 1 || v > 100,
                      'respiration_avg' => v > 60,
                      'stress_avg' => v > 100,
                      _ => false,
                    };
                    if (bad) continue;
                  }
                }
                if (t == 'sync_cursor') {
                  final name = '${row['name']}';
                  // Only a successful restore on THIS install establishes it.
                  if (name == _kSettingsImported || name == _kSettingsPending) continue;
                  // Whether THIS phone's estimates were cleaned is local fact.
                  if (name == _kVo2maxPaceGuardCursor) continue;
                  // describes the backup's rows, not this install's.
                  if (name.startsWith('garmin_range_reconciled:')) continue;
                  // Local alarm deletion tombstones belong to this install on
                  // external restore; same-install salvage keeps them.
                  if (!tolerant &&
                      (name.startsWith(_kAlarmDeletedPrefix) ||
                          name == _kAlarmDeletedWeekdaysCursor ||
                          name == alarmSnapshot ||
                          name == alarmPendingMirror)) {
                    continue;
                  }
                  // What was written into ONE phone's health store is not
                  // portable: carrying it makes exportAll skip every day up to
                  // the old phone's cursor, so this phone never gets them.
                  // Only on an external restore: a rebuild salvages this
                  // phone's own cursors and must keep them.
                  if (dropHealthCursors && _kHealthStoreCursors.contains(name)) {
                    continue;
                  }
                  if (localCursors.containsKey(name)) {
                    if (name != kDecodedPrunedBeforeCursor) continue;
                    final mine = int.tryParse('${localCursors[name]}');
                    final theirs = int.tryParse('${row['value']}');
                    if (theirs == null || (mine != null && theirs <= mine)) {
                      continue;
                    }
                  }
                }
                if (t == 'hyrox_session' &&
                    isHyroxProtected('${row['id']}', row)) {
                  skippedHyrox.add('${row['id']}');
                  continue; // locally discarded/finalized, or newer than the snapshot
                }
                if (t == 'hyrox_session') {
                  // The session pass runs before the segment pass and FKs are
                  // off: a replaced parent would keep local segment rows the
                  // backup does not carry. Delete them so the restored race
                  // shows exactly the backup's segments. Skipped (protected)
                  // sessions never reach here, so their segments stay protected.
                  // MUST run on the transaction (txn), not db — calling db.*
                  // inside db.transaction deadlocks.
                  // Kept aside first: the same segments written back are not
                  // a change (see [_countChangingRows]).
                  final segPk = await _primaryKeyColumns(txn, 'hyrox_segment');
                  final gone = removedBeforeWrite['hyrox_segment'] ??= {};
                  for (final r in await txn.query('hyrox_segment',
                      where: 'session_id = ?', whereArgs: ['${row['id']}'])) {
                    gone[[for (final c in segPk) _storedKeyPart(r[c])]
                        .join('\u0000')] = r;
                  }
                  await txn.delete(
                    'hyrox_segment',
                    where: 'session_id = ?',
                    whereArgs: ['${row['id']}'],
                  );
                }
                if (t == 'hyrox_segment' &&
                    (isHyroxProtected('${row['session_id']}', null) ||
                        skippedHyrox.contains('${row['session_id']}'))) {
                  continue; // parent skipped — the segments follow its verdict
                }
                if (t == 'triathlon_session' &&
                    triProtected('${row['id']}', row)) {
                  // Locally discarded, or newer than the snapshot. Its
                  // segments are skipped with it: the parent table is merged
                  // first, so the verdict is already known when they arrive.
                  skippedTriathlons.add('${row['id']}');
                  continue;
                }
                if (t == 'triathlon_segment' &&
                    (protectedTriathlons.contains('${row['session_id']}') ||
                        skippedTriathlons.contains('${row['session_id']}'))) {
                  continue;
                }
                if (t == 'day_result') {
                  if (protectedKeys.contains(
                    '${row['day_id']}|${row['algo_version']}',
                  )) {
                    continue; // locally finalized — never overwritten by import
                  }
                  if (keptSnapshots.contains('${row['day_id']}')) continue;
                  importedDays?.add('${row['day_id']}');
                }
                if ((t == 'metric_series' ||
                        t == 'metric_series_version' ||
                        t == 'metric_method') &&
                    (finalizedDays.contains('${row['date']}') ||
                        keptSnapshots.contains('${row['date']}'))) {
                  continue;
                }
                if (t == 'live_coverage') {
                  row.remove('id');
                  if (row['source'] == kStepSourcePhone &&
                      havePhoneDays.contains('${row['day']}')) {
                    continue;
                  }
                  if (!haveCoverage.add(coverageKey(row))) continue;
                }
                // A note whose stretch was redrawn has another start, so the key
                // alone does not find it: overlap does. The later edit stays.
                if (t == 'stress_note') {
                  const over = 'start_sec != ? AND start_sec < ? AND end_sec > ?';
                  final span = [
                    row['start_sec'],
                    row['end_sec'],
                    row['start_sec'],
                  ];
                  final mine = await txn.query(t,
                      where: '$over AND updated_at >= ?',
                      whereArgs: [...span, row['updated_at']],
                      limit: 1);
                  if (mine.isNotEmpty) continue;
                  batch.delete(t, where: over, whereArgs: span);
                }
                // A LEGACY export's decoded_rr carries no rec_ts column; derive
                // it from rr_ts_ms (= rec_ts*1000) so the NOT NULL PK column is
                // always populated. SQLite storage classes are per VALUE, not per
                // column, so a foreign export can hand back a String where
                // INTEGER is declared — a bare `as num` there throws inside the
                // transaction and takes the whole restore down with it. Leave a
                // non-numeric value alone and let the row fail its own NOT NULL
                // check instead of aborting every other row's import.
                if (t == 'decoded_rr' && row['rec_ts'] == null) {
                  final rrTsMs = row['rr_ts_ms'];
                  if (rrTsMs is! num) {
                    // Nothing to key this beat by. Dropping the one row keeps the
                    // rest of the restore alive; letting it through would fail
                    // the NOT NULL check inside the transaction and take every
                    // other row on the page down with it.
                    continue;
                  }
                  row['rec_ts'] = rrTsMs.toInt() ~/ 1000;
                }
                // A PRE-v47 EXPORT CARRIES NO `device_id` / `ts_ms`. Left
                // alone they take the column DEFAULTS — ('', 0) — so every
                // imported row would collide on ONE primary key and REPLACE
                // the whole table down to a single row. Derive the key exactly
                // as [_rekeyTableByDevice] does: the primary band, and the
                // row's own time in ms. AFTER the rec_ts recovery above, which
                // is what decoded_rr's key is built from.
                // NAMED, not sniffed off `ts_ms`: `workout_route` declares that
                // column too and is in the merge list, but it was never re-keyed —
                // it has no `device_id` and no `rec_ts`, so a null `ts_ms` there
                // falls to the `t0 is! num` drop below and the route point vanishes
                // without a word. NOT NULL keeps that unreachable from a database
                // this app wrote; the table NAME is what keeps it unreachable after
                // the next schema change.
                const deviceKeyed = {'samples', 'decoded_onehz', 'decoded_rr'};
                if (deviceKeyed.contains(t) && row['ts_ms'] == null) {
                  row['device_id'] ??= kPrimaryDeviceId;
                  final t0 = row[t == 'samples' ? 'ts' : 'rec_ts'];
                  // Non-numeric (storage classes are per VALUE in a foreign
                  // export) ⇒ drop the one row rather than key it at 0, where
                  // it would REPLACE another row that genuinely belongs there.
                  if (t0 is! num) continue;
                  row['ts_ms'] = t0.toInt() * 1000;
                }
                rows.add(row);
              }
              // REPLACE the beat set for a colliding second, don't patch it.
              // decoded_rr is keyed by (device_id, ts_ms, beat_index), so a
              // row-by-row replace-insert only overwrites the indices the
              // foreign export actually reaches: importing [500] over a local [700, 710, 720]
              // leaves beats 1 and 2 behind and hands that second a spliced
              // foreign/local RR series — silently wrong RMSSD, out of a restore.
              // [_queueDecodedOneHz] guards the identical hazard on the write
              // path with a DELETE ahead of its inserts.
              //
              // Here the delete has to TRAIL the inserts and be bounded by the
              // highest index this page carried, because a second's beats can
              // straddle a page boundary: a leading `DELETE WHERE rec_ts = ?` on
              // page 2 would wipe the beats page 1 just imported. Trailing +
              // bounded is idempotent across the split — page 1 inserts 0,1 and
              // clears >1; page 2 inserts 2,3 and clears >3 — and beat_index is
              // dense by construction, so "everything past the last one" is
              // exactly the stale local tail.
              // v47: keyed on (device_id, ts_ms), the beat's real key — so the
              // tail sweep can only ever clear the WRITING device's stale
              // beats, never the other band's for the same second.
              final highestBeat = <(Object?, Object?), int>{};
              // A device with its own finalized history keeps its own
              // baselines (the frozen movement floor among them).
              bool keepsLocal(Map<String, Object?> row) =>
                  t == 'baselines' &&
                  (row['key'] == 'sleep_user_profile'
                      ? SleepProfilePolicy.foldedDays(
                                  row['payload_json'] as String?)
                              .length <=
                          localProfileNights
                      : finalizedDays.isNotEmpty);
              pageChanged = await _countChangingRows(
                  txn, t, pk, rows, keepsLocal,
                  before: removedBeforeWrite[t] ?? const {});
              for (final row in rows) {
                batch.insert(
                  t,
                  row,
                  conflictAlgorithm: keepsLocal(row)
                      ? ConflictAlgorithm.ignore
                      : ConflictAlgorithm.replace,
                );
                copied++;
                if (t == 'decoded_rr') {
                  final idx = row['beat_index'];
                  final key = (row['device_id'], row['ts_ms']);
                  if (key.$2 != null && idx is num) {
                    final n = idx.toInt();
                    final prev = highestBeat[key];
                    if (prev == null || n > prev) highestBeat[key] = n;
                  }
                }
                if (++ops >= chunkOps) await flush();
              }
              for (final e in highestBeat.entries) {
                // The sweep removes stale local beats: count them, they change
                // what is stored even when the beats carried here are identical.
                pageChanged += Sqflite.firstIntValue(await txn.rawQuery(
                      'SELECT COUNT(*) FROM decoded_rr WHERE device_id = ? '
                      'AND ts_ms = ? AND beat_index > ?',
                      [e.key.$1, e.key.$2, e.value],
                    )) ??
                    0;
                batch.delete(
                  'decoded_rr',
                  where: 'device_id = ? AND ts_ms = ? AND beat_index > ?',
                  whereArgs: [e.key.$1, e.key.$2, e.value],
                );
                if (++ops >= chunkOps) await flush();
              }
              await flush();
            });
            onPageCommitted();
            addChanged(t, pageChanged);
            counts[t] = copied;
            // Advance past the last row this page actually delivered. Read the
            // cursor BEFORE dropping the page, and stop on a short page rather
            // than issuing one more query to discover the end.
            lastRowid = (page.last[rowidKey] as num).toInt();
            if (page.length < limit) break;
            page = await nextPage();
          }
          counts[t] = copied;
        } catch (_) {
          // One table's worth of loss, not the whole salvage. A user-initiated
          // restore still rethrows: reporting a partial import as a success is
          // the worst available outcome there, whereas a rebuild has no better
          // file to fall back to.
          if (!tolerant) rethrow;
          counts[t] ??= 0; // pages already committed still count
        }
      }
      try {
        await takeOverSnapshots();
      } catch (_) {
        if (!tolerant) rethrow;
      }
      failed = false;
    } finally {
      await cleanupRestore(
        tempTables: bulkAvailable ? [
          '_restore_rr_carried', '_restore_rr_src_max',
          '_restore_protected_day_results', '_restore_finalized_days',
          '_restore_kept_days',
        ] : const [],
        closeSource: true,
        preserveError: failed,
      );
    }
    progress?.phase = 'finishing';
    if (counts.values.any((count) => count > 0)) {
      await ActivityStore.suppressImportedAlerts(db);
    }
    if ((counts['workout_suggestions'] ?? 0) > 0) {
      await db.update('activity_review_meta', {'legacy_migrated': 0});
      await ActivityStore(db).migrateLegacy();
    }
    if ((counts['sleep_nap'] ?? 0) > 0 ||
        (counts['activity_suggestions'] ?? 0) > 0) {
      // Imported day bundles may be older than a decision we kept locally.
      // Recompose accepted naps after the merge, in bounded transactions.
      String cursor = '';
      while (true) {
        final days = await db.rawQuery('''SELECT DISTINCT day_id FROM sleep_nap
          WHERE day_id > ? ORDER BY day_id LIMIT 100''', [cursor]);
        if (days.isEmpty) break;
        await db.transaction((tx) async {
          for (final day in days) {
            await ActivityStore.markDayChanged(tx, day['day_id'] as String);
          }
        });
        cursor = days.last['day_id'] as String;
      }
    }
    final wornOn = restoredWornOn;
    if (wornOn != null) {
      final prefs = await SharedPreferences.getInstance();
      // A forgotten band's stash is a choice made on THIS install; it wins.
      if (!prefs.containsKey(kPendingWornOnPref)) {
        await prefs.setStringList(kPendingWornOnPref, wornOn);
      }
    }
    // The raw-free nap cleanup runs again: imported old days, or legacy nap
    // edits recomposed into kept days, may carry the next-night nap double
    // count it removes.
    if ((counts['day_result'] ?? 0) > 0 || (counts['sleep_nap'] ?? 0) > 0) {
      await deleteComputeFreshness(kNapNextNightCleanupKey);
    }
    // Last, so it can never be mistaken for a table row count by anything that
    // walks this map in order.
    final days = importedDays;
    if (days != null) counts['_days'] = days.length;
    if (progress != null) progress.days = days?.length ?? progress.days;
    // Archive buckets that could not be merged (a codec this build does not
    // know) — kept out of the row counts, never silently.
    if (archiveSkipped > 0) counts['_substrate_archive_skipped'] = archiveSkipped;
    return counts;
  }

  // ── diagnostics (read-only summaries for the Diagnostics screen) ────────────

  /// Raw store summary: total rows, rec_ts span (real record time, sec, >0 only),
  /// per-packet_type counts, and the captured_at span (ms) for comparison.
  static Future<Map<String, dynamic>> rawStats() async {
    final db = await instance;
    final count =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM decoded_onehz'),
        ) ??
        0;
    final tsRow = (await db.rawQuery(
      'SELECT MIN(rec_ts) AS lo, MAX(rec_ts) AS hi FROM decoded_onehz WHERE rec_ts > 0',
    )).first;
    final decodedOneHz = count;
    final decodedRr =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM decoded_rr'),
        ) ??
        0;
    final legacySamples =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM samples'),
        ) ??
        0;
    return {
      'count': count,
      'min_rec_ts': (tsRow['lo'] as num?)?.toInt(),
      'max_rec_ts': (tsRow['hi'] as num?)?.toInt(),
      'by_type': const <String, int>{},
      'min_captured_ms': null,
      'max_captured_ms': null,
      'decoded_onehz': decodedOneHz,
      'decoded_rr': decodedRr,
      'legacy_samples': legacySamples,
    };
  }

  static Future<List<Map<String, dynamic>>> tableStorageStats() async {
    final db = await instance;
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master "
      "WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%' "
      "AND name != 'android_metadata' "
      "ORDER BY name ASC",
    );
    final out = <Map<String, dynamic>>[];
    final dbstatAvailable = await _dbstatAvailable(db);
    for (final row in rows) {
      final name = row['name']?.toString();
      if (name == null || name.isEmpty) continue;
      final tableRows =
          Sqflite.firstIntValue(
            await db.rawQuery('SELECT COUNT(*) FROM $name'),
          ) ??
          0;
      final bytes = dbstatAvailable
          ? await _tableBytesViaDbstat(db, name)
          : await _tableBytesApprox(db, name);
      out.add({
        'table': name,
        'rows': tableRows,
        'bytes': bytes,
        'mb': bytes == null ? null : bytes / (1024 * 1024),
        'approximate': !dbstatAvailable,
      });
    }
    out.sort((a, b) {
      final aa = (a['bytes'] as num?)?.toInt() ?? -1;
      final bb = (b['bytes'] as num?)?.toInt() ?? -1;
      return bb.compareTo(aa);
    });
    return out;
  }

  /// What each table takes, for Settings › Data & storage › Storage, plus the
  /// file's free pages. With `dbstat` a table's size includes its indexes.
  /// Without it (Android's system SQLite) each size is estimated from a sample
  /// of rows times the row count — data only, no indexes or page overhead —
  /// and [approximate] says so. Summing every row of every table instead held
  /// the one sqflite connection, and with it sync's writes, for the whole scan.
  /// A table that fails to read is left out rather than drawn as 0, and
  /// [incomplete] says one was.
  static Future<
      ({
        Map<String, int> tables,
        bool approximate,
        bool incomplete,
        int freeBytes
      })> storageByTable() async {
    final db = await instance;
    final names = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%' AND name != 'android_metadata'",
    );
    final exact = await _dbstatAvailable(db);
    final tables = <String, int>{};
    var incomplete = false;
    for (final row in names) {
      final name = row['name']?.toString();
      if (name == null || name.isEmpty) continue;
      final bytes = exact
          ? await _tableBytesViaDbstat(db, name)
          : await _tableBytesSampled(db, name);
      if (bytes != null) {
        tables[name] = bytes;
      } else {
        incomplete = true;
      }
    }
    // PRAGMAs return a row: rawQuery, never execute (iOS sqflite).
    final pages = Sqflite.firstIntValue(
            await db.rawQuery('PRAGMA freelist_count')) ??
        0;
    final pageSize =
        Sqflite.firstIntValue(await db.rawQuery('PRAGMA page_size')) ?? 0;
    return (
      tables: tables,
      approximate: !exact,
      incomplete: incomplete,
      freeBytes: pages * pageSize
    );
  }

  /// Bytes per row over the first [sample] rows, times the row count. The
  /// count still walks the table's smallest b-tree, but without reading or
  /// measuring a column.
  static Future<int?> _tableBytesSampled(Database db, String table,
      {int sample = 1000}) async {
    try {
      final expr = await _rowBytesExpr(db, table);
      if (expr == null) return 0;
      final rows = Sqflite.firstIntValue(
              await db.rawQuery('SELECT COUNT(*) FROM "$table"')) ??
          0;
      if (rows == 0) return 0;
      final s = (await db.rawQuery(
        'SELECT SUM($expr) AS b, COUNT(*) AS n '
        'FROM (SELECT * FROM "$table" LIMIT $sample)',
      )).first;
      final n = (s['n'] as num?)?.toInt() ?? 0;
      final b = (s['b'] as num?)?.toInt() ?? 0;
      return n == 0 ? 0 : (b * rows / n).round();
    } catch (_) {
      return null;
    }
  }

  /// One row's stored bytes, as SQL: each column's length as a blob, so text
  /// counts UTF-8 bytes rather than characters. Null for a table with no
  /// columns.
  static Future<String?> _rowBytesExpr(Database db, String table) async {
    final cols = await db.rawQuery('PRAGMA table_info("$table")');
    if (cols.isEmpty) return null;
    return cols
        .map((c) => 'IFNULL(LENGTH(CAST("${c['name']}" AS BLOB)), 0)')
        .join(' + ');
  }

  static Future<bool> _dbstatAvailable(Database db) async {
    try {
      await db.rawQuery('SELECT 1 FROM dbstat LIMIT 1');
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<int?> _tableBytesViaDbstat(Database db, String table) async {
    try {
      final row = (await db.rawQuery(
        // A table's indexes (automatic ones too) are filed under their own
        // names; tbl_name attributes them to the table.
        'SELECT SUM(d.pgsize) AS bytes FROM dbstat d '
            'JOIN sqlite_master m ON m.name = d.name WHERE m.tbl_name = ?',
        [table],
      )).first;
      return (row['bytes'] as num?)?.toInt() ?? 0;
    } catch (_) {
      return null;
    }
  }

  static Future<int?> _tableBytesApprox(Database db, String table) async {
    try {
      final expr = await _rowBytesExpr(db, table);
      if (expr == null) return 0;
      final row = (await db.rawQuery(
        'SELECT SUM($expr) AS bytes FROM $table',
      )).first;
      return (row['bytes'] as num?)?.toInt() ?? 0;
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>> schemaHealth() async {
    final db = await instance;
    Future<bool> hasTable(String name) async {
      final rows = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
        [name],
      );
      return rows.isNotEmpty;
    }

    Future<Set<String>> cols(String table) async {
      final info = await db.rawQuery('PRAGMA table_info($table)');
      return {
        for (final c in info)
          if (c['name'] is String) c['name'] as String,
      };
    }

    final requiredTables = <String>[
      'samples',
      'decoded_onehz',
      'decoded_rr',
      'events',
      'band_events',
      'band_battery',
      'day_result',
      'metric_series',
      'baselines',
      'sessions',
      'journal',
      'journal_metric',
      'journal_field_def',
      'lab_result',
      'lab_marker_def',
      'stress_note',
      'breathing_session',
      'food_entry',
      'food_def',
      'med_def',
      'med_dose',
      'cycle_log',
      'notifications',
      'sync_cursor',
      'sync_ledger',
      'sync_quarantine',
      'compute_freshness',
      'compute_jobs',
      'sleep_session_candidates',
      'wake_day_features',
      'live_coverage',
      'workout_route',
      'workout_split',
      'notif_fired',
      'metric_series_version',
      'metric_method',
      'band_backlog',
      'external_hr',
      'imported_measurement',
      'imported_workout',
      'observation',
      'device',
      'device_coverage',
      'signal_priority',
      'vendor_sleep_epoch',
      'substrate_archive',
      'hyrox_session',
      'hyrox_segment',
      'triathlon_session',
      'triathlon_segment',
    ];

    final missingTables = <String>[];
    for (final table in requiredTables) {
      if (!await hasTable(table)) missingTables.add(table);
    }

    final sessionCols = await hasTable('sessions')
        ? await cols('sessions')
        : <String>{};
    final syncLedgerCols = await hasTable('sync_ledger')
        ? await cols('sync_ledger')
        : <String>{};

    final missingColumns = <String, List<String>>{};
    void expect(String table, Set<String> present, List<String> required) {
      final miss = [
        for (final c in required)
          if (!present.contains(c)) c,
      ];
      if (miss.isNotEmpty) missingColumns[table] = miss;
    }

    expect('sessions', sessionCols, [
      'id',
      'start_ts',
      'status',
      'steps',
      // The frozen trace: a build that lost these columns silently blanks the
      // chart half of every session older than the substrate window.
      'trace_json',
      'trace_samples',
      // Without it the stop's row write throws.
      'pauses_json',
    ]);
    expect('sync_ledger', syncLedgerCols, [
      'chunk_id',
      'kind',
      'status',
      'updated_at',
      'meta_json',
    ]);

    final integrity = await db.rawQuery('PRAGMA integrity_check');
    final integrityOk =
        integrity.isNotEmpty && integrity.first.values.first == 'ok';

    return {
      'ok': missingTables.isEmpty && missingColumns.isEmpty && integrityOk,
      'missing_tables': missingTables,
      'missing_columns': missingColumns,
      'integrity_ok': integrityOk,
    };
  }

  /// Recent latest-version day rows with lightweight status fields used by the
  /// metrics diagnostics view.
  static Future<List<Map<String, dynamic>>> recentDayDiagnostics(
    int limit,
  ) async {
    final rows = await recentDayResults(limit);
    final rawByDay = await decodedRecTsMaxByDay();
    final out = <Map<String, dynamic>>[];
    for (final row in rows) {
      final decoded =
          SeriesCodec.decodePayloadJson(row['payload_json']) ??
          const <String, dynamic>{};
      final scalars = ((decoded['scalars'] as Map?) ?? const {})
          .cast<String, dynamic>();
      final dayId = row['day_id'] as String? ?? '';
      out.add({
        'day_id': dayId,
        'computed_at': row['computed_at'],
        'algo_version': row['algo_version'],
        'finalized': row['finalized'],
        'raw_max_rec_ts': rawByDay[dayId],
        'skipped': decoded['skipped'] == true,
        'skip_reason': decoded['reason'],
        'skip_detail': decoded['detail'],
        'rhr': row['rhr'] ?? scalars['rhr'],
        'rmssd': row['rmssd'] ?? scalars['rmssd'],
        'readiness': row['readiness'] ?? scalars['readiness'],
        'strain': scalars['strain'],
        'tst_min': scalars['tst_min'],
        'resp_rate': scalars['resp_rate'],
      });
    }
    return out;
  }

  /// Count non-null series points for each requested metric key.
  static Future<Map<String, int>> metricSeriesCounts(List<String> keys) async {
    if (keys.isEmpty) return const {};
    final db = await instance;
    final out = <String, int>{};
    for (final key in keys) {
      out[key] =
          Sqflite.firstIntValue(
            await db.rawQuery(
              'SELECT COUNT(*) FROM metric_series WHERE key = ? AND value IS NOT NULL'
              '${_validSql(key)}',
              [key],
            ),
          ) ??
          0;
    }
    return out;
  }

  /// Single metric_series value for one (date, key), or null.
  static Future<double?> metricValueOn(String date, String key) async {
    final db = await instance;
    final rows = await db.query(
      'metric_series',
      where: 'date = ? AND key = ?',
      whereArgs: [date, key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return (rows.first['value'] as num?)?.toDouble();
  }

  /// The FROZEN personal movement floor (g, dynAmp units) + when it was frozen.
  ///
  /// Persisted rather than recomputed because a floor that keeps tracking the
  /// user cancels the trend it exists to report — see the derivation-engine
  /// comment for the measured before/after. Returns null until enrollment
  /// completes, which is the estimator's signal to abstain.
  static Future<({double floorG, String frozenOn, int days})?>
  getMovementFloor() async {
    final row = await baseline('movement_floor');
    final raw = row?['payload_json'];
    if (raw is! String || raw.isEmpty) return null;
    try {
      final d = jsonDecode(raw);
      if (d is! Map) return null;
      final f = (d['floor_g'] as num?)?.toDouble();
      final on = d['frozen_on'] as String?;
      if (f == null || !f.isFinite || f <= 0 || on == null) return null;
      return (floorG: f, frozenOn: on, days: (d['days'] as num?)?.toInt() ?? 0);
    } catch (_) {
      return null;
    }
  }

  static Future<void> putMovementFloor({
    required double floorG,
    required String frozenOn,
    required int days,
  }) => putBaseline(
    'movement_floor',
    jsonEncode({'floor_g': floorG, 'frozen_on': frozenOn, 'days': days}),
  );

  /// Write ONE (date, key) scalar into the canonical series store.
  ///
  /// The bulk path is [putDayResult]'s `series` map, which writes a whole day's
  /// scalars alongside its bundle. This is for the case where a series row has
  /// to be corrected on its own — a day whose bundle is gone but whose trend
  /// point is still on screen (see `strain_backfill.dart`).
  static Future<void> putMetricSeriesValue(
    String date,
    String key,
    double? value,
  ) async {
    final db = await instance;
    await db.insert('metric_series', {
      'date': date,
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// A long-format metric series (oldest first) for trends/sparklines.
  ///
  /// [measuredOnly] drops days another vendor's export wrote (see
  /// [importedDates]). OFF by default: a trend line is a picture of the user's
  /// history and imported days belong in it. Turn it ON for anything that
  /// COMPUTES against the series — a baseline, a personal percentile, a
  /// seed-versus-band comparison — where a foreign algorithm's output is not
  /// the same measurement.
  static Future<List<Map<String, dynamic>>> metricSeries(
    String key, {
    int? limit,
    bool measuredOnly = false,
    String? from,
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? await instance;
    final flagged = measuredOnly && await _dayResultImportedFlagReady(db);
    // `from` bounds the scan before the per-row imported mask runs: a 7-day
    // reader should not pay one payload LIKE per stored day.
    return db.query(
      'metric_series',
      where: 'key = ? AND value IS NOT NULL'
          '${from != null ? ' AND date >= ?' : ''}${_validSql(key)}'
          '${measuredOnly ? ' AND ${_notImportedRowSqlFor(flagged)}' : ''}',
      whereArgs: [key, ?from],
      orderBy: 'date ASC',
      limit: limit,
    );
  }

  /// Drops stored `spo2` rows that are not a blood oxygen percentage: WHOOP export
  /// cells outside 70-100 banked before the importer dropped them, and the old
  /// cloud_v2 importer's relative index, written under the same key.
  ///
  /// Correlated per walked row, like [notImportedRowSql]: the old
  /// `date NOT IN (...)` built the whole cloud_v2 set first, a LIKE over every
  /// stored day bundle on each read.
  static String _validSql(String key) => key != 'spo2'
      ? ''
      : ' AND value BETWEEN 70 AND 100 AND NOT EXISTS ('
          'SELECT 1 FROM day_result r WHERE r.day_id = metric_series.date '
          'AND r.algo_version = (SELECT MAX(x.algo_version) FROM day_result x '
          'WHERE x.day_id = metric_series.date '
          'AND x.algo_version <= $_servedAlgoCeiling) '
          "AND r.payload_json LIKE '%\"source\":\"cloud_v2\"%')";

  /// The TRAILING [n] non-null values for [key] — the newest n days, returned
  /// oldest→newest. Unlike [metricSeries] (which is `date ASC LIMIT n`, i.e. the
  /// OLDEST n days), this is the right window for a rolling baseline. Because
  /// metric_series is keyed `(date, key)` with REPLACE, there is exactly one row
  /// per day, so the result is inherently de-duplicated.
  ///
  /// [measuredOnly] defaults ON here, unlike [metricSeries]: this helper exists
  /// to build a rolling baseline, and a baseline blended with another vendor's
  /// derived numbers is not a baseline of this person (see [importedDates]).
  ///
  /// [before] (a `yyyy-MM-dd` day label) limits the window to days strictly
  /// before it, so a past day is measured against its own trailing baseline
  /// rather than today's, and never against itself.
  static Future<List<double>> trailingSeriesValues(
    String key,
    int n, {
    bool measuredOnly = true,
    String? before,
    String? since,
  }) async {
    final db = await instance;
    final flagged = measuredOnly && await _ensureDayResultImportedFlag(db);
    final rows = await db.rawQuery(
      'SELECT value FROM metric_series '
      'WHERE key = ? AND value IS NOT NULL '
      '${before != null ? 'AND date < ? ' : ''}'
      '${since != null ? 'AND date >= ? ' : ''}'
      '${measuredOnly ? 'AND ${_notImportedRowSqlFor(flagged)} ' : ''}'
      'ORDER BY date DESC LIMIT ?',
      [key, ?before, ?since, n],
    );
    return [for (final r in rows.reversed) (r['value'] as num).toDouble()];
  }

  static Future<Map<String, dynamic>?> baseline(String key, {DatabaseExecutor? executor}) async {
    final db = executor ?? await instance;
    final rows = await db.query(
      'baselines',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// When [key]'s row was last written, without its payload. Null: no row.
  static Future<int?> baselineUpdatedAt(String key) async {
    final db = await instance;
    final rows = await db.query(
      'baselines',
      columns: ['updated_at'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['updated_at'] as int?;
  }

  static Future<int> activityReviewRevision() async {
    final rows = await (await instance).query('activity_review_meta', columns: ['revision']);
    return rows.isEmpty ? 0 : rows.single['revision'] as int;
  }

  /// A calculation started before a review must never publish over it.
  /// [series], when given, is one `metric_series` row derived from this same
  /// payload, written in the same transaction so the two can never disagree
  /// (derivation runs in more than one isolate, so two builds can interleave).
  static Future<bool> putReviewedBaseline(String key, String payloadJson, int expectedRevision,
      {({String date, String key, double? value})? series}) async {
    return (await instance).transaction((tx) async {
      final rows = await tx.query('activity_review_meta', columns: ['revision']);
      final revision = rows.isEmpty ? 0 : rows.single['revision'] as int;
      if (revision != expectedRevision) return false;
      await tx.insert('baselines', {'key': key, 'payload_json': payloadJson,
        'updated_at': DateTime.now().millisecondsSinceEpoch}, conflictAlgorithm: ConflictAlgorithm.replace);
      if (series != null) {
        // An abstained value removes the day's row rather than storing a
        // null: an absent row already reads "—", and a null row would be a
        // stored fact about a day nothing measured.
        final v = series.value;
        if (v == null) {
          await tx.delete('metric_series',
              where: 'date = ? AND key = ?',
              whereArgs: [series.date, series.key]);
        } else {
          await tx.insert('metric_series',
              {'date': series.date, 'key': series.key, 'value': v},
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
      return true;
    });
  }

  static Future<void> putBaseline(String key, String payloadJson) async {
    final db = await instance;
    await db.insert('baselines', {
      'key': key,
      'payload_json': payloadJson,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Atomically read-modify-write one `baselines` row.
  ///
  /// [transform] receives the current `payload_json` (null when the row does
  /// not exist) and returns the replacement, or null to leave the row alone.
  ///
  /// Needed because a Dart-level lock CANNOT serialize this. Derivation runs in
  /// more than one isolate — Android headless sync wakes construct their own
  /// `DerivationEngine` in a separate background isolate — and a `static`
  /// mutex has one copy per isolate. Two isolates would each read the same
  /// payload, merge into it, and write back, dropping the other's changes.
  /// That matters most for accumulator payloads like `sleep_user_profile`,
  /// where a lost write also loses the record of
  /// which days were already folded.
  ///
  /// `exclusive: true` issues BEGIN IMMEDIATE, taking SQLite's write lock up
  /// front rather than on first write. Without it a deferred transaction that
  /// reads and then writes can fail to upgrade under WAL when another
  /// connection holds the write lock. The lock is cross-connection and
  /// therefore cross-isolate, which is exactly the guarantee a Dart static
  /// cannot give.
  static Future<void> updateBaseline(
    String key,
    String? Function(String? current) transform,
  ) async {
    final db = await instance;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'baselines',
        columns: ['payload_json'],
        where: 'key = ?',
        whereArgs: [key],
        limit: 1,
      );
      final current = rows.isEmpty
          ? null
          : rows.first['payload_json'] as String?;
      final next = transform(current);
      if (next == null) return;
      await txn.insert('baselines', {
        'key': key,
        'payload_json': next,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }, exclusive: true);
  }

  static Future<Map<String, dynamic>?> computeFreshness(String key) async {
    final db = await instance;
    final rows = await db.query(
      'compute_freshness',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// Every `compute_freshness` key starting with [prefix] — for per-day
  /// markers (`<prefix><YYYY-MM-DD>`), which are one row each so concurrent
  /// day derives never read-modify-write a shared list.
  static Future<Set<String>> computeFreshnessKeys(String prefix) async {
    final db = await instance;
    final rows = await db.query(
      'compute_freshness',
      columns: ['key'],
      where: 'substr(key, 1, ?) = ?',
      whereArgs: [prefix.length, prefix],
    );
    return {for (final r in rows) r['key'] as String};
  }

  static Future<void> deleteComputeFreshness(String key) async {
    final db = await instance;
    await db.delete('compute_freshness', where: 'key = ?', whereArgs: [key]);
  }

  /// Bookkeeping key for the one-time walk in [reencodeLegacyDayResults].
  static const String kReencodeCursorKey = 'series_reencode';

  /// Test seam: awaited inside [reencodeLegacyDayResults] between the batch
  /// prepare and the write transaction. Null in production, and the only cost
  /// there is one null check per batch.
  ///
  /// It exists because the race the compare-and-set guards is a placement
  /// problem, not a timing one: a competing derive has to land in that exact
  /// window. Pinning it with a sleep meant the test asserted a real property
  /// only as long as the runner stayed inside the delay, which is the shape of
  /// a test that passes on a laptop and goes red on a loaded CI box.
  @visibleForTesting
  static Future<void> Function()? debugAfterReencodePrepare;

  /// Re-encode a BOUNDED batch of pre-codec `day_result` rows into the compact
  /// curve format, newest first. Returns how many rows were rewritten.
  ///
  /// WHY A BACKFILL AT ALL. `SeriesCodec` reads the legacy shape forever, so
  /// nothing breaks without this — but a user's existing history would stay at
  /// ~88 KB/day while only new days shrank, and `day_result` is precisely the
  /// store that grows without bound. This converts the back catalogue once.
  ///
  /// WHERE IT RUNS. Called from the derivation engine's post-derive
  /// housekeeping, beside `pruneSupersededIntermediates` — off the path to a
  /// durable commit, and NEVER inside a migration: `onUpgrade` runs inside
  /// `openDatabase` under iOS's CPU watchdog, where rewriting a year of bundles
  /// would be a launch hang (invariant 11).
  ///
  /// A FORWARD-ONLY CURSOR, not a rescan. Progress is stored in
  /// `compute_freshness`, so each call walks strictly older days than the last
  /// and the whole history costs one pass. Re-scanning from the newest day
  /// every time would re-read (and re-parse) every already-converted bundle
  /// forever — tens of MB of I/O per derivation.
  ///
  /// IMMUTABILITY. `day_result` rows are immutable PER VERSION, meaning their
  /// derived VALUES never change without a `kAlgoVersion` bump. This rewrite
  /// changes only how those same values are spelled, and every row is gated on
  /// [SeriesCodec.verifyLossless] before it is touched — a bundle whose
  /// round-trip is not provably exact is skipped and left legacy. Nothing but
  /// `payload_json` is written: `computed_at`, `finalized`, `partial` and the
  /// indexed scalars are untouched, so no day is re-finalized or re-dated.
  static Future<int> reencodeLegacyDayResults({int limit = 40}) async {
    final db = await instance;

    String? cursorDay;
    int? cursorVersion;
    final restores = dayRestores;
    final prev = await computeFreshness(kReencodeCursorKey);
    final prevJson = prev?['payload_json'];
    if (prevJson is String && prevJson.isNotEmpty) {
      try {
        final d = jsonDecode(prevJson);
        if (d is Map) {
          if (d['done'] == true) return 0; // whole history already walked
          final c = d['cursor'];
          if (c is String && c.isNotEmpty) cursorDay = c;
          final v = d['cursor_version'];
          if (v is int) cursorVersion = v;
        }
      } catch (_) {
        /* unreadable bookkeeping ⇒ start over; the walk is idempotent */
      }
    }

    // The cursor is the COMPOSITE key, not just the day. `day_result` is keyed
    // (day_id, algo_version) and one day can hold several generations, so a
    // day-only cursor stepped straight past a day's older rows and left them
    // legacy forever.
    //
    // Spelled out rather than as the row-value form `(day_id, algo_version) <
    // (?, ?)`: row values need SQLite 3.15, and on Android sqflite uses the
    // OS's SQLite, which is older than that on the devices this app still
    // supports.
    final String? where;
    final List<Object?>? whereArgs;
    if (cursorDay == null) {
      where = null;
      whereArgs = null;
    } else if (cursorVersion == null) {
      where = 'day_id < ?';
      whereArgs = [cursorDay];
    } else {
      where = 'day_id < ? OR (day_id = ? AND algo_version < ?)';
      whereArgs = [cursorDay, cursorDay, cursorVersion];
    }

    final rows = await db.query(
      'day_result',
      columns: ['day_id', 'algo_version', 'payload_json'],
      where: where,
      whereArgs: whereArgs,
      orderBy: 'day_id DESC, algo_version DESC',
      limit: limit,
    );
    if (rows.isEmpty) {
      await putComputeFreshness(kReencodeCursorKey, jsonEncode({'done': true}),
          ifRestores: restores);
      return 0;
    }

    // PREPARE ON A WORKER ISOLATE, outside the transaction.
    //
    // Outside the transaction because each eligible bundle costs several JSON
    // parse/serialize passes (needsReencode, then verifyLossless, which encodes
    // and decodes to prove the round trip, then the real encode), and doing
    // that inside db.transaction held the write lock open across ~40 x ~88 KB
    // of pure CPU while the rest of the app waited to write.
    //
    // Off THIS isolate because that CPU is otherwise synchronous on whichever
    // isolate called the derive, and the derive is called from the UI one:
    // measured at 0.1-0.4 s per batch on a desktop, which is several times that
    // on a mid-tier phone, with no await in the loop for the frame scheduler to
    // get a word in. This app has shipped a derive-correlated main-isolate
    // freeze before. `SeriesCodec` is pure — no I/O, no plugins, no Flutter —
    // so it is safe anywhere, and the batch is bounded by `limit`.
    final payloads = [
      for (final row in rows)
        (row['payload_json'] is String) ? row['payload_json'] as String : '',
    ];
    final prepared = await Isolate.run(() => _reencodeBatch(payloads));
    // The window the compare-and-set below exists to close: the rows were read,
    // the encode took real time, and nothing has been locked yet. A test drives
    // a competing write through here rather than racing a sleep against it —
    // the interleave is the whole property, so it has to be placed rather than
    // hoped for.
    final afterPrepare = debugAfterReencodePrepare;
    if (afterPrepare != null) await afterPrepare();

    final updates =
        <
          ({
            int rowIndex,
            String dayId,
            int algoVersion,
            String from,
            String to,
          })
        >[];
    for (var i = 0; i < rows.length; i++) {
      final encoded = prepared[i];
      if (encoded == null) continue;
      updates.add((
        rowIndex: i,
        dayId: rows[i]['day_id'] as String,
        algoVersion: (rows[i]['algo_version'] as num).toInt(),
        from: payloads[i],
        to: encoded,
      ));
    }

    var rewritten = 0;
    // Index of the OLDEST-ranked row (first in this newest-first batch) whose
    // compare-and-set found something other than what we read.
    int? missedIndex;
    if (updates.isNotEmpty) {
      await db.transaction((txn) async {
        for (final u in updates) {
          // COMPARE-AND-SET on the payload we actually read.
          //
          // The prepare above deliberately runs outside any transaction and
          // takes hundreds of milliseconds, and derivation runs in more than
          // one isolate (see updateBaseline's exclusive transaction for the
          // same hazard). A blind `WHERE day_id = ? AND algo_version = ?` will
          // happily write a stale bundle over a row that a concurrent derive
          // rewrote in the meantime — and because this walk starts at the
          // NEWEST day with kAlgoVersion unbumped, its first targets are
          // exactly the rows a light derive is rewriting. The row would end up
          // holding the new scalar columns beside the old payload.
          //
          // A row that has moved is left alone. It is not lost: the cursor is
          // held back below so a later pass looks at it again.
          final n = await txn.update(
            'day_result',
            {'payload_json': u.to},
            where: 'day_id = ? AND algo_version = ? AND payload_json = ?',
            whereArgs: [u.dayId, u.algoVersion, u.from],
          );
          if (n > 0) {
            rewritten++;
          } else {
            missedIndex ??= u.rowIndex;
          }
        }
      });
    }

    // The cursor advances past every row we LOOKED at, not just the ones we
    // rewrote — a row we skipped (already encoded, or not provably lossless)
    // would otherwise be re-examined on every future pass and the walk would
    // never terminate.
    //
    // A row that lost the compare-and-set is the one exception: it is parked
    // just BEHIND the cursor so the next pass reads it again, and `done` is
    // withheld so the walk cannot latch shut over it. A missed FIRST row leaves
    // the cursor exactly where it was, which costs one repeated batch and
    // converges — the second look either re-encodes the row or finds it already
    // encoded and steps past.
    final Map<String, Object?> mark;
    final missed = missedIndex;
    if (missed == null) {
      mark = {
        'cursor': rows.last['day_id'],
        'cursor_version': rows.last['algo_version'],
        'done': rows.length < limit,
      };
    } else if (missed > 0) {
      mark = {
        'cursor': rows[missed - 1]['day_id'],
        'cursor_version': rows[missed - 1]['algo_version'],
        'done': false,
      };
    } else if (cursorDay == null) {
      mark = const {};
    } else {
      mark = {
        'cursor': cursorDay,
        'cursor_version': cursorVersion,
        'done': false,
      };
    }
    await putComputeFreshness(
      kReencodeCursorKey,
      jsonEncode({...mark, 'rewritten_last': rewritten}),
      ifRestores: restores,
    );
    return rewritten;
  }

  /// How far ahead of the band's newest drained record a drain may still find
  /// the band and call it "nothing left" (the band's own newest can run a
  /// little ahead of our frontier; same 5 min as `BackfillContinuation`).
  static const int kDrainedEmptyGapSec = 300;

  /// A connected drain reached HISTORY_COMPLETE, committed its tail, and the
  /// band reported nothing newer than [frontierSec] (unix seconds). Stamped at
  /// [atSec] in the strap's own clock frame (the frame rec_ts and the wake are
  /// in), never the phone's. Read by [drainedEmptyAtFor].
  static Future<void> noteDrainedEmpty({
    required int atSec,
    required int frontierSec,
  }) =>
      putComputeFreshness(
        'drained_empty',
        jsonEncode({'at_sec': atSec, 'frontier_sec': frontierSec}),
      );

  /// When a drain last proved the band held nothing past [edgeSec], or null.
  /// Only counts if that drain's frontier is no more than
  /// [kDrainedEmptyGapSec] of the edge either way: a frontier further on means
  /// the band had records this edge has not seen, one further back is an older
  /// drain (or another band's), and neither proves anything about this edge.
  static Future<int?> drainedEmptyAtFor(int edgeSec) async {
    final row = await computeFreshness('drained_empty');
    final raw = row?['payload_json'];
    if (raw is! String) return null;
    final Object? m;
    try {
      m = jsonDecode(raw);
    } catch (_) {
      return null;
    }
    if (m is! Map) return null;
    final at = (m['at_sec'] as num?)?.toInt();
    final frontier = (m['frontier_sec'] as num?)?.toInt();
    if (at == null || frontier == null) return null;
    if ((frontier - edgeSec).abs() > kDrainedEmptyGapSec) return null;
    return at;
  }

  /// Counts the restore writes that brought days in. A one-shot pass over
  /// stored days notes it before reading them and hands it back as `ifRestores`
  /// with its marker: days that arrived meanwhile were not walked, so the
  /// marker is not written and the next pass runs again.
  static int get dayRestores => _dayRestores;
  static int _dayRestores = 0;

  static Future<void> putComputeFreshness(
    String key,
    String payloadJson, {
    DatabaseExecutor? txn,
    int? ifRestores,
  }) async {
    if (ifRestores != null) {
      // One transaction, so no restored page lands between check and write.
      return (await instance).transaction((txn) async {
        if (ifRestores != dayRestores) return;
        await putComputeFreshness(key, payloadJson, txn: txn);
      });
    }
    final db = txn ?? await instance;
    await db.insert('compute_freshness', {
      'key': key,
      'payload_json': payloadJson,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static String localDayLabelNow() => todayLabel();

  /// `payload_json` of the exact row [recentDayResultsMeta] served for
  /// [dayId], or null.
  static Future<Object?> _servedPayloadJson(
    String dayId,
    Object? algoVersion,
  ) async {
    final db = await instance;
    final rows = await db.rawQuery(
      'SELECT payload_json FROM day_result WHERE day_id = ? AND algo_version = ?',
      [dayId, algoVersion],
    );
    return rows.isEmpty ? null : rows.first['payload_json'];
  }

  /// The four things [_refreshComputeFreshnessNow] reads from a past day's
  /// bundle, as 1/0/null: `skipped`, `has_sleep` (a non-null
  /// `sleep.accounting.value.tst_sec`), `no_sleep` (flagged NO_SLEEP_DETECTED
  /// or SLEEP_REJECTED) and `readiness` (a numeric `scalars.readiness`).
  /// Empty for a missing or malformed bundle, which decoded to `{}`.
  static Future<Map<String, Object?>> _pastDayFreshnessFacts(
    String dayId,
    Object? algoVersion,
  ) async {
    final db = await instance;
    if (!await hasJson1(db)) {
      final bundle = await db.rawQuery(
        'SELECT payload_json FROM day_result WHERE day_id = ? AND algo_version = ?',
        [dayId, algoVersion],
      );
      return bundle.isEmpty
          ? const {}
          : freshnessFactsOf(bundle.first['payload_json']);
    }
    final rows = await db.rawQuery(
      "SELECT json_type(p, '\$.skipped') = 'true' AS skipped, "
      "COALESCE(json_type(p, '\$.sleep.accounting.value.tst_sec'), 'null') "
      "<> 'null' AS has_sleep, "
      "CASE WHEN json_type(p, '\$.flags') = 'array' THEN EXISTS ("
      "SELECT 1 FROM json_each(p, '\$.flags') "
      "WHERE value IN ('NO_SLEEP_DETECTED', 'SLEEP_REJECTED')) END "
      'AS no_sleep, '
      "json_type(p, '\$.scalars.readiness') IN ('integer', 'real') "
      'AS readiness '
      'FROM (SELECT payload_json AS p FROM day_result '
      'WHERE day_id = ? AND algo_version = ?) WHERE json_valid(p)',
      [dayId, algoVersion],
    );
    return rows.isEmpty ? const {} : rows.first;
  }

  @visibleForTesting
  static Future<Map<String, Object?>> pastDayFreshnessFactsForTest(
    String dayId,
    Object? algoVersion,
  ) =>
      _pastDayFreshnessFacts(dayId, algoVersion);

  /// The three [rawStats] fields freshness reads. [rawStats] also counts
  /// `samples` and takes MIN(rec_ts) for the diagnostics screen, which a
  /// derive pass has no use for.
  static Future<Map<String, dynamic>> _freshnessRawStats() async {
    final db = await instance;
    // Only rows that can become this morning's numbers: the band (or an
    // admitted source) and the active wearable. A workout sensor's or a
    // flag-off device's second says nothing about whether last night arrived.
    final wearable = sessionWearableSource;
    final hi = (await db.rawQuery(
      'SELECT MAX(rec_ts) AS hi FROM decoded_onehz WHERE rec_ts > 0 '
      'AND (${derivableSourceSql()}'
      '${wearable != null ? ' OR source = ?' : ''})',
      [?wearable],
    )).first['hi'];
    final oneHz =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM decoded_onehz'),
        ) ??
        0;
    final rr =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM decoded_rr'),
        ) ??
        0;
    return {
      'max_rec_ts': (hi as num?)?.toInt(),
      'decoded_onehz': oneHz,
      'decoded_rr': rr,
    };
  }

  /// Refreshes run one at a time. One that started before a derive settled
  /// today's row could otherwise finish after the derive's own refresh and
  /// overwrite the newer state with the older one, leaving a settled night
  /// reading as still arriving. Queued calls each read the rows as they stand
  /// when their turn comes. A failing refresh fails its own caller and never
  /// blocks the ones behind it.
  static Future<void> _freshnessQueue = Future<void>.value();

  static Future<void> refreshComputeFreshness() {
    final run = _freshnessQueue.then((_) => _refreshComputeFreshnessNow());
    _freshnessQueue = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  static Future<void> _refreshComputeFreshnessNow() async {
    final raw = await _freshnessRawStats();
    // Payload-free: this runs at the end of every derive pass, including the
    // light one after each BLE drain, on the UI isolate. The loop usually
    // stops after a row or two, so each bundle is fetched only when visited.
    final recent = await recentDayResultsMeta(30);
    final rolling = await baseline('rolling');
    final cross = await baseline('crossday');
    final today = localDayLabelNow();
    final latestRawTs = (raw['max_rec_ts'] as num?)?.toInt();
    final todayWake = await wakeDayFeatures(today);
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // The band's edge: a peripheral streaming this morning says nothing about
    // how far the band's night has drained. Only for legacy rows without a
    // stored `data_edge_sec`.
    final bandEdgeSec = await lastDecodedRecTs() ?? 0;
    String? latestOvernightDay;
    int? latestOvernightComputedAt;
    String? latestRecoveryDay;
    int? latestRecoveryComputedAt;
    Map<String, dynamic>? todayRow;
    int? overnightRecheckAt;
    String? recoveryState;
    for (final row in recent) {
      final dayId = row['day_id']?.toString();
      if (dayId == null || dayId.isEmpty) continue;
      if (dayId == today && todayRow == null) todayRow = row;
      if (dayId != today) {
        // A past day is only asked whether it had a night and a score, so
        // SQLite answers from the bundle: no 88 KB payload over the channel,
        // no decode here. Without this a user with no scored or no detected
        // night decoded all 30 bundles on every pass.
        final f = await _pastDayFreshnessFacts(dayId, row['algo_version']);
        if (f['skipped'] == 1) continue;
        if (latestOvernightDay == null &&
            (f['has_sleep'] == 1 || f['no_sleep'] == 1)) {
          latestOvernightDay = dayId;
          latestOvernightComputedAt = (row['computed_at'] as num?)?.toInt();
        }
        if (latestRecoveryDay == null &&
            ((row['readiness'] as num?) != null || f['readiness'] == 1)) {
          latestRecoveryDay = dayId;
          latestRecoveryComputedAt = (row['computed_at'] as num?)?.toInt();
        }
        if (latestOvernightDay != null &&
            latestRecoveryDay != null &&
            (todayRow != null || dayId.compareTo(today) < 0)) {
          break;
        }
        continue;
      }
      final decoded =
          SeriesCodec.decodePayloadJson(
            await _servedPayloadJson(dayId, row['algo_version']),
          ) ??
          const <String, dynamic>{};
      if (decoded['skipped'] == true) continue;
      // #448: today's night is not today's overnight until the drain has
      // passed its wake. Mid-drain the window closes at the newest record, so
      // serving it showed a partial night and its readiness as this morning's.
      // A row with no window is held too: mid-drain the edge can still sit
      // before sleep onset, and that read as a settled 'no sleep' night.
      // A no-sleep window's `value` is the string '—', not a Map.
      final sleepMap = decoded['sleep'];
      final windowMap = sleepMap is Map ? sleepMap['window'] : null;
      final windowVal = windowMap is Map ? windowMap['value'] : null;
      final offsetMs = windowVal is Map ? windowVal['offset_ms'] : null;
      final wakeSec = offsetMs is num ? offsetMs ~/ 1000 : null;
      // A night is judged on the edge its row was derived against
      // (`data_edge_sec`), so wake and edge share one substrate: a later band
      // sync must not settle a row still holding the partial night, and an
      // unworn band's edge says nothing about a wearable's night. Legacy rows
      // without the stamp fall back to the band's edge.
      final edgeSec =
          (decoded['data_edge_sec'] as num?)?.toInt() ?? bandEdgeSec;
      if (dayId == today) {
        recoveryState = recoveryStateOf(
          wakeSec: wakeSec,
          dataEdgeSec: edgeSec,
          nowSec: nowSec,
          // Only while this row has every record the band has: a later sync
          // that this row was not derived on leaves the band's edge past it.
          drainedEmptyAtSec:
              bandEdgeSec > edgeSec ? null : await drainedEmptyAtFor(edgeSec),
        )?.wire;
      }
      final flags = decoded['flags'];
      // 'Not sleep' is the user's own verdict on the night, so it needs no
      // settling and is as final an overnight as a detected absence. Without
      // this a rejected today was never the overnight day: Home held the
      // previous night over as "still being worked out" for the rest of it.
      final rejected = flags is List && flags.contains('SLEEP_REJECTED');
      if (dayId == today &&
          !rejected &&
          !overnightSettled(
            sleepOffsetSec: wakeSec,
            dataEdgeSec: edgeSec,
            nowSec: nowSec,
          )) {
        // When the give-up lands; getToday re-checks then, since a quiet
        // strap triggers no derive to do it.
        overnightRecheckAt = (wakeSec ?? edgeSec) + kOvernightGiveUpSec;
        continue;
      }
      final scalars = ((decoded['scalars'] as Map?) ?? const {})
          .cast<String, dynamic>();
      if (latestOvernightDay == null) {
        final sleep =
            ((decoded['sleep'] as Map?)?['accounting'] as Map?)?['value'];
        final hasSleep = sleep is Map && sleep['tst_sec'] != null;
        final noSleep = rejected ||
            (flags is List && flags.contains('NO_SLEEP_DETECTED'));
        if (hasSleep || noSleep) {
          latestOvernightDay = dayId;
          latestOvernightComputedAt = (row['computed_at'] as num?)?.toInt();
        }
      }
      if (latestRecoveryDay == null &&
          ((row['readiness'] as num?) != null || scalars['readiness'] is num)) {
        latestRecoveryDay = dayId;
        latestRecoveryComputedAt = (row['computed_at'] as num?)?.toInt();
      }
      // Rows run newest day first, so once one is older than today, today has
      // no row and cannot turn up further down. Waiting for it walked and
      // decoded all 30 bundles on every pass whenever today was not derived
      // yet (just after midnight, a held day, a drain that only moved last
      // night's tail).
      if (latestOvernightDay != null &&
          latestRecoveryDay != null &&
          (todayRow != null || dayId.compareTo(today) < 0)) {
        break;
      }
    }
    final todayComputedAt = (todayRow?['computed_at'] as num?)?.toInt();
    final wakeComputedAt = (todayWake?['computed_at'] as num?)?.toInt();
    final activityReady = todayRow != null || todayWake != null;
    final overnightReady = latestOvernightDay == today;
    final rawReachedToday =
        latestRawTs != null && _localDayLabelFromEpoch(latestRawTs) == today;
    final activityState = activityReady
        ? 'ready'
        : (rawReachedToday ? 'building' : 'missing');
    final overnightState = overnightReady
        ? 'ready'
        : (rawReachedToday ? 'building' : 'missing');
    await putComputeFreshness(
      'capture',
      jsonEncode({
        'latest_raw_rec_ts': latestRawTs,
        'latest_raw_day': latestRawTs == null
            ? null
            : _localDayLabelFromEpoch(latestRawTs),
        'decoded_onehz': raw['decoded_onehz'],
        'decoded_rr': raw['decoded_rr'],
      }),
    );
    await putComputeFreshness(
      'today',
      jsonEncode({
        'today_day': today,
        'activity_day': activityReady ? today : null,
        'activity_state': activityState,
        'activity_computed_at': todayComputedAt ?? wakeComputedAt,
        'overnight_day': latestOvernightDay,
        'overnight_state': overnightState,
        'overnight_computed_at': latestOvernightComputedAt,
        'overnight_recheck_at': overnightRecheckAt,
        // Today's own night: night_in_progress / provisional / final, or null
        // when today has no derived row yet. See [recoveryStateOf].
        'recovery_state': recoveryState,
        'recovery_day': latestRecoveryDay,
        'recovery_computed_at': latestRecoveryComputedAt,
        'showing_prior_overnight':
            latestOvernightDay != null && latestOvernightDay != today,
      }),
    );
    await putComputeFreshness(
      'crossday',
      jsonEncode({
        'present': cross != null,
        'updated_at': rolling?['updated_at'],
      }),
    );
  }

  static Future<List<Map<String, dynamic>>> computeJobs({
    String? state,
    int limit = 50,
  }) async {
    final db = await instance;
    return db.query(
      'compute_jobs',
      where: state == null ? null : 'state = ?',
      whereArgs: state == null ? null : [state],
      orderBy: 'priority DESC, updated_at ASC',
      limit: limit,
    );
  }

  static Future<void> recoverComputeJobs() async {
    final db = await instance;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.update(
      'compute_jobs',
      {'state': 'queued', 'updated_at': now},
      where: 'state = ?',
      whereArgs: ['running'],
    );
  }

  static Future<String> enqueueDeriveJob({
    required String type,
    required String reason,
  }) async {
    final db = await instance;
    final now = DateTime.now().millisecondsSinceEpoch;
    return db.transaction((txn) async {
      // Only a QUEUED job covers a new request. A running pass may have
      // loaded its substrate before the batch behind this request landed, so
      // it queues behind it and drains when the pass finishes.
      final active = await txn.query(
        'compute_jobs',
        columns: ['id', 'type', 'state'],
        where: 'scope = ? AND state = ?',
        whereArgs: ['derive', 'queued'],
      );
      for (final row in active) {
        if (row['type'] == type ||
            (type == 'derive_light' && row['type'] == 'derive_heavy')) {
          return row['id'] as String;
        }
      }
      if (type == 'derive_heavy') {
        await txn.delete(
          'compute_jobs',
          where: 'scope = ? AND state = ? AND type = ?',
          whereArgs: ['derive', 'queued', 'derive_light'],
        );
      }
      final id = 'derive_${type}_${DateTime.now().microsecondsSinceEpoch}';
      await txn.insert('compute_jobs', {
        // Microseconds: the running job this one may queue behind can share
        // its millisecond, and a PK collision would throw.
        'id': id,
        'type': type,
        'scope': 'derive',
        'priority': type == 'derive_heavy' ? 200 : 100,
        'state': 'queued',
        'reason': reason,
        'depends_on': null,
        'input_from_ts': null,
        'input_to_ts': null,
        'algo_version': null,
        'attempts': 0,
        'next_run_at': null,
        'created_at': now,
        'updated_at': now,
      });
      return id;
    });
  }

  static Future<Map<String, dynamic>?> takeNextComputeJob() async {
    final db = await instance;
    return db.transaction((txn) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final rows = await txn.rawQuery(
        'SELECT * FROM compute_jobs '
        'WHERE state = ? AND (next_run_at IS NULL OR next_run_at <= ?) '
        'ORDER BY priority DESC, updated_at ASC, created_at ASC '
        'LIMIT 1',
        ['queued', now],
      );
      if (rows.isEmpty) return null;
      final row = rows.first;
      await txn.update(
        'compute_jobs',
        {
          'state': 'running',
          'attempts': ((row['attempts'] as num?)?.toInt() ?? 0) + 1,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [row['id']],
      );
      return {...row, 'state': 'running', 'updated_at': now};
    });
  }

  // Older schedulers dispatch by type but merge fresh downloads by scope.
  // A heavy job in its own scope safely repeats the sweep on downgrade.
  static const rescanScope = 'baseline_rescan';

  /// Put a claimed job back on the queue without counting it as an attempt.
  ///
  /// Used when a gate closes DURING acquisition: `_drain()` clears the gate,
  /// awaits [takeNextComputeJob], and by the time that returns a workout may
  /// have started. The job is already marked `running`, so it has to be handed
  /// back explicitly or it sits claimed until the next [recoverComputeJobs].
  /// The attempt increment is undone too — being deferred is not a failure.
  /// [countAttempt] keeps it, for a pass that ran and failed. A completed
  /// sweep awaiting only its rescan cannot cover newly arrived data, so
  /// [rescanOnly] changes the scope in the same write that reopens the job.
  static Future<void> requeueComputeJob(
    String id, {
    bool countAttempt = false,
    bool rescanOnly = false,
  }) async {
    final db = await instance;
    await db.rawUpdate(
      'UPDATE compute_jobs SET state = ?, scope = COALESCE(?, scope), '
      'attempts = MAX(attempts - ?, 0), updated_at = ? WHERE id = ?',
      [
        'queued',
        rescanOnly ? rescanScope : null,
        countAttempt ? 0 : 1,
        DateTime.now().millisecondsSinceEpoch,
        id,
      ],
    );
  }

  static Future<void> completeComputeJob(String id) async {
    final db = await instance;
    final removed = await db.delete(
      'compute_jobs',
      where: 'id = ? AND state = ?',
      whereArgs: [id, 'running'],
    );
    if (removed != 1) throw StateError('compute job $id was not retired');
  }

  static Future<void> failComputeJob(String id, String error) async {
    final db = await instance;
    await db.update(
      'compute_jobs',
      {
        'state': 'failed',
        'reason': error,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  static Future<Map<String, dynamic>?> sleepSessionCandidate(
    String dayId,
    int algoVersion,
  ) async {
    final db = await instance;
    final rows = await db.query(
      'sleep_session_candidates',
      where: 'day_id = ? AND algo_version = ?',
      whereArgs: [dayId, algoVersion],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  static Future<void> putSleepSessionCandidate({
    required String dayId,
    required int algoVersion,
    required String payloadJson,
  }) async {
    final db = await instance;
    await db.insert('sleep_session_candidates', {
      'day_id': dayId,
      'algo_version': algoVersion,
      'payload_json': payloadJson,
      'computed_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<Map<String, dynamic>?> wakeDayFeatures(
    String dayId, [
    int? algoVersion,
  ]) async {
    final db = await instance;
    final rows = await db.query(
      'wake_day_features',
      where: algoVersion == null
          ? 'day_id = ?'
          : 'day_id = ? AND algo_version = ?',
      whereArgs: algoVersion == null ? [dayId] : [dayId, algoVersion],
      orderBy: algoVersion == null ? 'algo_version DESC' : null,
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  static Future<void> putWakeDayFeatures({
    required String dayId,
    required int algoVersion,
    required String payloadJson,
  }) async {
    final db = await instance;
    await db.insert('wake_day_features', {
      'day_id': dayId,
      'algo_version': algoVersion,
      'payload_json': payloadJson,
      'computed_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // ── journal I/O ─────────────────────────────────────────────────────────────

  /// Upsert one day's journal (tags JSON + note). Idempotent on date.
  static Future<void> putJournal(
    String date,
    String tagsJson,
    String note,
  ) async {
    final db = await instance;
    await db.insert('journal', {
      'date': date,
      'tags_json': tagsJson,
      'note': note,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Recent journal rows, newest first. [sinceDaysEpoch] (a YYYY-MM-DD label) is
  /// an optional inclusive lower bound on `date`.
  static Future<List<Map<String, dynamic>>> journalRows({
    String? sinceDaysEpoch,
  }) async {
    final db = await instance;
    if (sinceDaysEpoch != null) {
      return db.query(
        'journal',
        where: 'date >= ?',
        whereArgs: [sinceDaysEpoch],
        orderBy: 'date DESC',
      );
    }
    return db.query('journal', orderBy: 'date DESC');
  }

  /// Replace one day's numeric journal fields.
  ///
  /// The map IS the day: a field that is absent from [fields] is DELETED for
  /// that date, not left behind. Clearing a value the user cleared matters
  /// more than it sounds — a stale "3 coffees" that survives an edit becomes a
  /// data point the user never entered, and correlations are exactly where
  /// that does damage.
  ///
  /// Written in one transaction so a day is never half-updated.
  static Future<void> putJournalMetrics(
    String date,
    Map<String, JournalMetricValue> fields,
  ) async {
    final db = await instance;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.transaction((txn) async {
      await txn.delete('journal_metric', where: 'date = ?', whereArgs: [date]);
      for (final e in fields.entries) {
        await txn.insert('journal_metric', {
          'date': date,
          'field': e.key,
          'value': e.value.value,
          'at_min': e.value.atMinuteOfDay,
          'updated_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  /// One day's numeric fields, or an empty map when nothing was recorded.
  static Future<Map<String, JournalMetricValue>> journalMetricsForDay(
    String date,
  ) async {
    final db = await instance;
    final rows = await db.query(
      'journal_metric',
      where: 'date = ?',
      whereArgs: [date],
    );
    return {
      for (final r in rows)
        r['field'] as String: JournalMetricValue(
          (r['value'] as num).toDouble(),
          atMinuteOfDay: (r['at_min'] as num?)?.toInt(),
        ),
    };
  }

  /// Numeric journal fields per day, oldest first, for the correlation pass.
  /// [sinceDaysEpoch] is an optional inclusive lower bound on `date`.
  static Future<Map<String, Map<String, JournalMetricValue>>>
  journalMetricsByDay({String? sinceDaysEpoch}) async {
    final db = await instance;
    final rows = sinceDaysEpoch == null
        ? await db.query('journal_metric', orderBy: 'date ASC')
        : await db.query(
            'journal_metric',
            where: 'date >= ?',
            whereArgs: [sinceDaysEpoch],
            orderBy: 'date ASC',
          );
    final out = <String, Map<String, JournalMetricValue>>{};
    for (final r in rows) {
      (out[r['date'] as String] ??= {})[r['field']
          as String] = JournalMetricValue(
        (r['value'] as num).toDouble(),
        atMinuteOfDay: (r['at_min'] as num?)?.toInt(),
      );
    }
    return out;
  }

  /// Custom field definitions, ordered by label.
  static Future<List<JournalFieldSpec>> journalFieldDefs() async {
    final db = await instance;
    final rows = await db.query('journal_field_def', orderBy: 'label ASC');
    return [
      for (final r in rows)
        JournalFieldSpec(
          key: r['key'] as String,
          label: r['label'] as String,
          kind: JournalFieldKind.values.firstWhere(
            (k) => k.name == r['kind'],
            // A row written by a newer build with a kind this one has never
            // heard of still renders as a dose rather than crashing the whole
            // journal screen.
            orElse: () => JournalFieldKind.dose,
          ),
          unit: r['unit'] as String,
          max: (r['max_value'] as num).toDouble(),
          step: (r['step'] as num).toDouble(),
          hasTime: ((r['has_time'] as num?)?.toInt() ?? 0) == 1,
          weekdays: (r['weekdays'] as num?)?.toInt() ?? 0,
          custom: true,
        ),
    ];
  }

  /// Create-only. A conflicting key THROWS instead of replacing: REPLACE
  /// would silently rewrite another definition's metadata (label, unit, kind)
  /// while its recorded history stayed — a field that means something else
  /// wearing the old rows. The UI rejects duplicates before it gets here; the
  /// throw is the race/programmatic-caller backstop.
  static Future<void> putJournalFieldDef(JournalFieldSpec spec) async {
    final db = await instance;
    final exists = await db.query(
      'journal_field_def',
      where: 'key = ?',
      whereArgs: [spec.key],
      limit: 1,
    );
    if (exists.isNotEmpty) {
      throw StateError('journal field already exists: ${spec.key}');
    }
    await db.insert('journal_field_def', {
      'key': spec.key,
      'label': spec.label,
      'kind': spec.kind.name,
      'unit': spec.unit,
      'max_value': spec.max,
      'step': spec.step,
      'has_time': spec.hasTime ? 1 : 0,
      'weekdays': spec.weekdays,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// Update an existing definition's editable metadata by key, keeping its
  /// `created_at` and — crucially — its recorded history untouched. A missing
  /// key is a no-op (nothing to correct). The key itself never changes:
  /// renaming a key would orphan the field's readings (see the table note).
  static Future<void> updateJournalFieldDef(JournalFieldSpec spec) async {
    final db = await instance;
    await db.update(
      'journal_field_def',
      {
        'label': spec.label,
        'kind': spec.kind.name,
        'unit': spec.unit,
        'max_value': spec.max,
        'step': spec.step,
        'has_time': spec.hasTime ? 1 : 0,
        'weekdays': spec.weekdays,
      },
      where: 'key = ?',
      whereArgs: [spec.key],
    );
  }

  static Future<Map<String, int>> applyPendingActivityReviews() async {
    final db = await instance;
    return db.transaction((tx) async {
      final pending = await tx.query(
        'activity_review_days', orderBy: 'day_id', limit: 25,
      );
      final revisions = <String, int>{};
      for (final job in pending) {
        final day = job['day_id'] as String;
        revisions[day] = job['revision'] as int;
        final rows = await tx.query(
          'day_result',
          where: 'day_id = ? AND algo_version <= ?',
          whereArgs: [day, kAlgoVersion],
          orderBy: 'algo_version DESC',
          limit: 1,
        );
        final edits = await ActivityStore.napEdits(tx, day);
        if (rows.isEmpty && edits.every((e) => e.kind == NapEditKind.rejected)) {
          continue;
        }
        // An accepted snapshot remains useful even if no day bundle survived.
        // It does not make that day fully derived or invent other metrics.
        final row = rows.isEmpty
            ? <String, Object?>{
                'day_id': day,
                'algo_version': kAlgoVersion,
                'payload_json': '{}',
                'window_json': '{}',
                'partial': 1,
              }
            : Map<String, Object?>.from(rows.single);
        var bundle = <String, dynamic>{};
        var unreadable = false;
        var hasWindow = false;
        try {
          bundle = Map<String, dynamic>.from(
            jsonDecode(row['payload_json'] as String) as Map,
          );
        } catch (_) {
          // Unreadable payload: rebuild from an empty bundle so the job clears.
          // It is a nap-only stub, so it must not look derived or finalized.
          unreadable = true;
          if ((row['payload_json'] as String?)?.contains('"imported":true') ??
              false) {
            bundle['imported'] = true;
          }
          try {
            final w = jsonDecode(row['window_json'] as String) as Map;
            if (w['onset_ms'] is num && w['offset_ms'] is num) {
              bundle['sleep'] = {'window': {'value': w}};
              hasWindow = true;
            }
          } catch (_) {}
          row['partial'] = 1;
          row['finalized'] = 0;
        }
        await ActivityStore.preserveLegacyNaps(tx, day, bundle);
        final acceptedEdits = await ActivityStore.napEdits(tx, day);
        if ((row['skipped'] == 1 || bundle['skipped'] == true) &&
            acceptedEdits.any((e) => e.kind == NapEditKind.added)) {
          // This day now has accepted information for navigation and summaries,
          // but still needs derivation before it can be finalized or pruned.
          row['skipped'] = 0;
          row['partial'] = 1;
          row['finalized'] = 0;
          bundle.remove('skipped');
          bundle.remove('reason');
        }
        composeAcceptedNaps(bundle, acceptedEdits,
            nearbyWindows: await ActivityStore.nextNightWindows(tx, day));
        if (unreadable && !hasWindow) {
          // Without the main window an auto-logged nap cannot be checked
          // against the night, so nap_min would double-count; write nothing.
          final naps = (bundle['naps'] as Map?)?['value'];
          if (naps is List && naps.any((n) => n is Map && n['auto_logged'] == true)) {
            continue;
          }
        }
        // Editing naps does not recompute the retained metrics. Keep their
        // version so scheduling and pruning still require a current derivation.
        await tx.insert('day_result', {
          ...row,
          'payload_json': jsonEncode(bundle),
          'computed_at': DateTime.now().millisecondsSinceEpoch,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await tx.insert('metric_series', {
          'date': day,
          'key': 'nap_min',
          'value': (bundle['scalars'] as Map?)?['nap_min'],
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      if (revisions.isNotEmpty) {
        // Each batch changes the rollup's inputs, even without another review.
        // Advance in this transaction so cached or in-flight calculations from
        // before these day writes cannot be published as current.
        await tx.rawUpdate('UPDATE activity_review_meta SET revision = revision + 1');
      }
      return revisions;
    });
  }

  /// Whether [dayId] has a confirmed, logged or removed activity that its
  /// stored day result may not carry yet.
  static Future<bool> activityReviewQueued(String dayId) async =>
      (await (await instance).query('activity_review_days',
              where: 'day_id = ?', whereArgs: [dayId]))
          .isNotEmpty;

  static Future<void> finishActivityReviews(Map<String, int> revisions) async {
    final db = await instance;
    await db.transaction((tx) async {
      for (final e in revisions.entries) {
        await tx.delete('activity_review_days', where: 'day_id = ? AND revision = ?', whereArgs: [e.key, e.value]);
      }
    });
  }

  // ── nap edits ─────────────────────────────────────────────────────────────

  /// Log a nap the detector missed, or suppress one it invented.
  static Future<void> putNapEdit({
    required String dayId,
    required int startTs,
    required int endTs,
    required String source,
  }) async {
    final db = await instance;
    await db.transaction((tx) async {
      // A logged nap is credited whole on top of the main night's TST (nap_min,
      // total asleep, sleep-need credit), so one typed over the end of the
      // night — the doze after the alarm — counts those minutes twice.
      if (source == 'manual' &&
          await ActivityStore.overlapsMainSleep(tx, startTs, endTs)) {
        throw const ActivityReviewException(
          'That overlaps your main sleep, which already counts that time.',
        );
      }
      String? snapshot;
      if (source == 'rejected') {
        // A pre-upgrade nap may still live only in its retained day result.
        // Capture it before replacing that result with the user's rejection.
        final days = await tx.query('day_result',
          where: 'day_id = ? AND algo_version <= ?',
          whereArgs: [dayId, kAlgoVersion], orderBy: 'algo_version DESC', limit: 1);
        if (days.isNotEmpty) {
          // a corrupt stored row must not block rejecting the nap
          Map<String, dynamic>? old;
          try {
            old = Map<String, dynamic>.from(jsonDecode(days.single['payload_json'] as String) as Map);
          } catch (_) {}
          if (old != null) await ActivityStore.preserveLegacyNaps(tx, dayId, old);
        }
        final existing = await tx.query('sleep_nap',
          where: 'day_id = ? AND start_ts = ?', whereArgs: [dayId, startTs]);
        if (existing.isNotEmpty) snapshot = existing.single['payload_json'] as String?;
      }
      await tx.insert('sleep_nap', {
        'day_id': dayId, 'start_ts': startTs, 'end_ts': endTs,
        'source': source, 'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        'payload_json': snapshot,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      // Derivation drops any detection under an edit, so a pending one here
      // would never be reconciled again and could only fail to confirm.
      await ActivityStore.supersede(tx, ActivityKind.nap, startTs, endTs);
      await ActivityStore.markDayChanged(tx, dayId);
    });
  }

  static Future<void> deleteNapEdit(String dayId, int startTs) async {
    final db = await instance;
    await db.transaction((tx) async {
      final rows = await tx.query('sleep_nap',
        where: 'day_id = ? AND start_ts = ?', whereArgs: [dayId, startTs]);
      await ActivityStore.markDayChanged(tx, dayId);
      String? restoreSource, restorePayload;
      if (rows.isNotEmpty && rows.single['source'] == 'rejected') {
        final payload = rows.single['payload_json'];
        if (payload is String) {
          final source = (jsonDecode(payload) as Map)['source'];
          if (source == 'confirmed' || source == 'legacy') restoreSource = source as String;
        } else {
          // A rejection from before activity review has no snapshot, and a
          // detection that old is never offered for review again. Put the
          // window back as a legacy nap so it is not lost for good; with no
          // measured split, asleep and in-bed are the whole window.
          final cutoff = (await tx.query('activity_review_meta')).single['activated_at'] as int;
          if (startTs < cutoff) {
            final min = (((rows.single['end_ts'] as int) - startTs) / 60).round();
            restoreSource = 'legacy';
            restorePayload = jsonEncode({
              'duration_min': min, 'in_bed_min': min,
              'confidence': null, 'source': 'legacy',
            });
          }
        }
      }
      if (restoreSource != null) {
        // Removing a rejection means "Put it back". Keep its original asleep
        // minutes and confidence even after raw recordings have expired.
        // This is now an explicit decision, even for a legacy snapshot: a
        // later main-window correction must not suppress it as old detection.
        restoreSource = 'confirmed';
        final restored = Map<String, dynamic>.from(jsonDecode(
          restorePayload ?? rows.single['payload_json'] as String) as Map);
        restored['source'] = restoreSource;
        // Putting it back is the user's own decision now: an auto-logged nap
        // inside a night is absorbed, a nap they restored is not.
        restored.remove('auto_logged');
        restorePayload = jsonEncode(restored);
        await tx.update('sleep_nap', {
          'source': restoreSource,
          'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'payload_json': restorePayload,
        }, where: 'day_id = ? AND start_ts = ?', whereArgs: [dayId, startTs]);
      } else {
        await tx.delete('sleep_nap', where: 'day_id = ? AND start_ts = ?', whereArgs: [dayId, startTs]);
      }
    });
  }

  /// Whether [startTs, endTs) overlaps a main sleep already derived — the
  /// check [putNapEdit] enforces for a logged nap, readable ahead of the write
  /// so the entry screen can say why in the user's language.
  static Future<bool> napOverlapsMainSleep(int startTs, int endTs) async =>
      ActivityStore.overlapsMainSleep(await instance, startTs, endTs);

  /// Drops [dayId]'s `legacy` nap edits overlapping [startSec, endSec). Logged,
  /// confirmed and rejected edits are left alone.
  static Future<int> deleteLegacyNapsOverlapping(
      String dayId, int startSec, int endSec) async {
    final db = await instance;
    return db.delete('sleep_nap',
        where: "day_id = ? AND source = 'legacy' AND start_ts < ? AND end_ts > ?",
        whereArgs: [dayId, endSec, startSec]);
  }

  static Future<List<Map<String, dynamic>>> napEdits(String dayId) async {
    final db = await instance;
    return db.query(
      'sleep_nap',
      where: 'day_id = ?',
      whereArgs: [dayId],
      orderBy: 'start_ts ASC',
    );
  }

  /// Every day carrying a nap edit. Force-derived alongside the sleep-override
  /// days for the same reason: an edit to a finalized day has to take effect.
  static Future<Set<String>> napEditDays() async {
    final db = await instance;
    final rows = await db.query('sleep_nap', columns: ['day_id']);
    return {for (final r in rows) r['day_id'] as String};
  }

  // ── breathing sessions ────────────────────────────────────────────────────

  static Future<void> putBreathingSession({
    required int startedAt,
    required int endedAt,
    required String pattern,
    required int seconds,
    double? coherence,
    double? confidence,
  }) async {
    final db = await instance;
    await db.insert('breathing_session', {
      'started_at': startedAt,
      'ended_at': endedAt,
      'pattern': pattern,
      'seconds': seconds,
      'coherence': coherence,
      'confidence': confidence,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// MIND-06 — attach the quiet-window RMSSDs to an already-banked session.
  ///
  /// A separate write because the two windows outlive the paced block by two
  /// minutes: the row is banked when the pacing stops, and the post window is
  /// still running then. An UPDATE rather than a second insert, so a session
  /// that was too short to bank at all stays unbanked (`changes` is 0 and
  /// nothing is created behind it).
  ///
  /// A window that produced no usable estimate writes NULL rather than being
  /// skipped — "we measured and could not read it" and "we never measured" are
  /// the same row here, and both are absent, which is what the paired test
  /// drops.
  static Future<void> updateBreathingWindows({
    required int startedAt,
    double? preRmssd,
    double? postRmssd,
  }) async {
    final db = await instance;
    await db.update(
      'breathing_session',
      {'pre_rmssd': preRmssd, 'post_rmssd': postRmssd},
      where: 'started_at = ?',
      whereArgs: [startedAt],
    );
  }

  /// Recent sessions, newest first.
  static Future<List<Map<String, dynamic>>> breathingSessions({
    int limit = 30,
  }) async {
    final db = await instance;
    return db.query(
      'breathing_session',
      orderBy: 'started_at DESC',
      limit: limit,
    );
  }

  // ── lab results ───────────────────────────────────────────────────────────

  /// Upsert one result. Idempotent on (marker, date drawn), so re-entering a
  /// value corrects it instead of stacking a near-duplicate. [newMarker] is the
  /// definition of the marker when it is logged for the first time: both rows
  /// land or neither does.
  static Future<void> putLabResult({
    required String marker,
    required String takenOn,
    required double value,
    required String unit,
    String note = '',
    Map<String, dynamic>? newMarker,
  }) async {
    final db = await instance;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.transaction((txn) async {
      if (newMarker != null) {
        await txn.insert('lab_marker_def', {...newMarker, 'created_at': now});
      }
      await txn.insert('lab_result', {
        'marker': marker,
        'taken_on': takenOn,
        'value': value,
        'unit': unit,
        'note': note,
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  static Future<void> deleteLabResult(String marker, String takenOn) async {
    final db = await instance;
    await db.delete(
      'lab_result',
      where: 'marker = ? AND taken_on = ?',
      whereArgs: [marker, takenOn],
    );
  }

  /// Every result, newest draw first. [marker] narrows to one series.
  static Future<List<Map<String, dynamic>>> labResults({String? marker}) async {
    final db = await instance;
    return db.query(
      'lab_result',
      where: marker == null ? null : 'marker = ?',
      whereArgs: marker == null ? null : [marker],
      orderBy: 'taken_on DESC',
    );
  }

  /// Custom marker definitions, by label.
  static Future<List<Map<String, dynamic>>> labMarkerDefs() async {
    final db = await instance;
    return db.query('lab_marker_def', orderBy: 'label ASC');
  }

  static Future<void> putLabMarkerDef(Map<String, dynamic> row) async {
    final db = await instance;
    await db.insert('lab_marker_def', {
      ...row,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Forget a custom field's DEFINITION. Its recorded values are deliberately
  /// left alone — they were real readings, and deleting a label should not
  /// delete history.
  static Future<void> deleteJournalFieldDef(String key) async {
    final db = await instance;
    await db.delete('journal_field_def', where: 'key = ?', whereArgs: [key]);
  }

  /// Forget a custom marker's DEFINITION. Its results are left alone — those
  /// were real draws, and each row already carries its own unit, so they stay
  /// readable without it.
  static Future<void> deleteLabMarkerDef(String key) async {
    final db = await instance;
    await db.delete('lab_marker_def', where: 'key = ?', whereArgs: [key]);
  }

  // ── cycle log I/O ─────────────────────────────────────────────────────────────

  /// Save what changed about her periods and her bleeding, all or nothing. Each
  /// of [periods] replaces the markers in `[from, before)` by `row`, null to
  /// only take them away. Her notes stay on their dates: a marker with one
  /// becomes a 'note' row, which a later marker on that date takes over.
  /// A null in [bleeding] clears that day's.
  static Future<void> saveCycle(
    List<({String from, String before, Map<String, Object?>? row})> periods,
    Map<String, String?> bleeding,
  ) async {
    final db = await instance;
    await db.transaction((txn) async {
      for (final p in periods) {
        const inRange = 'date >= ? AND date < ?';
        await txn.delete('cycle_log',
            where: "$inRange AND (note IS NULL OR TRIM(note) = '')",
            whereArgs: [p.from, p.before]);
        await txn.update(
            'cycle_log', {'kind': 'note', 'end_date': null, 'after_gap': 0},
            where: inRange, whereArgs: [p.from, p.before]);
      }
      for (final p in periods) {
        if (p.row case final row?) {
          final n = await txn.update('cycle_log', row,
              where: 'date = ?', whereArgs: [row['date']]);
          if (n == 0) await txn.insert('cycle_log', row);
        }
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final MapEntry(key: date, value: how) in bleeding.entries) {
        final n = await txn.update(
            'cycle_symptom', {'bleeding': how, 'updated_at': now},
            where: 'date = ?', whereArgs: [date]);
        if (n == 0 && how != null) {
          await txn.insert('cycle_symptom', {
            'date': date,
            'symptoms_json': '[]',
            'bleeding': how,
            'updated_at': now,
          });
        }
        if (how == null) {
          await txn.delete('cycle_symptom',
              where: "date = ? AND symptoms_json = '[]' "
                  "AND (note IS NULL OR note = '')",
              whereArgs: [date]);
        }
      }
    });
  }

  /// Add a cycle marker for [date] unless that date already has one. Inside
  /// the caller's transaction [tx]. For imports, which never replace what is
  /// already on the phone: a date that has a marker is left alone, and the
  /// answer says whether that marker is the same one or a different one, so
  /// the report never calls a different entry "already here".
  static Future<ImportRowFate> addCycleLogIfAbsent(DatabaseExecutor tx,
      String date, String kind,
      {String? note, String? end, bool afterGap = false}) async {
    final here = await tx.rawQuery(
        'SELECT kind, note, end_date, after_gap FROM cycle_log '
        'WHERE date = ? LIMIT 1',
        [date]);
    if (here.isNotEmpty) {
      final h = here.single;
      if (h['kind'] == 'note' && kind != 'note') {
        // Only her note is left here: the marker joins it.
        await tx.update('cycle_log',
            {'kind': kind, 'end_date': end, 'after_gap': afterGap ? 1 : 0},
            where: 'date = ?', whereArgs: [date]);
        return ImportRowFate.added;
      }
      return h['kind'] == kind &&
              _sameNote(h['note'], note) &&
              h['end_date'] == end &&
              (h['after_gap'] == 1) == afterGap
          ? ImportRowFate.alreadyHere
          : ImportRowFate.differs;
    }
    await tx.insert('cycle_log', {
      'date': date,
      'kind': kind,
      'note': note,
      'end_date': end,
      'after_gap': afterGap ? 1 : 0,
    });
    return ImportRowFate.added;
  }

  /// Notes as a sheet carries them: absent and empty are the same, and the
  /// surrounding whitespace a spreadsheet trims is not a difference.
  static bool _sameNote(Object? a, Object? b) =>
      ('${a ?? ''}').trim() == ('${b ?? ''}').trim();

  /// Add [date]'s symptoms unless that date already has an entry. Same
  /// contract as [addCycleLogIfAbsent]; the symptoms compare as a set.
  static Future<ImportRowFate> addCycleSymptomIfAbsent(DatabaseExecutor tx,
      String date, List<String> symptoms,
      {String? note, String? bleeding}) async {
    final here = await tx.rawQuery(
        'SELECT symptoms_json, note, bleeding FROM cycle_symptom WHERE date = ? LIMIT 1',
        [date]);
    if (here.isNotEmpty) {
      final h = here.single;
      Set<String>? stored;
      try {
        stored = {
          for (final x in jsonDecode('${h['symptoms_json']}') as List) '$x',
        };
      } catch (_) {
        stored = null; // unreadable here: not provably the same
      }
      final same = stored != null &&
          stored.length == symptoms.toSet().length &&
          stored.containsAll(symptoms) &&
          _sameNote(h['note'], note) &&
          h['bleeding'] == bleeding;
      return same ? ImportRowFate.alreadyHere : ImportRowFate.differs;
    }
    await tx.insert('cycle_symptom', {
      'date': date,
      'symptoms_json': jsonEncode(symptoms),
      'note': note,
      'bleeding': bleeding,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    });
    return ImportRowFate.added;
  }

  /// Add a breathing session unless one already starts at the same moment.
  /// Same contract as [addCycleLogIfAbsent]: the one here is compared on
  /// every column [row] carries.
  static Future<ImportRowFate> addBreathingSessionIfAbsent(
      DatabaseExecutor tx, Map<String, Object?> row) async {
    final here = await tx.rawQuery(
        'SELECT * FROM breathing_session WHERE started_at = ? LIMIT 1',
        [row['started_at']]);
    if (here.isNotEmpty) {
      final h = here.single;
      return row.entries.every((e) => _sameStoredValue(e.value, h[e.key]))
          ? ImportRowFate.alreadyHere
          : ImportRowFate.differs;
    }
    await tx.insert('breathing_session', row);
    return ImportRowFate.added;
  }

  /// All cycle markers, oldest first.
  static Future<List<Map<String, dynamic>>> cycleLogs() async {
    final db = await instance;
    return db.query('cycle_log', orderBy: 'date ASC');
  }

  // ── sessions (workouts) I/O ────────────────────────────────────────────────

  /// Upsert a workout session row (INSERT OR REPLACE — idempotent on id).
  static Future<void> putSession(Map<String, dynamic> row,
      {bool retireSuggestions = true}) async {
    final db = await instance;
    await db.transaction((tx) async {
      // The distance a person typed (v65) is not the writer's to know: a row
      // that does not name it keeps what is stored, read in this same
      // transaction so a save landing mid-stop is not replaced by a stale null.
      if (!row.containsKey('entered_distance_m')) {
        final old = await tx.query('sessions',
            columns: ['entered_distance_m'],
            where: 'id = ?',
            whereArgs: [row['id']]);
        if (old.isNotEmpty && old.first['entered_distance_m'] != null) {
          row = {...row, 'entered_distance_m': old.first['entered_distance_m']};
        }
      }
      await tx.insert('sessions', row, conflictAlgorithm: ConflictAlgorithm.replace);
      final start = row['start_ts'] as int?;
      if (start != null && retireSuggestions) {
        await ActivityStore.supersede(tx, ActivityKind.workout, start,
          (row['end_ts'] as int?) ?? DateTime.now().millisecondsSinceEpoch ~/ 1000);
      }
    });
  }

  /// End a LIVE session at [endTs]. A targeted update, not `putSession`: a
  /// finished row is left alone (re-ending it would stretch its window to now)
  /// and a score written since the caller's read is not reverted. Returns the
  /// number of rows changed.
  static Future<int> endLiveSession(String id, int endTs) async {
    final db = await instance;
    return db.transaction((tx) async {
      final rows = await tx.query('sessions',
          columns: ['start_ts'],
          where: "id = ? AND status = 'live'",
          whereArgs: [id]);
      if (rows.isEmpty) return 0;
      await tx.update('sessions', {'status': 'done', 'end_ts': endTs},
          where: 'id = ?', whereArgs: [id]);
      final start = (rows.first['start_ts'] as num?)?.toInt();
      if (start != null) {
        await ActivityStore.supersede(tx, ActivityKind.workout, start, endTs);
      }
      return 1;
    });
  }

  /// id/start/end of every session ever logged, and nothing else: the overlap
  /// check needs the whole history but none of the score or trace columns.
  static Future<List<Map<String, dynamic>>> sessionSpans() async =>
      (await instance)
          .query('sessions', columns: ['id', 'start_ts', 'end_ts']);

  /// Move a session's window. Not `putSession`: the row's type correction,
  /// RPE and private flag must survive. What was measured over the OLD window
  /// (the frozen HR trace, average HR, zone minutes) belongs to other seconds,
  /// so it goes; a re-score fills it again if the new window is still on
  /// record. Returns the number of rows changed.
  static Future<int> setSessionWindow(String id, int startTs, int? endTs) async {
    final db = await instance;
    return db.transaction((tx) async {
      final n = await tx.update(
        'sessions',
        {
          'start_ts': startTs,
          'end_ts': endTs,
          'trace_json': null,
          'trace_samples': null,
          'avg_hr': null,
          'zone_min_json': null,
          // The km it came from may no longer be inside the window.
          'vo2max_estimate': null,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      if (n > 0) {
        // Cut from the old window too; a re-score writes them again.
        await tx.delete('workout_split',
            where: 'session_id = ?', whereArgs: [id]);
        await ActivityStore.supersede(tx, ActivityKind.workout, startTs,
            endTs ?? DateTime.now().millisecondsSinceEpoch ~/ 1000);
      }
      return n;
    });
  }

  /// Update ONLY a session's derived score columns.
  ///
  /// Deliberately not `putSession`: that is INSERT-OR-REPLACE over the whole
  /// row, so a re-score computed from a snapshot would also rewrite columns it
  /// never read — `hrr_bpm` (backfilled by the derivation engine) and `type`
  /// (the athlete correcting a mislabelled workout) are both written by their
  /// own narrow UPDATEs and would be reverted. Returns the number of rows
  /// changed (0 when the session has since been deleted).
  static Future<int> setSessionScores(
    String id, {
    required double? strain,
    required double? calories,
    required int? maxHr,
    required String zoneMinJson,
    int? avgHr,
    String? traceJson,
    int? traceSamples,
    (int, int)? ifWindow,
    ({Iterable<String> sources, bool dropWearable})? stamp,
  }) async {
    final db = await instance;
    // [stamp]: the sensor stamp is written in the SAME transaction as the
    // scores, so a failed or late stamp never leaves new scores under an old
    // stamp, and a retime that landed first (window guard) writes neither.
    return db.transaction((txn) async {
      final n = await _updateSessionScores(txn, id,
          strain: strain,
          calories: calories,
          maxHr: maxHr,
          zoneMinJson: zoneMinJson,
          avgHr: avgHr,
          traceJson: traceJson,
          traceSamples: traceSamples,
          ifWindow: ifWindow);
      if (n > 0 && stamp != null) {
        await _applySensorStamp(txn, id, stamp.sources,
            dropWearable: stamp.dropWearable);
      }
      return n;
    });
  }

  static Future<int> _updateSessionScores(
    DatabaseExecutor db,
    String id, {
    required double? strain,
    required double? calories,
    required int? maxHr,
    required String zoneMinJson,
    int? avgHr,
    String? traceJson,
    int? traceSamples,
    (int, int)? ifWindow,
  }) {
    return db.update(
      'sessions',
      {
        'strain': strain,
        'calories': calories,
        'max_hr': maxHr,
        'zone_min_json': zoneMinJson,
        // Only when the re-score actually measured one. Writing null over a
        // previously-banked average because THIS pass found no substrate would
        // delete a real measurement.
        'avg_hr': ?avgHr,
        // Same rule for the frozen trace: only ever written when this pass
        // actually read a window. A pass that found no substrate must not wipe
        // the trace banked by an earlier one — the substrate is gone for good.
        'trace_json': ?traceJson,
        'trace_samples': ?traceSamples,
      },
      // [ifWindow]: write only while the row still has the window these scores
      // were computed over, so a retime that landed first is not overwritten.
      where: ifWindow == null
          ? 'id = ?'
          : 'id = ? AND start_ts = ? AND end_ts = ?',
      whereArgs: ifWindow == null ? [id] : [id, ifWindow.$1, ifWindow.$2],
    );
  }

  /// Whether a [source] session already starts at [startTs], under any id.
  static Future<bool> hasSessionStartingAt(String source, int startTs) async {
    final db = await instance;
    final rows = await db.query('sessions',
        columns: ['id'],
        where: 'source = ? AND start_ts = ?',
        whereArgs: [source, startTs],
        limit: 1);
    return rows.isNotEmpty;
  }

  static Future<Map<String, dynamic>?> session(String id) async {
    final db = await instance;
    final rows = await db.query(
      'sessions',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// The one session row (if any) still `status='live'` — i.e. its
  /// `stopWorkout`/finalize write never happened, most likely because the app
  /// was killed mid-workout. On a healthy run there is at most one (a second
  /// `startWorkout` can't begin while `activeWorkout` is already set), but a
  /// crash could in principle strand more than one across restarts, so this
  /// returns every match, newest first, rather than assuming exactly one.
  /// Used at startup to reconcile the orphaned-live-workout bug (issue: "can't
  /// stop workout, only delete" — activeWorkout was never rehydrated from this
  /// row, so the in-app stop control was unreachable after a restart).
  static Future<List<Map<String, dynamic>>> liveSessions() async {
    final db = await instance;
    return db.query(
      'sessions',
      where: "status = 'live'",
      orderBy: 'start_ts DESC',
    );
  }

  /// Sessions whose `start_ts` (epoch SECONDS) is in [fromTs, toTs], newest first.
  /// How many FINISHED sessions exist, ever. Counted in SQL: the Workouts tab
  /// awaits this while it opens, and it used to pull every session row an
  /// install had ever written (full payload, sorted) back across the platform
  /// channel to add up one integer.
  static Future<int> finishedSessionCount() async {
    final db = await instance;
    final r = await db.rawQuery(
      "SELECT COUNT(*) c FROM sessions WHERE status IS NOT 'live'",
    );
    return (r.first['c'] as num?)?.toInt() ?? 0;
  }

  /// The activity streak's input: when each finished workout started and how
  /// long it ran, and nothing else. Two narrow columns instead of the full
  /// session payload, because the streak walks the whole history. Band and
  /// manual sessions come from `sessions` (finished only, and never a private
  /// one: private means hidden from summaries and exports, and the streak card
  /// is both), workouts another app
  /// recorded from `imported_workout` (a row without a source is skipped, the
  /// same rule the Activity list uses). Epoch SECONDS; `minutes` is null when
  /// the row carries no duration.
  static Future<List<({int startTs, int? minutes})>> workoutStartsForStreak() async {
    final db = await instance;
    final out = <({int startTs, int? minutes})>[];
    final own = await db.rawQuery(
      "SELECT start_ts, end_ts, duration_min FROM sessions "
      "WHERE status IS NOT 'live' AND start_ts IS NOT NULL AND private = 0",
    );
    for (final r in own) {
      final s = (r['start_ts'] as num?)?.toInt();
      if (s == null) continue;
      final e = (r['end_ts'] as num?)?.toInt();
      final m = (r['duration_min'] as num?)?.toInt() ??
          (e != null && e > s ? ((e - s) / 60).round() : null);
      out.add((startTs: s, minutes: m));
    }
    final imp = await db.rawQuery(
      "SELECT start_ts, end_ts FROM imported_workout "
      "WHERE start_ts IS NOT NULL AND end_ts IS NOT NULL AND end_ts > start_ts "
      "AND source IS NOT NULL AND TRIM(source) <> ''",
    );
    for (final r in imp) {
      final s = (r['start_ts'] as num?)?.toInt();
      final e = (r['end_ts'] as num?)?.toInt();
      if (s == null || e == null) continue;
      out.add((startTs: s, minutes: ((e - s) / 60).round()));
    }
    return out;
  }

  /// Everything the year wrap adds up for [year], plus the first two weeks of
  /// the next one. Days a wearable only estimated are left out, as trends do,
  /// and so are private sessions.
  static Future<YearWrapRows> yearWrapRows(int year) =>
      withReadExecutor((db) async {
        final from = '$year-01-01', to = '${year + 1}-01-14';
        final fromTs = DateTime(year).millisecondsSinceEpoch ~/ 1000;
        final toTs = DateTime(year + 1, 1, 15).millisecondsSinceEpoch ~/ 1000;
        final series = <String, Map<String, double>>{};
        for (final key in const [
          'steps', 'tst_min', 'rhr', 'active_min', 'sleep_onset_sec', //
          'midsleep_sec', 'readiness',
        ]) {
          final notOurs = await metricNotOursDates(key, executor: db);
          series[key] = {
            for (final r in await metricSeries(key, from: from, executor: db))
              if ((r['date'] as String).compareTo(to) <= 0 &&
                  !notOurs.contains(r['date']))
                r['date'] as String: (r['value'] as num).toDouble(),
          };
        }
        const mine = "se.status IS NOT 'live' AND se.private = 0 "
            'AND se.start_ts >= ? AND se.start_ts < ?';
        final span = [fromTs, toTs];
        final before = await db.rawQuery(
          "SELECT 1 FROM metric_series WHERE date < ? AND value IS NOT NULL "
          'AND key IN (\'steps\', \'tst_min\', \'rhr\') '
          'UNION ALL SELECT 1 FROM sessions WHERE start_ts < ? LIMIT 1',
          [from, fromTs],
        );
        return (
          hasEarlier: before.isNotEmpty,
          series: series,
          sessions: [
            for (final s in await db.rawQuery(
                'SELECT se.id, se.start_ts, se.end_ts, se.type, '
                'se.duration_min, se.entered_distance_m, '
                '(SELECT SUM(w.meters) FROM workout_split w '
                'WHERE w.session_id = se.id) AS meters, '
                'EXISTS (SELECT 1 FROM workout_route r '
                'WHERE r.session_id = se.id) AS routed '
                'FROM sessions se WHERE $mine ORDER BY se.start_ts',
                span))
              {...s},
          ],
          sets: await db.rawQuery(
              'SELECT s.session_id, s.exercise_key, s.reps, s.load_kg, '
              's.rest_sec FROM strength_set s '
              'JOIN sessions se ON se.id = s.session_id '
              'WHERE $mine ORDER BY se.start_ts, s.seq',
              span),
          naps: await db.rawQuery(
              'SELECT start_ts, end_ts FROM sleep_nap '
              "WHERE start_ts >= ? AND start_ts < ? AND source IS NOT 'rejected'",
              span),
          foods: await db.rawQuery(
              'SELECT label, date, COUNT(*) AS n FROM food_entry '
              'WHERE date >= ? AND date <= ? GROUP BY label, date',
              [from, to]),
          breathing: await db.rawQuery(
              // Stored in milliseconds, unlike the rest; served in seconds.
              'SELECT started_at / 1000 AS started_at, seconds '
              'FROM breathing_session '
              'WHERE started_at >= ? AND started_at < ?',
              [fromTs * 1000, toTs * 1000]),
        );
      });

  /// TS-03 — the highest heart rate the band has ever OBSERVED on this user,
  /// and the local day it was held on. Null when no day ever produced one.
  ///
  /// Every value in the `hr_ceiling_bpm` series already passed the hold +
  /// corroborating-motion guard in analytics' `observed_max_hr.dart`. THE MAX
  /// MUST ONLY EVER BE TAKEN OVER THAT SERIES: a max over `sessions.max_hr`
  /// would be one PPG artifact away from dragging every zone boundary in the
  /// app up forever, with nothing on screen to say why.
  ///
  /// All-time, not a trailing window. This is "highest we've seen"; a ceiling
  /// that silently aged out of a window would move every zone edge with no
  /// visible cause. The date rides along so an old one is attributable.
  static Future<({double bpm, String date})?> observedHrCeiling() async {
    final db = await instance;
    final rows = await db.rawQuery(
      "SELECT date, value FROM metric_series "
      "WHERE key = 'hr_ceiling_bpm' AND value IS NOT NULL "
      'ORDER BY value DESC LIMIT 1',
    );
    if (rows.isEmpty) return null;
    final d = rows.first['date'], v = rows.first['value'];
    if (d is! String || v is! num) return null;
    return (bpm: v.toDouble(), date: d);
  }

  /// The `device_family` of the most recent session that carries one, or null.
  ///
  /// The zone ceiling is a per-family constant, so a screen that prints zone
  /// EDGES has to say which strap they belong to — and it has to be able to say
  /// it for a user who has not synced in a week (`decoded_onehz` is pruned at
  /// `rawRetentionDays`; `sessions` is not). NULL is unknown and stays unknown:
  /// a pre-schema-41 session, an import and a raw replay all carry none, and an
  /// uncalibrated strap is never gen4 with a different badge.
  static Future<String?> latestSessionDeviceFamily() async {
    final db = await instance;
    final rows = await db.rawQuery(
      "SELECT device_family FROM sessions "
      "WHERE device_family IS NOT NULL AND device_family <> '' "
      'ORDER BY start_ts DESC LIMIT 1',
    );
    return rows.isEmpty ? null : rows.first['device_family'] as String?;
  }

  static Future<List<Map<String, dynamic>>> sessionsInRange(
    int fromTs,
    int toTs, {
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? await instance;
    return withoutFlagOffScores(await db.query(
      'sessions',
      where: 'start_ts >= ? AND start_ts <= ?',
      whereArgs: [fromTs, toTs],
      orderBy: 'start_ts DESC',
    ), executor: db);
  }

  /// Every session that ended after [fromTs], or has not ended.
  static Future<List<Map<String, dynamic>>> sessionsEndingAfter(
          int fromTs) async =>
      (await instance).query('sessions',
          columns: ['start_ts', 'end_ts', 'status'],
          where: 'end_ts > ? OR end_ts IS NULL',
          whereArgs: [fromTs]);

  /// The most-used finished sessions' activity keys, most-used first — rows
  /// of `{'type', 'n', 'last_ts'}` for the activity picker's quick row.
  /// `type` comes back NORMALIZED exactly the way [activityByName] resolves
  /// it (`lower(replace(type, ' ', '_'))`, the same rule as `Activity.typeKey`),
  /// so 'Running' and 'running' count as one activity and can never rank an
  /// activity low or show it twice. [sinceTs] bounds the window (the picker
  /// passes 90 days so a seasonal sport does not stay pinned at the top
  /// forever); null counts all history. Live sessions never count, and
  /// `last_ts` breaks ties so a newly started sport does not sink below an
  /// old habit. [limit] caps the ranked rows returned — a caller that drops
  /// unresolvable types itself should fetch more than it displays, or
  /// unknown types could crowd out every known one before the limit.
  /// [toTs] bounds the window from above (defaults to now) so a future-dated
  /// row (clock skew) cannot inflate a count. Only sessions this app started
  /// count: scored imports (`scored_import`) and WHOOP exports (`whoop`) also
  /// live in `sessions`, and the quick row's tiles START a session, so
  /// someone else's recording must not outrank what this user does here.
  static Future<List<Map<String, dynamic>>> mostUsedActivityTypes({
    int? sinceTs,
    int? toTs,
    int limit = 6,
  }) async {
    final db = await instance;
    final args = <Object?>[];
    var where = "status = 'done' AND type IS NOT NULL AND type <> '' "
        "AND source NOT IN ('scored_import', 'whoop') AND start_ts <= ?";
    args.add(toTs ?? DateTime.now().millisecondsSinceEpoch ~/ 1000);
    if (sinceTs != null) {
      where += ' AND start_ts >= ?';
      args.add(sinceTs);
    }
    args.add(limit);
    return db.rawQuery(
      "SELECT lower(replace(type, ' ', '_')) AS type, COUNT(*) AS n, "
      'MAX(start_ts) AS last_ts FROM sessions '
      'WHERE $where GROUP BY lower(replace(type, \' \', \'_\')) '
      'ORDER BY n DESC, last_ts DESC, type ASC LIMIT ?',
      args,
    );
  }

  /// What a session's sensor scored: served empty, not stored empty.
  static const List<String> _sensorScoreColumns = [
    'calories',
    'strain',
    'max_hr',
    'avg_hr',
    'vo2max_estimate',
    'zone_min_json',
    'hrr_bpm',
    'trace_json',
    'trace_samples',
  ];

  /// [rows] with the scored columns ([_sensorScoreColumns]) empty on each
  /// finished session whose window's worn seconds all came from a device
  /// whose flag is now off: not the band, no flagged-on workout sensor
  /// ([sessionSensorSources]), not the active wearable (rule R6). The stored
  /// row is untouched, so turning the flag back on serves it again. A window
  /// with no worn rows left (pruned, or hand-entered) keeps its score.
  static Future<List<Map<String, dynamic>>> withoutFlagOffScores(
      List<Map<String, dynamic>> rows, {DatabaseExecutor? executor}) async {
    final off = await _flagOffOnly(rows, executor: executor);
    return [
      for (var i = 0; i < rows.length; i++)
        off[i]
            ? {...rows[i], for (final c in _sensorScoreColumns) c: null}
            : rows[i],
    ];
  }

  /// Stamp sources that count as on: flagged workout sensors plus the active wearable.
  // ponytail: the stamp is the adapter id, so two wearables of one adapter share
  // it; carrying the device id in session_sensor is the upgrade path.
  static Set<String> get sessionStampSourcesOn =>
      {...sessionSensorSources, ?sessionWearableSource};

  /// For each of [rows], whether that finished session's window has worn
  /// seconds and every one of them came from a device whose flag is now off
  /// (see [withoutFlagOffScores]).
  ///
  /// The stamps are read once for the list, and a window that ended before the
  /// oldest kept second is not probed: retention holds days, a workout list
  /// spans years.
  static Future<List<bool>> _flagOffOnly(List<Map<String, dynamic>> rows,
      {DatabaseExecutor? executor}) async {
    final out = List<bool>.filled(rows.length, false);
    final finished = [
      for (var i = 0; i < rows.length; i++)
        if (rows[i]['start_ts'] is num &&
            rows[i]['end_ts'] is num &&
            rows[i]['status'] == 'done')
          i,
    ];
    if (finished.isEmpty) return out;
    final db = executor ?? await instance;
    // Scored by a workout sensor whose flag is now off: its score is that
    // sensor's whatever else the window holds (a band's partial minutes, the
    // wearable's) and once its raw is pruned.
    // ponytail: a stamped window the band also measured serves empty too,
    // not band-only; rescore it from the band's rows if that matters.
    // ponytail: a wearable-scored session whose raw was pruned before stamps
    // existed has no stamp, so its stored score still serves with the wearable
    // off; backfill from sessions.device_family if that matters.
    final on = sessionStampSourcesOn;
    final one = finished.length == 1;
    final stampedOff = {
      for (final r in await db.query('session_sensor',
          columns: ['session_id', 'source'],
          where: one ? 'session_id = ?' : null,
          whereArgs: one ? [rows[finished.single]['id']] : null))
        if (!on.contains(r['source'])) r['session_id'],
    };
    final oldest = Sqflite.firstIntValue(await db.rawQuery(
        'SELECT MIN(rec_ts) FROM decoded_onehz WHERE rec_ts > 0'));
    // Two existence probes instead of reading every second: any worn row from
    // an on source, and any worn row at all. One statement, so a sync that
    // commits mid-check cannot show the probes two different stores.
    const window = 'SELECT 1 FROM decoded_onehz '
        'WHERE rec_ts >= ? AND rec_ts <= ? AND hr > 0';
    final orOn = on.isEmpty
        ? ''
        : ' OR source IN (${List.filled(on.length, '?').join(', ')})';
    for (final i in finished) {
      if (stampedOff.contains(rows[i]['id'])) {
        out[i] = true;
        continue;
      }
      final s = (rows[i]['start_ts'] as num).toInt();
      final e = (rows[i]['end_ts'] as num).toInt();
      if (s > 0 && (oldest == null || e < oldest)) continue;
      final seen = (await db.rawQuery(
              'SELECT EXISTS($window AND (${derivableSourceSql()}$orOn)) AS ours, '
              'EXISTS($window) AS worn',
              [s, e, ...on, s, e]))
          .first;
      out[i] = seen['ours'] == 0 && seen['worn'] == 1;
    }
    return out;
  }

  /// Rewrites `session_score_mask` to the finished sessions
  /// [withoutFlagOffScores] would serve empty, so `v_sessions` (the coach's
  /// SQL and the CSV export) blanks the same scores. Run before reading it:
  /// the mask follows the flags and the substrate, neither of which a view
  /// can see.
  static Future<void> refreshSessionScoreMask() async {
    final db = await instance;
    final rows = await db.query('sessions',
        columns: ['id', 'start_ts', 'end_ts', 'status'],
        where: "status = 'done'");
    final off = await _flagOffOnly(rows);
    final ids = [
      for (var i = 0; i < rows.length; i++)
        if (off[i]) rows[i]['id'],
    ];
    await db.transaction((txn) async {
      await txn.delete('session_score_mask');
      for (final id in ids) {
        await txn.insert('session_score_mask', {'session_id': id});
      }
    });
  }

  /// Every workout sensor stamped on session [id] ([stampSessionSensor]).
  static Future<Set<String>> sessionSensorsOf(Object? id,
      {DatabaseExecutor? executor}) async => {
        for (final r in await (executor ?? await instance).query('session_sensor',
            columns: ['source'], where: 'session_id = ?', whereArgs: [id]))
          r['source'] as String,
      };

  /// Records that workout sensor [source] (an adapter id) scored session
  /// [id], so [withoutFlagOffScores] serves the score empty while that
  /// sensor's flag is off, after its raw rows are gone too. One row per
  /// sensor: a later one adds to the stamp, it does not replace it.
  static Future<void> stampSessionSensor(String id, String source) async {
    final db = await instance;
    await db.insert('session_sensor', {'session_id': id, 'source': source},
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Re-stamps session [id] after a pass rewrote its score from its window:
  /// drops every wearable stamp (active or not: a retime or edit save can
  /// take the window from a wearable that has since been switched off) and
  /// adds every one of [sources]. A flagged workout sensor's stamp is never dropped
  /// here: the live controller wrote it and its tally may still be the
  /// stored score.
  ///
  /// [ifWindow] guards the whole write: nothing changes unless the session
  /// row still has that window (a retime that landed first owns the stamp).
  /// [dropWearable] false adds [sources] without dropping anything, for a pass
  /// that kept the stored scores (they are still the old stamp's).
  static Future<void> setSessionSensor(String id, Iterable<String> sources,
      {(int, int)? ifWindow, bool dropWearable = true}) async {
    final db = await instance;
    await db.transaction((txn) async {
      if (ifWindow != null) {
        final r = await txn.query('sessions',
            columns: ['start_ts', 'end_ts'],
            where: 'id = ? AND start_ts = ? AND end_ts = ?',
            whereArgs: [id, ifWindow.$1, ifWindow.$2],
            limit: 1);
        if (r.isEmpty) return;
      }
      await _applySensorStamp(txn, id, sources, dropWearable: dropWearable);
    });
  }

  static Future<void> _applySensorStamp(
      DatabaseExecutor txn, String id, Iterable<String> sources,
      {bool dropWearable = true}) async {
    final keep = sessionSensorSources.toList();
    if (dropWearable) {
      await txn.delete('session_sensor',
          where: keep.isEmpty
              ? 'session_id = ?'
              : 'session_id = ? AND source NOT IN '
                  '(${List.filled(keep.length, '?').join(',')})',
          whereArgs: [id, ...keep]);
    }
    for (final source in sources) {
      await txn.insert('session_sensor', {'session_id': id, 'source': source},
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
  }

  static Future<void> deleteSession(String id) async {
    final db = await instance;
    // One transaction: the children are found only through `sessions`, so a
    // kill after the owner row went left them unreachable (a deleted
    // workout's GPS trail kept riding along in every export).
    await db.transaction((txn) async {
      final win = await txn.query('sessions',
          columns: ['start_ts', 'end_ts'], where: 'id = ?', whereArgs: [id]);
      final sensors = await txn.query('session_sensor',
          columns: ['source'], where: 'session_id = ?', whereArgs: [id]);
      await txn.delete('sessions', where: 'id = ?', whereArgs: [id]);
      await txn.delete('session_sensor',
          where: 'session_id = ?', whereArgs: [id]);
      // Cascade: a route belongs to its session (on-device only, no FK
      // enforced).
      await txn.delete('workout_route',
          where: 'session_id = ?', whereArgs: [id]);
      // …and its frozen per-km splits (CV-01), same reason.
      await txn.delete('workout_split',
          where: 'session_id = ?', whereArgs: [id]);
      // …and so do its typed sets. These used to survive the delete, so a
      // mistyped 200 kg set on a deleted workout kept coming back as
      // "previous" and "best" on the strength screen and kept exporting
      // under a dead session_id.
      await txn.delete('strength_set',
          where: 'session_id = ?', whereArgs: [id]);
      // …and the chest-strap HR/RR logged against it, like the date-range
      // delete already does.
      await txn.delete('external_hr',
          where: 'session_id = ?', whereArgs: [id]);
      // The strap's live samples land in decoded_onehz/decoded_rr (source =
      // its adapter id), not external_hr. Drop its rows in the workout window,
      // beats with their 1 Hz rows. Band rows (source NULL) and any wearable's
      // stay (the stamp also holds wearable ids, active or since switched
      // off); so do rows another session stamped with the same sensor covers.
      final sources = [
        for (final r in sensors)
          if (kWorkoutArmedSensors.contains(r['source'])) r['source'] as String
      ];
      // An open window (end_ts NULL: never closed) has no upper bound, so it
      // would take every later strap row with it; leave those rows alone.
      final endTs = win.isEmpty ? null : win.first['end_ts'] as int?;
      if (endTs != null && sources.isNotEmpty) {
        final start = (win.first['start_ts'] as int) * 1000;
        final marks = List.filled(sources.length, '?').join(',');
        final args = [...sources, start, endTs * 1000];
        // Each table is scoped by its own source/ts_ms, so a beat with no 1 Hz
        // row at the same second is dropped too.
        for (final t in const ['decoded_rr', 'decoded_onehz']) {
          await txn.rawDelete(
            'DELETE FROM $t WHERE source IN ($marks) AND ts_ms >= ? '
            'AND ts_ms <= ? AND NOT EXISTS (SELECT 1 FROM sessions o JOIN '
            'session_sensor os ON os.session_id = o.id '
            'WHERE os.source = $t.source AND $t.ts_ms >= o.start_ts * 1000 '
            'AND (o.end_ts IS NULL OR $t.ts_ms <= o.end_ts * 1000))',
            args,
          );
        }
      }
    });
  }

  // ── workout GPS routes (run/ride/walk) I/O ─────────────────────────────────
  // Recorded on-device only; never uploaded. Ordered by seq within a session.

  static Future<void> _createWorkoutRoute(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS workout_route (
        session_id TEXT NOT NULL,
        seq INTEGER NOT NULL,
        ts_ms INTEGER NOT NULL,
        lat REAL NOT NULL,
        lng REAL NOT NULL,
        alt REAL,
        accuracy REAL,
        PRIMARY KEY (session_id, seq)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_workout_route_session '
      'ON workout_route(session_id, seq)',
    );
  }

  /// workout_split — per-KILOMETRE splits, frozen at finalize (CV-01 / TS-07).
  ///
  /// WHY A TABLE AND NOT A QUERY. A split's `avg_hr` is computed on demand by
  /// joining the route against `decoded_onehz`, which is gone at
  /// `rawRetentionDays`. So there is NO retroactive index here and never can
  /// be: this write is the whole gate, it is FORWARD-ONLY, and it produces its
  /// first honest chart 8-12 weeks after it ships. Nothing reads this table
  /// yet.
  ///
  /// `net_elev_m` is the elevation change over the WHOLE kilometre, not a
  /// per-point sum. GPS altitude error is tens of metres pointwise and there is
  /// no barometer in this stack, so a 1 m-deadband ascent total would be mostly
  /// noise; the net over a km is the only elevation figure the fix supports.
  /// NULL when any point in the split carried no altitude — never 0, which
  /// would read as "flat".
  ///
  /// Kilometres only. The UI also renders miles, but that is a display unit for
  /// the same route; a second stored copy of the same run in different bins is
  /// not a second measurement.
  static Future<void> _createWorkoutSplit(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS workout_split (
        session_id TEXT NOT NULL,
        km INTEGER NOT NULL,
        meters REAL NOT NULL,
        duration_sec INTEGER NOT NULL,
        avg_hr REAL,
        net_elev_m REAL,
        PRIMARY KEY (session_id, km)
      )
    ''');
  }

  /// Replace the stored splits for one session (empty list clears them).
  /// INSERT OR REPLACE on (session_id, km), so a later pass over a fuller
  /// window overwrites rather than duplicating.
  static Future<void> putWorkoutSplits(
    String sessionId,
    List<Map<String, Object?>> rows,
  ) async {
    final db = await instance;
    await db.transaction((txn) async {
      await txn.delete(
        'workout_split',
        where: 'session_id = ?',
        whereArgs: [sessionId],
      );
      for (final r in rows) {
        await txn.insert('workout_split', {
          'session_id': sessionId,
          ...r,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  /// The stored splits for one session, in order. Empty when the session
  /// predates this table or had no route — never inferred.
  static Future<List<Map<String, dynamic>>> workoutSplits(
    String sessionId,
  ) async {
    final db = await instance;
    return db.query(
      'workout_split',
      where: 'session_id = ?',
      whereArgs: [sessionId],
      orderBy: 'km ASC',
    );
  }

  /// Additive: add the `speed` column (smoothed instantaneous m/s) to an
  /// existing workout_route table. Guarded — fresh installs get it from
  /// _createWorkoutRoute directly once that's updated; ALTER … ADD COLUMN
  /// throws if it's already there.
  static Future<void> _ensureWorkoutRouteSpeed(Database db) =>
      _addColumnIfMissing(db, 'workout_route', 'speed', 'REAL');

  /// Append a batch of route rows (INSERT OR REPLACE — idempotent on
  /// (session_id, seq)). Each row is a [RoutePoint.toRow] map.
  static Future<void> appendRoutePoints(
    String sessionId,
    List<Map<String, Object?>> rows,
  ) async {
    if (rows.isEmpty) return;
    final db = await instance;
    final batch = db.batch();
    for (final r in rows) {
      batch.insert(
        'workout_route',
        r,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  /// All route rows for a session, ordered by seq.
  static Future<List<Map<String, dynamic>>> routePoints(
    String sessionId,
  ) async {
    final db = await instance;
    return db.query(
      'workout_route',
      where: 'session_id = ?',
      whereArgs: [sessionId],
      orderBy: 'seq ASC',
    );
  }

  /// True when a session has any recorded route points (cheap existence check).
  static Future<bool> sessionHasRoute(String sessionId) async {
    final db = await instance;
    final rows = await db.rawQuery(
      'SELECT 1 FROM workout_route WHERE session_id = ? LIMIT 1',
      [sessionId],
    );
    return rows.isNotEmpty;
  }

  /// 1 Hz heart-rate samples in [fromTs, toTs] (epoch SECONDS), ascending, used
  /// to colour a route and average HR per split. Only worn seconds (hr > 0).
  ///
  /// Admitted rows only ([derivableSourceSql]), for the same reason
  /// [sessionHrStats] states below: an unverified adapter writes its own
  /// seconds into this table with `source` set, and averaging the two together
  /// reports a session HR that is neither sensor's. Today nothing writes a
  /// non-null source, so this filter is a no-op — it is here so the six call
  /// sites are already correct on the day one does.
  static Future<List<Map<String, dynamic>>> hrSamplesInRange(
    int fromTs,
    int toTs,
  ) async {
    final db = await instance;
    if (sessionSensorSources.isEmpty && sessionWearableSource == null) {
      return db.query(
        'decoded_onehz',
        columns: ['rec_ts', 'hr'],
        where: 'rec_ts >= ? AND rec_ts <= ? AND hr > 0 AND '
            '${derivableSourceSql()}',
        whereArgs: [fromTs, toTs],
        orderBy: 'rec_ts ASC',
      );
    }
    final rows = await db.query(
      'decoded_onehz',
      columns: ['rec_ts', 'hr', 'source', 'device_id'],
      where: 'rec_ts >= ? AND rec_ts <= ?',
      whereArgs: [fromTs, toTs],
      orderBy: 'rec_ts ASC',
    );
    return [
      for (final r in sessionWindowRows(rows))
        if (((r['hr'] as num?) ?? 0) > 0)
        {'rec_ts': r['rec_ts'], 'hr': r['hr'], 'source': r['source']},
    ];
  }

  @visibleForTesting
  static bool debugDisableSessionWindowsWorker = false;
  @visibleForTesting
  static void Function(String)? debugOnSessionWindowsConstruction;

  // Test forwarding seam for the production combined read.
  @visibleForTesting
  static Future<SessionHrReads> sessionHrReadsForTest(int from, int to,
          {int maxHrCeiling = 0, int minHrFloor = 0}) =>
      sessionHrReads(from, to,
          maxHrCeiling: maxHrCeiling, minHrFloor: minHrFloor);

  /// Both HR reads for the workout list. With a sensor enabled, fetch each
  /// window once and construct its stats and samples together in a worker.
  static Future<SessionHrReads> sessionHrReads(int from, int to,
      {int maxHrCeiling = 0, int minHrFloor = 0}) async {
    // The band-only SQL joins, unless a sensor or the active wearable may
    // own a window ([sessionWindowRows]).
    if (sessionSensorSources.isEmpty && sessionWearableSource == null) {
      return (stats: await _sessionHrStatsSql(from, to, maxHrCeiling, minHrFloor),
          samples: await _sessionHrSamplesSql(from, to),
          caps: const <String, List<int>>{});
    }
    return _sessionWindows(from, to, maxHrCeiling, minHrFloor);
  }

  /// Every session in [fromTs, toTs] (epoch SECONDS) with the worn rows of
  /// its window a session read keeps ([sessionWindowRows]), ascending. Only
  /// with a workout sensor flagged on; a session with none is absent, as from
  /// the band-only joins.
  static Future<SessionHrReads> _sessionWindows(
    int fromTs,
    int toTs,
    int maxHrCeiling,
    int minHrFloor,
  ) async {
    final db = await instance;
    final rows = await db.rawQuery(
      'SELECT s.id AS id, d.source AS source, d.device_id AS device_id, '
      'd.rec_ts AS rec_ts, d.hr AS hr, '
      'COALESCE(s.end_ts, s.start_ts) AS end_ts '
      'FROM sessions s '
      'JOIN decoded_onehz d ON d.rec_ts >= s.start_ts '
      '  AND d.rec_ts < COALESCE(s.end_ts, s.start_ts + 1) '
      'WHERE s.start_ts >= ? AND s.start_ts <= ? '
      'ORDER BY s.id, d.rec_ts ASC',
      [fromTs, toTs],
    );
    final sensors = {...sessionSensorSources};
    final wearable = sessionWearableSource;
    final wearableId = sessionWearableDeviceId;
    (SessionHrReads, String) construct() => _prepareSessionWindows(
        rows, sensors, wearable, maxHrCeiling, minHrFloor,
        wearableId: wearableId);
    final result = debugDisableSessionWindowsWorker
        ? construct()
        : await runCancellableIsolate(construct, const Duration(seconds: 30),
            label: 'session windows');
    debugOnSessionWindowsConstruction?.call(result.$2);
    return result.$1;
  }

  static (SessionHrReads, String) _prepareSessionWindows(
      List<Map<String, Object?>> rows, Set<String> sensors, String? wearable,
      int maxHrCeiling, int minHrFloor, {String? wearableId}) {
    final by = <String, List<Map<String, Object?>>>{};
    for (final r in rows) {
      final id = r['id'] as String?;
      if (id != null) (by[id] ??= []).add(r);
    }
    final stats = <String, Map<String, num>>{};
    final samples = <String, List<int>>{};
    final caps = <String, List<int>>{};
    for (final MapEntry(key: id, value: rs) in by.entries) {
      final kept = [
        for (final r in _sessionWindowRowsFor(rs,
            sensors: sensors, wearable: wearable, wearableId: wearableId))
          if (((r['hr'] as num?) ?? 0) > 0) r,
      ];
      final hr = [for (final r in kept) (r['hr'] as num).toInt()];
      if (hr.isEmpty) continue;
      samples[id] = hr;
      final c = [for (final r in kept) kHrCadenceSec[r['source']] ?? 1];
      if (c.any((v) => v > 1)) caps[id] = c;
      // The seconds each row stands for: its cadence, clipped at the next
      // kept row (a strap taking over mid-minute) and the session's end.
      final spans = c.any((v) => v > 1)
          ? sampleSpansSec([for (final r in kept) (r['rec_ts'] as num).toInt()],
              capsSec: c, endSec: (rs.first['end_ts'] as num?)?.toInt())
          : null;
      final covered = spans == null
          ? hr.length
          : spans.fold<int>(0, (a, b) => a + b);
      final low = [
        for (final h in hr)
          if (minHrFloor <= 0 || h >= minHrFloor) h,
      ];
      final high = [
        for (final h in hr)
          if (maxHrCeiling <= 0 || h <= maxHrCeiling) h,
      ];
      stats[id] = <String, num>{
        'n': hr.length,
        // Weighted by each row's cadence when the window mixes a minute-HR
        // wearable with a 1 Hz strap; all 1 s reads exactly as before.
        'avg_hr': spans != null
            ? [for (var i = 0; i < hr.length; i++) hr[i] * spans[i]]
                    .fold<int>(0, (a, b) => a + b) /
                covered
            : hr.fold<int>(0, (a, b) => a + b) / hr.length,
        // Seconds covered, for the read-side guard against a banked trace.
        'covered': covered,
        'min_hr': low.isEmpty ? 0 : low.reduce((a, b) => a < b ? a : b),
        'max_hr': high.isEmpty ? 0 : high.reduce((a, b) => a > b ? a : b),
      };
    }
    return ((stats: stats, samples: samples, caps: caps),
        Isolate.current.debugName ?? 'unnamed');
  }

  /// Per-session HR aggregates over the 1 Hz substrate for every session in
  /// [fromTs, toTs] (epoch SECONDS): {session_id: {n, avg_hr, min_hr, max_hr}}.
  /// One indexed range join — powers the workout list's avg-bpm / no-data
  /// heuristic without a query per row. Sessions whose window has been pruned
  /// (14-day raw retention) simply don't appear.
  /// [maxHrCeiling] / [minHrFloor] physiologically bound the SQL MAX/MIN(d.hr):
  /// a coarse guard so a gross artefact can't define a session that has no
  /// on-read smoothed extreme (imported/legacy rows). Spike-suppressed
  /// max/min come from [sessionHrSamplesBySession] + the shared smoother; these
  /// aggregates are a last fallback only. 0/unset disables each bound.
  static Future<Map<String, Map<String, num>>> sessionHrStats(
    int fromTs,
    int toTs, {
    int maxHrCeiling = 0,
    int minHrFloor = 0,
  }) async {
    if (sessionSensorSources.isNotEmpty || sessionWearableSource != null) {
      return (await sessionHrReads(fromTs, toTs,
          maxHrCeiling: maxHrCeiling, minHrFloor: minHrFloor)).stats;
    }
    return _sessionHrStatsSql(fromTs, toTs, maxHrCeiling, minHrFloor);
  }

  static Future<Map<String, Map<String, num>>> _sessionHrStatsSql(
      int fromTs, int toTs, int maxHrCeiling, int minHrFloor) async {
    final db = await instance;
    final ceilClause = maxHrCeiling > 0 ? 'AND d.hr <= $maxHrCeiling ' : '';
    final floorClause = minHrFloor > 0 ? 'AND d.hr >= $minHrFloor ' : '';
    final rows = await db.rawQuery(
      'SELECT s.id AS id, COUNT(d.rec_ts) AS n, AVG(d.hr) AS avg_hr, '
      '       MIN(CASE WHEN 1=1 $floorClause THEN d.hr END) AS min_hr, '
      '       MAX(CASE WHEN 1=1 $ceilClause THEN d.hr END) AS max_hr '
      'FROM sessions s '
      'JOIN decoded_onehz d ON d.rec_ts >= s.start_ts '
      '  AND d.rec_ts < COALESCE(s.end_ts, s.start_ts + 1) AND d.hr > 0 '
      // Admitted rows only. An unverified adapter writes its own seconds into
      // this table with `source` set; averaging the two together would report a
      // session HR that is neither sensor's.
      '  AND ${derivableSourceSql('d.source')} '
      'WHERE s.start_ts >= ? AND s.start_ts <= ? '
      'GROUP BY s.id',
      [fromTs, toTs],
    );
    return {
      for (final r in rows)
        if (r['id'] != null)
          r['id'] as String: {
            'n': (r['n'] as num?) ?? 0,
            'avg_hr': (r['avg_hr'] as num?) ?? 0,
            'min_hr': (r['min_hr'] as num?) ?? 0,
            'max_hr': (r['max_hr'] as num?) ?? 0,
          },
    };
  }

  /// Worn 1 Hz HR samples for every session in [fromTs, toTs] (epoch SECONDS),
  /// grouped {session_id: [hr, …]} in ascending time — one indexed range join.
  /// Feeds the workout list's spike-suppressed max (the shared smoother runs in
  /// the repo, not here). Sessions whose window has been pruned (14-day raw
  /// retention) simply don't appear, and the caller falls back to the stored
  /// column.
  static Future<Map<String, List<int>>> sessionHrSamplesBySession(
    int fromTs,
    int toTs,
  ) async {
    if (sessionSensorSources.isNotEmpty || sessionWearableSource != null) {
      return (await sessionHrReads(fromTs, toTs)).samples;
    }
    return _sessionHrSamplesSql(fromTs, toTs);
  }

  static Future<Map<String, List<int>>> _sessionHrSamplesSql(
      int fromTs, int toTs) async {
    final db = await instance;
    final rows = await db.rawQuery(
      'SELECT s.id AS id, d.hr AS hr '
      'FROM sessions s '
      'JOIN decoded_onehz d ON d.rec_ts >= s.start_ts '
      '  AND d.rec_ts < COALESCE(s.end_ts, s.start_ts + 1) AND d.hr > 0 '
      // Admitted rows only. An unverified adapter writes its own seconds into
      // this table with `source` set; averaging the two together would report a
      // session HR that is neither sensor's.
      '  AND ${derivableSourceSql('d.source')} '
      'WHERE s.start_ts >= ? AND s.start_ts <= ? '
      'ORDER BY s.id, d.rec_ts ASC',
      [fromTs, toTs],
    );
    final out = <String, List<int>>{};
    for (final r in rows) {
      final id = r['id'] as String?;
      if (id == null) continue;
      (out[id] ??= <int>[]).add((r['hr'] as num).toInt());
    }
    return out;
  }

  /// Backfill a session's heart-rate-recovery (bpm), computed retrospectively
  /// from the 1 Hz substrate around the session's end during derivation.
  static Future<void> setSessionHrr(String id, double hrrBpm) async {
    final db = await instance;
    await db.update(
      'sessions',
      {'hrr_bpm': hrrBpm},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Estimates banked before the running-pace guard include walks and hikes
  /// (one real 139-minute hike banked 14 ml/kg/min). They cannot be told apart
  /// afterwards, since the speed is not stored, so they are cleared once. A
  /// session whose heart-rate rows are still held is re-derived on the next
  /// rescore; an older one simply loses the figure.
  static const _kVo2maxPaceGuardCursor = 'vo2max_pace_guard_v1';
  static Future<void> clearPreGuardVo2maxEstimates() async {
    final db = await instance;
    // One transaction: two first loads that overlap cannot both pass the
    // cursor check, so a later caller never wipes an estimate banked after the
    // clear.
    await db.transaction((tx) async {
      if (await getCursor(_kVo2maxPaceGuardCursor, txn: tx) != null) return;
      await tx.update('sessions', {'vo2max_estimate': null},
          where: 'vo2max_estimate IS NOT NULL');
      await setCursor(_kVo2maxPaceGuardCursor, '1', txn: tx);
    });
  }

  /// Backfill a session's submax VO2max estimate, computed once from a
  /// completed route km split (see `_submaxVo2maxFromSplits`). Never called
  /// with null — a session that didn't qualify simply never writes here and
  /// stays NULL, the honest "no estimate" state.
  ///
  /// [ifWindow] (start, end) makes the write conditional on the session still
  /// having that window: an estimate worked out for a window a retime has since
  /// replaced must not be written back over the retime's clear.
  static Future<void> setSessionVo2max(String id, double vo2max,
      {(int, int)? ifWindow}) async {
    final db = await instance;
    await db.update(
      'sessions',
      {'vo2max_estimate': vo2max},
      where: ifWindow == null
          ? 'id = ?'
          : 'id = ? AND start_ts = ? AND end_ts = ?',
      whereArgs: [id, if (ifWindow != null) ...[ifWindow.$1, ifWindow.$2]],
    );
  }

  static Future<void> setSessionType(String id, String type) async {
    final db = await instance;
    await db.update(
      'sessions',
      {'type': type},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Mark a session private (or not). Its own narrow UPDATE for the same reason
  /// [setSessionType] is one: `putSession` is INSERT-OR-REPLACE over the whole
  /// row, so a re-score would revert a flag it never read.
  static Future<void> setSessionPrivate(String id, bool private) async {
    final db = await instance;
    await db.update(
      'sessions',
      {'private': private ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Set (or clear, with null) a session's self-reported RPE. Its own narrow
  /// UPDATE for the same reason [setSessionType] is one, and because the user's
  /// own word must survive every re-score.
  ///
  /// The caller must pass what the user actually chose. There is no default and
  /// no pre-selection: an unrated session stays NULL forever, which is the
  /// honest reading of "they skipped it".
  static Future<void> setSessionRpe(String id, double? rpe) async {
    final db = await instance;
    await db.update('sessions', {'rpe': rpe}, where: 'id = ?', whereArgs: [id]);
  }

  /// Set a session's carried weight. Its own UPDATE for the reason
  /// [setSessionRpe] has one: `putSession` replaces the whole row. [bodyKg] is
  /// written only when given, so correcting the pack weight on an old session
  /// keeps the body weight that was banked with it.
  static Future<void> setSessionLoad(String id, double? loadKg,
      {double? bodyKg}) async {
    final db = await instance;
    await db.update('sessions', {'load_kg': loadKg, 'body_kg': ?bodyKg},
        where: 'id = ?', whereArgs: [id]);
  }

  /// Set the distance the user typed for a session, in metres, or clear it
  /// with null. A narrow UPDATE like [setSessionLoad], for the same reason.
  static Future<void> setSessionEnteredDistance(String id, double? meters) async {
    final db = await instance;
    await db.update('sessions', {'entered_distance_m': meters},
        where: 'id = ?', whereArgs: [id]);
  }

  // NOTE: the in-app notifications feed (putNotification/notifications/
  // markNotificationsRead/unreadCount, + the `notifications` table) was
  // removed — OS-level notifications (NotificationCenter.emit's
  // NotificationService.presentEvent path) are the only surface now. The
  // `notifications` table itself is left in the schema (unused, harmless)
  // rather than risk a DROP TABLE migration for no real benefit.

  // ── decoded retention ───────────────────────────────────────────────────────

  /// Delete decoded substrate / structured band signals / events whose RECORD
  /// TIME (epoch seconds) is strictly before [cutoffSec].
  ///
  /// [cursorName], when given, is raised to [cutoffSec] in the same
  /// transaction, never lowered — and, with archiving on, to each bucket's
  /// upper bound inside that bucket's own transaction, so it never trails a
  /// delete that has already committed. It is raised to [cutoffSec] even when
  /// a bucket's archive failed and its rows were kept live for the next pass:
  /// overstating what is gone is the safe direction — `rescanDayIds` and
  /// `windowTruncatedByPrune` then keep that day's stored result rather than
  /// re-derive it from a partly-live window.
  ///
  /// ARCHIVE, THEN DELETE. With [archive] enabled (read from the database when
  /// null), every `decoded_onehz` / `decoded_rr` row with `rec_ts > 0` goes
  /// through [SubstrateArchive.archiveAndDeleteBefore] first: one transaction
  /// per (device_id, utc_day) bucket, deleted only once its compressed copy
  /// has been written and read back. A bucket that fails stays live for the
  /// next pass, whatever its age. Rows with
  /// `rec_ts <= 0` cannot be placed on any day and are deleted unarchived.
  /// [log] receives the per-bucket failures (this file has no logger).
  /// [shouldYield] stops the archive step for this pass (see
  /// [SubstrateArchive.archiveAndDeleteBefore]); the rows it did not reach
  /// stay live and are archived next pass.
  ///
  /// Never runs during an offload — the only caller is inside the derive
  /// pass, which the scheduler holds while one is active — so the
  /// commit-before-ACK ordering of the drain is untouched.
  static Future<int> pruneDecodedBeforeRecTs(
    int cutoffSec, {
    String? cursorName,
    SubstrateArchivePolicy? archive,
    void Function(String message)? log,
    bool Function()? shouldYield,
    int? maxArchiveBuckets,
  }) async {
    final db = await instance;
    final policy = archive ?? await substrateArchivePolicy();
    // `deleted` used to just stay 0 forever - none of the txn.delete() calls'
    // return values (rows actually deleted) were ever added to it, so the
    // caller's `if (deleted > 0) log(...)` never fired even on a real prune.
    int deleted = 0;
    if (policy.enabled) {
      deleted += await SubstrateArchive.archiveAndDeleteBefore(
        db,
        cutoffSec,
        log: log,
        shouldYield: shouldYield,
        maxBuckets: maxArchiveBuckets,
        onDeleted: cursorName == null
            ? null
            : (txn, beforeSec) => _raiseCursorVia(txn, cursorName, beforeSec),
      );
    }
    // With archiving on, only the undatable rows are left for this delete;
    // a bucket the archive kept live must stay live.
    final decodedWhere = policy.enabled ? 'rec_ts <= 0' : 'rec_ts < ?';
    final decodedArgs = policy.enabled ? const <Object?>[] : [cutoffSec];
    await db.transaction((txn) async {
      if (cursorName != null) {
        await _raiseCursorVia(txn, cursorName, cutoffSec);
      }
      // A beat lives on its parent's second (decoded_rr's key extends the
      // parent's `(device_id, ts_ms)`, and both carry the same `rec_ts`), so a
      // plain rec_ts range delete covers every beat in the window — no counter
      // subquery, no orphan sweep.
      deleted += await txn.delete(
        'decoded_rr',
        where: decodedWhere,
        whereArgs: decodedArgs,
      );
      deleted += await txn.delete(
        'decoded_onehz',
        where: decodedWhere,
        whereArgs: decodedArgs,
      );
      deleted += await txn.delete(
        'samples',
        where: 'ts < ?',
        whereArgs: [cutoffSec],
      );
      deleted += await txn.delete(
        'events',
        where: 'ts < ?',
        whereArgs: [cutoffSec],
      );
      // band_events keeps its WEAR AND CHARGE TRANSITIONS forever; everything
      // else in it goes at the cutoff. `detectNaps` rejects bouts that overlap
      // an off-wrist or on-charger span, and those spans are built by
      // `_toggleSpans` out of exactly these four ids — so with them pruned at
      // `rawRetentionDays`, any re-derive of an older day ran the nap detector
      // with BOTH rejection lists empty and a charging session on the desk
      // could score as a nap. Nap history rewrote itself, quietly, just for
      // being looked at.
      //
      // Same shape as the band_battery exemption below (a retention cap
      // structurally destroys a lifetime series), and the same size argument:
      // on the three real exports these four ids are 87, 22 and 12 rows across
      // 8 to 11 days — a few thousand a year. Event 33 alone is ~1900 A DAY,
      // which is why the exemption is four ids and not the whole table.
      //
      // The double-taps (event 14) that mark a triathlon's or a HYROX race's
      // boundaries are also kept while a race is still armed or active: the
      // reconcilers rebuild the boundaries from them, and a race left
      // unreconciled past the cutoff would otherwise lose the only record of
      // where its segments change.
      deleted += await txn.delete(
        'band_events',
        where: 'ts < ? AND event_id NOT IN (?, ?, ?, ?) '
            'AND NOT (event_id = ? AND ts >= COALESCE('
            '(SELECT MIN(c) FROM ('
            'SELECT MIN(created_at) / 1000 - ? AS c FROM triathlon_session '
            "WHERE status IN ('armed', 'active') "
            'UNION ALL '
            'SELECT MIN(created_at) / 1000 - ? FROM hyrox_session '
            "WHERE status IN ('armed', 'active'))), 9223372036854775807))",
        whereArgs: [
          cutoffSec,
          proto.EventId.chargingOn,
          proto.EventId.chargingOff,
          proto.EventId.wristOn,
          proto.EventId.wristOff,
          kTriathlonDoubleTapEventId,
          kTriathlonClockDriftSec,
          kTriathlonClockDriftSec,
        ],
      );
      // THE UNDECODABLE ARCHIVE IS THINNED, NOT KEPT WHOLE. See
      // [thinRawArchiveBefore] — this is the only caller, so the archive is
      // capped by the same retention pass that caps the substrate.
      deleted += await _thinRawArchiveVia(txn, cutoffSec * 1000);
      // band_battery is NOT pruned here. It was, at the substrate cutoff,
      // which structurally capped the battery-health series at
      // `rawRetentionDays` — while batteryHealth() reports `charge_cycles`
      // (rising 0→1 charging edges) and `full_charge_mv` (rolling max mV while
      // charging), both of which only mean anything across the life of the
      // pack. A year-old band would have reported 1 cycle. Six narrow columns a
      // few minutes apart is not a storage problem; the 1 Hz substrate is.
      // ponytail: unbounded, so give it its own multi-year cutoff if a real
      // install's table ever shows up big.
    });
    return deleted;
  }

  /// How long pruned substrate is archived. Lives in `compute_freshness`, not
  /// SharedPreferences, so the foreground engine and every headless one read
  /// the same value. [SubstrateArchivePolicy.defaults] when unset.
  static Future<SubstrateArchivePolicy> substrateArchivePolicy() async =>
      SubstrateArchive.readPolicy(await instance);

  /// Switching archiving off purges the archive at once, in the same
  /// transaction as the setting — a partly-kept archive would leave holes
  /// nothing could explain later.
  static Future<void> setSubstrateArchivePolicy(
    SubstrateArchivePolicy policy,
  ) async => SubstrateArchive.writePolicy(await instance, policy);

  /// Drop archive buckets older than [policy] keeps, in whole UTC days behind
  /// the data edge [dataNowSec]. Returns buckets deleted.
  static Future<int> evictSubstrateArchive(
    SubstrateArchivePolicy policy,
    int dataNowSec,
  ) async => SubstrateArchive.evict(await instance, policy, dataNowSec);

  /// The data edge the archive window is measured from: the newest band
  /// reading, or, on a restored database with an archive but no decoded rows
  /// yet, the archive's own newest reading — without it a shorter window
  /// would be saved and nothing ever deleted. Null only with neither.
  static Future<int?> substrateArchiveEdge() async {
    final band = await lastDecodedRecTs();
    if (band != null) return band;
    final newest = (await substrateArchiveStats())['newest_to_ts'];
    // Newest bucket dated ahead of now: no usable edge, so evict nothing.
    return newest is num && newest <= maxDataEdgeSec() ? newest.toInt() : null;
  }

  /// `{buckets, bytes, raw_bytes, oldest_from_ts, newest_to_ts}` of the
  /// substrate archive.
  static Future<Map<String, Object?>> substrateArchiveStats() async =>
      SubstrateArchive.stats(await instance);

  /// Raise cursor [name] to [sec] on [txn]; never lowers it.
  static Future<void> _raiseCursorVia(
    Transaction txn,
    String name,
    int sec,
  ) async {
    final previous = await _cursorIntVia(txn, name);
    if (previous == null || sec > previous) {
      await setCursor(name, '$sec', txn: txn);
    }
  }

  /// Bytes SQLite is holding in the free page list — deleted, reusable, and
  /// invisible to the user, who sees only the file size.
  static Future<int> freelistBytes() async {
    final db = await instance;
    final free =
        Sqflite.firstIntValue(await db.rawQuery('PRAGMA freelist_count')) ?? 0;
    final pageSize =
        Sqflite.firstIntValue(await db.rawQuery('PRAGMA page_size')) ?? 4096;
    return free * pageSize;
  }

  /// Return free pages to the FILESYSTEM when there are enough of them to be
  /// worth a full rewrite. Returns the bytes reclaimed, or 0 if it declined.
  ///
  /// A delete only moves pages to the freelist; the file never shrinks below
  /// its all-time high-water mark. That is normally fine — the freelist is
  /// reused by the next day's ingest, so steady state is bounded — but two
  /// things put a permanent step in the mark: an install that let the substrate
  /// backlog build before the retention prune ran on every derive, and the v39
  /// migrations, each of which builds a full shadow copy of `decoded_onehz`
  /// before dropping the original. A 170 MB file stays 170 MB forever.
  ///
  /// WHY A FULL `VACUUM` AND NOT `auto_vacuum`:
  ///   * `auto_vacuum` cannot be turned on for an existing database without a
  ///     full `VACUUM` anyway, so it does not avoid this cost — it adds to it.
  ///   * `auto_vacuum=FULL` moves pages on EVERY commit, on a store taking
  ///     ~86 400 inserts a day. `INCREMENTAL` is cheaper but still adds
  ///     pointer-map pages to every write.
  ///   * Both would tax the hottest write path in the app, forever, to fix
  ///     something that happens once.
  ///
  /// A full `VACUUM` rewrites the whole file under an exclusive lock and needs
  /// roughly twice the file size free on disk, so it must NEVER run on the
  /// sync/ACK path, during a live session, or in the background. That gating is
  /// the caller's job — see `AppState._maybeReclaimDiskSpace`, which runs it
  /// only on a foreground heavy derive with nothing else in flight.
  /// Returns -1 when another storage job is in flight; the caller retries
  /// later rather than holding the derive latch while it waits for storage.
  static Future<int> vacuumIfBloated({int minFreeBytes = 64 << 20}) =>
      tryStorageOperation(-1, () => _vacuumIfBloated(minFreeBytes));

  static Future<int> _vacuumIfBloated(int minFreeBytes) async {
    final free = await freelistBytes();
    if (free < minFreeBytes) return 0;
    final db = await instance;
    await _resetRedriveResume();
    await db.execute('VACUUM');
    // VACUUM rewrites the file and renumbers every btree root page. CoachDb
    // caches the root pages of its allow-listed views to decide what a coach
    // query is allowed to touch, and nothing else calls CoachDb.close() — so
    // after this ran, every valid coach query started failing its own guard
    // ("Query reaches storage outside the coach views") for the rest of the
    // process. The invariant belongs to whoever moves the pages.
    await CoachDb.close();
    // The VACUUM wrote the whole database through the -wal. Copy it back and
    // truncate it now, rather than at the next write; the size limit set on
    // open covers it if a reader holds this checkpoint back.
    try {
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {
      /* non-fatal: the bytes are reclaimed, the -wal shrinks on a later write */
    }
    return free;
  }

  /// Drop recomputable per-day intermediates left behind by superseded
  /// algorithm versions.
  ///
  /// `sleep_session_candidates` and `wake_day_features` are keyed
  /// (day_id, algo_version), so every kAlgoVersion bump writes a whole new
  /// generation beside the old one and nothing ever removed the old one — the
  /// tables grow without bound across releases. Neither is durable ledger:
  /// both are derived from `decoded_*` and rewritten whenever a day is
  /// re-derived.
  ///
  /// [keepVersions] generations are retained per day_id, newest first.
  /// Keeping more than one matters: a user on a GitHub release can roll back
  /// to the previous build, and pruning down to only the current version
  /// would leave that build with nothing to read for a day it never
  /// re-derives (raw retention is `rawRetentionDays`; a day older than that
  /// only gets a fresh-version row if something forces a re-derive).
  ///
  /// Scoped PER day_id, not table-wide. A table-wide "keep the 2 highest
  /// versions present ANYWHERE" cutoff deletes a day's only cached
  /// generation the moment any two OTHER days reach newer versions — not
  /// when this day does — because a day whose raw substrate has already
  /// aged out never re-enters the derive pipeline to write a newer row of
  /// its own. That silently orphaned still-needed rows for days that can
  /// never be re-derived.
  static Future<int> pruneSupersededIntermediates({
    int keepVersions = 2,
  }) async {
    if (keepVersions < 1) return 0;
    final db = await instance;
    var deleted = 0;
    for (final table in const [
      'sleep_session_candidates',
      'wake_day_features',
    ]) {
      final rows = await db.rawQuery(
        'SELECT DISTINCT day_id, algo_version FROM $table',
      );
      final versionsByDay = <String, List<int>>{};
      for (final r in rows) {
        final day = r['day_id'] as String;
        final v = r['algo_version'] as int;
        (versionsByDay[day] ??= <int>[]).add(v);
      }
      // One transaction per table instead of one round-trip per day_id —
      // right after a kAlgoVersion bump forces a bulk re-derive (or a user
      // runs "Re-analyze data"), many days can cross the keepVersions
      // threshold in the same pass, and un-batched deletes on iOS run under
      // the same CPU-watchdog constraint the rest of derivation is careful
      // about.
      await db.transaction((txn) async {
        for (final entry in versionsByDay.entries) {
          final versions = entry.value..sort((a, b) => b.compareTo(a));
          if (versions.length <= keepVersions) continue;
          final cutoff = versions[keepVersions - 1];
          deleted += await txn.delete(
            table,
            where: 'day_id = ? AND algo_version < ?',
            whereArgs: [entry.key, cutoff],
          );
        }
      });
    }
    return deleted;
  }

  /// The DATA EDGE — the timestamp (epoch seconds) of the last canonical 1 Hz
  /// record we've durably stored, ignoring rows dated past [maxDataEdgeSec].
  static Future<int?> lastDecodedRecTs() async {
    final db = await instance;
    return Sqflite.firstIntValue(
      await db.rawQuery(
        // [kPrimaryBandSourceSql], NOT [derivableSourceSql]: the data edge is
        // the BAND's edge. A peripheral sensor's second is not evidence the
        // strap synced, and letting it move this would tell the sync engine it
        // made progress it did not make.
        //
        // ponytail: the derive engine reads this as "now, in data time" (its
        // finalization anchor, and `dataNowSec <= 0` short-circuits the whole
        // pass), which is a DIFFERENT question — an install with a verified
        // strap and no band would derive nothing. The upgrade is a sibling
        // `lastAdmittedRecTs()` on [derivableSourceSql] for the derive callers,
        // added when a second admitted source actually exists; splitting it now
        // would be two names for one query.
        'SELECT MAX(rec_ts) FROM decoded_onehz '
        'WHERE rec_ts > 0 AND rec_ts <= ? AND $kPrimaryBandSourceSql',
        [maxDataEdgeSec()],
      ),
    );
  }
}

/// One batch of curve re-encodes: for each input bundle, the compacted
/// replacement, or null when the row must be left exactly as it is.
///
/// TOP-LEVEL and pure so it can be handed to `Isolate.run` — it touches nothing
/// but `SeriesCodec`, which has no I/O, no plugins and no Flutter. The null
/// cases are all "leave it legacy": already encoded, not provably lossless
/// (see `verifyLossless` — this OVERWRITES durable user data, and a day past
/// `rawRetentionDays` has no substrate left to re-derive from), or an encode
/// that did not actually shrink the row.
List<String?> _reencodeBatch(List<String> payloads) {
  final out = <String?>[];
  for (final pj in payloads) {
    if (pj.isEmpty ||
        !SeriesCodec.needsReencode(pj) ||
        !SeriesCodec.verifyLossless(pj)) {
      out.add(null);
      continue;
    }
    final encoded = SeriesCodec.encodePayloadJson(pj);
    out.add(encoded.length < pj.length ? encoded : null);
  }
  return out;
}

/// What an import did with one row it was offered: wrote it, found the same
/// entry already on the phone, or found a DIFFERENT entry where it would go.
/// Imports never overwrite the phone's copy, so the last is left alone too,
/// but it is not "already here" and the report says so.
enum ImportRowFate { added, alreadyHere, differs }
