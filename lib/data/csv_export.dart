// CSV export — your data in a shape a spreadsheet can open.
//
// The whole-database export already exists and is the complete, lossless
// thing; this is the one people actually asked for, because "open it in
// Excel" and "restore it onto another phone" are different jobs and a SQLite
// file only does the second.
//
// Everything here reads through the derived views the coach already reads, so
// an export can never contain something the app itself would not show you, and
// it can never reach raw sensor rows or GPS.
//
// Absence is written as an EMPTY FIELD, never as 0. A spreadsheet cannot tell
// the difference afterwards, and a column of zeroes where a metric was simply
// not computed is the same fabrication the rest of the app refuses to make —
// except now it is in a file the user will average.

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' show Database, deleteDatabase, openDatabase;

import '../ui2/activity/catalogue.dart' show exerciseByKey;
import 'backup_extras.dart' show writeBackupPrefs;
import 'day_label.dart' show dayLabelOf;
import 'db.dart';
import '../state/vitals_only.dart';
import 'json_fallback.dart' show journalTagsOf;
import 'series_codec.dart';

/// One exportable table: a filename stem, a header, and the query behind it.
class CsvExportSet {
  const CsvExportSet({
    required this.name,
    required this.title,
    required this.columns,
    required this.sql,
    this.addColumns,
    this.dayOf = _dateColumn,
    this.olderColumns = const [],
  });

  /// Filename stem, e.g. `daily` → `openstrap_daily_<stamp>.csv`.
  final String name;
  final String title;
  final List<String> columns;
  final String sql;

  /// Values for columns the SQL can't produce, e.g. a label held in Dart.
  final Map<String, Object?> Function(Map<String, Object?> row)? addColumns;

  /// The local `yyyy-MM-dd` day a row belongs to, for a date-range export.
  /// Null: the row has no day and is kept (never silently dropped).
  final String? Function(Map<String, Object?> row) dayOf;

  /// Headers earlier builds wrote for this set, so a file exported before a
  /// column was added is still recognised as ours.
  final List<List<String>> olderColumns;
}

String? _dateColumn(Map<String, Object?> r) => r['date'] as String?;
String? _takenOn(Map<String, Object?> r) => r['taken_on'] as String?;
String? _epochDay(Object? v, int perSecond) => v is num
    ? dayLabelOf(DateTime.fromMillisecondsSinceEpoch(v.toInt() * 1000 ~/ perSecond))
    : null;
String? _strengthDay(Map<String, Object?> r) => _epochDay(r['at_ts'], 1);
String? _breathingDay(Map<String, Object?> r) =>
    _epochDay(r['started_at'], 1000);

