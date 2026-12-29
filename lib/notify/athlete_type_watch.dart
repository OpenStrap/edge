// The athlete type over time: which type was last resolved, which one the user
// was last told about, and the note when those differ. The rules are in
// lib/compute/athlete_type.dart.
import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../compute/athlete_type.dart';
import '../compute/vo2max_standing_read.dart' show kVo2maxStandingWindowSec;
import '../data/day_label.dart';
import '../data/db.dart';
import '../l10n/athlete_type_text.dart';
import '../state/prefs.dart' show Prefs;
import '../state/vitals_only.dart';
import '../sync/reset_gate.dart';
import 'fired_keys.dart';
import 'notification_center.dart';
import 'notification_event.dart';
import 'notification_prefs.dart';
import 'tap_router.dart';

/// The sides last resolved ([AthleteType.sides]): what the margins hold on to.
/// Written only by [checkAthleteTypeChange]; the screens just read it.
const String kAthleteTypeSidesKey = 'athlete_type.sides';

/// The type the user was last told about, as `sides:count`; the count goes up
/// each time it is set, so every change has its own number. Apart from the key
/// above because a note held back by quiet hours has to be sent later, while
/// the margins must already follow the new type.
const String kAthleteTypeToldKey = 'athlete_type.told';

/// The readings behind the type, off the stored session rows. Health, the
/// type's own screen and the check below all use this, so they cannot disagree.
Future<AthleteReadings> loadAthleteReadings() async {
  final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  await LocalDb.clearPreGuardVo2maxEstimates();
  final rows =
      await LocalDb.sessionsInRange(nowSec - kVo2maxStandingWindowSec, nowSec);
  final prefs = await SharedPreferences.getInstance();
  return readAthleteReadings(rows,
      nowSec: nowSec,
      previous: AthleteType.fromSides(prefs.getString(kAthleteTypeSidesKey)));
}

/// [checkAthleteTypeChange] is running. Derives can finish close together, and
/// two checks reading the same stored type would both act on it. One asked for
/// meanwhile runs right after, since this one may have read before it.
bool _checking = false;
Future<bool> Function()? _again;

/// Store the current type and, when it is not the one the user was last told
/// about, say so. Called after a derive, never by a screen. True iff a note was
/// shown. The first type ever is stored silently, and a missing axis changes
/// nothing. [load] is for tests.
Future<bool> checkAthleteTypeChange(
  Map<String, dynamic> profile, {
  void Function(String line)? log,
  Future<AthleteReadings> Function() load = loadAthleteReadings,
}) async {
  if (_checking) {
    _again = () => checkAthleteTypeChange(profile, log: log, load: load);
    return false;
  }
  _checking = true;
  // A "delete everything" that starts while this waits must not get its wiped
  // store written to, or a note about the deleted data.
  final gen = ResetGate.generation;
  bool wiped() => ResetGate.changedSince(gen);
  try {
    if (await VitalsOnlyMode.stored()) return false; // the card is hidden there
    // READ. Reloaded: a headless run may have written these from its own
    // isolate, and a stale copy would tell the same change again.
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final type = athleteTypeOf(await load(), profile).type;
    if (type == null || wiped()) return false;
    final (told, count) = _parseTold(prefs.getString(kAthleteTypeToldKey));

    // The margins follow the new type at once. Losing this write loses no
    // change: what is owed is decided by the told type alone.
    if (!await prefs.setString(kAthleteTypeSidesKey, type.sides)) {
      log?.call('[notify] athlete type: sides not stored');
    }
    Future<void> markTold() async {
      if (wiped()) return;
      if (!await prefs.setString(
          kAthleteTypeToldKey, '${type.sides}:${count + 1}')) {
        log?.call('[notify] athlete type: told type not stored');
      }
    }

    // DECIDE.
    if (told == type) return false;
    // With the switch off the type is followed silently: turning it on later
    // must not announce a change from months ago.
    if (told == null || !(await NotificationPrefs.load()).recoveryEnabled) {
      await markTold();
      return false;
    }

    // EMIT. The count makes the key name this one change: the same on every
    // retry, and a new one if the type later goes back and changes again. No
    // date in it, so a change that was shown can never be shown on another day.
    final key = 'athlete_type:${count + 1}:${type.sides}';
    final shown = await NotificationCenter.instance.emit(
      NotificationEvent(
        dedupeKey: key,
        category: NotifCategory.recovery,
        title: 'Your athlete type changed',
        body: athleteTypeChangeBody(told, type),
        date: todayLabel(),
        route: kRouteAthleteType,
      ),
      // Never worth asking for: this can run with the app in the background.
      allowPermissionPrompt: false,
      // Asked again just before it shows, and it cannot await: the stored
      // value, off the store read above.
      stillWanted: () =>
          !wiped() && !(prefs.getBool(Prefs.vitalsOnly) ?? false),
    );

    // STORE, and only for a note that was really shown: one held back by quiet
    // hours is tried again after the next derive. One already fired but still
    // not marked told lost its write last time, so it is marked now.
    if (shown || await const FiredKeyStore().hasFired(key)) await markTold();
    if (shown) log?.call('[notify] athlete type ${told.label} to ${type.label}');
    return shown;
  } catch (e) {
    log?.call('[notify] athlete type skipped: $e');
    return false;
  } finally {
    _checking = false;
    if (_again case final again?) {
      _again = null;
      unawaited(again());
    }
  }
}

/// The told type and how many times it has been set, from `HHL:3`.
(AthleteType?, int) _parseTold(String? stored) {
  final parts = (stored ?? '').split(':');
  return (
    AthleteType.fromSides(parts.first),
    parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0,
  );
}
