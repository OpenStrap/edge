import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/battery_forecast.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';

void main() {
  testWidgets('the call row toggles and carries the battery warning',
      (t) async {
    bool? sent;
    await t.pumpWidget(MaterialApp(
        home: NotificationSettingsView(
            callBuzz: false, onCallBuzzChanged: (v) => sent = v)));
    expect(find.text('Batteries will drain faster'), findsOneWidget);
    await t.tap(find.text('Buzz on incoming calls'));
    expect(sent, isTrue);
  });

  testWidgets('no call row or warning where it cannot work', (t) async {
    await t.pumpWidget(const MaterialApp(home: NotificationSettingsView()));
    expect(find.text('Buzz on incoming calls'), findsNothing);
    expect(find.text('Batteries will drain faster'), findsNothing);
  });

  testWidgets('the denied-notifications banner sits below the call row',
      (t) async {
    await t.pumpWidget(const MaterialApp(
        home: NotificationSettingsView(callBuzz: true, granted: false)));
    expect(
        t.getTopLeft(find.text('Buzz on incoming calls')).dy,
        lessThan(t
            .getTopLeft(find.text('Notifications are off at the system level'))
            .dy));
  });

  group('band page battery row with call alerts on', () {
    const band = HealthSource(
        name: 'Band',
        kind: 'Band',
        icon: Icons.watch,
        tier: null,
        isBand: true,
        batteryPct: 60);
    Future<void> pump(WidgetTester t, BatteryForecast f, {bool on = true}) =>
        t.pumpWidget(MaterialApp(
            home: DeviceDetailView(band, forecast: f, callBuzz: on)));
    BatteryForecast usable() => BatteryForecast(
        samplesUsed: 40,
        spanUsed: const Duration(hours: 10),
        drainPctPerHour: 0.5,
        currentPct: 60,
        predictedEmptyAt: DateTime.now().add(const Duration(hours: 120)));

    testWidgets('says what is left and what a full charge lasts', (t) async {
      await pump(t, usable());
      expect(
          find.textContaining('With call alerts on: about 5 days left · '
              'a full charge lasts about 8 days'),
          findsOneWidget);
    });

    testWidgets('says it is measuring instead of guessing', (t) async {
      await pump(
          t, const BatteryForecast.abstain('need_span:have=60m,need=480m'));
      expect(find.textContaining('needs about 8 h of readings'),
          findsOneWidget);
    });

    testWidgets('nothing extra on the charger or with alerts off', (t) async {
      await pump(t, const BatteryForecast.abstain(ForecastNote.charging));
      expect(find.textContaining('call alerts on'), findsNothing);
      await pump(t, usable(), on: false);
      expect(find.textContaining('call alerts on'), findsNothing);
      expect(find.textContaining('about 5 days left'), findsOneWidget);
    });
  });
}
