// whoop_import.dart — import a WHOOP data export (BETA).
//
// WHOOP's official "My Data" export is a set of DERIVED CSVs — there is no raw
// 1 Hz — so (unlike the NOOP raw import) this maps to derived-snapshot days, the
// same shape as the cloud import. We recognise the file by its header columns:
//   • physiological_cycles.csv / sleeps.csv → per-day recovery / sleep / strain
//   • workouts.csv → sessions
//
// Robust to column add/reorder: every field is read BY HEADER NAME (with a few
// known aliases), never by fixed position. Lenient timestamp parsing. Days are
// labelled by the WAKE-onset local date (a night's recovery attributes to the day
// you wake into — our day model). Marked BETA; values are WHOOP's own numbers.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;

import '../compute/derivation_engine.dart' show kAlgoVersion, DerivationEngine;
import '../compute/profile.dart';
import '../compute/substrate.dart' show localDateLabel;
import '../data/db.dart';
import '../data/series_codec.dart';
import '../data/storage_operation.dart';
import '../health/health_export.dart';
import '../sync/reset_gate.dart';
import 'import_container.dart';
import 'journal_csv_import.dart' show parseCsv;

class WhoopImportResult {
  final int days;
  final int workouts;

  /// Days present in the export that were NOT written because the device
  /// already holds a REAL (1 Hz-derived) day for that date. Vendor snapshots
  /// never replace measured data — see [WhoopImporter._buildAndWriteDay].
  final int skippedExistingDays;

  /// The picked files (full paths, as handed to the importer) it read nothing
  /// from: empty, or no column it knows. A picked archive counts only when none
  /// of its CSVs was read. The rest of the batch can still have been recognised.
  final List<String> unrecognisedFiles;

  /// Picked files that could not be opened at all (a database, binary junk,
  /// an archive that would not unpack), each with why. The rest of the batch
  /// was still read: one bad pick used to fail every file alongside it.
  final Map<String, Object> failedFiles;

  /// The cross-day rollup after the rows landed threw. The rows are in, and
  /// no file is to blame for it, so it is not a file's error.
  final Object? finalizeError;

  WhoopImportResult(this.days, this.workouts,
      [this.skippedExistingDays = 0,
      this.unrecognisedFiles = const [],
      this.failedFiles = const {},
      this.finalizeError]);
}

/// Thrown when a vendor import wrote some rows before failing.
class WhoopPartialImportException implements Exception {
  final Object cause;
  final WhoopImportResult partial;
  const WhoopPartialImportException(this.cause, this.partial);

  @override
  String toString() => '$cause';
}

/// One CSV row, addressed BY HEADER NAME. Also exposes WHICH header matched, so
/// unit-bearing columns ("… (cal)" vs "… (kJ)") can be interpreted from their
/// declared unit instead of guessed from the magnitude of the number.
class _Row {
  final Map<String, int> col;
  final List<String> f;
  const _Row(this.col, this.f);

  String get(List<String> names) => _pick(names).$2;

  /// The header name that matched (lower-cased), or '' if none did.
  String header(List<String> names) => _pick(names).$1;

  // First listed column with a non-blank cell; a blank cell falls through to
  // the next alias. All blank -> the first column that exists, empty value.
  (String, String) _pick(List<String> names) {
    String? first;
    for (final n in names) {
      final i = col[n];
      if (i == null || i >= f.length) continue;
      final v = f[i].trim();
      if (v.isNotEmpty) return (n, v);
      first ??= n;
    }
    return (first ?? '', '');
  }
}

const String _kDeletedWorkoutsPref = 'whoop_import_deleted_workouts';

class WhoopImporter {
  /// Every imported workout's session id starts with this, followed by its
  /// start epoch — the same CSV row always lands on the same id. A row first
  /// imported before the export's zone column was honoured keeps the id of
  /// the instant it was read at then, after its window is corrected.
  static const String workoutIdPrefix = 'whoop_';

  /// Imported workout ids the user has DELETED here. The export still has
  /// them, so without this list the next import would bring each one back.
  static Future<Set<String>> deletedWorkoutIds() async {
    final prefs = await SharedPreferences.getInstance();
    return {...(prefs.getStringList(_kDeletedWorkoutsPref) ?? const [])};
  }

  // Serialized: each write replaces the whole list, so two overlapping calls
  // would each drop the other's id.
  static Future<void> _deletedWrites = Future.value();

  /// [startTs] is the row's start as stored. A row an earlier re-import moved
  /// onto its right instant kept its old id, and once the phone's zone matches
  /// the export's the import computes the id from that instant instead, so
  /// both go on the list.
  static Future<void> rememberDeletedWorkout(String id, {int? startTs}) =>
      _deletedWrites = _deletedWrites.catchError((_) {}).then((_) async {
        final prefs = await SharedPreferences.getInstance();
        final set = await deletedWorkoutIds();
        final add = {
          id,
          if (startTs != null) '$workoutIdPrefix$startTs',
        }.difference(set);
        if (add.isEmpty) return;
        await prefs.setStringList(_kDeletedWorkoutsPref, [...set, ...add]);
      });

