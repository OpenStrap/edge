// One skin-temperature wording for Health › Vitals and Today's no-scores tile,
// so the two cannot disagree. A z (SD from your own nights) is never
// converted; a degree deviation is, with no +32 offset.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/screens/health_screen.dart';

void main() {
  test('a z reads in SD, signed, vs your own nights', () {
    final t = skinTempText({'value': 0.42})!;
    expect(t.value, '+0.42');
    expect(t.unit, 'SD');
    expect(t.sub, contains('vs your own nights'));
  });

  test('degrees in metric', () {
    final t = skinTempText({'dev_c': -0.3},
        units: UnitsController.seed(UnitSystem.metric))!;
    expect(t.value, '−0.3');
    expect(t.unit, '°C');
  });

  test('degrees in imperial scale by 9/5 with no offset', () {
    final t = skinTempText({'dev_c': 0.5},
        units: UnitsController.seed(UnitSystem.imperial))!;
    expect(t.value, '+0.9');
    expect(t.unit, '°F');
  });

  test('a provisional reading says so first', () {
    expect(skinTempText({'value': 0.1, 'provisional': true})!.sub,
        startsWith('Provisional · '));
  });

  test('nothing measured is null, never a zero', () {
    expect(skinTempText(null), isNull);
    expect(skinTempText({'value': null}), isNull);
  });
}
