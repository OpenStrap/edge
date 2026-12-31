// Medication and supplements — definitions, a schedule, and per-dose state.
//
// This needs its own table where habits do not (see db.dart's journal_metric
// note and UI_WIRING §5.6): a habit is one number per day, a medication is a
// SCHEDULE plus one taken/skipped record per slot. Multiple rows per (day,
// thing) is the whole reason for a table.
//
// `taken_ts IS NULL AND skipped = 0` on a PAST slot is the only thing that
// counts as a miss. A slot still ahead of you today is neither taken nor
// missed, and adherence that counts it is adherence that lies to you every
// morning. That is why taken_ts is nullable rather than a boolean.
//
// THERE IS NO INTERACTION CHECKING, and there will not be one bolted on
// quietly: no free authoritative source exists, and being wrong here is
// dangerous. The UI says so in a StatusCard.

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../state/clock_format.dart' show formatClockMinute;
import 'day_label.dart';

// ══════════════════ SCHEMA ══════════════════

/// schemaVersion 36.
Future<void> createMedTables(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS med_def (
      key           TEXT PRIMARY KEY,
      label         TEXT NOT NULL,
      dose_value    REAL,
      dose_unit     TEXT NOT NULL DEFAULT '',
      kind          TEXT NOT NULL DEFAULT 'medication',
      schedule_json TEXT NOT NULL DEFAULT '[]',
      active        INTEGER NOT NULL DEFAULT 1,
      note          TEXT NOT NULL DEFAULT '',
      created_at    INTEGER NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE IF NOT EXISTS med_dose (
      med_key     TEXT NOT NULL,
      date        TEXT NOT NULL,
      slot_min    INTEGER NOT NULL,
      taken_ts    INTEGER,
      skipped     INTEGER NOT NULL DEFAULT 0,
      dose_value  REAL,
      note        TEXT NOT NULL DEFAULT '',
      updated_at  INTEGER NOT NULL,
      PRIMARY KEY (med_key, date, slot_min)
    )
  ''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_med_dose_date ON med_dose(date)',
  );
}

// ══════════════════ MODEL ══════════════════

/// One scheduled time. [days] are `DateTime.weekday` values, 1 = Monday.
class MedSchedule {
  const MedSchedule(
    this.minuteOfDay,
    this.days, {
    this.remind = true,
    this.since,
    this.movedAt,
  });
  final int minuteOfDay;

  /// Epoch MILLISECONDS this time was added to an existing medication. Null
  /// means it has been there since the def was created. Like the def's own
  /// stamp it keeps a time that did not exist yet from resolving as missed on
  /// the days before it (see [slotsForDay]).
  final int? since;

  /// Epoch MILLISECONDS a dose still ahead was moved to this time, which had
  /// already passed that day. On that day only it is not a miss.
  // ponytail: the latest move only; an earlier one's day reads missed again.
  final int? movedAt;
  final List<int> days;

  /// Whether this time notifies and buzzes the strap when it comes due. On by
  /// default, so a schedule stored before the choice existed behaves as it
  /// always did; the master "Medication reminders" switch still mutes all of it.
  final bool remind;

  bool onDay(DateTime d) => days.isEmpty || days.contains(d.weekday);

  Map<String, Object?> toJson() => {
    'minute_of_day': minuteOfDay,
    'days': days,
    // Written only when off, so a stored schedule stays byte-identical to
    // what older builds wrote.
    if (!remind) 'remind': false,
    if (since != null) 'since': since,
    if (movedAt != null) 'moved_at': movedAt,
  };

  static MedSchedule fromJson(Map<String, Object?> j) => MedSchedule(
    (j['minute_of_day'] as num?)?.toInt() ?? 0,
    [for (final d in (j['days'] as List?) ?? const []) (d as num).toInt()],
    remind: j['remind'] != false,
    since: (j['since'] as num?)?.toInt(),
    movedAt: (j['moved_at'] as num?)?.toInt(),
  );
}

