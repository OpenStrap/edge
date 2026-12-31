// The "Add intervals" toggle used to be half a feature: it saved a plan but
// nothing ran it on a run/ride, so the band never buzzed and no rounds were
// banked. This pins the engine that now powers both the full-screen
// LiveInterval and the measured-session IntervalOverlay — one state machine, so
// a run's intervals and a HIIT session can never drift (AGENTS.md §8) — and the
// predicate that keeps the setup toggle in step with where liveFor hosts it.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';

void main() {
  group('IntervalEngine', () {
    test('counts down each phase and flips only on the tick that hits 0', () {
      final e = IntervalEngine(workSec: 2, restSec: 1, rounds: 3);
      expect(e.work, isTrue);
      expect(e.left, 2);

      expect(e.tick(null), isFalse); // 2 -> 1, still work
      expect(e.left, 1);
      expect(e.work, isTrue);

      expect(e.tick(null), isTrue); // 1 -> 0, flip to rest
      expect(e.work, isFalse);
      expect(e.left, 1); // reset to restSec
      expect(e.done, isEmpty); // a round banks only when REST ends

      expect(e.tick(null), isTrue); // rest 1 -> 0, flip to work, bank round 1
      expect(e.work, isTrue);
      expect(e.left, 2);
      expect(e.round, 2);
      expect(e.done, hasLength(1));
    });

    test('finishing during a rest counts that round, mid-work does not', () {
      final e = IntervalEngine(workSec: 2, restSec: 30, rounds: 1);
      e.tick(100);
      expect(e.finished, isEmpty); // still working
      e.tick(140); // work -> rest
      e.tick(60);
      e.tick(80);
      final r = e.finished.single;
      expect((r.workSec, r.restSec, r.avgHr), (2, 2, 95));
      expect(e.done, isEmpty); // the running session has not banked it yet
      for (var i = 0; i < 28; i++) {
        e.tick(null);
      }
      expect(e.work, isTrue);
      expect(e.finished, hasLength(1)); // banked once, not twice
    });

    test('a banked round carries the mean HR of its work+rest samples', () {
      final e = IntervalEngine(workSec: 2, restSec: 2, rounds: 1);
      e.tick(100); // work
      e.tick(140); // work -> rest flip
      e.tick(60); // rest
      e.tick(80); // rest -> work flip, banks round 1
      expect(e.done, hasLength(1));
      expect(e.done.single.avgHr, 95); // (100+140+60+80)/4
    });

    test('pips are a floor, not a cap: the row grows past the planned rounds',
        () {
      final e = IntervalEngine(workSec: 1, restSec: 1, rounds: 2);
      expect(e.pips, 2); // starts at the plan
      // Run 5 full rounds (each round = work tick + rest tick).
      for (var i = 0; i < 10; i++) {
        e.tick(null);
      }
      expect(e.round, 6);
      expect(e.done, hasLength(5));
      expect(e.pips, 6); // grew past the planned 2
    });

    test('restore/toDraft round-trips a mid-session state', () {
      final a = IntervalEngine(workSec: 3, restSec: 2, rounds: 4);
      a.tick(120); // work
      a.tick(130); // -> rest
      a.tick(70); // rest
      a.tick(75); // -> work, bank round 1
      a.tick(110); // work again, mid-session
      final blob = a.toDraft();

      final b = IntervalEngine(workSec: 3, restSec: 2, rounds: 4)..restore(blob);
      expect(b.round, a.round);
      expect(b.work, a.work);
      expect(b.left, a.left);
      expect(b.done, hasLength(a.done.length));
      expect(b.done.single.avgHr, a.done.single.avgHr);
      // The in-progress round's samples survive, so its mean is not reset to the
      // reading on screen at resume.
      expect(b.toDraft()['hr'], a.toDraft()['hr']);
    });

    test('roundsFromDraft decodes what toDraft wrote (and tolerates junk)', () {
      final e = IntervalEngine(workSec: 1, restSec: 1, rounds: 1);
      e.tick(90);
      e.tick(110); // bank round 1 (mean 100)
      final rounds = IntervalEngine.roundsFromDraft(e.toDraft());
      expect(rounds, hasLength(1));
      expect(rounds.single.avgHr, 100);
      expect(IntervalEngine.roundsFromDraft(null), isEmpty);
      expect(IntervalEngine.roundsFromDraft('nonsense'), isEmpty);
    });
  });

  group('intervalOverlayAvailable', () {
    test('true for a measured/route sport, false for an interval sport', () {
      // Running is a route session -> liveFor builds LiveMeasured -> overlay OK.
      expect(intervalOverlayAvailable(activityByName('Running')!), isTrue);
      // HIIT is an interval sport -> full-screen LiveInterval, not the overlay.
      expect(intervalOverlayAvailable(activityByName('HIIT')!), isFalse);
    });
  });
}
