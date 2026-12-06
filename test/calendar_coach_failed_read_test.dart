import 'dart:collection';

import 'package:device_calendar/device_calendar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/integrations/calendar.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Fake implements DeviceCalendarPlugin {
  _Fake(this.cals, this.evs);
  final Result<UnmodifiableListView<Calendar>> cals;
  final Result<UnmodifiableListView<Event>> evs;
  @override
  Future<Result<bool>> hasPermissions() async => Result<bool>()..data = true;
  @override
  Future<Result<UnmodifiableListView<Calendar>>> retrieveCalendars() async => cals;
  @override
  Future<Result<UnmodifiableListView<Event>>> retrieveEvents(String? id, RetrieveEventsParams? p) async => evs;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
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
}