  /// Column aliases for the energy field. The unit is read from whichever of
  /// these actually matched — never inferred from the value (see [_kcal]).
  static const List<String> _energyCols = [
    'energy burned (cal)',
    'energy burned (kcal)',
    'energy burned (kilocalories)',
    'energy burned (kj)',
    'energy burned (kilojoules)',
    'energy burned (kilojoule)',
    'energy burned',
  ];

  // French export headers for fields this importer already reads. Keep the
  // unit on the canonical energy header for _kcal.
  static const _frenchHeaders = {
    'heure de début du cycle': 'cycle start time',
    'heure de fin du cycle': 'cycle end time',
    'fuseau horaire du cycle': 'cycle timezone',
    'score de récupération %': 'recovery score %',
    'fréquence cardiaque au repos (bpm)': 'resting heart rate (bpm)',
    'variabilité de la fréquence cardiaque (ms)': 'heart rate variability (ms)',
    "niveau d'oxygène %": 'blood oxygen %',
    'effort du jour': 'day strain',
    'dépense énergétique (cal.)': 'energy burned (cal)',
    'fc max. (bpm)': 'max hr (bpm)',
    'premiers signes de sommeil': 'sleep onset',
    'premiers signes de réveil': 'wake onset',
    'fréquence respiratoire (tr/min)': 'respiratory rate (rpm)',
    'durée du sommeil (min)': 'asleep duration (min)',
    'temps passé au lit (min)': 'in bed duration (min)',
    'durée du sommeil léger (min)': 'light sleep duration (min)',
    'durée du sommeil profond (min)': 'deep (sws) duration (min)',
    'durée du sommeil paradoxal (min)': 'rem duration (min)',
    "temps d'éveil (min)": 'awake duration (min)',
    'efficacité du sommeil %': 'sleep efficiency %',
    'sieste': 'nap',
    "heure de début de l'entraînement": 'workout start time',
    "heure de fin de l'entraînement": 'workout end time',
    "nom de l'activité": 'activity name',
    'effort activité': 'activity strain',
  };

  /// Import one or more WHOOP export CSVs. Derived snapshots only. Pass [engine]
  /// + [profile] to run the cross-day rollup / baseline refresh once at the end.
  static Future<WhoopImportResult> importFiles(
    List<String> paths, {
    DerivationEngine? engine,
    Profile? profile,
    void Function(int done)? onProgress,
    int? resetGeneration,
  }) {
    // [resetGeneration] is [ResetGate.generation] as read before the FIRST
    // file of the caller's selection, so a reset that finished while an
    // earlier file was read stops this batch too.
    final gen = resetGeneration ?? ResetGate.generation;
    final acceptedBeforeReset = !ResetGate.active;
    return withStorageOperation(() {
      if (!acceptedBeforeReset || ResetGate.changedSince(gen)) {
        throw StateError('The import was cancelled because app data was reset.');
      }
      return _importFiles(
        paths,
        engine: engine,
        profile: profile,
        onProgress: onProgress,
        resetGeneration: gen,
      );
    });
  }

  static Future<WhoopImportResult> _importFiles(
    List<String> paths, {
    DerivationEngine? engine,
    Profile? profile,
    void Function(int done)? onProgress,
    required int resetGeneration,
  }) async {
    var days = 0, workouts = 0, skipped = 0;
    // Day labels that still have raw 1 Hz substrate on device. An imported
    // snapshot for one of these must NEVER be finalized — finalizing locks the
    // day out of DerivationEngine forever, so the real signal could never
    // replace WHOOP's numbers.
    // A failed lookup must abort the import: an empty set would finalize every
    // day, including ones with raw still on device.
    final rawDays = (await LocalDb.decodedRecTsMaxByDay()).keys.toSet();
    // WHOOP's own "My Data" export arrives as a ZIP of CSVs, and users pick the
    // ZIP — its bytes hit `utf8.decoder` and threw "Unexpected extension byte
    // (at offset 10)" (issue #199). Unwrap it first; anything we can't parse
    // throws an actionable [ImportFormatException] instead.
    // A pick that cannot be opened is named with its reason and the rest
    // still read. Only when NONE opened is it the batch's error.
    final failed = <String, Object>{};
    final resolved =
        await resolveImportCsvPaths(paths, flavor: 'WHOOP', failures: failed);
    if (paths.isNotEmpty && failed.length == paths.length) {
      await resolved.dispose();
      // One pick: its own error is the answer. Several: each keeps its own.
      if (paths.length == 1) throw failed[paths.first]!;
      return WhoopImportResult(0, 0, 0, const [], failed);
    }
    try {
      WhoopImportResult r;
      try {
        r = await _importResolvedCsvs(
          resolved.paths,
          rawDays: rawDays,
          onProgress: onProgress,
          resetGeneration: resetGeneration,
          days: days,
          workouts: workouts,
          skipped: skipped,
        );
      } on ImportFormatException {
        // Nothing readable was recognised. With other picks already failed,
        // each is named on its own line rather than all under this message.
        if (failed.isEmpty) rethrow;
        r = WhoopImportResult(0, 0, 0, resolved.paths);
      }
      // Its own error: the rows above are in, and a rollup that throws is not
      // a reason to call every file unreadable.
      Object? finalizeError;
      if (engine != null && profile != null) {
        try {
          _stopIfReset(resetGeneration);
          await engine.finalizeImport(profile);
        } catch (e) {
          finalizeError = e;
        }
      }
      // A file that failed while being processed is named against the pick it
      // came from, beside the picks that could not be opened at all.
      for (final e in r.failedFiles.entries) {
        failed.putIfAbsent(resolved.origin[e.key] ?? e.key, () => e.value);
      }
      // Back to what the user picked: a file is unread only when nothing was
      // read from any CSV it resolved to (an archive can be partly supported).
      final bad = r.unrecognisedFiles.toSet();
      final partsOf = <String, List<String>>{};
      for (final rp in resolved.paths) {
        (partsOf[resolved.origin[rp] ?? rp] ??= []).add(rp);
      }
      return WhoopImportResult(r.days, r.workouts, r.skippedExistingDays, [
        for (final e in partsOf.entries)
          if (e.value.every(bad.contains)) e.key
      ], failed, finalizeError);
    } finally {
      // Anything unpacked from an archive is ours to clean up, success or not.
      await resolved.dispose();
    }
  }

