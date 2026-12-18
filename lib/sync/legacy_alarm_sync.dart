// Older builds read one weekly slot per weekday and a list of one-time
// epochs. Keep that view usable across a downgrade without flattening the
// user's full set of rules on the next upgrade.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/db.dart';
import '../state/alarm_schedule.dart';

/// Thrown when the legacy one-time alarm mirror write fails.
class LegacyAlarmMirrorException extends StateError {
  LegacyAlarmMirrorException(super.message);
}

AlarmItem? _slot(Iterable<AlarmItem> alarms, int weekday) {
  AlarmItem? best;
  for (final alarm in alarms) {
    if (!alarm.repeatsOn(weekday + 1)) continue;
    if (best == null ||
        (alarm.enabled && !best.enabled) ||
        (alarm.enabled == best.enabled &&
            alarm.hour * 60 + alarm.minute < best.hour * 60 + best.minute)) {
      best = alarm;
    }
  }
  return best;
}

Map<String, Object?> _row(int day, AlarmItem alarm) => {
  'weekday': day,
  'hour': alarm.hour,
  'minute': alarm.minute,
  'enabled': alarm.enabled ? 1 : 0,
  'smart_window_minutes': alarm.smartWindowMinutes,
};

// A damaged local receipt must never prevent an alarm from being armed.
// With no reliable baseline, rebuild the old view from the current rules.
Map? _snapshot(String? raw) {
  if (raw == null) return null;
  try {
    final value = jsonDecode(raw);
    if (value is Map && value['once'] is List && value['days'] is List) {
      final days = value['days'] as List;
      if (days.length == 7 && days.every((d) => d == null || d is Map)) {
        return value;
      }
    }
  } on FormatException {
    return null;
  }
  return null;
}

/// Only import a change when the old view differs from what we last wrote
/// AND the corresponding unified slot has not changed in the meantime.
Future<List<AlarmItem>> reconcileLegacyAlarms(
  SharedPreferences prefs,
  DateTime now,
  int generation,
) => LocalDb.alarmTransaction(generation, (txn) async {
  final items = {
    for (final r in await txn.query('alarms', orderBy: 'hour, minute, id'))
      r['id'] as String: AlarmItem.fromRow(r),
  };
  final raw = await LocalDb.getCursor(LocalDb.alarmSnapshot, txn: txn);
  final slots = {
    for (final r in await txn.query('alarm_schedule')) r['weekday'] as int: r,
  };
  final stamp = now.millisecondsSinceEpoch;
  final once = parseOnceAlarms(prefs.getString(kOnceAlarmsKey), now);
  if (raw == null && items.isEmpty && slots.isEmpty && once.isEmpty) {
    return <AlarmItem>[];
  }
  Future<void> put(AlarmItem item) async {
    final updated = item.copyWith(updatedAtMs: stamp);
    await LocalDb.upsertAlarmInTransaction(txn, updated.toRow());
    items[item.id] = updated;
  }

  final previous = _snapshot(raw);
  if (previous != null) {
    final days = previous['days'] as List;
    final cleared =
        (days.any((day) => day != null) ||
            (previous['once'] as List).isNotEmpty) &&
        prefs.getBool('alarm_schedule_cleared') == true &&
        slots.isEmpty &&
        once.isEmpty;
    if (cleared && items.isNotEmpty) {
      // The old Cancel All includes days that its UI could not display.
      for (final item in items.values) {
        await LocalDb.deleteAlarmInTransaction(
          txn,
          item.id,
          deletedAtMs: stamp,
        );
      }
      items.clear();
    } else {
      for (var day = 0; day < 7; day++) {
        final before = days[day] as Map?;
        final edited = slots[day];
        final owner = _slot(items.values, day);
        if (mapEquals(before, edited) ||
            !mapEquals(before, owner == null ? null : _row(day, owner))) {
          continue;
        }
        final bit = 1 << day;
        final remainder = (owner?.weekdaysMask ?? 0) & ~bit;
        if (remainder != 0) {
          await put(owner!.copyWith(weekdaysMask: remainder));
        }
        if (edited == null && owner == null) continue;
        final value = edited ?? before!;
        await put(
          AlarmItem(
            id: owner != null && remainder == 0
                ? owner.id
                : 'rollback_${stamp}_$day',
            weekdaysMask: bit,
            hour: value['hour'] as int,
            minute: value['minute'] as int,
            enabled: edited != null && edited['enabled'] == 1,
            label: owner?.label ?? '',
            smartWindowMinutes: value['smart_window_minutes'] as int,
          ),
        );
      }

      final oldOnce = parseOnceAlarms(jsonEncode(previous['once']), now);
      final removed = oldOnce.toSet().difference(once.toSet());
      for (final item in items.values.toList()) {
        final at = item.onceDateTime();
        if (item.enabled &&
            at != null &&
            removed.contains(at.millisecondsSinceEpoch ~/ 1000)) {
          await put(item.copyWith(enabled: false));
        }
      }
      for (final item in migrateLegacyAlarms(
        const [],
        once.where((e) => !oldOnce.contains(e)).toList(),
        now,
      )) {
        if (!items.values.any(
          (a) => a.enabled && a.onceDateTime() == item.onceDateTime(),
        )) {
          await put(item.copyWith(id: 'rollback_${stamp}_${item.id}'));
        }
      }
    }
  }

  final days = <Map<String, Object?>?>[];
  for (var day = 0; day < 7; day++) {
    final owner = _slot(items.values, day);
    final row = owner == null ? null : _row(day, owner);
    days.add(row);
    if (mapEquals(slots[day], row)) continue;
    await txn.delete('alarm_schedule', where: 'weekday = ?', whereArgs: [day]);
    if (row != null) await txn.insert('alarm_schedule', row);
  }
  final epochs = {
    for (final item in items.values)
      if (item.isOneTime && item.enabled)
        if (item.onceDateTime() case final at? when at.isAfter(now))
          at.millisecondsSinceEpoch ~/ 1000,
  }.toList()..sort();
  final stored = prefs.getString(kOnceAlarmsKey);
  if ((stored != null || epochs.isNotEmpty) &&
      stored != jsonEncode(epochs) &&
      !await saveOnceAlarms(prefs, epochs)) {
    throw LegacyAlarmMirrorException('Could not update the legacy one-time alarms');
  }
  final snapshot = jsonEncode({'days': days, 'once': epochs});
  if (snapshot != raw) {
    await LocalDb.setCursor(LocalDb.alarmSnapshot, snapshot, txn: txn);
  }
  return [
    for (final r in await txn.query('alarms', orderBy: 'hour, minute, id'))
      AlarmItem.fromRow(r),
  ];
});
