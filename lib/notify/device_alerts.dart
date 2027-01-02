// device_alerts.dart — turns the band's battery/charging state into OS alerts.
//
// Fed the latest DeviceState on every BLE update (AppState._onEngineState), but
// it is EDGE-TRIGGERED and de-duped, so it fires at most once per real event —
// never on every tick:
//   • Low battery (not charging): once per drain PER LEVEL the user turned on
//     (default 30%, 15% and 5%). A level re-arms only after the battery
//     recovers past it by 10 points (hysteresis) or the band goes back on the
//     charger. One state update that crosses several levels at once (the app
//     was closed while the band drained) raises ONE alert, for the reading
//     it actually saw.
//   • Charging started: once per plug-in, gated by [ChargeAlertPolicy].
//
// THE EDGE STATE IS PERSISTED (issue #179). It used to live only in RAM, which
// is wrong on Android specifically: EdgeApplication pre-warms a Dart engine on
// every process create, and KeepAliveWorker + the START_STICKY foreground
// service mean the process is recreated routinely. Each restart reset
// `_wasCharging` to null and re-armed the low-battery hysteresis, so the next
// replayed chargingOn from the strap's flash backlog buzzed all over again —
// the "repeated 'band is on the charger'" report. Anything that must fire "once
// per real event" cannot key off in-memory state alone here.
//
// Presentation goes through NotificationCenter — the single emitter — NOT
// straight to the plugin. It used to call NotificationService.showDevice, which
// wrote to the plugin directly and so consulted neither the user's quiet hours
// nor their category switch: putting the strap on the charger at 23:30 buzzed
// the phone at Importance.high. It also passed no payload, so the tap did
// nothing. Both are properties of the shared gate, which is why the fix is to
// use it rather than to re-implement it here.
//
// These alerts keep FIXED OS ids (see NotificationEvent.osId) because this file
// also has to CANCEL them: "Charging" when the puck comes off, and the low and
// bedtime battery cards when it goes on.

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import '../ble/adapters/_registry.dart' show kBandRegistry;
import '../ble/hrs_link.dart' show HrsLink;
import '../data/day_label.dart';
import '../data/db.dart';
import '../sync/sync_policy.dart' show BatteryPolicy;
import 'charge_alert_policy.dart';
import 'notification_center.dart';
import 'notification_event.dart';
import 'notification_prefs.dart';
import 'notification_service.dart';
import 'tap_router.dart';

/// Narrow presentation seam. [NotificationCenter] is a singleton and
/// [NotificationService] has a private constructor, so the alert logic would
/// otherwise only be exercisable against the real platform plugin.
abstract class DeviceAlertSink {
  /// True only if the alert was actually presented. False means the shared
  /// gate dropped it (quiet hours, category off, no permission) — it is NOT
  /// queued for later, so a caller holding a once-per-drain latch must not
  /// spend that latch on a false.
  ///
  /// [replace] clears the card already up under the same id once the gate has
  /// accepted this one, so the new card is heard and a dropped one costs
  /// nothing.
  Future<bool> show(NotificationEvent e, {bool replace = false});
  Future<void> cancel(int id);
}

class _NotificationCenterSink implements DeviceAlertSink {
  const _NotificationCenterSink();

  @override
  Future<bool> show(NotificationEvent e, {bool replace = false}) {
    // Band alerts fire from the BLE state pipeline, which runs headless on both
    // platforms — never prompt for permission from there.
    return NotificationCenter.instance.emit(
      e,
      allowPermissionPrompt: false,
      // Runs after the quiet-hours/category gate and before the present.
      stillWanted: replace
          ? () async {
              await cancel(e.osId!);
              return true;
            }
          : null,
    );
  }

  @override
  Future<void> cancel(int id) => NotificationService.instance.cancel(id);
}

/// Narrow persistence seam for the alert edge state (see the header note on why
/// it must outlive the process).
abstract class DeviceAlertStore {
  Future<int?> readInt(String key);
  Future<void> writeInt(String key, int value);
}

