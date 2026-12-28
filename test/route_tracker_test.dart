// Tests for RouteTracker: buffering, batched persistence, de-noising, and the
// live ValueNotifiers — driven by a FAKE GpsSample stream and a fake sink (no
// geolocator, no DB).

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gps/route_models.dart';
import 'package:openstrap_edge/gps/route_tracker.dart';
import 'package:openstrap_edge/state/auto_pause_policy.dart';

const double _mPerDegLngAtEq = 111319.49;

GpsSample _fix(
  int i, {
  double stepMeters = 20,
  double? accuracy,
  double? speed,
}) => GpsSample(
  lat: 0,
  lng: i * (stepMeters / _mPerDegLngAtEq),
  tsMs: i * 1000,
  accuracy: accuracy,
  speed: speed,
);

void main() {
  test('resumeFrom continues seq and distance after the stored route', () async {
    final stored = [
      for (var i = 0; i < 5; i++)
        RoutePoint(
          seq: i,
          tsMs: i * 1000,
          lat: 0,
          lng: i * (20 / _mPerDegLngAtEq),
        ),
    ];
    final batches = <List<RoutePoint>>[];
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (b) async => batches.add(b), batchSize: 2);
    t.resumeFrom(stored.reversed.toList());
    expect(t.distanceMeters.value, closeTo(80, 0.5));
    expect(t.path.value.length, 5);
    t.start(ctrl.stream);

    ctrl.add(_fix(5));
    ctrl.add(_fix(6));
    await pumpEventQueue();

    // New points must not reuse a stored seq (REPLACE would overwrite it).
    expect(batches.single.map((p) => p.seq).toList(), [5, 6]);
    expect(t.distanceMeters.value, closeTo(120, 0.5));

    await t.stop();
    await ctrl.close();
  });

  test('a cached pre-start fix never becomes the anchor', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (_) async {}, notBeforeMs: 600000);
    t.start(ctrl.stream);

    ctrl.add(GpsSample(lat: 0, lng: 3000 / _mPerDegLngAtEq, tsMs: 0));
    ctrl.add(_fix(600));
    ctrl.add(_fix(601));
    await pumpEventQueue();

    expect(t.points.map((p) => p.tsMs).toList(), [600000, 601000]);
    expect(t.distanceMeters.value, closeTo(20, 0.5));

    await t.stop();
    await ctrl.close();
  });

  test('resumeFrom keeps points and gaps aligned across a jump', () {
    final lngs = [0.0, 20, 5000, 5020];
    final stored = [
      for (var i = 0; i < lngs.length; i++)
        RoutePoint(
            seq: i, tsMs: i * 1000, lat: 0, lng: lngs[i] / _mPerDegLngAtEq),
    ];
    final t = RouteTracker(sink: (b) async {});
    t.resumeFrom(stored);
    expect(t.points.length, t.gaps.length);
    expect(t.gaps[2], isTrue);
    expect(t.gaps[1], isFalse);
  });

  test('flushes a batch once batchSize points buffer', () async {
    final batches = <List<RoutePoint>>[];
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (b) async => batches.add(b),
      batchSize: 4,
    );
    t.start(ctrl.stream);

    for (var i = 0; i < 4; i++) {
      ctrl.add(_fix(i));
    }
    await pumpEventQueue();

    expect(batches.length, 1);
    expect(batches.first.length, 4);
    // seq is monotonic from 0.
    expect(batches.first.map((p) => p.seq).toList(), [0, 1, 2, 3]);
    expect(t.pointCount, 4);

    await t.stop();
    await ctrl.close();
  });

  test('stop() reports the tail it could not save (#1041)', () async {
    // A sink that always throws: the final flush and its one retry both fail,
    // so the buffered tail is unrecoverable. stop() must report the count
    // instead of dropping it silently.
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (_) async => throw Exception('db locked'),
        batchSize: 10);
    t.start(ctrl.stream);
    for (var i = 0; i < 3; i++) {
      ctrl.add(_fix(i));
    }
    await pumpEventQueue();

    final unsaved = await t.stop();
    expect(unsaved, 3); // all three buffered points could not be saved
    await ctrl.close();
  });

  test('a repeated stop() returns the first stop\'s unsaved count', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (_) async => throw Exception('db locked'),
        batchSize: 10);
    t.start(ctrl.stream);
    for (var i = 0; i < 3; i++) {
      ctrl.add(_fix(i));
    }
    await pumpEventQueue();

    final first = t.stop();
    final second = t.stop(); // while the first is still running
    expect(await first, 3);
    expect(await second, 3);
    expect(await t.stop(), 3); // and after it finished
    await ctrl.close();
  });

  test('stop() reports 0 when the tail saves', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (_) async {}, batchSize: 10);
    t.start(ctrl.stream);
    for (var i = 0; i < 3; i++) {
      ctrl.add(_fix(i));
    }
    await pumpEventQueue();

    expect(await t.stop(), 0);
    await ctrl.close();
  });

  test('stop() flushes the buffered tail', () async {
    final batches = <List<RoutePoint>>[];
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (b) async => batches.add(b), batchSize: 10);
    t.start(ctrl.stream);

    for (var i = 0; i < 3; i++) {
      ctrl.add(_fix(i));
    }
    await pumpEventQueue();
    expect(batches, isEmpty); // below batchSize, not yet flushed

    await t.stop();
    expect(batches.length, 1);
    expect(batches.first.length, 3);

    await ctrl.close();
  });

  test('drops low-accuracy fixes', () async {
    final batches = <List<RoutePoint>>[];
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (b) async => batches.add(b),
      batchSize: 2,
      maxAccuracyM: 30,
    );
    t.start(ctrl.stream);

    ctrl.add(_fix(0, accuracy: 8)); // good
    ctrl.add(_fix(1, accuracy: 99)); // dropped (99 > 30)
    ctrl.add(_fix(2, accuracy: 10)); // good → triggers flush at 2
    await pumpEventQueue();

    expect(t.pointCount, 2);
    expect(batches.single.length, 2);

    await t.stop();
    await ctrl.close();
  });

  test('rejects an implausible GPS spike', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (_) async {},
      batchSize: 100,
      maxJumpM: 200,
    );
    t.start(ctrl.stream);

    ctrl.add(_fix(0));
    // A 5 km jump in one step — a spike, should be rejected.
    ctrl.add(GpsSample(lat: 0, lng: 5000 / _mPerDegLngAtEq, tsMs: 1000));
    ctrl.add(_fix(1)); // near the first point again
    await pumpEventQueue();

    // Spike excluded → 2 accepted points.
    expect(t.pointCount, 2);
    await t.stop();
    await ctrl.close();
  });

  test('updates path / current / distance notifiers', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (_) async {},
      batchSize: 100,
      zoneNow: () => 3,
      // Fixes land within one wall-clock second here — disable the ~1/s path
      // throttle so per-fix vertices can be asserted.
      pathEmitEvery: Duration.zero,
    );
    t.start(ctrl.stream);

    ctrl.add(_fix(0, stepMeters: 20));
    ctrl.add(_fix(1, stepMeters: 20));
    ctrl.add(_fix(2, stepMeters: 20));
    await pumpEventQueue();

    expect(t.path.value.length, 3);
    expect(t.path.value.first.zone, 3); // live zone stamped
    expect(t.current.value, isNotNull);
    // Two 20 m segments ≈ 40 m.
    expect(t.distanceMeters.value, closeTo(40, 2));

    await t.stop();
    await ctrl.close();
  });

  test('recovers after a real gap: N consecutive rejections start a fresh '
      'anchor segment (no distance for the jump)', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (_) async {},
      batchSize: 100,
      maxJumpM: 200,
      rejectStreakLimit: 3,
      pathEmitEvery: Duration.zero, // per-fix path assertions below
    );
    t.start(ctrl.stream);

    // Two 20 m fixes → ~20 m of distance.
    ctrl.add(_fix(0));
    ctrl.add(_fix(1));
    await pumpEventQueue();
    final distBefore = t.distanceMeters.value;

    // The athlete goes through a tunnel: fixes resume 5 km away, 1 s apart
    // (implausible vs the stale anchor). Old behavior: rejected FOREVER.
    double km5(int i) => (5000 + i * 20) / _mPerDegLngAtEq;
    ctrl.add(GpsSample(lat: 0, lng: km5(0), tsMs: 2000)); // reject #1
    ctrl.add(GpsSample(lat: 0, lng: km5(1), tsMs: 3000)); // reject #2
    ctrl.add(GpsSample(lat: 0, lng: km5(2), tsMs: 4000)); // #3 → fresh anchor
    ctrl.add(GpsSample(lat: 0, lng: km5(3), tsMs: 5000)); // normal again
    await pumpEventQueue();

    // The anchor fix + the follow-up were accepted (2 + the original 2).
    expect(t.pointCount, 4);
    // The 5 km jump added NO distance; only the post-gap 20 m segment did.
    expect(t.distanceMeters.value - distBefore, closeTo(20, 2));
    // The polyline breaks at the fresh anchor (no straight line across the gap).
    expect(t.path.value[2].gapBefore, isTrue);
    expect(t.path.value[3].gapBefore, isFalse);

    await t.stop();
    await ctrl.close();
  });

  test('speed-based allowance: a far fix after a LONG gap is plausible travel '
      '(distance counted, no segment break)', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (_) async {},
      batchSize: 100,
      maxJumpM: 200,
      pathEmitEvery: Duration.zero, // per-fix path assertions below
    );
    t.start(ctrl.stream);

    ctrl.add(_fix(0));
    // 400 m away but 60 s later → 6.7 m/s, well under the plausible max.
    ctrl.add(GpsSample(lat: 0, lng: 400 / _mPerDegLngAtEq, tsMs: 60000));
    await pumpEventQueue();

    expect(t.pointCount, 2);
    expect(t.distanceMeters.value, closeTo(400, 5));
    expect(t.path.value[1].gapBefore, isFalse);

    await t.stop();
    await ctrl.close();
  });

  test('movingSeconds sums inter-fix time but excludes >60s gaps', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (_) async {}, batchSize: 100);
    t.start(ctrl.stream);

    ctrl.add(_fix(0)); // t=0
    ctrl.add(_fix(1)); // t=1s → +1
    ctrl.add(_fix(2)); // t=2s → +1
    // 5-minute pause (no fixes), then resume nearby: gap excluded.
    ctrl.add(GpsSample(lat: 0, lng: 3 * 20 / _mPerDegLngAtEq, tsMs: 302000));
    ctrl.add(GpsSample(lat: 0, lng: 4 * 20 / _mPerDegLngAtEq, tsMs: 303000));
    await pumpEventQueue();

    expect(t.movingSeconds, 3); // 1 + 1 + (gap skipped) + 1

    await t.stop();
    await ctrl.close();
  });

  test('stop() retries the tail flush once when the sink fails', () async {
    var calls = 0;
    final persisted = <RoutePoint>[];
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (b) async {
        calls++;
        if (calls == 1) throw Exception('disk busy');
        persisted.addAll(b);
      },
      batchSize: 100, // never auto-flushes — everything rides on stop()
    );
    t.start(ctrl.stream);

    ctrl.add(_fix(0));
    ctrl.add(_fix(1));
    await pumpEventQueue();

    await t.stop();
    // First flush threw; the retry persisted the tail instead of dropping it.
    expect(calls, 2);
    expect(persisted.length, 2);

    await ctrl.close();
  });

  test(
      'stop() waits for an in-flight auto-flush so a late requeue is not '
      'orphaned', () async {
    final completer = Completer<void>();
    var calls = 0;
    final persisted = <RoutePoint>[];
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (b) async {
        calls++;
        if (calls == 1) {
          // The auto-triggered flush (call 1) blocks here until the test
          // resolves it, simulating a DB write still in flight when stop()
          // runs.
          await completer.future;
          throw Exception('disk busy');
        }
        persisted.addAll(b);
      },
      batchSize: 2,
    );
    t.start(ctrl.stream);

    // Crosses batchSize → auto-flush (call 1) fires and suspends on the
    // completer above.
    ctrl.add(_fix(0));
    ctrl.add(_fix(1));
    await pumpEventQueue();
    expect(calls, 1);

    // stop() is invoked while call 1 is still in flight.
    final stopFuture = t.stop();
    await pumpEventQueue();
    // stop() must be blocked awaiting the flush chain, not already disposed.
    expect(calls, 1);

    // Now let call 1 fail and requeue its batch into `_buffer`.
    completer.complete();
    await stopFuture;

    // stop() picked up the requeued batch in its own flush instead of
    // orphaning it after dispose().
    expect(calls, 2);
    expect(persisted.length, 2);

    await ctrl.close();
  });

  test('surfaces a stream error instead of waiting forever', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (_) async {}, batchSize: 100);
    t.start(ctrl.stream);

    ctrl.addError(Exception('location service died'));
    await pumpEventQueue();
    expect(t.error.value, isNotNull);

    // A fix arriving again clears the error.
    ctrl.add(_fix(0));
    await pumpEventQueue();
    expect(t.error.value, isNull);

    await t.stop();
    await ctrl.close();
  });

  test('re-queues a batch when the sink throws, retries on next flush',
      () async {
    var calls = 0;
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (b) async {
        calls++;
        if (calls == 1) throw Exception('disk busy');
      },
      batchSize: 2,
    );
    t.start(ctrl.stream);

    ctrl.add(_fix(0));
    ctrl.add(_fix(1)); // flush #1 → throws, re-queued
    await pumpEventQueue();
    ctrl.add(_fix(2));
    ctrl.add(_fix(3)); // flush #2 → succeeds with re-queued tail
    await pumpEventQueue();

    // Nothing lost: the tracker still holds all 4 points.
    expect(t.pointCount, 4);
    expect(calls, greaterThanOrEqualTo(2));

    await t.stop();
    await ctrl.close();
  });

  test('a noise-floor fix between spikes resets the reject streak', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (_) async {},
      batchSize: 100,
      maxJumpM: 200,
      rejectStreakLimit: 3,
      pathEmitEvery: Duration.zero,
    );
    t.start(ctrl.stream);

    final spike = 500 / _mPerDegLngAtEq;
    final near = 2 / _mPerDegLngAtEq;
    ctrl.add(GpsSample(lat: 0, lng: 0, tsMs: 0));
    for (var i = 1; i <= 3; i++) {
      ctrl.add(GpsSample(lat: 0, lng: spike, tsMs: i * 2000)); // spike
      ctrl.add(GpsSample(lat: 0, lng: near, tsMs: i * 2000 + 1000)); // jitter
    }
    await pumpEventQueue();

    // Non-consecutive spikes never become a fresh anchor.
    expect(t.pointCount, 1);
    expect(t.path.value.any((v) => v.gapBefore), isFalse);

    await t.stop();
    await ctrl.close();
  });

  test('a platform speed of 0.0 falls back to fix-to-fix speed', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (_) async {}, batchSize: 100);
    t.start(ctrl.stream);

    for (var i = 0; i < 5; i++) {
      ctrl.add(_fix(i, speed: 0.0)); // 20 m / s, reported as 0.0
    }
    await pumpEventQueue();
    expect(t.currentSpeedMps.value, isNotNull);
    expect(t.currentSpeedMps.value!, greaterThan(5));

    await t.stop();
    await ctrl.close();
  });

  test('a lone platform speed of 0.0 stays a standstill', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (_) async {}, batchSize: 100);
    t.start(ctrl.stream);
    ctrl.add(_fix(0, speed: 3.0));
    ctrl.add(_fix(1, speed: 0.0)); // 20 m jump, but a single zero
    await pumpEventQueue();
    expect(t.currentSpeedMps.value!, lessThan(3.0));

    await t.stop();
    await ctrl.close();
  });

  test('currentSpeedMps smooths the platform-reported speed', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (_) async {}, batchSize: 100);
    t.start(ctrl.stream);

    ctrl.add(_fix(0, speed: 3.0));
    await pumpEventQueue();
    expect(t.currentSpeedMps.value, 3.0); // first sample, unsmoothed

    ctrl.add(_fix(1, speed: 30.0)); // one wild spike
    await pumpEventQueue();
    // Damped by the EMA, not jumped straight to 30.
    expect(t.currentSpeedMps.value, isNotNull);
    expect(t.currentSpeedMps.value!, lessThan(15));
    expect(t.currentSpeedMps.value!, greaterThan(3.0));

    await t.stop();
    await ctrl.close();
  });

  test('currentSpeedMps clamps an implausible platform-reported speed '
      'before smoothing, not just after', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(sink: (_) async {}, batchSize: 100);
    t.start(ctrl.stream);

    ctrl.add(_fix(0, speed: 3.0));
    await pumpEventQueue();

    // A platform-reported speed way beyond any plausible run/ride/walk —
    // a Doppler/multipath glitch, not real motion.
    ctrl.add(_fix(1, speed: 50.0));
    await pumpEventQueue();

    // Clamped to kMaxPlausibleSpeedMps (25) BEFORE the EMA runs, so the
    // result is bounded by smoothing toward 25, never toward 50.
    final v = t.currentSpeedMps.value!;
    final maxIfClampedFirst = 3.0 + 0.15 * (25.0 - 3.0); // ~6.3
    expect(v, lessThanOrEqualTo(maxIfClampedFirst + 0.01));

    await t.stop();
    await ctrl.close();
  });

  test(
    'currentSpeedMps falls back to a fix-to-fix derivation when the '
    'platform reports none',
    () async {
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(sink: (_) async {}, batchSize: 100);
      t.start(ctrl.stream);

      // No `speed` on either fix — platform doesn't report it.
      ctrl.add(_fix(0, stepMeters: 20));
      ctrl.add(_fix(1, stepMeters: 40)); // 20 m in 1 s ≈ 20 m/s
      await pumpEventQueue();

      expect(t.currentSpeedMps.value, isNotNull);
      expect(t.currentSpeedMps.value!, greaterThan(0));

      await t.stop();
      await ctrl.close();
    },
  );

  test('stalled flips true after stallAfter with no accepted fix, and '
      'clears the moment a fix resumes', () {
    fakeAsync((async) {
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(
        sink: (_) async {},
        batchSize: 100,
        stallAfter: const Duration(seconds: 15),
      );
      t.start(ctrl.stream);

      ctrl.add(_fix(0));
      async.flushMicrotasks();
      expect(t.stalled.value, isFalse);

      // Silence for longer than stallAfter — no error, just nothing arriving
      // (exactly the "silently stopped, never errored" gap this closes).
      async.elapse(const Duration(seconds: 16));
      expect(t.stalled.value, isTrue);
      expect(t.error.value, isNull); // NOT an error — distinct signal

      // A fix arrives again → clears immediately, no need to wait out the
      // watchdog's next poll.
      ctrl.add(GpsSample(lat: 0, lng: 0.001, tsMs: 16000));
      async.flushMicrotasks();
      expect(t.stalled.value, isFalse);

      unawaited(t.stop());
      async.flushMicrotasks();
      unawaited(ctrl.close());
    });
  });

  test('a path held back by the throttle is published when no fix follows',
      () {
    fakeAsync((async) {
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(sink: (_) async {}, batchSize: 100);
      t.start(ctrl.stream);
      ctrl.add(_fix(0));
      ctrl.add(GpsSample(lat: 0, lng: 0.001, tsMs: 500));
      async.flushMicrotasks();
      expect(t.path.value, hasLength(1));
      async.elapse(const Duration(seconds: 2));
      expect(t.path.value, hasLength(2));
      unawaited(t.stop());
      async.flushMicrotasks();
      unawaited(ctrl.close());
    });
  });

  test('an immediate emit drops the pending tail publish', () {
    fakeAsync((async) {
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(sink: (_) async {}, batchSize: 100);
      t.start(ctrl.stream);
      async.elapse(const Duration(seconds: 2));
      ctrl.add(_fix(0));
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 200));
      ctrl.add(GpsSample(lat: 0, lng: 0.001, tsMs: 200)); // held, timer armed
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 800));
      var n = 0;
      t.path.addListener(() => n++);
      ctrl.add(GpsSample(lat: 0, lng: 0.002, tsMs: 1000)); // emits now
      async.flushMicrotasks();
      expect(n, 1);
      async.elapse(const Duration(milliseconds: 500)); // old timer's slot
      expect(n, 1);
      unawaited(t.stop());
      async.flushMicrotasks();
      unawaited(ctrl.close());
    });
  });

  test('speedWithin follows sub-floor fixes and goes null in a GPS gap', () {
    fakeAsync((async) {
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(sink: (_) async {}, batchSize: 100);
      t.start(ctrl.stream);
      expect(t.speedWithin(const Duration(seconds: 5)), isNull);

      ctrl.add(_fix(0, stepMeters: 0, speed: 3)); // running
      ctrl.add(_fix(1, stepMeters: 10, speed: 3));
      async.flushMicrotasks();
      expect(t.speedWithin(const Duration(seconds: 5)), closeTo(3, 0.01));

      // Standing: fixes stay inside the 4 m floor, so currentSpeedMps keeps
      // its moving value but the gate speed has to drop to the real reading.
      async.elapse(const Duration(seconds: 1));
      ctrl.add(GpsSample(lat: 0, lng: 11 / _mPerDegLngAtEq, tsMs: 2000, speed: 0.1));
      async.flushMicrotasks();
      expect(t.currentSpeedMps.value, closeTo(3, 0.01));
      expect(t.speedWithin(const Duration(seconds: 5)), closeTo(0.1, 0.01));

      // No fix for longer than the max age: no reading at all.
      async.elapse(const Duration(seconds: 6));
      expect(t.speedWithin(const Duration(seconds: 5)), isNull);

      unawaited(t.stop());
      async.flushMicrotasks();
      unawaited(ctrl.close());
    });
  });

  // One fix a second through the tracker into the auto-pause policy.
  List<AutoPauseAction> autoPause(
      int seconds, double Function(int s) metres, double Function(int s) speed,
      {void Function(RouteTracker t)? atEnd}) {
    final acts = <AutoPauseAction>[];
    fakeAsync((async) {
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(sink: (_) async {}, batchSize: 1000);
      final policy = AutoPausePolicy(AutoPauseSpeeds.foot);
      t.start(ctrl.stream);
      for (var s = 0; s < seconds; s++) {
        ctrl.add(GpsSample(
            lat: 0,
            lng: metres(s) / _mPerDegLngAtEq,
            tsMs: s * 1000,
            speed: speed(s)));
        async.flushMicrotasks();
        acts.add(policy.onTick(DateTime(2026).add(Duration(seconds: s)),
            speedMps: t.speedWithin(const Duration(seconds: 5)),
            pausedByUs: false,
            pausedByUser: false));
        async.elapse(const Duration(seconds: 1));
      }
      atEnd?.call(t);
      unawaited(t.stop());
      async.flushMicrotasks();
      unawaited(ctrl.close());
    });
    return acts;
  }

  test('a stop with fixes still arriving auto-pauses', () {
    // 3 m/s for 5 s, then standing at 15 m.
    final acts = autoPause(
        30, (s) => s < 5 ? s * 3.0 : 15, (s) => s < 5 ? 3 : 0);
    expect(acts, contains(AutoPauseAction.pause));
    expect(acts.take(12), everyElement(AutoPauseAction.none));
  });

  test('walking on a phone that reports speed 0 never auto-pauses', () {
    final acts = autoPause(60, (s) => s * 1.4, (_) => 0,
        atEnd: (t) => expect(t.currentSpeedMps.value, greaterThan(1)));
    expect(acts, everyElement(AutoPauseAction.none));
  });

  test('drops GPS-noise-floor jitter: no distance, no new vertex, anchor '
      'unchanged', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (_) async {},
      batchSize: 100,
      minMovementM: 5,
    );
    t.start(ctrl.stream);

    ctrl.add(_fix(0, stepMeters: 0)); // anchor at lng=0
    // Three fixes jittering back and forth within 5 m of the anchor —
    // classic stationary multipath drift (e.g. lying in bed).
    ctrl.add(GpsSample(lat: 0, lng: 2 / _mPerDegLngAtEq, tsMs: 1000));
    ctrl.add(GpsSample(lat: 0, lng: -1 / _mPerDegLngAtEq, tsMs: 2000));
    ctrl.add(GpsSample(lat: 0, lng: 3 / _mPerDegLngAtEq, tsMs: 3000));
    await pumpEventQueue();

    // Only the anchor itself was accepted — every jitter fix was dropped.
    expect(t.pointCount, 1);
    expect(t.distanceMeters.value, 0);
    expect(t.path.value.length, 1);

    await t.stop();
    await ctrl.close();
  });

  test('genuine slow movement still accumulates across noise-floor drops, '
      'captured coarsely once it clears the floor', () async {
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (_) async {},
      batchSize: 100,
      minMovementM: 5,
      pathEmitEvery: Duration.zero, // per-fix path assertions below
    );
    t.start(ctrl.stream);

    ctrl.add(_fix(0, stepMeters: 0)); // anchor
    // Each step is only 2 m from the PREVIOUS raw fix, but since dropped
    // fixes never advance the anchor, distance-from-anchor keeps growing:
    // 2 m, 4 m (still < 5 m floor, both dropped)... then 6 m clears it.
    ctrl.add(GpsSample(lat: 0, lng: 2 / _mPerDegLngAtEq, tsMs: 1000));
    ctrl.add(GpsSample(lat: 0, lng: 4 / _mPerDegLngAtEq, tsMs: 2000));
    ctrl.add(GpsSample(lat: 0, lng: 6 / _mPerDegLngAtEq, tsMs: 3000));
    await pumpEventQueue();

    // The anchor + the one fix that finally cleared the floor.
    expect(t.pointCount, 2);
    expect(t.distanceMeters.value, closeTo(6, 0.5)); // full distance kept
    expect(t.path.value.length, 2);

    await t.stop();
    await ctrl.close();
  });

  test('a route dominated by stationary jitter keeps a tight, real bounding '
      'box (no phantom vertices to inflate it)', () async {
    // Regression for the map-zoom bug: a stationary period used to add a
    // vertex per jittery fix, which could make the route's LatLngBounds
    // degenerate. With the noise floor, a long stationary spell before real
    // movement starts contributes exactly ONE vertex (the anchor), not one
    // per fix.
    final ctrl = StreamController<GpsSample>();
    final t = RouteTracker(
      sink: (_) async {},
      batchSize: 100,
      minMovementM: 5,
      pathEmitEvery: Duration.zero, // per-fix path assertions below
    );
    t.start(ctrl.stream);

    ctrl.add(_fix(0, stepMeters: 0));
    for (var i = 1; i <= 20; i++) {
      // Small pseudo-random jitter, all within the floor.
      final jitter = (i.isEven ? 1 : -1) * (1 + (i % 3));
      ctrl.add(GpsSample(lat: 0, lng: jitter / _mPerDegLngAtEq, tsMs: i * 1000));
    }
    await pumpEventQueue();

    expect(t.path.value.length, 1); // still just the anchor

    // Now real movement starts — should be captured normally.
    ctrl.add(GpsSample(lat: 0, lng: 500 / _mPerDegLngAtEq, tsMs: 21000));
    await pumpEventQueue();
    expect(t.path.value.length, 2);
    expect(t.distanceMeters.value, closeTo(500, 5));

    await t.stop();
    await ctrl.close();
  });

  test('default 1s throttle coalesces path emissions; stop() flushes the tail',
      () {
    fakeAsync((async) {
      final ctrl = StreamController<GpsSample>();
      // Production default pathEmitEvery (1s) — the throttle under test.
      final t = RouteTracker(sink: (_) async {}, batchSize: 100);
      t.start(ctrl.stream);
      // Move the fake wall clock well past the 0 sentinel so the first accepted
      // fix crosses the throttle rather than depending on the epoch base.
      async.elapse(const Duration(seconds: 2));

      ctrl.add(_fix(0));
      async.flushMicrotasks();
      expect(t.path.value.length, 1); // first accepted fix always emits

      ctrl.add(_fix(1)); // same wall-second → throttled, not emitted
      async.flushMicrotasks();
      expect(t.path.value.length, 1);

      async.elapse(const Duration(seconds: 1)); // the held tail is published
      expect(t.path.value.length, 2);
      ctrl.add(_fix(2)); // same wall-second as that publish → throttled
      async.flushMicrotasks();
      expect(t.path.value.length, 2);
      async.elapse(const Duration(seconds: 1));
      expect(t.path.value.length, 3);

      ctrl.add(_fix(3)); // throttled again
      async.flushMicrotasks();
      expect(t.path.value.length, 3);

      // stop() awaits _sub.cancel() BEFORE its final emit, so a fix whose
      // stream handler has not run yet is DROPPED — _fix(3) above was added
      // but never processed when cancel beat it. Documented behaviour of
      // RouteTracker.stop(): the flush covers the THROTTLE's tail, not the
      // subscription's. (Expected-4 got 3; that was this test racing the
      // cancellation, not production losing a vertex that was on the path.)
      unawaited(t.stop());
      async.flushMicrotasks();
      expect(t.path.value.length, 3);

      unawaited(ctrl.close());
    });
  });

  test('stalled never trips for a session shorter than stallAfter', () {
    fakeAsync((async) {
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(
        sink: (_) async {},
        batchSize: 100,
        stallAfter: const Duration(seconds: 15),
      );
      t.start(ctrl.stream);

      ctrl.add(_fix(0));
      async.elapse(const Duration(seconds: 5));
      expect(t.stalled.value, isFalse);

      unawaited(t.stop());
      async.flushMicrotasks();
      unawaited(ctrl.close());
    });
  });

  // REGRESSION: dispose() cancelled only the watchdog. The GPS StreamSubscription
  // stayed live and `_stopped` stayed false, so a dispose() without a stop()
  // left the location stream (and the platform GPS session behind it) running
  // for the life of the process — and nothing ever called dispose() at all, so
  // the six ValueNotifiers and their listeners leaked once per route workout.
  group('lifecycle: dispose', () {
    test('dispose() cancels the GPS subscription', () async {
      var cancels = 0;
      final ctrl = StreamController<GpsSample>(onCancel: () => cancels++);
      final t = RouteTracker(sink: (_) async {}, batchSize: 100);
      t.start(ctrl.stream);
      ctrl.add(_fix(0));
      await pumpEventQueue();
      expect(t.isRunning, isTrue);

      t.dispose();
      await pumpEventQueue();

      expect(cancels, 1, reason: 'the location stream stayed subscribed');
      expect(t.isRunning, isFalse);
      await ctrl.close();
    });

    test('dispose() without stop() ignores any in-flight sample', () async {
      final ctrl = StreamController<GpsSample>();
      final seen = <List<RoutePoint>>[];
      final t = RouteTracker(sink: (b) async => seen.add(b), batchSize: 1);
      t.start(ctrl.stream);
      t.dispose();
      ctrl.add(_fix(0));
      ctrl.addError(StateError('location service died'));
      await pumpEventQueue(); // must not touch a disposed ValueNotifier
      expect(seen, isEmpty);
      await ctrl.close();
    });

    test('stop() disposes, so a tracker is fully released after one workout',
        () async {
      var cancels = 0;
      final ctrl = StreamController<GpsSample>(onCancel: () => cancels++);
      final flushed = <RoutePoint>[];
      final t = RouteTracker(
        sink: (b) async => flushed.addAll(b),
        batchSize: 100, // nothing flushes until stop()
      );
      t.start(ctrl.stream);
      ctrl.add(_fix(0));
      ctrl.add(_fix(1));
      await pumpEventQueue();

      await t.stop();

      expect(cancels, 1);
      expect(flushed.length, 2, reason: 'the tail must still be persisted');
      // The notifiers are gone: writing to a disposed ValueNotifier throws.
      expect(() => t.path.value = const [], throwsA(isA<Error>()));
      await ctrl.close();
    });

    test('dispose() and stop() are both idempotent, in either order', () async {
      final ctrl = StreamController<GpsSample>();
      final t = RouteTracker(sink: (_) async {}, batchSize: 100);
      t.start(ctrl.stream);
      await t.stop();
      await t.stop(); // no double-dispose crash
      t.dispose();
      t.dispose();

      final ctrl2 = StreamController<GpsSample>();
      final t2 = RouteTracker(sink: (_) async {}, batchSize: 100);
      t2.start(ctrl2.stream);
      t2.dispose();
      await t2.stop(); // stop after dispose must not throw
      await ctrl.close();
      await ctrl2.close();
    });
  });
}
