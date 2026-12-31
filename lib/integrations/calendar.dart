// The phone's own calendar (EventKit / CalendarContract), so the coach can
// weigh tomorrow's plans against tonight's recovery and add a block the user
// approves. No account: whatever calendars the phone already syncs. Event
// titles reach the coach's model only when this is switched on.

import 'dart:convert';

import 'package:device_calendar/device_calendar.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../notify/notification_service.dart';

const _kOn = 'integration_calendar_on';

/// Without its own zone setup, which would swap the app's zone database for a
/// smaller one (no Asia/Calcutta) and put the local zone back to UTC.
DeviceCalendarPlugin _plugin() => DeviceCalendarPlugin(shouldInitTimezone: false);

Future<bool> calendarEnabled() async =>
    (await SharedPreferences.getInstance()).getBool(_kOn) ?? false;

/// Turning it on asks for calendar access; false when the user refuses.
Future<bool> setCalendarEnabled(bool on) async {
  if (on) {
    final p = _plugin();
    final has = (await p.hasPermissions()).data ?? false;
    if (!has && !((await p.requestPermissions()).data ?? false)) return false;
  }
  await (await SharedPreferences.getInstance()).setBool(_kOn, on);
  return true;
}

String? _date(DateTime? d) => d?.toIso8601String().substring(0, 10);

/// One event as the coach sees it. All-day events carry dates only; the
/// plugin's all-day end already is the last day, not the midnight after it.
Map<String, Object?> calendarEventJson(Event e, String calendar) => {
      'title': e.title ?? '(no title)',
      'calendar': calendar,
      if (e.allDay ?? false) ...{
        'all_day': true,
        'date': _date(e.start),
        if ((_date(e.end) ?? '').compareTo(_date(e.start) ?? '') > 0)
          'end_date': _date(e.end),
      } else ...{
        'start': e.start?.toLocal().toIso8601String(),
        'end': e.end?.toLocal().toIso8601String(),
      },
    };

/// Events from now until [daysAhead] days out, soonest first.
Future<String> calendarForCoach({int daysAhead = 2, DeviceCalendarPlugin? plugin, DateTime? now}) async {
  if (!await calendarEnabled()) {
    return 'Calendar is off. The user can turn it on in Profile > Connections.';
  }
  final p = plugin ?? _plugin();
  if (!((await p.hasPermissions()).data ?? false)) {
    return 'Calendar access was withdrawn in the phone settings.';
  }
  now ??= DateTime.now();
  final end = DateTime(now.year, now.month, now.day + daysAhead.clamp(1, 14) + 1);
  const unread = 'The calendar could not be read right now, so say you could not check it rather than assuming the day is free.';
  final calRes = await p.retrieveCalendars();
  if (!calRes.isSuccess) return unread;
  final cals = calRes.data!;
  // iOS all-day events are read in the local zone, so set it before any event
  // is parsed.
  await NotificationService.instance.ensureTimezone();
  final out = <({DateTime at, Map<String, Object?> json})>[];
  for (final c in cals) {
    final evRes = await p.retrieveEvents(c.id, RetrieveEventsParams(startDate: now, endDate: end));
    if (!evRes.isSuccess) return unread;
    for (final e in evRes.data!) {
      out.add((at: e.start ?? now, json: calendarEventJson(e, c.name ?? '')));
    }
  }
  out.sort((a, b) => a.at.compareTo(b.at));
  return jsonEncode({'from': now.toIso8601String(), 'events': [for (final o in out) o.json]});
}

/// Adds one event to the phone's default writable calendar.
Future<String> addCalendarEvent(
    {required String title, required DateTime start, required DateTime end, String? note}) async {
  if (!await calendarEnabled()) throw StateError('Calendar is off in Connections.');
  if (!end.isAfter(start)) throw ArgumentError('The event must end after it starts.');
  final p = _plugin();
  final cals = ((await p.retrieveCalendars()).data ?? const <Calendar>[])
      .where((c) => !(c.isReadOnly ?? true))
      .toList();
  if (cals.isEmpty) throw StateError('No calendar on this phone accepts new events.');
  final cal = cals.firstWhere((c) => c.isDefault ?? false, orElse: () => cals.first);
  await NotificationService.instance.ensureTimezone();
  final r = await p.createOrUpdateEvent(Event(cal.id,
      title: title,
      description: note,
      start: TZDateTime.from(start, local),
      end: TZDateTime.from(end, local)));
  if (r == null || !r.isSuccess) {
    throw StateError('The calendar refused the event${r?.errors.isNotEmpty ?? false ? ': ${r!.errors.first.errorMessage}' : ''}.');
  }
  return 'Added "$title" to ${cal.name}.';
}
