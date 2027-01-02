// The activity summary — eight archetypes, eight centres of gravity.
//
// The rule the whole file exists to enforce: a strength session is NOT a run
// with the map removed. A run is a route coloured by pace; a hike is an
// elevation profile; a swim is a lap ladder; HIIT is an interval ladder; a
// match is heart rate and hard minutes. Same grammar — same cards, same type,
// same spacing — different defining object.
//
// A lift is the exception that proves it: it has NO defining visual object,
// because nothing here measures one. The muscle map that used to hold the
// slot was a static exercise→group table times the volume the user typed,
// painted onto a body — a picture that looks measured and is not.
//
// [ActivityResult] is the seam. Everything on screen comes out of it, every
// field is nullable or empty by default, and an absent field renders a
// StatusCard rather than a zero. That is not politeness: `sessions` has no
// distance, no lap and no set columns of its own, so several of these fields
// come from elsewhere (`workout_route`, `strength_set`) or not at all, and the
// screen has to be honest about it without falling apart.

import '../../l10n/display_text.dart';
import '../../state/vitals_only.dart';
import '../../state/locale_controller.dart';
import 'package:http/http.dart' show ClientException;
import 'package:intl/intl.dart';
import '../../l10n/date_text.dart';
import '../../l10n/decimal_text.dart';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:provider/provider.dart';

import '../../data/db.dart';
import 'routine_sheet.dart';
import 'routines.dart';
import 'dart:async' show TimeoutException, unawaited;
import 'dart:convert' show utf8;
import 'dart:io' show IOException;
import 'dart:typed_data' show Uint8List;

import 'package:file_picker/file_picker.dart';
import '../../data/day_label.dart' show dayLabelOf;
import '../../gps/gpx_export.dart';
import '../../health/health_export.dart' show HealthExporter;
import '../../integrations/intervals_icu.dart';
import '../../integrations/tcx.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/clock_format.dart' show formatClockOf;
import '../../state/prefs.dart';
import '../../state/units_controller.dart';
import '../charts.dart';
import '../grammar.dart';
import '../paint_activity.dart';
import '../profile/profile.dart';
import '../screens/coach.dart' show AskCoachRow;
import '../screens/detail_load.dart'
    show About, DetailLoad, LoadCause, SectionValue;
import '../screens/home_screen.dart' show unitsOf;
import '../screens/log_workout.dart' show appOf, bumpInsights;
import '../theme.dart';
import 'catalogue.dart';
import '../../gps/route_models.dart' show WorkoutRoute;
import '../skeleton/shown.dart' show Fast;
import 'conditions.dart';
import 'critical_speed_read.dart';
import 'live.dart' show counterButton;
import 'picker.dart';
// The share card and this screen describe the same session, so they draw its
// stats with the same widget and split its values with the same function.
// poster.dart imports this file back for [ActivityResult]; that is the seam,
// not a layering mistake.
import 'poster.dart' show PosterStatRow, posterStatIcon, splitStatUnit;
import 'share.dart';
import 'strength_progress.dart' show ExerciseProgressScreen;
import 'tiles.dart' show workoutMapOn;

/// The defining visual object of an activity. Everything else supports it.
///
/// There is no `power`. Cycling power is watts at the crank, and nothing in
/// this stack measures them: no power meter is paired, no opcode carries them,
/// and a wrist cannot infer them. The indoor machines that used to claim the
/// archetype (bike, treadmill, elliptical, stair climber) are [basic] — their
/// defining object is the heart-rate trace, which is measured.
enum Arch { route, strength, interval, flow, laps, journey, match, basic }

const _sports = {
  'Football', 'Basketball', 'Cricket', 'Tennis', 'Badminton', 'Table tennis',
  'Squash', 'Padel', 'Pickleball', 'Volleyball', 'Hockey', 'Baseball',
  'Rugby', 'Boxing', 'Martial arts', 'Wrestling',
};
// Only swimming. Rowing has no pool length and no stroke, and a laps × pool
// figure for it is an invented distance; with no GPS it is a heart-rate
// session like the indoor machines.
const _laps = {'Swimming'};
const _journey = {
  'Hiking', 'Trail running', 'Mountain biking', 'Skiing', 'Snowboarding',
};

/// MT-08 — deliberate heat and cold. Not an archetype: both are
/// `Track.stillness`, so both land on [Arch.flow], and what they need is a
/// different defining object inside it rather than an eighth centre of
/// gravity. The reason they need one is physiological — **cold exposure causes
/// peripheral vasoconstriction, which is exactly when wrist reflectance PPG
/// has nothing to measure** — so a plunge whose card says the sensor could not
/// find a pulse is the correct outcome, not a failure state to design around.
const thermalActivities = {'Sauna', 'Cold plunge'};

/// Name first, then track. The named sets are the activities whose defining
/// object is not what their tracking mode would suggest — a hike is tracked by
/// distance but is *about* the climb, and swimming is tracked by distance but
/// is *about* the lap.
Arch archOf(Activity a) {
  if (_journey.contains(a.name)) return Arch.journey;
  if (_laps.contains(a.name)) return Arch.laps;
  if (_sports.contains(a.name)) return Arch.match;
  return switch (a.track) {
    Track.sets => Arch.strength,
    Track.interval => Arch.interval,
    Track.stillness => Arch.flow,
    Track.distance => a.gps ? Arch.route : Arch.basic,
    Track.duration => Arch.basic,
  };
}

String archLabel(Arch a) => switch (a) {
      Arch.route => 'Route',
      Arch.strength => 'Sets and load',
      Arch.interval => 'Intervals',
      Arch.flow => 'Flow',
      Arch.laps => 'Laps',
      Arch.journey => 'Elevation',
      Arch.match => 'Effort',
      Arch.basic => 'Session',
    };

// ── THE RECORD ─────────────────────────────────────────────────────────────

/// One logged set. `loadKg` is nullable and that is load-bearing: a bodyweight
/// pull-up stored as 0 kg makes session volume report zero for a real session
/// (UI_WIRING §5.4).
class LoggedSet {
  final String exerciseKey;

  /// 0 for a hold, which has seconds instead ([holdSec]).
  final int reps;
  final double? loadKg;
  final int? rpe;
  final int? restSec;
  final int? holdSec;
  final String note;
  final DateTime at;

  const LoggedSet(this.exerciseKey, this.reps,
      {this.loadKg,
      this.rpe,
      this.restSec,
      this.holdSec,
      this.note = '',
      required this.at});

  LoggedSet copyWith({
    String? exerciseKey,
    int? reps,
    double? loadKg,
    bool clearLoadKg = false,
    int? rpe,
    bool clearRpe = false,
    int? restSec,
    int? holdSec,
    String? note,
    DateTime? at,
  }) =>
      LoggedSet(
        exerciseKey ?? this.exerciseKey,
        reps ?? this.reps,
        loadKg: clearLoadKg ? null : (loadKg ?? this.loadKg),
        rpe: clearRpe ? null : (rpe ?? this.rpe),
        restSec: restSec ?? this.restSec,
        holdSec: holdSec ?? this.holdSec,
        note: note ?? this.note,
        at: at ?? this.at,
      );

  bool get isHold => (holdSec ?? 0) > 0;

  /// Volume for this set, or null when the load was never recorded or the set
  /// is a hold: a time has no reps to multiply.
  double? get volume => loadKg == null || isHold ? null : loadKg! * reps;
}

/// A strength session's sets, in log order.
class StrengthLog {
  final List<LoggedSet> sets;
  const StrengthLog(this.sets);

  static const empty = StrengthLog([]);

  bool get isEmpty => sets.isEmpty;
  int get setCount => sets.length;
  int get repCount => sets.fold(0, (a, s) => a + s.reps);
  List<String> get exercises {
    final seen = <String>[];
    for (final s in sets) {
      if (!seen.contains(s.exerciseKey)) seen.add(s.exerciseKey);
    }
    return seen;
  }

  /// Σ load × reps over the sets that HAVE a load. Null when none of them do —
  /// a bodyweight-only session has a real volume nobody measured.
  double? get volumeKg {
    var total = 0.0;
    var any = false;
    for (final s in sets) {
      final v = s.volume;
      if (v == null) continue;
      total += v;
      any = true;
    }
    return any ? total : null;
  }

  /// Whether any set was logged without a load — the total is then a floor,
  /// not a total, and the screen says so.
  bool get hasUnloadedSets => sets.any((s) => s.loadKg == null && !s.isHold);

  /// Heaviest set by load, ties broken by reps. Null when nothing was loaded.
  /// Holds stay out: 20 kg held is not 20 kg lifted.
  LoggedSet? get topSet {
    LoggedSet? best;
    for (final s in sets) {
      if (s.loadKg == null || s.isHold) continue;
      if (best == null ||
          s.loadKg! > best.loadKg! ||
          (s.loadKg == best.loadKg && s.reps > best.reps)) {
        best = s;
      }
    }
    return best;
  }

  List<LoggedSet> forExercise(String key) =>
      [for (final s in sets) if (s.exerciseKey == key) s];
}

/// Convert logged strength sets to database rows for storage.
List<Map<String, Object?>> strengthSetsToRows(List<LoggedSet> sets) {
  final perExercise = <String, int>{};
  return [
    for (final s in sets)
      {
        'exercise_key': s.exerciseKey,
        'set_index':
            perExercise[s.exerciseKey] = (perExercise[s.exerciseKey] ?? 0) + 1,
        'reps': s.isHold ? null : s.reps,
        'load_kg': s.loadKg,
        'rpe': s.rpe,
        'rest_sec': s.restSec,
        'hold_sec': s.holdSec,
        'note': s.note,
        'at_ts': s.at.millisecondsSinceEpoch ~/ 1000,
      },
  ];
}

class EditSetResult {
  final double? loadKg;
  final int reps;

  /// Seconds, for a hold.
  final int? holdSec;
  final int? rpe;
  final bool deleted;

  const EditSetResult({
    this.loadKg,
    required this.reps,
    this.holdSec,
    this.rpe,
    this.deleted = false,
  });
  const EditSetResult.delete()
      : loadKg = null,
        reps = 0,
        holdSec = null,
        rpe = null,
        deleted = true;
}

String formatStrengthWeight(double v, [UnitsController? u]) {
  final displayVal = u != null ? u.weightValue(v) : v;
  final rounded = double.parse(displayVal.toStringAsFixed(2));
  if (rounded == rounded.roundToDouble()) {
    return '${rounded.round()}';
  }
  return displayFixed(
      rounded, rounded.toStringAsFixed(2).endsWith('0') ? 1 : 2);
}

const kMaxStrengthKg = 500.0;
const kMaxStrengthLb = 1100.0;
const kMaxStrengthReps = 200;

/// An hour, so a hold left running by accident cannot become a record of days.
const kMaxHoldSec = 3600;

String holdRangeText(BuildContext c) =>
    AppLocalizations.of(c)?.strengthHoldRange ?? 'Must be 1–3600 seconds';

String holdUnit(BuildContext c) =>
    AppLocalizations.of(c)?.strengthHoldUnit ?? 's';

/// "45 s".
String holdText(BuildContext c, int seconds) => '$seconds ${holdUnit(c)}';

/// Cap on a set's load, in the user's display unit.
bool strengthLoadInRange(double kg, UnitsController? u) {
  final imperial = u?.isImperial ?? false;
  return kg >= 0 &&
      (imperial ? u!.weightValue(kg) <= kMaxStrengthLb + 1e-6 : kg <= kMaxStrengthKg);
}

String strengthLoadRangeText(BuildContext c, UnitsController? u) => uiText(
    c, (u?.isImperial ?? false) ? 'Must be 0–1100 lb' : 'Must be 0–500 kg');

/// Imperial loads show and step on half-pound increments.
double roundLbHalf(double lb) => (lb * 2).roundToDouble() / 2;

/// A set's load with its unit. Null [u] (a golden) is metric.
String loadText(BuildContext c, double v, UnitsController? u) {
  if (u == null || !u.isImperial) {
    return '${formatStrengthWeight(v, u)} ${uiText(c, 'kg')}';
  }
  // Same half-pound steps the logger and the live list use.
  final lb = roundLbHalf(u.weightValue(v));
  final n = lb == lb.roundToDouble()
      ? '${lb.round()}'
      : displayFixed(lb, 1);
  return '$n ${uiText(c, u.weightUnit)}';
}

/// One stepper press on a load in kg, clamped to the cap. Imperial steps in
/// whole display-unit increments (re-derived from the stored kg each time), so
/// repeated 5 lb presses land on 135, 140, 145 rather than drifting.
double stepStrengthLoad(double kg, double deltaKg, UnitsController? u) {
  if (deltaKg == 0) return kg;
  if (u != null && u.isImperial) {
    final lb = roundLbHalf(u.weightValue(kg));
    final next = (lb + (deltaKg > 0 ? 5.0 : -5.0)).clamp(0.0, kMaxStrengthLb);
    return u.weightToKg(next.toString()) ?? kg;
  }
  return double.parse((kg + deltaKg).clamp(0.0, kMaxStrengthKg).toStringAsFixed(2));
}

/// "35 lb" / "16 kg" — a carried weight in the reader's unit.
String carriedWeightText(double kg, UnitsController? u) =>
    '${formatStrengthWeight(kg, u)} ${u?.weightUnit ?? 'kg'}';

/// One row: the weight carried, with a minus and a plus. [kg] null or zero
/// reads as a dash, because a weight nobody entered is not a weight of zero.
///
/// ponytail: a stepper, not a typed field. It moves in the strength log's own
/// steps ([stepStrengthLoad]: 5 lb, or 2.5 kg) and stops at that log's cap, so
/// a pack weighed to the odd pound cannot be entered. Swap in a typed field
/// when someone needs one.
Widget carriedWeightStepper(P p, AppLocalizations? l, double? kg,
    UnitsController? u, void Function(double deltaKg) onStep) {
  final label = l?.activityPackWeight ?? 'Pack weight';
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: S.x3),
    child: Row(children: [
      Icon(LucideIcons.backpack, size: 17, color: p.ink2),
      const SizedBox(width: S.x3),
      Expanded(child: Text(label, style: F.body.copyWith(color: p.ink))),
      counterButton(p, LucideIcons.minus, p.ink2,
          l?.activityLiveDecrease(label) ?? '$label down', () => onStep(-2.5),
          size: 32),
      SizedBox(
          width: 76,
          child: Text(
              kg == null || kg <= 0 ? '—' : carriedWeightText(kg, u),
              textAlign: TextAlign.center,
              style: F.body.copyWith(color: p.ink))),
      counterButton(p, LucideIcons.plus, p.ink,
          l?.activityLiveIncrease(label) ?? '$label up', () => onStep(2.5),
          size: 32),
    ]),
  );
}

/// The longest distance the field takes: far past any one session, and short
/// of what a slipped decimal point produces.
const kMaxEnteredDistanceM = 200000.0;

/// What was typed for a machine's distance, in metres. Zero for an empty
/// field, which clears it; null for text that is not a distance.
double? parseEnteredDistance(String text, UnitsController? u) {
  if (text.trim().isEmpty) return 0;
  final v = parseTypedNumber(text);
  if (v == null || v <= 0) return null;
  final m = v * (u?.distanceUnitMeters ?? 1000);
  return m <= kMaxEnteredDistanceM ? m : null;
}

Future<bool> confirmDeleteSet(BuildContext context) async {
  final p = P.of(context);
  return await showDialog<bool>(
        context: context,
        animationStyle: sheetMotion(context),
        builder: (c) => AlertDialog(
          backgroundColor: p.card,
          title: Text(uiText(context, 'Delete set'),
              style: F.head.copyWith(color: p.ink)),
          content: Text(uiText(context, 'Delete this set?'),
              style: F.body.copyWith(color: p.ink2)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(c).pop(false),
              child: Text(AppLocalizations.of(context)?.actionCancel ?? 'Cancel',
                  style: F.body.copyWith(color: p.ink2)),
            ),
            TextButton(
              onPressed: () => Navigator.of(c).pop(true),
              child: Text(uiText(context, 'Delete'),
                  style: F.body.copyWith(
                      color: p.on(C.red), fontWeight: FontWeight.w600)),
            ),
          ],
        ),
      ) ??
      false;
}