class _PrefsDeviceAlertStore implements DeviceAlertStore {
  const _PrefsDeviceAlertStore();

  @override
  Future<int?> readInt(String key) async {
    try {
      return (await SharedPreferences.getInstance()).getInt(key);
    } catch (_) {
      return null; // a notification must never take down the state update
    }
  }

  @override
  Future<void> writeInt(String key, int value) async {
    try {
      await (await SharedPreferences.getInstance()).setInt(key, value);
    } catch (_) {}
  }
}

class DeviceAlerts {
  /// How far above a level the battery must climb before that level's alert
  /// re-arms (hysteresis so we don't re-fire around the level).
  static const int _rearmGapPct = 10;

  /// Every level armed: what a store with nothing in it degrades to.
  static final int _allArmed =
      (1 << NotificationPrefs.batteryLevelChoices.length) - 1;

  static const String _kLastChargeTs = 'device_alerts.last_charge_event_ts';
  static const String _kLastChargeWall = 'device_alerts.last_charge_wall_sec';

  /// Local day (yyyymmdd) a Charging card was last SHOWN. Charging was the
  /// loudest alert by volume, so it is shown at most once per local day; a
  /// later session that day is still tracked (identity, cooldown), just not
  /// shown.
  static const String _kChargeShownDay = 'device_alerts.charge_shown_day';

  /// Note the asymmetry if the store is ever unavailable: the charging alert
  /// still has the recency window as a second line of defence, but a battery
  /// percentage carries no timestamp, so low-battery has only this key. With a
  /// dead store it degrades to the pre-#179 behaviour (re-armed per process),
  /// which is the right way to fail — there is no way to remember a latch
  /// without somewhere to remember it.
  static const String _kLowArmed = 'device_alerts.low_armed';

  /// Which levels may still alert this drain: a bitmask over
  /// [NotificationPrefs.batteryLevelChoices], bit set = armed. Replaces the
  /// single [_kLowArmed] latch, which is read once to carry an in-flight
  /// drain over (see [_restore]) and no longer written.
  static const String _kLowArmedMask = 'device_alerts.low_armed_mask';

  /// Newest reading that had the band on the charger, and the newest that had
  /// it off (epoch sec). Persisted because WHOOP 4.0's battery poll carries no
  /// charging flag: after a restart on the charger nothing else says why a low
  /// reading is fine. The band's only: a ring or watch reports no charging
  /// state, and the band on its charger says nothing about theirs.
  static const String _kOnChargerAt = 'device_alerts.on_charger_at';
  static const String _kOffChargerAt = 'device_alerts.off_charger_at';

  /// The paired wearable these alerts are about, and the name its alert
  /// carries. Both null for the band.
  final String? _wearableId, _wearableName;

  /// Which of the wearables' cards is this one's.
  final int _wearableCard;

  /// [_kLowArmedMask], one per wearable: a ring's drain must not spend the
  /// band's levels, nor the reverse.
  String get _maskKey =>
      _wearableId == null ? _kLowArmedMask : '$_kLowArmedMask.$_wearableId';

  /// The card a low alert is posted under: one per wearable, so that a watch
  /// running low does not take away the ring's warning.
  int get _lowId => _wearableId == null
      ? NotificationService.idLowBattery
      : NotificationService.idWearableLowBatteryBase +
          _wearableCard % NotificationService.maxWearableCards;

  @visibleForTesting
  static const String debugLowArmedMaskKey = _kLowArmedMask;
  @visibleForTesting
  static const String debugLegacyLowArmedKey = _kLowArmed;

  @visibleForTesting
  static const String debugLastChargeTsKey = _kLastChargeTs;
  @visibleForTesting
  static const String debugLastChargeWallKey = _kLastChargeWall;
  @visibleForTesting
  static const String debugChargeShownDayKey = _kChargeShownDay;
  int? _chargeShownDay;

