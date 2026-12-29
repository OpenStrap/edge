import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gps/route_models.dart';
import 'package:openstrap_edge/ui2/screens/workout_screen.dart'
    show routeClimb, routeEffortAlong;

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

  test('a point takes the sample nearest its own time, in any fix order', () {
    final p = [_p(0, t0 + 120000), _p(1, t0)];
    final hr = [HrSample(tsMs: t0, hr: 100), HrSample(tsMs: t0 + 120000, hr: 180)];
    expect(routeEffortAlong(p, hr), [1.0, 0.0]);
  });

  test('a route that starts without a reading is not filled from a later one', () {
    final p = [for (var i = 0; i < 4; i++) _p(i, t0 + i * 60000)];
    final hr = [
      HrSample(tsMs: t0 + 120000, hr: 150),
      HrSample(tsMs: t0 + 180000, hr: 170),
    ];
    expect(routeEffortAlong(p, hr), isNull);
  });

  test('effort scales across all the heart-rate samples it was given, not just the matched ones', () {
    final p = [_p(0, t0 + 60000), _p(1, t0 + 120000)];
    final hr = [
      HrSample(tsMs: t0, hr: 100),
      HrSample(tsMs: t0 + 60000, hr: 140),
      HrSample(tsMs: t0 + 120000, hr: 180),
    ];
    expect(routeEffortAlong(p, hr), [0.5, 1.0]);
  });

  test('a strap that goes quiet for minutes mid-route gives no line', () {
    final p = [for (var i = 0; i < 6; i++) _p(i, t0 + i * 60000)];
    final hr = [
      HrSample(tsMs: t0, hr: 100),
      HrSample(tsMs: t0 + 60000, hr: 120),
      HrSample(tsMs: t0 + 300000, hr: 150),
    ];
    // point 4 sits 3 minutes after the last reading, over the 2 minute limit.
    expect(routeEffortAlong(p, hr), isNull);
  });

  test('a quiet spell of exactly two minutes still draws, a hair more does not', () {
    List<RoutePoint> at(List<int> secs) =>
        [for (var i = 0; i < secs.length; i++) _p(i, t0 + secs[i] * 1000)];
    final hr = [
      HrSample(tsMs: t0, hr: 100),
      HrSample(tsMs: t0 + 180000, hr: 160),
    ];
    // point 2 is exactly 120 s after the last reading: allowed.
    expect(routeEffortAlong(at([0, 60, 120, 180]), hr), isNotNull);
    // point 2 is 122 s after it: refused.
    expect(routeEffortAlong(at([0, 61, 122, 180]), hr), isNull);
  });

  test('the carry limit counts from the reading itself, not the last matched point', () {
    final p = [for (final ms in [0, 30000, 150000, 240000]) _p(0, t0 + ms)];
    final hr = [
      HrSample(tsMs: t0, hr: 100),
      HrSample(tsMs: t0 + 240000, hr: 180),
    ];
    // point 3 is 150 s after the reading it would carry, over the 2 minute limit.
    expect(routeEffortAlong(p, hr), isNull);
  });

  test('one fix without altitude does not hide or distort the climb', () {
    RoutePoint at(int i, double? alt) =>
        RoutePoint(seq: i, tsMs: t0 + i * 1000, lat: 0, lng: i * 1e-4, alt: alt);
    final c = routeClimb(
        [at(0, null), at(1, 900), at(2, 910), at(3, null), at(4, 905)])!;
    // Unplaceable on a chart that spreads them evenly.
    expect(c.alt, isEmpty);
    expect(c.up, 10);
    expect(c.down, 5);
    expect(routeClimb([at(0, 900), at(1, null)]), isNull);
  });

  test('a steady hill adds up and jitter on the flat does not', () {
    List<RoutePoint> route(List<double> alts) => [
          for (var i = 0; i < alts.length; i++)
            RoutePoint(
                seq: i, tsMs: t0 + i * 1000, lat: 0, lng: i * 1e-4, alt: alts[i]),
        ];
    final hill = [for (var i = 0; i <= 500; i++) 100 + i * 0.4];
    final up = routeClimb(route(hill))!;
    expect(up.up, closeTo(200, 3));
    expect(up.down, 0);
    final back = routeClimb(route(hill.reversed.toList()))!;
    expect(back.up, 0);
    expect(back.down, closeTo(200, 3));
    final flat =
        routeClimb(route([for (var i = 0; i < 200; i++) i.isEven ? 100 : 102]))!;
    expect(flat.up, 0);
    expect(flat.down, 0);
  });
}