Future<EditSetResult?> showEditSetDialog(
  BuildContext context, {
  required LoggedSet set,
  required int setIndex,
  UnitsController? units,
}) async {
  final p = P.of(context);
  final l = AppLocalizations.of(context);
  final unitLabel = units?.weightUnit ?? 'kg';

  var isBodyweight = set.loadKg == null;
  final initialWeightText =
      set.loadKg != null ? formatStrengthWeight(set.loadKg!, units) : '';
  final weightCtrl = TextEditingController(text: initialWeightText);
  final repsCtrl = TextEditingController(
      text: '${set.isHold ? set.holdSec : set.reps}');
  int? selectedRpe = set.rpe;
  String? weightError;
  String? repsError;

  final result = await showDialog<EditSetResult>(
    context: context,
    animationStyle: sheetMotion(context),
    builder: (dc) => StatefulBuilder(
      builder: (ctx, setDialogState) {
        void submit() {
          setDialogState(() {
            weightError = null;
            repsError = null;
          });

          double? parsedKg;
          if (!isBodyweight) {
            final wText = weightCtrl.text.trim();
            if (wText.isEmpty) {
              setDialogState(
                  () => weightError = uiText(context, 'Enter a value'));
              return;
            }
            if (set.loadKg != null && wText == initialWeightText) {
              parsedKg = set.loadKg;
            } else {
              parsedKg = units != null
                  ? units.weightToKg(wText)
                  : parseTypedNumber(wText);
            }
            if (parsedKg == null) {
              setDialogState(
                  () => weightError = uiText(context, 'Invalid number'));
              return;
            }
            if (!strengthLoadInRange(parsedKg, units)) {
              setDialogState(
                  () => weightError = strengthLoadRangeText(context, units));
              return;
            }
          }

          final rText = repsCtrl.text.trim();
          final parsedReps = int.tryParse(rText);
          if (parsedReps == null ||
              parsedReps < 1 ||
              parsedReps > (set.isHold ? kMaxHoldSec : kMaxStrengthReps)) {
            setDialogState(() => repsError = set.isHold
                ? holdRangeText(context)
                : uiText(context, 'Must be 1–200 reps'));
            return;
          }

          Navigator.of(dc).pop(EditSetResult(
            // nothing added to the body is a bodyweight set
            loadKg: isBodyweight ||
                    (parsedKg == 0 && isAddedLoad(set.exerciseKey))
                ? null
                : parsedKg,
            reps: set.isHold ? 0 : parsedReps,
            holdSec: set.isHold ? parsedReps : null,
            rpe: selectedRpe,
          ));
        }

        return AlertDialog(
          backgroundColor: p.card,
          title: Text(
            uiText(context, 'Edit set'),
            style: F.head.copyWith(color: p.ink),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!isBodyweight) ...[
                  TextField(
                    controller: weightCtrl,
                    autofocus: true,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    style: F.body.copyWith(color: p.ink),
                    cursorColor: p.on(C.purple),
                    decoration: InputDecoration(
                      labelText:
                          '${l?.activityLiveWeightLabel ?? 'Weight'} ($unitLabel)',
                      labelStyle: F.over.copyWith(color: p.ink3),
                      suffixText: unitLabel,
                      suffixStyle: F.body.copyWith(color: p.ink3),
                      errorText: weightError,
                      enabledBorder: UnderlineInputBorder(
                        borderSide: BorderSide(color: p.line),
                      ),
                      focusedBorder: UnderlineInputBorder(
                        borderSide: BorderSide(color: p.on(C.purple)),
                      ),
                    ),
                    onSubmitted: (_) => submit(),
                  ),
                  const SizedBox(height: S.x3),
                ],
                Semantics(
                  checked: isBodyweight,
                  enabled: true, // iOS dims a checkbox that leaves this out
                  child: Pressable(
                  onTap: () {
                    setDialogState(() {
                      isBodyweight = !isBodyweight;
                      weightError = null;
                      if (!isBodyweight &&
                          weightCtrl.text.isEmpty &&
                          set.loadKg != null) {
                        weightCtrl.text =
                            formatStrengthWeight(set.loadKg!, units);
                      }
                    });
                  },
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        isBodyweight
                            ? LucideIcons.checkSquare
                            : LucideIcons.square,
                        size: 16,
                        color: isBodyweight ? p.on(C.purple) : p.ink3,
                      ),
                      const SizedBox(width: S.x2),
                      Text(
                        uiText(context, 'Bodyweight'),
                        style: F.body.copyWith(
                          color: isBodyweight ? p.ink : p.ink2,
                        ),
                      ),
                    ],
                  ),
                )),
                const SizedBox(height: S.x4),
                TextField(
                  controller: repsCtrl,
                  keyboardType: TextInputType.number,
                  style: F.body.copyWith(color: p.ink),
                  cursorColor: p.on(C.purple),
                  decoration: InputDecoration(
                    labelText: set.isHold
                        ? (l?.activityLiveHoldLabel ?? 'HOLD')
                        : (l?.activityLiveRepsLabel ?? 'Reps'),
                    suffixText: set.isHold ? holdUnit(context) : null,
                    labelStyle: F.over.copyWith(color: p.ink3),
                    errorText: repsError,
                    enabledBorder: UnderlineInputBorder(
                      borderSide: BorderSide(color: p.line),
                    ),
                    focusedBorder: UnderlineInputBorder(
                      borderSide: BorderSide(color: p.on(C.purple)),
                    ),
                  ),
                  onSubmitted: (_) => submit(),
                ),
                const SizedBox(height: S.x4),
                Row(
                  children: [
                    Text(
                      l?.activityLiveEffortRpeHeader ?? 'Effort (RPE)',
                      style: F.cap.copyWith(color: p.ink3),
                    ),
                    const Spacer(),
                    if (selectedRpe != null)
                      Pressable(
                        onTap: () => setDialogState(() => selectedRpe = null),
                        child: Text(
                          l?.journalComposeClear ?? 'Clear',
                          style: F.cap.copyWith(color: p.ink3),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: S.x2),
                Row(
                  children: List.generate(5, (i) {
                    final v = i + 6;
                    final on = selectedRpe == v;
                    const cols = [C.green, C.teal, C.blue, C.orange, C.red];
                    return Expanded(
                      child: Semantics(
                        selected: on,
                        inMutuallyExclusiveGroup: true,
                        child: Pressable(
                        semanticLabel: 'RPE $v',
                        onTap: () => setDialogState(() {
                          selectedRpe = selectedRpe == v ? null : v;
                        }),
                        child: Container(
                          margin: EdgeInsets.only(right: i == 4 ? 0 : S.x2),
                          height: 38,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: on ? p.fill(cols[i]) : p.wash(cols[i]),
                            borderRadius: R.rMd,
                          ),
                          child: Text(
                            '$v',
                            style: F.head.copyWith(
                              color: on ? p.inkOnFill : p.on(cols[i]),
                            ),
                          ),
                        ),
                      )),
                    );
                  }),
                ),
              ],
            ),
          ),
          actions: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: S.x2,
              runSpacing: S.x2,
              children: [
                Pressable(
                  onTap: () async {
                    if (await confirmDeleteSet(ctx) && dc.mounted) {
                      Navigator.of(dc).pop(const EditSetResult.delete());
                    }
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: S.x2, vertical: S.x2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(LucideIcons.trash2, size: 16, color: p.on(C.red)),
                        const SizedBox(width: S.x1),
                        Text(
                          uiText(context, 'Delete'),
                          style: F.body.copyWith(color: p.on(C.red)),
                        ),
                      ],
                    ),
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(dc).pop(),
                      child: Text(
                        l?.actionCancel ?? 'Cancel',
                        style: F.body.copyWith(color: p.ink2),
                      ),
                    ),
                    TextButton(
                      onPressed: submit,
                      child: Text(
                        l?.actionSave ?? 'Save',
                        style: F.body.copyWith(
                          color: p.on(C.purple),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ],
        );
      },
    ),
  );

  // Controllers are not disposed: the dialog's exit animation still builds them.
  return result;
}

/// Rep-based 1RM equations hold up to about ten reps and drift apart above it
/// (LeSuer et al. 1997, J Strength Cond Res 11(4):211-213), so a set of thirty
/// never sets a 1RM record.
const kOneRepMaxReps = 10;

/// Epley 1RM estimate — ALWAYS an estimate, never shown without saying so.
/// Epley B. (1985), Poundage Chart. Boone's/Brzycki disagree by a few kg; at
/// six reps or fewer they are all within noise of each other.
///
/// Always in the unit of [LoggedSet.loadKg], the weight on the bar or belt. A
/// pull-up or dip lifts the body too, so for [wholeBodyLifts] the equation runs
/// on body weight plus load, as their 1RM is tested (Coyne et al. 2015,
/// "Reliability of pull up and dip maximal strength tests"), and [bodyKg] is
/// taken off again. Null without a body weight, and for the other bodyweight
/// lifts: the plate alone is not the load. Null above [kOneRepMaxReps] reps.
double? oneRepMax(LoggedSet? s, {double? bodyKg}) {
  final load = s?.loadKg;
  if (load == null || s!.reps < 1 || s.reps > kOneRepMaxReps) return null;
  final factor = 1 + s.reps / 30;
  final def = exerciseByKey(s.exerciseKey);
  if (def == null || !movesBody(def)) return load * factor;
  // 0 kg added is a bodyweight set, as in the progress screen.
  if (!wholeBodyLifts.contains(def.key) || load <= 0 || (bodyKg ?? 0) <= 0) {
    return null;
  }
  return (load + bodyKg!) * factor - bodyKg;
}

/// Whether a load on this lift comes on top of the body.
bool isAddedLoad(String exerciseKey) =>
    exerciseByKey(exerciseKey)?.bodyweight ?? false;

/// "+" before a load that comes on top of the body: "+20 kg" on a pull-up is
/// not a 20 kg pull-up.
String loadSign(String exerciseKey) => isAddedLoad(exerciseKey) ? '+' : '';

/// One HIIT round.
class IntervalRound {
  final int workSec, restSec;
  final int? avgHr;
  const IntervalRound(this.workSec, this.restSec, {this.avgHr});
}

/// One distance split. Named `KmSplit` because Flutter's animation library
/// already owns `Split`, and a screen importing both should not have to.
class KmSplit {
  /// Length in the unit it was cut at: km, or miles in
  /// [ActivityResult.splitsMi].
  final double km;
  final int sec;
  final int? avgHr;
  const KmSplit(this.km, this.sec, {this.avgHr});
}

/// Everything a finished session knows about itself. Absent means absent.
class ActivityResult {
  final Activity activity;
  final DateTime start;
  final Duration duration;
  final bool private;

  /// `sessions.id`, once the session is durably written. Null on a draft, on a
  /// session whose write threw, and in every fixture — and the RPE prompt is
  /// gated on it, because there is nowhere to put an answer without one.
  final String? sessionId;

  /// The app kept no session: the stop dropped it as under a minute with
  /// nothing typed (#1360). The live screen shows a notice, not a summary.
  final bool dropped;

  /// TS-09 — session RPE, 1–10. A SELF-REPORT and labelled as one wherever it
  /// is shown. Null means UNRATED, which is not a 0 and not a 7: the
  /// set-level picker's default of 7 is the garbage-data mechanism this field
  /// exists to avoid, so nothing here is ever pre-selected.
  final double? rpe;

  /// The weight carried, and the body weight on file when the session was
  /// banked (`sessions.load_kg` / `body_kg`). Both are the user's own numbers
  /// and nothing measures either one: null means it was never entered. Read
  /// [carriedKg], not [loadKg] — the activity gate lives there.
  final double? loadKg, bodyKg;

  /// A distance the user read off a machine (`sessions.entered_distance_m`),
  /// in km. NOT [distanceKm]: that one is measured from a route, and every
  /// reader of it says so. Read [machineKm], not this.
  final double? enteredKm;

  // measured by the band / phone
  final int? avgHr, maxHr, calories;

  /// Heart-rate recovery: the bpm drop over the 60 s after the session ended.
  /// Backfilled into `sessions.hrr_bpm` during derivation and served on every
  /// session row — 11 of 14 sessions on the real export carry one, and nothing
  /// read it. Null is UNMEASURED (no trace over the minute after, or a session
  /// that ended into another one), never a zero drop.
  final int? hrr60;

  /// Submax VO2max estimate (ml/kg/min) — backfilled from one completed km
  /// route split, or a few consecutive steady ones (real pace + real HR held together for the bout, extrapolated
  /// via %HRR — see `sessions.vo2max_estimate`). Not the old age/RHR-ratio
  /// number: null on almost every session, including every indoor one, and
  /// that absence is the honest answer, not a gap to fill with a guess.
  final double? vo2max;

  /// The user's critical speed (m/s) as of this run, read from their stored
  /// GPS runs after the summary opens. Null on anything but a run with a
  /// route, and when those runs do not support an estimate.
  final double? criticalSpeedMps;
  final double? strain;
  // Per-MINUTE mean heart rate, live (`LiveWorkoutState.perMinuteHr`) and
  // stored (`getWorkout()['hr']`) alike. Nothing on this screen has ever been
  // per-second, whatever the copy used to say.
  /// DENSE — one slot per minute of the session, `null` where the band
  /// recorded nothing. A compacted curve under an axis labelled `Start …
  /// duration` draws a dropout as though it had been measured.
  final List<double?> hr;
  final List<double> zoneMinutes; // five, Z1..Z5

  /// WHICH anchors [zoneMinutes] was binned against — `karvonen` · `observed` ·
  /// `tanaka`, the stamp `trainingZones` puts on the set — and the ceiling that
  /// set is 100 % of.
  ///
  /// Carried rather than re-derived so this card cannot describe the split it
  /// is drawing as coming from anchors it did not use. Null while the split has
  /// not been enriched (the history row, a preview): the footnote then says the
  /// estimate, which is the claim that needs no ceiling to back it.
  final String? zoneSource;
  final num? zoneMaxHr;

  /// The five lower edges, in bpm, of the set [zoneMinutes] was binned with.
  /// Null under the same rule as [zoneSource]: no edges unless they are the
  /// ones these minutes were cut at.
  final List<num>? zoneLowerBpm;

  /// Steps the strap's own 100 Hz pedometer counted over this session —
  /// `AppState.workoutStepsMeasured` while it runs, `sessions.steps` once it is
  /// banked. That column has exactly one producer (an import and a hand-logged
  /// session write it null on purpose), so this number has one provenance.
  ///
  /// NULL IS UNMEASURED, and it is the common case: no live link, the raw
  /// stream suppressed by the standard-HR fallback, a session logged by hand,
  /// or an activity the counter is not allowed to count. Never a 0 standing in
  /// for any of those — that is issue #183, a mile walked under '0 STEPS'.
  ///
  /// Read [stepsCounted], not this. The gait gate lives there.
  final int? steps;

  /// How much of the session window the stored trace actually covers, 0–100.
  /// 1 Hz means one sample a second, so the banked sample count against the
  /// window length is the honest coverage of everything drawn off it. Null on a
  /// live session (nothing has been banked yet) and on any session scored
  /// before the trace column existed.
  final int? traceCoveragePct;

  // route / journey
  final List<Offset> route; // normalised 0…1
  /// The SAME points in degrees, in the same order — kept alongside [route]
  /// rather than instead of it because the painters want a unit box and a
  /// basemap wants the globe. Empty when the session had no GPS.
  final List<(double lat, double lng)> geo;
  final List<double>? routePace; // per-point 0…1, colours the route
  /// Per-point heart rate, 0…1 across the range of the samples fetched for this route. The route
  /// card can colour the line by it instead of by pace. Null without HR.
  final List<double>? routeEffort;
  final double? distanceKm;
  final List<double> elevationM;
  final double? gainM, lossM;
  final List<KmSplit> splits;

  /// The same route cut at each mile, for a reader on miles.
  final List<KmSplit> splitsMi;

  // strength
  final StrengthLog strength;

  // laps — seconds per lap, in order. The bar chart's relative speeds are
  // derived from these rather than stored beside them: two fields for one
  // measurement is how a chart ends up disagreeing with its own axis.
  final List<int> lapSecs;
  final int? poolLengthM;
  final String? stroke;

  // intervals
  final List<IntervalRound> rounds;

  // flow
  final List<String> poses;
  final double? breathsPerMin;

  // match
  final List<(int, int)> gameScore;

  const ActivityResult(
    this.activity, {
    required this.start,
    required this.duration,
    this.private = false,
    this.sessionId,
    this.dropped = false,
    this.rpe,
    this.loadKg,
    this.bodyKg,
    this.enteredKm,
    this.avgHr,
    this.maxHr,
    this.hrr60,
    this.vo2max,
    this.criticalSpeedMps,
    this.calories,
    this.strain,
    this.hr = const [],
    this.zoneMinutes = const [],
    this.zoneSource,
    this.zoneMaxHr,
    this.zoneLowerBpm,
    this.steps,
    this.traceCoveragePct,
    this.route = const [],
    this.geo = const [],
    this.routePace,
    this.routeEffort,
    this.distanceKm,
    this.elevationM = const [],
    this.gainM,
    this.lossM,
    this.splits = const [],
    this.splitsMi = const [],
    this.strength = StrengthLog.empty,
    this.lapSecs = const [],
    this.poolLengthM,
    this.stroke,
    this.rounds = const [],
    this.poses = const [],
    this.breathsPerMin,
    this.gameScore = const [],
  });