  static Future<WhoopImportResult> _importResolvedCsvs(
    List<String> csvPaths, {
    required Set<String> rawDays,
    void Function(int done)? onProgress,
    required int resetGeneration,
    required int days,
    required int workouts,
    required int skipped,
  }) async {
    var recognisedFiles = 0;
    final unrecognised = <String>[];
    final headersSeen = <String>[];
    // A WHOOP export splits one day across multiple _Kind.day files
    // (physiological_cycles.csv → recovery/RHR/RMSSD/strain, sleeps.csv →
    // sleep fields) — accumulate per date across ALL files first, so a later
    // file's row (whose columns don't include the earlier file's fields)
    // can't null out what the earlier file already contributed. Writing per
    // row instead of per date used to whole-row-replace day_result / REPLACE
    // every metric_series key including nulls, silently erasing the first
    // file's data. Merge is "new non-null value wins, else keep prior" so the
    // outcome doesn't depend on file order.
    final pendingDays = <String, Map<String, dynamic>>{};
    Set<String> deletedWorkouts;
    try {
      deletedWorkouts = await deletedWorkoutIds();
    } catch (_) {
      deletedWorkouts = const {};
    }
    // A file that cannot be processed (a cell that will not convert, say) is
    // named and the rest still run; what it already contributed stays. A reset
    // or a storage failure is the batch's, not the file's, and still stops it.
    final fileErrors = <String, Object>{};
    try {
      for (final path in csvPaths) {
      _stopIfReset(resetGeneration);
      try {
      final rows = await _readCsv(path);
      if (rows.isEmpty) {
        unrecognised.add(path);
        continue;
      }
      final header = rows.first;
      final col = <String, int>{
        for (var i = 0; i < header.length; i++) header[i].trim().toLowerCase(): i
      };
      for (final entry in col.entries.toList()) {
        // French typography: a no-break space before '%' and a curly
        // apostrophe would otherwise drop the column without a word.
        final canonical = _frenchHeaders[entry.key
            .replaceAll(RegExp('[  ]'), ' ')
            .replaceAll('’', "'")];
        if (canonical != null) col.putIfAbsent(canonical, () => entry.value);
      }
      final kind = _classify(col);
      if (kind == _Kind.unknown) {
        headersSeen.add(header.take(6).join(', '));
        unrecognised.add(path);
        continue;
      }
      // Count the file as recognised on its HEADER, before the empty check
      // below: an export whose files carry the right columns but no rows (a
      // week with no workouts, say) is a valid export we simply have nothing
      // to import from. Skipping it first made it indistinguishable from a
      // file we don't understand, and the caller then told the user to
      // re-download in English.
      recognisedFiles++;
      if (rows.length < 2) continue;
      var badDates = 0;
      for (var r = 1; r < rows.length; r++) {
        final f = rows[r];
        if (f.isEmpty) continue;
        final row = _Row(col, f);

        if (kind == _Kind.workout) {
          if (_unreadableDate(row, const [_workoutStartCols])) {
            badDates++;
          } else if (await _writeWorkout(row, deletedWorkouts)) {
            workouts++;
          }
        } else if (kind == _Kind.day) {
          final extracted = _extractDayFields(row);
          if (extracted == null) {
            if (!_isNap(row) &&
                _unreadableDate(row, const [_wakeCols, _cycleStartCols])) {
              badDates++;
            }
            continue;
          }
          final (date, fields) = extracted;
          final merged = pendingDays.putIfAbsent(date, () => {});
          for (final e in fields.entries) {
            merged.update(e.key, (old) => e.value ?? old, ifAbsent: () => e.value);
          }
        }
      }
      if (badDates > 0) {
        fileErrors[path] = ImportFormatException(
            '$badDates row${badDates == 1 ? '' : 's'} skipped: the date could '
            'not be read. A spreadsheet can rewrite dates when it saves a '
            'file, so import the original export.',
            ImportFault.badDates, badDates);
      }
      } catch (e) {
        if (e is StateError || e is DatabaseException) rethrow;
        fileErrors[path] = e;
      }
    }
    for (final entry in pendingDays.entries) {
      _stopIfReset(resetGeneration);
      switch (await _buildAndWriteDay(entry.key, entry.value, rawDays)) {
        case _DayWrite.written:
          days++;
          onProgress?.call(days);
        case _DayWrite.keptExisting:
          skipped++;
        case _DayWrite.unusable:
          break;
      }
    }
    // Unknown files (including WHOOP's journal) are skipped. Report a format
    // error only when no file contains supported WHOOP columns.
    if (recognisedFiles == 0) {
      throw ImportFormatException(
        csvPaths.isEmpty
            ? 'No CSV files were found to import.'
            : 'None of those files look like a WHOOP export. We match the '
                  'English and French column names for recovery, sleep and '
                  'workouts (e.g. "Recovery score %", "Activity name", '
                  '"Sleep onset"). If your export uses another language, '
                  're-download it with WHOOP set to English.'
                  '${headersSeen.isEmpty ? '' : ' Columns found: ${headersSeen.first}.'}',
        csvPaths.isEmpty ? ImportFault.notAnExport : ImportFault.notWhoop,
        headersSeen.isEmpty ? null : headersSeen.first,
      );
    }

      return WhoopImportResult(
          days, workouts, skipped, unrecognised, fileErrors);
    } catch (e) {
      if (days > 0 || workouts > 0 || skipped > 0) {
        throw WhoopPartialImportException(
          e,
          WhoopImportResult(days, workouts, skipped, unrecognised, fileErrors),
        );
      }
      rethrow;
    }
  }