/// What can be exported. Ordered as the picker shows them.
const kCsvExportSets = <CsvExportSet>[
  CsvExportSet(
    name: 'daily',
    title: 'Daily metrics',
    columns: [
      'date',
      'readiness',
      'resting_hr',
      'hrv',
      'sdnn',
      'resp_rate',
      'stress',
      'strain',
      'active_calories',
      'total_calories',
      'sleep_min',
      'deep_min',
      'rem_min',
      'light_min',
      'nap_min',
      'sleep_efficiency',
      'steps',
      'worn_min',
      'source',
      'algo_version',
    ],
    // PROVENANCE, on every row. `v_daily` is a pure pivot over `metric_series`
    // with no source and no version, so an imported vendor snapshot day and a
    // 1 Hz-derived day came out of here BYTE-IDENTICAL — a file presenting
    // another vendor's derived score beside your band's measured one,
    // unlabelled. `algo_version` rides along for the same reason: someone
    // comparing two exports six months apart can see the numbers moved because
    // the maths changed, not because they did.
    //
    // LEFT JOIN, not a view change: `v_daily` is in the coach's allow-list and
    // widening it changes what the coach sees. A day with no stamp writes two
    // EMPTY cells — unknown provenance, never a claim.
    sql: '''
      SELECT d.date, d.readiness, d.resting_hr, d.hrv, d.sdnn, d.resp_rate,
             d.stress, d.strain, d.active_calories, d.total_calories,
             d.sleep_min, d.deep_min, d.rem_min, d.light_min, d.nap_min,
             d.sleep_efficiency, d.steps, d.worn_min,
             v.source, v.algo_version
      FROM v_daily d
      LEFT JOIN metric_series_version v ON v.date = d.date
      ORDER BY d.date ASC
    ''',
  ),
  CsvExportSet(
    name: 'workouts',
    title: 'Workouts',
    columns: [
      'date',
      'start_ts',
      'end_ts',
      'type',
      'status',
      'duration_min',
      'strain',
      'calories',
      'max_hr',
      'steps',
      'hrr_bpm',
      'source',
    ],
    sql: '''
      SELECT date, start_ts, end_ts, type, status, duration_min, strain,
             calories, max_hr, steps, hrr_bpm, source
      FROM v_sessions ORDER BY start_ts ASC
    ''',
  ),
  CsvExportSet(
    name: 'sleep',
    title: 'Sleep stages',
    columns: ['date', 'start_ts', 'end_ts', 'stage'],
    sql: 'SELECT date, start_ts, end_ts, stage FROM v_hypnogram '
        'ORDER BY date ASC, start_ts ASC',
  ),
  CsvExportSet(
    name: 'metrics',
    title: 'Metric history',
    columns: ['date', 'key', 'value'],
    sql: 'SELECT date, key, value FROM v_metric ORDER BY date ASC, key ASC',
  ),
  CsvExportSet(
    name: 'journal',
    title: 'Journal',
    columns: ['date', 'tags', 'note'],
    // Tags as a readable list, not the storage document: this used to hand the
    // cell `["stressed","alcohol"]`, brackets and quotes and all, in a file
    // whose whole job is being openable in a spreadsheet. Decoded in Dart, not
    // with json_each: some Android SQLite builds have no JSON1, and the query
    // threw there, so the journal never made it into the export at all. An
    // unparseable doc is passed through verbatim rather than costing the row.
    sql: 'SELECT date, tags_json, note FROM journal ORDER BY date ASC',
    addColumns: _journalTags,
  ),
  CsvExportSet(
    name: 'labs',
    title: 'Lab results',
    columns: ['taken_on', 'marker', 'value', 'unit', 'note'],
    dayOf: _takenOn,
    sql: 'SELECT taken_on, marker, value, unit, note FROM lab_result '
        'ORDER BY taken_on ASC, marker ASC',
  ),
  // ── everything below is data the user TYPED IN ──────────────────────────────
  //
  // The six sets above are all derived, so the export used to be able to hand
  // back everything the band measured and nothing the user had written down —
  // every meal, every dose, every habit, every set, every breathing session
  // and the cycle log came out only as a SQLite file, which is not a format
  // anybody can read. Hand-entered data is the data that is hardest to
  // reproduce and that no re-derive can ever rebuild.
  CsvExportSet(
    name: 'nutrition',
    title: 'Nutrition',
    columns: [
      'date',
      'at_ts',
      'meal',
      'label',
      'quantity',
      'unit',
      'kcal',
      'protein_g',
      'carbs_g',
      'fat_g',
      'fibre_g',
      'sugar_g',
      'sat_fat_g',
      'sodium_mg',
      'iron_mg',
      'calcium_mg',
      'source',
      'note',
      // The catalogue or barcode entry it was logged from, so a re-logged
      // food still finds its source after a round trip.
      'food_key',
      // 1 once a portion was confirmed. Without it an import has to guess,
      // and a confirmed photo entry with no calories reads as a guess.
      'confirmed',
    ],
    // Every field a FoodEntry carries that a person entered, so importing the
    // sheet back loses none of it.
    olderColumns: [
      [
        'date', 'at_ts', 'meal', 'label', 'quantity', 'unit', 'kcal',
        'protein_g', 'carbs_g', 'fat_g', 'fibre_g', 'sugar_g', 'sat_fat_g',
        'sodium_mg', 'source',
      ],
      [
        'date', 'at_ts', 'meal', 'label', 'quantity', 'unit', 'kcal',
        'protein_g', 'carbs_g', 'fat_g', 'fibre_g', 'sugar_g', 'sat_fat_g',
        'sodium_mg', 'iron_mg', 'calcium_mg', 'source', 'note',
      ],
    ],
    sql: '''
      SELECT date, at_ts, meal, label, quantity, unit, kcal, protein_g,
             carbs_g, fat_g, fibre_g, sugar_g, sat_fat_g, sodium_mg, iron_mg,
             calcium_mg, source, note, food_key, confirmed
      FROM food_entry ORDER BY date ASC, at_ts ASC
    ''',
  ),
  CsvExportSet(
    name: 'medication',
    title: 'Medication',
    // Joined to the definition so the file names the medication rather than
    // an opaque key — the export has to be readable without the app.
    columns: [
      'date',
      'medication',
      'kind',
      'slot_min',
      'taken_ts',
      'skipped',
      'dose_value',
      'dose_unit',
      'note',
    ],
    sql: '''
      SELECT d.date, COALESCE(m.label, d.med_key) AS medication,
             COALESCE(m.kind, '') AS kind, d.slot_min, d.taken_ts, d.skipped,
             CASE WHEN d.skipped = 0 AND d.taken_ts IS NOT NULL
                  THEN COALESCE(d.dose_value, m.dose_value) END AS dose_value,
             COALESCE(m.dose_unit, '') AS dose_unit, d.note
      FROM med_dose d LEFT JOIN med_def m ON m.key = d.med_key
      ORDER BY d.date ASC, d.slot_min ASC
    ''',
  ),
  CsvExportSet(
    name: 'habits',
    title: 'Habits',
    columns: ['date', 'field', 'label', 'value', 'unit', 'at_min'],
    // Built-in fields live in code, not journal_field_def, so the label and
    // unit are empty for those — the `field` key still identifies them.
    sql: '''
      SELECT j.date, j.field, COALESCE(f.label, '') AS label, j.value,
             COALESCE(f.unit, '') AS unit, j.at_min
      FROM journal_metric j LEFT JOIN journal_field_def f ON f.key = j.field
      ORDER BY j.date ASC, j.field ASC
    ''',
  ),
  CsvExportSet(
    name: 'strength',
    title: 'Strength sets',
    columns: [
      'at_ts',
      'session_id',
      'exercise',
      'exercise_name',
      'set_index',
      'reps',
      'load_kg',
      'rpe',
      'hold_sec',
      'rest_sec',
      'note',
    ],
    // Exercises live as a Dart constant (lib/ui2/activity/catalogue.dart), not
    // in `exercise_def` — nothing inserts into that table — so `exercise` is
    // the storage key and the name is filled in from the catalogue. wger lifts
    // are keyed `wger:<uuid>`, which nobody can read back without it.
    // A private session is out of v_sessions, so its sets stay out too.
    addColumns: _exerciseName,
    dayOf: _strengthDay,
    sql: '''
      SELECT s.at_ts, s.session_id, s.exercise_key AS exercise,
             s.set_index, s.reps, s.load_kg, s.rpe, s.hold_sec, s.rest_sec, s.note
      FROM strength_set s
      WHERE s.session_id NOT IN (SELECT id FROM sessions WHERE private = 1)
      ORDER BY s.at_ts ASC, s.session_id ASC, s.seq ASC
    ''',
  ),
  CsvExportSet(
    name: 'breathing',
    title: 'Breathing sessions',
    dayOf: _breathingDay,
    columns: [
      'started_at',
      'ended_at',
      'pattern',
      'seconds',
      'coherence',
      'pre_rmssd',
      'post_rmssd',
      // How sure the coherence reading is; without it a restored session
      // came back with its coherence and no confidence behind it.
      'confidence',
    ],
    olderColumns: [
      [
        'started_at', 'ended_at', 'pattern', 'seconds', 'coherence',
        'pre_rmssd', 'post_rmssd',
      ],
    ],
    sql:
        'SELECT started_at, ended_at, pattern, seconds, coherence, '
        'pre_rmssd, post_rmssd, confidence FROM breathing_session '
        'ORDER BY started_at ASC',
  ),
  CsvExportSet(
    name: 'cycle',
    title: 'Cycle log',
    // `note` is the marker's, `symptom_note` the symptom entry's: merged into
    // one cell, a date with both lost one of them on the way back in.
    columns: [
      'date', 'kind', 'note', 'symptoms', 'symptom_note', //
      'period_end', 'after_gap', 'bleeding',
    ],
    olderColumns: [
      ['date', 'kind', 'note', 'symptoms', 'symptom_note'],
      ['date', 'kind', 'note', 'symptoms'],
    ],
    // DRIVEN OFF BOTH TABLES. cycle_log's `date` PK is a period-START marker
    // and cycle_symptom is wholly independent, so a LEFT JOIN off cycle_log
    // dropped every symptom-only day from the file entirely — and deleting a
    // mistakenly-logged start took that date's symptoms out of the export with
    // it. Union of dates, then join each side on.
    sql: '''
      SELECT d.date,
             COALESCE(c.kind, '') AS kind,
             COALESCE(c.note, '') AS note,
             COALESCE(s.symptoms_json, '') AS symptoms,
             COALESCE(s.note, '') AS symptom_note,
             COALESCE(c.end_date, '') AS period_end,
             COALESCE(c.after_gap, '') AS after_gap,
             COALESCE(s.bleeding, '') AS bleeding
      FROM (SELECT date FROM cycle_log UNION SELECT date FROM cycle_symptom) d
      LEFT JOIN cycle_log c ON c.date = d.date
      LEFT JOIN cycle_symptom s ON s.date = d.date
      ORDER BY d.date ASC
    ''',
    addColumns: _cycleSymptoms,
  ),
];

