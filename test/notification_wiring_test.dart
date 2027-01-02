// Tests for the notification wiring pass: recovery-ready, step goal,
// wind-down, and the weekly lookback finding.
//
// History this pins: three of these emitted correctly for months and never
// reached anyone (recovery-ready on the dropped recovery channel; step-goal
// on the dropped reminders/low pair), one had a slot no caller ever armed
// (wind-down), and one had a schedule whose `weeklyFinding` parameter no
// caller ever passed. Each test names the contract it now holds.

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/notify/notification_center.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';
import 'package:openstrap_edge/notify/tap_router.dart';
import 'package:openstrap_edge/state/clock_format.dart';

NotificationEvent _ev(NotifCategory c, NotifPriority p, String route) =>
    NotificationEvent(
      dedupeKey: '2026-08-22:test',
      category: c,
      priority: p,
      title: 't',
      body: 'b',
      date: '2026-8-22',
      route: route,
    );

Map<String, dynamic> _day({
  required String date,
  double? rhr,
  bool unsettled = false,
  bool illness = false,
  bool anomaly = false,
  bool temp = false,
  bool watch = false,
}) =>
    {
      'date': date,
      'rhr': rhr,
      'unsettled': unsettled,
      'illness': illness,
      'anomaly': anomaly,
      'temp': temp,
      'illness_watch': watch,
    };

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(const {});
  });

  group('recovery-ready classification', () {
    test('the real payload is a prompt', () {
      expect(
          classOf(_ev(NotifCategory.recovery, NotifPriority.normal,
              kRouteRecovery)),
          NotifClass.prompt);
    });

    test('the channel alone stays closed — route is what opens it', () {
      // A bare /today recovery event is exactly the dead emit this wiring
      // replaces; it must stay null so nothing else rides the channel back.
      expect(classOf(_ev(NotifCategory.recovery, NotifPriority.normal, '/today')),
          isNull);
      expect(
          classOf(_ev(NotifCategory.recovery, NotifPriority.low, kRouteRecovery)),
          isNull);
    });

    test("muted by the retained recoveryEnabled switch", () {
      const off = NotificationPrefs(recoveryEnabled: false);
      expect(
          off.shouldFireOs(
              _ev(NotifCategory.recovery, NotifPriority.normal,
                  kRouteRecovery),
              12 * 60),
          isFalse);
      const on = NotificationPrefs();
      expect(
          on.shouldFireOs(
              _ev(NotifCategory.recovery, NotifPriority.normal,
                  kRouteRecovery),
              12 * 60),
          isTrue);
    });
  });

  group('step-goal classification', () {
    test('the achievement is a prompt on its own route', () {
      expect(
          classOf(_ev(NotifCategory.reminders, NotifPriority.normal,
              kRouteSteps)),
          NotifClass.prompt);
      // Low priority on the same route stays out — same narrowing the workout
      // prompt got after its low-priority walk-through.
      expect(
          classOf(
              _ev(NotifCategory.reminders, NotifPriority.low, kRouteSteps)),
          isNull);
    });

    test('silenced by stepGoalEnabled, and by quiet hours like any prompt',
        () {
      const off = NotificationPrefs(stepGoalEnabled: false);
      final e =
          _ev(NotifCategory.reminders, NotifPriority.normal, kRouteSteps);
      expect(off.shouldFireOs(e, 12 * 60), isFalse);
      expect(const NotificationPrefs().shouldFireOs(e, 2 * 60), isFalse);
    });
  });

  group('windDownSlot', () {
    test('off switch wins', () {
      expect(
          NotificationCenter.windDownSlot(
              const NotificationPrefs(windDownEnabled: false), 23 * 60),
          isNull);
    });

    test('no LEARNED bedtime means silence — never a population fallback', () {
      expect(
          NotificationCenter.windDownSlot(
              const NotificationPrefs(windDownEnabled: true), null),
          isNull);
    });

    test('fires 45 minutes before the learned bedtime, when quiet allows',
        () {
      // Learned bedtime 23:00 → raw slot 22:15 lands INSIDE the default
      // 22:00–07:00 quiet window, so it caps to half an hour before quiet
      // opens (the check-in's own rule).
      final t = NotificationCenter.windDownSlot(
          const NotificationPrefs(windDownEnabled: true), 23 * 60 + 0.0);
      expect(t, 21 * 60 + 30);
    });

    test('no quiet window means the true pre-bedtime slot', () {
      final t = NotificationCenter.windDownSlot(
          const NotificationPrefs(windDownEnabled: true, quietEnabled: false),
          23 * 60 + 0.0);
      expect(t, 22 * 60 + 15);
    });

    test('a post-midnight bedtime wraps to the SAME evening', () {
      // Bedtime 00:20 → raw −25 min → wrapped 23:35 → inside quiet → capped
      // like any other late slot rather than disabling the feature.
      final t = NotificationCenter.windDownSlot(
          const NotificationPrefs(windDownEnabled: true), 20.0);
      expect(t, 21 * 60 + 30);
    });

    test('a bedtime well past midnight still caps instead of disabling', () {
      // Bedtime 01:00 → slot 00:15, which sorts below the 21:30 cap but is
      // still inside quiet hours. It must cap like the 00:20 case above.
      final t = NotificationCenter.windDownSlot(
          const NotificationPrefs(windDownEnabled: true), 60.0);
      expect(t, 21 * 60 + 30);
      // The 00:44/00:45 boundary used to flip from armed to refused.
      expect(
          NotificationCenter.windDownSlot(
              const NotificationPrefs(windDownEnabled: true), 45.0),
          21 * 60 + 30);
    });

    test('a bedtime after quiet hours end is still refused, not capped', () {
      // Bedtime 07:30 → slot 06:45, inside quiet hours; the bedtime itself is
      // not, so a 21:30 nudge would be half a day early.
      expect(
          NotificationCenter.windDownSlot(
              const NotificationPrefs(windDownEnabled: true), 7 * 60 + 30.0),
          isNull);
    });

    test('the copy names the learned bedtime, not the capped slot', () {
      // Bedtime 23:30 caps the slot to 21:30; the body must still say 23:30.
      expect(NotificationCenter.windDownBody(23 * 60 + 30.0),
          contains(formatClockMinute(23 * 60 + 30)));
    });
  });

  test('a minute after midnight is ahead of one before it', () {
    expect(NotificationCenter.minuteAhead(10, 23 * 60 + 40), isTrue);
    expect(NotificationCenter.minuteAhead(21 * 60, 20 * 60), isTrue);
    expect(NotificationCenter.minuteAhead(20 * 60 + 1, 20 * 60), isFalse);
    expect(NotificationCenter.minuteAhead(19 * 60, 20 * 60), isFalse);
    expect(NotificationCenter.minuteAhead(23 * 60 + 40, 10), isFalse);
  });

  group('windDownStands', () {
    const prefs = NotificationPrefs(windDownEnabled: true);
    int due(int d, int h, int m) =>
        DateTime(2026, 4, d, h, m).millisecondsSinceEpoch ~/ 1000;
    bool stands(int slot, int? dueSec, int h, int m,
            {NotificationPrefs p = prefs, double? bed}) =>
        NotificationCenter.windDownStands(
            p, slot, dueSec, DateTime(2026, 4, 15, h, m), bedtimeMin: bed);
    const slot = 21 * 60 + 30;

    test('one still ahead does not stand once an alarm moves the bedtime '
        'before it', () {
      // Armed for 21:30. Slot now 20:00, bedtime 20:45.
      expect(stands(20 * 60, due(15, 21, 30), 20, 30, bed: 20 * 60 + 45),
          isFalse);
      // Nor as the daily repeat armed days ago.
      expect(stands(20 * 60, due(11, 21, 30), 20, 30, bed: 20 * 60 + 45),
          isFalse);
      // Nor one past midnight, later than the clock only by wrapping.
      expect(stands(20 * 60, due(15, 0, 30), 20, 30, bed: 20 * 60 + 45),
          isFalse);
      // Still before the bedtime, or past midnight: left alone.
      expect(stands(20 * 60, due(15, 20, 40), 20, 30, bed: 20 * 60 + 45),
          isTrue);
      expect(stands(21 * 60, due(15, 21, 30), 21, 5, bed: 15), isTrue);
      // Its time has come: it may be waiting on an inexact alarm.
      expect(stands(20 * 60, due(15, 19, 0), 20, 30, bed: 20 * 60 + 45),
          isTrue);
      expect(stands(20 * 60, due(15, 20, 30), 20, 50, bed: 20 * 60 + 45),
          isTrue);
    });

    test('a pass just after the slot leaves tonight\'s alone', () {
      expect(stands(slot, due(15, 21, 30), 21, 33), isTrue);
      // A daily repeat first due days ago.
      expect(stands(slot, due(12, 21, 30), 21, 33), isTrue);
    });

    test('a slot moved earlier does not drop tonight\'s later one', () {
      expect(stands(slot, due(15, 21, 45), 21, 35), isTrue);
      // Unless new quiet hours now cover it.
      expect(
          stands(20 * 60, due(15, 21, 30), 20, 5,
              p: const NotificationPrefs(
                  windDownEnabled: true, quietStartMin: 20 * 60 + 30)),
          isFalse);
    });

    test('otherwise it is armed again', () {
      expect(stands(slot, due(14, 21, 30), 9, 0), isFalse);
      expect(stands(slot, due(16, 21, 0), 21, 40), isFalse);
      expect(stands(slot, null, 21, 33), isFalse);
      // 00:35, looked at in the afternoon.
      expect(
          stands(35, due(15, 0, 15), 15, 0,
              p: const NotificationPrefs(
                  windDownEnabled: true, quietEnabled: false)),
          isFalse);
    });
  });

  group('alarmNightCheckSlot', () {
    test('off switch wins even with nothing armed for tonight', () {
      expect(
          NotificationCenter.alarmNightCheckSlot(
              const NotificationPrefs(alarmNightCheckEnabled: false),
              armedTonight: false,
              expectedTonight: true,
              nowMin: 12 * 60),
          isNull);
    });

    test('an alarm armed for tonight silences it — the whole point is the gap',
        () {
      expect(
          NotificationCenter.alarmNightCheckSlot(
              const NotificationPrefs(alarmNightCheckEnabled: true),
              armedTonight: true,
              expectedTonight: true,
              nowMin: 12 * 60),
          isNull);
    });

    test('nothing armed for tonight, before 19:00 → the 19:00 slot', () {
      expect(
          NotificationCenter.alarmNightCheckSlot(
              const NotificationPrefs(alarmNightCheckEnabled: true),
              armedTonight: false,
              expectedTonight: true,
              nowMin: 12 * 60),
          NotificationCenter.alarmNightCheckHour * 60);
    });

    test('no alarm expected tonight (never set one, or a night left off) '
        'stays silent', () {
      expect(
          NotificationCenter.alarmNightCheckSlot(
              const NotificationPrefs(alarmNightCheckEnabled: true),
              armedTonight: false,
              expectedTonight: false,
              nowMin: 12 * 60),
          isNull);
    });

    test('after 19:00 today, nothing is armed — a one-shot would land a day '
        'late', () {
      expect(
          NotificationCenter.alarmNightCheckSlot(
              const NotificationPrefs(alarmNightCheckEnabled: true),
              armedTonight: false,
              expectedTonight: true,
              nowMin: 20 * 60),
          isNull);
    });
  });

  group('weeklyLookbackFinding', () {
    const today = '2026-04-15';
    // [back] calendar days before [today].
    String ago(int back) => dayLabelBefore(today, back)!;
    String? find(List<Map<String, dynamic>> days) =>
        NotificationCenter.weeklyLookbackFinding(days, today: today);

    test('last week\'s flags are not armed for the coming Sunday', () {
      // Sunday 12 April 2026.
      final days = [
        _day(date: '2026-04-10', illness: true),
        _day(date: '2026-04-12', illness: true),
      ];
      String? at(DateTime now) => NotificationCenter.weeklyLookbackFinding(days,
          today: NotificationCenter.weeklyLookbackEnd(now));
      expect(at(DateTime(2026, 4, 12, 17)), contains('×2'));
      expect(at(DateTime(2026, 4, 13, 9)), isNull);
      expect(at(DateTime(2026, 4, 11, 9)), contains('×2'));
    });

    test('an empty week says nothing', () {
      expect(find(const []), isNull);
    });

    test('unsettled nights are excluded from every count', () {
      final f = find([
        _day(date: ago(3), illness: true, unsettled: true),
        _day(date: ago(2)),
        _day(date: ago(1)),
      ]);
      expect(f, isNull, reason: 'the only flagged night was unsettled');
    });

    test('medical flags are named, per kind', () {
      final f = find([
        _day(date: ago(4), illness: true),
        _day(date: ago(3), illness: true),
        _day(date: ago(2), temp: true),
        _day(date: ago(1)),
      ]);
      expect(f, contains('resting heart rate raised ×2'));
      expect(f, contains('elevated skin temperature ×1'));
    });

    test('a possible illness night is counted once, not again as its parts', () {
      expect(find([_day(date: ago(2), watch: true), _day(date: ago(1))]),
          'This week flagged: possible illness signs ×1. Details live on Health.');
      final f = find([
        _day(date: ago(4), watch: true, illness: true),
        _day(date: ago(3), illness: true, temp: true),
        _day(date: ago(2), illness: true),
      ]);
      expect(f, contains('possible illness signs ×2, resting heart rate raised ×1.'));
      expect(f, isNot(contains('temperature')));
    });

    test('a quiet week with stable RHR says nothing', () {
      final f = find([
        for (var i = 6; i >= 0; i--) _day(date: ago(i), rhr: 52.0),
      ]);
      expect(f, isNull);
    });

    test('a ≥3 bpm RHR drift is stated plainly, both directions', () {
      final up = find([
        _day(date: ago(6), rhr: 50), _day(date: ago(5), rhr: 51),
        _day(date: ago(4), rhr: 52), _day(date: ago(3), rhr: 53),
        _day(date: ago(2), rhr: 56), _day(date: ago(1), rhr: 57),
        _day(date: ago(0), rhr: 58),
      ]);
      expect(up, contains('higher'));
      final down = find([
        _day(date: ago(6), rhr: 58), _day(date: ago(5), rhr: 57),
        _day(date: ago(4), rhr: 56), _day(date: ago(3), rhr: 53),
        _day(date: ago(2), rhr: 50), _day(date: ago(1), rhr: 49),
        _day(date: ago(0), rhr: 48),
      ]);
      expect(down, contains('lower'));
    });

    test('only the last week of the rollup counts', () {
      final f = find([
        _day(date: ago(40), illness: true, rhr: 45),
        for (var i = 30; i > 9; i--) _day(date: ago(i), rhr: 45),
        for (var i = 6; i >= 0; i--) _day(date: ago(i), rhr: 52),
      ]);
      expect(f, isNull,
          reason: 'a flag and an RHR level from weeks ago are not this week');
    });

    test('after a wear gap, the last derived days are not "this week"', () {
      // Flags derived six weeks ago, nothing since: the tail of recent[] is
      // old, and must not be presented as this week's review.
      final f = find([
        for (var i = 48; i >= 41; i--)
          _day(date: ago(i), rhr: 52, illness: i <= 42),
      ]);
      expect(f, isNull);
    });

    test('a gappy week does not reach back past 7 calendar days', () {
      final f = find([
        _day(date: ago(9), illness: true),
        _day(date: ago(8), illness: true),
        _day(date: ago(2)),
        _day(date: ago(1)),
      ]);
      expect(f, isNull);
    });

    test('too few RHR nights stays silent even if the drift looks big', () {
      final f = find([
        _day(date: ago(2), rhr: 50),
        _day(date: ago(1), rhr: 58),
        _day(date: ago(0), rhr: 50),
      ]);
      expect(f, isNull);
    });
  });
}