  static void _stopIfReset(int gen) {
    if (ResetGate.changedSince(gen)) {
      throw StateError('The import was cancelled because app data was reset.');
    }
  }

  // ── per-row writers ──────────────────────────────────────────────────────────

  // a blank/0/garbage cell is no reading, not a 0% night.
  static num? _pct(num? v, num lo) => v != null && v >= lo && v <= 100 ? v : null;

  static const _workoutStartCols = ['workout start time', 'start time'];
  static const _wakeCols = ['wake onset'];
  static const _cycleStartCols = ['cycle start time', 'sleep onset'];

  /// Whether a row names a time in one of [anchors] but none of them parses.
  /// A row with every anchor blank has no date to read, which is not this.
  static bool _unreadableDate(_Row row, List<List<String>> anchors) {
    final cells = [for (final a in anchors) row.get(a)];
    return cells.any((c) => c.isNotEmpty) &&
        cells.every((c) => parseExportTs(c) == null);
  }

  // sleeps.csv lists naps as their own rows, filed under the same date as
  // the night that ended that morning. A nap is not the day's sleep.
  static bool _isNap(_Row row) => const {'true', 'vrai', 'oui', 'yes'}
      .contains(row.get(const ['nap']).toLowerCase());

  /// Pure extraction: (date, raw field map) from one CSV row, or null when
  /// the row has no parseable anchor timestamp. No DB access — callers
  /// accumulate these across every file in the import before writing, so a
  /// later file's row (missing the earlier file's columns) can't null out
  /// what the earlier file already contributed for the same date.
  static (String, Map<String, dynamic>)? _extractDayFields(_Row row) {
    String get(List<String> names) => row.get(names);
    if (_isNap(row)) return null;
    final zone = get(_zoneCols);
    final wakeTs = parseExportTs(get(_wakeCols), zone: zone);
    // No wake onset (a cycle with no scored sleep): the cycle starts at the
    // PREVIOUS evening's sleep onset, so its start date is the day before the
    // one it describes and would overwrite that day. Anchor on the middle of
    // the cycle instead (start + 12 h when the export has no end yet).
    final cycleStart =
        parseExportTs(get(_cycleStartCols), zone: zone);
    final cycleEnd = parseExportTs(get(['cycle end time']), zone: zone);
    final cycleMid = cycleStart == null
        ? null
        : cycleEnd != null && cycleEnd > cycleStart
            ? (cycleStart + cycleEnd) ~/ 2
            : cycleStart + 12 * 3600;
    final anchor = wakeTs ?? cycleMid;
    if (anchor == null) return null;
    // File the day under the date the user lived it in the export's own zone,
    // not under whatever zone the phone is in at import time: a night slept in
    // Paris and imported in Los Angeles still belongs to the Paris morning.
    final off = zoneOffset(zone);
    final date = off == null ? localDateLabel(anchor) : _wallDateLabel(anchor, off);

    num? n(List<String> names) => double.tryParse(get(names));
    return (date, {
      'recovery': n(['recovery score %', 'recovery score']),
      'rhr': n(['resting heart rate (bpm)', 'resting heart rate']),
      'rmssd': n(['heart rate variability (ms)', 'heart rate variability (rmssd) (ms)']),
      'strain': n(['day strain', 'strain']),
      // The cycle's 'Energy burned' is WHOOP's whole-day expenditure, resting
      // metabolism included. That is `calories_total` (TDEE) here, not
      // `calories` (active energy over the wake span): filed as active, Health
      // export wrote the full ~2,500 kcal as ACTIVE_ENERGY_BURNED every day.
      // WHOOP's export has no active/basal split, so active stays absent.
      'caloriesTotal': _kcal(get(_energyCols), row.header(_energyCols)),
      'resp': n(['respiratory rate (rpm)', 'respiratory rate']),
      'spo2': _pct(n(['blood oxygen %', 'blood oxygen']), 70),
      'asleepMin': n(['asleep duration (min)', 'asleep duration (minutes)']),
      'inBedMin': n(['in bed duration (min)', 'in bed duration (minutes)']),
      'lightMin': n(['light sleep duration (min)', 'light sleep duration (minutes)']),
      'deepMin': n(['deep (sws) duration (min)', 'deep sleep duration (min)', 'deep (sws) duration (minutes)']),
      'remMin': n(['rem duration (min)', 'rem duration (minutes)']),
      'awakeMin': n(['awake duration (min)', 'awake duration (minutes)']),
      // Efficiency only. 'Sleep performance %' is hours slept against sleep
      // need, a different number; _pick takes the first column that exists,
      // so listing it here stored performance as efficiency.
      'effPct': n(['sleep efficiency %']),
      'sleepOnset': parseExportTs(get(['sleep onset']), zone: zone),
      'sleepWake': parseExportTs(get(['wake onset']), zone: zone),
    });
  }