class MedDef {
  const MedDef({
    required this.key,
    required this.label,
    this.doseValue,
    this.doseUnit = '',
    this.kind = 'medication',
    this.schedule = const [],
    this.active = true,
    this.note = '',
    this.createdAt,
  });

  final String key;
  final String label;

  /// Epoch MILLISECONDS the definition was first stored. Null on a def the UI
  /// has just built and not yet written — [MedDb.putDef] stamps it then, and
  /// never re-stamps it. It bounds schedule resolution: nothing was scheduled
  /// before the medication existed (see [slotsForDay]).
  final int? createdAt;

  /// Null means "as directed" — a real answer, not a missing one.
  final double? doseValue;
  final String doseUnit;

  /// 'medication' | 'supplement'.
  final String kind;
  final List<MedSchedule> schedule;
  final bool active;
  final String note;

  String get doseLabel {
    final v = doseValue;
    if (v == null) return doseUnit.isEmpty ? 'As directed' : doseUnit;
    final n = v == v.roundToDouble() ? v.round().toString() : v.toString();
    return doseUnit.isEmpty ? n : '$n $doseUnit';
  }

  Map<String, Object?> toRow(int nowMs) => {
    'key': key,
    'label': label,
    'dose_value': doseValue,
    'dose_unit': doseUnit,
    'kind': kind,
    'schedule_json': jsonEncode([for (final s in schedule) s.toJson()]),
    'active': active ? 1 : 0,
    'note': note,
    // The def's own stamp wins over the clock: this row is written with
    // REPLACE, so restamping on an edit would move the creation day forward and
    // silently drop every dose that had already come due before it.
    'created_at': createdAt ?? nowMs,
  };

  static MedDef fromRow(Map<String, Object?> r) {
    final raw = jsonDecode((r['schedule_json'] as String?) ?? '[]');
    return MedDef(
      key: r['key'] as String,
      label: r['label'] as String,
      doseValue: (r['dose_value'] as num?)?.toDouble(),
      doseUnit: (r['dose_unit'] as String?) ?? '',
      kind: (r['kind'] as String?) ?? 'medication',
      schedule: raw is List
          ? [
              for (final s in raw)
                if (s is Map) MedSchedule.fromJson(s.cast<String, Object?>()),
            ]
          : const [],
      active: ((r['active'] as num?)?.toInt() ?? 1) == 1,
      note: (r['note'] as String?) ?? '',
      createdAt: (r['created_at'] as num?)?.toInt(),
    );
  }
}

/// What happened to one scheduled dose.
enum DoseState { taken, skipped, missed, upcoming }

/// One slot on one day, with its state resolved against the clock.
class MedSlot {
  const MedSlot({
    required this.def,
    required this.date,
    required this.slotMin,
    required this.state,
    this.remind = true,
  });

  final MedDef def;
  final String date;
  final int slotMin;
  final DoseState state;

  /// The schedule time's own "remind me" choice, carried here so the dose
  /// reminders can skip a time the user did not want one for.
  final bool remind;

  /// Display only, per the user's clock format — never a storage key.
  String get timeLabel => formatClockMinute(slotMin);

  /// `HH:mm` for payloads and the coach, whatever the clock format.
  String get timeMachine {
    final h = slotMin ~/ 60;
    final m = slotMin % 60;
    return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
  }

  /// Whether this slot may be counted at all. An upcoming slot is not yet an
  /// opportunity, so it belongs in no adherence denominator.
  bool get isDecided => state != DoseState.upcoming;
}

