// Settings › Vitals only: the words around the numbers name no score either —
// Today's first-weeks card, and the reminder and wind-down notification text,
// which are armed ahead of time and fire with no Dart running.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/ai/ai_prefs.dart';
import 'package:openstrap_edge/ai/reminder_plan.dart';
import 'package:openstrap_edge/notify/notification_center.dart';
import 'package:openstrap_edge/notify/notification_service.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/screens/home_screen.dart' show firstWeekCard;
import 'package:openstrap_edge/ui2/ui2.dart';

final _score = RegExp(r'recover|strain|readiness|stress|need', caseSensitive: false);

List<AiReminderSlot> _plan({required bool scores}) => aiReminderPlan(
      const AiPrefs(),
      remindersEnabled: true,
      aiConfigured: true,
      lastNightDataReady: true,
      journalDoneToday: false,
      scores: scores,
    );

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  testWidgets('the first-weeks card counts down to readings, not scores',
      (t) async {
    VitalsOnlyMode.instance.set(true);
    addTearDown(() => VitalsOnlyMode.instance.set(false));
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(
        body: Builder(
            builder: (c) => firstWeekCard(c,
                days: 2, strainScored: false, recoveryNightsLeft: 3)),
      ),
    ));
    expect(find.textContaining(_score), findsNothing);
    expect(
        find.text('Resting HR, and HRV if your band records it: the morning after your first night'),
        findsOneWidget);
    expect(find.text('Your usual range: from night $kUsualMinDays'),
        findsOneWidget);
  });

  test('the morning and journal reminders name no score', () {
    for (final s in _plan(scores: false)) {
      expect(s.body, isNot(contains(_score)), reason: '${s.id}');
    }
    final morning = _plan(scores: true)
        .firstWhere((s) => s.id == NotificationService.idMorningBrief);
    expect(morning.body, contains('recovery'));
  });

  test('wind-down keeps the nudge and drops the bedtime worked from need', () {
    expect(NotificationCenter.windDownBody(1350, scores: false),
        'Time to start slowing down for the night.');
    expect(NotificationCenter.windDownBody(1350),
        startsWith('Your bedtime is around'));
  });
}