Map<String, Object?> _exerciseName(Map<String, Object?> row) => {
  'exercise_name': exerciseByKey(row['exercise'] as String)?.label,
};

// Same decoder as the no-JSON1 path, so both exports write the same cell.
Map<String, Object?> _journalTags(Map<String, Object?> row) =>
    {'tags': journalTagsOf(row['tags_json'])};

// symptoms_json is a stored JSON list; write it as `a; b` like journal tags.
Map<String, Object?> _cycleSymptoms(Map<String, Object?> row) =>
    {'symptoms': journalTagsOf(row['symptoms'])};

/// What CSV deliberately does NOT carry, and why. Shown to the user on the
/// export screen, because "your data" with a silent gap in it is the same
/// dishonesty as a fabricated number.
///
/// All of it IS in the whole-database export — a `.db` is lossless by
/// construction, which is exactly what makes it the wrong format for reading
/// and the right one for keeping.
const kCsvExportExclusions = <String>[
  'Raw 1 Hz sensor rows and beat-to-beat intervals — millions of rows, and a '
      'spreadsheet cannot open them',
  'Undecodable band frames',
  'GPS route points',
  'Sync state and rolling baselines — internal bookkeeping, not measurements',
  'Your profile, preferences and API key — settings, not data',
];

/// Characters that make Excel, Google Sheets and LibreOffice treat a cell as a
/// FORMULA rather than text.
///
/// Journal notes, journal tags and lab notes are free text the user typed, and
/// these files are handed to a share sheet — so whoever opens the spreadsheet
/// executes whatever a cell starting with one of these evaluates to. A note
/// beginning "=" is a formula in every mainstream spreadsheet, and formulas
/// can reach the network and the filesystem.
///
/// Apostrophes already in front count too: `'=x` typed by a person is written
/// `''=x`, so the importer, which strips exactly one, gives `'=x` back.
final _formulaLeaders = RegExp(r"^'*[=+\-@\t\r]");
final _needsQuoting = RegExp('[",\n\r]');

