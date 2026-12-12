import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/step_counter_probe.dart';

void main() {
  test('nothing observed reports nothing', () {
    expect(StepCounterProbe().takeSummary(), isNull);
  });

  test('a counter that never moves shows up as zeros or no changes', () {
    final p = StepCounterProbe()
      ..observe(0)
      ..observe(0)
      ..observe(0);
    expect(p.takeSummary(), 'records=3 zero=3 changes=0 advance=0');
    final q = StepCounterProbe()
      ..observe(500)
      ..observe(500);
    expect(q.takeSummary(), 'records=2 zero=0 changes=0 advance=0');
  });

  test('a moving counter reports how many times and how far', () {
    final p = StepCounterProbe()
      ..observe(100)
      ..observe(100)
      ..observe(104)
      ..observe(110);
    expect(p.takeSummary(), 'records=4 zero=0 changes=2 advance=10');
  });

  test('the u16 wrap counts as forward steps, a backwards jump does not', () {
    final wrap = StepCounterProbe()
      ..observe(65534)
      ..observe(3);
    expect(wrap.takeSummary(), 'records=2 zero=0 changes=1 advance=5');
    final reset = StepCounterProbe()
      ..observe(9000)
      ..observe(10);
    expect(reset.takeSummary(), 'records=2 zero=0 changes=1 advance=0');
  });

  test('taking the summary starts the next offload from scratch', () {
    final p = StepCounterProbe()
      ..observe(1)
      ..observe(2);
    expect(p.takeSummary(), isNotNull);
    expect(p.takeSummary(), isNull);
    p.observe(50);
    // The first record of a new offload has nothing to difference against.
    expect(p.takeSummary(), 'records=1 zero=0 changes=0 advance=0');
  });
}