  static int _localDay(int sec) {
    final d = DateTime.fromMillisecondsSinceEpoch(sec * 1000);
    return d.year * 10000 + d.month * 100 + d.day;
  }

  int _armedMask = _allArmed; // which levels may still raise an alert
  int? _lowDroppedSec; // when the gate last refused the low alert
  static const int _lowRetrySec = 60; // then leave it alone this long
  bool? _wasCharging; // previous charging state (null = not seen yet)
  int _onChargerAt = 0; // see [_kOnChargerAt]; 0 = never seen
  int _offChargerAt = 0;

  /// On the charger as far as we know. Expires, so that an unplug that never
  /// arrives cannot silence the low alert for good.
  bool _onCharger(int nowSec) =>
      _onChargerAt > _offChargerAt &&
      nowSec - _onChargerAt <= ChargeAlertPolicy.identityExpirySec;
  bool _cancelledForOff = false; // already cleared the card for this off-state
  int? _lastAnnouncedEventTs; // strap ts of the last announced charge session
  int? _lastAnnouncedWallSec; // wall time of that announcement

  /// The live low-battery levels, highest first. Set in [_restore] from the
  /// user's pref (NotificationPrefs.batteryLevelsPrefKey); until that read
  /// lands, the shipped default.
  List<int> _levels = NotificationPrefs.batteryLevelsDefault;

  /// The levels a store holds, through the same resolution NotificationPrefs
  /// uses, so an old install's single threshold maps the same way on both
  /// sides.
  Future<List<int>> _readLevels() async {
    final mask = await _store.readInt(NotificationPrefs.batteryLevelsPrefKey);
    final legacy = mask == null
        ? await _store.readInt(NotificationPrefs.batteryPctPrefKey)
        : null;
    return NotificationPrefs.resolveBatteryLevels(
        mask: mask, legacyPct: legacy);
  }

  final DeviceAlertSink _notes;
  final DeviceAlertStore _store;

  /// Guards the restore so a burst of BLE updates arriving before the first
  /// read completes can't each decide independently to announce. Every entry
  /// into [onDeviceState]'s async body awaits it.
  Future<void>? _restored;

  /// Serializes the async bodies. Without it, two updates in the same event-loop
  /// turn both pass the checks before either has written back its state — which
  /// is exactly the double-notification this file exists to prevent, just at a
  /// smaller time scale.
  Future<void> _queue = Future<void>.value();

  final DateTime Function() _now;

  DeviceAlerts(
      {DeviceAlertSink? sink,
      DeviceAlertStore? store,
      @visibleForTesting DateTime Function()? now})
      : this._(sink, store, now, null, null, 0);

  /// A paired wearable's low-battery alert, at the levels the user chose for
  /// the band and with its own memory of which ones it already gave.
  @visibleForTesting
  DeviceAlerts.wearable(String id, String name,
      {int card = 0,
      DeviceAlertSink? sink, DeviceAlertStore? store, DateTime Function()? now})
      : this._(sink, store, now, id, name, card);

  DeviceAlerts._(DeviceAlertSink? sink, DeviceAlertStore? store,
      DateTime Function()? now, this._wearableId, this._wearableName,
      this._wearableCard)
      : _notes = sink ?? const _NotificationCenterSink(),
        _store = store ?? const _PrefsDeviceAlertStore(),
        _now = now ?? DateTime.now;