/// RFC 4180 field escaping, plus formula-injection neutralisation.
///
/// Null becomes an EMPTY field rather than the string "null" or a 0 — the
/// distinction between "not measured" and "measured as nothing" has to survive
/// into the file, because nobody can recover it once it is a spreadsheet.
String csvField(Object? v) {
  if (v == null) return '';
  var s = v is double
      // Whole doubles as integers: `55.0` in a resting-HR column invites a
      // false impression of precision the metric does not have.
      ? (v == v.roundToDouble() ? v.toInt().toString() : v.toString())
      : v.toString();
  // A leading apostrophe is the convention every mainstream spreadsheet reads
  // as "this is text" — it is not displayed, and the value stays legible.
  // Applied only to strings: a negative NUMBER starts with `-` and must stay a
  // number, or every negative delta in the file becomes unusable text.
  if (v is String && _formulaLeaders.hasMatch(s)) s = "'$s";
  if (s.contains(_needsQuoting)) {
    return '"${s.replaceAll('"', '""')}"';
  }
  return s;
}

String csvRow(Iterable<Object?> values) => values.map(csvField).join(',');

/// Render [rows] under [columns]. A column missing from a row is empty, not
/// dropped, so every line has the same field count.
String renderCsv(List<String> columns, List<Map<String, Object?>> rows) {
  final b = StringBuffer()..writeln(csvRow(columns));
  for (final r in rows) {
    b.writeln(csvRow([for (final c in columns) r[c]]));
  }
  return b.toString();
}

