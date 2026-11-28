import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gps/route_models.dart';
import 'package:openstrap_edge/ui2/screens/workout_screen.dart' show routeEffortAlong;

RoutePoint _p(int i, int tsMs) =>
    RoutePoint(seq: i, tsMs: tsMs, lat: 0, lng: i * 1e-4);

void main() {
  const t0 = 1700000000000;
  final pts = [for (var i = 0; i < 5; i++) _p(i, t0 + i * 10000)];

  test('effort follows heart rate across the session range', () {
    final hr = [
      for (var i = 0; i < 5; i++) HrSample(tsMs: t0 + i * 10000, hr: 100 + i * 20),
    ];
    expect(routeEffortAlong(pts, hr), [0.0, 0.25, 0.5, 0.75, 1.0]);
  });

  test('a short gap carries the last reading, a long one gives up', () {
    final some = [
      HrSample(tsMs: t0, hr: 100),
      HrSample(tsMs: t0 + 10000, hr: 140),
      HrSample(tsMs: t0 + 20000, hr: 120),
    ];
    // points 3 and 4 are more than 30 s from any sample? no: 10 s and 20 s.
    expect(routeEffortAlong(pts, some), isNotNull);
    final far = [HrSample(tsMs: t0 - 600000, hr: 100)];
    expect(routeEffortAlong(pts, far), isNull);
  });

  test('no heart rate or too few points is null, never a made-up line', () {
    expect(routeEffortAlong(pts, const []), isNull);
    expect(routeEffortAlong([pts.first], [HrSample(tsMs: t0, hr: 100)]), isNull);
  });
}