  static const _sleepKeys = [
    'asleepMin', 'inBedMin', 'lightMin', 'deepMin', 'remMin', 'awakeMin',
    'effPct',
  ];

  /// [f] with its nulls filled from a prior WHOOP import's day_result row.
  /// Sleep fields carry over only as a group, and only when [f] has no sleep
  /// of its own, so two files' stage numbers never mix into one night.
  @visibleForTesting
  static Map<String, dynamic> mergeWithPriorWhoopImport(
      Map<String, dynamic> f, Map<String, dynamic>? existing) {
    final p = SeriesCodec.decodePayloadJson(existing?['payload_json']);
    if (p == null || p['source'] != 'whoop_export') return f;
    Map m(Object? v) => v is Map ? v : const {};
    final s = m(p['scalars']);
    final acct = m(m(m(p['sleep'])['accounting'])['value']);
    final win = m(m(m(p['sleep'])['window'])['value']);
    num? div(Object? v, int by) => v is num ? v / by : null;
    int? sec(Object? ms) => ms is num ? ms.toInt() ~/ 1000 : null;
    final onset = sec(win['onset_ms']), wake = sec(win['offset_ms']);
    // a row with only a matching onset/wake (cycles csv) still gets the group
    final sameWindow = (f['sleepOnset'] == null || f['sleepOnset'] == onset) &&
        (f['sleepWake'] == null || f['sleepWake'] == wake);
    final prior = <String, Object?>{
      'recovery': s['readiness'],
      'rhr': s['rhr'],
      'rmssd': s['rmssd'],
      'strain': s['strain'],
      'caloriesTotal': s['calories_total'],
      'resp': s['resp_rate'],
      'spo2': s['spo2'],
      if (sameWindow && !_sleepKeys.any((k) => f[k] != null)) ...{
        'asleepMin': s['tst_min'],
        'inBedMin': div(acct['in_bed_sec'], 60),
        'lightMin': s['light_min'],
        'deepMin': s['deep_min'],
        'remMin': s['rem_min'],
        'awakeMin': div(acct['wake_sec'], 60),
        'effPct': s['efficiency'],
        'sleepOnset': onset,
        'sleepWake': wake,
      },
    };
    return {
      ...f,
      for (final e in prior.entries)
        if (f[e.key] == null && e.value is num) e.key: e.value,
    };
  }