/// What an export produced.
class CsvExportResult {
  const CsvExportResult({required this.paths, required this.failed, this.dir});

  /// The run directory, kept even when no file was written into it, so a
  /// composed export can put its next file in the same run.
  final Directory? dir;

  /// Files actually written. A set with no rows writes nothing, so an empty
  /// list here genuinely means there was nothing to export.
  final List<String> paths;

  /// Sets whose query or write threw, by name. Kept separate from [paths] so
  /// the caller can tell "you have no data yet" apart from "the export broke",
  /// which the previous single-list return could not express — a total failure
  /// looked exactly like an empty database.
  final List<String> failed;

  bool get isEmpty => paths.isEmpty;
  bool get hasFailures => failed.isNotEmpty;
}

/// Parent directory for CSV exports. Each run gets its own subdirectory under
/// it, named by timestamp.
const _csvDirName = 'openstrap_csv';

/// How many runs survive a cleanup.
///
/// Not one. `exportCsvFiles` returns before the caller has finished handing
/// the files to a share sheet, and the share target reads them lazily — so
/// wiping every earlier run at the start of a new one would delete files out
/// from under a share session that was still open. Keeping the previous run
/// as well means a second export cannot destroy the first one's files, while
/// still bounding how many copies of plaintext health data survive on disk.
const _csvRunsKept = 2;

