// CoachActions — what the coach's tools actually do.
//
// The engine owns the loop, the schema and the confirmation gate; this file
// owns the stores. It is separate for two reasons: `coach_engine.dart` was
// already the longest file in `lib/coach`, and a tool body that talks to a
// table is the part worth testing without a provider.
//
// Two rules every function here keeps:
//
//   • IT WRITES, OR IT THROWS. Nothing returns a cheerful string on a path that
//     stored nothing — that was the `set_step_goal` bug (P2), and a tool that
//     lies to the model lies to the user twice: once in the answer, once in the
//     summary it just confirmed.
//   • THE MODEL IS AN UNTRUSTED CALLER. Dates, meals, times and dose windows are
//     validated here rather than at the schema, because an OpenAI-compatible
//     provider will send you `"meal": "brunch"` and `"date": "yesterday"`.
//
// Reads live here too (nutrition, medication) because neither is in the coach's
// SQL views: `run_sql` reaches derived health views ONLY, and widening that
// allow-list to reach food and dose tables would trade a hard structural
// boundary for a soft one. A narrow typed read tool costs nothing and keeps
// `coach_db`'s btree gate exactly as it is.

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../data/day_label.dart';
import '../data/db.dart';
import '../ecg/ecg_models.dart';
import '../data/journal_fields.dart';
import '../data/local_repository.dart';
import '../data/med_store.dart';
import '../data/nutrition_store.dart';
import '../health/health_export.dart';
import '../ui2/activity/catalogue.dart' show activityByName;

/// The catalogue key for what the model called a workout ("run" is 'running').
/// Route recording and the activity's own screen only match those keys.
String coachWorkoutType(String type) {
  const aliases = {
    'run': 'running', 'jog': 'running', 'walk': 'walking', 'hike': 'hiking',
    'ride': 'cycling', 'bike': 'cycling', 'cycle': 'cycling', //
    'swim': 'swimming', 'ski': 'skiing', 'row': 'rowing',
    'strength': 'weight_training', 'weights': 'weight_training',
  };
  final t = type.trim().toLowerCase();
  return activityByName(aliases[t] ?? t)?.typeKey ?? type;
}

/// Raised when the model's arguments cannot be honoured. The message goes back
/// into the transcript so the model can correct itself rather than retrying the
/// same call.
class CoachActionError implements Exception {
  final String message;
  CoachActionError(this.message);
  @override
  String toString() => message;
}

class CoachActions {
  CoachActions._();

  // ── argument coercion ──────────────────────────────────────────────────────

  static String str(Object? v) => v == null ? '' : v.toString().trim();

  static double? num_(Object? v) {
    if (v == null) return null;
    if (v is num) return v.isFinite ? v.toDouble() : null;
    final d = double.tryParse(v.toString().trim());
    // tryParse reads 'NaN' and 'Infinity' as numbers.
    return d != null && d.isFinite ? d : null;
  }

  /// An amount (food, dose): absent is fine, anything else must be a finite
  /// number >= 0. Refused rather than dropped, so the confirmed entry is the
  /// stored one.
  static double? amount(Map<String, dynamic> a, String key) {
    if (str(a[key]).isEmpty) return null;
    final v = num_(a[key]);
    if (v == null || v < 0) {
      throw CoachActionError(
        '"$key" must be a number of 0 or more; got ${a[key]}.',
      );
    }
    return v;
  }

  /// A local day label, defaulting to today. Rejects anything that is not
  /// `YYYY-MM-DD` — a relative word ("yesterday") stored verbatim would key a
  /// row nothing can ever read back. Also rejects a calendar-invalid date
  /// (e.g. "2026-02-30"): `DateTime` silently normalizes out-of-range
  /// components instead of throwing, so `epochOf` would land on a different
  /// real day than the string stored here.
  ///
  /// [rolloverMin] is the logging-day rollover (journal/habits/check-in only):
  /// the default day is then the log day, matching what the journal screen and
  /// `markJournalDone` use. Nutrition and meds leave it 0 (calendar day).
  static String day(Object? v, {DateTime? now, int rolloverMin = 0}) {
    final s = str(v);
    if (s.isEmpty) return logDayLabel(now, rolloverMin);
    final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(s);
    if (m == null) {
      throw CoachActionError(
        'Date "$s" is not a day. Use YYYY-MM-DD (today is '
        '${todayLabel(now ?? DateTime.now())}).',
      );
    }
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final da = int.parse(m.group(3)!);
    // UTC, not local: this is a pure calendar-validity check and a
    // DST spring-forward that skips local midnight must not affect it.
    final d = DateTime.utc(y, mo, da);
    if (d.year != y || d.month != mo || d.day != da) {
      throw CoachActionError('Date "$s" is not a real calendar day.');
    }
    return s;
  }

