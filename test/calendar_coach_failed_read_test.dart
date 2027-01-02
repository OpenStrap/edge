import 'dart:collection';
import 'dart:convert';

import 'package:device_calendar/device_calendar.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/integrations/calendar.dart';
import 'package:openstrap_edge/notify/notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Fake implements DeviceCalendarPlugin {
  _Fake(this.cals, this.evs);
  final Result<UnmodifiableListView<Calendar>> cals;
  final Result<UnmodifiableListView<Event>> evs;
  @override
  Future<Result<bool>> hasPermissions() async => Result<bool>()..data = true;
  @override
  Future<Result<UnmodifiableListView<Calendar>>> retrieveCalendars() async => cals;
  RetrieveEventsParams? asked;
  @override
  Future<Result<UnmodifiableListView<Event>>> retrieveEvents(String? id, RetrieveEventsParams? p) async {
    asked = p;
    return evs;
  }
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Parses its event only when asked, as the real plugin does.
class _IosFake extends _Fake {
  _IosFake(Result<UnmodifiableListView<Calendar>> cals, this.json) : super(cals, Result<UnmodifiableListView<Event>>());
  final Map<String, dynamic> json;
  @override
  Future<Result<UnmodifiableListView<Event>>> retrieveEvents(String? id, RetrieveEventsParams? p) async =>
      Result<UnmodifiableListView<Event>>()..data = UnmodifiableListView([Event.fromJson(json)]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({'integration_calendar_on': true}));

  test('failed calendar list is not reported as an empty day', () async {
    final out = await calendarForCoach(plugin: _Fake(Result<UnmodifiableListView<Calendar>>(), Result<UnmodifiableListView<Event>>()..data = UnmodifiableListView([])));
    expect(out, isNot(contains('"events"')));
    expect(out, contains('could not be read'));
  });

  test('failed per-calendar read is not reported as an empty day', () async {
    final cals = Result<UnmodifiableListView<Calendar>>()..data = UnmodifiableListView([Calendar(id: 'a', name: 'Work')]);
    final out = await calendarForCoach(plugin: _Fake(cals, Result<UnmodifiableListView<Event>>()));
    expect(out, contains('could not be read'));
  });

  test('successful empty read still returns events []', () async {
    final cals = Result<UnmodifiableListView<Calendar>>()..data = UnmodifiableListView([Calendar(id: 'a', name: 'Work')]);
    final out = await calendarForCoach(plugin: _Fake(cals, Result<UnmodifiableListView<Event>>()..data = UnmodifiableListView([])));
    expect(out, contains('"events":[]'));
  });

  test('an all-day event spanning days keeps its last day', () {
    Map<String, Object?> json(int lastDay) => calendarEventJson(
        Event('a',
            title: 'Conference',
            start: TZDateTime.utc(2026, 3, 9),
            end: TZDateTime.utc(2026, 3, lastDay),
            allDay: true),
        'Work');
    expect(json(13)['date'], '2026-03-09');
    expect(json(13)['end_date'], '2026-03-13');
    expect(json(9), isNot(contains('end_date')));
  });

  // Before the tests below, which swap the zone database themselves.
  test('using the calendar keeps zones the plugin does not know', () async {
    const zones = MethodChannel('flutter_timezone');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(zones, (_) async => 'Asia/Calcutta');
    messenger.setMockMethodCallHandler(DeviceCalendarPlugin.channel,
        (c) async => c.method == 'retrieveCalendars' ? '[]' : true);
    addTearDown(() {
      messenger.setMockMethodCallHandler(zones, null);
      messenger.setMockMethodCallHandler(DeviceCalendarPlugin.channel, null);
    });
    await NotificationService.instance.ensureTimezone();
    expect(await setCalendarEnabled(true), isTrue);
    expect(await calendarForCoach(), contains('"events":[]'));
    await NotificationService.instance.ensureTimezone();
    expect(local.name, 'Asia/Calcutta');
  });

  for (final zone in ['America/Los_Angeles', 'Asia/Kolkata']) {
    test('a one-day ios all-day event stays on its own day in $zone', () async {
      const channel = MethodChannel('flutter_timezone');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => zone);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      // Loads the zones and leaves the local zone on UTC.
      DeviceCalendarPlugin();
      final loc = getLocation(zone);
      final cals = Result<UnmodifiableListView<Calendar>>()..data = UnmodifiableListView([Calendar(id: 'a', name: 'Work')]);
      final out = await calendarForCoach(
          plugin: _IosFake(cals, {
        'eventId': 'e',
        'calendarId': 'a',
        'eventTitle': 'Holiday',
        'eventAllDay': true,
        'eventStartDate': TZDateTime(loc, 2026, 3, 10).millisecondsSinceEpoch,
        'eventEndDate': TZDateTime(loc, 2026, 3, 10, 23, 59, 59).millisecondsSinceEpoch,
      }));
      final e = ((jsonDecode(out) as Map)['events'] as List).single as Map;
      expect(e['date'], '2026-03-10');
      expect(e, isNot(contains('end_date')));
    });
  }

  test('window ends at local midnight across a dst change', () async {
    final cals = Result<UnmodifiableListView<Calendar>>()..data = UnmodifiableListView([Calendar(id: 'a', name: 'Work')]);
    final f = _Fake(cals, Result<UnmodifiableListView<Event>>()..data = UnmodifiableListView([]));
    await calendarForCoach(plugin: f, now: DateTime(2026, 3, 7, 12));
    expect(f.asked!.endDate, DateTime(2026, 3, 10));
  });
}