  /// A copy carrying the things a session can only learn after it ends — the
  /// recorded route above all. Every field defaults to `this`, so enrichment
  /// can never silently drop the sets or the score the user typed.
  ActivityResult copyWith({
    Duration? duration,
    int? steps,
    String? sessionId,
    bool? dropped,
    double? rpe,
    double? loadKg,
    double? bodyKg,
    double? enteredKm,
    int? avgHr,
    int? maxHr,
    int? hrr60,
    double? vo2max,
    double? criticalSpeedMps,
    List<double?>? hr,
    List<double>? zoneMinutes,
    String? zoneSource,
    num? zoneMaxHr,
    List<num>? zoneLowerBpm,
    int? traceCoveragePct,
    List<Offset>? route,
    List<(double lat, double lng)>? geo,
    List<double>? routePace,
    List<double>? routeEffort,
    double? distanceKm,
    List<double>? elevationM,
    double? gainM,
    double? lossM,
    List<KmSplit>? splits,
    List<KmSplit>? splitsMi,
    StrengthLog? strength,
    List<IntervalRound>? rounds,
  }) =>
      ActivityResult(
        activity,
        start: start,
        duration: duration ?? this.duration,
        private: private,
        sessionId: sessionId ?? this.sessionId,
        dropped: dropped ?? this.dropped,
        rpe: rpe ?? this.rpe,
        loadKg: loadKg ?? this.loadKg,
        bodyKg: bodyKg ?? this.bodyKg,
        enteredKm: enteredKm ?? this.enteredKm,
        avgHr: avgHr ?? this.avgHr,
        maxHr: maxHr ?? this.maxHr,
        hrr60: hrr60 ?? this.hrr60,
        vo2max: vo2max ?? this.vo2max,
        criticalSpeedMps: criticalSpeedMps ?? this.criticalSpeedMps,
        calories: calories,
        strain: strain,
        hr: hr ?? this.hr,
        zoneMinutes: zoneMinutes ?? this.zoneMinutes,
        zoneSource: zoneSource ?? this.zoneSource,
        zoneMaxHr: zoneMaxHr ?? this.zoneMaxHr,
        zoneLowerBpm: zoneLowerBpm ?? this.zoneLowerBpm,
        // Carried, never re-derived: every enrichment pass on this object goes
        // through here, and a field left off this list is a measurement the
        // detail screen silently loses the moment it opens.
        steps: steps ?? this.steps,
        traceCoveragePct: traceCoveragePct ?? this.traceCoveragePct,
        route: route ?? this.route,
        geo: geo ?? this.geo,
        routePace: routePace ?? this.routePace,
        routeEffort: routeEffort ?? this.routeEffort,
        distanceKm: distanceKm ?? this.distanceKm,
        elevationM: elevationM ?? this.elevationM,
        gainM: gainM ?? this.gainM,
        lossM: lossM ?? this.lossM,
        splits: splits ?? this.splits,
        splitsMi: splitsMi ?? this.splitsMi,
        strength: strength ?? this.strength,
        lapSecs: lapSecs,
        poolLengthM: poolLengthM,
        stroke: stroke,
        rounds: rounds ?? this.rounds,
        poses: poses,
        breathsPerMin: breathsPerMin,
        gameScore: gameScore,
      );

  Arch get arch => archOf(activity);

  /// [steps], but only for an activity the pedometer is allowed to count.
  ///
  /// The counter's own gate is on the session TYPE at ingest
  /// (`isGaitStepType`, `ble/live_step_runs.dart`) and it is not a nicety: on a
  /// free-living wrist the counter over-counts by up to +199.5%, and rowing,
  /// boxing and lifting are an hour of exactly the rhythmic arm work that does
  /// it. [Activity.gait] is that same law spelled in the catalogue — the two are
  /// pinned equal by `gait_step_types_test` — so a count banked under one type
  /// can never surface on a screen for another.
  int? get stepsCounted => activity.gait ? steps : null;

  /// [loadKg], but only for an activity that is about carrying weight, and
  /// only when one was entered. A zero is "not entered": the stepper on the
  /// summary steps back down to it, and [copyWith] cannot set a null.
  double? get carriedKg =>
      loadCarried.contains(activity.name) && (loadKg ?? 0) > 0 ? loadKg : null;

  /// [enteredKm], for an activity whose machine shows a distance, and only
  /// when one was typed. Zero is "cleared", under the rule [carriedKg] uses.
  double? get machineKm =>
      distanceEntered.contains(activity.name) && (enteredKm ?? 0) > 0
          ? enteredKm
          : null;

  /// The pack as a whole-number percentage of the body weight banked with this
  /// session. Null unless both were entered: there is no default body weight.
  int? get loadSharePct {
    final load = carriedKg, body = bodyKg;
    return load == null || body == null || body <= 0
        ? null
        : (100 * load / body).round();
  }

  /// Minutes above 80% of max heart rate — Z4 and Z5. Null when the session
  /// banked no zone split, because "0 hard minutes" and "nobody counted" are
  /// different sessions.
  double? get hardMinutes => zoneMinutes.length == 5
      ? zoneMinutes[3] + zoneMinutes[4]
      : null;

  /// `(minutes that carry a heart rate, minutes in the session)`.
  ///
  /// `(0, n)` is the band reading nothing for the whole session. On a cold
  /// plunge that is the EXPECTED reading and not an error — see [thermalActivities].
  (int, int) get hrMinutes {
    var have = 0;
    for (final v in hr) {
      if (v != null) have++;
    }
    return (have, hr.length);
  }

  /// Seconds per kilometre. Null without a distance — there is no pace
  /// without one, and a duration alone will not do.
  int? get paceSecPerKm => distanceKm == null || distanceKm! <= 0
      ? null
      : (duration.inSeconds / distanceKm!).round();

  int? get lapCount => lapSecs.isEmpty ? null : lapSecs.length;

  double? get swimMetres => poolLengthM == null || lapCount == null
      ? null
      : (poolLengthM! * lapCount!).toDouble();
}

// ── FORMATTING ─────────────────────────────────────────────────────────────

/// mm:ss, or h:mm:ss past the hour.
String clock(int seconds) {
  final s = seconds.abs();
  final m = (s ~/ 60) % 60, h = s ~/ 3600;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s % 60)}' : '${two(m)}:${two(s % 60)}';
}

String hms(Duration d) => clock(d.inSeconds);

/// Laps as rows in lap order, top to bottom: the lap number, a bar as long as
/// that lap's speed against the fastest, and the lap time. The fastest lap's
/// time is set bold, so the order on screen is always the order swum.
class LapRows extends StatelessWidget {
  final List<int> secs;
  final Color color;
  const LapRows(this.secs, this.color, {super.key});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final valid = [for (final t in secs) if (t > 0) t];
    final fastest = valid.isEmpty ? null : valid.reduce((a, b) => a < b ? a : b);
    return Column(children: [
      for (var i = 0; i < secs.length; i++)
        Padding(
          padding: EdgeInsets.only(top: i == 0 ? 0 : S.x2),
          child: MergeSemantics(
            child: Row(children: [
              Text(l?.activitySummaryLapLabel(i + 1) ?? 'Lap ${i + 1}',
                  style: F.cap.copyWith(color: p.ink2)),
              const SizedBox(width: S.x3),
              // The bar's percentage means nothing read aloud; the time does.
              Expanded(
                child: ExcludeSemantics(
                  child: PaceBar(
                      secs[i] <= 0 || fastest == null ? 0 : fastest / secs[i],
                      color),
                ),
              ),
              const SizedBox(width: S.x3),
              // Bold is invisible to a screen reader, so the fastest lap
              // says so in words.
              Text(clock(secs[i]),
                  semanticsLabel: fastest != null && secs[i] == fastest
                      ? (l?.activitySummaryLapFastest(clock(secs[i])) ??
                          '${clock(secs[i])}, fastest')
                      : null,
                  style: F.cap.copyWith(
                      color: p.ink,
                      fontWeight: fastest != null && secs[i] == fastest
                          ? FontWeight.w700
                          : FontWeight.w400)),
            ]),
          ),
        ),
    ]);
  }
}

/// 1 234 → "1,234". Thousands separators, because six-thousand-eight-hundred
/// and forty-two kilos should not read as a phone number.
String grouped(num v) => NumberFormat.decimalPattern(
  LocaleController.displayLanguageCode,
).format(v.round());

/// "120 m" / "394 ft" — an elevation in the reader's unit, grouped. Null [u]
/// (a golden) is metric, which is what the store holds.
String elevationText(double meters, UnitsController? u) =>
    '${grouped(u?.elevationValue(meters) ?? meters)} ${u?.elevationUnit ?? 'm'}';

/// "38.4 °C": the peak core temperature estimated from the session's heart
/// rate, or null when the curve is too thin for one.
String? coreTempText(ActivityResult r, UnitsController? u) {
  // The method was fitted on people exercising. A sauna, a cold plunge or
  // breathwork moves heart rate for other reasons, so there is no estimate.
  if (r.activity.track == Track.stillness) return null;
  // The curve is padded out to the session's length, and a long run of empty
  // minutes makes the estimate absent, so cut the padding off both ends.
  final from = r.hr.indexWhere((v) => v != null);
  if (from < 0) return null;
  final peak = ana
      .coreTemperatureFromHr(
          r.hr.sublist(from, r.hr.lastIndexWhere((v) => v != null) + 1))
      .value
      ?.peakC;
  return peak == null
      ? null
      : '${displayFixed(u?.tempValue(peak) ?? peak, 1)} ${u?.tempUnit ?? '°C'}';
}

/// "4:12 /km": critical speed as a pace, or null without one.
String? criticalSpeedText(ActivityResult r, UnitsController? u) {
  final mps = r.criticalSpeedMps;
  if (mps == null) return null;
  final pace = UnitsController.formatPace((u?.distanceUnitMeters ?? 1000) / mps);
  return pace == null ? null : '$pace /${u?.distanceUnit ?? 'km'}';
}

// ── THE SUPPORTING STATS ───────────────────────────────────────────────────

/// The glyph for a stat name.
///
/// [posterStatIcon] already owns every name a share card can offer; these are
/// the ones only a session screen prints, and everything else falls through to
/// it. One mapping, so `Pace` cannot end up with two marks.
IconData statIcon(String name) => switch (name) {
      'Reps' => LucideIcons.repeat2,
      'Rounds' => LucideIcons.repeat,
      'Poses' => LucideIcons.personStanding,
      'Breathing' => LucideIcons.wind,
      'Hard minutes' => LucideIcons.zap,
      'Strain' => LucideIcons.trendingUp,
      'Avg HR' => LucideIcons.heart,
      'Max HR' => LucideIcons.heartPulse,
      // A person, not an instrument — the one row on this card the band had
      // no part in.
      'Your rating' => LucideIcons.userRound,
      _ => posterStatIcon(name),
    };

/// The supporting numbers a finished session can honestly print, as
/// `(name, formatted value)` — the shape [shareStats] hands the share card, so
/// one session cannot describe itself two ways.
///
/// A stat with nothing behind it is DROPPED, never dashed. There is no cap:
/// the three-across strip this replaced could hold exactly three, so a lift's
/// calories and a run's strain were measured, banked, and then binned by a
/// layout. A column has room for the ones the session actually has.
///
/// The one the hero is already showing is dropped too — see [_heroStatName].
List<(String, String)> sessionStats(ActivityResult r, UnitsController? u) {
  final out = <(String, String)>[];
  final hero = _heroStatName(r);
  void add(String name, String? v) {
    if (v != null && name != hero) out.add((name, v));
  }

  final distanceUnit = u?.distanceUnit ?? 'km';
  final secPerKm = r.paceSecPerKm;
  final perUnit = u == null ? 1.0 : u.distanceUnitMeters / 1000;
  final pace = secPerKm == null
      ? null
      : UnitsController.formatPace(secPerKm * perUnit);

  add('Time', hms(r.duration));
  // An imported session without a route keeps the distance its app recorded.
  // [ActivityResult.machineKm] has its own card.
  final importedKm =
      r.distanceKm == null && r.machineKm == null ? r.enteredKm ?? 0 : 0.0;
  add(
      'Distance',
      importedKm <= 0
          ? null
          : '${displayFixed(u?.distanceValue(importedKm * 1000) ?? importedKm, 2)} $distanceUnit');
  switch (r.arch) {
    case Arch.route:
      add('Pace', pace == null ? null : '$pace /$distanceUnit');
    case Arch.strength:
      // Guarded like Arch.match below. 'SETS 0' and 'REPS 0' used to sit
      // directly under the card saying nothing was logged, and the share card
      // for the same session — which does gate on this — printed neither.
      add('Sets', r.strength.isEmpty ? null : '${r.strength.setCount}');
      // Nothing but holds has no reps to count.
      add('Reps', r.strength.repCount == 0 ? null : '${r.strength.repCount}');
    case Arch.laps:
      add('Laps', r.lapCount?.toString());
    case Arch.journey:
      add('Elevation',
          r.gainM == null ? null : '+${elevationText(r.gainM!, u)}');
    case Arch.interval:
      add('Rounds', r.rounds.isEmpty ? null : '${r.rounds.length}');
    case Arch.flow:
      add('Poses', r.poses.isEmpty ? null : '${r.poses.length}');
      add(
          'Breathing',
          r.breathsPerMin == null
              ? null
              : '${displayFixed(r.breathsPerMin!, 1)} br/min');
    case Arch.match:
      add('Sets', r.gameScore.isEmpty ? null : '${r.gameScore.length}');
      add('Hard minutes',
          r.hardMinutes == null ? null : '${r.hardMinutes!.round()} min');
    case Arch.basic:
      break; // time, heart rate and calories are the whole story
  }
  // Intervals can be ADDED to any workout (a run, a ride) now, not just the
  // interval sports — so show the round count whatever the archetype is. The
  // `Arch.interval` case above already owns it for a dedicated HIIT session.
  if (r.arch != Arch.interval && r.rounds.isNotEmpty) {
    add('Rounds', '${r.rounds.length}');
  }
  // Beside the other movement facts, above the heart. Offered only where the
  // strap was allowed to count — see [ActivityResult.stepsCounted].
  add('Steps', r.stepsCounted == null ? null : grouped(r.stepsCounted!));
  // 'Avg HR', not 'Heart rate': the trace above is the heart rate, this is its
  // mean, and the two sat on one screen under one word.
  add('Avg HR', r.avgHr == null ? null : '${r.avgHr} bpm');
  // The peak. Measured, spike-suppressed, banked in `sessions.max_hr` and read
  // back on the history path — and until now printed on the history ROW and
  // nowhere on the screen that row opens.
  add('Max HR', r.maxHr == null ? null : '${r.maxHr} bpm');
  // How far it fell in the minute after. Computed at derive time, stored on the
  // session, and until now read by nothing at all. The window is in the value
  // rather than the label because 'HR recovery 24 bpm' is not a claim anybody
  // can check — recovery over WHAT is the whole measurement.
  add('HR recovery', r.hrr60 == null ? null : '${r.hrr60} bpm in 60 s');
  // ESTIMATE from completed km splits of THIS session's own route + HR —
  // absent on almost every session (indoor, no GPS, no full km) by design.
  // Not for a session that carries weight: the estimate reads the pace as
  // unloaded. Decided here from the current type and weight, so a detail read
  // that raced a retype cannot show a stored one.
  add('VO2max (est.)',
      r.vo2max == null ||
              (r.loadKg ?? 0) > 0 ||
              loadCarried.contains(r.activity.name)
          ? null
          : '${displayFixed(r.vo2max!, 1)} ml/kg/min');
  add('Critical speed', criticalSpeedText(r, u));
  add('Core temp (est.)', coreTempText(r, u));
  add('Calories', r.calories == null ? null : '${grouped(r.calories!)} kcal');
  add('Strain', r.strain == null || VitalsOnlyMode.instance.on
      ? null
      : displayFixed(r.strain!, 1));
  // TS-09 — last, under the measurements, and named 'Your rating' rather than
  // 'RPE' so the row cannot read as something the band found out. It is not on
  // the share card: `shareStats` is its own list and a self-report is not one
  // of the things a session measured.
  add('Your rating', r.rpe == null ? null : '${r.rpe!.round()} of 10');
  return out;
}

/// The stat the hero is already showing large, or null when the hero is a
/// number this list does not carry anyway (a distance, a volume, a swim).
///
/// The poster subtracts its hero from its grid for exactly this reason; the
/// screen the poster is generated from printed '45:12' at 48 pt and then
/// 'TIME 45:12' as the next card's first row.
String? _heroStatName(ActivityResult r) => switch (r.arch) {
      Arch.route || Arch.journey => r.distanceKm == null ? 'Time' : null,
      // Without a volume the hero falls back to the set COUNT, not the clock.
      Arch.strength => r.strength.volumeKg == null ? 'Sets' : null,
      Arch.laps => r.swimMetres == null ? 'Time' : null,
      Arch.interval || Arch.flow || Arch.match || Arch.basic => 'Time',
    };