  /// `HH:MM` on a 24-hour clock → minutes from midnight.
  static int minuteOfDay(Object? v) {
    final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(str(v));
    if (m == null) {
      throw CoachActionError('Time "${str(v)}" is not HH:MM on a 24-h clock.');
    }
    final h = int.parse(m.group(1)!), mi = int.parse(m.group(2)!);
    if (h > 23 || mi > 59) {
      throw CoachActionError('Time "${str(v)}" is not a real time of day.');
    }
    return h * 60 + mi;
  }

  /// Local wall-clock date + time → epoch SECONDS, through `DateTime` so a DST
  /// boundary lands where the user's clock says it does.
  static int epochOf(String date, int minute) {
    final p = date.split('-');
    final d = DateTime(
      int.parse(p[0]),
      int.parse(p[1]),
      int.parse(p[2]),
      minute ~/ 60,
      minute % 60,
    );
    return d.millisecondsSinceEpoch ~/ 1000;
  }

  // ── WHOOP MG ECG ───────────────────────────────────────────────────────────

  /// At most this many waveform buckets leave the device.
  /// Character budget for one `get_ecg_reading` result, kept under the
  /// engine's `kMaxToolResultChars`. This file cannot import that constant —
  /// the engine imports these actions, not the other way round — so
  /// `coach_ecg_tool_test` pins the two against each other. The budget exists
  /// so a long window is decimated deliberately rather than clipped
  /// mid-number into JSON the model cannot parse.
  static const int ecgMaxPayloadChars = 22000;

  /// Largest stride the decimation will reach before giving up widening it.
  static const int ecgMaxStride = 16;