/// Resolve one day's slots for [defs]. [now] decides what "past" means, so the
/// caller owns the clock and the tests do not have to wait for one.
///
/// A slot that came due BEFORE the definition was created is not emitted at
/// all: it was never an opportunity, and resolving it as a miss is the same
/// fabricated denominator this file's header refuses. Adding a medication at
/// 15:00 with an 08:00 daily dose used to show "0 of 7" the moment it was
/// saved. A slot that already carries a dose row is kept regardless — a
/// recorded dose is real, whatever the stamp says, and whatever weekdays the
/// time is due on now.
List<MedSlot> slotsForDay(
  List<MedDef> defs,
  String date,
  Map<String, Map<int, Map<String, Object?>>> doses, {
  required DateTime now,
}) {
  final startSec = localDayStartSec(date);
  if (startSec == null) return const [];
  final day = DateTime.fromMillisecondsSinceEpoch(startSec * 1000);
  final nowMin = dayLabelOf(now) == date
      ? now.hour * 60 + now.minute
      : (now.isAfter(day) ? 24 * 60 : -1);
  final out = <MedSlot>[];
  for (final d in defs) {
    if (!d.active) continue;
    // Minute-of-day a slot began to exist, or null when it predates the day
    // entirely. A day BEFORE that gets a bound past midnight, so the slot
    // falls away. A time added later than the def carries its own [since].
    int? existedFrom(int? ms) {
      if (ms == null) return null;
      final created = DateTime.fromMillisecondsSinceEpoch(ms);
      if (dayLabelOf(created) == date) return created.hour * 60 + created.minute;
      return created.isAfter(day) ? 24 * 60 + 1 : null;
    }

    for (final s in d.schedule) {
      final row = doses[d.key]?[s.minuteOfDay];
      final taken = (row?['taken_ts'] as num?) != null;
      final skipped = ((row?['skipped'] as num?)?.toInt() ?? 0) == 1;
      // Not due: only a dose actually recorded counts. An undone row on such
      // a day is not a miss.
      if (!s.onDay(day) && !taken && !skipped) continue;
      final existedFromMin = existedFrom(s.since ?? d.createdAt);
      // Before the stamp on the stamp's own day: dropped, since the def did
      // not exist yet. A time added later (its own [since]) is instead listed
      // as upcoming, so a dose taken earlier today can be logged. Days before
      // the stamp get the past-midnight bound and fall away either way.
      // An undone mark leaves an empty row, which records nothing.
      final beforeStamp = !taken &&
          !skipped &&
          existedFromMin != null &&
          s.minuteOfDay < existedFromMin;
      if (beforeStamp && (s.since == null || existedFromMin > 24 * 60)) {
        continue;
      }
      final movedFromMin = existedFrom(s.movedAt);
      final movedPast = movedFromMin != null &&
          movedFromMin <= 24 * 60 &&
          s.minuteOfDay < movedFromMin;
      out.add(
        MedSlot(
          def: d,
          date: date,
          slotMin: s.minuteOfDay,
          remind: s.remind,
          state: taken
              ? DoseState.taken
              : skipped
              ? DoseState.skipped
              : (!beforeStamp && !movedPast && s.minuteOfDay < nowMin
                    ? DoseState.missed
                    : DoseState.upcoming),
        ),
      );
    }
  }
  out.sort((a, b) => a.slotMin.compareTo(b.slotMin));
  return out;
}

/// When the next upcoming slot of today turns into a missed one, or null.
/// [slotsForDay] calls a slot missed from the minute AFTER its own.
DateTime? nextMissedAt(List<MedSlot> slots, DateTime now) {
  DateTime? next;
  for (final s in slots) {
    if (s.state != DoseState.upcoming || s.date != dayLabelOf(now)) continue;
    final at = DateTime(now.year, now.month, now.day, 0, s.slotMin + 1);
    if (at.isAfter(now) && (next == null || at.isBefore(next))) next = at;
  }
  return next;
}

/// Adherence as a COUNT with its window stated — never a percentage on its
/// own. `(taken, of)` feeds `Consistency` directly.
({int taken, int of}) adherence(List<MedSlot> slots) {
  var taken = 0, of = 0;
  for (final s in slots) {
    if (!s.isDecided) continue;
    of++;
    if (s.state == DoseState.taken) taken++;
  }
  return (taken: taken, of: of);
}

// ══════════════════ STORE ══════════════════

class MedDb {
  MedDb._();

