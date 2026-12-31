// Settings › Vitals only: on hides the scores (readiness/recovery, strain,
// training load, stress, sleep need) on every tab, and in the widgets, Watch,
// Siri, notifications, exports and the AI coach, showing measured vitals
// instead. Scores are still calculated and saved either way.
//
// Read synchronously off [Prefs] and broadcast, like `WearableDisplay`, so the
// shell can swap the moment Settings flips it — no restart.
//
// THE CONTRACT, for anything new that shows or sends a number:
//  * Is it keyed? Ask [hides] (UI isolate) or [isScore] + [stored]
//    (background, headless, isolates). Never a local `key == 'strain'` list:
//    a score added to [scoreKeys] must reach every surface at once.
//  * A screen that stays mounted listens to [instance] and rebuilds.
//  * Anything that runs off the UI isolate reads [stored], never [on]: the
//    [Prefs] cache is not loaded there and reads "off" for everyone.
//  * Hidden is not blank: where a score had a slot, a vital takes it (see the
//    Home tile and the Vitals widget face), or the slot goes.

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'prefs.dart';

/// Whether [key] is a score, whatever the setting. See
/// [VitalsOnlyMode.scoreKeys].
bool isScoreKey(String key) => VitalsOnlyMode.scoreKeys.contains(key);

class VitalsOnlyMode extends ChangeNotifier {
  VitalsOnlyMode._();
  static final VitalsOnlyMode instance = VitalsOnlyMode._();

  /// Every key that names a score rather than a measurement, in each of the
  /// namespaces a surface filters by: `metric_series` keys, chart/sweep keys
  /// (`recovery` is the chart key for `readiness`), the active wearable's
  /// rows and a device's own scores.
  static const Set<String> scoreKeys = {
    // Readiness / recovery, and the today-headline fields that only exist to
    // describe it (`todayHeadlineOf`).
    'readiness', 'readiness_z', 'recovery', 'readiness_score',
    'readiness_provisional', 'readiness_update', 'recovery_state',
    'recovery_update',
    // Strain and the load figures built on it.
    'strain', 'trimp', 'trimp_net', 'load', 'acwr', 'ctl', 'atl', 'tsb',
    // Stress.
    'stress',
    // Sleep need / debt, and a device's own sleep score.
    'sleep_need', 'sleep_need_min', 'sleep_debt_min', 'sleep_debt_need_sri',
    'sleep_score',
    'body_battery', 'recovery_indicator', 'ans_status', 'ans_rate',
    // A device's own activity score (Helio's PAI).
    'pai_daily', 'pai_total',
    // A target worked back from the sleep need (the briefing's bedtime).
    'recommended_bedtime',
  };


  bool get on => Prefs.getBool(Prefs.vitalsOnly, false);

  /// True when [key] is a score and Vitals only is on: the one check a
  /// surface filtering by key makes.
  bool hides(String key) => on && isScoreKey(key);

  /// [keys] without the ones [hides] drops, in order.
  List<String> visible(Iterable<String> keys) =>
      [for (final k in keys) if (!hides(k)) k];

  /// [on], read off the store rather than the [Prefs] cache: a headless
  /// sync or a background isolate never loaded that cache, and would read
  /// "off" for everyone. An unreadable store fails closed: scores stay
  /// hidden rather than leaking to someone who turned them off.
  static Future<bool> stored() async {
    try {
      return (await SharedPreferences.getInstance())
              .getBool(Prefs.vitalsOnly) ??
          false;
    } catch (_) {
      return true;
    }
  }

  void set(bool on) {
    Prefs.setBool(Prefs.vitalsOnly, on);
    notifyListeners();
  }

  /// The store was rewritten under the cache (a backup restore reloaded
  /// [Prefs]): tell every listener, since [on] may have changed without [set].
  void reloaded() => notifyListeners();
}
