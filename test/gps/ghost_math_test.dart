import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gps/ghost_math.dart';
import 'package:openstrap_edge/gps/route_models.dart';
import 'package:openstrap_edge/gps/route_math.dart' show haversineMeters;

const _mPerDeg = 111319.49; // WGS84 equatorial, at lat 0

/// A straight eastbound route at [mps], a fix every [dt] s, [n] fixes.
List<RoutePoint> line({
  double mps = 3,
  int dt = 5,
  int n = 201,
  double lat = 0,
  double offM = 0,
}) {
  return [
    for (var i = 0; i < n; i++)
      RoutePoint(
        seq: i,
        tsMs: 1000000 + i * dt * 1000,
        lat: lat + offM / _mPerDeg,
        lng: mps * dt * i / _mPerDeg,
      ),
  ];
}

double lngAt(double m) => m / _mPerDeg;

void main() {
  final ghost = GhostTrack.tryBuild(line())!; // 3000 m in 1000 s

  group('track', () {
    test('length and duration', () {
      expect(ghost.totalM, closeTo(3000, 1));
      expect(ghost.durationMs, 1000000);
    });
    test('position by time interpolates between fixes', () {
      final g = ghost.at(12500); // 2.5 fixes in
      expect(g.distM, closeTo(37.5, 0.1));
      expect(g.lng, closeTo(lngAt(37.5), 1e-9));
    });
    test('clamps before the start and after the finish', () {
      expect(ghost.at(-5).distM, 0);
      expect(ghost.at(99999999).distM, closeTo(3000, 1));
    });
    test('time at distance is the inverse of position by time', () {
      expect(ghost.timeAtDistM(1500), closeTo(500000, 50));
      expect(ghost.timeAtDistM(-1), 0);
      expect(ghost.timeAtDistM(9999), 1000000);
    });
    test('projection lands on the path with the right offset', () {
      final p = ghost.project(lngAt(900) * 0 + 20 / _mPerDeg, lngAt(900));
      expect(p.alongM, closeTo(900, 1));
      expect(p.offsetM, closeTo(20, 0.5));
    });
    test('windowed projection does not jump to a revisited spot', () {
      // out and back: east 1500 m then west back to the start
      final out = line(n: 101);
      final back = [
        for (var i = 1; i <= 100; i++)
          RoutePoint(
            seq: 100 + i,
            tsMs: out.last.tsMs + i * 5000,
            lat: 0,
            lng: lngAt(1500 - 15.0 * i),
          ),
      ];
      final t = GhostTrack.tryBuild([...out, ...back])!;
      final near = t.project(0, lngAt(750), nearM: 2250); // on the way back
      expect(near.alongM, closeTo(2250, 2));
      final blind = t.project(0, lngAt(750)); // no hint: either pass is fine
      expect(blind.offsetM, lessThan(1));
    });
  });

  group('usability', () {
    test('too few points', () {
      expect(ghostUnusableReason(line(n: 10)), GhostRefusal.tooFewPoints);
    });
    test('too short in distance', () {
      expect(ghostUnusableReason(line(mps: 0.5, n: 30)), GhostRefusal.tooShort);
    });
    test('too brief in time', () {
      expect(
        ghostUnusableReason(line(mps: 8, dt: 2, n: 40)),
        GhostRefusal.tooBrief,
      );
    });
    test('clock going backwards', () {
      final l = line();
      final bad = [...l]
        ..[50] = RoutePoint(
          seq: 50,
          tsMs: l[49].tsMs,
          lat: l[50].lat,
          lng: l[50].lng,
        );
      expect(ghostUnusableReason(bad), GhostRefusal.brokenClock);
    });
    test('a quarter of the run unrecorded', () {
      final l = line();
      final gappy = [
        for (final p in l)
          RoutePoint(
            seq: p.seq,
            tsMs: p.tsMs + (p.seq >= 100 ? 400000 : 0),
            lat: p.lat,
            lng: p.lng,
          ),
      ];
      expect(ghostUnusableReason(gappy), GhostRefusal.gappy);
    });
    test('a good route passes', () {
      expect(ghostUnusableReason(line()), isNull);
    });
  });

  // A race that began at the start line, as a real one does.
  GhostRace started() => GhostRace(ghost)..update(0, lat: 0, lng: 0);

  group('live gap', () {
    test('no fix is waiting, with no gap', () {
      final r = GhostRace(ghost).update(10000);
      expect(r.state, GhostState.waiting);
      expect(r.gapM, isNull);
      expect(r.gapSec, isNull);
    });
    test('running exactly the ghost pace reads level', () {
      final race = started();
      final r = race.update(100000, lat: 0, lng: lngAt(300));
      expect(r.state, GhostState.level);
      expect(r.gapM!.abs(), lessThan(1));
    });
    test('ahead: 60 m further at the same clock, 20 s up', () {
      final r = started().update(100000, lat: 0, lng: lngAt(360));
      expect(r.state, GhostState.ahead);
      expect(r.gapM, closeTo(60, 0.5));
      expect(r.gapSec, closeTo(20, 0.2));
    });
    test('behind: 30 m short is 10 s down', () {
      final r = started().update(100000, lat: 0, lng: lngAt(270));
      expect(r.state, GhostState.behind);
      expect(r.gapM, closeTo(-30, 0.5));
      expect(r.gapSec, closeTo(-10, 0.2));
    });
    test('gaps under a few metres are level, not a lead', () {
      final r = started().update(100000, lat: 0, lng: lngAt(303.5));
      expect(r.state, GhostState.level);
    });
    test('a different place has no gap', () {
      final r = GhostRace(
        ghost,
      ).update(30000, lat: 0.05, lng: lngAt(300)); // ~5.5 km north
      expect(r.state, GhostState.offRoute);
      expect(r.gapM, isNull);
    });
    test('leaving the path mid-run is off route', () {
      final race = started();
      race.update(60000, lat: 0, lng: lngAt(180));
      final r = race.update(70000, lat: 200 / _mPerDeg, lng: lngAt(210));
      expect(r.state, GhostState.offRoute);
    });
    test('reaching the finish', () {
      final race = started();
      race.update(900000, lat: 0, lng: lngAt(2700));
      final r = race.update(950000, lat: 0, lng: lngAt(3000));
      expect(r.state, GhostState.finished);
      expect(r.gapSec, closeTo(50, 0.2)); // ghost took 1000 s, you 950
    });
    test('the ghost marker moves by the old clock', () {
      final r = GhostRace(ghost).update(200000, lat: 0, lng: 0);
      expect(r.ghostAlongM, closeTo(600, 0.5));
    });
  });

  group('review fixes', () {
    test('finish time is first arrival even with a stationary tail', () {
      final pts = line(n: 61); // 900 m in 300 s
      for (var i = 0; i < 5; i++) {
        pts.add(RoutePoint(
          seq: 61 + i,
          tsMs: pts.last.tsMs + 5000,
          lat: pts.last.lat,
          lng: pts.last.lng,
        ));
      }
      final tr = GhostTrack.tryBuild(pts);
      // 900 m route is long enough? needs >= 120 s and 400 m: yes.
      expect(tr!.timeAtDistM(tr.totalM), 300000);
    });
    test('finish gap is kept while standing at the line', () {
      final race = GhostRace(ghost);
      // reach the end at 900 s (ghost needs 1000 s): 100 s ahead
      race.update(0, lat: 0, lng: 0);
      for (var t = 5; t <= 880; t += 5) {
        race.update(t * 1000, lat: 0, lng: lngAt(t * 3.4));
      }
      final a = race.update(900000, lat: 0, lng: lngAt(3000));
      expect(a.state, GhostState.finished);
      final b = race.update(1100000, lat: 0, lng: lngAt(3000));
      expect(b.gapSec, a.gapSec);
      expect(b.gapSec!, greaterThan(90));
    });
    test('passing the endpoint 40 m sideways is not a finish', () {
      final race = GhostRace(ghost);
      race.update(0, lat: 0, lng: 0);
      for (var t = 5; t <= 880; t += 5) {
        race.update(t * 1000, lat: 0, lng: lngAt(t * 3.4));
      }
      final r = race.update(900000, lat: 40 / _mPerDeg, lng: lngAt(3000));
      expect(r.state, isNot(GhostState.finished));
    });
    test('a jump the elapsed time cannot cover is not accepted', () {
      final race = GhostRace(ghost);
      race.update(0, lat: 0, lng: 0);
      race.update(10000, lat: 0, lng: lngAt(30));
      // 2000 m further along in 5 s
      final r = race.update(15000, lat: 0, lng: lngAt(2030));
      expect(r.state, GhostState.offRoute);
    });
    test('window search does not match beyond the window', () {
      final p = ghost.project(0, lngAt(690), nearM: 300, backM: 0, aheadM: 300);
      // window ends at 600 m; 690 m is 90 m off -> falls back to whole track
      expect(p.alongM, closeTo(690, 1));
      final w = ghost.project(0, lngAt(590), nearM: 300, backM: 0, aheadM: 300);
      expect(w.alongM, closeTo(590, 1));
    });
  });

  group('buzz policy', () {
    GhostReading at(double gap) => GhostReading(
      gap > 0 ? GhostState.ahead : GhostState.behind,
      gapM: gap,
      ghostLat: 0,
      ghostLng: 0,
      ghostAlongM: 0,
    );
    test('first side is remembered, not buzzed', () {
      final b = GhostBuzzPolicy();
      expect(b.shouldBuzz(at(30), 0), isFalse);
    });
    test(
      'buzzes once when the lead flips, then not again on the same side',
      () {
        final b = GhostBuzzPolicy();
        b.shouldBuzz(at(30), 0);
        expect(b.shouldBuzz(at(-30), 100000), isTrue);
        expect(b.shouldBuzz(at(-40), 101000), isFalse);
      },
    );
    test('hovering on the threshold cannot spam', () {
      final b = GhostBuzzPolicy();
      b.shouldBuzz(at(30), 0);
      expect(b.shouldBuzz(at(-30), 100000), isTrue);
      expect(b.shouldBuzz(at(-10), 105000), isFalse); // dead band
      expect(b.shouldBuzz(at(30), 110000), isFalse); // inside cooldown
      expect(b.shouldBuzz(at(-30), 120000), isFalse);
    });
    test('off route never buzzes', () {
      final b = GhostBuzzPolicy();
      const r = GhostReading(
        GhostState.offRoute,
        ghostLat: 0,
        ghostLng: 0,
        ghostAlongM: 0,
      );
      expect(b.shouldBuzz(r, 0), isFalse);
    });
  });

  group('similarity', () {
    test('a route with itself is 1', () {
      expect(routeSimilarity(line(), line()), 1.0);
    });
    test('a slightly wobbly repeat of the same route is the same route', () {
      expect(
        routeSimilarity(line(), line(mps: 3.3, offM: 15))!,
        greaterThan(kSameRouteShare),
      );
    });
    test('a parallel street 200 m away is a different route', () {
      expect(routeSimilarity(line(), line(offM: 200))!, lessThan(0.1));
    });
    test('a short loop inside a long route does not pass', () {
      final short = line(n: 70); // first 1000 m only
      expect(routeSimilarity(line(), short)!, lessThan(kSameRouteShare));
    });
    test('unusable input is null, not a number', () {
      expect(routeSimilarity(line(n: 5), line()), isNull);
    });
  });

  group('comparison', () {
    test('same pace is level at the end and every split', () {
      final c = compareRuns(line(), line())!;
      expect(c.finalGapSec.abs(), lessThan(1));
      expect(c.splits.length, 3);
      for (final s in c.splits) {
        expect(s.deltaSec.abs(), lessThan(1));
      }
    });
    test('a faster repeat wins by the right number of seconds', () {
      // 3.3 m/s: 3000 m in 909 s vs 1000 s
      final fast = line(mps: 3.3, n: 182);
      final c = compareRuns(fast, line())!;
      expect(c.won, isTrue);
      expect(c.finalGapSec, closeTo(1000 - 3000 / 3.3, 3));
      expect(c.sharedM, closeTo(2970, 40));
    });
    test('where time was lost: a slow middle km', () {
      // 3 m/s for 1 km, 2 m/s for km 2, 3 m/s for km 3
      final pts = <RoutePoint>[];
      var t = 1000000;
      var d = 0.0;
      pts.add(RoutePoint(seq: 0, tsMs: t, lat: 0, lng: 0));
      for (var i = 1; d < 3000; i++) {
        final v = (d >= 1000 && d < 2000) ? 2.0 : 3.0;
        d += v * 5;
        t += 5000;
        pts.add(RoutePoint(seq: i, tsMs: t, lat: 0, lng: lngAt(d)));
      }
      final c = compareRuns(pts, line())!;
      expect(c.splits[1].deltaSec, lessThan(-100)); // ~167 s vs 333 s
      expect(c.biggestLoss!.index, 2);
      expect(c.won, isFalse);
    });
    test('a pause is taken out of your time, so a level run stays level', () {
      // same 3 m/s route, but 60 s standing still mid-run (fixes keep coming)
      final you = <RoutePoint>[];
      for (var i = 0; i < 221; i++) {
        final moving = i < 100 ? i : (i <= 112 ? 100 : i - 12);
        you.add(RoutePoint(
          seq: i,
          tsMs: 1000000 + i * 5000,
          lat: 0,
          lng: lngAt(15.0 * moving),
        ));
      }
      final spans = [(1000000 + 100 * 5000, 1000000 + 112 * 5000)];
      final raw = compareRuns(you, line())!;
      final c = compareRuns(you, line(), pausedMs: spans)!;
      expect(raw.finalGapSec, lessThan(-50));
      expect(c.finalGapSec.abs(), lessThan(2));
    });
    test('splitM <= 0 refuses instead of looping', () {
      expect(compareRuns(line(), line(), splitM: 0), isNull);
      expect(compareRuns(line(), line(), splitM: double.nan), isNull);
    });
    test('a run joining 100 m in: gap counts from the Start press', () {
      // ghost: 3 m/s from 0. runner: same speed but starts at 100 m.
      final you = [
        for (var i = 0; i < 181; i++)
          RoutePoint(
            seq: i,
            tsMs: 1000000 + i * 5000,
            lat: 0,
            lng: lngAt(100 + 15.0 * i),
          ),
      ];
      final c = compareRuns(you, line())!;
      // Without the press time the first fix is the clock start: 33 s ahead.
      expect(c.finalGapSec, closeTo(33.3, 2));
      // Pressed Start at the line 33 s before that fix (GPS lock delay): the
      // runner is at ghost pace, about level.
      final d = compareRuns(you, line(), startMs: 1000000 - 33000)!;
      expect(d.finalGapSec.abs(), lessThan(2));
      expect(c.sharedM, closeTo(2700, 40));
    });
    test('skipping a loop is not credited as time gained', () {
      // Ghost goes east 1000 m, loops north 150 m and back (300 m), east on.
      // Runner cuts straight across.
      RoutePoint p(int i, double e, double n) => RoutePoint(
        seq: i,
        tsMs: 0,
        lat: n / _mPerDeg,
        lng: e / _mPerDeg,
      );
      final gp = <RoutePoint>[];
      var t = 0, k = 0;
      void add(double e, double n) {
        gp.add(RoutePoint(seq: k++, tsMs: 1000000 + t, lat: n / _mPerDeg, lng: e / _mPerDeg));
        t += 5000;
      }
      for (var e = 0.0; e <= 1000; e += 15) { add(e, 0); }
      for (var n = 15.0; n <= 150; n += 15) { add(1000, n); }
      for (var n = 135.0; n >= 0; n -= 15) { add(1000, n); }
      for (var e = 1015.0; e <= 2000; e += 15) { add(e, 0); }
      final you = <RoutePoint>[];
      var j = 0;
      for (var e = 0.0; e <= 2000; e += 15) {
        you.add(RoutePoint(seq: j, tsMs: 1000000 + 5000 * j, lat: 0, lng: e / _mPerDeg));
        j++;
      }
      expect(p(0, 0, 0).seq, 0);
      expect(routeSimilarity(you, gp)!, greaterThan(kSameRouteShare));
      expect(compareRuns(you, gp), isNull);
    });
    test('a 400 s standstill with no fixes still compares, as live does', () {
      // 3 m/s to 1500 m (500 s), stand 400 s (no fixes), then on to 3000 m.
      final you = <RoutePoint>[
        for (var i = 0; i <= 100; i++)
          RoutePoint(seq: i, tsMs: 1000000 + i * 5000, lat: 0, lng: lngAt(15.0 * i)),
        for (var i = 101; i <= 200; i++)
          RoutePoint(
            seq: i,
            tsMs: 1000000 + i * 5000 + 400000,
            lat: 0,
            lng: lngAt(15.0 * i),
          ),
      ];
      final c = compareRuns(you, line())!;
      // ghost 1000 s, runner 1000 + 400 s: 400 s behind.
      expect(c.finalGapSec, closeTo(-400, 2));
      // with the stand marked as a pause it is level again.
      final p = compareRuns(you, line(),
          pausedMs: [(1000000 + 500000, 1000000 + 900000)])!;
      expect(p.finalGapSec.abs(), lessThan(2));
    });
    test('a dropout that skips a loop still refuses', () {
      final gp = <RoutePoint>[];
      var t = 0, k = 0;
      void add(double e, double n) {
        gp.add(RoutePoint(seq: k++, tsMs: 1000000 + t, lat: n / _mPerDeg, lng: e / _mPerDeg));
        t += 5000;
      }
      for (var e = 0.0; e <= 1000; e += 15) { add(e, 0); }
      for (var n = 15.0; n <= 150; n += 15) { add(1000, n); }
      for (var n = 135.0; n >= 0; n -= 15) { add(1000, n); }
      for (var e = 1015.0; e <= 2000; e += 15) { add(e, 0); }
      final you = <RoutePoint>[];
      var j = 0;
      for (var e = 0.0; e <= 2000; e += 15) {
        you.add(RoutePoint(
          seq: j,
          tsMs: 1000000 + 5000 * j + (e > 1000 ? 300000 : 0),
          lat: 0,
          lng: e / _mPerDeg,
        ));
        j++;
      }
      expect(compareRuns(you, gp), isNull);
    });
    test('a cached fix stamped before Start is ignored', () {
      // level run, but a stale first fix 90 s before the press at the start.
      final base = line();
      final you = [
        RoutePoint(seq: 0, tsMs: 1000000 - 90000, lat: 0, lng: 0),
        ...base,
      ];
      final c = compareRuns(you, base, startMs: 1000000)!;
      expect(c.finalGapSec.abs(), lessThan(2));
      for (final s in c.splits) {
        expect(s.deltaSec.abs(), lessThan(2));
      }
    });
    test('a different route refuses instead of inventing a gap', () {
      expect(compareRuns(line(offM: 300), line()), isNull);
    });
  });

  group('closed loops', () {
    // A circle that starts and ends at (0, 0): heads east, curves north.
    List<RoutePoint> loop(double circM, {int n = 73, int dt = 5}) {
      final r = circM / (2 * math.pi);
      return [
        for (var i = 0; i < n; i++)
          RoutePoint(
            seq: i,
            tsMs: 1000000 + i * dt * 1000,
            lat: r * (1 - math.cos(2 * math.pi * i / (n - 1))) / _mPerDeg,
            lng: r * math.sin(2 * math.pi * i / (n - 1)) / _mPerDeg,
          ),
      ];
    }

    for (final (name, dy) in [('south', -2.0), ('north', 2.0)]) {
      test('a fix 2 m $name of the start of a 1257 m loop is just started', () {
        final tr = GhostTrack.tryBuild(loop(1257))!; // 360 s
        final race = GhostRace(tr);
        final r = race.update(3000, lat: dy / _mPerDeg, lng: 0);
        expect(r.state, isNot(GhostState.finished));
        expect(r.userAlongM, lessThan(20));
      });
    }

    test('compareRuns: a faster lap reads the same either side of the start', () {
      final g = loop(1257); // 360 s
      for (final dy in [-2.0, 2.0]) {
        final you = loop(1257, dt: 4); // 288 s, a 72 s gap
        // Same lap, first fix nudged off the start line.
        you[0] = RoutePoint(
            seq: 0, tsMs: you[0].tsMs, lat: dy / _mPerDeg, lng: 0);
        final c = compareRuns(you, g);
        expect(c, isNotNull, reason: 'dy=$dy');
        expect(c!.finalGapSec, closeTo(72, 8), reason: 'dy=$dy');
      }
    });

    test('a 500 m loop does not finish on the second fix', () {
      final tr = GhostTrack.tryBuild(loop(500))!; // 360 s
      final race = GhostRace(tr);
      race.update(3000, lat: -2 / _mPerDeg, lng: 0);
      final r = race.update(6000, lat: 2 / _mPerDeg, lng: lngAt(5));
      expect(r.state, isNot(GhostState.finished));
    });

    test('finished only after the loop is really run', () {
      final pts = loop(500);
      final race = GhostRace(GhostTrack.tryBuild(pts)!);
      GhostReading? last;
      for (var i = 1; i < pts.length - 1; i++) {
        last = race.update(i * 5000,
            lat: pts[i].lat, lng: pts[i].lng);
        expect(last.state, isNot(GhostState.finished), reason: 'fix $i');
      }
      last = race.update((pts.length - 1) * 5000,
          lat: pts.last.lat, lng: pts.last.lng);
      expect(last.state, GhostState.finished);
      expect(last.gapSec!.abs(), lessThan(1));
    });

    // Runner position s metres along the loop (negative = on its last stretch,
    // i.e. before the ghost's start).
    (double, double) onLoop(double circM, double s) {
      final r = circM / (2 * math.pi), a = 2 * math.pi * s / circM;
      return (r * (1 - math.cos(a)) / _mPerDeg, r * math.sin(a) / _mPerDeg);
    }

    for (final n in [55.0, 100.0, 200.0]) {
      test('a loop started ${n.toInt()} m before the start waits, then races', () {
        const circ = 1884.0;
        final race = GhostRace(GhostTrack.tryBuild(loop(circ, n: 361, dt: 1))!);
        GhostReading? last;
        var raced = false;
        for (var t = 0; t * 3.2 - n <= circ + 5; t++) {
          final s = t * 3.2 - n;
          final (lat, lng) = onLoop(circ, s);
          last = race.update(t * 1000, lat: lat, lng: lng);
          if (s < -55) {
            expect(last.gapSec, isNull, reason: 'n=$n t=$t s=$s');
          }
          if (last.gapSec != null) raced = true;
          if (s < circ - 40) {
            expect(last.state, isNot(GhostState.finished), reason: 'n=$n t=$t');
          }
        }
        expect(raced, isTrue);
        expect(last!.state, GhostState.finished);
      });
    }

    test('a late lock 3 m before the start at 125 s never finishes early', () {
      const circ = 1884.0;
      final race = GhostRace(GhostTrack.tryBuild(loop(circ, n: 361, dt: 1))!);
      var (lat, lng) = onLoop(circ, -3);
      var r = race.update(125000, lat: lat, lng: lng);
      expect(r.state, isNot(GhostState.finished));
      // First fix past the 120 s start window: can not race, no finish.
      expect(r.state, GhostState.unavailable);
      expect(r.gapSec, isNull);
      (lat, lng) = onLoop(circ, 0.5);
      r = race.update(126000, lat: lat, lng: lng);
      expect(r.state, GhostState.unavailable);
    });

    test('a mid-route first fix never races or finishes', () {
      const circ = 1884.0;
      final race = GhostRace(GhostTrack.tryBuild(loop(circ, n: 361, dt: 1))!);
      for (var t = 0; t * 3.2 + 900 <= circ - 60; t++) {
        final (lat, lng) = onLoop(circ, t * 3.2 + 900);
        final r = race.update(200000 + t * 1000, lat: lat, lng: lng);
        expect(r.gapSec, isNull, reason: 't=$t');
        expect(r.state, isNot(GhostState.finished), reason: 't=$t');
      }
    });

    test('compareRuns: 100 m back is anchored at the start; mid-route is null', () {
      const circ = 1884.0;
      final g = loop(circ, n: 361, dt: 1);
      RoutePoint pt(int t, double s) {
        final (lat, lng) = onLoop(circ, s);
        return RoutePoint(seq: t, tsMs: 1000000 + t * 1000, lat: lat, lng: lng);
      }
      final back = [for (var t = 0; t * 3.2 - 100 <= circ; t++) pt(t, t * 3.2 - 100)];
      final c = compareRuns(back, g);
      expect(c, isNotNull);
      expect(c!.sharedM, greaterThan(1700));
      final mid = [for (var t = 0; t * 3.2 + 900 <= circ; t++) pt(t, t * 3.2 + 900)];
      expect(compareRuns(mid, g), isNull);
    });

  group('start window (anchor only at the start of the run)', () {
    const circ = 1884.0; // loop ghost: 3 m/s, 628 s, 1 Hz
    final loopGhost = GhostTrack.tryBuild(loop(circ, n: 629, dt: 1))!;

    // Runner at 3.2 m/s on the loop, first fix (GPS lock) at lockS.
    List<GhostReading> runLoop(int lockS, {double startAlong = 0}) {
      final race = GhostRace(loopGhost);
      final out = <GhostReading>[];
      for (var t = lockS; t * 3.2 <= circ + 20; t++) {
        final (lat, lng) = onLoop(circ, t * 3.2 + startAlong);
        out.add(race.update(t * 1000, lat: lat, lng: lng));
      }
      return out;
    }

    test('loop, lock at 125 s: unavailable all run, no false gap at the line', () {
      final rs = runLoop(125);
      // First fix is already past the window on the race clock.
      expect(rs.first.state, GhostState.unavailable);
      expect(rs.first.gapSec, isNull);
      for (final r in rs) {
        expect(r.state, GhostState.unavailable);
        expect(r.gapM, isNull);
        expect(r.gapSec, isNull);
      }
      expect(rs.any((r) => r.state == GhostState.finished), isFalse);
      expect(rs.any((r) => r.state == GhostState.behind), isFalse);
    });

    test('unavailable is not waiting, and never buzzes', () {
      final rs = runLoop(125);
      expect(rs.last.state, isNot(GhostState.waiting));
      final policy = GhostBuzzPolicy();
      for (var i = 0; i < rs.length; i++) {
        expect(policy.shouldBuzz(rs[i], (125 + i) * 1000), isFalse);
      }
    });

    test('out-and-back, lock at 130 s: unavailable, no -4000 m gap', () {
      final pts = <RoutePoint>[
        for (var i = 0; i <= 1334; i++)
          RoutePoint(
            seq: i,
            tsMs: 1000000 + i * 1000,
            lat: (i <= 667 ? 0 : 4) / _mPerDeg,
            lng: (i <= 667 ? i * 3.0 : (1334 - i) * 3.0) / _mPerDeg,
          ),
      ];
      final race = GhostRace(GhostTrack.tryBuild(pts)!);
      for (var t = 130; t * 3.1 <= 2000 + 2000 + 50; t++) {
        final m = t * 3.1;
        final lng = m <= 2000 ? m : 4000 - m;
        final r = race.update(
          t * 1000,
          lat: (m <= 2000 ? 1 : 4) / _mPerDeg,
          lng: lng / _mPerDeg,
        );
        if (t > 252) expect(r.state, GhostState.unavailable, reason: 't=$t');
        expect(r.gapSec, isNull, reason: 't=$t');
        expect(r.state, isNot(GhostState.finished), reason: 't=$t');
      }
    });

    test('reopening mid-route (fresh race, first fix 900 m in) never races', () {
      final rs = runLoop(300, startAlong: 0);
      expect(rs.any((r) => r.gapSec != null), isFalse);
      expect(rs.any((r) => r.state == GhostState.finished), isFalse);
      expect(rs.last.state, GhostState.unavailable);
    });

    test('cutting across the loop does not finish live', () {
      final race = GhostRace(loopGhost);
      var t = 0;
      GhostReading? last;
      // Run to along 300, then straight across the circle to along 1500,
      // then finish the loop.
      final pathPts = <(double, double)>[];
      for (var s = 0.0; s <= 300; s += 3.2) {
        pathPts.add(onLoop(circ, s));
      }
      final (aLat, aLng) = onLoop(circ, 300);
      final (bLat, bLng) = onLoop(circ, 1500);
      final chord = haversineMeters(aLat, aLng, bLat, bLng);
      for (var d = 3.2; d < chord; d += 3.2) {
        pathPts.add((aLat + (bLat - aLat) * d / chord,
            aLng + (bLng - aLng) * d / chord));
      }
      for (var s = 1500.0; s <= circ + 5; s += 3.2) {
        pathPts.add(onLoop(circ, s));
      }
      for (final (lat, lng) in pathPts) {
        last = race.update(t++ * 1000, lat: lat, lng: lng);
        expect(last.state, isNot(GhostState.finished), reason: 't=$t');
      }
      expect(last, isNotNull);
    });

    test('a normal run that anchors inside the window still finishes', () {
      final rs = runLoop(0);
      expect(rs.last.state, GhostState.finished);
      expect(rs.last.gapSec, greaterThan(0)); // 3.2 vs 3.0 m/s: a win
    });

    for (final off in [40.0, 60.0]) {
      test('start ${off.toInt()} m off the line (GPS error) settles and races', () {
        final race = GhostRace(loopGhost);
        GhostReading? last;
        for (var t = 0; t * 3.2 <= circ + 20; t++) {
          final (lat, lng) = onLoop(circ, t * 3.2);
          // The first 20 s read `off` m north of the true spot.
          final e = t < 20 ? off / _mPerDeg : 0.0;
          last = race.update(t * 1000, lat: lat + e, lng: lng);
          expect(last.state, isNot(GhostState.unavailable), reason: 't=$t');
        }
        expect(last!.state, GhostState.finished);
      });
    }

    test('compareRuns: late join is null, early join compares', () {
      final g = loop(circ, n: 629, dt: 1);
      RoutePoint pt(int t, double s) {
        final (lat, lng) = onLoop(circ, s);
        return RoutePoint(seq: t, tsMs: 1000000 + t * 1000, lat: lat, lng: lng);
      }
      final late = [for (var t = 125; t * 3.2 <= circ; t++) pt(t, t * 3.2)];
      expect(compareRuns(late, g), isNull);
      final ok = [for (var t = 0; t * 3.2 <= circ; t++) pt(t, t * 3.2)];
      expect(compareRuns(ok, g), isNotNull);
    });

    group('reopen late in the run (race clock already past the window)', () {
      void expectNoGap(GhostRace race, int fromS, double speed,
          (double, double) Function(double) at, double total) {
        GhostReading? last;
        for (var t = fromS; t * speed <= total + 20; t++) {
          final (lat, lng) = at(t * speed);
          last = race.update(t * 1000, lat: lat, lng: lng);
          expect(last.gapM, isNull, reason: 't=$t');
          expect(last.gapSec, isNull, reason: 't=$t');
          expect(last.state, isNot(GhostState.finished), reason: 't=$t');
        }
        expect(last!.state, GhostState.unavailable);
      }

      for (final pct in [0.8, 0.9, 0.95]) {
        test('loop at ${(pct * 100).round()}%', () {
          final from = (circ * pct / 3.2).round();
          expectNoGap(GhostRace(loopGhost), from, 3.2, (m) {
            final r = circ / (2 * math.pi), a = 2 * math.pi * m / circ;
            return (r * (1 - math.cos(a)) / _mPerDeg, r * math.sin(a) / _mPerDeg);
          }, circ);
        });
      }

      test('out-and-back at 85%', () {
        final pts = <RoutePoint>[
          for (var i = 0; i <= 1334; i++)
            RoutePoint(
              seq: i,
              tsMs: 1000000 + i * 1000,
              lat: (i <= 667 ? 0 : 4) / _mPerDeg,
              lng: (i <= 667 ? i * 3.0 : (1334 - i) * 3.0) / _mPerDeg,
            ),
        ];
        (double, double) at(double m) =>
            ((m <= 2000 ? 1 : 4) / _mPerDeg, (m <= 2000 ? m : 4000 - m) / _mPerDeg);
        expectNoGap(GhostRace(GhostTrack.tryBuild(pts)!), (4004 * 0.85 / 3.2).round(), 3.2, at, 4000);
      });

      test('lollipop at 90%', () {
        const r = 200.0, stem = 500.0, loopM = 2 * math.pi * r;
        (double, double) at(double s) {
          if (s <= stem) return (0, s / _mPerDeg);
          if (s <= stem + loopM) {
            final a = (s - stem) / r;
            return (r * (1 - math.cos(a)) / _mPerDeg, (stem + r * math.sin(a)) / _mPerDeg);
          }
          return (0, (stem - (s - stem - loopM)) / _mPerDeg);
        }
        final total = 2 * stem + loopM;
        final pts = <RoutePoint>[
          for (var i = 0; i * 3.0 <= total; i++)
            RoutePoint(
              seq: i,
              tsMs: 1000000 + i * 1000,
              lat: at(i * 3.0).$1,
              lng: at(i * 3.0).$2,
            ),
        ];
        expectNoGap(GhostRace(GhostTrack.tryBuild(pts)!), (total * 0.9 / 3.2).round(), 3.2, at, total);
      });

      test('reopen inside the first 120 s still races and finishes', () {
        final rs = runLoop(60);
        expect(rs.last.state, GhostState.finished);
      });
    });

    group('walk-in / late-along: live and summary agree', () {
      (double, double) onLoopAt(double m) {
        final r = circ / (2 * math.pi), a = 2 * math.pi * m / circ;
        return (r * (1 - math.cos(a)) / _mPerDeg, r * math.sin(a) / _mPerDeg);
      }

      // Both verdicts for a run whose position at second t is pos(t).
      (bool, bool) verdicts(double Function(int) pos, int fromS, int toS) {
        final race = GhostRace(loopGhost);
        final pts = <RoutePoint>[];
        var raced = false;
        for (var t = fromS; t <= toS; t++) {
          final (lat, lng) = onLoopAt(pos(t));
          final r = race.update(t * 1000, lat: lat, lng: lng);
          raced = raced || r.gapSec != null;
          pts.add(RoutePoint(seq: t, tsMs: 1000000 + t * 1000, lat: lat, lng: lng));
        }
        return (raced, compareRuns(pts, loop(circ, n: 629, dt: 1)) != null);
      }

      test('250 m walk-in at 1.3 m/s (~190 s): both refuse', () {
        // At the start at t=192 s, then runs the loop at 3.2 m/s.
        double pos(int t) =>
            t <= 192 ? -250 + t * 1.3 : (t - 192) * 3.2;
        final (live, summary) = verdicts(pos, 0, 192 + (circ / 3.2).round());
        expect(live, isFalse);
        expect(summary, isFalse);
      });

      test('first fix 280 m along at 88 s: both refuse', () {
        final (live, summary) =
            verdicts((t) => t * 3.2, 88, (circ / 3.2).round());
        expect(live, isFalse);
        expect(summary, isFalse);
      });

      test('normal start: both race', () {
        final (live, summary) =
            verdicts((t) => t * 3.2, 0, (circ / 3.2).round());
        expect(live, isTrue);
        expect(summary, isTrue);
      });

      // Live last reading and summary for a runner at [mps] from the line,
      // Start pressed at t=0, first accepted fix at [lockS].
      (GhostReading?, GhostComparison?) lockRun(double mps, int lockS) {
        final race = GhostRace(loopGhost);
        final pts = <RoutePoint>[];
        GhostReading? last;
        for (var t = lockS; t <= (circ / mps).ceil() + 2; t++) {
          final (lat, lng) = onLoopAt(math.min(t * mps, circ));
          last = race.update(t * 1000, lat: lat, lng: lng);
          pts.add(RoutePoint(seq: t, tsMs: 1000000 + t * 1000, lat: lat, lng: lng));
        }
        return (
          last,
          compareRuns(pts, loop(circ, n: 629, dt: 1), startMs: 1000000),
        );
      }

      test('loop, first fix 60 s after Start: live and summary agree', () {
        final (live, c) = lockRun(3.2, 60);
        expect(live!.state, GhostState.finished);
        expect(c, isNotNull);
        expect((live.gapSec! - c!.finalGapSec).abs(), lessThan(3));
      });

      test('close race with a 20 s lock: same winner live and summary', () {
        final (live, c) = lockRun(2.95, 20);
        expect(live!.state, GhostState.finished);
        expect(live.gapSec!, lessThan(0));
        expect(c!.finalGapSec, lessThan(0));
        expect((live.gapSec! - c.finalGapSec).abs(), lessThan(3));
      });

      test('first fix 130 s after Start: both unavailable', () {
        final (live, c) = lockRun(3.2, 130);
        expect(live!.state, GhostState.unavailable);
        expect(c, isNull);
      });

      test('late joiner, same run: live final gap equals summary gap', () {
        // Starts 150 m before the start at 1.3 m/s (joins at ~115 s).
        double pos(int t) => t <= 115 ? -150 + t * 1.3 : (t - 115) * 3.2;
        final race = GhostRace(loopGhost);
        final pts = <RoutePoint>[];
        GhostReading? last;
        for (var t = 0; t <= 115 + (circ / 3.2).round(); t++) {
          final (lat, lng) = onLoopAt(pos(t));
          last = race.update(t * 1000, lat: lat, lng: lng);
          pts.add(RoutePoint(seq: t, tsMs: 1000000 + t * 1000, lat: lat, lng: lng));
        }
        final c = compareRuns(pts, loop(circ, n: 629, dt: 1));
        expect(last!.state, GhostState.finished);
        expect(c, isNotNull);
        expect((last.gapSec! - c!.finalGapSec).abs(), lessThan(5));
      });
    });
  });
  });
}