  /// Letters and digits of ANY script survive: an ASCII-only class turned
  /// every Chinese or Hindi name into the same `custom__`, so adding a second
  /// one replaced the first and inherited its dose history.
  ///
  /// A name with no letter or digit at all ("💊", "+") slugs to a bare `_`
  /// that every such name shares, so it is spelled by code point instead.
  /// The `-` can never come out of the slug, so these keys cannot collide
  /// with a lettered name either.
  static String keyFor(String label) {
    final t = label.trim().toLowerCase();
    final slug = t.replaceAll(
        RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true), '_');
    if (t.isEmpty || RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(t)) {
      return 'custom_$slug';
    }
    return 'custom_u-${t.runes.map((r) => r.toRadixString(16)).join('-')}';
  }

  static Future<List<MedDef>> defs(Database db, {bool activeOnly = true}) async {
    final rows = await db.query(
      'med_def',
      where: activeOnly ? 'active = 1' : null,
      orderBy: 'label ASC',
    );
    return [for (final r in rows) MedDef.fromRow(r)];
  }

  /// Write a definition, creation stamp intact.
  ///
  /// An edit arrives as a whole new [MedDef] built by a screen, which has no
  /// `createdAt`, and REPLACE rewrites the whole row — so the stored stamp is
  /// read back first. Restamping would move the creation day to now and take
  /// every dose the schedule had already come due for out of adherence.
  static Future<void> putDef(DatabaseExecutor db, MedDef d) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    var created = d.createdAt;
    if (created == null) {
      final prior = await db.query(
        'med_def',
        columns: ['created_at'],
        where: 'key = ?',
        whereArgs: [d.key],
        limit: 1,
      );
      created = prior.isEmpty
          ? null
          : (prior.first['created_at'] as num?)?.toInt();
    }
    await db.insert('med_def', {
      ...d.toRow(now),
      'created_at': created ?? now,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// The [MedSchedule.since] for a time now due on [days], given the entries
  /// it replaces. The earliest start (null means "since creation") only when
  /// that entry already covered every day; the latest when they cover the days
  /// between them; otherwise now. A day nothing was due on before must not
  /// turn into misses. Logged doses show whatever the start is.
  // ponytail: one start for the whole entry, so unlogged days of the older
  // time can drop out of adherence; a start per weekday would keep them.
  static int? _sinceFor(List<MedSchedule> prior, List<int> days) {
    // Empty means every day. The picker spells that out as 1..7.
    final want = days.isEmpty ? const [1, 2, 3, 4, 5, 6, 7] : days;
    bool covered(Iterable<MedSchedule> by) =>
        want.every((d) => by.any((e) => e.days.isEmpty || e.days.contains(d)));
    if (!covered(prior)) return DateTime.now().millisecondsSinceEpoch;
    final byStart = [...prior]
      ..sort((a, b) => (a.since ?? -1).compareTo(b.since ?? -1));
    return covered(byStart.take(1)) ? byStart.first.since : byStart.last.since;
  }

  /// Add one scheduled time to the medication called [name], creating it if
  /// there is none.
  ///
  /// The Wellness screen's "Add a medication" used to build a fresh [MedDef]
  /// and hand it to [putDef]. [keyFor] is deterministic, so typing an existing
  /// name to add an evening dose REPLACED that medication: its other times of
  /// day left the schedule (and adherence), and its dose, unit, kind and note
  /// were blanked, with no warning. Matched by label too, because a med saved
  /// before [keyFor] kept non-ASCII letters has an older key and would
  /// otherwise get a second row with the same name.
  /// [existing]'s schedule plus [slot]. Same time of day twice is one entry,
  /// the newer day-set winning and keeping its original [MedSchedule.since]
  /// unless it adds days ([_sinceFor]). A genuinely new time on an existing
  /// med is stamped now, so past days do not count it as missed.
  static List<MedSchedule> scheduleWith(MedDef? existing, MedSchedule slot) {
    final same = (existing?.schedule ?? const <MedSchedule>[])
        .where((e) => e.minuteOfDay == slot.minuteOfDay)
        .toList();
    final since = existing == null ? null : _sinceFor(same, slot.days);
    return [
      ...?existing?.schedule.where((e) => e.minuteOfDay != slot.minuteOfDay),
      MedSchedule(
        slot.minuteOfDay,
        slot.days,
        remind: slot.remind,
        since: slot.since ?? since,
        movedAt: same.firstOrNull?.movedAt,
      ),
    ]..sort((x, y) => x.minuteOfDay.compareTo(y.minuteOfDay));
  }

  static Future<void> addScheduledTime(
    Database db,
    String name,
    MedSchedule slot,
  ) async {
    final label = name.trim();
    final key = keyFor(label);
    final existing = (await defs(db, activeOnly: false))
        .where(
          (d) =>
              d.key == key ||
              d.label.trim().toLowerCase() == label.toLowerCase(),
        )
        .firstOrNull;
    final schedule = scheduleWith(existing, slot);
    await putDef(
      db,
      MedDef(
        key: existing?.key ?? key,
        label: existing?.label ?? label,
        doseValue: existing?.doseValue,
        doseUnit: existing?.doseUnit ?? '',
        kind: existing?.kind ?? 'medication',
        schedule: schedule,
        note: existing?.note ?? '',
        // Deliberately active: the screen lists only active medications, so
        // adding a time to one that stayed inactive would appear to do nothing.
        active: true,
        createdAt: existing?.createdAt,
      ),
    );
  }

  /// [schedule] with the time at [fromMin] replaced by [to]. Landing on
  /// another of the med's times makes one entry, not two: it is due on either
  /// one's days, so neither loses its past doses.
  static List<MedSchedule> retimedSchedule(
    List<MedSchedule> schedule,
    int fromMin,
    MedSchedule to, {
    DateTime? now,
  }) {
    final old = schedule.where((e) => e.minuteOfDay == fromMin).firstOrNull;
    final clash = schedule
        .where(
          (e) => e.minuteOfDay != fromMin && e.minuteOfDay == to.minuteOfDay,
        )
        .toList();
    final all = [to, ...clash];
    // Empty means every day, so it absorbs any other set.
    final days = all.any((e) => e.days.isEmpty)
        ? <int>[]
        : ({for (final e in all) ...e.days}.toList()..sort());
    final since = _sinceFor([?old, ...clash], days);
    // Moved back past the clock while today's dose was still ahead: that is
    // not a miss today. A dose already missed today stays one.
    final at = now ?? DateTime.now();
    final missedToday = slotsForDay(
      [MedDef(key: '', label: '', schedule: [?old, ...clash])],
      dayLabelOf(at),
      const {},
      now: at,
    ).any((s) => s.state == DoseState.missed);
    final movedAt = !missedToday && to.minuteOfDay < at.hour * 60 + at.minute
        ? at.millisecondsSinceEpoch
        : (clash.firstOrNull ?? old)?.movedAt;
    return [
      ...schedule.where(
        (e) => e.minuteOfDay != fromMin && e.minuteOfDay != to.minuteOfDay,
      ),
      // Either one's reminder keeps the merged time reminding: a missed dose
      // is worse than one extra nudge.
      MedSchedule(to.minuteOfDay, days,
          remind: all.any((e) => e.remind), since: since, movedAt: movedAt),
    ]..sort((x, y) => x.minuteOfDay.compareTo(y.minuteOfDay));
  }

  /// Moves a slot's recorded doses with the slot when its time changes.
  ///
  /// [slotsForDay] resolves every day, past ones included, against the def's
  /// CURRENT schedule and looks doses up by minute. Left keyed at the old
  /// minute, every dose taken before a retime became unreachable and each of
  /// those days read the new time as missed: moving an 08:00 dose to 08:30
  /// turned 7/7 adherence into 0/7. A day that already has a row at [toMin]
  /// keeps it (OR IGNORE) — that one was recorded against the new time.
  ///
  /// [schedule] is the one before the change. On a weekday the time at [toMin]
  /// was already due, that dose is its own: the moved one stays where it was
  /// logged, or the later dose would read as taken and not remind.
  ///
  /// Run it in the SAME transaction as the [putDef] that moves the schedule.
  /// Committed apart, a kill between the two leaves the new minute stored and
  /// every dose still at the old one, and nothing ever retries the move.
  static Future<void> retimeSlot(
    DatabaseExecutor db, {
    required String medKey,
    required int fromMin,
    required int toMin,
    List<MedSchedule> schedule = const [],
  }) async {
    if (fromMin == toMin) return;
    final there = schedule.where((e) => e.minuteOfDay == toMin);
    if (there.any((e) => e.days.isEmpty)) return; // due every day
    final due = {for (final e in there) ...e.days};
    await db.rawUpdate(
      'UPDATE OR IGNORE med_dose SET slot_min = ? '
      'WHERE med_key = ? AND slot_min = ? '
      // %w counts from Sunday = 0, a schedule from Monday = 1.
      "AND (CAST(strftime('%w', date) AS INTEGER) + 6) % 7 + 1 "
      'NOT IN (${due.join(', ')})',
      [toMin, medKey, fromMin],
    );
  }

  static Future<void> deleteDef(Database db, String key) async {
    await db.delete('med_def', where: 'key = ?', whereArgs: [key]);
    // The dose history stays: those doses were still taken, and a re-added key
    // picks them back up. It is not orphaned data either — the medication CSV
    // (`csv_export.dart`, the `medication` set) LEFT JOINs the definition, so
    // an orphaned dose still exports, with the raw key in place of the label.
  }

  /// Doses over a date range, indexed `['med_key|date'][slot_min]`. The outer
  /// key is COMPOSITE — one med has one row per day — unlike [dosesForDay],
  /// whose outer key is the bare med_key and whose doc really does describe the
  /// shape [slotsForDay] wants.
  static Future<Map<String, Map<int, Map<String, Object?>>>> doses(
    Database db, {
    required String from,
    required String to,
  }) async {
    final rows = await db.query(
      'med_dose',
      where: 'date >= ? AND date <= ?',
      whereArgs: [from, to],
    );
    final out = <String, Map<int, Map<String, Object?>>>{};
    for (final r in rows) {
      final key = '${r['med_key']}|${r['date']}';
      (out[key] ??= {})[(r['slot_min'] as num).toInt()] = r;
    }
    return out;
  }

  /// One day's doses, indexed `[med_key][slot_min]` — the shape
  /// [slotsForDay] wants.
  static Future<Map<String, Map<int, Map<String, Object?>>>> dosesForDay(
    Database db,
    String date,
  ) async {
    final rows = await db.query(
      'med_dose',
      where: 'date = ?',
      whereArgs: [date],
    );
    final out = <String, Map<int, Map<String, Object?>>>{};
    for (final r in rows) {
      (out[r['med_key'] as String] ??= {})[(r['slot_min'] as num).toInt()] = r;
    }
    return out;
  }

  static Future<void> mark(
    Database db, {
    required String medKey,
    required String date,
    required int slotMin,
    required bool taken,
    bool skipped = false,
  }) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await db.insert('med_dose', {
      'med_key': medKey,
      'date': date,
      'slot_min': slotMin,
      'taken_ts': taken ? nowMs ~/ 1000 : null,
      'skipped': skipped ? 1 : 0,
      'dose_value': null,
      'note': '',
      'updated_at': nowMs,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Adherence over the trailing [days] days ending today.
  static Future<({int taken, int of})> adherenceWindow(
    Database db, {
    int days = 7,
    DateTime? now,
  }) async {
    final end = now ?? DateTime.now();
    final defsList = await defs(db);
    if (defsList.isEmpty) return (taken: 0, of: 0);
    final labels = [
      for (var i = days - 1; i >= 0; i--)
        dayLabelOf(DateTime(end.year, end.month, end.day - i)),
    ];
    final all = await doses(db, from: labels.first, to: labels.last);
    var taken = 0, of = 0;
    for (final l in labels) {
      final byMed = <String, Map<int, Map<String, Object?>>>{
        for (final d in defsList)
          if (all['${d.key}|$l'] != null) d.key: all['${d.key}|$l']!,
      };
      final a = adherence(slotsForDay(defsList, l, byMed, now: end));
      taken += a.taken;
      of += a.of;
    }
    return (taken: taken, of: of);
  }
}