/// Write the chosen [sets] to CSV files and return what landed.
///
/// The new run gets its own directory and older runs are then pruned to
/// [_csvRunsKept] — so THIS run's files and the previous run's survive, and
/// nothing older does. These files are plaintext readiness, sleep, journal
/// notes and lab results, and they were previously left in the temp directory
/// indefinitely under a unique per-run stamp, so every export added another
/// copy that nothing ever removed. Two runs is the bound, not one: see
/// [_csvRunsKept] for why an in-flight share sheet needs the previous run.
///
/// [from]/[to] (inclusive local `yyyy-MM-dd`, either may be null) keep only
/// rows whose day falls in range; a row with no day is kept.
Future<CsvExportResult> exportCsvFiles(
  List<CsvExportSet> sets, {
  DateTime? now,
  String? from,
  String? to,
}) async {
  final db = await LocalDb.instance;
  await LocalDb.refreshSessionScoreMask();
  final (dir, stamp) = await _newRunDir(now);
  final paths = <String>[];
  final failed = <String>[];
  // Vitals only: scores stay out of the files too. Fails closed if unreadable.
  final hideScores = await VitalsOnlyMode.stored();

  // ONE snapshot for every set: read inside a single transaction, so a sync
  // landing mid-export cannot leave the daily sheet and the sleep sheet
  // describing different moments. Files are written after it closes.
  final json1 = await LocalDb.hasJson1(db);
  final read = <String, List<Map<String, Object?>>>{};
  for (final set in sets) {
    if (json1 || (set.name != 'sleep' && set.name != 'journal')) continue;
    // The no-JSON1 fallbacks read through LocalDb itself and cannot run
    // inside the transaction below. Only phones without JSON1 take them.
    try {
      read[set.name] = (await _noJson1Rows(db, set))!;
    } catch (_) {
      failed.add(set.name);
    }
  }
  await db.transaction((tx) async {
    for (final set in sets) {
      if (read.containsKey(set.name) || failed.contains(set.name)) continue;
      try {
        final add = set.addColumns;
        var sql = set.sql;
        var args = const <Object?>[];
        // The hypnogram view parses a whole day bundle per day, so the range
        // has to reach SQL. The Dart filter below still applies.
        if (set.name == 'sleep' && (from != null || to != null)) {
          sql = 'SELECT date, start_ts, end_ts, stage FROM v_hypnogram '
              'WHERE date >= ? AND date <= ? ORDER BY date ASC, start_ts ASC';
          args = [from ?? '', to ?? '9999-99-99'];
        }
        read[set.name] = [
          for (final r in await tx.rawQuery(sql, args))
            add == null ? r : {...r, ...add(r)},
        ];
      } catch (_) {
        failed.add(set.name);
      }
    }
  });

  for (final set in sets) {
    final all = read[set.name];
    if (all == null) continue;
    try {
      bool inRange(Map<String, Object?> r) {
        if (from == null && to == null) return true;
        final d = set.dayOf(r);
        return d == null ||
            ((from == null || d.compareTo(from) >= 0) &&
                (to == null || d.compareTo(to) <= 0));
      }
      var rows = [for (final r in all) if (inRange(r)) r];
      if (hideScores) {
        final isMetrics = set.name == 'metrics';
        rows = [
          for (final r in rows)
            if (!(isMetrics && isScoreKey('${r['key']}')))
              {
                for (final e in r.entries)
                  e.key: isScoreKey(e.key) ? null : e.value,
              },
        ];
      }
      // No rows means no file. A header-only CSV is not "your data", and
      // emitting one made an empty database indistinguishable from a working
      // export to the caller.
      if (rows.isEmpty) continue;
      final file = File(p.join(dir.path, 'openstrap_${set.name}_$stamp.csv'));
      // utf8 with a BOM: without it Excel on Windows reads the file as the
      // local code page and mangles every non-ASCII character in a note.
      await file.writeAsBytes(
          utf8.encode('\uFEFF${renderCsv(set.columns, rows)}'));
      paths.add(file.path);
    } catch (_) {
      // One set failing must not lose the other five — but it is reported
      // rather than swallowed, which is what the bare catch used to do.
      failed.add(set.name);
    }
  }
  return CsvExportResult(paths: paths, failed: failed, dir: dir);
}

/// The one set whose SQL reads JSON (sleep stages), answered in Dart on a
/// phone whose SQLite has no JSON1. Journal tags are decoded in Dart already. Null: run the SQL as usual.
Future<List<Map<String, Object?>>?> _noJson1Rows(
  Database db,
  CsvExportSet set,
) async {
  if (set.name != 'sleep' && set.name != 'journal') return null;
  if (set.name == 'sleep') {
    if (await LocalDb.hasJson1(db)) return null;
    return LocalDb.hypnogramRowsNoJson1();
  }
  final rows = await db.rawQuery(
    'SELECT date, tags_json, note FROM journal ORDER BY date ASC',
  );
  return [
    for (final r in rows)
      {
        'date': r['date'],
        'tags': journalTagsOf(r['tags_json']),
        'note': r['note'],
      },
  ];
}

Future<(Directory, int)> _newRunDir(DateTime? now) async {
  final root = await getTemporaryDirectory();
  final parent = Directory(p.join(root.path, _csvDirName));
  await parent.create(recursive: true);
  final stamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
  final dir = Directory(p.join(parent.path, '$stamp'));
  await dir.create(recursive: true);
  await _pruneOldRuns(parent, keep: _csvRunsKept, current: dir);
  return (dir, stamp);
}