  /// Wearable [id] ended a sync with its battery at [pct]. The LAST reading of
  /// the sync, never each one: a wearable's history replays the readings of
  /// the hours before, and a low one since charged is not news.
  static Future<void> wearableSynced(String id, int pct,
      {@visibleForTesting DeviceAlertSink? sink,
      @visibleForTesting DeviceAlertStore? store}) async {
    final row = await LocalDb.deviceRow(id);
    // Forgotten while it synced, or being forgotten, which ended the sync.
    if (row == null || HrsLink.isForgetting(id)) return;
    final label = (row['label'] as String?)?.trim() ?? '';
    final name = label.isNotEmpty
        ? label
        : kBandRegistry
            .where((e) => e.id == row['adapter_id'])
            .firstOrNull
            ?.label;
    if (name == null) return;
    final alerts = DeviceAlerts.wearable(id, name,
        card: await LocalDb.deviceRowNumber(id) ?? 0, sink: sink, store: store)
      ..onDeviceState(batteryPct: pct.toDouble());
    await alerts._queue;
  }

  /// Completes when all queued alert work has settled. Tests only.
  @visibleForTesting
  Future<void> get settled => _queue;

  /// Never completes with an error. [_restored] is memoised, so a failed restore
  /// would otherwise be re-awaited — and re-thrown — by every later update,
  /// silently killing ALL alerts for the life of the process. Falling back to
  /// defaults costs at most one duplicate announcement.
  Future<void> _restore() async {
    try {
      final eventTs = await _store.readInt(_kLastChargeTs);
      final wallSec = await _store.readInt(_kLastChargeWall);
      final armedMask = await _store.readInt(_maskKey);
      final legacyArmed =
          armedMask == null && _wearableId == null
              ? await _store.readInt(_kLowArmed)
              : null;
      _chargeShownDay = await _store.readInt(_kChargeShownDay);
      if (_wearableId == null) {
        _onChargerAt = await _store.readInt(_kOnChargerAt) ?? 0;
        _offChargerAt = await _store.readInt(_kOffChargerAt) ?? 0;
      }
      // Assigned together so the identity pair is never half-applied by a read
      // that throws part-way. (With the read order above the dangerous
      // half — wall set, event ts null, which would disable the identity check
      // — is already unreachable; keeping the invariant local means it stays
      // unreachable if someone reorders the reads.)
      // 0 is the "cleared" sentinel written by an untimed announcement.
      _lastAnnouncedEventTs = (eventTs != null && eventTs > 0) ? eventTs : null;
      _lastAnnouncedWallSec = wallSec;
      // The user's levels. Same key NotificationPrefs writes.
      _levels = await _readLevels();
      if (armedMask != null) {
        _armedMask = armedMask & _allArmed;
      } else if (legacyArmed == 0) {
        // An install from before levels, mid-drain: its one threshold already
        // fired. Every level at or above that threshold counts as fired too,
        // so the upgrade does not re-announce a drain the user was already
        // told about; the lower levels stay armed, so the band is still
        // flagged before it dies.
        // Clamped the way the old alert clamped it, so a stored 99 counts
        // as the 40% the old app actually used.
        final legacyPct =
            ((await _store.readInt(NotificationPrefs.batteryPctPrefKey)) ??
                    NotificationPrefs.batteryPctDefault)
                .clamp(NotificationPrefs.batteryPctMin,
                    NotificationPrefs.batteryPctMax);
        var mask = _allArmed;
        final choices = NotificationPrefs.batteryLevelChoices;
        for (var i = 0; i < choices.length; i++) {
          if (choices[i] >= legacyPct) mask &= ~(1 << i);
        }
        _armedMask = mask;
      }
    } catch (_) {
      _lastAnnouncedEventTs = null;
      _lastAnnouncedWallSec = null;
    }
  }

  /// Re-read the user's levels from the persisted store. Called when
  /// NotificationPrefs change (the settings screen saves first) — [_restore]
  /// is memoised, so without this a change would not apply until the next
  /// process create. Rides the same serialized queue as [onDeviceState] so
  /// the mutation can't interleave an in-flight decision.
  void refreshThreshold() {
    _queue = _queue.then((_) async {
      _lowDroppedSec = null; // settings changed: ask the gate again now
      _levels = await _readLevels();
    }).catchError((_) {
      // A stale threshold for one drain beats breaking the state pipeline.
    });
  }