  /// One saved ECG reading for the coach: the band-reported summary plus the
  /// accepted waveform at the band's own sample rate. A BOUND query on the
  /// reading id — never model-written SQL — and never the raw frame hex, the
  /// band serial, the device id or the notes. A completed reading is 30 s =
  /// 3,000 samples and is sent whole; only a longer accepted window is
  /// decimated, by a whole-number stride, so the result always parses.
  static Future<String> ecgReading(Database db, Object? id) async {
    final readingId = str(id);
    if (readingId.isEmpty) {
      throw CoachActionError('get_ecg_reading needs a reading_id.');
    }
    final row = await LocalDb.ecgReading(readingId);
    final reading = row == null ? null : EcgReading.fromRow(row);
    if (reading == null) {
      return jsonEncode({'error': 'No ECG reading with id $readingId.'});
    }
    final packets = (await LocalDb.ecgReadingPackets(readingId))
        .map(EcgPacketCodec.fromRow)
        .toList();
    final samples = <int?>[];
    for (final p in packets) {
      if (p.placeholder) {
        // One second of "no data" keeps the waveform's time axis honest.
        samples.addAll(List<int?>.filled(kEcgSampleRateHz, null));
      } else {
        samples.addAll(p.samples);
      }
    }
    final local = DateTime.fromMillisecondsSinceEpoch(reading.startTs * 1000);

    /// Every `stride`-th sample, keeping nulls so the time axis stays honest.
    List<int?> strided(int stride) => stride <= 1
        ? samples
        : [for (var i = 0; i < samples.length; i += stride) samples[i]];

    Map<String, Object?> payload(int stride) {
      final out = strided(stride);
      return {
        'id': reading.id,
        'local_time': local.toIso8601String(),
        'date': dayLabelOf(local),
        'status': reading.status.name,
        'band_category': reading.category.name,
        'result_code': reading.resultCode,
        'avg_hr': reading.avgHr,
        'quality': reading.quality,
        'unreadable_reasons': reading.unreadableReasons,
        'interruptions': reading.interruptions,
        'duration_s': reading.durationS,
        'sample_count': reading.sampleCount,
        'missing_segments': reading.missingSegments,
        'min_uv': reading.minUv,
        'max_uv': reading.maxUv,
        'rms_uv': reading.rmsUv,
        'source': 'WHOOP MG band (HeartKey result; category is the band\'s)',
        'unit': reading.sampleCount == 0 ? null : kEcgSampleUnit,
        'sample_rate_hz': kEcgSampleRateHz,
        'waveform': {
          'samples': out,
          'count': out.length,
          'stride': stride,
          'effective_rate_hz': kEcgSampleRateHz / stride,
          'note': 'consecutive samples in filtered input-referred microvolts at '
              'effective_rate_hz; null where the accepted window has a missing '
              'segment. stride 1 is every sample the band sent.',
        },
        // What the numbers above are and what they cannot support. The model
        // otherwise infers intervals from avg_hr and reads QRS width as if the
        // trace were a 500 Hz diagnostic ECG.
        'how_to_read': {
          'sample_rate': 'The band acquires at 500 Hz and hands HeartKey those '
              'raw samples; what you get here is the band\'s own filtered and '
              '5:1 decimated 100 Hz output. One sample is 10 ms, so every '
              'interval or width you measure is quantised to 10 ms — enough '
              'for rate and regularity, coarse for QRS width, and marginal '
              'for P-wave detail. The 500 Hz raw is not available to you.',
          'units': 'Integer input-referred microvolts, already scaled on the '
              'band. No further conversion.',
          'polarity': 'Anatomical lead orientation is NOT proven. Do not infer '
              'axis, or read R/S direction as anatomical.',
          'avg_hr': 'The BAND\'s own average over the reading. It is not '
              'measured from these samples. If you state an RR interval or '
              'beat-to-beat variation, measure it from the samples and say so '
              '— do not present 60/avg_hr as a measurement.',
          'quality': 'The band\'s own 0-3 signal-quality scale, higher is '
              'better; it climbs as contact settles.',
          'interruptions': 'Times contact was lost and the band restarted its '
              'progress. missing_segments are whole seconds absent from the '
              'accepted window, and appear as null runs in samples.',
          'category': 'The band\'s HeartKey result mapped by the app. Your own '
              'reading of the trace is your own; say plainly if they differ.',
        },
        'note': 'Band-reported. Not a diagnosis: no lead polarity is proven and '
            'the phone classifies nothing from the waveform.',
      };
    }

    // Widen the stride only if the whole window will not fit one tool result.
    var stride = 1;
    var encoded = jsonEncode(payload(stride));
    while (encoded.length > ecgMaxPayloadChars && stride < ecgMaxStride) {
      stride++;
      encoded = jsonEncode(payload(stride));
    }
    return encoded;
  }

  // ── nutrition ──────────────────────────────────────────────────────────────

  /// One day of food: every entry, plus the totals the app itself computes.
  ///
  /// The totals come from `rollupDay`, not from summing here, so the coach sees
  /// the same number the Nutrition screen shows — including its FLOOR flag, the
  /// one thing a naive sum destroys (a day with one unlabelled item has a total
  /// that is a lower bound, not a total).
  static Future<String> nutritionDay(Database db, Object? date) async {
    final d = day(date);
    final entries = await NutritionDb.entriesForDay(db, d);
    final roll = rollupDay(d, entries, today: todayLabel());
    Map<String, Object?> total(NutrientTotal t) => {
      'value': t.value,
      if (t.isFloor) 'is_floor': true,
      if (t.unknown > 0) 'entries_missing_it': t.unknown,
    };
    return jsonEncode({
      'date': d,
      'logged': roll.logged,
      'entries': [
        for (final e in entries)
          {
            'meal': e.meal,
            'label': e.label,
            if (e.quantity != null) 'quantity': e.quantity,
            if (e.quantity != null) 'unit': e.unit,
            'kcal': e.kcal,
            'protein_g': e.proteinG,
            'carbs_g': e.carbsG,
            'fat_g': e.fatG,
            'fibre_g': e.fibreG,
            if (e.sugarG != null) 'sugar_g': e.sugarG,
            if (e.satFatG != null) 'sat_fat_g': e.satFatG,
            if (e.sodiumMg != null) 'sodium_mg': e.sodiumMg,
            if (e.ironMg != null) 'iron_mg': e.ironMg,
            if (e.calciumMg != null) 'calcium_mg': e.calciumMg,
            if (e.note.isNotEmpty) 'note': e.note,
          },
      ],
      'totals': {
        'kcal': total(roll.kcal),
        'protein_g': total(roll.protein),
        'carbs_g': total(roll.carbs),
        'fat_g': total(roll.fat),
        'fibre_g': total(roll.fibre),
      },
    });
  }