  static Future<_DayWrite> _buildAndWriteDay(
    String date,
    Map<String, dynamic> fields,
    Set<String> rawDays,
  ) async {
    // NEVER clobber a real derived day: a returning user with months of band
    // data importing their WHOOP export used to have every overlapping day's
    // payload and scalars replaced by the vendor's numbers — and
    // `finalized: true` then locked the day so DerivationEngine could never
    // rebuild it from raw. The guard now lives in LocalDb so the other three
    // import paths share it rather than each forgetting it.
    final existing = await LocalDb.dayResult(date);
    if (LocalDb.isMeasuredDayRow(existing)) return _DayWrite.keptExisting;
    // Importing sleeps.csv on its own after physiological_cycles.csv (or the
    // reverse) brings none of the other file's columns, and the write below
    // REPLACEs the day, so the earlier import's numbers went null. Fill the
    // gaps from that earlier import; a new non-null value still wins.
    final f = mergeWithPriorWhoopImport(fields, existing);

    final recovery = f['recovery'] as num?;
    final rhr = f['rhr'] as num?;
    final rmssd = f['rmssd'] as num?;
    final strain = f['strain'] as num?;
    final caloriesTotal = f['caloriesTotal'] as num?;
    final resp = f['resp'] as num?;
    final spo2 = f['spo2'] as num?;
    final asleepMin = f['asleepMin'] as num?;
    final inBedMin = f['inBedMin'] as num?;
    final lightMin = f['lightMin'] as num?;
    final deepMin = f['deepMin'] as num?;
    final remMin = f['remMin'] as num?;
    final awakeMin = f['awakeMin'] as num?;
    // No efficiency column: asleep over in bed is the definition.
    final effPct = f['effPct'] as num? ??
        (asleepMin != null && inBedMin != null && inBedMin > 0
            ? asleepMin / inBedMin * 100
            : null);
    final sleepOnset = f['sleepOnset'] as int?;
    final sleepWake = f['sleepWake'] as int?;

    final hasSleep = asleepMin != null && asleepMin > 0;
    Map<String, dynamic>? acct, win;
    if (hasSleep) {
      final tstSec = (asleepMin * 60).round();
      final spt = (inBedMin ?? asleepMin) * 60;
      acct = {
        'tst_sec': tstSec,
        'in_bed_sec': spt.round(),
        'efficiency_pct': effPct,
        'light_sec': lightMin == null ? null : (lightMin * 60).round(),
        'deep_sec': deepMin == null ? null : (deepMin * 60).round(),
        'rem_sec': remMin == null ? null : (remMin * 60).round(),
        'nrem_sec': (lightMin != null && deepMin != null)
            ? ((lightMin + deepMin) * 60).round()
            : null,
        'wake_sec': awakeMin == null ? null : (awakeMin * 60).round(),
        'deep_low_confidence': true,
        'imported': true,
      };
      win = {
        'onset_ms': sleepOnset == null ? null : sleepOnset * 1000,
        'offset_ms': sleepWake == null ? null : sleepWake * 1000,
        'spt_sec': spt.round(),
      };
    }

    Map<String, dynamic> env(Object? v, {String tier = 'HIGH'}) => {
          'value': v ?? '—',
          'confidence': v == null ? 0 : 0.7,
          'tier': tier,
          'inputs_used': const ['whoop_export'],
        };

    final bundle = <String, dynamic>{
      'date': date,
      'imported': true,
      'source': 'whoop_export',
      'day_confidence': 0.7,
      'flags': const ['IMPORTED_WHOOP_BETA'],
      'clinical': {
        if (rmssd != null) 'hrv_time': env({'rmssd': rmssd}),
        if (rhr != null) 'resting_hr': env({'low30Mean': rhr}),
        if (strain != null) 'strain': env(strain, tier: 'ESTIMATE'),
      },
      if (acct != null)
        'sleep': {
          'window': {'value': win, 'confidence': 0.7, 'tier': 'HIGH', 'inputs_used': const ['whoop_export']},
          'accounting': {'value': acct, 'confidence': 0.7, 'tier': 'ESTIMATE', 'inputs_used': const ['whoop_export']},
        },
      'scalars': {
        'rhr': rhr,
        'rmssd': rmssd,
        'readiness': recovery,
        'strain': strain,
        'resp_rate': resp,
        'calories_total': caloriesTotal,
        'spo2': spo2,
        // no skin_temp_z: WHOOP exports absolute °C and every reader of that
        // key treats it as SDs off your own baseline (33 °C showed as +33 SD).
        'tst_min': asleepMin,
        'rem_min': remMin,
        'deep_min': deepMin,
        'light_min': lightMin,
        'efficiency': effPct,
      },
    };

    double? d(num? v) => v?.toDouble();
    await LocalDb.putDayResult(
      dayId: date,
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode(bundle),
      windowJson: jsonEncode(win ?? const {}),
      // Finalizing locks a day out of DerivationEngine permanently. Only safe
      // when there is no raw substrate left to re-derive from; a day that still
      // has 1 Hz raw stays open so the real signal supersedes WHOOP's numbers.
      finalized: !rawDays.contains(date),
      // export-provenance — WHOSE maths these scalars are. Every number in this
      // bundle is WHOOP's own derived score read out of their CSV, not one this
      // app computed from 1 Hz records, and unlabelled in an export the two are
      // byte-identical. Same tag the payload already carries, so the side table
      // and the bundle cannot drift apart.
      source: 'whoop_export',
      rhr: d(rhr),
      rmssd: d(rmssd),
      readiness: d(recovery),
      series: {
        'rhr': d(rhr),
        'rmssd': d(rmssd),
        'readiness': d(recovery),
        'strain': d(strain),
        'resp_rate': d(resp),
        'calories_total': d(caloriesTotal),
        // Earlier imports filed this total under `calories` (active energy);
        // the series row is only replaced for keys written, so clear it.
        'calories': null,
        'spo2': d(spo2),
        'tst_min': d(asleepMin),
        'rem_min': d(remMin),
        'deep_min': d(deepMin),
        'light_min': d(lightMin),
        'efficiency': d(effPct),
      },
    );
    return _DayWrite.written;
  }

