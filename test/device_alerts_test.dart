// Tests for the charging/low-battery alert de-dupe (issue #179 — "repeated
// 'band is on the charger' well after the charger was removed").
//
// The strap dumps its buffered event log on connect and re-sends events it has
// already delivered, so DeviceAlerts cannot treat a chargingOn frame as proof
// that the puck went on just now. Two guards are asserted here:
//   • RECENCY — an hours-old chargingOn is a backlog replay, not news.
//   • IDENTITY — a charge session already announced never announces again, and
//     the record of that survives a process restart (the Android failure: the
//     pre-warmed engine + KeepAliveWorker + START_STICKY FGS recreate the
//     process routinely, and the edge state used to live only in RAM).
//
// Both fakes are injected, so nothing here touches the platform plugin or real
// SharedPreferences.

import 'package:openstrap_edge/ble/hrs_link.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/notify/charge_alert_policy.dart';
import 'package:openstrap_edge/notify/device_alerts.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';
import 'package:openstrap_edge/notify/notification_service.dart';

class _Shown {
  final int id;
  final String title;
  _Shown(this.id, this.title);
}

class _FakeSink implements DeviceAlertSink {
  final List<_Shown> shown = [];
  final List<NotificationEvent> events = [];
  final List<int> cancelled = [];

  /// The gate presented it. A sink that returns FALSE is the dropped case,
  /// which [_DroppingSink] covers.
  @override
  Future<bool> show(NotificationEvent e, {bool replace = false}) async {
    if (replace) cancelled.add(e.osId!);
    events.add(e);
    shown.add(_Shown(e.osId!, e.title));
    return true;
  }

  @override
  Future<void> cancel(int id) async {
    cancelled.add(id);
    onCancel?.call(id);
  }

  void Function(int id)? onCancel;

  int countOf(int id) => shown.where((s) => s.id == id).length;
}

/// Survives across DeviceAlerts instances, exactly like SharedPreferences does
/// across Android process restarts.
class _FakeStore implements DeviceAlertStore {
  final Map<String, int> values = {};

  @override
  Future<int?> readInt(String key) async => values[key];

  @override
  Future<void> writeInt(String key, int value) async => values[key] = value;
}

/// A sink whose presentation always fails — the platform plugin unavailable in
/// a headless wake. Counts attempts so a stuck latch shows up as a retry storm.
class _ThrowingSink implements DeviceAlertSink {
  int attempts = 0;

  @override
  Future<bool> show(NotificationEvent e, {bool replace = false}) async {
    attempts++;
    throw StateError('unavailable');
  }

  @override
  Future<void> cancel(int id) async {}
}

/// A sink that always reports the alert was DROPPED by the shared gate —
/// quiet hours, the device category switched off, no OS permission. Nothing
/// was presented and nothing was queued, so a once-per-drain latch spent on
/// one of these is a low-battery warning the user never gets for the rest of
/// the drain.
class _DroppingSink implements DeviceAlertSink {
  int attempts = 0;
  final List<int> cancelled = [];

  @override
  Future<bool> show(NotificationEvent e, {bool replace = false}) async {
    attempts++;
    return false;
  }

  @override
  Future<void> cancel(int id) async => cancelled.add(id);
}

/// A store whose reads always fail — e.g. SharedPreferences unavailable during a
/// headless wake. Alerts must degrade to "no persisted history", not stop.
class _ThrowingStore implements DeviceAlertStore {
  @override
  Future<int?> readInt(String key) async => throw StateError('unavailable');

  @override
  Future<void> writeInt(String key, int value) async =>
      throw StateError('unavailable');
}

/// Strap timestamp [ageSec] seconds in the past, relative to the wall clock the
/// production code reads.
int tsAged(int ageSec) =>
    (DateTime.now().millisecondsSinceEpoch ~/ 1000) - ageSec;

