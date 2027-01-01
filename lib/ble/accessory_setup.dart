// AccessorySetupKit (ASK) bridge — iOS 18+ pairing.
//
// Per Apple TN3115, on iOS 26 the OS only relaunches a terminated app into the
// background for a Bluetooth accessory that was provisioned via AccessorySetupKit. Our
// native CoreBluetooth restore central (BleRestoreManager) still does the relaunch work,
// but iOS 26 only honours it for an ASK-provisioned peripheral. So on iOS 18+ pairing
// goes through the ASK picker.
//
// ASK is a provisioning gate, not a connection owner: it returns the accessory's
// CoreBluetooth peripheral UUID (`bluetoothIdentifier`), which is exactly the value
// flutter_blue_plus uses as `BluetoothDevice.remoteId` on iOS. So the returned id becomes
// the PairedDevice.remoteId and flutter_blue_plus connects to it exactly as before — no
// second GATT owner, no conflict.
//
// No-op on Android and on iOS < 18 (callers fall back to the service-filtered scan).

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../data/db.dart' show LocalDb;
import 'adapters/_registry.dart'
    show BandEntry, kAskSharedServiceNames, plistUuid;

class AccessorySetup {
  static const _ch = MethodChannel('openstrap/accessory_setup');

  /// True only on iOS 18+ (where ASK exists). False on Android and older iOS.
  static Future<bool> isSupported() async {
    if (!Platform.isIOS) return false;
    try {
      return (await _ch.invokeMethod<bool>('isSupported')) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Every ASK-provisioned accessory's uppercased CoreBluetooth UUID, in session
  /// order (position 0 is the first band ever provisioned). Empty on Android and
  /// iOS < 18. Throws PlatformException `ask_not_ready` when ASK has not activated yet.
  static Future<List<String>> provisionedIds() async {
    if (!Platform.isIOS) return const [];
    try {
      final ids = await _ch.invokeListMethod<String>('provisionedIds');
      return ids ?? const [];
    } on PlatformException catch (e) {
      // ask_not_ready = activation timed out: UNKNOWN, not "nothing provisioned".
      if (e.code == 'ask_not_ready') rethrow;
      return const [];
    } catch (_) {
      return const [];
    }
  }

  /// The first provisioned accessory, or null. Kept as a thin wrapper over
  /// [provisionedIds] so the two can never disagree.
  static Future<String?> provisionedId() async {
    final ids = await provisionedIds();
    return ids.isEmpty ? null : ids.first;
  }

  /// Show the ASK picker and return the provisioned band's CoreBluetooth UUID (use as
  /// PairedDevice.remoteId). Throws on cancel / error so the caller can surface it.
  ///
  /// [addAnother] requests a SECOND accessory rather than skipping the picker for an
  /// already-known one. Passing `null` (not `false`) on the default path keeps the wire
  /// bytes byte-identical to today's call for the single-band path.
  static Future<String> showPicker({bool addAnother = false}) async {
    final id = await _ch.invokeMethod<String>(
        'showPicker', addAnother ? true : null);
    if (id == null || id.isEmpty) {
      throw Exception('Pairing cancelled.');
    }
    return id;
  }

  /// Show the ASK picker for ONE sensor, filtered to [services], and return its
  /// CoreBluetooth UUID — the `remoteId` the sensor's pairing step connects to.
  /// Throws on cancel / error, like [showPicker].
  ///
  /// For `kAskPickerSensors` only: with `NSAccessorySetupKitSupports` declared
  /// the app has no standard Bluetooth authorization, so a sensor the user has
  /// not approved here cannot be found by a scan at all (#371/#372). Each
  /// service must be declared under `OSAskSensorServices`; the native side
  /// refuses anything else. Sent in [plistUuid] form (`180D`, not the 128-bit
  /// expansion), the form the plist declares. An already-approved sensor comes back with no sheet.
  ///
  /// [name] (an advertised-name substring, declared under
  /// `NSAccessorySetupBluetoothNames`) and [label] tell apart a sensor that
  /// shares its service with another: the sheet lists only devices with that
  /// name, and an earlier approval is reused only if it was made under
  /// [label]. With no [name], an approval made with one is never reused.
  ///
  /// [skip]: approved ids that must not be handed back without the sheet.
  static Future<String> showSensorPicker(List<String> services,
      {String? name, String? label, List<String> skip = const []}) async {
    final id = await _ch.invokeMethod<String>('showPicker', <String, Object>{
      'services': [for (final s in services) plistUuid(s)],
      'name': ?name,
      'label': ?label,
      if (skip.isNotEmpty) 'skip': skip,
    });
    if (id == null || id.isEmpty) {
      throw Exception('Pairing cancelled.');
    }
    return id;
  }

  static String _forgottenCursor(String adapterId) =>
      'ask_forgotten:$adapterId';

  static Future<List<String>> _forgotten(String adapterId) async => [
        for (final id
            in (await LocalDb.getCursor(_forgottenCursor(adapterId)) ?? '')
                .split(','))
          if (id.isNotEmpty) id,
      ];

  /// Remember that the user forgot this sensor. Its approval stays (see
  /// [removeSensor] for why), so [pickSensor] has to know not to hand it back
  /// as the answer to "pair a new one". Best-effort: never fails a forget.
  static Future<void> noteForgotten(String? adapterId, String? remoteId) async {
    if (adapterId == null || remoteId == null || remoteId.isEmpty) return;
    try {
      final id = remoteId.toUpperCase();
      final ids = (await _forgotten(adapterId))
        ..remove(id)
        ..add(id);
      await LocalDb.setCursor(_forgottenCursor(adapterId), ids.join(','));
    } catch (e) {
      debugPrint('[ask] could not record a forgotten sensor: $e');
    }
  }

  /// Kinds of sensor whose last sheet, opened past the known ones, was closed
  /// with nothing picked.
  static final Set<String> _sheetEmpty = {};

  /// Ids [pickSensor] has handed back itself, so the known ones take turns.
  static final Set<String> _handedBack = {};

  /// Ids native returned while they had no `device` row, by kind of sensor.
  static final Set<String> _returnedUnpaired = {};

  /// [showSensorPicker] for [entry], opening the sheet when the user forgot an
  /// approved sensor or has several paired, so a different one can be paired.
  ///
  /// The sheet may not list a sensor that is already approved, so the known
  /// ones must stay reachable too: after a sheet closed with no pick, the next
  /// call returns one of them (paired first, then forgotten, in turn), and the
  /// one after that opens the sheet again. A sheet that never opened does not
  /// count: "not ready, try again" must lead to the sheet.
  ///
  /// An approval can also outlive every record of it (forgotten before that was
  /// noted, or all data deleted). Native returning such an id twice, still with
  /// no row, means pairing it did not work: it then counts as forgotten, so the
  /// next call opens the sheet. Once is not enough, a strap just picked may
  /// only need a retry.
  static Future<String> pickSensor(BandEntry entry) async {
    final paired = {
      for (final r in await LocalDb.deviceRows())
        if (r['adapter_id'] == entry.id)
          ((r['remote_id'] as String?) ?? '').toUpperCase(),
    }..remove('');
    final known = {...paired, ...await _forgotten(entry.id)};
    // One paired and none forgotten: native hands it straight back.
    final skip = known.length > paired.length || paired.length > 1
        ? known.toList()
        : const <String>[];
    if (_sheetEmpty.remove(entry.id) && skip.isNotEmpty) {
      if (_handedBack.containsAll(skip)) _handedBack.removeAll(skip);
      final id = skip.firstWhere((id) => !_handedBack.contains(id));
      _handedBack.add(id);
      return id;
    }
    try {
      final id = await showSensorPicker([entry.service],
          name: kAskSharedServiceNames[entry.id],
          label: entry.label,
          skip: skip);
      if (!known.contains(id.toUpperCase()) &&
          !_returnedUnpaired.add('${entry.id}:$id')) {
        await noteForgotten(entry.id, id);
      }
      return id;
    } on PlatformException catch (e) {
      if (e.code == 'ask_cancelled') _sheetEmpty.add(entry.id);
      rethrow;
    }
  }

  /// Drop the ASK approval of sensor [id], so pairing that kind of sensor again
  /// opens the sheet instead of handing back this id. The native side only ever
  /// removes a sensor, never a band. Best-effort; a no-op where there is no ASK.
  ///
  /// NO CALLER, AND THAT IS THE CONCLUSION, not an oversight. Both call sites
  /// it was written for have been taken out again:
  ///   * before the sensor picker, reverted by `2068fd4b`;
  ///   * on an explicit forget, taken out here — see the comment in
  ///     `HrsLink.forgetDevice`.
  ///
  /// The reason is the same both times and is not about the trigger.
  /// `ASAccessorySession.removeAccessory` removes the accessory "from the system
  /// and for all apps … this call will always remove it from the system", bond
  /// included, so calling it unpairs the device from the PHONE: the vendor app
  /// loses it too, nothing here can put it back, and until the user re-pairs
  /// with that app the device does not advertise at all — which surfaces as a
  /// silent, timeout-less connect that names nothing. See #520.
  ///
  /// So before wiring this up anywhere, be sure the user asked to unpair the
  /// device from their phone, and not merely to remove it from this app.
  static Future<void> removeSensor(String id) async {
    try {
      await _ch.invokeMethod('removeSensor', id.toUpperCase());
    } catch (_) {}
  }

  /// Retire only the old band after the replacement is durable. Best-effort;
  /// a failed native removal leaves its approval, never clears the new one.
  static Future<void> removeBand(String id) async {
    if (!Platform.isIOS) return;
    try {
      await _ch.invokeMethod('removeBand', id.toUpperCase());
    } catch (_) {}
  }

  /// Deprovision every ASK band, sensors kept (called on unpair). Best-effort.
  static Future<void> removeAll() async {
    if (!Platform.isIOS) return;
    try {
      await _ch.invokeMethod('removeAll');
    } catch (_) {}
  }
}
