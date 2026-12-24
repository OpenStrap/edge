// The athlete type over time: which type was last resolved, which one the user
// was last told about, and the note when those differ. The rules are in
// lib/compute/athlete_type.dart.
import 'package:shared_preferences/shared_preferences.dart';

import '../compute/athlete_type.dart';
import '../compute/vo2max_standing_read.dart' show kVo2maxStandingWindowSec;
import '../data/day_label.dart';
import '../data/db.dart';
import '../l10n/athlete_type_text.dart';
import '../state/prefs.dart' show Prefs;
import '../state/vitals_only.dart';
import 'notification_center.dart';
import 'notification_event.dart';
import 'notification_prefs.dart';
import 'tap_router.dart';

/// The sides last resolved ([AthleteType.sides]): what the margins hold on to.
/// Written only by [checkAthleteTypeChange]; the screens just read it.
const String kAthleteTypeSidesKey = 'athlete_type.sides';

/// The sides of the type the user was last told about. Apart from the key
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

/// Store the current type and, when it is not the one the user was last told
/// about, say so. Called after a derive, never by a screen. True iff a note was
/// shown. The first type ever is stored silently, and a missing axis changes
/// nothing. [load] is for tests.
Future<bool> checkAthleteTypeChange(
  Map<String, dynamic> profile, {
  bool allowPermissionPrompt = true,
  void Function(String line)? log,
  Future<AthleteReadings> Function() load = loadAthleteReadings,
}) async {
  try {
    if (await VitalsOnlyMode.stored()) return false; // the card is hidden there
    // A headless run may have written these from its own isolate; a stale copy
    // would tell the same change again.
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final type = athleteTypeOf(await load(), profile).type;
    if (type == null) return false;
    await prefs.setString(kAthleteTypeSidesKey, type.sides);
    final told = AthleteType.fromSides(prefs.getString(kAthleteTypeToldKey));
    if (told == type) return false;
    // With the switch off the type is followed silently: turning it on later
    // must not announce a change from months ago.
    if (told == null || !(await NotificationPrefs.load()).recoveryEnabled) {
      await prefs.setString(kAthleteTypeToldKey, type.sides);
      return false;
    }
    final day = todayLabel();
    final shown = await NotificationCenter.instance.emit(
      NotificationEvent(
        dedupeKey: '$day:athlete_type:${type.sides}',
        category: NotifCategory.recovery,
        title: 'Your athlete type changed',
        body: athleteTypeChangeBody(told, type),
        date: day,
        route: kRouteAthleteType,
      ),
      allowPermissionPrompt: allowPermissionPrompt,
      // Asked again just before it shows, and it cannot await: the stored
      // value, off the store read above.
      stillWanted: () => !(prefs.getBool(Prefs.vitalsOnly) ?? false),
    );
    // Only a note that was really shown counts as told: one held back by quiet
    // hours is tried again after the next derive.
    if (shown) {
      await prefs.setString(kAthleteTypeToldKey, type.sides);
      log?.call('[notify] athlete type ${told.label} to ${type.label}');
    }
    return shown;
  } catch (e) {
    log?.call('[notify] athlete type skipped: $e');
    return false;
  }
}
