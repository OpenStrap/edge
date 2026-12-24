import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/screens/day_timeline.dart';

void main() {
  test('timeline readings follow the unit setting', () {
    final imperial = UnitsController.seed(UnitSystem.imperial);
    final metric = UnitsController.seed(UnitSystem.metric);
    expect(observationText(37.0, '°C', imperial), '98.6 °F');
    expect(observationText(70.3, 'kg', imperial), '155 lb');
    expect(observationText(498, 'ohm', imperial), '498 ohm');
    expect(observationText(37.0, '°C', metric), '37 °C');
    expect(observationText(70.3, 'kg', null), '70.3 kg');
  });
}