/// A finished session's supporting stats, one to a row.
///
/// The three-across strip this replaces set three bare numbers side by side
/// with a caption under each. The value column was a third of a card, so
/// '5:08 /mi' had to hide its unit inside the label, and the fourth stat was
/// dropped without saying so. One row per stat gives every one of them the
/// same ringed mark, the same caps name, and the same value/unit pair the
/// share card sets — [PosterStatRow], not a second row that agrees with it
/// until somebody edits one of them.
class SessionStats extends StatelessWidget {
  final ActivityResult r;
  const SessionStats(this.r, {super.key});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    // Solved against the page, not raw pigment: the poster paints its rings on
    // one dark card it controls, and this one lands on both themes.
    final accent = p.on(r.activity.color);
    final rows = <Widget>[];
    for (final s in sessionStats(r, unitsOf(c))) {
      if (rows.isNotEmpty) rows.add(Divider(color: p.line, height: S.x5));
      final (value, unit) = splitStatUnit(s.$2);
      rows.add(
        PosterStatRow(
          icon: statIcon(s.$1),
          label: uiText(c, s.$1),
          // '24 bpm in 60 s' and '7 of 10' are words, not a number and a unit.
          value: uiText(c, value),
          unit: unit == null ? null : uiText(c, unit),
          accent: accent,
        ),
      );
    }
    return Surface(child: Column(children: rows));
  }
}

// ── THE SCREEN ─────────────────────────────────────────────────────────────

class ActivitySummary extends StatefulWidget {
  final ActivityResult result;

  /// Body weight, for the calorie note. Null when the profile has none.
  final double? weightKg;

  /// Set only when persisting the session threw. Non-null means this summary
  /// is drawn from something that is NOT in the database, and calling it tries
  /// the write again.
  final Future<ActivityResult> Function()? onRetrySave;

  /// True only on the screen a session lands on the moment it ends. TS-09's
  /// prompt appears here and nowhere else: "how hard did that feel" asked
  /// three weeks later is a memory test, and re-asking on every open is the
  /// escalation the spec refuses.
  final bool justFinished;

  /// A card shown first on the Overview (the ghost race result), or null.
  final Widget? ghost;

  const ActivitySummary(this.result,
      {super.key,
      this.weightKg,
      this.onRetrySave,
      this.ghost,
      this.justFinished = false});

  @override
  State<ActivitySummary> createState() => _ActivitySummaryState();
}

class _ActivitySummaryState extends State<ActivitySummary> {
  int tab = 0;

  /// A yoga session, a tennis match and an untracked session do not break into
  /// pieces — not "have none today", never. So they do not get the tab. The
  /// card that used to sit inside it explaining its own absence was the tab
  /// justifying its existence to the person who opened it.
  List<String> get _tabs => switch (arch) {
        // These normally have no splits — but a basic/flow session that opted
        // into intervals has rounds to show, so it gets the Splits tab too (the
        // rounds table lives there). Match can't run intervals, so it never has
        // rounds and stays two-tab.
        Arch.flow || Arch.match || Arch.basic => r.rounds.isEmpty
            ? const ['Overview', 'Graphs']
            : const ['Overview', 'Splits', 'Graphs'],
        _ => const ['Overview', 'Splits', 'Graphs'],
      };

  /// Whether the session is still only on screen. Starts true whenever a
  /// retry was handed down, because that is what being handed one means.
  late bool unsaved = widget.onRetrySave != null;
  bool _saving = false;
  bool _routeByEffort = false;

  /// The session as this screen currently knows it.
  ///
  /// [widget.result] is the source of truth; [_rated] is set only by TS-09, so
  /// the rating the user just typed reaches [sessionStats] without a reload.
  /// It is NOT seeded from `widget.result` in a field initialiser: Flutter
  /// reuses this State when the same route is rebuilt with a different
  /// session, and a `late` copy taken once would then describe the previous
  /// one for the rest of the screen's life.
  ActivityResult? _rated;

  ActivityResult get r => _rated ?? widget.result;

  // Strain and the calorie note read Vitals only at build: a flip while this
  // route sits under Settings must rebuild it.
  @override
  void initState() {
    super.initState();
    VitalsOnlyMode.instance.addListener(_modeChanged);
    _speed.addListener(_modeChanged);
  }

  @override
  void dispose() {
    VitalsOnlyMode.instance.removeListener(_modeChanged);
    _speed.dispose();
    super.dispose();
  }