const kHeartRateCsvColumns = ['timestamp', 'local_time', 'bpm', 'source'];

/// One CSV row per minute of a day's stored heart-rate curve.
///
/// The curve is the per-minute MEAN of the band's 1 Hz readings, written when
/// the day is derived and kept for as long as the day is — unlike the 1 Hz
/// rows themselves, which are pruned a few days behind the newest sync. So
/// this is every minute the app still knows, at the resolution it still has.
/// [source] is the day's provenance stamp, empty when unknown (never guessed).
List<Map<String, Object?>> heartRateMinuteRows(
    List<Object?> curve, String? source) {
  String two(int v) => v.toString().padLeft(2, '0');
  return [
    for (final e in curve)
      if (e is Map && e['t'] is num && e['v'] is num && (e['v'] as num) > 0)
        () {
          final t = (e['t'] as num).toInt();
          final d = DateTime.fromMillisecondsSinceEpoch(t * 1000);
          return <String, Object?>{
            'timestamp': t,
            'local_time': '${d.year}-${two(d.month)}-${two(d.day)} '
                '${two(d.hour)}:${two(d.minute)}',
            'bpm': e['v'],
            'source': source,
          };
        }(),
  ];
}

/// The heart-rate CSV for stored day bundles, each paired with its source.
/// Null when no bundle carries an `hr_curve`. Pure, so it can run in an
/// isolate: decoding a bundle is the expensive part of an export.
String? heartRateCsvFromPayloads(List<(Object?, String?)> days) {
  final rows = <Map<String, Object?>>[];
  for (final (payload, source) in days) {
    final b = SeriesCodec.decodePayloadJson(payload);
    final curve = (b?['series'] as Map?)?['hr_curve'];
    if (curve is List) rows.addAll(heartRateMinuteRows(curve, source));
  }
  return rows.isEmpty ? null : renderCsv(kHeartRateCsvColumns, rows);
}

const _heartRateDaysPerSlice = 20;

/// One slice of the heart-rate file, rendered off the UI isolate. Only the
/// [first] slice with rows carries the BOM and header. Top level so the
/// isolate closure captures nothing but the slice.
Future<List<int>?> _renderHeartRateSlice(List<(Object?, String?)> days,
        {required bool first}) =>
    Isolate.run(() {
      final csv = heartRateCsvFromPayloads(days);
      if (csv == null) return null;
      return utf8.encode(
          first ? '\uFEFF$csv' : csv.substring(csv.indexOf('\n') + 1));
    });

/// Write minute-by-minute heart rate for derived days [from]..[to]
/// (inclusive, `yyyy-MM-dd`) to one CSV. Null when there was nothing in the
/// range — no header-only file, same rule as [exportCsvFiles].
///
/// [into] puts the file in an earlier run's directory, so one composed export
/// stays in one run and pruning for the second cannot delete the first.
Future<String?> exportHeartRateCsv(String from, String to,
    {DateTime? now, Directory? into}) async {
  final db = await LocalDb.instance;
  final days = [
    for (final d in await LocalDb.availableDayIds())
      if (d.compareTo(from) >= 0 && d.compareTo(to) <= 0) d,
  ]..sort();
  // Provenance is keyed by the version that wrote it: a day's stamp counts
  // only against the day_result of that same version, so a re-derive landing
  // between these reads leaves the source empty (unknown), never another
  // version's.
  final source = {
    for (final r in await db.rawQuery(
        'SELECT date, algo_version, source FROM metric_series_version '
        'WHERE date >= ? AND date <= ?',
        [from, to]))
      (r['date'] as String, (r['algo_version'] as num?)?.toInt()):
          r['source'] as String?,
  };
  // A long range is hundreds of day bundles: read and render a slice at a
  // time so only one slice of payloads is in memory.
  final out = BytesBuilder(copy: false);
  for (var i = 0; i < days.length; i += _heartRateDaysPerSlice) {
    final bundles = <(Object?, String?)>[];
    for (final day in days.skip(i).take(_heartRateDaysPerSlice)) {
      final res = await LocalDb.dayResult(day);
      final v = (res?['algo_version'] as num?)?.toInt();
      bundles.add((res?['payload_json'], source[(day, v)]));
    }
    final part = await _renderHeartRateSlice(bundles, first: out.isEmpty);
    if (part != null) out.add(part);
  }
  if (out.isEmpty) return null;
  final bytes = out.takeBytes();
  final (dir, stamp) = into == null
      ? await _newRunDir(now)
      : (into, (now ?? DateTime.now()).millisecondsSinceEpoch);
  final file =
      File(p.join(dir.path, 'openstrap_heart_rate_${from}_${to}_$stamp.csv'));
  await file.writeAsBytes(bytes);
  return file.path;
}

