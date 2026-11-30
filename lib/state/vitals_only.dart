// Settings › Vitals only: on hides the scores (readiness/recovery, strain,
// training load, stress, sleep need) on every tab, and in the widget,
// notifications and the AI coach, showing measured vitals instead. Scores are
// still calculated and saved either way.
//
// Read synchronously off [Prefs] and broadcast, like `WearableDisplay`, so the
// shell can swap the moment Settings flips it — no restart.

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'prefs.dart';

class VitalsOnlyMode extends ChangeNotifier {
  VitalsOnlyMode._();
  static final VitalsOnlyMode instance = VitalsOnlyMode._();

  bool get on => Prefs.getBool(Prefs.vitalsOnly, false);

  /// [on], read off the store rather than the [Prefs] cache: a headless
  /// sync or a background isolate never loaded that cache, and would read
  /// "off" for everyone.
  static Future<bool> stored() async {
    try {
      return (await SharedPreferences.getInstance())
              .getBool(Prefs.vitalsOnly) ??
          false;
    } catch (_) {
      return false;
    }
  }

  void set(bool on) {
    Prefs.setBool(Prefs.vitalsOnly, on);
    notifyListeners();
  }
}