  /// Log one thing eaten. Every nutrient is optional: an eating occasion with
  /// no numbers is a complete, valid log, and inventing a calorie figure to
  /// fill the column is the one thing this must never do.
  static Future<String> logFood(Database db, Map<String, dynamic> a) async {
    final d = day(a['date']);
    final label = str(a['label']);
    if (label.isEmpty) throw CoachActionError('A food needs a name.');
    final meal = str(a['meal']).toLowerCase();
    if (!kMeals.contains(meal)) {
      throw CoachActionError(
        'Meal "$meal" is not one of ${kMeals.join(', ')}.',
      );
    }
    final at = str(a['time']).isEmpty ? null : minuteOfDay(a['time']);
    // A portion with no unit was stored as grams the user never said.
    final unit = str(a['unit']);
    if (str(a['quantity']).isNotEmpty && unit.isEmpty) {
      throw CoachActionError('A quantity needs a unit (g, ml, piece…).');
    }
    final e = FoodEntry(
      id: NutritionDb.newId(),
      date: d,
      meal: meal,
      label: label,
      atTs: at == null ? null : epochOf(d, at),
      quantity: amount(a, 'quantity'),
      unit: unit.isEmpty ? 'g' : unit,
      kcal: amount(a, 'kcal'),
      proteinG: amount(a, 'protein_g'),
      carbsG: amount(a, 'carbs_g'),
      fatG: amount(a, 'fat_g'),
      fibreG: amount(a, 'fibre_g'),
      sugarG: amount(a, 'sugar_g'),
      satFatG: amount(a, 'sat_fat_g'),
      sodiumMg: amount(a, 'sodium_mg'),
      ironMg: amount(a, 'iron_mg'),
      calciumMg: amount(a, 'calcium_mg'),
      // `manual` and confirmed: the user approved this exact entry at the
      // confirmation gate, which is what `confirmed` records. It is NOT
      // `verified` — that word means a manufacturer or USDA record, and a
      // number the model recalled is not one.
      source: FoodSource.manual,
      confirmed: true,
      note: str(a['note']),
    );
    await NutritionDb.put(db, e);
    return jsonEncode({
      'saved': true,
      'date': d,
      'meal': meal,
      'label': label,
      'kcal': e.kcal,
    });
  }

  // ── journal numbers (water, mood, and the rest) ────────────────────────────

  /// Write one or more numeric journal fields for a day.
  ///
  /// `postJournalMetrics` replaces the WHOLE day — "the map IS the day, not a
  /// patch on it" — so the stored day is read first and merged. Without that,
  /// logging water at lunch would silently erase the morning's mood.
  ///
  /// Water is loggable here and is scored NOWHERE. There is no hydration score
  /// in this app and there is not going to be one.
  /// Intake doses: what the coach logs ADDS to the day's total, the same as the
  /// `+` button and the wrist double-tap.
  static const intakeFields = {'water_ml', 'caffeine_mg', 'alcohol_units'};

  /// The day [logJournalFields] writes to. Resolved by the caller before the
  /// confirmation so the shown date and the written date are the same value.
  static String journalFieldsDay(Map<String, dynamic> a, int rolloverMin) {
    final raw = a['fields'];
    final intakeOnly = raw is Map &&
        raw.keys.every((k) => intakeFields.contains(str(k)));
    return day(a['date'], rolloverMin: intakeOnly ? 0 : rolloverMin);
  }

