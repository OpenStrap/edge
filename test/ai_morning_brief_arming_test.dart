// The morning briefing arms for TODAY only — ahead of its slot, or inside the
// late-fire grace window just past it — so a later pass never arms tomorrow's
// occurrence off today's data readiness; the nightly sweep is today-only too.

import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/ai/ai_prefs.dart';
import 'package:openstrap_edge/ai/reminder_plan.dart';
import 'package:openstrap_edge/notify/notification_center.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';
import 'package:openstrap_edge/notify/notification_service.dart';

void main() {
  List<int> armedAt(int nowMin) {
    final plan = aiReminderPlan(
      const AiPrefs(),
      remindersEnabled: const NotificationPrefs().remindersEnabled,
      aiConfigured: true,
      lastNightDataReady: true,
      journalDoneToday: false,
    ).where((s) => NotificationService.maySchedule(s.id));
    return [
      for (final s in plan)
        if (NotificationCenter.aiSlotArmable(
            s.id, s.hour * 60 + s.minute, nowMin))
          s.id,
    ];
  }

  test('morning briefing arms for today only: ahead of the slot or in grace', () {
    // Slot is 08:00; the grace window reaches 11:00.
    for (final now in [6 * 60, 7 * 60 + 59, 8 * 60, 9 * 60, 10 * 60 + 59]) {
      expect(armedAt(now), contains(NotificationService.idMorningBrief),
          reason: 'pass at minute $now');
    }
  });

  test('past the grace window the morning slot is NOT armed for tomorrow', () {
    // A pass at 14:00 must not arm tomorrow 08:00: tomorrow's readiness is
    // established by tomorrow's own pass, not reused from today.
    for (final now in [11 * 60, 12 * 60, 21 * 60, 23 * 60 + 59]) {
      expect(armedAt(now), isNot(contains(NotificationService.idMorningBrief)),
          reason: 'pass at minute $now');
    }
  });

  test('evening sweep is still today-only', () {
    const id = NotificationService.idEveningBrief;
    expect(NotificationCenter.aiSlotArmable(id, 21 * 60, 20 * 60), isTrue);
    expect(NotificationCenter.aiSlotArmable(id, 21 * 60, 21 * 60), isFalse);
    expect(NotificationCenter.aiSlotArmable(id, 21 * 60, 22 * 60), isFalse);
  });

  test('journal prompt arms after its slot too (rolls to tomorrow)', () {
    const id = NotificationService.idJournalLog;
    expect(NotificationCenter.aiSlotArmable(id, 22 * 60, 20 * 60), isTrue);
    expect(NotificationCenter.aiSlotArmable(id, 22 * 60, 22 * 60 + 30), isTrue);
  });

  test('journal slot handled only when logged shortly before it', () {
    bool h(DateTime at, DateTime now, DateTime? done) =>
        NotificationCenter.journalSlotIsHandled(at, now, done);
    // logged 23:00, app opened 23:30, slot 00:15 next date: tonight's prompt
    expect(h(DateTime(2026, 12, 19, 0, 15), DateTime(2026, 12, 18, 23, 30),
        DateTime(2026, 12, 18, 23, 0)), isTrue);
    // logged 00:20 Dec 18 after the prompt, opened 13:00: Dec 19 slot stays
    expect(h(DateTime(2026, 12, 19, 0, 15), DateTime(2026, 12, 18, 13, 0),
        DateTime(2026, 12, 18, 0, 20)), isFalse);
    // night shift: logged 07:00, opened 20:00, slot 07:30 next morning
    expect(h(DateTime(2026, 12, 20, 7, 30), DateTime(2026, 12, 19, 20, 0),
        DateTime(2026, 12, 19, 7, 0)), isFalse);
    // same-date slot is handled regardless
    expect(h(DateTime(2026, 12, 18, 22, 0), DateTime(2026, 12, 18, 9, 0), null),
        isTrue);
  });

  test('post-midnight slot: a daytime entry still handles tonight', () {
    // logged 11:00 Dec 18, pass 23:00, slot 00:30 Dec 19: Dec 18 is logged
    expect(
        NotificationCenter.journalSlotIsHandled(DateTime(2026, 12, 19, 0, 30),
            DateTime(2026, 12, 18, 23, 0), DateTime(2026, 12, 18, 11, 0)),
        isTrue);
    // logged 05:00 Dec 18 (late for the night before): slot stays
    expect(
        NotificationCenter.journalSlotIsHandled(DateTime(2026, 12, 19, 0, 30),
            DateTime(2026, 12, 18, 23, 0), DateTime(2026, 12, 18, 5, 0)),
        isFalse);
  });

  test('post-midnight pass: calendar date alone must not count as handled', () {
    // 00:05 Dec 19, entry logged 23:00 Dec 18, slot 00:15 today: still handled
    // via the doneAt window even though the same-date rule is off.
    expect(
        NotificationCenter.journalSlotIsHandled(DateTime(2026, 12, 19, 0, 15),
            DateTime(2026, 12, 19, 0, 5), DateTime(2026, 12, 18, 23, 0), false),
        isTrue);
    // no entry near the slot: not handled, and same-date is ignored
    expect(
        NotificationCenter.journalSlotIsHandled(DateTime(2026, 12, 19, 22, 0),
            DateTime(2026, 12, 19, 9, 0), null, false),
        isFalse);
  });

  test('a slot just past fires late within the grace window, not tomorrow', () {
    // Sync landed at 08:30 for an 08:00 slot: fire ~now instead of next 08:00.
    final late =
        NotificationCenter.morningBriefLateFire(8 * 60, DateTime(2025, 1, 6, 8, 30));
    expect(late, isNotNull);
    expect(late!.hour, 8);
    expect(late.minute, 32);
  });

  test('a slot long past rolls to tomorrow — no 14:00 "morning" briefing', () {
    expect(
        NotificationCenter.morningBriefLateFire(8 * 60, DateTime(2025, 1, 6, 11, 0)),
        isNull);
    expect(
        NotificationCenter.morningBriefLateFire(8 * 60, DateTime(2025, 1, 6, 23, 0)),
        isNull);
  });

  test('a slot still ahead is not "late"', () {
    expect(
        NotificationCenter.morningBriefLateFire(8 * 60, DateTime(2025, 1, 6, 7, 59)),
        isNull);
  });
}
