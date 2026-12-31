import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/auto_pause_policy.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';

void main() {
  final t0 = DateTime(2026, 1, 1, 8);
  late AutoPausePolicy p;
  setUp(() => p = AutoPausePolicy(AutoPauseSpeeds.foot));

  AutoPauseAction at(int s, double? v,
          {bool us = false, bool user = false}) =>
      p.onTick(t0.add(Duration(seconds: s)),
          speedMps: v, pausedByUs: us, pausedByUser: user);

  test('pauses after 8 s below the stop speed, not before', () {
    for (var s = 0; s < 8; s++) {
      expect(at(s, 0.2), AutoPauseAction.none);
    }
    expect(at(8, 0.2), AutoPauseAction.pause);
  });

  test('a moment above the line restarts the hold', () {
    for (var s = 0; s < 6; s++) {
      at(s, 0.2);
    }
    expect(at(6, 0.9), AutoPauseAction.none);
    for (var s = 7; s < 15; s++) {
      expect(at(s, 0.2), AutoPauseAction.none);
    }
    expect(at(15, 0.2), AutoPauseAction.pause);
  });

  test('jitter between stop and resume speed does not flap', () {
    expect(at(0, 0.2), AutoPauseAction.none);
    for (var s = 1; s < 8; s++) {
      at(s, 0.2);
    }
    expect(at(8, 0.2), AutoPauseAction.pause);
    // paused: 0.6 is above stop but under resume, so it stays paused
    for (var s = 9; s < 30; s++) {
      expect(at(s, 0.6, us: true), AutoPauseAction.none);
    }
  });

  test('resumes after 3 s above the resume speed, only its own pause', () {
    expect(at(0, 1.5, us: true), AutoPauseAction.none);
    expect(at(1, 1.5, us: true), AutoPauseAction.none);
    expect(at(2, 1.5, us: true), AutoPauseAction.none);
    expect(at(3, 1.5, us: true), AutoPauseAction.resume);
    final q = AutoPausePolicy(AutoPauseSpeeds.foot);
    for (var s = 0; s < 10; s++) {
      expect(
          q.onTick(t0.add(Duration(seconds: s)),
              speedMps: 3, pausedByUs: false, pausedByUser: true),
          AutoPauseAction.none);
    }
  });

  test('a slow hike resumes', () {
    for (var s = 0; s < 3; s++) {
      expect(at(s, 0.8, us: true), AutoPauseAction.none);
    }
    expect(at(3, 0.8, us: true), AutoPauseAction.resume);
  });

  test('null speed never pauses and clears the hold', () {
    for (var s = 0; s < 20; s++) {
      expect(at(s, null), AutoPauseAction.none);
    }
    for (var s = 20; s < 28; s++) {
      expect(at(s, 0.1), AutoPauseAction.none);
    }
    expect(at(28, 0.1), AutoPauseAction.pause);
  });

  test('null speed in the middle of a stop hold restarts it', () {
    for (var s = 0; s < 6; s++) {
      expect(at(s, 0.1), AutoPauseAction.none);
    }
    expect(at(6, null), AutoPauseAction.none);
    // 8 s after the first slow tick would have paused; the null wiped it.
    for (var s = 7; s < 15; s++) {
      expect(at(s, 0.1), AutoPauseAction.none, reason: 's=$s');
    }
    expect(at(15, 0.1), AutoPauseAction.pause);
  });

  test('a gap between ticks longer than 10 s restarts the hold', () {
    at(0, 0.1);
    at(1, 0.1);
    expect(at(30, 0.1), AutoPauseAction.none);
    for (var s = 31; s < 38; s++) {
      expect(at(s, 0.1), AutoPauseAction.none);
    }
    expect(at(38, 0.1), AutoPauseAction.pause);
  });

  test('traffic light on a bike: pause, then resume once rolling', () {
    p = AutoPausePolicy(AutoPauseSpeeds.ride);
    var acts = <AutoPauseAction>[];
    var s = 0;
    for (; s < 8; s++) {
      acts.add(at(s, 0.0));
    }
    expect(acts, everyElement(AutoPauseAction.none),
        reason: 'the bike stays active while the hold runs');
    expect(at(s++, 0.0), AutoPauseAction.pause);
    acts = [];
    for (var k = 0; k < 4; k++, s++) {
      acts.add(at(s, 2.5, us: true));
    }
    expect(acts, [
      AutoPauseAction.none,
      AutoPauseAction.none,
      AutoPauseAction.none,
      AutoPauseAction.resume,
    ]);
  });

  test('the draft remembers whose pause it is', () async {
    await Prefs.ensureLoaded();
    addTearDown(LiveDraft.clear);
    final d = LiveDraft.begin(activityByName('running')!);
    expect(d.pausedByAuto, isFalse);
    d.setPaused(true, auto: true);
    expect(d.pausedByAuto, isTrue);
    d.setPaused(false);
    expect(d.pausedByAuto, isFalse);
    expect(d.pauseSpansMs, hasLength(1));
    d.setPaused(true);
    expect(d.pausedByAuto, isFalse, reason: 'a manual pause is never ours');
    d.setPaused(false);
    d.setPaused(true, auto: true);
    d.setPaused(true); // tap on a stale Pause button: the user takes it over
    expect(d.pausedByAuto, isFalse);
    d.setPaused(true, auto: true);
    expect(d.pausedByAuto, isFalse, reason: 'auto never takes a manual pause');
  });
}
