import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/strength_kcal_cap.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';

void main() {
  test('a 95 min lifting session is held to its Compendium energy cost', () {
    // 907 kcal from heart rate, 70 kg, 6.0 MET: 6 * 70 * 95/60 = 665.
    final kcal = capKcalAtMet(
        kcal: 907, met: 6.0, weightKg: 70, durationSec: 95 * 60);
    expect(kcal, closeTo(665, 0.01));
  });

  test('a lighter heart-rate figure is left alone', () {
    expect(
        capKcalAtMet(kcal: 300, met: 6.0, weightKg: 70, durationSec: 95 * 60),
        300);
  });

  test('no MET means no cap', () {
    expect(
        capKcalAtMet(kcal: 907, met: null, weightKg: 70, durationSec: 5700),
        907);
  });

  test('only strength sessions carry a ceiling', () {
    expect(hrKcalMetCeiling('Weight training'), 6.0);
    expect(hrKcalMetCeiling('Running'), isNull);
    expect(hrKcalMetCeiling(null), isNull);
  });
}