void main() {
  group('ChargeAlertPolicy', () {
    const now = 1800000000;

    ChargeAlertVerdict verdict({
      int? eventTs,
      bool? wasCharging,
      int? lastTs,
      int? lastWall,
    }) =>
        ChargeAlertPolicy.evaluate(
          eventTsEpoch: eventTs,
          wallNowSec: now,
          wasCharging: wasCharging,
          lastAnnouncedEventTs: lastTs,
          lastAnnouncedWallSec: lastWall,
        );

    test('a fresh plug-in announces', () {
      expect(verdict(eventTs: now - 5), ChargeAlertVerdict.announce);
    });

    test('a delayed-but-real delivery still announces', () {
      // Real first-delivery lags measured in a user export: 0 s, 105 s, 226 s
      // (the app reconnecting minutes after the puck went on). These are the
      // alerts a naive tight window would silence while fixing nothing.
      for (final lag in [0, 105, 226]) {
        expect(verdict(eventTs: now - lag), ChargeAlertVerdict.announce,
            reason: 'lag=${lag}s is a real plug-in, not a replay');
      }
    });

    test('an hours-old backlog replay is stale', () {
      expect(verdict(eventTs: now - 3600), ChargeAlertVerdict.stale);
      expect(verdict(eventTs: now - 30367), ChargeAlertVerdict.stale);
    });

    test('a replay older than a day is still stale, not "cannot tell"', () {
      // Regression: an earlier draft capped usability at 24 h (mirroring
      // GestureDispatcher), which sent a multi-day-old event down the UNTIMED
      // path — where it announced. The strap banks days of data, so an old
      // plausible timestamp is a real old event, not a broken clock.
      expect(verdict(eventTs: now - 2 * 86400), ChargeAlertVerdict.stale);
      expect(verdict(eventTs: now - 7 * 86400), ChargeAlertVerdict.stale);
    });

    test('already charging suppresses regardless of timestamp', () {
      expect(verdict(eventTs: now, wasCharging: true),
          ChargeAlertVerdict.alreadyCharging);
    });

    test('a re-send of an announced session is suppressed by identity', () {
      final ts = now - 60;
      expect(verdict(eventTs: ts, lastTs: ts, lastWall: now - 60),
          ChargeAlertVerdict.alreadyAnnounced);
      // An OLDER session replayed after a newer one was announced.
      expect(verdict(eventTs: ts - 30, lastTs: ts, lastWall: now - 60),
          ChargeAlertVerdict.alreadyAnnounced);
    });

    test('a genuinely newer session beats the identity high-water', () {
      expect(verdict(eventTs: now - 10, lastTs: now - 600, lastWall: now - 600),
          ChargeAlertVerdict.announce);
    });

    test('identity suppression expires so a backwards strap clock cannot '
        'silence alerts forever', () {
      // A strap clock that jumps backwards into a still-plausible range would
      // otherwise never beat the stored high-water again.
      final stale = now - ChargeAlertPolicy.identityExpirySec - 1;
      expect(verdict(eventTs: now - 10, lastTs: now + 999999, lastWall: stale),
          ChargeAlertVerdict.announce);
    });

    test('an unusable strap timestamp falls back to a cooldown', () {
      // Unset RTC (below the plausible-unix floor) — cannot judge staleness.
      expect(verdict(eventTs: 42), ChargeAlertVerdict.announce);
      expect(verdict(eventTs: 42, lastWall: now - 60), ChargeAlertVerdict.cooldown);
      expect(verdict(eventTs: null, lastWall: now - 60),
          ChargeAlertVerdict.cooldown);
      expect(
          verdict(
              eventTs: 42,
              lastWall: now - ChargeAlertPolicy.untimedCooldownSec - 1),
          ChargeAlertVerdict.announce);
    });

    test('timestampUsable rejects unset and far-future clocks', () {
      expect(ChargeAlertPolicy.timestampUsable(null, wallNowSec: now), isFalse);
      expect(ChargeAlertPolicy.timestampUsable(42, wallNowSec: now), isFalse);
      expect(
          ChargeAlertPolicy.timestampUsable(now + 99999, wallNowSec: now),
          isFalse);
      expect(ChargeAlertPolicy.timestampUsable(now - 60, wallNowSec: now),
          isTrue);
      // Inside the tolerance for a strap clock running slightly fast.
      expect(ChargeAlertPolicy.timestampUsable(now + 60, wallNowSec: now),
          isTrue);
      // Old but plausible is USABLE (and therefore judged stale, not guessed at).
      expect(ChargeAlertPolicy.timestampUsable(now - 200000, wallNowSec: now),
          isTrue);
    });

    test('isStale only judges timestamps it can trust', () {
      expect(ChargeAlertPolicy.isStale(now - 3600, wallNowSec: now), isTrue);
      expect(ChargeAlertPolicy.isStale(now - 60, wallNowSec: now), isFalse);
      // Unset RTC → no opinion, so callers fall back rather than act on a guess.
      expect(ChargeAlertPolicy.isStale(42, wallNowSec: now), isFalse);
      expect(ChargeAlertPolicy.isStale(null, wallNowSec: now), isFalse);
    });
  });

  group('DeviceAlerts charging', () {
    late _FakeSink sink;
    late _FakeStore store;

    setUp(() {
      sink = _FakeSink();
      store = _FakeStore();
    });

    DeviceAlerts alerts() => DeviceAlerts(sink: sink, store: store);

    test('a live plug-in notifies exactly once', () async {
      final a = alerts();
      a.onDeviceState(charging: true, chargingTs: tsAged(2));
      await a.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);

      // Later updates carry the same unchanged charging flag.
      a.onDeviceState(batteryPct: 40, charging: true, chargingTs: tsAged(2));
      a.onDeviceState(batteryPct: 41, charging: true, chargingTs: tsAged(2));
      await a.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);
    });

    test('an hours-old replayed chargingOn never notifies', () async {
      final a = alerts();
      a.onDeviceState(charging: true, chargingTs: tsAged(8 * 3600));
      await a.settled;
      expect(sink.countOf(NotificationService.idCharging), 0);
    });

    test('the reported #179 loop: replay after removal, across restarts',
        () async {
      // Morning: the puck really does go on → one legitimate alert.
      final morning = alerts();
      final chargeTs = tsAged(4);
      morning.onDeviceState(charging: true, chargingTs: chargeTs);
      await morning.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);

      // Charger removed.
      morning.onDeviceState(charging: false, chargingTs: tsAged(1));
      await morning.settled;
      expect(sink.cancelled, contains(NotificationService.idCharging));

      // The strap re-sends the SAME chargingOn (measured: up to 4x, each with a
      // different frame seq so nothing upstream de-dupes them).
      for (var i = 0; i < 4; i++) {
        morning.onDeviceState(charging: true, chargingTs: chargeTs);
        morning.onDeviceState(charging: false, chargingTs: chargeTs + 1);
        await morning.settled;
      }
      expect(sink.countOf(NotificationService.idCharging), 1);

      // Android recreates the process repeatedly; each restart used to re-arm
      // the alert and the next replay buzzed again.
      for (var i = 0; i < 5; i++) {
        final restarted = alerts();
        restarted.onDeviceState(charging: true, chargingTs: chargeTs);
        await restarted.settled;
      }
      expect(sink.countOf(NotificationService.idCharging), 1);
    });

    test('a genuinely new charge session still notifies after a restart',
        () async {
      final first = alerts();
      first.onDeviceState(charging: true, chargingTs: tsAged(600));
      await first.settled;
      first.onDeviceState(charging: false, chargingTs: tsAged(500));
      await first.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);

      // The next day (the once-a-day cap is its own test below).
      store.values.remove(DeviceAlerts.debugChargeShownDayKey);
      final later = alerts(); // new process, same persisted store
      later.onDeviceState(charging: true, chargingTs: tsAged(3));
      await later.settled;
      expect(sink.countOf(NotificationService.idCharging), 2);
    });

    test('a second charge session the same day is not shown', () async {
      final first = alerts();
      first.onDeviceState(charging: true, chargingTs: tsAged(600));
      await first.settled;
      first.onDeviceState(charging: false, chargingTs: tsAged(500));
      await first.settled;
      final later = alerts();
      later.onDeviceState(charging: true, chargingTs: tsAged(3));
      await later.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);
    });

    test('charging off clears the card even on a fresh process', () async {
      final a = alerts();
      // _wasCharging is null here — a restart while the card sits in the tray.
      a.onDeviceState(charging: false, chargingTs: tsAged(5));
      await a.settled;
      expect(sink.cancelled, contains(NotificationService.idCharging));
    });

    test('an unset strap RTC notifies once, then holds off', () async {
      final a = alerts();
      a.onDeviceState(charging: true, chargingTs: 0);
      await a.settled;
      a.onDeviceState(charging: false, chargingTs: 0);
      await a.settled;
      a.onDeviceState(charging: true, chargingTs: 0);
      await a.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);
    });

    test('a replayed chargingOff does not clear a live Charging card',
        () async {
      final a = alerts();
      a.onDeviceState(charging: true, chargingTs: tsAged(3));
      await a.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);

      // The strap replays a chargingOff from a PREVIOUS session while the band
      // is genuinely on the charger right now.
      a.onDeviceState(charging: false, chargingTs: tsAged(9 * 3600));
      await a.settled;
      expect(sink.cancelled, isNot(contains(NotificationService.idCharging)));

      // The real removal still clears it.
      a.onDeviceState(charging: false, chargingTs: tsAged(2));
      await a.settled;
      expect(sink.cancelled, contains(NotificationService.idCharging));
    });

    test('a stale on/off pair does not swallow the next genuine plug-in',
        () async {
      final a = alerts();
      // Whole backlogged charge session replayed at once — neither announces.
      a.onDeviceState(charging: true, chargingTs: tsAged(9 * 3600));
      a.onDeviceState(charging: false, chargingTs: tsAged(8 * 3600));
      await a.settled;
      expect(sink.countOf(NotificationService.idCharging), 0);

      // A stale chargingOn re-opens the cancel latch; the stale chargingOff that
      // follows must still not clear a card. Pinned because the interaction
      // between the two latches is subtle enough to break silently.
      expect(sink.cancelled, isNot(contains(NotificationService.idCharging)));

      // The band really goes on the charger now.
      a.onDeviceState(charging: true, chargingTs: tsAged(2));
      await a.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);
    });

    test('a failing sink still lets the announcement persist', () async {
      // Presentation and persistence must not take each other down: a throwing
      // plugin used to skip the writes below it, so the session re-announced
      // after a restart.
      final failing = _ThrowingSink();
      final a = DeviceAlerts(sink: failing, store: store);
      a.onDeviceState(charging: true, chargingTs: tsAged(3));
      await a.settled;
      expect(failing.attempts, 1);
      expect(store.values[DeviceAlerts.debugLastChargeWallKey], isNotNull);
      expect(store.values[DeviceAlerts.debugLastChargeTsKey], isNotNull);

      // A restart therefore knows the session was already announced.
      final restarted = DeviceAlerts(sink: sink, store: store);
      restarted.onDeviceState(charging: true, chargingTs: tsAged(3));
      await restarted.settled;
      expect(sink.countOf(NotificationService.idCharging), 0);
    });

    test('an untimed announce clears the identity high-water', () async {
      // A session announced with no usable clock has no identity of its own.
      // Keeping the previous high-water would let it judge a session it knows
      // nothing about and silently swallow a real confirmation.
      // A session announced two hours ago, whose strap timestamp landed at the
      // top of the allowed slightly-ahead-of-phone tolerance.
      store.values[DeviceAlerts.debugLastChargeTsKey] = tsAged(-240);
      store.values[DeviceAlerts.debugLastChargeWallKey] = tsAged(2 * 3600);

      // RTC lost → announced via the untimed path (past the untimed cooldown).
      final untimed = alerts();
      untimed.onDeviceState(charging: true, chargingTs: 0);
      await untimed.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);
      expect(store.values[DeviceAlerts.debugLastChargeTsKey], 0);

      // RTC restored. This session is genuinely new, but its timestamp is BELOW
      // the old high-water, so an uncleared identity check would suppress it.
      // (Next day, so the once-a-day cap is not what is tested here.)
      store.values.remove(DeviceAlerts.debugChargeShownDayKey);
      final restored = alerts();
      restored.onDeviceState(charging: true, chargingTs: tsAged(5));
      await restored.settled;
      expect(sink.countOf(NotificationService.idCharging), 2);
    });

    test('a broken store never re-announces the same session', () async {
      // Persistence is dead, so only the in-process latches stand between the
      // strap's re-sends and a repeat. They must be committed before the I/O
      // that throws (AGENTS.md 4.3).
      final a = DeviceAlerts(sink: sink, store: _ThrowingStore());
      final ts = tsAged(3);
      for (var i = 0; i < 4; i++) {
        a.onDeviceState(charging: true, chargingTs: ts);
        await a.settled;
      }
      expect(sink.countOf(NotificationService.idCharging), 1);
    });

    test('a broken store degrades to working alerts, not silence', () async {
      // The restore future is memoised, so a failure that escaped would be
      // re-thrown on every later update and kill alerts for the whole process.
      final a = DeviceAlerts(sink: sink, store: _ThrowingStore());
      a.onDeviceState(charging: true, chargingTs: tsAged(2));
      await a.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);

      a.onDeviceState(charging: false, chargingTs: tsAged(1));
      await a.settled;
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
    });

    test('a burst arriving before the restore resolves notifies once',
        () async {
      final a = alerts();
      final ts = tsAged(2);
      // No await between them: both enter while the persisted read is in flight.
      a.onDeviceState(charging: true, chargingTs: ts);
      a.onDeviceState(charging: true, chargingTs: ts);
      a.onDeviceState(charging: true, chargingTs: ts);
      await a.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);
    });
  });

  group('DeviceAlerts low battery', () {
    late _FakeSink sink;
    late _FakeStore store;

    setUp(() {
      sink = _FakeSink();
      store = _FakeStore();
    });

    DeviceAlerts alerts() => DeviceAlerts(sink: sink, store: store);

    test('fires once per drain', () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 12);
      a.onDeviceState(batteryPct: 11);
      a.onDeviceState(batteryPct: 10);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
    });

    test('a battery-only update while on the charger does not warn', () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 50, charging: true);
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 0);
      // Off the dock, the same reading warns.
      a.onDeviceState(batteryPct: 12, charging: false);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
    });

    test('a replayed stale charging-off does not lift the low-battery gate',
        () async {
      final a = alerts();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      a.onDeviceState(batteryPct: 50, charging: true, chargingTs: now);
      a.onDeviceState(
          batteryPct: 12, charging: false, chargingTs: now - 6 * 3600);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 0);
    });

    test('a forgotten band does not keep suppressing the next one', () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 50, charging: true);
      a.forgetBand();
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
    });

    test('the once-per-drain guard survives a process restart', () async {
      final first = alerts();
      first.onDeviceState(batteryPct: 12);
      await first.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);

      // Same defect class as the charging repeat: RAM-only hysteresis re-armed
      // on every process create.
      for (var i = 0; i < 3; i++) {
        final restarted = alerts();
        restarted.onDeviceState(batteryPct: 11);
        await restarted.settled;
      }
      expect(sink.countOf(NotificationService.idLowBattery), 1);
    });

    test('re-arms after recovering past the hysteresis point', () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      a.onDeviceState(batteryPct: 30);
      await a.settled;
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 2);
      // Same integer, same day, second drain: the emitter dedupes on this key,
      // so it must differ or the second alert is silently swallowed.
      final lowKeys = sink.events
          .where((e) => e.osId == NotificationService.idLowBattery)
          .map((e) => e.dedupeKey)
          .toSet();
      expect(lowKeys, hasLength(2));
    });

    test('a real plug-in re-arms and clears the low card', () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      a.onDeviceState(batteryPct: 12, charging: true, chargingTs: tsAged(2));
      await a.settled;
      expect(sink.cancelled, contains(NotificationService.idLowBattery));

      a.onDeviceState(batteryPct: 12, charging: false, chargingTs: tsAged(1));
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 2);
    });

    test('a failing sink does not leave the low latch stuck armed', () async {
      // AGENTS.md 4.3: the disarm used to happen after the show, so a throwing
      // sink meant _lowArmed stayed true and the alert was retried on every
      // single update — an alert storm behind a swallowed error.
      final failing = _ThrowingSink();
      final a = DeviceAlerts(sink: failing, store: store);
      for (var i = 0; i < 3; i++) {
        a.onDeviceState(batteryPct: 12);
        await a.settled;
      }
      expect(failing.attempts, 1);
    });

    test('a DROPPED alert does not spend the once-per-drain latch', () async {
      // The other half of the AGENTS.md 4.3 rule. A THROWING sink spends the
      // latch (above) because we cannot know what the plugin did. A sink that
      // returns FALSE told us plainly that nothing was presented and nothing
      // was queued — quiet hours, category off, no permission — so the latch
      // must stay armed and the next state update must try again. Spending it
      // here meant the user was never told the band was flat for the whole
      // drain, since re-arming needs a recovery past the level or a charger.
      final dropping = _DroppingSink();
      var now = DateTime.now();
      final a = DeviceAlerts(sink: dropping, store: store, now: () => now);
      Future<void> update() async {
        a.onDeviceState(batteryPct: 12);
        await a.settled;
      }

      // Back-to-back updates cost one attempt, not one each.
      for (var i = 0; i < 3; i++) {
        await update();
      }
      expect(dropping.attempts, 1);
      now = now.add(const Duration(seconds: 61));
      await update();
      expect(dropping.attempts, 2);
      // A settings change asks again straight away.
      a.refreshThreshold();
      await update();
      expect(dropping.attempts, 3);
      // And the crossed levels (30% and 15%) were persisted as still armed,
      // so a restart still tries.
      final mask = store.values[DeviceAlerts.debugLowArmedMaskKey]!;
      final choices = NotificationPrefs.batteryLevelChoices;
      expect(mask & (1 << choices.indexOf(30)), isNot(0));
      expect(mask & (1 << choices.indexOf(15)), isNot(0));
    });

    test('a drop then a delivery still fires exactly once', () async {
      final dropping = _DroppingSink();
      final first = DeviceAlerts(sink: dropping, store: store);
      first.onDeviceState(batteryPct: 12);
      await first.settled;

      // Quiet hours ended: the same drain now gets its one alert.
      final second = DeviceAlerts(sink: sink, store: store);
      second.onDeviceState(batteryPct: 11);
      await second.settled;
      second.onDeviceState(batteryPct: 10);
      await second.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
    });

    test('a replayed plug-in does not re-arm the low alert', () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);

      // Stale chargingOn: not news, and must not silently reset hysteresis.
      a.onDeviceState(batteryPct: 12, charging: true, chargingTs: tsAged(8 * 3600));
      await a.settled;
      a.onDeviceState(batteryPct: 12, charging: false, chargingTs: tsAged(8 * 3600));
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
    });

    test('no low alert while charging', () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 12, charging: true, chargingTs: tsAged(2));
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 0);
    });

    test('an old install\'s single threshold carries over as its one level',
        () async {
      // NotificationPrefs.batteryPctPrefKey is what the settings screen used
      // to write. An install from before alert levels keeps that deliberate
      // choice as its only level: at 30%, 20% is low, and nothing else fires.
      store.values[NotificationPrefs.batteryPctPrefKey] = 30;
      final a = alerts();
      a.onDeviceState(batteryPct: 20);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);

      // Hysteresis rides the threshold too: re-arm at threshold+10 (=40
      // here), so a climb to 40 re-arms and another dip under 30 fires again.
      a.onDeviceState(batteryPct: 41);
      await a.settled;
      a.onDeviceState(batteryPct: 29);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 2);
    });

    test('a stored threshold above the hysteresis ceiling still clamps sane',
        () async {
      // Hand-edited or stale values cannot push the alert out of the range
      // NotificationPrefs enforces on the write side either.
      store.values[NotificationPrefs.batteryPctPrefKey] = 99;
      final a = alerts();
      a.onDeviceState(batteryPct: 45, charging: false, chargingTs: tsAged(2));
      await a.settled;
      // Clamped to batteryPctMax=40 → 45% is above it and must NOT fire.
      expect(sink.countOf(NotificationService.idLowBattery), 0);
    });

    test('the default levels warn at 30%, 15% and 5%, once each', () async {
      final a = alerts();
      for (final pct in [35.0, 29, 25, 20, 14, 10, 6, 4, 3]) {
        a.onDeviceState(batteryPct: pct.toDouble());
        await a.settled;
      }
      final bodies = [
        for (final e in sink.events)
          if (e.osId == NotificationService.idLowBattery) e.body,
      ];
      expect(bodies, [
        'Your band is at 29%. Charge it soon.',
        'Your band is at 14%. Charge it soon.',
        'Your band is at 4%. Charge it soon.',
      ]);
    });

    test('one reading under several levels raises one alert', () async {
      // The app was closed while the band drained: the first reading it sees
      // is already under 30% and 15%. One note, for the reading it saw.
      final a = alerts();
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
      // Both levels are spent; the next one down still fires.
      a.onDeviceState(batteryPct: 11);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
      a.onDeviceState(batteryPct: 4);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 2);
    });

    test('stored levels beat an old single threshold', () async {
      store.values[NotificationPrefs.batteryPctPrefKey] = 30;
      store.values[NotificationPrefs.batteryLevelsPrefKey] =
          NotificationPrefs.batteryLevelsToMask([20, 10]);
      final a = alerts();
      a.onDeviceState(batteryPct: 25);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 0);
      a.onDeviceState(batteryPct: 19);
      await a.settled;
      a.onDeviceState(batteryPct: 9);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 2);
    });

    test('every level turned off means no low-battery alert', () async {
      store.values[NotificationPrefs.batteryLevelsPrefKey] = 0;
      final a = alerts();
      a.onDeviceState(batteryPct: 3);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 0);
    });

    test('a level change applies without a restart', () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 35);
      await a.settled;
      store.values[NotificationPrefs.batteryLevelsPrefKey] =
          NotificationPrefs.batteryLevelsToMask([40]);
      a.refreshThreshold();
      a.onDeviceState(batteryPct: 34);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
    });

    test('an upgrade mid-drain does not re-announce, and still warns lower',
        () async {
      // Before levels: the one 15% latch had fired (stored 0). The levels at
      // or above 15% count as spent, so 12% is quiet; 5% is still armed.
      store.values[DeviceAlerts.debugLegacyLowArmedKey] = 0;
      final a = alerts();
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 0);
      a.onDeviceState(batteryPct: 4);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
    });
  });

  group('DeviceAlerts low battery on the charger (#1441)', () {
    late _FakeSink sink;
    late _FakeStore store;
    late DateTime now;

    setUp(() {
      sink = _FakeSink();
      store = _FakeStore();
      now = DateTime(2026, 12, 30, 14);
    });

    DeviceAlerts alerts() =>
        DeviceAlerts(sink: sink, store: store, now: () => now);
    int ago(Duration d) =>
        now.subtract(d).millisecondsSinceEpoch ~/ 1000;
    int lowShown() => sink.countOf(NotificationService.idLowBattery);

    test('a plug-in too old to announce still clears the low card', () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      sink.cancelled.clear();
      a.onDeviceState(
          batteryPct: 14,
          charging: true,
          chargingTs: ago(const Duration(minutes: 20)));
      await a.settled;
      expect(sink.countOf(NotificationService.idCharging), 0);
      expect(
          sink.cancelled.where((id) => id == NotificationService.idLowBattery),
          hasLength(1));
    });

    test('a late plug-in warns again if the band comes off still low',
        () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 4);
      await a.settled;
      expect(lowShown(), 1);
      now = now.add(const Duration(minutes: 40));
      final on = ago(const Duration(minutes: 20));
      a.onDeviceState(batteryPct: 6, charging: true, chargingTs: on);
      now = now.add(const Duration(minutes: 2));
      final off = ago(Duration.zero);
      a.onDeviceState(batteryPct: 8, charging: false, chargingTs: off);
      await a.settled;
      expect(lowShown(), 2);

      // The strap re-sends that ended session: no new alert, and the card
      // that is telling the truth stays.
      sink.cancelled.clear();
      for (final d in [a, alerts()]) {
        d.onDeviceState(batteryPct: 8, charging: true, chargingTs: on);
        d.onDeviceState(batteryPct: 8, charging: false, chargingTs: off);
        await d.settled;
      }
      expect(lowShown(), 2);
      expect(sink.cancelled, isNot(contains(NotificationService.idLowBattery)));
    });

    test('marks left ahead of a corrected clock do not refuse a plug-in',
        () async {
      final a = alerts();
      final on = ago(const Duration(minutes: 5));
      a.onDeviceState(batteryPct: 40, charging: true, chargingTs: on);
      a.onDeviceState(
          batteryPct: 40, charging: false, chargingTs: ago(Duration.zero));
      await a.settled;

      now = now.subtract(const Duration(hours: 1));
      a.onDeviceState(
          batteryPct: 10, charging: true, chargingTs: ago(Duration.zero));
      await a.settled;
      // Restarted on the charger, before and after the clock passes the marks.
      for (var i = 0; i < 2; i++) {
        final b = alerts();
        b.onDeviceState(batteryPct: 10);
        await b.settled;
        now = now.add(const Duration(hours: 2));
      }
      expect(lowShown(), 0);
    });

    test('a plug-in inside the untimed cooldown still clears the low card',
        () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 50, charging: true);
      a.onDeviceState(batteryPct: 50, charging: false);
      await a.settled;
      now = now.add(const Duration(minutes: 30));
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      sink.cancelled.clear();
      a.onDeviceState(batteryPct: 12, charging: true);
      // Later updates on the charger have nothing left to clear.
      a.onDeviceState(batteryPct: 13, charging: true);
      await a.settled;
      expect(
          sink.cancelled.where((id) => id == NotificationService.idLowBattery),
          hasLength(1));
    });

    test('a restart on the charger does not warn, and unplugging does',
        () async {
      final first = alerts();
      first.onDeviceState(
          batteryPct: 12,
          charging: true,
          chargingTs: ago(const Duration(seconds: 5)));
      await first.settled;

      now = now.add(const Duration(minutes: 3));
      final restarted = alerts();
      // WHOOP 4.0's battery poll carries no charging flag.
      restarted.onDeviceState(batteryPct: 13);
      await restarted.settled;
      expect(lowShown(), 0);

      restarted.onDeviceState(
          batteryPct: 13, charging: false, chargingTs: ago(Duration.zero));
      await restarted.settled;
      expect(lowShown(), 1);
    });

    test('a plug-in clears the bedtime battery card too', () async {
      final a = alerts();
      a.onDeviceState(
          batteryPct: 40, charging: true, chargingTs: ago(Duration.zero));
      await a.settled;
      expect(sink.cancelled,
          contains(NotificationService.idOvernightBattery));
    });

    test('an old unplug clears the Charging card of its own session',
        () async {
      final first = alerts();
      first.onDeviceState(
          batteryPct: 50, charging: true, chargingTs: ago(Duration.zero));
      await first.settled;
      expect(sink.countOf(NotificationService.idCharging), 1);

      now = now.add(const Duration(hours: 3));
      final restarted = alerts();
      restarted.onDeviceState(
          batteryPct: 95,
          charging: false,
          chargingTs: ago(const Duration(hours: 1)));
      await restarted.settled;
      expect(sink.cancelled, contains(NotificationService.idCharging));
    });

    test('a plug-in after a missed unplug still clears the low card',
        () async {
      final a = alerts();
      a.onDeviceState(
          batteryPct: 50, charging: true, chargingTs: ago(Duration.zero));
      await a.settled;
      now = now.add(const Duration(hours: 13)); // its unplug never arrived
      final restarted = alerts();
      restarted.onDeviceState(batteryPct: 12);
      await restarted.settled;
      expect(lowShown(), 1);
      sink.cancelled.clear();
      final plug = ago(const Duration(minutes: 20));
      restarted.onDeviceState(batteryPct: 14, charging: true, chargingTs: plug);
      await restarted.settled;
      expect(sink.cancelled, contains(NotificationService.idLowBattery));

      // And the next restart knows about this plug-in, not the old one.
      final again = alerts();
      again.onDeviceState(batteryPct: 4);
      await again.settled;
      expect(lowShown(), 1);
    });

    test('unplugged before a restart stays unplugged', () async {
      final first = alerts();
      first.onDeviceState(batteryPct: 50, charging: true);
      first.onDeviceState(batteryPct: 50, charging: false);
      await first.settled;
      final restarted = alerts();
      restarted.onDeviceState(batteryPct: 12);
      await restarted.settled;
      expect(lowShown(), 1);
    });

    test('an old unplug that followed the plug-in lifts the gate', () async {
      final a = alerts();
      a.onDeviceState(
          batteryPct: 50, charging: true, chargingTs: ago(Duration.zero));
      await a.settled;
      now = now.add(const Duration(hours: 5));
      a.onDeviceState(
          batteryPct: 12,
          charging: false,
          chargingTs: ago(const Duration(hours: 3)));
      await a.settled;
      expect(lowShown(), 1);
    });

    test('an unplug that never arrives does not silence alerts forever',
        () async {
      final first = alerts();
      first.onDeviceState(batteryPct: 50, charging: true);
      await first.settled;
      now = now.add(const Duration(hours: 13));
      final restarted = alerts();
      restarted.onDeviceState(batteryPct: 12);
      await restarted.settled;
      expect(lowShown(), 1);
    });

    test('a late unplug clears the card of a plug-in that had no timestamp',
        () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 50, charging: true);
      await a.settled;
      now = now.add(const Duration(hours: 3));
      a.onDeviceState(
          batteryPct: 95,
          charging: false,
          chargingTs: ago(const Duration(hours: 1)));
      await a.settled;
      expect(sink.cancelled, contains(NotificationService.idCharging));
    });

    test('an unplug from before the newest plug-in keeps the Charging card',
        () async {
      final a = alerts();
      a.onDeviceState(
          batteryPct: 50, charging: true, chargingTs: ago(Duration.zero));
      await a.settled;
      now = now.add(const Duration(hours: 2));
      // Too old to announce, but the band is on the charger again since then.
      a.onDeviceState(
          batteryPct: 80,
          charging: true,
          chargingTs: ago(const Duration(minutes: 20)));
      await a.settled;
      final restarted = alerts();
      restarted.onDeviceState(
          batteryPct: 80,
          charging: false,
          chargingTs: ago(const Duration(minutes: 40)));
      await restarted.settled;
      expect(sink.cancelled, isNot(contains(NotificationService.idCharging)));
    });

    test('an untimed unplug clears the card of a timed plug-in', () async {
      final a = alerts();
      a.onDeviceState(
          batteryPct: 50, charging: true, chargingTs: ago(Duration.zero));
      a.onDeviceState(batteryPct: 51, charging: false);
      await a.settled;
      expect(sink.cancelled, contains(NotificationService.idCharging));
    });

    test('a charging flag nobody renewed stops muting after 12 hours',
        () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 50, charging: true);
      await a.settled;
      // Battery polls repeat the last flag; its unplug never arrived.
      now = now.add(const Duration(hours: 13));
      a.onDeviceState(batteryPct: 12, charging: true);
      await a.settled;
      expect(lowShown(), 1);
    });

    test('repeated untimed off flags do not refuse the next plug-in',
        () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 12, charging: false);
      await a.settled;
      final plug = now.add(const Duration(minutes: 1));
      now = now.add(const Duration(minutes: 5));
      a.onDeviceState(batteryPct: 12, charging: false);
      await a.settled;
      sink.cancelled.clear();
      a.onDeviceState(
          batteryPct: 12,
          charging: true,
          chargingTs: plug.millisecondsSinceEpoch ~/ 1000);
      await a.settled;
      expect(sink.cancelled, contains(NotificationService.idLowBattery));
    });

    test('a restart on the charger is still known to be on the charger',
        () async {
      final first = alerts();
      first.onDeviceState(
          batteryPct: 50, charging: true, chargingTs: ago(Duration.zero));
      await first.settled;
      expect(await alerts().isOnCharger(), isTrue);

      first.onDeviceState(batteryPct: 51, charging: false);
      expect(await first.isOnCharger(), isFalse);
      expect(await alerts().isOnCharger(), isFalse);
    });

    test('the battery cards go before the plug-in is recorded', () async {
      // Killed in between, the replayed plug-in must still clear them.
      final a = alerts();
      int? markAtCancel;
      sink.onCancel = (id) {
        if (id == NotificationService.idLowBattery) {
          markAtCancel = store.values['device_alerts.on_charger_at'] ?? 0;
        }
      };
      a.onDeviceState(
          batteryPct: 12, charging: true, chargingTs: ago(Duration.zero));
      await a.settled;
      expect(markAtCancel, 0);
      expect(store.values['device_alerts.on_charger_at'], isNonZero);
    });

    test('a forgotten band leaves no charging state on disk', () async {
      final first = alerts();
      first.onDeviceState(batteryPct: 50, charging: true);
      first.forgetBand();
      await first.settled;
      final restarted = alerts();
      restarted.onDeviceState(batteryPct: 12);
      await restarted.settled;
      expect(lowShown(), 1);
    });
  });

  group('DeviceAlerts low battery levels, review fixes', () {
    late _FakeSink sink;
    late _FakeStore store;

    setUp(() {
      sink = _FakeSink();
      store = _FakeStore();
    });

    DeviceAlerts alerts() => DeviceAlerts(sink: sink, store: store);

    test('each level clears the previous card first, so it is heard', () async {
      // Band alerts use onlyAlertOnce: on Android a card that only replaces
      // one still in the tray makes no sound. Every low alert cancels first.
      final a = alerts();
      a.onDeviceState(batteryPct: 29);
      await a.settled;
      a.onDeviceState(batteryPct: 14);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 2);
      expect(
          sink.cancelled
              .where((id) => id == NotificationService.idLowBattery)
              .length,
          2);
    });

    test('a dropped alert leaves the earlier card in the tray', () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 29);
      await a.settled;
      final quiet = _DroppingSink();
      final b = DeviceAlerts(sink: quiet, store: store);
      b.onDeviceState(batteryPct: 14);
      await b.settled;
      expect(quiet.attempts, 1);
      expect(quiet.cancelled, isEmpty);
    });

    test('a forgotten band does not leave its spent levels to the next one',
        () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 1);
      a.forgetBand();
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 2);
    });

    test('a plug-in re-arm is on disk even if the rest of the update is lost',
        () async {
      final a = alerts();
      a.onDeviceState(batteryPct: 12);
      await a.settled;
      a.onDeviceState(batteryPct: 12, charging: true, chargingTs: tsAged(2));
      await a.settled;
      final choices = NotificationPrefs.batteryLevelChoices;
      final mask = store.values[DeviceAlerts.debugLowArmedMaskKey]!;
      for (final level in NotificationPrefs.batteryLevelsDefault) {
        expect(mask & (1 << choices.indexOf(level)), isNot(0),
            reason: '$level% re-armed');
      }
    });

    test('an upgrade with an out-of-range old threshold clamps it', () async {
      // The old app clamped a stored 99 to 40%: that drain already fired at
      // 40%, so a 40% level counts as spent and does not re-announce.
      store.values[DeviceAlerts.debugLegacyLowArmedKey] = 0;
      store.values[NotificationPrefs.batteryPctPrefKey] = 99;
      store.values[NotificationPrefs.batteryLevelsPrefKey] =
          NotificationPrefs.batteryLevelsToMask([40]);
      final a = alerts();
      a.onDeviceState(batteryPct: 35);
      await a.settled;
      expect(sink.countOf(NotificationService.idLowBattery), 0);
    });
  });

  group('NotificationPrefs battery levels', () {
    test('a mask round-trips, highest first, dropping unknown values', () {
      final mask = NotificationPrefs.batteryLevelsToMask([5, 30, 15, 99]);
      expect(NotificationPrefs.batteryLevelsFromMask(mask), [30, 15, 5]);
      expect(NotificationPrefs.batteryLevelsFromMask(0), isEmpty);
    });

    test('a fresh install gets 30%, 15% and 5%', () {
      expect(NotificationPrefs.resolveBatteryLevels(), [30, 15, 5]);
      // An old install still on the old default is treated as untouched.
      expect(NotificationPrefs.resolveBatteryLevels(legacyPct: 15),
          [30, 15, 5]);
    });

    test('an old install\'s own pick is kept as its only level', () {
      for (final old in [10, 20, 25, 30, 40]) {
        expect(NotificationPrefs.resolveBatteryLevels(legacyPct: old), [old]);
      }
      // Out of range clamps, then snaps to the nearest choice at or below.
      expect(NotificationPrefs.resolveBatteryLevels(legacyPct: 99), [40]);
      expect(NotificationPrefs.resolveBatteryLevels(legacyPct: 12), [10]);
    });

    test('a stored mask wins, even an empty one', () {
      expect(
          NotificationPrefs.resolveBatteryLevels(mask: 0, legacyPct: 30),
          isEmpty);
    });

    test('every choice is inside the allowed bounds', () {
      for (final c in NotificationPrefs.batteryLevelChoices) {
        expect(c, inInclusiveRange(NotificationPrefs.batteryPctMin,
            NotificationPrefs.batteryPctMax));
      }
      for (final d in NotificationPrefs.batteryLevelsDefault) {
        expect(NotificationPrefs.batteryLevelChoices, contains(d));
      }
    });
  });

  // T-02: these used to go straight to the plugin via
  // NotificationService.showDevice, which consulted neither quiet hours nor the
  // user's category switch and passed no payload, so a 23:30 plug-in buzzed the
  // phone and the tap did nothing. They are NotificationEvents now, which is
  // what gets them through NotificationPrefs.shouldFireOs on the way out.
  group('band alerts speak the shared emitter\'s currency', () {
    late _FakeSink sink;
    late _FakeStore store;

    setUp(() {
      sink = _FakeSink();
      store = _FakeStore();
    });

    test('every alert carries a category, a route and its fixed os id',
        () async {
      final a = DeviceAlerts(sink: sink, store: store);
      a.onDeviceState(batteryPct: 90, charging: true, chargingTs: tsAged(2));
      await a.settled;
      a.onDeviceState(batteryPct: 12, charging: false, chargingTs: tsAged(2));
      await a.settled;

      expect(sink.events, hasLength(2));
      for (final e in sink.events) {
        expect(e.category, NotifCategory.device);
        // Quiet hours apply: a flat band can wait until morning.
        expect(e.priority, NotifPriority.normal);
        // Without a payload the tap is dropped by the OS tap handler.
        expect(e.route, '/profile');
        expect(e.date, isNotEmpty);
      }
      expect(sink.events.first.osId, NotificationService.idCharging);
      expect(sink.events.last.osId, NotificationService.idLowBattery);
    });

    test('the dedupe key is the real event identity, not just the day',
        () async {
      final a = DeviceAlerts(sink: sink, store: store);
      a.onDeviceState(batteryPct: 90, charging: true, chargingTs: tsAged(2));
      await a.settled;
      // Charger off, then a genuinely NEW plug-in the same day. A key that was
      // only date+kind would have swallowed the second one at the emitter.
      a.onDeviceState(batteryPct: 92, charging: false, chargingTs: tsAged(1));
      await a.settled;
      a.onDeviceState(batteryPct: 92, charging: true, chargingTs: tsAged(0));
      await a.settled;

      final keys = sink.events.map((e) => e.dedupeKey).toSet();
      expect(keys, hasLength(sink.events.length));
    });
  });

  group('a paired wearable', () {
    late _FakeSink sink;
    late _FakeStore store;

    setUp(() {
      sink = _FakeSink();
      store = _FakeStore();
    });

    // One instance per sync, as production makes them: only the store remembers.
    Future<void> synced(int pct, {String id = 'oura-1', int card = 1}) async {
      final a = DeviceAlerts.wearable(id, 'Oura Ring 4',
          card: card, sink: sink, store: store)
        ..onDeviceState(batteryPct: pct.toDouble());
      await a.settled;
    }

    test('is named, once per level, and again after a charge', () async {
      await synced(60);
      expect(sink.events, isEmpty);
      await synced(14);
      expect(sink.events.single.body, 'Oura Ring 4 is at 14%. Charge it soon.');
      expect(sink.events.single.osId, NotificationService.idWearableLowBatteryBase + 1);
      await synced(13);
      expect(sink.events, hasLength(1));
      await synced(90);
      await synced(12);
      expect(sink.events, hasLength(2));
    });

    test('and the band do not spend each other\'s levels', () async {
      await synced(4);
      final band = DeviceAlerts(sink: sink, store: store)
        ..onDeviceState(batteryPct: 4, charging: false);
      await band.settled;
      await synced(4, id: 'garmin-1', card: 2);
      expect(sink.events, hasLength(3));
      expect(sink.events.map((e) => e.osId).toSet(), hasLength(3),
          reason: 'a card each: no warning takes another away');
      expect(sink.countOf(NotificationService.idLowBattery), 1);
    });

    test('is still warned while the band sits on its charger', () async {
      final band = DeviceAlerts(sink: sink, store: store)
        ..onDeviceState(batteryPct: 50, charging: true);
      await band.settled;
      expect(store.values['device_alerts.on_charger_at'], isNonZero);
      await synced(10);
      expect(sink.countOf(NotificationService.idWearableLowBatteryBase + 1), 1,
          reason: 'the charger mark is the band\'s, not the ring\'s');
    });

    test('is asked again at the next sync when quiet hours refused it',
        () async {
      final quiet = _DroppingSink();
      final a = DeviceAlerts.wearable('oura-1', 'Oura Ring 4',
          sink: quiet, store: store)
        ..onDeviceState(batteryPct: 10);
      await a.settled;
      await synced(10);
      expect(sink.events, hasLength(1));
    });

    test('has a card of its own, and says nothing while it is forgotten',
        () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await LocalDb.close();
      LocalDb.dbName = 'device_alerts_wearable_test.db';
      await databaseFactory.deleteDatabase(
          p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
      addTearDown(LocalDb.close);
      for (final id in ['ring', 'watch']) {
        await LocalDb.upsertDevice(id: id, adapterId: 'colmi', label: id);
      }
      Future<void> ends(String id) =>
          DeviceAlerts.wearableSynced(id, 4, sink: sink, store: store);

      final forgetting = HrsLink.forgetDevice('ring');
      await ends('ring');
      expect(sink.events, isEmpty);
      await forgetting;
      expect(HrsLink.isForgetting('ring'), isFalse);
      await ends('ring');
      expect(sink.events, isEmpty, reason: 'gone');

      await LocalDb.upsertDevice(id: 'ring-2', adapterId: 'colmi', label: 'R');
      await ends('ring-2');
      await ends('watch');
      expect(sink.events.map((e) => e.osId).toSet(), hasLength(2));
    });
  });
}
