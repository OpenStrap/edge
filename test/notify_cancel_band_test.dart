import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/notification_center.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';
import 'package:openstrap_edge/notify/notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ch = MethodChannel('dexterous.com/flutter/local_notifications');
  const water = NotificationService.idWaterBase;

  Future<List<int>> cancelled(
      {bool queryFails = false, Set<int> keep = const {}}) async {
    final ids = <int>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(ch, (call) async {
      switch (call.method) {
        case 'cancel':
          ids.add((call.arguments as Map)['id'] as int);
        case 'pendingNotificationRequests':
          if (queryFails) throw PlatformException(code: 'x');
          return [
            {'id': water + 1},
            {'id': water + 40}, // outside the band
          ];
        case 'getActiveNotifications':
          return [
            {'id': water + 3},
          ];
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(ch, null));
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    await NotificationService.instance.cancelBand(water, 40, keep: keep);
    return ids;
  }

  test('cancels only the pending or shown ids in the band', () async {
    expect(await cancelled(), [water + 1, water + 3]);
  });

  test('a kept id is not cancelled, also when the query fails', () async {
    expect(await cancelled(keep: {water + 3}), [water + 1]);
    expect(await cancelled(queryFails: true, keep: {water + 3}),
        isNot(contains(water + 3)));
  });

  test('cancels the whole band when the query fails', () async {
    expect(await cancelled(queryFails: true),
        [for (var i = 0; i < 40; i++) water + i]);
  });

  test('a due habit reminder survives the standing pass and the habit pass',
      () async {
    const habits = NotificationService.idHabitsBase;
    final now = DateTime.now();
    int sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
    SharedPreferences.setMockInitialValues({
      'habit_slot_armed': [
        '$habits:${sec(now.subtract(const Duration(minutes: 2)))}:custom_a',
        '${habits + 1}:${sec(now.subtract(const Duration(minutes: 2)))}:custom_b',
        '${habits + 2}:${sec(now.add(const Duration(hours: 1)))}:custom_a',
      ],
    });
    final ids = <int>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(ch, (call) async {
      switch (call.method) {
        case 'cancel':
          ids.add((call.arguments as Map)['id'] as int);
        case 'pendingNotificationRequests':
          return [
            for (var i = 0; i < 3; i++) {'id': habits + i},
          ];
        case 'getActiveNotifications':
          return <Object?>[];
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(ch, null));
    AndroidFlutterLocalNotificationsPlugin.registerWith();

    await NotificationCenter.instance
        .scheduleStandingReminders(const NotificationPrefs());
    expect(ids.where(NotificationService.isHabitSlot), [habits + 2]);

    // custom_b was ticked: its card goes, custom_a's stays.
    ids.clear();
    await NotificationCenter.instance.armHabitReminders([
      (key: 'custom_a', label: 'A', at: now.add(const Duration(hours: 1))),
    ], owed: (key, at) => key == 'custom_a' && !at.isAfter(now));
    expect(ids, isNot(contains(habits)));
    expect(ids, contains(habits + 1));
    final p = await SharedPreferences.getInstance();
    expect([
      for (final e in p.getStringList('habit_slot_armed')!) e.split(':').first,
    ], ['$habits', '${habits + 1}']);
  });

  test('a habit reminder keeps the name the user typed', () async {
    SharedPreferences.setMockInitialValues({'locale_override': 'de'});
    Map<Object?, Object?>? sent;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(ch, (call) async {
      switch (call.method) {
        case 'initialize':
          return true;
        case 'zonedSchedule':
          sent = call.arguments as Map;
        case 'pendingNotificationRequests':
        case 'getActiveNotifications':
          return <Object?>[];
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(ch, null));
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    final svc = NotificationService.instance;
    svc.debugProbePermission = () async => true;
    addTearDown(() => svc.debugProbePermission = null);
    await svc.ensureTimezone();

    expect(await NotificationService.osText('Water'), isNot('Water'));
    await NotificationCenter.instance.armHabitReminders([
      (
        key: 'custom_a',
        label: 'Water',
        at: DateTime.now().add(const Duration(hours: 1)),
      ),
    ]);
    expect(sent, isNotNull);
    expect(sent!['title'], isNot('Habit'));
    expect(sent!['body'], 'Water');
  });
}