  static Future<String> logJournalFields(
    LocalRepository repo,
    Map<String, dynamic> a, {
    int rolloverMin = 0,
  }) async {
    final raw = a['fields'];
    if (raw is! Map || raw.isEmpty) {
      throw CoachActionError('No fields given.');
    }
    // Water, caffeine and alcohol are read back by Nutrition on the calendar
    // day, so a call that only logs those stays on it.
    // A mixed call splits per key: intake on the calendar day, the rest on the
    // log day.
    final intakeOnly = raw.keys.every((k) => intakeFields.contains(str(k)));
    final d = day(a['date'], rolloverMin: intakeOnly ? 0 : rolloverMin);
    final intakeDay = a['intake_date'] != null
        ? day(a['intake_date'])
        : day(a['date']);
    final known = {for (final f in await repo.getJournalFields()) f.key: f};
    final at = str(a['time']).isEmpty ? null : minuteOfDay(a['time']);
    final updates = <String, JournalMetricValue>{};
    final written = <String>[];
    for (final e in raw.entries) {
      final key = str(e.key);
      final spec = known[key];
      if (spec == null) {
        throw CoachActionError(
          'There is no journal field "$key". Known fields: '
          '${known.keys.join(', ')}.',
        );
      }
      final v = num_(e.value);
      if (v == null) {
        throw CoachActionError('Field "$key" needs a number.');
      }
      // The store clamps to 0..max; refuse instead so the confirmed number is
      // the stored one.
      // A 1-5 rating has no zero; a yes/no habit is a rating with max 1.
      final min = spec.isRating && spec.max > 1 ? 1 : 0;
      if (v < min || v > spec.max) {
        throw CoachActionError(
          'Field "$key" must be between $min and ${spec.max % 1 == 0 ? spec.max.toInt() : spec.max}; got $v.',
        );
      }
      updates[key] = JournalMetricValue(
        v,
        atMinuteOfDay: spec.hasTime ? at : null,
      );
      written.add(key);
    }
    final totals = <String, double>{};
    // Absolute writes first: a retry after a failed intake write must not
    // add the dose twice.
    // Same day: one edit, so a cap failure leaves nothing written.
    final split = d != intakeDay;
    for (final isIntake in split ? [false, true] : [null]) {
      final part = {
        for (final e in updates.entries)
          if (isIntake == null || intakeFields.contains(e.key) == isIntake)
            e.key: e.value,
      };
      if (part.isEmpty) continue;
      await repo.editJournalMetrics(isIntake == true ? intakeDay : d, (day) {
      for (final e in part.entries) {
        final prev = day[e.key];
        if (!intakeFields.contains(e.key) || prev == null) {
          day[e.key] = e.value;
          if (intakeFields.contains(e.key)) totals[e.key] = e.value.value;
          continue;
        }
        // "I drank a litre" is another litre, not the day's total.
        final sum = prev.value + e.value.value;
        final max = known[e.key]!.max;
        if (sum > max) {
          throw CoachActionError(
            'That makes ${e.key} $sum today, over the ${max % 1 == 0 ? max.toInt() : max} limit. '
            '${split ? 'The intake was not saved.' : 'Nothing was saved.'}',
          );
        }
        // The time held is the LATEST dose, so an earlier one never moves it.
        final was = prev.atMinuteOfDay, now = e.value.atMinuteOfDay;
        day[e.key] = JournalMetricValue(
          sum,
          atMinuteOfDay: was == null || (now != null && now > was) ? now : was,
        );
        totals[e.key] = sum;
      }
      });
    }
    return jsonEncode({
      'saved': true,
      'date': d,
      'fields': written,
      if (totals.isNotEmpty) 'day_totals': totals,
    });
  }

  // ── workouts ───────────────────────────────────────────────────────────────

  /// Log a workout that ALREADY HAPPENED.
  ///
  /// The only workout tools before this were start/end, which cannot express
  /// "I ran this morning" — the model had to either refuse or start a live
  /// session at the wrong time. The window is scored from the 1 Hz substrate by
  /// the repository; a window with no substrate behind it is still saved, just
  /// unscored, and the result says which.
  static Future<String> addCompletedWorkout(
    LocalRepository repo,
    Map<String, dynamic> a,
  ) async {
    final d = day(a['date']);
    final start = minuteOfDay(a['start_time']);
    final mins = num_(a['duration_min'])?.round();
    if (mins == null || mins <= 0) {
      throw CoachActionError('A completed workout needs a duration in minutes.');
    }
    final type = str(a['type']).isEmpty
        ? 'other'
        : coachWorkoutType(str(a['type']).toLowerCase());
    final startTs = epochOf(d, start);
    try {
      final r = await repo.logManualWorkout(
        startTs: startTs,
        endTs: startTs + mins * 60,
        type: type,
      );
      // Every other write path exports; without this a workout logged through
      // the coach reached the health store only if the next day-result pass
      // happened to sweep it up (#130). The seam checks `healthSyncEnabled`
      // itself, so this is a no-op with the switch off, and it never throws.
      await HealthExporter.exportWorkoutId(r['workout_id'] as String?);
      return jsonEncode({'saved': true, 'date': d, 'type': type, ...r});
    } catch (e) {
      // The repo rejects overlaps, futures and absurd durations. Hand the
      // reason back verbatim so the model corrects the window instead of
      // telling the user it worked.
      throw CoachActionError('That window was rejected: $e');
    }
  }

