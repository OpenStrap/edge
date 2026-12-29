import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/notification_service.dart';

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
}
