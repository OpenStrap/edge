// HrThresholdAlert policy + the gate it rides (health category, normal
// priority: quiet hours and the health mute apply, no bypass).

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/notify/hr_threshold_alert.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';

final t0 = DateTime(2026, 12, 5, 14, 0, 0);
DateTime at(int sec) => t0.add(Duration(seconds: sec));

/// Feed [hr] once a second from [from] to [to] seconds; returns the seconds
/// at which the policy asked to notify.
List<int> run(HrThresholdAlert a, int from, int to, int? Function(int) hr,
    {bool Function(int)? workout, bool confirm = false}) {
  final asks = <int>[];
  for (var s = from; s <= to; s++) {
    if (a.onSample(at(s), hr(s), workoutLive: workout?.call(s) ?? false)) {
      asks.add(s);
      if (confirm) a.confirmFired(at(s));
    }
  }
  return asks;
}

void main() {
  HrThresholdAlert mk({int? target = 120}) => HrThresholdAlert()..target = target;

  test('no target set: never fires', () {
    expect(run(mk(target: null), 0, 600, (_) => 200), isEmpty);
  });

  test('sustained at or above target fires once the hold has passed', () {
    final asks = run(mk(), 0, 120, (_) => 120, confirm: true);
    expect(asks, [60]); // AT the target counts; hold is 60 s
  });

  test('a spike shorter than the hold is ignored', () {
    final a = mk();
    expect(run(a, 0, 40, (s) => s < 30 ? 80 : 125), isEmpty);
    expect(run(a, 41, 55, (_) => 90), isEmpty);
  });

  test('stays quiet while still above after the alert', () {
    final a = mk();
    expect(run(a, 0, 3600, (_) => 125, confirm: true), [60]);
  });

  test('re-arms only after dropping to target minus margin, then cooldown', () {
    final a = mk();
    expect(run(a, 0, 100, (_) => 125, confirm: true), [60]);
    // dips to 117: inside the margin (needs <= 115), so no re-arm
    run(a, 101, 130, (_) => 117);
    expect(run(a, 131, 300, (_) => 125, confirm: true), isEmpty);
    // real drop to 110, then back up: re-armed but cooldown (30 min) holds
    run(a, 301, 330, (_) => 110);
    expect(run(a, 331, 700, (_) => 125, confirm: true), isEmpty);
    // after the cooldown a new excursion fires
    run(a, 701, 2200, (_) => 110);
    final later = run(a, 2201, 2400, (_) => 125, confirm: true);
    expect(later.length, 1);
  });

  test('a missing reading or a stream gap resets the hold', () {
    final a = mk();
    run(a, 0, 50, (_) => 125);
    a.onSample(at(51), null);
    expect(run(a, 52, 100, (_) => 125), isEmpty); // hold restarted at 52
    final b = mk();
    run(b, 0, 50, (_) => 125);
    // 40 s of silence (> maxGap), then readings resume
    expect(run(b, 90, 140, (_) => 125), isEmpty);
    expect(run(b, 141, 160, (_) => 125), [150]);
  });

  test('workout live suppresses and does not carry hold across', () {
    final a = mk();
    expect(run(a, 0, 200, (_) => 140, workout: (_) => true), isEmpty);
    // workout ends: the hold starts fresh
    expect(run(a, 201, 250, (_) => 140), isEmpty);
    expect(run(a, 251, 270, (_) => 140), [261]);
  });

  test('stillness gate: a fast ramp is treated as exertion', () {
    final a = mk();
    // 80 -> 125 within a minute, then holds above target
    final asks = run(a, 0, 150, (s) => s < 30 ? 80 + s * 2 ~/ 1 - 0 : 125);
    expect(asks.where((s) => s < 90), isEmpty);
    // once the ramp leaves the 2-minute window it may fire
    expect(asks, isNotEmpty);
    // gate off: fires as soon as the hold passes
    final b = mk()..stillOnly = false;
    expect(run(b, 0, 150, (s) => s < 30 ? 80 + s * 2 : 125).first, lessThan(95));
  });

  test('an unconfirmed ask (quiet hours drop) is retried, not lost', () {
    final a = mk();
    final asks = run(a, 0, 700, (_) => 125); // caller never confirms
    expect(asks, [60, 360, 660]); // every 5 minutes
    a.confirmFired(at(700));
    expect(run(a, 701, 1500, (_) => 125), isEmpty);
  });

  test('a drop while the alert is being presented keeps the re-arm', () {
    final a = mk();
    final asks = run(a, 0, 100, (_) => 125);
    expect(asks, [60]);
    run(a, 101, 110, (_) => 110); // dips below target - margin
    a.confirmFired(at(111)); // the late confirm of the 60 s ask
    // new excursion after the cooldown still alerts
    final again = run(a, 3000, 3100, (_) => 125);
    expect(again, isNotEmpty);
  });

  test('reset forgets hold and cooldown (setting changed)', () {
    final a = mk();
    run(a, 0, 59, (_) => 125);
    a.reset();
    a.target = 140;
    // 59 s of hold is gone: the first 60 s above the new target start fresh
    expect(run(a, 60, 100, (_) => 145), isEmpty);
    expect(run(a, 101, 130, (_) => 145), isNotEmpty);
  });

  test('a missing reading breaks the hold', () {
    final a = mk();
    run(a, 0, 50, (_) => 125);
    a.onSample(at(51), null);
    expect(run(a, 52, 100, (_) => 125), isEmpty);
  });

  test('restore: a restart mid-excursion does not repeat the alert', () {
    final a = mk()..restore(at(-600));
    expect(run(a, 0, 300, (_) => 125), isEmpty);
    run(a, 301, 310, (_) => 100); // drop re-arms
    expect(run(a, 311, 3000, (_) => 125), isNotEmpty);
  });

  group('gate: health category, normal priority', () {
    setUp(() => SharedPreferences.setMockInitialValues(const {}));

    NotificationEvent ev() => const NotificationEvent(
          dedupeKey: '2026-12-05:hr_alert:840',
          category: NotifCategory.health,
          title: 'Heart rate alert',
          body: 'x',
          date: '2026-12-5',
          route: '/heart',
        );

    test('fires by day, dropped inside quiet hours (no bypass)', () async {
      final p = await NotificationPrefs.load();
      expect(p.shouldFireOs(ev(), 14 * 60), isTrue);
      expect(p.shouldFireOs(ev(), 23 * 60), isFalse);
    });

    test('muting the health category silences it', () async {
      final p = (await NotificationPrefs.load()).copyWith(healthEnabled: false);
      expect(p.shouldFireOs(ev(), 14 * 60), isFalse);
    });
  });
}