  static Future<bool> _writeWorkout(_Row row, Set<String> deleted) async {
    String get(List<String> names) => row.get(names);
    final zone = get(_zoneCols);
    final start = parseExportTs(get(_workoutStartCols), zone: zone);
    final end = parseExportTs(get(['workout end time', 'end time']), zone: zone);
    if (start == null) return false;
    num? n(List<String> names) => double.tryParse(get(names));
    final id = '$workoutIdPrefix$start';
    // A re-import (a newer export picking up recent days) carries every old
    // workout again. putSession is INSERT-OR-REPLACE over the whole row, so
    // rewriting one already here would revert the user's type correction,
    // wipe their RPE and clear its private flag — and the export below would
    // then write a workout they had made private into the health store. What
    // the export says about a past workout does not change; keep the row.
    // A deleted one stays deleted.
    if (deleted.contains(id) || await LocalDb.session(id) != null) {
      return false;
    }
    // Imports before the export's own zone was honoured read these times in
    // the phone's zone, so a workout recorded elsewhere is already here under
    // that wrong instant's id. Inserting at the corrected id would show it
    // twice (and write it to Health twice); move the old row onto the right
    // instant instead, under its old id so its edits, tombstone and child rows
    // stay attached. Only when its window is still exactly what that import
    // wrote — a row the user retimed, or one healed by an earlier re-import,
    // is left alone.
    final legacyStart = parseExportTs(get(_workoutStartCols));
    if (legacyStart != null && legacyStart != start) {
      final legacyId = '$workoutIdPrefix$legacyStart';
      if (deleted.contains(legacyId)) return false;
      final legacy = await LocalDb.session(legacyId);
      if (legacy != null) {
        final legacyEnd = parseExportTs(get(['workout end time', 'end time']));
        final oldStart = (legacy['start_ts'] as num?)?.toInt();
        final oldEnd = (legacy['end_ts'] as num?)?.toInt();
        if (oldStart == legacyStart &&
            oldEnd == legacyEnd &&
            legacy['source'] == 'whoop' &&
            await LocalDb.setSessionWindow(legacyId, start, end) > 0) {
          unawaited(() async {
            if (oldEnd != null) {
              await HealthExporter.deleteWorkoutWindow(legacyStart, oldEnd);
            }
            await HealthExporter.exportWorkoutId(legacyId);
          }());
        }
        return false;
      }
    }
    // A row moved onto this instant by an earlier re-import keeps its old id,
    // so the id check above misses it once the phone's zone matches the
    // export's.
    if (await LocalDb.hasSessionStartingAt('whoop', start)) return false;
    await LocalDb.putSession({
      'id': id,
      'start_ts': start,
      'end_ts': end,
      'type': activityTypeKey(get(['activity name', 'activity'])),
      'status': 'done',
      'source': 'whoop',
      'calories': _kcal(get(_energyCols), row.header(_energyCols))?.toDouble(),
      'strain': n(['activity strain', 'strain'])?.toDouble(),
      'max_hr': n(['max hr (bpm)', 'max heart rate (bpm)'])?.toInt(),
      'duration_min': (end != null) ? ((end - start) / 60).round() : null,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
    // exportAll only scans dates already present in day_result, so an
    // imported workout on a date this import brought no day_result row for
    // would otherwise never reach Health export — trigger it directly off
    // the completed session row instead (edge#277).
    unawaited(HealthExporter.exportWorkoutId(id));
    return true;
  }

  // ── parsing helpers ──────────────────────────────────────────────────────────

  static _Kind _classify(Map<String, int> col) {
    bool has(String k) => col.containsKey(k);
    if (has('activity name') || has('workout start time')) return _Kind.workout;
    if (has('recovery score %') ||
        has('asleep duration (min)') ||
        has('day strain') ||
        has('sleep onset')) {
      return _Kind.day;
    }
    return _Kind.unknown;
  }

  /// The export writes wall-clock times with no offset ("2024-03-09 23:10:00")
  /// and puts the offset they were recorded in in a separate column.
  static const List<String> _zoneCols = ['cycle timezone', 'timezone'];

  /// "UTC+01:00" / "UTC-0800" / "GMT+5:30" / "+01:00" / "UTC" / "UTCZ" → its offset
  /// from UTC; null for anything else (blank, an IANA name we can't resolve
  /// without a tz database), which falls back to the phone's own zone.
  @visibleForTesting
  static Duration? zoneOffset(String tz) {
    final t = tz.trim().toUpperCase();
    if (t == 'UTC' || t == 'GMT' || t == 'Z' || t == 'UTCZ') {
      return Duration.zero;
    }
    final m = RegExp(r'^(?:UTC|GMT)?\s*([+-])(\d{1,2})(?::?(\d{2}))?$').firstMatch(t);
    if (m == null) return null;
    final h = int.parse(m.group(2)!);
    final min = int.parse(m.group(3) ?? '0');
    if (h > 14 || min > 59) return null;
    final d = Duration(hours: h, minutes: min);
    return m.group(1) == '-' ? -d : d;
  }

  static String _wallDateLabel(int epochSec, Duration off) {
    final w = DateTime.fromMillisecondsSinceEpoch(epochSec * 1000, isUtc: true)
        .add(off);
    String two(int x) => x.toString().padLeft(2, '0');
    return '${w.year.toString().padLeft(4, '0')}-${two(w.month)}-${two(w.day)}';
  }

  /// Lenient timestamp → unix seconds. Handles ISO ("2024-01-15T06:30:12Z" /
  /// "+00:00"), the export's "2024-01-15 06:30:12", and "+0000" offsets.
  ///
  /// An offset-less time is read in [zone] (the row's "Cycle timezone") when
  /// that parses. Reading it in the phone's current zone instead put every
  /// night or workout recorded elsewhere at the wrong instant — a Paris night
  /// imported in Los Angeles landed in Apple Health nine hours late.
  @visibleForTesting
  static int? parseExportTs(String s, {String zone = ''}) {
    if (s.isEmpty) return null;
    var t = s.trim();
    // Normalise "+0000" → "+00:00" so DateTime.parse accepts it.
    final m = RegExp(r'([+-]\d{2})(\d{2})$').firstMatch(t);
    if (m != null) t = '${t.substring(0, m.start)}${m.group(1)}:${m.group(2)}';
    final off = zoneOffset(zone);
    final hasOwnOffset = RegExp(r'(Z|[+-]\d{2}:\d{2})$').hasMatch(t);
    if (off != null && !hasOwnOffset) {
      final asUtc = DateTime.tryParse('${t}Z');
      if (asUtc != null) return asUtc.subtract(off).millisecondsSinceEpoch ~/ 1000;
    }
    final dt = DateTime.tryParse(t);
    if (dt != null) return dt.millisecondsSinceEpoch ~/ 1000;
    // Fallback: pull a yyyy-mm-dd and treat as midnight in the row's zone
    // (local midnight when it has none).
    final d = RegExp(r'(\d{4})-(\d{2})-(\d{2})').firstMatch(t);
    if (d != null) {
      final y = int.parse(d.group(1)!);
      final mo = int.parse(d.group(2)!);
      final da = int.parse(d.group(3)!);
      final mid = off != null
          ? DateTime.utc(y, mo, da).subtract(off)
          : DateTime(y, mo, da);
      return mid.millisecondsSinceEpoch ~/ 1000;
    }
    return null;
  }

  /// "Energy burned" is exported in kcal by some WHOOP locales and in
  /// kilojoules by others. The unit comes from the COLUMN HEADER that matched,
  /// never from the magnitude of the value: the old `v > 4000 ? v / 4.184 : v`
  /// heuristic silently rewrote a real 4,500 kcal day (an ultra, a long ride)
  /// as 1,076 kcal, and that number then flowed into `metric_series` and into
  /// Apple Health / Health Connect as active energy.
  ///
  /// If the header carries no unit at all, the value is genuinely ambiguous and
  /// we drop it rather than guess — a missing calorie figure is honest, a
  /// wrong one is not.
  static num? _kcal(String s, String header) {
    final v = double.tryParse(s);
    if (v == null) return null;
    final h = header.toLowerCase();
    if (h.contains('kj') || h.contains('kilojoule')) return v / 4.184;
    if (h.contains('cal')) return v; // cal / kcal / kilocalories
    return null;
  }

  /// WHOOP activity names spelt as this app's stored `sessions.type` keys
  /// (`Activity.typeKey`: lower case, spaces as underscores). Storing WHOOP's
  /// raw name kept the space in 'mountain biking' and WHOOP's own words for
  /// things the catalogue names differently, so the health export fell
  /// through to OTHER for every weightlifting session (#184 again, through
  /// the importer) and the workout list found no catalogue entry for them.
  static const Map<String, String> _whoopActivityAliases = {
    'weightlifting': 'weight_training',
    'strength_trainer': 'weight_training',
    'functional_fitness': 'functional',
    'spin': 'indoor_bike',
    'hiking/rucking': 'hiking',
    'rock_climbing': 'climbing',
  };

  @visibleForTesting
  static String activityTypeKey(String s) {
    final t = s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '_');
    if (t.isEmpty) return 'other';
    return _whoopActivityAliases[t] ?? t;
  }

  /// Read a CSV via the repo's one RFC 4180 parser ([parseCsv],
  /// journal_csv_import). The line-based reader that lived here split records
  /// on newlines BEFORE quote-parsing, so a quoted WHOOP field containing an
  /// embedded newline (free-text activity names/notes) was torn into two
  /// malformed records — quote state cannot survive a LineSplitter. Lenient
  /// decode preserved: a WHOOP export saved under a non-UTF-8 locale should
  /// lose a character, not the whole import. Blank lines are dropped, as the
  /// old reader did.
  static Future<List<List<String>>> _readCsv(String path) async {
    final bytes = await File(path).readAsBytes();
    final text = const Utf8Decoder(allowMalformed: true).convert(bytes);
    return [
      for (final r in parseCsv(text))
        if (r.length != 1 || r.single.isNotEmpty) r,
    ];
  }
}

enum _Kind { day, workout, unknown }

/// Outcome of one day row: written, deliberately kept (a real derived day
/// already exists for that date), or unusable (no parseable anchor timestamp).
enum _DayWrite { written, keptExisting, unusable }
