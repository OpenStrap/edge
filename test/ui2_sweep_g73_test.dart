// Workout screens: miles splits, comma decimals, and the chart axis clock.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gps/ghost_math.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/state/locale_controller.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/activity/ghost.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('ghost splits are numbered in the split length given', () {
    const mile = 1609.344;
    expect(ghostSplitKm(const GhostSplit(2, mile, 2 * mile, 500, 500), mile), '2');
    expect(ghostSplitKm(const GhostSplit(1, 0, 804.672, 250, 250), mile), '0.0-0.5');
  });

  test('distances and loads use the display decimal separator', () {
    SharedPreferences.setMockInitialValues({});
    final controller = LocaleController.seed('de')..useForPresentation();
    addTearDown(controller.dispose);
    expect(ghostGapText(1234), '1,2 km');
    expect(UnitsController.seed(UnitSystem.metric).distance(5000), '5,00 km');
    expect(formatStrengthWeight(62.5), '62,5');
    expect(formatStrengthWeight(62.25), '62,25');
    expect(formatStrengthWeight(60), '60');
  });

  test('the day axis follows the clock setting', () {
    addTearDown(ClockFormatController.debugReset);
    ClockFormatController.seed(ClockFormat.h24);
    expect(dayAxisLabels(), ['00:00', '12:00', '24:00']);
    ClockFormatController.seed(ClockFormat.h12);
    expect(dayAxisLabels(), ['12:00 AM', '12:00 PM', '12:00 AM']);
  });
}