  /// The band was forgotten: its charging state must not speak for the next
  /// one, and neither may the levels it already spent, or a replacement band
  /// that starts low would never be warned. Rides the same queue so it can't
  /// interleave an in-flight decision.
  void forgetBand() {
    _queue = _queue.then((_) async {
      _wasCharging = null;
      _onChargerAt = _offChargerAt = 0;
      _lowDroppedSec = null;
      _armedMask = _allArmed;
      await _io(() => _store.writeInt(_kOnChargerAt, 0));
      await _io(() => _store.writeInt(_kOffChargerAt, 0));
      await _io(() => _store.writeInt(_maskKey, _allArmed));
    }).catchError((_) {});
  }

  /// Whether the band is on the charger, also right after a restart, when the
  /// live flag is not known yet. Waits for the updates already queued, so never
  /// call it from a `stillWanted`: that runs inside the notification lock, and
  /// a queued low-battery alert waits for the same lock. Use [onChargerNow].
  Future<bool> isOnCharger() async {
    await _queue;
    await (_restored ??= _restore());
    return onChargerNow;
  }

  /// The same answer from the updates applied so far, without waiting.
  bool get onChargerNow => _onCharger(_now().millisecondsSinceEpoch ~/ 1000);

  /// Call with the latest device state. Cheap and safe to call on every update.
  ///
  /// [chargingTs] is the strap timestamp of the event that last set [charging]
  /// (see DeviceState.chargingTs) — the signal that separates a live plug-in
  /// from a replayed one.
  void onDeviceState({double? batteryPct, bool? charging, int? chargingTs}) {
    final nowSec = _now().millisecondsSinceEpoch ~/ 1000;
    _queue = _queue.then((_) async {
      _restored ??= _restore();
      await _restored;
      await _apply(
        batteryPct: batteryPct,
        charging: charging,
        chargingTs: chargingTs,
        nowSec: nowSec,
      );
    }).catchError((_) {
      // An alert is a nicety; it must never break the state pipeline, and a
      // throw must not poison the queue for every later update.
    });
  }