  // ── medication ─────────────────────────────────────────────────────────────

  /// Every scheduled medication, with today's doses and their state.
  static Future<String> medications(Database db, {DateTime? now}) async {
    final at = now ?? DateTime.now();
    final d = todayLabel(at);
    final defs = await MedDb.defs(db);
    final slots = slotsForDay(defs, d, await MedDb.dosesForDay(db, d), now: at);
    return jsonEncode({
      'date': d,
      'medications': [
        for (final def in defs)
          {
            'name': def.label,
            'dose': def.doseLabel,
            'schedule': [
              for (final s in def.schedule)
                {
                  'time':
                      '${(s.minuteOfDay ~/ 60).toString().padLeft(2, '0')}:'
                      '${(s.minuteOfDay % 60).toString().padLeft(2, '0')}',
                  'weekdays': s.days.isEmpty ? [1, 2, 3, 4, 5, 6, 7] : s.days,
                },
            ],
          },
      ],
      'today': [
        for (final s in slots)
          {'name': s.def.label, 'time': s.timeMachine, 'state': s.state.name},
      ],
    });
  }

  /// The stored med [addMedication] adds [name] onto, if any.
  static Future<MedDef?> existingMed(Database db, String name) async {
    final key = MedDb.keyFor(name);
    // By label too: a med saved before the key kept non-ASCII letters has an
    // older key ("Grüner Tee" was custom_gr_ner_tee), and must still be the
    // one added to rather than duplicated.
    return (await MedDb.defs(db, activeOnly: false))
        .where((d) =>
            d.key == key ||
            d.label.trim().toLowerCase() == name.trim().toLowerCase())
        .firstOrNull;
  }

  /// Add (or replace) a medication schedule.
  ///
  /// [weekdays] are `DateTime.weekday` values, 1 = Monday. They are REQUIRED in
  /// spirit and default to every day only because that is what most schedules
  /// are — the user can change them on the Wellness screen, which is the
  /// precondition this tool waited on: an AI that writes a schedule the person
  /// cannot correct is worse than no tool at all.
  static Future<String> addMedication(
    Database db,
    Map<String, dynamic> a,
  ) async {
    final name = str(a['name']);
    if (name.isEmpty) throw CoachActionError('A medication needs a name.');
    final minute = minuteOfDay(a['time']);
    final days = medicationWeekdays(a['weekdays'] as List?);
    final dose = amount(a, 'dose_value');
    var key = MedDb.keyFor(name);
    // ADD, not replace. `putDef` writes the whole row, so building a fresh
    // MedDef here meant a second "add paracetamol at 22:00" silently deleted
    // the 08:00 and 14:00 doses already on it — and blanked the dose, unit,
    // kind and note whenever the model did not resend them. An assistant that
    // destroys a medication schedule as a side effect of adding to it is worse
    // than one with no tool at all.
    // By label too: a med saved before the key kept non-ASCII letters has an
    // older key ("Grüner Tee" was custom_gr_ner_tee), and must still be the
    // one added to rather than duplicated.
    final existing = await existingMed(db, name);
    key = existing?.key ?? key;
    final slot = MedSchedule(
      minute,
      days,
      // A time the user muted stays muted.
      remind: existing?.schedule
              .where((e) => e.minuteOfDay == minute)
              .firstOrNull
              ?.remind ??
          true,
    );
    // Same time of day twice is one entry, with the newer day-set winning —
    // that is how a person edits which days a dose falls on.
    final schedule = MedDb.scheduleWith(existing, slot);
    await MedDb.putDef(
      db,
      MedDef(
        key: key,
        // Matched by key or by label in any case: the stored name stays.
        label: existing?.label ?? name,
        doseValue: dose ?? existing?.doseValue,
        doseUnit: str(a['dose_unit']).isEmpty
            ? (existing?.doseUnit ?? '')
            : str(a['dose_unit']),
        kind: str(a['kind']).isEmpty
            ? (existing?.kind ?? 'medication')
            : (str(a['kind']) == 'supplement' ? 'supplement' : 'medication'),
        schedule: schedule,
        note: existing?.note ?? '',
        // Adding a dose means the person takes it again. A paused med kept
        // paused would save, confirm, and never show up anywhere.
        active: true,
        createdAt: existing?.createdAt,
      ),
    );
    return jsonEncode({
      'saved': true,
      'name': existing?.label ?? name,
      'weekdays': days,
    });
  }

