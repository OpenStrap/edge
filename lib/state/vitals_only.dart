// Settings › Vitals only: off is the four tabs, on hides the scores and shows
// one screen of vitals. Scores are still calculated and saved either way.
//
// Read synchronously off [Prefs] and broadcast, like `WearableDisplay`, so the
// shell can swap the moment Settings flips it — no restart.

import 'package:flutter/foundation.dart';

import 'prefs.dart';

class VitalsOnlyMode extends ChangeNotifier {
  VitalsOnlyMode._();
  static final VitalsOnlyMode instance = VitalsOnlyMode._();

  bool get on => Prefs.getBool(Prefs.vitalsOnly, false);

  void set(bool on) {
    Prefs.setBool(Prefs.vitalsOnly, on);
    notifyListeners();
  }
}
