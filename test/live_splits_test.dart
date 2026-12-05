import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gps/live_splits.dart';
import 'package:openstrap_edge/gps/route_math.dart';
import 'package:openstrap_edge/gps/route_models.dart';

final _mPerDeg = haversineMeters(1, 0, 0, 0);
final _t0 = DateTime.utc(2026, 1, 1, 7).millisecondsSinceEpoch;

/// A straight run north: a fix every [everySec], [metersEach] further on.
List<RoutePoint> _run(int fixes, int everySec, double metersEach,
    {int from = 0, double startM = 0}) {
  return [
    for (var i = 0; i < fixes; i++)
      RoutePoint(
        seq: from + i,
        tsMs: _t0 + (from + i) * everySec * 1000,
        lat: (startM + i * metersEach) / _mPerDeg,
        lng: 0,
      ),
  ];
}

void main() {
  test('exactly one km in: one completed split, nothing in progress', () {
    final v = liveSplits(_run(11, 10, 100), unitMeters: 1000);
    expect(v.completed, hasLength(1));
    expect(v.completed.single.durationSec, 100);
    expect(v.currentMeters, 0);
    expect(v.paceSecPerUnit, isNull);
  });

  test('partial split reports distance, time and a pace', () {
    final v = liveSplits(_run(31, 10, 50), unitMeters: 1000);
    expect(v.completed.single.durationSec, 200);
    expect(v.currentMeters, closeTo(500, 1));
    expect(v.currentSec, 100);
    expect(v.paceSecPerUnit, closeTo(200, 1));
  });

  test('under 100 m or 20 s has no pace', () {
    expect(liveSplits(_run(5, 10, 15), unitMeters: 1000).paceSecPerUnit,
        isNull); // 60 m
    expect(liveSplits(_run(3, 5, 60), unitMeters: 1000).paceSecPerUnit,
        isNull); // 120 m in 10 s
  });

  test('empty or single-fix route is an empty view', () {
    expect(liveSplits(const [], unitMeters: 1000).completed, isEmpty);
    final one = liveSplits(_run(1, 1, 0), unitMeters: 1000);
    expect(one.currentMeters, 0);
    expect(one.paceSecPerUnit, isNull);
  });

  test('a GPS teleport across a gap adds time, not distance', () {
    final a = _run(11, 10, 50); // 500 m in 100 s
    final b = [
      ...a,
      RoutePoint(seq: 11, tsMs: _t0 + 160000, lat: 5, lng: 0),
    ];
    final v = liveSplits(b, unitMeters: 1000);
    expect(v.completed, isEmpty);
    expect(v.currentMeters, closeTo(500, 1));
    expect(v.currentSec, 160);
  });

  test('paused spans come out of the split time, manual or auto alike', () {
    // 1 km at 10 m/s, standing still for 60 s after the 500 m mark
    final run = [
      ..._run(6, 10, 100), // 0..500 m, t 0..50 s
      ..._run(6, 10, 0, from: 6, startM: 500), // 60 s stationary, t 60..110
      ..._run(6, 10, 100, from: 12, startM: 600), // to 1100 m
    ];
    final spans = [(_t0 + 50000, _t0 + 110000)];
    final paused = liveSplits(run, unitMeters: 1000, pausedMs: spans);
    final raw = liveSplits(run, unitMeters: 1000);
    expect(raw.completed.single.durationSec, 160);
    expect(paused.completed.single.durationSec, 100);
  });

  test('walking about while paused adds no distance to the split', () {
    // 500 m at 10 m/s, then 60 s paused while the fixes drift a further 300 m,
    // then 500 m more. Only the 1000 m actually run may count.
    final run = [
      ..._run(6, 10, 100), // 0..500 m, t 0..50 s
      ..._run(6, 10, 60, from: 6, startM: 500), // paused, t 60..110, 500..800 m
      ..._run(6, 10, 100, from: 12, startM: 800), // t 120..170, 800..1300 m
    ];
    final spans = [(_t0 + 50000, _t0 + 110000)];
    final v = liveSplits(run, unitMeters: 1000, pausedMs: spans);
    // 100 s of running plus the 10 s standing at the resume point.
    expect(v.completed.single.durationSec, 110,
        reason: 'the 300 m walked while paused is not a split distance');
    expect(v.currentMeters, closeTo(0, 1));
  });

  test('miles: a 1609.344 m unit', () {
    final v = liveSplits(_run(41, 10, 50), unitMeters: 1609.344); // 2 km
    expect(v.completed, hasLength(1));
    expect(v.currentMeters, closeTo(390.656, 1));
  });

  test('splits shown live equal the ones frozen at save', () {
    final run = _run(161, 10, 25); // 4 km
    final v = liveSplits(run, unitMeters: 1000);
    final saved = computeSplits(run, const [], unitMeters: 1000);
    expect(v.completed.map((s) => (s.index, s.durationSec)),
        saved.where((s) => s.meters >= 1000).map((s) => (s.index, s.durationSec)));
  });
}