  void _modeChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant ActivitySummary old) {
    super.didUpdateWidget(old);
    if (!identical(old.result, widget.result)) {
      _rated = null;
      _stored = null;
      _rpeDismissed = false;
      _routeByEffort = false;
      _routineSavedFor = null;
    }
  }

  /// Critical speed reads up to forty routes, so it loads after the first
  /// frame and its row appears when it lands. Only the newest read publishes,
  /// and a value is used only for the session it was read for. A failed read
  /// shows nothing, the same as too few runs: neither is a number.
  final _speed = DetailLoad<double?>('critical-speed');
  String? _speedId;

  About _speedAbout(String id) => About.undated(_speed.key, [id]);

  void _bindSpeed() {
    final id = isRunType(a.typeKey) ? r.sessionId : null;
    if (id == _speedId) return;
    _speedId = id;
    if (id == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _speedId != id) return;
      final repo = appOf(context)?.repo;
      if (repo == null) return;
      final start = r.start;
      unawaited(_speed.refresh(
          _speedAbout(id),
          LoadCause.initial,
          () => readCriticalSpeed(repo, id, start,
              wanted: () => mounted && _speedId == id),
          (_) => _speedAbout(id)));
    });
  }

  /// [r] with the critical speed read for it, for the stats and share cards.
  ActivityResult get _withSpeed {
    final id = _speedId;
    final s = _speed.section(_speed.key);
    return id != null && s is SectionValue<double?> && s.about == _speedAbout(id)
        ? r.copyWith(criticalSpeedMps: s.data)
        : r;
  }

  /// How this run's average compares with critical speed, or nothing.
  List<Widget> _speedNote(P p) {
    final critical = _withSpeed.criticalSpeedMps;
    final km = r.distanceKm;
    final sec = r.duration.inSeconds;
    if (critical == null || km == null || km <= 0 || sec <= 0) return const [];
    final pct = (100 * km * 1000 / sec / critical).round();
    return [
      Surface(
        elevation: 0,
        color: p.card2,
        child: Text(
            AppLocalizations.of(context)?.activityCriticalSpeedShare(pct) ??
                'This run averaged $pct% of your critical speed.',
            style: F.cap.copyWith(color: p.ink3, height: 1.5)),
      ),
      const SizedBox(height: S.x3),
    ];
  }

  Activity get a => r.activity;
  Arch get arch => r.arch;

  /// Both are heat/cold exposure sessions — see [thermalActivities].
  bool get thermal => thermalActivities.contains(a.name);

  /// The user's unit system, watched in [build] so a switch in Settings
  /// repaints this screen. Null only in a golden, where metric is what the
  /// store holds.
  UnitsController? _u;

  /// This session's distance in the user's unit, and that unit's name.
  (double, String)? get _distance {
    final km = r.distanceKm;
    if (km == null) return null;
    final u = _u;
    return u == null ? (km, 'km') : (u.distanceValue(km * 1000), u.distanceUnit);
  }

  String get _distanceUnit => _u?.distanceUnit ?? 'km';

  /// The hero caption under a journey's distance. Feet get their own string
  /// rather than a unit placeholder: several locales spell the metre out
  /// ("米", "मी", "м") inside the sentence.
  String _climbed(AppLocalizations? l, double gainM) {
    final u = _u;
    if (u != null && u.isImperial) {
      final ft = u.elevationValue(gainM).round();
      return l?.activitySummaryClimbedFt(ft) ?? '+$ft ft climbed';
    }
    return l?.activitySummaryClimbed(gainM.round()) ??
        '+${gainM.round()} m climbed';
  }

  /// An altitude series in the user's elevation unit.
  List<double> _elevSeries(List<double> m) {
    final u = _u;
    return u == null ? m : [for (final v in m) u.elevationValue(v)];
  }

  String get _elevUnit => _u?.elevationUnit ?? 'm';

  // ─────────────────── TS-09 · SESSION RPE ───────────────────
  //
  // Scores the sessions heart rate cannot see — lifting, climbing, anything
  // intermittent. Three rules, all of them refusals:
  //
  //   * NOTHING IS PRE-SELECTED. The set-level picker defaults to 7 and that
  //     default is a garbage-data mechanism already running. Here a tap IS the
  //     answer, so an untouched card leaves the column NULL.
  //   * SKIPPABLE FOREVER, and the app stops asking rather than escalating —
  //     [_kRpeSkips] counts the passes and the prompt retires at [_maxSkips].
  //   * IT IS A FEELING, not a measurement, and every surface says so.
  //
  // What is NOT built: no sRPE score fused into training load, no comparison
  // against TRIMP. The interesting thing about this number is where it
  // DISAGREES with the measured load, and that needs weeks of both.
  static const _kRpeSkips = 'workout.rpe_skips';
  static const _maxSkips = 3;

  /// Set when the user passes on this session, so the card goes away for this
  /// screen without waiting on the write.
  bool _rpeDismissed = false;

  bool get _askRpe =>
      widget.justFinished &&
      r.sessionId != null &&
      r.rpe == null &&
      !_rpeDismissed &&
      Prefs.getInt(_kRpeSkips, 0) < _maxSkips;

  Future<void> _saveRpe(int v) async {
    final id = r.sessionId;
    if (id == null) return;
    try {
      await LocalDb.setSessionRpe(id, v.toDouble());
    } catch (_) {
      // the row is unchanged, so the card stays and says nothing false
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(uiText(context, 'Failed to save changes'))));
      }
      return;
    }
    if (!mounted) return;
    // Rating one resets the skip count: the feature retires because it is
    // being ignored, not because it was once inconvenient.
    Prefs.setInt(_kRpeSkips, 0);
    setState(() => _rated = r.copyWith(rpe: v.toDouble()));
  }

  /// The session's exercises when it was saved as a routine from here. The
  /// routine itself may have been edited on the way, so matching the stored
  /// ones is not enough, and a set deleted since can change the session.
  List<String>? _routineSavedFor;

  Future<void> _saveRoutine(List<String> keys) {
    final session = widget.result;
    return showRoutineSheet(context, Routine(keys), isNew: true,
        save: (r) async {
      if (!await storeRoutines([r, ...loadRoutines()])) return false;
      if (mounted && identical(session, widget.result)) {
        setState(() => _routineSavedFor = keys);
      }
      return true;
    });
  }

  // ─────────────────── THE WEIGHT CARRIED ───────────────────

  /// True while a pack-weight write is in flight. The stepper is dimmed and
  /// takes no press meanwhile, so none steps from a number the row may not
  /// hold yet and none is dropped without a sign.
  bool _savingLoad = false;

  /// One stepper press on the pack weight: written first, shown second, so the
  /// card never prints a weight the row does not have.
  Future<void> _stepLoad(double deltaKg) async {
    final id = r.sessionId;
    if (id == null || _savingLoad) return;
    final kg = stepStrengthLoad(r.loadKg ?? 0, deltaKg, _u);
    setState(() => _savingLoad = true);
    var saved = false;
    try {
      await LocalDb.setSessionLoad(id, kg > 0 ? kg : null);
      saved = true;
    } catch (_) {
      // the row is unchanged, and so is the number on screen; say so
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(uiText(context, 'Could not save the pack weight.'))));
      }
    } finally {
      _savingLoad = false;
    }
    if (!mounted) return;
    setState(() {
      // The weight belongs to the session it was saved on.
      if (saved && r.sessionId == id) _rated = r.copyWith(loadKg: kg);
    });
  }

  /// The pack weight, where it can still be put right: it is typed before the
  /// ruck starts, and a forgotten or wrong one is only noticed afterwards.
  Widget _loadCard(P p) {
    final l = AppLocalizations.of(context);
    final share = r.loadSharePct;
    return Surface(
      pad: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x2),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        IgnorePointer(
          ignoring: _savingLoad,
          // Faded, not switched: a save that returns inside a frame or two
          // must not blink the row on every press.
          child: AnimatedOpacity(
              opacity: _savingLoad ? .5 : 1,
              duration: Motion.fast,
              child: carriedWeightStepper(p, l, r.carriedKg, _u, _stepLoad)),
        ),
        if (share != null)
          Padding(
            padding: const EdgeInsets.only(bottom: S.x3),
            child: Text(
                l?.activityLoadShare(share) ?? '$share% of your body weight',
                style: F.cap.copyWith(color: p.ink3)),
          ),
      ]),
    );
  }

  // ─────────────────── THE MACHINE'S DISTANCE ───────────────────

  /// Ask for the distance the machine showed, and store what was typed. An
  /// empty field clears it; text that is not a distance leaves the dialog open
  /// and says so under the field.
  Future<void> _enterDistance() async {
    final id = r.sessionId;
    if (id == null) return;
    final l = AppLocalizations.of(context);
    final u = _u;
    final shown = _machineDistance;
    // Not disposed here: the dialog is still animating out with the field
    // attached when this resumes. It goes with the route.
    final prefill = shown == null ? '' : displayFixed(shown, 2);
    final ctrl = TextEditingController(text: prefill);
    String? error;
    final meters = await showDialog<double>(
      context: context,
      animationStyle: sheetMotion(context),
      builder: (c) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(l?.workoutDistanceStatLabel ?? 'Distance'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
                suffixText: _distanceUnit, errorText: error),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(c).pop(),
              child: Text(l?.actionCancel ?? 'Cancel'),
            ),
            TextButton(
              onPressed: () {
                // Unchanged text saves nothing: the field shows a rounded
                // value, and saving it back would overwrite the exact distance.
                if (ctrl.text == prefill) {
                  Navigator.of(c).pop();
                  return;
                }
                final m = parseEnteredDistance(ctrl.text, u);
                if (m != null) {
                  Navigator.of(c).pop(m);
                } else {
                  setDialogState(
                      () => error = uiText(context, 'Invalid number'));
                }
              },
              child: Text(l?.actionSave ?? 'Save'),
            ),
          ],
        ),
      ),
    );
    if (meters == null) return;
    try {
      await LocalDb.setSessionEnteredDistance(id, meters > 0 ? meters : null);
    } catch (_) {
      // The row is unchanged, and so is the number on screen.
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(uiText(context, 'Could not save the distance.'))));
      }
      return;
    }
    // The distance belongs to the session it was saved on.
    if (!mounted || r.sessionId != id) return;
    setState(() => _rated = r.copyWith(enteredKm: meters / 1000));
  }

  /// [ActivityResult.machineKm] in the user's unit.
  double? get _machineDistance {
    final km = r.machineKm;
    if (km == null) return null;
    return _u?.distanceValue(km * 1000) ?? km;
  }

  /// The typed distance and the pace it gives over the session's own clock.
  /// One card, so the figure has one place on this screen and its line of
  /// provenance sits directly under it.
  Widget _distanceCard(P p) {
    final l = AppLocalizations.of(context);
    final label = l?.workoutDistanceStatLabel ?? 'Distance';
    final shown = _machineDistance;
    final pace = shown == null
        ? null
        : UnitsController.formatPace(r.duration.inSeconds / shown);
    return Surface(
      pad: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x2),
      child: Column(children: [
        Pressable(
          semanticLabel:
              shown == null ? label : '$label ${displayFixed(shown, 2)} $_distanceUnit',
          onTap: _enterDistance,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: S.x3),
            child: Row(children: [
              Icon(LucideIcons.ruler, size: 17, color: p.ink2),
              const SizedBox(width: S.x3),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(label, style: F.body.copyWith(color: p.ink)),
                      Text(
                          shown == null
                              ? (l?.activityMachineDistanceTap ??
                                  'Tap to add what the treadmill showed')
                              : l?.activityMachineDistanceHint ??
                                  'Read off the treadmill, entered by you',
                          style: F.cap.copyWith(color: p.ink3)),
                    ]),
              ),
              const SizedBox(width: S.x3),
              Text(
                  shown == null
                      ? '—'
                      : '${displayFixed(shown, 2)} $_distanceUnit',
                  style: F.body.copyWith(color: p.ink)),
              const SizedBox(width: S.x2),
              Icon(LucideIcons.pencil, size: 15, color: p.ink3),
            ]),
          ),
        ),
        if (pace != null) ...[
          Divider(color: p.line, height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: S.x3),
            child: Row(children: [
              Icon(LucideIcons.gauge, size: 17, color: p.ink2),
              const SizedBox(width: S.x3),
              Expanded(
                  child: Text(l?.activitySummaryRoutePace ?? 'Pace',
                      style: F.body.copyWith(color: p.ink))),
              Text('$pace /$_distanceUnit',
                  style: F.body.copyWith(color: p.ink)),
            ]),
          ),
        ],
      ]),
    );
  }

  void _skipRpe() {
    Prefs.setInt(_kRpeSkips, Prefs.getInt(_kRpeSkips, 0) + 1);
    setState(() => _rpeDismissed = true);
  }

  /// Ten choices, two rows of five, none of them lit. A tap saves and the card
  /// is replaced by the rating in [SessionStats] — there is no confirm step,
  /// because a picker with a default and a Save button is how a 7 ends up in
  /// the database on behalf of somebody who never touched it.
  Widget _rpePrompt(P p) {
    final l = AppLocalizations.of(context);
    return Surface(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(l?.activitySummaryRpeHeadline ?? 'How hard did that feel?',
            style: F.head.copyWith(color: p.ink)),
        const SizedBox(height: S.x4),
        for (var row = 0; row < 2; row++) ...[
          if (row > 0) const SizedBox(height: S.x2),
          Row(children: [
            for (var i = 0; i < 5; i++) ...[
              if (i > 0) const SizedBox(width: S.x2),
              Expanded(
                child: Pressable(
                  semanticLabel: l?.activitySummaryRateEffort(
                          row * 5 + i + 1) ??
                      'Rate this effort ${row * 5 + i + 1} of 10',
                  onTap: () => _saveRpe(row * 5 + i + 1),
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: S.x3),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                        color: p.wash(a.color), borderRadius: R.rMd),
                    child: Text('${row * 5 + i + 1}',
                        style: F.n17.copyWith(color: p.on(a.color))),
                  ),
                ),
              ),
            ],
          ]),
        ],
        const SizedBox(height: S.x3),
        Row(children: [
          Expanded(
              child: Text(l?.activitySummaryRpeVeryEasy ?? '1 · very easy',
                  style: F.over.copyWith(color: p.ink3))),
          const SizedBox(width: S.x3),
          Expanded(
              child: Text(l?.activitySummaryRpeMaximal ?? '10 · maximal',
                  textAlign: TextAlign.end,
                  style: F.over.copyWith(color: p.ink3))),
        ]),
        const SizedBox(height: S.x2),
        Align(
          alignment: Alignment.centerLeft,
          child: Pressable(
            onTap: _skipRpe,
            child: Text(l?.activitySummaryNotNow ?? 'Not now',
                style: F.body.copyWith(
                    color: p.ink2, fontWeight: FontWeight.w600)),
          ),
        ),
      ]),
    );
  }

  /// Correct a session's activity type — the band's own guess, or a hand-typed
  /// one that was wrong. `LocalDb.setSessionType` is the narrow UPDATE this
  /// reuses; it used to have no caller at all (lost in the ui2 rewrite along
  /// with the screen that called it).
  ///
  /// Archetype-specific fields on [r] (sets, route, splits…) belong to the OLD
  /// type and cannot be salvaged for the new one, so this does not try to
  /// patch [r] in place — it hands back to whatever list pushed this screen,
  /// which re-reads on the revision bump below.
  Future<void> _changeType(BuildContext c) async {
    final id = r.sessionId;
    if (id == null) return;
    // Only true once a pick actually landed — pressing back out of the picker
    // must return to this screen, not fall through and pop it too.
    var picked = false;
    // A second tap on a row while the first write is still queued behind a
    // derive or drain transaction would run this closure again. The first
    // pick pops the picker and then this screen; the second one's pop would
    // land on the route underneath (the picker is still mounted through its
    // exit transition), so only one pick may be in flight or land at all.
    var busy = false;
    await Navigator.of(c).push(MaterialPageRoute(
      builder: (_) => ActivityPicker(onPick: (pc, newActivity) async {
        if (busy || picked) return;
        busy = true;
        // The stored key everywhere else uses — `startWorkout(type:
        // a.typeKey)` is the live path's own write. `a.name` here would still
        // resolve through `activityByName`'s normalized lookup, but it would
        // store a different string than every other producer of this column.
        try {
          await LocalDb.setSessionType(id, newActivity.typeKey);
        } catch (_) {
          // Same rule as `_saveRpe`: the row is unchanged, so leave the
          // picker open rather than close it over a write that never
          // happened — `onPick` is a `void Function`, so there is no caller
          // to hand this failure back to.
          busy = false;
          if (pc.mounted) {
            ScaffoldMessenger.of(pc).showSnackBar(SnackBar(
                content: Text(uiText(pc, 'Failed to save changes'))));
          }
          return;
        }
        // A finalized day is never exported again, so the health store needs the
        // new type now. No-ops when health sync is off.
        unawaited(HealthExporter.exportWorkoutId(id));
        picked = true;
        if (!pc.mounted) {
          // The picker was left while the write was queued, so the push
          // above already returned with picked false. Refresh and leave this
          // stale screen here instead, but only if it is still on top.
          if (c.mounted) {
            bumpInsights(c);
            if (ModalRoute.of(c)?.isCurrent ?? false) Navigator.of(c).pop();
          }
          return;
        }
        bumpInsights(pc);
        Navigator.of(pc).pop();
      }),
    ));
    if (c.mounted && picked) {
      ScaffoldMessenger.of(c).showSnackBar(SnackBar(
          content: Text(AppLocalizations.of(c)?.activitySummaryTypeChanged ??
              'Activity type changed')));
      Navigator.of(c).pop();
    }
  }

  /// Guards a double tap from posting the same session twice at once. A
  /// plain field, not `setState`: nothing repaints over it.
  bool _posting = false;

  /// Saves this session as a file through the system save dialog (Files on
  /// iOS, any folder on Android). With [strava], then opens Strava's web
  /// uploader, where the user picks that file: the one route into Strava with
  /// no API account and no user cap. TCX carries heart rate and the route, so
  /// it also works for indoor sessions; GPX is the route alone, for map apps.
  Future<void> _saveFile(BuildContext c, {required bool strava}) async {
    final id = r.sessionId;
    if (id == null || _posting) return;
    _posting = true;
    final messenger = ScaffoldMessenger.of(c);
    void say(String m) {
      // After an await the screen may be gone: no context, no snackbar.
      if (!c.mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(uiText(c, m))));
    }
    try {
      final repo = c.read<AppState>().repo;
      final String body, name;
      if (strava) {
        final act = await tcxActivityForSession(id, routeOf: repo?.getWorkoutRoute);
        if (act == null) {
          say('This workout has no heart rate or route left on the phone to send.');
          return;
        }
        body = buildTcx(act);
        name = '${a.typeKey}-${dayLabelOf(act.start.toLocal())}.tcx';
      } else {
        final route = await repo?.getWorkoutRoute(id);
        if (route == null || route.points.length < 2) {
          say('Location was off, or this activity was not recorded with GPS.');
          return;
        }
        body = buildGpx(route, name: a.name);
        name = '${a.typeKey}-${dayLabelOf(DateTime.fromMillisecondsSinceEpoch(route.points.first.tsMs))}.gpx';
      }
      final saved = await FilePicker.platform
          .saveFile(fileName: name, bytes: Uint8List.fromList(utf8.encode(body)));
      if (saved == null) return; // cancelled
      if (!strava) {
        say((c.mounted ? AppLocalizations.of(c)?.dataExportSavedAs(name) : null) ??
            'Saved $name.');
        return;
      }
      // Read first, then open: the browser covers the app, so a snackbar
      // shown alongside it was never seen.
      if (!c.mounted) return;
      final l = AppLocalizations.of(c);
      final go = await showDialog<bool>(
          context: c,
          animationStyle: sheetMotion(c),
          builder: (d) => AlertDialog(
                content: Text(l?.activitySummaryStravaSteps(name) ??
                    'Saved. On Strava, tap Choose file and pick $name.'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(d, false),
                      child: Text(l?.actionCancel ?? 'Cancel')),
                  TextButton(
                      onPressed: () => Navigator.pop(d, true),
                      child:
                          Text(l?.activitySummaryOpenStrava ?? 'Open Strava')),
                ],
              ));
      if (go != true) return;
      try {
        await launchUrl(Uri.parse('https://www.strava.com/upload/select'),
            mode: LaunchMode.externalApplication);
      } catch (_) {} // the file is saved; the dialog already said where to go
    } catch (_) {
      say('Could not save the file. Try again.');
    } finally {
      _posting = false;
    }
  }

  /// Sends this session to intervals.icu as a TCX (heart rate, and the route
  /// when there is one).
  Future<void> _sendToIntervals(BuildContext c) async {
    final id = r.sessionId;
    if (id == null || _posting) return;
    _posting = true;
    final messenger = ScaffoldMessenger.of(c);
    void say(String m) {
      // After an await the screen may be gone: no context, no snackbar.
      if (!c.mounted) return;
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(content: Text(uiText(c, m))));
    }
    try {
      final repo = c.read<AppState>().repo;
      final act = await tcxActivityForSession(id, routeOf: repo?.getWorkoutRoute);
      if (act == null) {
        say('This workout has no heart rate or route left on the phone to send.');
        return;
      }
      say('Sending to intervals.icu...');
      final sent = await IntervalsIcu.instance.uploadWorkout(id, name: a.name, routeOf: repo?.getWorkoutRoute);
      say(sent
          ? 'Sent to intervals.icu.'
          : 'This workout has no heart rate or route left on the phone to send.');
    } catch (e) {
      // a rejected key or a server error carries its own message; only network failures get connection advice
      say((e is IOException || e is TimeoutException || e is ClientException) &&
              !IntervalsIcu.instance.authFailed
          ? 'Could not send to intervals.icu. Check your connection and try again.'
          : '$e');
    } finally {
      _posting = false;
    }
  }

  /// What a retry stored, when the sets after it did not land. The next retry
  /// writes only the sets: a second [ActivitySummary.onRetrySave] would store
  /// the session twice.
  ActivityResult? _stored;

  Future<void> _retrySave() async {
    if (_saving) return;
    final app = appOf(context);
    // The failed attempt's own notice may still be up.
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    setState(() => _saving = true);
    var ok = false;
    try {
      final saved = _stored ??= await widget.onRetrySave!();
      // The retry can land as a drop: too short, so nothing is stored. Say
      // so, as Finish does, rather than show a summary of nothing.
      if (saved.dropped) {
        if (!mounted) return;
        final l = AppLocalizations.of(context);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(l?.activityLiveTooShortToSave ?? 'Too short to save'),
          ),
        );
        Navigator.of(context).popUntil((r) => r.isFirst);
        return;
      }
      if (saved.sessionId != null) {
        await LocalDb.replaceStrengthSets(
          saved.sessionId!,
          strengthSetsToRows(r.strength.sets),
        );
        app?.insightsRevision.value++;
      }
      if (mounted) {
        setState(() {
          _rated = saved.copyWith(
            rpe: _rated?.rpe ?? saved.rpe,
            strength: r.strength,
          );
        });
      }
      ok = true;
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      unsaved = !ok;
    });
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(uiText(context, 'Failed to save changes'))));
    }
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    _u = unitsOf(c);
    _bindSpeed();
    // Only a saved session has an id to correct — a draft on screen because
    // the write threw has nowhere to put it. Reserving the two-icon width
    // for a row that only ever draws one icon would shove the title left on
    // every unsaved-session summary for no reason.
    final canChangeType = r.sessionId != null;
    final canPost = r.sessionId != null;
    final l = AppLocalizations.of(c);
    final iconCount = 1 + (canChangeType ? 1 : 0);
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              child: NavBar(
                a.displayName(c),
                sub: '${displayDate(c, r.start)} · ${formatClockOf(r.start)}'
                    .toUpperCase(),
                // Each icon is a Pressable with S.tap's own 44 pt minimum hit
                // box (grammar.dart's accessibility floor, not optional) —
                // S.tap * n alone is short of that plus the gaps between them,
                // which is exactly the RenderFlex overflow this avoids.
              trailingWidth: iconCount == 1
                  ? S.tap
                  : S.tap * iconCount + S.x3 * (iconCount - 1),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                if (canChangeType) ...[
                  Pressable(
                    semanticLabel:
                        l?.activitySummaryChangeType ?? 'Change activity type',
                    onTap: () => _changeType(c),
                    child: Icon(LucideIcons.pencil, size: 18, color: p.ink2),
                  ),
                  const SizedBox(width: S.x3),
                ],
                    Pressable(
                      semanticLabel:
                          l?.activitySummaryShareThis(
                            a.displayName(context).toLowerCase(),
                          ) ??
                          'Share this ${a.name.toLowerCase()}',
                  onTap: () => Navigator.of(c).push(MaterialPageRoute(
                      builder: (_) => ShareSheet(_withSpeed))),
                      child: Icon(LucideIcons.share2, size: 19, color: p.ink2),
                    ),
                  ],
                ),
              ),
            ),
          // Plainly labelled rows, text only. Strava and GPX live in the
          // Share section at the bottom of the overview.
          for (final (label, onTap) in <(String, VoidCallback)>[
            if (canPost && IntervalsIcu.instance.signedIn)
              ('Send to intervals.icu', () => _sendToIntervals(c)),
          ])
            Padding(
              padding: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x4, 0),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Pressable(
                  onTap: onTap,
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(LucideIcons.upload, size: 16, color: p.ink2),
                    const SizedBox(width: S.x2),
                    // Flexible: at large text sizes the label wraps, not overflows.
                    Flexible(
                      child: Text(uiText(c, label),
                          style: F.body.copyWith(color: p.ink2, fontWeight: FontWeight.w600)),
                    ),
                  ]),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            // Display labels are localized; `_tabs` itself stays the fixed
            // English keys the switch below matches by NAME.
            child: SubTabs(
                [
                  for (final t in _tabs)
                    switch (t) {
                      'Overview' => l?.activitySummaryTabOverview ?? 'Overview',
                      'Splits' => l?.activitySummaryTabSplits ?? 'Splits',
                      _ => l?.activitySummaryTabGraphs ?? 'Graphs',
                    },
                ],
                tab,
                (i) => setState(() => tab = i),
                color: a.color),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, S.x4, S.x4, S.x10),
              // By NAME: the tab list is shorter for the archetypes that have
              // no splits, so index 1 is not always the same tab.
              children: switch (_tabs[tab]) {
                'Overview' => _overview(c, p),
                'Splits' => _splits(c, p),
                _ => _graphs(c, p),
              },
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ─────────────────── OVERVIEW ───────────────────
  List<Widget> _overview(BuildContext c, P p) {
    final hero = _hero();
    final l = AppLocalizations.of(c);
    final startedAt = '${displayDate(c, r.start)}, '
        '${MaterialLocalizations.of(c).formatTimeOfDay(TimeOfDay.fromDateTime(r.start), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(c))}';
    return [
      if (widget.ghost != null) ...[widget.ghost!, const SizedBox(height: S.x5)],
      if (unsaved) ...[
        StatusCard(
          l?.activitySummaryUnsavedTitle ?? 'This session is not saved yet',
          l?.activitySummaryUnsavedBody ?? 'Writing it to this phone failed.',
          fix: _saving
              ? (l?.activitySummarySaving ?? 'Saving')
              : (l?.activitySummaryTryAgain ?? 'Try again'),
          onFix: _saving ? null : _retrySave,
          icon: LucideIcons.triangleAlert,
        ),
        const SizedBox(height: S.x5),
      ],
      // ONE flexible child. A `Flexible` hero next to a `Spacer` split the row
      // by flex, so the headline got half the width whatever it said, and a
      // 1,500 m swim printed '1,…' at 2x text. The privacy pill keeps its
      // natural width; the hero takes the rest and, like the share card's,
      // scales down rather than truncating — a cut-off measurement is not a
      // measurement.
      Row(children: [
        Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(hero.$1,
                      style: F.n48.copyWith(color: p.ink), maxLines: 1),
                  if (hero.$2.isNotEmpty) ...[
                    const SizedBox(width: S.x2),
                    Text(hero.$2, style: F.body.copyWith(color: p.ink3)),
                  ],
                ]),
          ),
        ),
        if (r.private) ...[
          const SizedBox(width: S.x3),
          Pill(l?.activitySummaryPrivate ?? 'Private', C.n500,
              icon: LucideIcons.lock),
        ],
      ]),
      const SizedBox(height: S.x1),
      Text(hero.$3, style: F.cap.copyWith(color: p.ink2)),
      const SizedBox(height: S.x5),
      ..._definingObject(c, p),
      const SizedBox(height: S.x5),
      SessionStats(_withSpeed),
      if (loadCarried.contains(a.name) && r.sessionId != null) ...[
        const SizedBox(height: S.x3),
        _loadCard(p),
      ],
      if (distanceEntered.contains(a.name) && r.sessionId != null) ...[
        const SizedBox(height: S.x3),
        _distanceCard(p),
      ],
      // TS-09 — directly under the measurements, because that is what it is
      // being asked against, and directly where the answer lands: once rated,
      // this card is gone and 'Your rating' is the last row of the card above.
      if (_askRpe) ...[
        const SizedBox(height: S.x3),
        _rpePrompt(p),
      ],
      // Not before it is saved, nor a private one: the coach reads the stored
      // sessions that are not private.
      if (!unsaved && !r.private)
        // With its start time: a day can hold two of the same activity.
        AskCoachRow(l?.askCoachWorkout(a.displayName(c), startedAt) ??
            'How does my ${a.displayName(c)} on $startedAt '
                'compare with my last few?'),
      ..._body(c, p),
      // Zones belong to any session that banked a split — a lift and a yoga
      // class have heart-rate zones too.
      ..._zoneSection(p),
      const SizedBox(height: S.x5),
      ..._speedNote(p),
      ConditionsNote(r),
      _basisNote(p),
      ..._shareSection(c),
    ];
  }

  /// Strava and GPX where they apply; the system share sheet always.
  List<Widget> _shareSection(BuildContext c) {
    final l = AppLocalizations.of(c);
    final canPost = r.sessionId != null;
    // GPX export only makes sense for a session with an actual recorded
    // route — offering it on a lift or a match would be a button that can
    // only ever fail. Gated on `geo` (raw lat/lng), not the normalised
    // `route` used to draw the map: `_normalise` returns empty for a
    // zero-span route (every fix at the same spot — a stationary GPS lock),
    // which would hide the export for a session `getWorkoutRoute` can still
    // export.
    final canExportGpx = canPost &&
        (arch == Arch.route || arch == Arch.journey) &&
        r.geo.length >= 2;
    return [
      settingsGroup(c, l?.activityShareTitle ?? 'Share', [
        // Strava: save the file, then open the web uploader.
        if (canPost)
          SetRow(LucideIcons.upload, C.orange,
              l?.activitySummaryUploadStrava ?? 'Upload to Strava',
              chevron: false, onTap: () => _saveFile(c, strava: true)),
        if (canExportGpx)
          SetRow(LucideIcons.footprints, C.green,
              l?.activitySummaryExportGpx ?? 'Export GPX',
              chevron: false, onTap: () => _saveFile(c, strava: false)),
        Builder(
          builder: (rc) => SetRow(LucideIcons.image, C.blue,
              l?.activitySummaryShareImage ?? 'Share image',
              chevron: false, onTap: () => _shareCard(rc)),
        ),
      ]),
    ];
  }

  /// The card image straight to the system share sheet.
  Future<void> _shareCard(BuildContext rc) async {
    if (_posting) return;
    _posting = true;
    try {
      await shareCardDirect(rc, _withSpeed);
    } finally {
      _posting = false;
    }
  }

  /// Why there is no calorie figure, and what to set to get one. A session
  /// that has a figure says nothing.
  Widget _basisNote(P p) {
    if (r.calories != null) return const SizedBox.shrink();
    return Surface(
      elevation: 0,
      color: p.card2,
      child: Row(children: [
        Expanded(
          child: Text(_calorieBasis(),
              style: F.cap.copyWith(color: p.ink3, height: 1.5)),
        ),
      ]),
    );
  }

  /// Why there isn't a calorie figure.
  ///
  /// A session scored from the substrate only banks kcal when the profile
  /// carries a real HRmax AND a real resting HR (`manual_session.dart` refuses
  /// to persist one built on the 220/60 fallback), so say which anchor is
  /// missing and point at the effort measure that does not need one.
  String _calorieBasis() {
    final l = AppLocalizations.of(context);
    if (widget.weightKg == null) {
      return l?.activitySummaryCaloriesNeedWeight ??
          'Calories need your weight.';
    }
    // Vitals only has no Strain row for the second message to point at.
    return r.strain == null || VitalsOnlyMode.instance.on
        ? l?.activitySummaryNoCalorieNoStrain ??
            'No calorie figure for this session. It needs heart-rate readings '
                'from the session and a complete profile, with your maximum '
                'and resting heart rates.'
        : l?.activitySummaryNoCalorieWithStrain ??
            'No calories for this session: set your maximum and resting heart rates to get them. Strain above is the measured effort, on 0–21.';
  }

  /// (value, unit, caption). The hero is the archetype's own headline — and
  /// falls back to elapsed time, which is the one number every session has.
  (String, String, String) _hero() {
    final l = AppLocalizations.of(context);
    final fallback = (hms(r.duration), '', l?.activitySummaryElapsedTime ?? 'Elapsed time');
    return switch (arch) {
      Arch.route || Arch.journey => _distance == null
          ? fallback
          : (
              displayFixed(_distance!.$1, 2),
              _distance!.$2,
              arch == Arch.journey && r.gainM != null
                  ? _climbed(l, r.gainM!)
                    : a.displayName(context),
              ),
      Arch.strength => r.strength.volumeKg == null
          ? (
              '${r.strength.setCount}',
              l?.activitySummarySetUnit(r.strength.setCount) ??
                  (r.strength.setCount == 1 ? 'set' : 'sets'),
              // A weighted hold has a load and still no volume.
              r.strength.sets.any((s) => s.loadKg != null)
                  ? a.displayName(context)
                  : l?.activitySummaryNothingLoggedWithLoad ??
                      'Nothing was logged with a load'
            )
          : (
              grouped(_u?.weightValue(r.strength.volumeKg!) ??
                  r.strength.volumeKg!),
              _u?.weightUnit ?? 'kg',
              r.strength.hasUnloadedSets
                  ? (l?.activitySummaryVolumeLoadedSets ??
                      'Volume of the loaded sets')
                  : (l?.activitySummaryTotalVolume ?? 'Total volume')
            ),
      Arch.laps => r.swimMetres == null
          ? fallback
          : (
              grouped(r.swimMetres!),
              'm',
              l?.activitySummaryLapsCaption(r.lapCount ?? 0) ??
                  '${r.lapCount} laps'
            ),
      Arch.flow ||
      Arch.match ||
      Arch.interval ||
      Arch.basic =>
        fallback,
    };
  }

  // ─────────── THE DEFINING VISUAL OBJECT ───────────
  bool _useEffort(ActivityResult r) =>
      r.routeEffort != null && (_routeByEffort || r.routePace == null);

  List<double>? _colouring(ActivityResult r) =>
      _useEffort(r) ? r.routeEffort : r.routePace;

  /// Pace / Effort switch for the route line. Only when both exist.
  Widget _routeToggle(BuildContext c, ActivityResult r) {
    final l = AppLocalizations.of(c);
    Widget opt(String t, bool on, bool effort) => Semantics(
          selected: on,
          inMutuallyExclusiveGroup: true,
          child: Pressable(
            onTap: () => setState(() {
              _routeByEffort = effort;
            }),
            child: Pill(t, on ? C.blue : C.n500,
                icon: on ? LucideIcons.check : null),
          ),
        );
    final byEffort = _useEffort(r);
    return Row(children: [
      opt(l?.activitySummaryRoutePace ?? 'Pace', !byEffort, false),
      const SizedBox(width: S.x2),
      opt(l?.activitySummaryRouteEffort ?? 'Effort', byEffort, true),
    ]);
  }

  List<Widget> _definingObject(BuildContext c, P p) {
    final l = AppLocalizations.of(c);
    switch (arch) {
      case Arch.route:
        if (r.route.length < 2) {
          return [
            // No `fix`: there is no "how route recording works" screen, and
            // StatusCard paints any fix string as a blue call to action —
            // a button that cannot be tapped is worse than no button.
            StatusCard(
              l?.activitySummaryNoRouteTitle ?? 'No route for this session',
              l?.activitySummaryNoRouteBody ??
                  'Location was off, or this activity was not recorded with '
                      'GPS.',
              icon: LucideIcons.map,
            ),
          ];
        }
        // Map off (the default): one pin where the session started, no
        // line. The switch is in Settings.
        if (!workoutMapOn) {
          return [
            Surface(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ChartFrame(
                    title: l?.activitySummaryRouteTitle ?? 'Route',
                    unit: _distanceUnit,
                    footnote: _distance == null
                        ? null
                        : '${displayFixed(_distance!.$1, 2)} ${_distance!.$2}',
                    child: ClipRRect(
                      borderRadius: R.rLg,
                      child: Container(
                        key: const ValueKey('route-start-pin'),
                        color: p.card2,
                        alignment: Alignment.center,
                        child: Icon(LucideIcons.mapPin,
                            size: 28, color: p.on(C.green)),
                      ),
                    ),
                  ),
                    const SizedBox(height: S.x2),
                    // Says why there is a pin and no line.
                    Text(
                        l?.activitySummaryRouteOff ??
                            'Route line is off. Turn on Map on workouts in '
                                'Settings.',
                        style: F.cap.copyWith(color: p.ink3)),
                  ]),
            ),
          ];
        }
        return [
          if (r.routeEffort != null && r.routePace != null) _routeToggle(c, r),
          Surface(
            child: ChartFrame(
              title: l?.activitySummaryRouteTitle ?? 'Route',
              unit: _distanceUnit,
              height: 200,
              legend: _colouring(r) == null
                  ? const []
                  // Blue to orange, not red to green: the classic red/green
                  // pair collapses for the commonest colour-vision deficiency,
                  // and blue/orange stays apart for all of them.
                  : [
                      (
                        _useEffort(r)
                            ? (l?.activitySummaryEasier ?? 'Easier')
                            : (l?.activitySummarySlower ?? 'Slower'),
                        p.on(C.blue)
                      ),
                      (
                        _useEffort(r)
                            ? (l?.activitySummaryHarder ?? 'Harder')
                            : (l?.activitySummaryFaster ?? 'Faster'),
                        p.on(C.orange)
                      ),
                    ],
              footnote: _distance == null
                  ? (l?.activitySummaryStartFinishPinned ??
                      'Start and finish are pinned.')
                  : (l?.activitySummaryRouteFootnote(
                          displayFixed(_distance!.$1, 2), _distance!.$2) ??
                      '${displayFixed(_distance!.$1, 2)} ${_distance!.$2}, '
                          'start and finish pinned.'),
              child: ClipRRect(
                borderRadius: R.rLg,
                child: Container(
                  color: p.card2,
                  child: CustomPaint(
                    size: Size.infinite,
                    painter: RouteMap(r.route,
                        pace: _colouring(r),
                        slow: p.on(C.blue),
                        fast: p.on(C.orange),
                        pinStart: p.on(C.green),
                        pinEnd: p.on(C.red),
                        pinInk: p.card),
                  ),
                ),
              ),
            ),
          ),
        ];

      // A lift has no defining visual object. The muscle map that used to sit
      // here was not a measurement — it was a static exercise→group table
      // multiplied by the volume the user typed, drawn as a body with shaded
      // regions, which is the picture a scan produces. What the session
      // actually knows is on the screen already: the stats, the top set, and
      // every set as logged.
      //
      // Absence is still explained. A lift with no sets in it has nothing on
      // the screen at all, and a blank overview reads as a bug rather than as
      // an empty log.
      case Arch.strength:
        return r.strength.isEmpty
            ? [
                StatusCard(
                  l?.activitySummaryNoSetsTitle ?? 'No sets logged',
                  l?.activitySummaryNoSetsBody ??
                      'Nothing was entered for this session, so there is no '
                          'load and no volume to total.',
                  icon: LucideIcons.dumbbell,
                ),
              ]
            : const [];

      case Arch.interval:
        if (r.rounds.isEmpty) {
          return [
            StatusCard(
              l?.activitySummaryNoRoundsTitle ?? 'No rounds recorded',
              l?.activitySummaryNoRoundsBody ?? '0 rounds logged.',
              icon: LucideIcons.timer,
            ),
          ];
        }
        final peak = r.rounds
            .map((x) => x.workSec > x.restSec ? x.workSec : x.restSec)
            .reduce((x, y) => x > y ? x : y)
            .toDouble();
        return [
          Surface(
            child: ChartFrame(
              title: l?.activitySummaryIntervalLadderTitle ?? 'Interval ladder',
              unit: 'seconds',
              height: 110,
              legend: [
                (l?.activitySummaryWork ?? 'Work', p.on(C.red)),
                (l?.activitySummaryRest ?? 'Rest', p.on(C.teal)),
              ],
              xLabels: [
                l?.activitySummaryRoundLabel(1) ?? 'Round 1',
                l?.activitySummaryRoundLabel(r.rounds.length) ??
                    'Round ${r.rounds.length}',
              ],
              footnote: l?.activitySummaryLongestBlock(clock(peak.round())) ??
                  'Longest block ${clock(peak.round())}.',
              child: CustomPaint(
                size: Size.infinite,
                painter: IntervalLadder([
                  for (final x in r.rounds)
                    (work: x.workSec / peak, rest: x.restSec / peak),
                ], p.on(C.red), p.on(C.teal)),
              ),
            ),
          ),
        ];

      case Arch.flow:
        // MT-08 — a sauna and a cold plunge are not a yoga flow. They have no
        // poses and no paced breath; what they have is a heart rate the
        // sensor may or may not have been able to read.
        if (thermal) return _thermalObject(p);
        // Nothing to show but the duration and name already on screen.
        if (r.poses.isEmpty && r.breathsPerMin == null) return const [];
        // No breath ring here. The live screen's ring is a PACER driven by a
        // controller the user breathes along with; on a finished session there
        // is no phase to draw, and a static ring at some pleasing fraction is
        // a measurement-shaped decoration.
        return [
          Container(
            height: 170,
            decoration: BoxDecoration(
                borderRadius: R.rLg,
                color: p.wash(C.teal, strength: 1.6),
                boxShadow: p.el(1)),
            child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(LucideIcons.personStanding, size: 44, color: p.on(C.teal)),
                  const SizedBox(height: S.x2),
                  Text(
                      r.poses.isEmpty
                          ? hms(r.duration)
                          : (l?.activitySummaryPosesCount(r.poses.length) ??
                              '${r.poses.length} poses'),
                      style: F.head.copyWith(color: p.ink)),
                Text(
                  r.breathsPerMin == null
                      ? a.displayName(context)
                      : (l?.calmBreathingBreathsAMinute(
                              displayFixed(r.breathsPerMin!, 1)) ??
                          '${displayFixed(r.breathsPerMin!, 1)} breaths a minute'),
                  style: F.over.copyWith(color: p.on(C.teal)),
                ),
              ],
            ),
          ),
        ];

      case Arch.laps:
        if (r.lapSecs.isEmpty) {
          return [
            StatusCard(
              l?.activitySummaryNoLapsTitle ?? 'No laps counted',
              l?.activitySummaryNoLapsBody ?? '0 laps tapped.',
              icon: LucideIcons.waves,
            ),
          ];
        }
        // A double tap on LAP banks a 0 s lap; it is not the fastest one.
        final valid = [for (final t in r.lapSecs) if (t > 0) t];
        final fastest =
            valid.isEmpty ? 0 : valid.reduce((x, y) => x < y ? x : y);
        final slowest =
            valid.isEmpty ? 0 : valid.reduce((x, y) => x > y ? x : y);
        return [
          Surface(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start, children: [
              Semantics(
                header: true,
                child: Text(l?.activitySummaryLapsTitle ?? 'Laps',
                    style: F.cap.copyWith(
                        color: p.ink, fontWeight: FontWeight.w600)),
              ),
              const SizedBox(height: S.x3),
              LapRows(r.lapSecs, C.blue),
              const SizedBox(height: S.x3),
              Text([
                if (r.poolLengthM != null)
                  l?.activitySummaryPoolLength(r.poolLengthM!) ??
                      '${r.poolLengthM} m pool',
                if (valid.isNotEmpty) ...[
                  l?.activitySummaryFastest(clock(fastest)) ??
                      'fastest ${clock(fastest)}',
                  l?.activitySummarySlowest(clock(slowest)) ??
                      'slowest ${clock(slowest)}',
                ],
              ].join(' · '), style: F.cap.copyWith(color: p.ink3)),
            ]),
          ),
        ];

      case Arch.journey:
        final climb = [
          if (r.gainM != null)
            (l?.activitySummaryGain ?? 'Gain',
                '+${elevationText(r.gainM!, _u)}', C.green),
          if (r.lossM != null)
            (l?.activitySummaryLoss ?? 'Loss',
                '−${elevationText(r.lossM!, _u)}', C.orange),
        ];
        if (r.elevationM.length < 2) {
          // Some points had no altitude: no profile, but the totals hold.
          if (climb.isNotEmpty) {
            return [Surface(child: Fast(child: InlineMetrics(climb)))];
          }
          return [
            StatusCard(
              l?.activitySummaryNoElevationTitle ?? 'No elevation profile',
              l?.activitySummaryNoElevationBody ??
                  'No route, or the route carried no altitude.',
              icon: LucideIcons.mountain,
            ),
          ];
        }
        final elev = _elevSeries(r.elevationM);
        final peak = r.elevationM.reduce((x, y) => x > y ? x : y);
        final axis = AxisSpec.of(elev);
        return [
          Surface(
            child: Column(children: [
              ChartFrame(
                title: l?.activitySummaryElevationTitle ?? 'Elevation',
                unit: _elevUnit,
                height: 130,
                yAxis: axis,
                xLabels: [
                  l?.activitySummaryStart ?? 'Start',
                  l?.activitySummaryFinish ?? 'Finish',
                ],
                series: elev,
                child: CustomPaint(
                    size: Size.infinite,
                    painter: Elevation(elev, p.on(C.green),
                        markerInk: p.card, axis: axis)),
              ),
              const SizedBox(height: S.x4),
              Fast(
                child: InlineMetrics([
                  ...climb,
                  (l?.activitySummaryPeak ?? 'Peak', elevationText(peak, _u),
                      C.n500),
                ]),
              ),
            ]),
          ),
        ];

      // A match is heart rate and hard minutes. There is no court map: the
      // only positioning this app has is GPS at wrist accuracy, which indoors
      // is nothing at all — the old map drew a decorative scatter that looked
      // exactly like a measurement.
      case Arch.match || Arch.basic:
        if (r.hr.length < 2) {
          return [_noHrCard(c)];
        }
        return [Surface(child: _hrFrame(p))];
    }
  }

  // ─────────────────── MT-08 · HEAT AND COLD ───────────────────
  //
  // THE CARD IS BUILT AROUND ITS OWN NO-SIGNAL STATE, and on a cold plunge
  // that state is the common one. Cold water triggers peripheral
  // vasoconstriction — the vessels in the wrist close — and a reflectance PPG
  // sensor reads a pulse through exactly those vessels. So "the band could not
  // find your pulse" is the physiologically expected reading of a plunge, not
  // a fault, not a strap problem, and not something to hide behind an average
  // computed from four surviving seconds.
  //
  // What is deliberately NOT here, and must not be added: thermal load, a heat
  // or cold adaptation score, core temperature, brown fat, and above all any
  // duration target or "go longer next time". Cold-water immersion carries
  // real cardiac and drowning risk and this app is not going to nudge anybody
  // deeper into it.

  /// Why a heat/cold session has no pulse in it — or null when the session is
  /// not one, in which case a missing trace really is a link problem and the
  /// sources list really is the fix.
  ///
  /// The one string, so the overview card, the Graphs tab and the shared
  /// [_noHrCard] cannot end up telling three different stories about the same
  /// silent sensor. Offering "Check band connection" for a plunge is a fix for
  /// a problem the user does not have.
  String? get _thermalWhy {
    if (!thermal) return null;
    final l = AppLocalizations.of(context);
    return a.name == 'Cold plunge'
        ? l?.activitySummaryColdPlungeWhy ??
            'Cold closes the blood vessels the sensor reads through. Finding '
                'nothing here is expected, not a fault.'
        : l?.activitySummaryHeatWhy ??
            'Heat, sweat and a strap that loosens as you warm up all stop '
                'the sensor seeing a pulse. Finding nothing here is '
                'ordinary, not a fault.';
  }

  IconData get _thermalIcon =>
      a.name == 'Cold plunge' ? LucideIcons.snowflake : LucideIcons.thermometer;

  List<Widget> _thermalObject(P p) {
    final l = AppLocalizations.of(context);
    final (have, total) = r.hrMinutes;
    // Under two readings there is no line to draw — one point is not a trace.
    // The two headlines are not the same statement: nothing arrived, or one
    // minute did and a single point is not a curve.
    if (have < 2) {
      return [
        StatusCard(
          have == 0
              ? (l?.activitySummaryNoPulseTitle(
                      a.displayName(context).toLowerCase(),
                    ) ??
                    'No pulse reading for this ${a.name.toLowerCase()}')
              : (l?.activitySummaryOneMinutePulse ??
                  'One minute of pulse, and no more'),
          _thermalWhy!,
          icon: _thermalIcon,
        ),
      ];
    }
    return [
      Surface(
        child: _hrFrame(
          p,
          extra: have < total
              ? (l?.activitySummaryPulseGapNote(have, total) ??
                  'Pulse found in $have of $total minutes. Gaps are expected.')
              : null,
        ),
      ),
    ];
  }

  /// Why there is no trace — and the two reasons are not the same reason.
  ///
  /// The curve is per-MINUTE, so a session stopped after forty-five seconds
  /// holds exactly one point with a band that streamed perfectly. Both cases
  /// used to get 'The band reported nothing while this was running' and a
  /// Check-band button, which is a false reason and a fix for a problem the
  /// user does not have.
  Widget _noHrCard(BuildContext c) {
    final l = AppLocalizations.of(c);
    return r.hr.any((v) => v != null)
        ? StatusCard(
            l?.activitySummaryTooShortTitle ?? 'Too short to chart',
            l?.activitySummaryTooShortBody ??
                'One minute of heart rate is a point, not a line.',
            icon: LucideIcons.heartPulse,
          )
        // MT-08 — a third reason, and it is not a fault. On a heat or cold
        // session the sensor is working and the blood is not where it can
        // see it, so there is no connection to check and no button that
        // helps.
        : thermal
        ? StatusCard(
            l?.activitySummaryNoPulseTitle(
                  a.displayName(context).toLowerCase(),
                ) ??
                'No pulse reading for this ${a.name.toLowerCase()}',
            _thermalWhy!,
            icon: _thermalIcon,
          )
        : r.avgHr != null || r.maxHr != null
        ? _noTraceCard(c)
        : StatusCard(
            l?.activitySummaryNoHrTitle ?? 'No heart rate for this session',
                l?.activitySummaryNoHrBody ??
                    'The band reported nothing while this was running.',
                fix: l?.activitySummaryCheckBandConnection ??
                    'Check band connection',
                // The band, its battery and its link all live behind the
                // profile's sources list. The CTA used to be paint.
                onFix: () => openProfile(c),
                icon: LucideIcons.heartPulse,
              );
  }

  /// Totals with no trace: the band did report, the minutes were not kept.
  Widget _noTraceCard(BuildContext c) {
    final l = AppLocalizations.of(c);
    return StatusCard(
      l?.activitySummaryNoTraceTitle ?? 'No heart-rate trace for this session',
      l?.activitySummaryNoTraceBody ?? 'Only the totals are kept for it.',
      icon: LucideIcons.heartPulse,
    );
  }

  /// The heart-rate trace, framed — the one chart both `basic` and `match`
  /// are built on, so they cannot end up with two different axes for one
  /// measurement.
  /// What the trace does NOT cover.
  ///
  /// A session older than `rawRetentionDays` is drawn from the trace frozen at
  /// score time, and a band that dropped the link mid-session froze a trace
  /// with holes in it. Without this the chart draws a confident thin line
  /// across a sync gap and nothing on the screen says the minutes are missing.
  // ponytail: one threshold, no band. 90% is "a couple of minutes lost on an
  // hour"; below that the gap is worth a sentence.
  String? get _traceNote {
    final pct = r.traceCoveragePct;
    if (pct == null || pct >= 90) return null;
    final l = AppLocalizations.of(context);
    return l?.activitySummaryPartialTrace(pct) ??
        'Heart rate covers $pct% of this session.';
  }

  Widget _hrFrame(P p, {double height = 130, String? extra}) {
    final l = AppLocalizations.of(context);
    final axis = AxisSpec.of(r.hr.whereType<double>());
    final hard = r.hardMinutes;
    final note = [
      if (hard != null)
        l?.activitySummaryHardMinutesNote(hard.round()) ??
            '${hard.round()} min in zones 4 and 5.',
      ?_traceNote,
      ?extra,
    ];
    return ChartFrame(
      title: l?.activitySummaryHeartRateTitle ?? 'Heart rate',
      unit: 'bpm',
      height: height,
      yAxis: axis,
      xLabels: [l?.activitySummaryStart ?? 'Start', hms(r.duration)],
      footnote: note.isEmpty ? null : note.join(' '),
      series: r.hr,
      child: CustomPaint(
          size: Size.infinite,
          painter: LineChart(r.hr, p.on(C.red),
              axis: axis, t: animate(context, 1))),
    );
  }

  /// The zone split: one row per zone with its range and minutes.
  Widget _zoneFrame(P p) => ZoneRows(
        r.zoneMinutes,
        lowerBpm: r.zoneLowerBpm,
        title: AppLocalizations.of(context)?.activitySummaryTimeInZonesTitle ??
            'Time in zones',
        footnote: zonesWhy(r.zoneSource, r.zoneMaxHr, AppLocalizations.of(context)),
      );

  // ─────────── ARCHETYPE BODY ───────────
  List<Widget> _body(BuildContext c, P p) {
    final l = AppLocalizations.of(c);
    switch (arch) {
      case Arch.strength:
        final top = r.strength.topSet;
        final rm = oneRepMax(top, bodyKg: r.bodyKg);
        return [
          if (top != null)
            Section(
              l?.activitySummaryTopSet ?? 'Top set',
              Surface(
                child: Row(children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                        color: p.wash(C.yellow), borderRadius: R.rMd),
                    child: Icon(LucideIcons.trophy,
                        size: 19, color: p.on(C.yellow)),
                  ),
                  const SizedBox(width: S.x3),
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                              exerciseByKey(top.exerciseKey)?.labelFor(
                                      Localizations.localeOf(c).languageCode) ??
                                  top.exerciseKey,
                              style: F.body.copyWith(
                                  color: p.ink, fontWeight: FontWeight.w600)),
                          if (rm != null) Row(children: [
                            Flexible(
                                child: Text(
                                    () {
                                      final imp = _u?.isImperial == true;
                                      final n = (imp
                                              ? _u!.weightValue(rm)
                                              : rm)
                                          .round();
                                      final unit = imp ? 'lb' : 'kg';
                                      if (wholeBodyLifts
                                          .contains(top.exerciseKey)) {
                                        return l?.activitySummaryOneRepMaxAdded(
                                                n, unit) ??
                                            '1RM estimate +$n $unit';
                                      }
                                      return l?.activitySummaryOneRepMax(
                                              n, unit) ??
                                          '1RM estimate $n $unit';
                                    }(),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: F.over.copyWith(color: p.ink3))),
                          ]),
                        ]),
                  ),
                    const SizedBox(width: S.x2),
                    // The row rule: the name gives way, the measurement keeps
                    // its natural width and sits flush at the card edge.
                    Text(
                      '${loadSign(top.exerciseKey)}${_kg(c, top.loadKg!)} × ${top.reps}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: F.n17.copyWith(color: p.ink)),
                ]),
              ),
            ),
          if (!r.strength.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: S.x4),
              child: Builder(builder: (_) {
                final keys = r.strength.exercises;
                final saved =
                    listEquals(_routineSavedFor, keys) ||
                        hasRoutine(loadRoutines(), keys);
                return Surface(
                  child: Pressable(
                    onTap: saved
                        ? null
                        : () => _saveRoutine(keys),
                    child: Row(children: [
                      Icon(saved ? LucideIcons.check : LucideIcons.bookmarkPlus,
                          size: 17, color: p.ink2),
                      const SizedBox(width: S.x3),
                      Expanded(
                          child: Text(
                              saved
                                  ? (l?.activityRoutineSaved ??
                                      'Saved as a routine')
                                  : (l?.activityRoutineSave ??
                                      'Save as routine'),
                              style: F.body.copyWith(color: p.ink))),
                    ]),
                  ),
                );
              }),
            ),
          if (r.strength.hasUnloadedSets)
            Padding(
              padding: const EdgeInsets.only(top: S.x4),
              child: StatusCard(
                l?.activitySummarySomeSetsNoLoadTitle ??
                    'Some sets had no load',
                l?.activitySummarySomeSetsNoLoadBody ??
                    'Counted in sets and reps, but left out of volume.',
                icon: LucideIcons.info,
              ),
            ),
        ];

      // A pacer is not a measurement and a mood picker with nowhere to write
      // is not a question — `sessions` has no mood column and `journal_metric`
      // is per-day, not per-session. Both were removed rather than explained.
      case Arch.flow:
        return const [];

      case Arch.match:
        return [
          if (r.gameScore.isNotEmpty)
            Section(
              l?.activitySummaryScore ?? 'Score',
              Surface(
                pad: const EdgeInsets.symmetric(horizontal: S.x4),
                child: Column(children: [
                  for (var i = 0; i < r.gameScore.length; i++) ...[
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: S.x3),
                      child: Row(children: [
                        Expanded(
                            child: Text(
                                l?.activitySummaryGameSetLabel(i + 1) ??
                                    'Set ${i + 1}',
                                style: F.body.copyWith(color: p.ink3))),
                        Text('${r.gameScore[i].$1} — ${r.gameScore[i].$2}',
                            style: F.n17.copyWith(
                                color: r.gameScore[i].$1 > r.gameScore[i].$2
                                    ? p.on(a.color)
                                    : p.ink3)),
                      ]),
                    ),
                    if (i < r.gameScore.length - 1)
                      Divider(color: p.line, height: 1),
                  ],
                ]),
              ),
            ),
        ];

      case Arch.route ||
            Arch.journey ||
            Arch.laps ||
            Arch.interval ||
            Arch.basic:
        return const [];
    }
  }

  List<Widget> _zoneSection(P p) => r.zoneMinutes.length != 5
      ? const []
      : [
          Section(
              AppLocalizations.of(context)?.activitySummaryHeartRateZones ??
                  'Heart-rate zones',
              Surface(child: _zoneFrame(p))),
        ];

  /// [v] is always in kg (storage unit); [_u] converts + rounds for display
  /// the same way its edit-field does.
  String _kg(BuildContext c, double v) => loadText(c, v, _u);

  /// A fixed-column table header: shrinks rather than wrapping mid-word.
  Widget _colHead(P p, String text, double width, {bool right = false}) =>
      SizedBox(
        width: width,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: right ? Alignment.centerRight : Alignment.centerLeft,
          child: Text(text, style: F.over.copyWith(color: p.ink3)),
        ),
      );

  /// One line at any text size: the fixed columns leave little room at 2x.
  Widget _fitClock(int sec, Color color) => FittedBox(
      fit: BoxFit.scaleDown,
      alignment: AlignmentDirectional.centerStart,
      child: Text(clock(sec), style: F.cap.copyWith(color: color)));

  // ─────────────────── SPLITS ───────────────────
  // "Splits" is whatever this archetype breaks into: kilometres for a run,
  // sets for a lift, rounds for HIIT, laps for a swim.
  /// The per-round work/rest/HR table. Shared by the interval-sport detail tab
  /// and any measured session that opted into intervals (a run with rounds), so
  /// the two render the record identically. Caller guarantees rounds are
  /// present.
  List<Widget> _roundsTable(BuildContext c, P p) {
    final l = AppLocalizations.of(c);
    // Columns grow with the text size.
    final k =
        (MediaQuery.textScalerOf(c).scale(11) / 11).clamp(1.0, 2.0);
    // The heart-rate column exists only when the rounds carry one. A header
    // over four blank cells reads as "your heart stopped".
    final anyHr = r.rounds.any((x) => x.avgHr != null);
    return [
      Surface(
        pad: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x3),
        child: Column(children: [
          Row(children: [
            _colHead(p, l?.activitySummaryRoundHeader ?? 'R',
                34 * k),
            Expanded(
                child: Text(l?.activitySummaryWorkHeader ?? 'WORK',
                    style: F.over.copyWith(color: p.ink3))),
            Expanded(
                child: Text(l?.activitySummaryRestHeader ?? 'REST',
                    style: F.over.copyWith(color: p.ink3))),
            if (anyHr)
              _colHead(p, l?.activitySummaryAvgBpm ?? 'AVG BPM',
                  52 * k, right: true),
          ]),
          const SizedBox(height: S.x2),
          for (var i = 0; i < r.rounds.length; i++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: S.x1),
              child: Row(children: [
                SizedBox(
                  width: 34 * k,
                  child: Container(
                    width: 22 * k,
                    height: 22 * k,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                        color: p.wash(C.red), borderRadius: R.rSm),
                    child: Text('${i + 1}',
                        style: F.over.copyWith(color: p.on(C.red))),
                  ),
                ),
                Expanded(
                    child: _fitClock(r.rounds[i].workSec, p.ink)),
                Expanded(
                    child: _fitClock(r.rounds[i].restSec, p.ink3)),
                if (anyHr)
                  SizedBox(
                    width: 52 * k,
                    child: Text(r.rounds[i].avgHr?.toString() ?? '',
                        textAlign: TextAlign.right,
                        style: F.cap.copyWith(
                            color: p.ink, fontWeight: FontWeight.w600)),
                  ),
              ]),
            ),
        ]),
      ),
    ];
  }

  List<Widget> _splits(BuildContext c, P p) {
    final l = AppLocalizations.of(c);
    final k =
        (MediaQuery.textScalerOf(c).scale(11) / 11).clamp(1.0, 2.0);
    // Intervals added to a run/ride (not a dedicated interval sport) show their
    // rounds under the splits, so the record is visible for a measured session
    // just as it is for HIIT.
    final extraRounds =
        arch != Arch.interval && r.rounds.isNotEmpty ? _roundsTable(c, p) : const <Widget>[];
    switch (arch) {
      case Arch.route || Arch.journey:
        if (r.splits.isEmpty) {
          return [
            StatusCard(
              l?.activitySummaryNoSplitsTitle ?? 'No splits for this session',
              l?.activitySummaryNoSplitsBody ??
                  'Splits need a recorded distance.',
              icon: LucideIcons.list,
            ),
            ...extraRounds,
          ];
        }
        // PACE, not duration. The route tracker emits a trailing PARTIAL split
        // for whatever is left over — 0.4 km in 144 s — and this table printed
        // the 144 as if it were a kilometre's pace, so the last row of every
        // run read 2:24 and became the fastest-split reference every real
        // kilometre was drawn against. `KmSplit.km` was on the record the
        // whole time and read by nothing.
        // Cut in the reader's unit. A result carrying only kilometre splits
        // shows those, and the note under the table says so.
        final imperial = _u?.isImperial ?? false;
        final inMiles = imperial && r.splitsMi.isNotEmpty;
        final splits = inMiles ? r.splitsMi : r.splits;
        final paces = <double?>[
          for (final s in splits) s.km <= 0 ? null : s.sec / s.km,
        ];
        final measured = [for (final v in paces) ?v];
        final fastest = measured.isEmpty
            ? null
            : measured.reduce((x, y) => x < y ? x : y);
        return [
          Surface(
            pad: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x3),
            child: Column(children: [
              Row(children: [
                _colHead(p, inMiles ? _distanceUnit.toUpperCase() : l?.activitySummaryKm ?? 'KM',
                    26 * k),
                _colHead(p, l?.activitySummaryPace ?? 'PACE',
                    46 * k),
                const Expanded(child: SizedBox()),
                _colHead(p, l?.activitySummaryHr ?? 'HR',
                    44 * k, right: true),
              ]),
              const SizedBox(height: S.x2),
              for (var i = 0; i < splits.length; i++)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: S.x1),
                  child: Row(children: [
                    SizedBox(
                        width: 26 * k,
                        // A partial split is not kilometre N — it is the
                        // 0.4 km that was left, and it says so.
                        child: Text(
                            splits[i].km >= .95
                                ? '${i + 1}'
                                : displayFixed(splits[i].km, 1),
                            style: F.cap.copyWith(color: p.ink3))),
                    SizedBox(
                        width: 46 * k,
                        child: Text(
                            paces[i] == null
                                ? ''
                                : UnitsController.formatPace(paces[i]!) ?? '',
                            style: F.cap.copyWith(
                                color: p.ink, fontWeight: FontWeight.w600))),
                    Expanded(
                        child: fastest == null || paces[i] == null
                            ? const SizedBox()
                            : PaceBar(fastest / paces[i]!, C.green)),
                    SizedBox(
                        width: 44 * k,
                        child: Text(splits[i].avgHr?.toString() ?? '',
                            textAlign: TextAlign.right,
                            style: F.cap.copyWith(color: p.ink2))),
                  ]),
                ),
              if (imperial && !inMiles)
                Padding(
                  padding: const EdgeInsets.only(top: S.x2),
                  child: Text(
                      l?.activitySummarySplitsPerKm ??
                          'Splits are per kilometre, pace in min/km.',
                      style: F.cap.copyWith(color: p.ink3)),
                ),
            ]),
          ),
          ...extraRounds,
        ];

      case Arch.strength:
        if (r.strength.isEmpty) {
          return [
            StatusCard(
              l?.activitySummaryNoSetsTitle ?? 'No sets logged',
              l?.activitySummarySetsLoggedZero ?? '0 sets logged.',
              icon: LucideIcons.dumbbell,
            ),
          ];
        }
        return [
          for (final key in r.strength.exercises) ...[
            Section(
              exerciseByKey(key)
                      ?.labelFor(Localizations.localeOf(c).languageCode) ??
                  key,
              Surface(
                pad: const EdgeInsets.symmetric(horizontal: S.x4),
                child: Column(children: [
                  for (var i = 0;
                      i < r.strength.forExercise(key).length;
                      i++) ...[
                    _setRow(
                        p, i + 1, r.strength.forExercise(key)[i], key, i),
                    if (i < r.strength.forExercise(key).length - 1)
                      Divider(color: p.line, height: 1),
                  ],
                ]),
              ),
              action: l?.strengthProgressAction ?? 'Progress',
              onAction: () => Navigator.of(c).push(MaterialPageRoute<void>(
                  builder: (_) => ExerciseProgressScreen(key))),
            ),
          ],
        ];

      case Arch.interval:
        if (r.rounds.isEmpty) {
          return [
            StatusCard(l?.activitySummaryNoRoundsTitle ?? 'No rounds recorded',
                l?.activitySummaryNoRoundsBody ?? '0 rounds logged.',
                icon: LucideIcons.timer),
          ];
        }
        return _roundsTable(c, p);

      case Arch.laps:
        if (r.lapSecs.isEmpty) {
          return [
            StatusCard(l?.activitySummaryNoLapsTitle ?? 'No laps counted',
                l?.activitySummaryNoLapsBody ?? '0 laps tapped.',
                icon: LucideIcons.waves),
          ];
        }
        final valid = [for (final t in r.lapSecs) if (t > 0) t];
        final fastest =
            valid.isEmpty ? 0 : valid.reduce((x, y) => x < y ? x : y);
        return [
          Surface(
            pad: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x3),
            child: Column(children: [
              Row(children: [
                _colHead(p, l?.activitySummaryLapHeader ?? 'LAP',
                    34 * k),
                _colHead(p, l?.activitySummaryTimeHeader ?? 'TIME',
                    52 * k),
                Expanded(
                    child: Text(
                        l?.activitySummarySpeedVsFastest ?? 'SPEED vs FASTEST',
                        textAlign: TextAlign.right,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: F.over.copyWith(color: p.ink3))),
              ]),
              const SizedBox(height: S.x2),
              for (var i = 0; i < r.lapSecs.length; i++)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: S.x1),
                  child: Row(children: [
                    SizedBox(
                        width: 34 * k,
                        child: Text('${i + 1}',
                            style: F.cap.copyWith(color: p.ink3))),
                    SizedBox(
                        width: 52 * k,
                        child: Text(clock(r.lapSecs[i]),
                            style: F.cap.copyWith(
                                color: p.ink, fontWeight: FontWeight.w600))),
                    Expanded(
                        child: PaceBar(
                            r.lapSecs[i] <= 0 || fastest <= 0
                                ? 0
                                : fastest / r.lapSecs[i],
                            C.blue)),
                  ]),
                ),
            ]),
          ),
        ];

      // `_tabs` opens a Splits tab for these only when an intervals-on session
      // left rounds to show; otherwise there is no Splits tab and this is
      // unreachable. Match never has rounds (it can't run intervals).
      case Arch.flow || Arch.match || Arch.basic:
        return extraRounds;
    }
  }

  Future<void> _editSet(LoggedSet s, int n,
      [String? exerciseKey, int? setIndexInExercise]) async {
    // A retry is writing the sets as they were; an edit now would not be in it.
    if (_saving) return;
    final res = await showEditSetDialog(
      context,
      set: s,
      setIndex: n,
      units: _u,
    );
    if (!mounted || res == null) return;
    final updated = List<LoggedSet>.of(r.strength.sets);
    var idx = -1;
    if (exerciseKey != null && setIndexInExercise != null) {
      var count = 0;
      for (var j = 0; j < updated.length; j++) {
        if (updated[j].exerciseKey == exerciseKey) {
          if (count == setIndexInExercise) {
            idx = j;
            break;
          }
          count++;
        }
      }
    }
    if (idx < 0) idx = updated.indexOf(s);
    if (idx < 0) return;
    if (res.deleted) {
      updated.removeAt(idx);
    } else {
      updated[idx] = updated[idx].copyWith(
        loadKg: res.loadKg,
        clearLoadKg: res.loadKg == null,
        reps: res.reps,
        holdSec: res.holdSec,
        rpe: res.rpe,
        clearRpe: res.rpe == null,
      );
    }
    setState(() => _rated = r.copyWith(strength: StrengthLog(updated)));

    final sid = r.sessionId;
    // Taken before the write: leaving this screen meanwhile must not lose the
    // signal that tells the others to read the sets again.
    final app = appOf(context);
    if (sid != null) {
      try {
        await LocalDb.replaceStrengthSets(
          sid,
          strengthSetsToRows(updated),
        );
        app?.insightsRevision.value++;
      } catch (_) {
        if (mounted) {
          final l = AppLocalizations.of(context);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(uiText(context, 'Failed to save changes')),
              action: SnackBarAction(
                label: l?.reportSaveRetry ?? 'Try again',
                onPressed: () async {
                  try {
                    // The screen's current log, not this edit's snapshot: a
                    // later edit may have landed since and must not be undone.
                    await LocalDb.replaceStrengthSets(
                      sid,
                      strengthSetsToRows(r.strength.sets),
                    );
                    app?.insightsRevision.value++;
                  } catch (_) {
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content:
                              Text(uiText(context, 'Failed to save changes')),
                        ),
                      );
                    }
                  }
                },
              ),
            ),
          );
        }
      }
    }
  }

  Widget _setRow(P p, int n, LoggedSet s,
      [String? exerciseKey, int? setIndexInExercise]) {
    final l = AppLocalizations.of(context);
    return Pressable(
      onTap: () => _editSet(s, n, exerciseKey, setIndexInExercise),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x3),
        child: Row(children: [
          Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration:
                BoxDecoration(color: p.wash(C.purple), borderRadius: R.rSm),
            child: Text('$n', style: F.over.copyWith(color: p.on(C.purple))),
          ),
          const SizedBox(width: S.x3),
          Expanded(
            child: Text(
              s.isHold
                  ? '${holdText(context, s.holdSec!)} · '
                      '${s.loadKg == null ? uiText(context, 'Bodyweight') : '${loadSign(s.exerciseKey)}${_kg(context, s.loadKg!)}'}'
                  : s.loadKg == null
                      ? (l?.activitySummaryBodyweightReps(s.reps) ??
                          '${s.reps} reps · bodyweight')
                      : '${loadSign(s.exerciseKey)}${_kg(context, s.loadKg!)} × ${s.reps}',
              style: F.body.copyWith(color: p.ink),
            ),
          ),
          if (s.rpe != null)
            Text(l?.activitySummaryRpeValue(s.rpe!) ?? 'RPE ${s.rpe}',
                style: F.cap.copyWith(color: p.ink3)),
          if (s.volume != null) ...[
            const SizedBox(width: S.x3),
            Text(
              '${grouped(_u?.weightValue(s.volume!) ?? s.volume!)} '
              '${uiText(context, _u?.weightUnit ?? 'kg')}',
              style: F.cap
                  .copyWith(color: p.ink2, fontWeight: FontWeight.w600),
            ),
          ],
          const SizedBox(width: S.x2),
          Icon(LucideIcons.pencil, size: 13, color: p.ink3),
        ]),
      ),
    );
  }

  // ─────────────────── GRAPHS ───────────────────
  List<Widget> _graphs(BuildContext c, P p) {
    final l = AppLocalizations.of(c);
    final series = <(String, String, Color, List<double?>)>[
      if (r.hr.length > 1) ('Heart rate', 'bpm', C.red, r.hr),
      if (r.elevationM.length > 1)
        ('Elevation', _elevUnit, C.teal, _elevSeries(r.elevationM)),
    ];
    String title(String key) => key == 'Heart rate'
        ? (l?.activitySummaryHeartRateTitle ?? key)
        : (l?.activitySummaryElevationTitle ?? key);
    if (series.isEmpty) {
      // Same distinction the overview draws: a session with one minute in it
      // is too short to plot, which is not the band's fault and not fixable
      // from the sources list.
      return [
        if (r.hr.any((v) => v != null))
          StatusCard(
            l?.activitySummaryTooShortTitle ?? 'Too short to chart',
            l?.activitySummaryTooShortBody ??
                'One minute of heart rate is a point, not a line.',
            icon: LucideIcons.chartLine,
          )
        // MT-08 — same guard as `_noHrCard`: a plunge with no trace has a
        // reason, and "check band connection" is not it.
        else if (thermal)
          StatusCard(
            l?.activitySummaryNothingToPlot(
                  a.displayName(context).toLowerCase(),
                ) ??
                'Nothing to plot for this ${a.name.toLowerCase()}',
            _thermalWhy!,
            icon: _thermalIcon,
          )
        else if (r.avgHr != null || r.maxHr != null)
          _noTraceCard(c)
        else
          StatusCard(
            l?.activitySummaryNoSeriesTitle ?? 'No series to plot',
            l?.activitySummaryNoSeriesBody ??
                'This session recorded no per-minute streams.',
            fix: l?.activitySummaryCheckBandConnection ??
                'Check band connection',
            onFix: () => openProfile(c),
            icon: LucideIcons.chartLine,
          ),
      ];
    }
    return [
      for (final g in series)
        Padding(
          padding: const EdgeInsets.only(bottom: S.x3),
          child: Surface(
            child: Builder(builder: (_) {
              final axis = AxisSpec.of(g.$4.whereType<double>());
              return ChartFrame(
                title: title(g.$1),
                unit: g.$2,
                height: 110,
                yAxis: axis,
                xLabels: [l?.activitySummaryStart ?? 'Start', hms(r.duration)],
                // The gap belongs to the heart-rate trace, not to the altitude
                // the phone recorded alongside it.
                footnote: g.$1 == 'Heart rate' ? _traceNote : null,
                series: g.$4,
                child: CustomPaint(
                    size: Size.infinite,
                    painter: LineChart(g.$4, p.on(g.$3),
                        axis: axis, t: animate(context, 1))),
              );
            }),
          ),
        ),
    ];
  }
}

