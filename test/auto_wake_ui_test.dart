// Alarm-screen Auto Wake UI: entry card, honest hero states, collision note,
// and the explicit setup editor (Save disabled until the rule is complete).

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/auto_wake.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/ui2/profile/alarm.dart';

AutoWakeConfig _config({
  bool enabled = true,
  int mask = 0x1F,
  int maxSleep = 600,
  int smart = 30,
}) => AutoWakeConfig(
  enabled: enabled,
  weekdaysMask: mask,
  emergencyHour: 10,
  emergencyMinute: 0,
  maxSleepMinutes: maxSleep,
  smartWindowMinutes: smart,
);

Widget _app(Widget child) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: child,
);

void main() {
  setUp(() => ClockFormatController.seed(ClockFormat.h24));
  tearDown(() => ClockFormatController.debugReset);

  testWidgets('off card summarises nothing and opens the editor', (t) async {
    await t.binding.setSurfaceSize(const Size(800, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      _app(
        AlarmScreenView(
          connected: true,
          now: DateTime(2026, 6, 1, 21),
          autoWake: AutoWakeConfig.defaults,
          autoWakeSleepNeed: const AutoWakeSleepNeed(
            minutes: kAutoWakeDefaultSleepNeedMin,
            isEstimate: true,
          ),
          onSaveAutoWake: (_) async {},
        ),
      ),
    );
    expect(find.text('Auto Wake'), findsOneWidget);
    expect(
      find.text('Off · Wake based on your sleep need instead of a fixed time'),
      findsOneWidget,
    );

    await t.tap(find.text('Auto Wake'));
    await t.pumpAndSettle();
    // Incomplete new rule: the hint is shown and Save does not close the sheet.
    expect(find.textContaining('Choose days, a fallback time'), findsOneWidget);
    final saves = find.text('Save');
    expect(saves, findsWidgets);
    await t.tap(saves.last);
    await t.pump();
    expect(find.text('Emergency fallback'), findsOneWidget);
  });

  testWidgets('enabled card shows days, max sleep, fallback and sleep need', (
    t,
  ) async {
    await t.pumpWidget(
      _app(
        AlarmScreenView(
          connected: true,
          now: DateTime(2026, 6, 1, 21),
          autoWake: _config(),
          autoWakeSleepNeed: const AutoWakeSleepNeed(
            minutes: kAutoWakeDefaultSleepNeedMin,
            isEstimate: true,
          ),
        ),
      ),
    );
    expect(find.textContaining('Max sleep 10 h'), findsOneWidget);
    expect(find.textContaining('Fallback 10:00'), findsOneWidget);
    expect(find.textContaining('Sleep need: 8 h estimate'), findsOneWidget);
  });

  testWidgets('editor saves an existing complete rule', (t) async {
    await t.binding.setSurfaceSize(const Size(800, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    AutoWakeConfig? saved;
    await t.pumpWidget(
      _app(
        AlarmScreenView(
          connected: true,
          now: DateTime(2026, 6, 1, 21),
          autoWake: _config(),
          onSaveAutoWake: (c) async => saved = c,
        ),
      ),
    );
    await t.tap(find.textContaining('Max sleep 10 h'));
    await t.pumpAndSettle();
    expect(find.text('Emergency fallback'), findsOneWidget);
    await t.tap(find.text('Save').last);
    await t.pumpAndSettle();
    expect(saved, isNotNull);
    expect(saved!.enabled, isTrue);
    expect(saved!.weekdaysMask, 0x1F);
    expect(saved!.emergencyHour, 10);
    expect(saved!.maxSleepMinutes, 600);
    expect(saved!.smartWindowMinutes, 30);
  });

  testWidgets(
    'hero shows the planned deadline and promise only when confirmed',
    (t) async {
      final deadline = DateTime(2026, 6, 2, 6, 30);
      final plan = AutoWakeActivePlan(
        nightDayLabel: '2026-06-02',
        onsetTsSec: DateTime(2026, 6, 1, 22).millisecondsSinceEpoch ~/ 1000,
        trusted: true,
        windowStartEpoch:
            DateTime(2026, 6, 2, 6).millisecondsSinceEpoch ~/ 1000,
        deadlineEpoch: deadline.millisecondsSinceEpoch ~/ 1000,
        emergencyEpoch: DateTime(2026, 6, 2, 10).millisecondsSinceEpoch ~/ 1000,
        sleepNeedMin: 480,
        sleepNeedIsEstimate: false,
        armedRemoteId: 'BAND-A',
        rearmedToDeadline: true,
      );
      Widget view(AlarmArmState state) => _app(
        AlarmScreenView(
          armedAt: deadline,
          state: state,
          connected: true,
          now: DateTime(2026, 6, 2, 6),
          autoWake: _config(),
          autoWakePlan: plan,
          onSaveAutoWake: (_) async {},
        ),
      );

      await t.pumpWidget(view(AlarmArmState.confirmed));
      expect(find.textContaining('Asleep since 22:00'), findsOneWidget);
      expect(
        find.textContaining('Light-sleep window 06:00 – 06:30'),
        findsOneWidget,
      );
      expect(find.textContaining('Guaranteed by 06:30'), findsOneWidget);
      expect(find.text('The band still has an old alarm'), findsNothing);

      await t.pumpWidget(view(AlarmArmState.unknown));
      expect(find.textContaining('Asleep since 22:00'), findsOneWidget);
      expect(find.textContaining('Guaranteed by 06:30'), findsNothing);
    },
  );

  testWidgets('emergency fallback hero note and no stale warning', (t) async {
    Widget view(AlarmArmState state) => _app(
          AlarmScreenView(
            armedAt: DateTime(2026, 6, 2, 10),
            state: state,
            connected: true,
            now: DateTime(2026, 6, 1, 21),
            autoWake: _config(),
            onSaveAutoWake: (_) async {},
          ),
        );
    await t.pumpWidget(view(AlarmArmState.confirmed));
    expect(find.textContaining('Emergency fallback armed'), findsOneWidget);
    expect(find.text('The band still has an old alarm'), findsNothing);

    await t.pumpWidget(view(AlarmArmState.unknown));
    expect(find.textContaining('Emergency fallback armed'), findsNothing);
    expect(
      find.textContaining('Emergency fallback selected'),
      findsOneWidget,
    );
  });

  testWidgets('collision surfaces both times and says which one wins', (
    t,
  ) async {
    Widget view(AlarmArmState state) => _app(
          AlarmScreenView(
            armedAt: DateTime(2026, 6, 2, 7, 30),
            state: state,
            connected: true,
            now: DateTime(2026, 6, 1, 21),
            alarms: const [
              AlarmItem(
                id: 'fixed',
                hour: 7,
                minute: 30,
                weekdaysMask: kAlarmEveryDayMask,
              ),
            ],
            autoWake: _config(),
            onSaveAutoWake: (_) async {},
          ),
        );
    await t.pumpWidget(view(AlarmArmState.confirmed));
    expect(find.text('Two wake alarms this morning'), findsOneWidget);
    expect(find.textContaining('Fixed at 07:30'), findsOneWidget);
    expect(find.textContaining('Auto Wake at 10:00'), findsOneWidget);
    expect(find.textContaining('earlier one: 07:30'), findsOneWidget);

    await t.pumpWidget(view(AlarmArmState.unknown));
    expect(find.textContaining('band holds'), findsNothing);
    expect(
      find.textContaining('earlier one will be used: 07:30'),
      findsOneWidget,
    );
  });
}