  Future<void> _apply({
    required double? batteryPct,
    required bool? charging,
    required int? chargingTs,
    required int nowSec,
  }) async {
    // ── DECIDE ────────────────────────────────────────────────────────────────
    // Every latch is committed BEFORE the first await. AGENTS.md §4.3 ("sticky
    // boolean latches never reset on the failure path") is the exact hazard: a
    // flag written after an await is a flag a throwing sink or store leaves
    // un-written, and onDeviceState's catchError makes that silent — the alert
    // then re-fires on the very next update, which is the bug this file exists
    // to prevent. Nothing below reads the results of the I/O, so deciding first
    // costs nothing.

    // Charger removed → clear the "Charging" card. It is a STATE claim, so
    // leaving it in the tray after the puck comes off is wrong on its own; it
    // also re-arms `onlyAlertOnce`, which only suppresses re-alerting while a
    // notification with that id is still showing.
    //
    // A STALE chargingOff must not clear it: the strap replays old events, so a
    // chargingOff from a previous session can arrive while the band is genuinely
    // on the charger right now, and cancelling then would hide a card that is
    // telling the truth. Unless it came after the newest plug-in we know of:
    // then it is that session's own removal, learnt late.
    //
    // The "already cancelled" latch is separate from [_wasCharging] on purpose.
    // Keying the cancel off the charging TRANSITION looks equivalent and isn't:
    // a stale chargingOff still has to update _wasCharging (it is the latest
    // known state), which consumes the transition, and the real removal that
    // follows would then find nothing to act on and leave the card stranded.
    final newestOn = math.max(_onChargerAt, _lastAnnouncedEventTs ?? 0);
    final cancelChargingCard = charging == false &&
        !_cancelledForOff &&
        (!ChargeAlertPolicy.isStale(chargingTs, wallNowSec: nowSec) ||
            (newestOn > 0 && chargingTs! >= newestOn));
    if (cancelChargingCard) _cancelledForOff = true;
    // Any chargingOn — even one too stale to announce — means a card may exist
    // again, so the next removal must be free to clear it.
    if (charging == true) _cancelledForOff = false;

    final announce = charging == true &&
        ChargeAlertPolicy.evaluate(
              eventTsEpoch: chargingTs,
              wallNowSec: nowSec,
              wasCharging: _wasCharging,
              lastAnnouncedEventTs: _lastAnnouncedEventTs,
              lastAnnouncedWallSec: _lastAnnouncedWallSec,
            ) ==
            ChargeAlertVerdict.announce;

    int? persistEventTs;
    if (announce) {
      _lastAnnouncedWallSec = nowSec;
      if (ChargeAlertPolicy.timestampUsable(chargingTs, wallNowSec: nowSec)) {
        _lastAnnouncedEventTs = chargingTs;
        persistEventTs = chargingTs;
      } else {
        // Announced without a usable clock, so we have no identity for THIS
        // session. Leaving the previous high-water in place would let it judge a
        // session it knows nothing about: the next usable timestamp that happens
        // to fall at or below it gets suppressed, and the user silently loses a
        // real "on the charger" confirmation. Clear it (0 = none; every real
        // strap timestamp is far above it) so only the wall-clock cooldown
        // guards this path — which is exactly what the untimed branch of
        // ChargeAlertPolicy assumes.
        _lastAnnouncedEventTs = null;
        persistEventTs = 0;
      }
    }
    // Tracks the LATEST KNOWN charging state, including from events too stale to
    // announce — otherwise a stale on/off pair would leave us believing we are
    // still charging and swallow the next genuine plug-in as `alreadyCharging`.
    final wasCharging = _wasCharging;
    if (charging != null) _wasCharging = charging;

    // A battery-only update carries no charging flag; the last known state
    // still says the band is on the dock, so it must not read as "not charging"
    // (the "charging" card followed seconds later by "charge it" report).
    // The strap re-sends its flash log, so both flags are judged by order, not
    // age: a plug-in counts only after the last unplug, an unplug only after
    // the last plug-in (the band may have come off the dock hours ago, away
    // from the phone). A repeated untimed flag is not a new event.
    final timed =
        ChargeAlertPolicy.timestampUsable(chargingTs, wallNowSec: nowSec);
    final flagSec = timed ? chargingTs! : nowSec;
    final savedOn = _onChargerAt, savedOff = _offChargerAt;
    // Marks ahead of the phone were made before its clock was set back. Kept,
    // they would refuse every new session until the clock caught up.
    if (math.max(savedOn, savedOff) >
        nowSec + ChargeAlertPolicy.futureSlackSec) {
      _onChargerAt = _offChargerAt = 0;
    }
    final onBefore = _onChargerAt, offBefore = _offChargerAt;
    final pluggedIn = charging == true &&
        flagSec > offBefore &&
        (timed
            ? flagSec > onBefore &&
                BatteryPolicy.acceptsEventReading(chargingTs, nowSec)
            : wasCharging != true && !_onCharger(nowSec));
    if (pluggedIn) {
      _onChargerAt = flagSec;
    } else if (charging == false &&
        flagSec >= onBefore &&
        (timed ? flagSec > offBefore : onBefore >= offBefore)) {
      _offChargerAt = flagSec;
    }
    // Battery polls repeat the last flag, so past the expiry it says nothing
    // new either.
    final expired = _onChargerAt > 0 &&
        nowSec - _onChargerAt > ChargeAlertPolicy.identityExpirySec;
    final onCharger = _onCharger(nowSec) || (charging == true && !expired);

    // Low-battery hysteresis, per level, same precedence as before: a real
    // plug-in re-arms every level for the next drain, and a battery that
    // recovered past a level by the gap re-arms that level.
    final choices = NotificationPrefs.batteryLevelChoices;
    var armedMask = _armedMask;
    if (announce || pluggedIn) armedMask = _allArmed;
    if (batteryPct != null) {
      for (var i = 0; i < choices.length; i++) {
        if (batteryPct >= choices[i] + _rearmGapPct) armedMask |= 1 << i;
      }
    }
    // The armed, turned-on levels this reading is under. All of them are
    // spent by ONE alert: a drain the app only saw at 12% has crossed 30% and
    // 15% together, and two notes about one reading is noise.
    var crossedMask = 0;
    // A level the gate just refused waits [_lowRetrySec] before it asks again.
    // abs: a wall clock set backwards must not stall the retry.
    final retryDue = _lowDroppedSec == null ||
        (nowSec - _lowDroppedSec!).abs() >= _lowRetrySec;
    if (batteryPct != null && !onCharger && retryDue) {
      for (final level in _levels) {
        final i = choices.indexOf(level);
        if (i < 0) continue;
        if (batteryPct < level && armedMask & (1 << i) != 0) {
          crossedMask |= 1 << i;
        }
      }
    }
    final fireLow = crossedMask != 0;
    if (fireLow) armedMask &= ~crossedMask;
    final armedBefore = _armedMask;
    _armedMask = armedMask;

    // ── ACT ───────────────────────────────────────────────────────────────────
    // Each step is isolated, because presentation and persistence must not be
    // able to take each other down. Sequencing them plainly forces a choice
    // between two bad failure modes: show-then-persist means a throwing plugin
    // skips the write, so the session re-announces after a restart; persist-
    // then-show means a throwing store swallows the alert entirely. Neither is
    // acceptable, and neither step reads the other's result — so all of them are
    // attempted independently.
    // The level latches first, before any other I/O: a re-arm from a real
    // plug-in that is only in memory when the process dies is lost for good,
    // because the same plug-in is deduplicated after a restart.
    if (armedMask != armedBefore) {
      await _io(() => _store.writeInt(_maskKey, armedMask));
    }
    // "Charge it" is wrong the moment the band is on the charger, whether or
    // not this plug-in is news enough for its own card. Before the plug-in is
    // recorded: if the process dies in between, its replay clears them.
    if (pluggedIn || announce) {
      await _io(() => _notes.cancel(NotificationService.idLowBattery));
      await _io(() => _notes.cancel(NotificationService.idOvernightBattery));
    }
    if (_onChargerAt != savedOn) {
      await _io(() => _store.writeInt(_kOnChargerAt, _onChargerAt));
    }
    if (_offChargerAt != savedOff) {
      await _io(() => _store.writeInt(_kOffChargerAt, _offChargerAt));
    }
    if (cancelChargingCard) {
      await _io(() => _notes.cancel(NotificationService.idCharging));
    }
    final today = _localDay(nowSec);
    final showCharging = announce && _chargeShownDay != today;
    final shownBefore = _chargeShownDay;
    if (showCharging) _chargeShownDay = today;
    if (announce) {
      if (showCharging) {
        // A card the shared gate dropped (quiet hours, category off) does not
        // spend today's one: put the latch back. A throw keeps it, since
        // whether a card appeared is then unknown.
        final dropped = await _showWasDropped(() => _notes.show(_event(
            osId: NotificationService.idCharging,
            // The strap event's own timestamp IS the identity of this charge
            // session (that is what ChargeAlertPolicy arbitrates on), so a
            // genuine second plug-in the same day is a genuinely new key while
            // a re-announcement of the same one is not. Date-prefixed so
            // FiredKeyStore's retention sweep can reach it.
            kind: 'band_charging:${chargingTs ?? nowSec}',
            title: 'Charging',
          )));
        if (dropped) {
          _chargeShownDay = shownBefore;
        } else {
          await _io(() => _store.writeInt(_kChargeShownDay, today));
        }
      }
      await _io(() => _store.writeInt(_kLastChargeWall, nowSec));
      if (persistEventTs != null) {
        await _io(() => _store.writeInt(_kLastChargeTs, persistEventTs!));
      }
    }
    if (fireLow) {
      // Persist the disarm BEFORE showing: the key below is unique per call, so
      // the latch is the only guard and a kill between show and the write at
      // the bottom would re-alert on restart.
      await _io(() => _store.writeInt(_maskKey, armedMask));
      // `replace` clears the previous level's card first. Band alerts are
      // posted with onlyAlertOnce, so on Android a 15% alert that only
      // REPLACED a 30% card still in the tray would arrive without sound or
      // vibration. Not cancelled here: a refused alert must leave it up.
      final dropped = await _showWasDropped(() => _notes.show(_event(
            osId: _lowId,
            // The percentage alone is not unique within a day: charge past the
            // re-arm level, drain again, and the first reading below threshold
            // can be the same integer, which FiredKeyStore would swallow (and
            // the drop branch below would then retry forever). The latch above
            // already limits this to once per drain, so the fire time (micros,
            // so two drains in one test second still differ) is a safe
            // identity for THIS drain.
            kind: '${_wearableId == null ? 'band' : 'wearable'}_low:'
                '${batteryPct!.round()}:'
                '${DateTime.now().microsecondsSinceEpoch}',
            title: 'Low battery',
            body: '${_wearableName ?? 'Your band'} is at '
                '${batteryPct.round()}%. Charge it soon.',
          ), replace: true));
      if (dropped) {
        // The shared gate refused it — quiet hours, the device category off, no
        // OS permission. `emit` DROPS; it does not defer, so nothing will ever
        // present this alert later. Spending the once-per-drain latch on it
        // means the user is never told the band is flat for the rest of this
        // drain (re-arming needs a recovery past the level or a charger), so
        // put the levels back and try again on a later state update, spaced
        // out: these arrive about once a second and each attempt costs two
        // disk writes.
        _lowDroppedSec = nowSec;
        armedMask |= crossedMask;
        _armedMask = armedMask;
        await _io(() => _store.writeInt(_maskKey, armedMask));
      }
    }
  }