/// The `type` of a settings-sheet row that marks a credential this export
/// left out (a `backup_secrets` row), so the restore can ask for it again.
const kSettingsCsvSecretType = 'secret';

/// Settings as a `key,type,value` sheet — the same rows a full export carries
/// in `backup_prefs`, read back from a throwaway snapshot so the two can never
/// disagree about what is a setting (or about what stays private). Null when
/// there is nothing to write.
Future<String?> exportSettingsCsv({DateTime? now}) async {
  final (dir, stamp) = await _newRunDir(now);
  final tmp = p.join(dir.path, '.settings_$stamp.db');
  final List<Map<String, Object?>> rows;
  try {
    await (await openDatabase(tmp, singleInstance: false)).close();
    await writeBackupPrefs(tmp);
    final db = await openDatabase(tmp, readOnly: true, singleInstance: false);
    try {
      rows = [
        ...await db.rawQuery(
            'SELECT key, type, value FROM backup_prefs ORDER BY key ASC'),
        // Which credentials were left behind, never the credentials: the
        // restore uses these to say what to re-enter.
        for (final r in await db.rawQuery(
            'SELECT key FROM backup_secrets ORDER BY key ASC'))
          {'key': r['key'], 'type': kSettingsCsvSecretType, 'value': ''},
      ];
    } finally {
      await db.close();
    }
  } finally {
    try {
      await deleteDatabase(tmp);
    } catch (_) {}
  }
  if (rows.isEmpty) return null;
  final file = File(p.join(dir.path, 'openstrap_settings_$stamp.csv'));
  await file.writeAsBytes([
    0xEF,
    0xBB,
    0xBF,
    ...utf8.encode(renderCsv(const ['key', 'type', 'value'], rows)),
  ]);
  return file.path;
}

/// Delete all but the [keep] newest run directories under [parent], always
/// counting [current] as one of them. The stamp is wall clock, so after the
/// clock is set back the run being written can sort below older runs; it must
/// never be the one pruned.
///
/// Run directories are named by millisecond timestamp, so a lexicographic sort
/// over equal-length names is chronological. Anything that is not a plausible
/// run directory is left alone rather than deleted — this runs inside the
/// app's temp directory and must never reach beyond its own folder.
Future<void> _pruneOldRuns(Directory parent,
    {required int keep, required Directory current}) async {
  try {
    final runs =
        parent
            .listSync()
            .whereType<Directory>()
            .where((d) => int.tryParse(p.basename(d.path)) != null)
            .where((d) => p.equals(d.path, current.path) == false)
            .where((d) {
              // A run that wrote nothing has no share target to protect, so
              // it must not hold a kept slot. A fresh one may be a concurrent
              // export that has not written yet: spare it, but do not count it.
              if (d.listSync().isNotEmpty) return true;
              final age = DateTime.now().millisecondsSinceEpoch -
                  int.parse(p.basename(d.path));
              if (age >= 60000) d.deleteSync();
              return false;
            })
            .toList()
          ..sort((a, b) {
            final ai = int.parse(p.basename(a.path));
            final bi = int.parse(p.basename(b.path));
            return bi.compareTo(ai);
          });
    for (final old in runs.skip(keep - 1)) {
      await old.delete(recursive: true);
    }
  } catch (_) {
    // Housekeeping only — a failure here must never fail the export itself.
  }
}