/// Heat, altitude and poor air, one line each, when the session had them.
/// Context for reading the heart rate above; it changes no number on this screen.
class ConditionsNote extends StatefulWidget {
  final ActivityResult r;
  const ConditionsNote(this.r, {super.key, this.read = workoutConditions});

  /// Swappable for tests.
  final Future<Conditions> Function(WorkoutRoute?, DateTime) read;

  @override
  State<ConditionsNote> createState() => _ConditionsNoteState();
}

class _ConditionsNoteState extends State<ConditionsNote>
    with AutomaticKeepAliveClientMixin {
  Conditions _cond = kNoConditions;

  @override
  void initState() {
    super.initState();
    _load();
  }

  // The lookup reads the whole route and may ask the network: once, not each
  // time the note scrolls back into view.
  @override
  bool get wantKeepAlive => true;

  // A draft summary has no session id yet, and is rebuilt with one once the
  // save lands: the lookup runs again for the saved workout, not just once.
  @override
  void didUpdateWidget(ConditionsNote old) {
    super.didUpdateWidget(old);
    if (old.r.sessionId != widget.r.sessionId) {
      _cond = kNoConditions;
      _load();
    }
  }

  // Nothing is drawn while it reads: most workouts have no note.
  Future<void> _load() async {
    final id = widget.r.sessionId;
    if (id == null) return;
    try {
      final repo = context.read<AppState>().repo;
      if (repo == null) return;
      final cond =
          await widget.read(await repo.getWorkoutRoute(id), widget.r.start);
      // The summary may have moved on to another session meanwhile.
      if (mounted && widget.r.sessionId == id) setState(() => _cond = cond);
    } catch (_) {} // a note about the weather is never worth an error
  }

  @override
  Widget build(BuildContext c) {
    super.build(c);
    final cond = _cond;
    final flags = conditionFlags(cond);
    if (!flags.hot && !flags.high && !flags.poorAir) {
      return const SizedBox.shrink();
    }
    final l = AppLocalizations.of(c);
    final u = unitsOf(c);
    final p = P.of(c);
    final lines = [
      if (flags.hot)
        () {
          final t = cond.feelsLikeC!;
          final temp = '${(u?.tempValue(t) ?? t).round()} ${u?.tempUnit ?? '°C'}';
          return l?.activityConditionsHot(temp) ??
              'Hot out: it felt like $temp. Heat can raise your heart rate '
                  'for the same effort, so this session may read higher '
                  'than it would on a cool day.';
        }(),
      if (flags.high)
        () {
          final alt = elevationText(cond.altitudeM!, u);
          return l?.activityConditionsAltitude(alt) ??
              'Up at $alt: thinner air can raise your heart rate for the '
                  'same effort.';
        }(),
      if (flags.poorAir)
        l?.activityConditionsAir('${cond.aqi!.round()}') ??
            'Air quality was poor (AQI ${cond.aqi!.round()}). That can '
                'raise heart rate for the same effort.',
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x3),
      child: Surface(
        elevation: 0,
        color: p.card2,
        child: Text(lines.join(' '),
            style: F.cap.copyWith(color: p.ink3, height: 1.5)),
      ),
    );
  }
}