  /// One band alert, in the currency the shared emitter speaks.
  ///
  /// `route: '/profile'` — the band's battery, charge state and last-sync time
  /// live on the source detail screen under Profile, which is the only place in
  /// the app that can answer "how flat is it?".
  static NotificationEvent _event({
    required int osId,
    required String kind,
    required String title,
    String body = '',
  }) {
    final day = todayLabel();
    return NotificationEvent(
      dedupeKey: '$day:$kind',
      category: NotifCategory.device,
      // Normal priority is subject to quiet hours, and quiet hours DROP —
      // there is no queue and no deferral anywhere in NotificationCenter. The
      // fireLow path re-arms its latch on a drop for exactly that reason.
      priority: NotifPriority.normal,
      title: title,
      body: body,
      date: day,
      route: kRouteProfile,
      osId: osId,
    );
  }

  /// Run one presentation/persistence step, absorbing its failure. See the ACT
  /// block above for why these are isolated rather than sequenced.
  Future<void> _io(Future<void> Function() step) async {
    try {
      await step();
    } catch (_) {}
  }

  /// Present one alert; true when the shared gate DROPPED it (never shown,
  /// never queued) so a latch must not be spent on it.
  ///
  /// A THROWING sink deliberately reports false — "spend the latch". That is
  /// the failure AGENTS.md §4.3 is about: we cannot know what the plugin did,
  /// and re-firing on every BLE state update is worse than one lost alert. A
  /// sink that returns false told us plainly that nothing was shown, which is
  /// a different fact and gets the opposite answer.
  Future<bool> _showWasDropped(Future<bool> Function() step) async {
    try {
      return !await step();
    } catch (_) {
      return false;
    }
  }
}