  /// The weekday set [addMedication] saves for [raw] (`DateTime.weekday`,
  /// 1 = Monday): rounded, out-of-range dropped, deduplicated, sorted — and
  /// every day when nothing valid is left. Confirmations describe THIS, so
  /// the user approves the schedule that is actually written.
  static List<int> medicationWeekdays(List? raw) {
    final days = <int>{
      for (final d in raw ?? const [])
        if (num_(d) != null) num_(d)!.round(),
    }..removeWhere((d) => d < 1 || d > 7);
    return days.isEmpty ? const [1, 2, 3, 4, 5, 6, 7] : (days.toList()..sort());
  }

  /// Record what happened to one scheduled dose.
  ///
  /// `skipped` and `not_taken` are different facts and both are storable — the
  /// distinction the store was built for and the UI could not enter until now.
  static Future<String> markMedication(
    Database db,
    Map<String, dynamic> a,
  ) async {
    final s = await doseSlot(db, a);
    final def = s.def, d = s.date, slot = s.slot;
    final state = str(a['state']).toLowerCase();
    if (!const ['taken', 'skipped', 'not_taken'].contains(state)) {
      throw CoachActionError('State must be taken, skipped or not_taken.');
    }
    await MedDb.mark(
      db,
      medKey: def.key,
      date: d,
      slotMin: slot,
      taken: state == 'taken',
      skipped: state == 'skipped',
    );
    return jsonEncode({
      'saved': true,
      'name': def.label,
      'date': d,
      'state': state,
    });
  }

  static String clock(int minute) =>
      '${(minute ~/ 60).toString().padLeft(2, '0')}:'
      '${(minute % 60).toString().padLeft(2, '0')}';

  /// Which scheduled dose a mark lands on. Resolved before the confirmation
  /// too, so the user approves the slot that is written. With several doses
  /// that day and no time given it refuses rather than picking one.
  static Future<({MedDef def, String date, int slot})> doseSlot(
    Database db,
    Map<String, dynamic> a,
  ) async {
    final name = str(a['name']);
    final defs = await MedDb.defs(db);
    MedDef? def;
    for (final x in defs) {
      if (x.label.toLowerCase() == name.toLowerCase()) def = x;
    }
    if (def == null) {
      throw CoachActionError(
        'No medication called "$name". Known: '
        '${defs.map((d) => d.label).join(', ')}.',
      );
    }
    final d = day(a['date']);
    // Doses are keyed by the SCHEDULED minute; a row at any other minute is
    // never read back, so the slot must be one this day actually has.
    final weekday =
        DateTime.fromMillisecondsSinceEpoch(epochOf(d, 0) * 1000);
    final onDay = [
      for (final s in def.schedule)
        if (s.onDay(weekday)) s,
    ];
    final slots = [for (final s in onDay) s.minuteOfDay]..sort();
    if (slots.isEmpty) {
      throw CoachActionError('"$name" has no scheduled dose on $d.');
    }
    final scheduled = slots.map(clock).join(', ');
    final recorded = (await MedDb.dosesForDay(db, d))[def.key];
    // With no time given, a time added after that day is not a candidate,
    // unless a dose was recorded at it.
    final then = [
      for (final s in onDay)
        if (s.since == null ||
            recorded?[s.minuteOfDay]?['taken_ts'] != null ||
            recorded?[s.minuteOfDay]?['skipped'] == 1 ||
            dayLabelOf(DateTime.fromMillisecondsSinceEpoch(s.since!))
                    .compareTo(d) <=
                0)
          s.minuteOfDay,
    ]..sort();
    final candidates = then.isEmpty ? slots : then;
    if (str(a['time']).isEmpty && candidates.length > 1) {
      throw CoachActionError(
        '"$name" has more than one dose on $d: '
        '${candidates.map(clock).join(', ')}. Ask the user which '
        'one and pass it as time.',
      );
    }
    final slot =
        str(a['time']).isEmpty ? candidates.first : minuteOfDay(a['time']);
    if (!slots.contains(slot)) {
      throw CoachActionError(
        '"$name" has no dose scheduled at ${str(a['time'])} on $d. Scheduled: '
        '$scheduled. Pass the scheduled slot time, not the time it was taken.',
      );
    }
    return (def: def, date: d, slot: slot);
  }
}
