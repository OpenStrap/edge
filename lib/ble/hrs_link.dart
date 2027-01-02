// The HOST for a standard Bluetooth heart-rate sensor: connect it, drive
// [BleHrsAdapter] over the link, and write what comes back into the substrate.
//
// WHAT MOVED, AND WHY IT MATTERS. The decode and the session used to be in
// this file. They are now `adapters/ble_hrs.dart` — a 40-line
// `Stream<BandEvent> run(BandLink)` — and everything left here is host work a
// contributor must never see: `flutter_blue_plus`, the paired-device row,
// `sqflite`, the per-second write buffer, `device_id` discipline. The seam
// between the two halves is `adapters/adapter.dart`, and this is its first
// caller.
//
// WHAT IT IS NOT.
//  * NOT a background source. Armed by a workout, disarmed a few minutes
//    after the workout ends (the recovery tail, `kStrapTailSec`) — the same
//    rule GPS follows, for the same reason: a second GATT link held open all
//    day is a battery cost and a scan/connect fight with the band's own link.
//  * NOT better than the band overnight. A chest strap is better at exercise
//    HR and beat timing; that is the whole of the claim.
//  * NOT baseline input. Its rows land in `decoded_onehz` / `decoded_rr` —
//    the real substrate, not a side table — stamped `source = 'ble_hrs'`, and
//    every band derive/export read filters `source IS NULL`. Resting HR from a
//    chest strap and from wrist PPG differ systematically, and merging them
//    quietly is how a step change lands in every long-horizon number with no
//    visible cause. With its flag on (developer setting, off by default) it
//    is input in one place: the session override, a session window it
//    recorded (`sessionWindowRows` in db.dart; `withStrapSessions` on a
//    wearable's day, for session strain, zones and heart-rate recovery, plus
//    its beats).
//  * REACHABLE NOW, and it was not. [scanFor] finds a sensor and
//    [pairNotifySensor] writes the `device` row [HrsLink.arm] reads, so
//    arming stops being a no-op the moment a user picks one.
//    `lib/ui2/profile/pair_sensor.dart` is the screen that drives both.
//  * NOT hardware-verified. Nobody on this project owns a strap. Everything
//    below is verified by the SIG spec, the fixtures in
//    `test/hrs_link_test.dart` and the compiler. It ships EXPERIMENTAL
//    (ASSUMPTIONS R6).
//
// BEAT TIME. A 0x2A37 strap reports beat-to-beat DURATIONS and carries no
// clock. The durations are exact and land in `decoded_rr.rr_ms`; the only time
// we can attach is the arrival of the notification, which BLE delivery jitter
// and stack batching move by tens of milliseconds. That anchor goes in
// `rr_ts_ms` (the whole-second column, which is what it is). `beat_ts_ms` is
// an estimate, not a clock: `BandHost` chains each beat's end one interval
// after the last, re-anchored on the arrival second (`beatEndTimesMs`), so it
// is right to within about half a second. `TimeAnchor.arrival` on the
// registry entry is the machine-readable form of that sentence: RMSSD and
// pNN50 are correct on it, Lomb-Scargle / `cvhr_per_hour` / `spanSec` must
// refuse on it.

import 'dart:async';
import 'dart:io' show Platform;

import 'package:collection/collection.dart' show IterableExtension;
import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, debugPrint, visibleForTesting;
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart'
    show polarPmdSupportsPpi;

import '../compute/inputs/canonical.dart'
    show
        adoptPairedWearable,
        kWorkoutArmedSensors,
        nextSensorRow,
        noteSensorPaired,
        wearableEnabled;
import '../data/db.dart';
import '../sync/file_log.dart';
import '../sync/paired_device.dart' show cleanDeviceLabel, kBandSourceTier;
import 'accessory_setup.dart';
import 'adapters/_registry.dart';
import 'adapters/adapter.dart';
import 'adapters/ble_hrs.dart';
import 'adapters/gatt_link.dart';
import 'adapters/signals.dart' show InputSignal;
import '../sync/reset_gate.dart';
import 'adapters/host.dart' show BandHost, HrsReading;
import 'band_identity.dart';
import 'ble_state.dart'
    show
        BleBlocker,
        BleUnavailableException,
        classifyBleBlocker,
        withScanLock,
        acquireSecondaryLinkSlot,
        releaseSecondaryLinkSlot;
import 'colmi_link.dart' show ColmiLink;
import 'helio_strap_link.dart' show HelioStrapLink;
import 'session_link.dart' show SessionLink;
import 'coros_link.dart' show CorosLink;
import 'adapters/garmin.dart' show garminMlPair;
import 'garmin_link.dart' show GarminLink;
import 'miband_link.dart' show MiBand234Link;
import 'oura_link.dart' show OuraLink;
import 'pebble_link.dart' show PebbleLink;
import 'polar_loop_link.dart' show PolarLoopLink;
import 'polar_pmd_link.dart' show PolarPmdLink;
import 'ultrahuman_link.dart' show UltrahumanLink;

export 'adapters/host.dart' show HrsReading;

/// One peripheral a pairing scan heard, in the shape a picker needs.
///
/// [label] is the advertised name AFTER `cleanDeviceLabel`, and it stays
/// nullable: plenty of sensors advertise no name at all, and a made-up
/// "Unknown device" would be a value where there is none. The screen shows the
/// band's own label instead.
typedef BandCandidate = ({
  BluetoothDevice device,
  String? label,
  // NULL when the peripheral is already connected to this phone and so is not
  // advertising: there is no signal reading to report, and inventing one would
  // be a number nobody measured.
  int? rssi,
  // Which registry entry's service this result matched. Only meaningful when
  // a scan covers more than one entry at once (`scanForAny`); a single-entry
  // scan (`scanFor`) always stamps its own id, so existing callers reading
  // `.label`/`.device`/`.rssi` are unaffected by this field's addition.
  String entryId,
  // The role==band registry entry this advertisement ALSO belongs to (e.g. a
  // WHOOP heard in a sensor scan because it advertises 0x180D), else null.
  // Also set, to [entryId]'s own band with modelCertain false, when only the
  // name matched a WHOOP: the name cannot tell WHOOP 4 from WHOOP 5.
  BandIdentity? alsoBand,
});

/// The live link to a paired heart-rate sensor. One instance; a second
/// concurrent sensor is not a thing anyone asked for.
class HrsLink {
  static BandEvidenceLedger _scanBandEvidence = BandEvidenceLedger();

  HrsLink._();
  static final HrsLink instance = HrsLink._();

  BluetoothDevice? _device;

  /// Kept only so [disarm] can [GattBandLink.close] it. Closing is what stops a
  /// write the adapter queued before the teardown from landing on a LATER
  /// connection to the same strap — see the field's own doc.
  GattBandLink? _link;
  StreamSubscription<BluetoothConnectionState>? _connSub;

  /// The session driving [kBleHrsAdapter] over [_link] — see `adapters/host.dart`.
  /// Null when nothing is armed. Carries the paired sensor's `device_id`
  /// (never [LocalDb.kPrimaryDeviceId] — `''` is the primary band,
  /// permanently, ASSUMPTIONS A1).
  BandHost? _host;

  bool _armed = false;

  /// True while this instance holds a secondary-link slot (acquired before
  /// connect in [_arm], released exactly once from [disarm]). Guards against
  /// a double-release, which would hand a slot to two connects at once.
  bool _holdsSecondaryLinkSlot = false;

  /// What the sensor is saying right now, or null when none is armed.
  ///
  /// A [ValueListenable] rather than a stream because there is one current
  /// reading and every consumer wants the latest one — a late listener on a
  /// broadcast stream would render nothing until the next beat. Mirrors
  /// [BandHost.reading] rather than exposing it directly, so this listenable's
  /// IDENTITY stays stable across an arm/disarm cycle — a widget holding a
  /// reference to it does not need to notice a new host underneath.
  ValueListenable<HrsReading?> get reading => _reading;
  final ValueNotifier<HrsReading?> _reading = ValueNotifier(null);

  /// The armed sensor's `device_id`, or null when nothing is armed.
  ///
  /// What a consumer of [reading] needs to attribute a beat: a reading with no
  /// device behind it cannot enter a per-device trace (`AppState`'s), and the
  /// minted id is the only name this sensor has. NULL BEFORE [reading] CLEARS
  /// — [disarm] drops the host first — so a consumer that must name the device
  /// it is ending has to remember it.
  String? get deviceId => _host?.deviceId;

  /// Whether the live session — published OR still being armed — belongs to
  /// the row [id]. [deviceId] alone is not enough: it is only set once the
  /// host is published, after a slot wait with no timeout and a 12 s connect,
  /// and an arm for [id] already in that window would otherwise finish and
  /// write under a row that has just been forgotten.
  bool ownsSession(String id) => deviceId == id || _armingDeviceId == id;

  @visibleForTesting
  String? get armingDeviceIdForTest => _armingDeviceId;

  /// Bank what the armed sensor has sent so far and stay armed (a workout's
  /// stop, with the recovery tail still to record). No-op when not armed.
  Future<void> flush() async => _host?.flush();

  /// The `device` row for the paired heart-rate sensor, or null.
  ///
  /// The `device` table (schema 49) IS the pairing store now — this is what
  /// replaced `PairedHrSensor`'s two SharedPreferences scalars, which could
  /// hold one sensor, could not be joined to the rows it wrote, and had no
  /// writer anyway. A pairing screen creates the row with
  /// `LocalDb.upsertDevice(id: mintedId, adapterId: 'ble_hrs', remoteId:
  /// bleId, label: advertisedName, tier: 'beatToBeat')`.
  ///
  /// `id` must be MINTED at pairing (e.g. `hrs-0a1b2c3d`), not the BLE remote
  /// id: a remote id is a per-app CBPeripheral UUID on iOS and a rotating RPA
  /// on Android, and letting one become the storage key fragments one strap
  /// into N identities. `remote_id` is the column that may change under the
  /// same row, and that is what this reads to connect.
  static Future<Map<String, Object?>?> pairedSensorRow() =>
      nextSensorRow(kBleHrsAdapter.id);

  // ── pairing: scan ─────────────────────────────────────────────────────────

  /// How long a pairing scan runs. Longer than the engine's 12 s because this
  /// scan does NOT stop at the first hit — the whole window is the list the
  /// user chooses from, and a strap that has just been put on can take several
  /// seconds to start advertising.
  static const Duration _scanWindow = Duration(seconds: 15);

  /// Same bound, and for the same reason, as `BleEngine._blockerProbe`:
  /// `unknown` is CoreBluetooth's pre-init value, never a verdict.
  static const Duration _blockerProbe = Duration(seconds: 2);

  static const Duration _connectTimeout = Duration(seconds: 12);

  /// WHOSE scan is running right now — the `owner` token its caller passed —
  /// or null between them, for THIS file's scans and nothing else.
  ///
  /// The pairing screen has to be able to end its own scan early: the lock is
  /// held for the whole 15 s window and a dismissed screen should not make the
  /// next caller wait it out. What it must NOT do is call a bare
  /// `FlutterBluePlus.stopScan()`: the radio has one scanner, every holder
  /// awaits `isScanning == false`, and a stop issued by anyone satisfies
  /// everyone's await.
  ///
  /// A BOOL WAS NOT ENOUGH, and it is what this replaced. "A scan of ours is
  /// running" is not "MY scan is running" — with two pairing surfaces alive at
  /// once (the picker pushes `PairSensorScreen` while its own 15 s scan is
  /// still going, which is one tap) the queued screen's `dispose` read the
  /// RUNNING screen's flag and ended its scan, which then reports "found
  /// nothing" with no error anywhere. Exactly the bug the paragraph above was
  /// written to prevent, arrived at from the other side.
  static Object? _scanOwner;

  /// How long to wait for a stop to actually land before giving up on it. A
  /// stop that will not finish must not be able to hang a pairing tap.
  static const Duration _stopScanTimeout = Duration(seconds: 3);

  /// End [owner]'s scan early if it is the one actually running. No-op
  /// otherwise — when someone else holds the radio, and when [owner]'s own
  /// scan is still queued behind the lock.
  ///
  /// AWAIT THIS BEFORE CONNECTING. The returned future completes only once the
  /// radio has really stopped scanning: `flutter_blue_plus`'s own `stopScan`
  /// flips `isScanning` false and awaits the platform call, and it takes the
  /// same "scan" mutex `startScan` does, so awaiting it also covers a stop
  /// issued in the sliver before a start has engaged. Fire-and-forget — which
  /// this used to be — begins the connect with the scan still tearing down,
  /// and a connect racing a live scan is the classic Android GATT-133.
  /// `dispose` has nothing to await with and does not need to: nothing follows
  /// it onto the radio.
  ///
  /// ponytail: a queued scan is still not cancellable, so a dismissed screen
  /// can hold the lock for its full window doing nothing. That costs a wait,
  /// never a wrong answer, which is the direction to fail in. Give
  /// `withScanLock` a cancellation token only if a real flow needs the lock
  /// back sooner.
  static Future<void> stopScanIfRunning(Object owner) async {
    if (!identical(_scanOwner, owner)) return;
    // Cleared here too, so a scan still in its iOS connected-device lookup
    // sees the dismissal and never starts.
    _scanOwner = null;
    try {
      await FlutterBluePlus.stopScan().timeout(_stopScanTimeout);
    } catch (e) {
      // A stop that throws or will not land is not worth failing a pair over —
      // the connect that follows is the thing the user asked for, and the scan
      // window closes on its own timeout regardless.
      debugPrint('[hrs] stopScan did not land: $e');
    }
  }

  /// Scan for peripherals advertising [entry]'s service and report them as
  /// they are heard.
  ///
  /// NOT `BleEngine.scan`, and not a copy of it either. That one filters on
  /// every FRAMED band's service and stops dead on the first match, because it
  /// answers "where is MY band" — one answer, no choice. This answers a
  /// different question: "what is in the room", for a class of device the user
  /// has to pick out of a list of several. So it filters on ONE entry's
  /// service, runs the whole window, and reports every distinct peripheral.
  ///
  /// [kFramedBands] is deliberately not consulted: a notify-class entry is
  /// excluded from it on purpose (see the comment on `kFramedBands`), and a
  /// framed band matched here would be handed to a pairing path that has no
  /// handshake. Hence the assert.
  ///
  /// Generic over [entry] rather than pinned to [kBleHrs]: the next
  /// notify-class band needs exactly this scan and a different pairing step,
  /// and a second copy of this function is how the two drift apart.
  ///
  /// [onResults] is called with the whole ranked list each time it changes —
  /// peripherals already connected to the phone first, then the rest
  /// strongest signal first, which is very nearly "the one on your chest".
  /// Throws [BleUnavailableException] when the phone's own stack is the
  /// problem; see [scanHeldBackReason] for the iOS case that is not an error.
  ///
  /// [owner] is whatever the caller passes to [stopScanIfRunning] to end this
  /// scan early — a screen's `State`, in practice. It is compared by identity
  /// and never stored beyond the scan.
  static Future<void> scanFor(
    BandEntry entry, {
    required Object owner,
    required void Function(List<BandCandidate>) onResults,
    Duration timeout = _scanWindow,
  }) {
    assert(!entry.isFramed,
        '${entry.id} is a framed band — pair it through BleEngine.scan.');
    // Process-wide, because the radio has ONE scanner and the band's own scan
    // shares it. Without this, whichever scan called `stopScan` first ended
    // the other one having seen nothing, with no error to say why.
    return withScanLock(() => _scanForEntries([entry], owner, onResults, timeout));
  }

  /// Like [scanFor], swept across every entry in [entries] at once — the
  /// unified device picker's "nearby" section, which does not make the user
  /// pick a category before it can even look. Each result is tagged with
  /// which entry's service it matched (`BandCandidate.entryId`), so the
  /// picker can still route a tap to the right pairing step.
  ///
  /// A THIRD copy of the scan loop, not a second: [scanFor] is kept as its
  /// own entry point (rather than a 1-element call to this one hidden behind
  /// the name) because its assert message and doc are about ONE band, and
  /// callers pairing a specific already-chosen entry should keep saying so.
  static Future<void> scanForAny(
    List<BandEntry> entries, {
    required Object owner,
    required void Function(List<BandCandidate>) onResults,
    Duration timeout = _scanWindow,
  }) {
    assert(entries.isNotEmpty, 'scanForAny needs at least one entry.');
    // Framed WHOOP entries may join: their band service is a plain scan
    // filter, so a WHOOP advertising only that is still heard ("Add a device").
    return withScanLock(() => _scanForEntries(entries, owner, onResults, timeout));
  }

  static Future<void> _scanForEntries(
    List<BandEntry> entries,
    Object owner,
    void Function(List<BandCandidate>) onResults,
    Duration timeout,
  ) async {
    // A phone-level blocker is NOT "nothing answered" — the same lesson
    // `BleEngine._scanLocked` learned. Returning an empty list for a revoked
    // Bluetooth permission tells the user to move closer to a sensor that was
    // never the problem.
    final pre = await _detectBlocker();
    if (pre != null) throw BleUnavailableException(pre);
    if (FlutterBluePlus.isScanningNow) {
      await FlutterBluePlus.stopScan();
    }
    // Every entry's service, or EMPTY when an entry may not advertise its
    // service ([BandEntry.scanByName]): the scan then hears everything, and
    // results matching no entry by service or name are dropped below.
    final scanFilter = scanServiceFilter(entries);
    final hints = {
      for (final e in entries)
        for (final h in e.scanHints) Guid(h),
    }..removeAll([for (final e in entries) Guid(e.service)]);
    // Remote ids whose entry is CONFIRMED by an advertisement that actually
    // carried the service. Everything else is shown under `entries.first`
    // until a real match lands — correct by construction for a single-entry
    // scan ([scanFor]), a placeholder that corrects itself for [scanForAny].
    final confirmed = <String, String>{};
    // Band evidence per remote id, kept for the whole scan: once an
    // advertisement showed a band, a later bare 0x180D one does not erase it.
    final bandSeen = BandEvidenceLedger();
    _scanBandEvidence = bandSeen;

    // Keyed by remote id: a scan re-reports the same peripheral several times
    // a second, and a list that grows a row per advertisement is not a picker.
    final seen = <String, BandCandidate>{};
    final loopLogged = <String>{};
    final sub = FlutterBluePlus.onScanResults.listen((results) {
      var changed = false;
      for (final r in results) {
        final id = r.device.remoteId.str;
        final was = seen[id];
        // Everything per-advertisement lives in [candidateFromAd].
        final ad = r.advertisementData;
        // What a Loop actually advertises is unconfirmed, and it decides
        // whether the iOS 18+ picker can find it: log each one once.
        final adName = ad.advName.isNotEmpty ? ad.advName : r.device.platformName;
        if (kPolarLoop.nameMatcher!(adName.toLowerCase()) && loopLogged.add(id)) {
          _pairLog('scan: loop advert name="$adName" '
              'services=${ad.serviceUuids.map((g) => g.str128).toList()} '
              'companies=${ad.manufacturerData.keys.toList()} '
              'serviceData=${ad.serviceData.keys.map((g) => g.str128).toList()} '
              'rssi=${r.rssi} connectable=${ad.connectable}');
        }
        final now = candidateFromAd(
          entries: entries,
          device: r.device,
          serviceUuids: ad.serviceUuids,
          advName: ad.advName,
          platformName: r.device.platformName,
          rssi: r.rssi,
          manufacturerCompanyIds: ad.manufacturerData.keys.toList(),
          serviceDataUuids: ad.serviceData.keys.toList(),
          confirmed: confirmed,
          bandSeen: bandSeen,
          previousLabel: was?.label,
          unfilteredScan: scanFilter.isEmpty,
          hints: hints,
        );
        if (now == null) continue;
        if (candidateChanged(was, now)) changed = true;
        seen[id] = now;
      }
      if (changed) onResults(_ranked(seen));
    });
    // A peripheral already connected to this phone (the vendor's own app still
    // holding a ring, typically) has stopped advertising, so the scan below
    // never hears it. Ask the OS for those directly. iOS only: Android ignores
    // the service filter here and would list every GATT link the phone has.
    // Claimed before the iOS lookup below: it awaits, and a screen dismissed
    // during it must be able to cancel the scan that would follow.
    _scanOwner = owner;
    if (Platform.isIOS) {
      // The OS list includes links THIS app holds, an armed workout sensor
      // among them. Listing it invites a tap whose pair-then-disconnect
      // drops the live link, so ours are skipped.
      final ours = {
        for (final d in FlutterBluePlus.connectedDevices) d.remoteId.str,
      };
      for (final e in systemDeviceQueryOrder(entries)) {
        try {
          for (final d
              in await FlutterBluePlus.systemDevices([Guid(e.service)])) {
            final id = d.remoteId.str;
            if (ours.contains(id)) continue;
            final previous = seen[id];
            seen[id] = candidateFromSystemDevice(
              entries: entries, device: d, queriedEntry: e,
              platformName: d.platformName, bandSeen: bandSeen,
              confirmed: confirmed, previous: previous,
            );
          }
        } catch (err) {
          debugPrint('[hrs] systemDevices(${e.id}) failed: $err');
        }
      }
      if (seen.isNotEmpty) onResults(_ranked(seen));
    }
    if (!identical(_scanOwner, owner)) {
      await sub.cancel();
      return;
    }
    try {
      // CLAIMED BEFORE THE START, not after it. `startScan` flips the radio on
      // partway through its own body and only THEN returns, so an owner set on
      // the line after it leaves a window where the scan is live and
      // [stopScanIfRunning] cannot see whose it is — a screen dismissed in that
      // window held the radio for the full 15 s doing nothing. Claiming it
      // first cannot fail the other way either: `flutter_blue_plus` serialises
      // `startScan`/`stopScan` through one mutex, so a stop issued in the
      // window queues behind this start and takes effect on the way out.
      // (The claim itself is made above, before the iOS lookup.)
      final ads = scanAdFilters(entries);
      await FlutterBluePlus.startScan(
        withServices: scanFilter,
        withMsd: ads.msd,
        withServiceData: ads.serviceData,
        timeout: timeout,
      );
      // The scan's own timeout is what stops it; this waits that out.
      await FlutterBluePlus.isScanning.where((on) => on == false).first;
    } catch (e) {
      // Android reports a missing runtime permission by throwing HERE rather
      // than through the adapter state, so the pre-check above cannot see it.
      final blocker = classifyBleBlocker(error: e);
      if (blocker != null) throw BleUnavailableException(blocker);
      // Anything else (e.g. Android's scan-rate limit) is still a scan that
      // did not run. Swallowing it handed the picker an empty list, which
      // reads as "nothing in range".
      rethrow;
    } finally {
      // Identity-guarded for the same reason `_disarming` is: only the scan
      // that claimed the radio may release the claim.
      if (identical(_scanOwner, owner)) _scanOwner = null;
      await sub.cancel();
    }
    onResults(_ranked(seen));
  }

  /// Whether a re-heard [now] differs from the [was] the picker already has:
  /// signal, label, entry, or the band evidence ([BandCandidate.alsoBand]).
  @visibleForTesting
  static bool candidateChanged(BandCandidate? was, BandCandidate now) =>
      was == null ||
      was.rssi != now.rssi ||
      was.label != now.label ||
      was.entryId != now.entryId ||
      was.alsoBand != now.alsoBand;

  /// The per-advertisement step of the sensor scan: which of [entries] claims
  /// this advertisement, and whether it ALSO belongs to a band
  /// ([BandCandidate.alsoBand], from [bandIdentityOf]: a WHOOP advertises
  /// 0x180D too). Null when no entry claims it.
  ///
  /// [confirmed] (remote id to entry id), [previousLabel], [unfilteredScan]
  /// and [hints] carry the scan's per-peripheral state in and out; the
  /// defaults describe a first, unfiltered sighting.
  ///
  /// A service (a framed band's by its prefix, as [serviceIsEntry]), company
  /// id or service-data UUID that an entry names is its
  /// identity and gets locked in [confirmed] (a peripheral does not swap GATT
  /// identity mid-scan). A name match is only a guess and is
  /// re-tried every advertisement. A name an entry claims on an advertisement
  /// carrying one of THAT entry's hints outranks a plain service match: a
  /// Polar optical sensor advertises 0x180D, which is [kBleHrs]'s own service.
  ///
  /// The label is the ADVERTISED name first, then [previousLabel] (a name that
  /// drops out of a later advertisement keeps the row's label, so the row
  /// under the user's finger does not change), then `platformName` (the OS's
  /// cached one, possibly stale); names go through `cleanDeviceLabel`.
  ///
  /// Unfiltered scan, or one the filter let in on a shared hint alone
  /// ([BandEntry.scanHints]): a result matching nothing is some other
  /// peripheral, not a candidate.
  @visibleForTesting
  static BandCandidate candidateFromSystemDevice({
    required List<BandEntry> entries,
    required BluetoothDevice device,
    required BandEntry queriedEntry,
    required String platformName,
    required BandEvidenceLedger bandSeen,
    Map<String, String>? confirmed,
    BandCandidate? previous,
  }) {
    final id = device.remoteId.str;
    // Query order deliberately prefers HRS to PMD for straps such as H10.
    // Later queries contribute identity evidence, never replace that claim.
    final entryId = confirmed?[id] ?? previous?.entryId ?? queriedEntry.id;
    confirmed?.putIfAbsent(id, () => entryId);
    final candidate = candidateFromAd(entries: entries, device: device,
        serviceUuids: [Guid(queriedEntry.service)], advName: '',
        platformName: platformName, rssi: previous?.rssi,
        previousLabel: previous?.label, bandSeen: bandSeen,
        unfilteredScan: false)!;
    final band = bandSeen.identityFor(id);
    return (device: device, label: candidate.label, rssi: candidate.rssi,
        entryId: entryId,
        alsoBand: band != null && (band.entry.id != entryId || !band.modelCertain)
            ? band : null);
  }

  @visibleForTesting
  static BandCandidate? candidateFromAd({
    required List<BandEntry> entries,
    required BluetoothDevice device,
    required List<Guid> serviceUuids,
    required String advName,
    required String platformName,
    required int? rssi,
    List<int> manufacturerCompanyIds = const <int>[],
    List<Guid> serviceDataUuids = const <Guid>[],
    Map<String, String>? confirmed,
    BandEvidenceLedger? bandSeen,
    String? previousLabel,
    bool unfilteredScan = true,
    Set<Guid> hints = const <Guid>{},
  }) {
    final key = device.remoteId.str;
    final label = cleanDeviceLabel(advName) ??
        previousLabel ??
        cleanDeviceLabel(platformName);
    // NULLABLE ON PURPOSE: `withServices` filters on the SCAN, not on the
    // payload, so an advertisement can match the filter and still arrive with
    // a truncated `serviceUuids`. A fallback returned from in here would be
    // indistinguishable from a real match and the caller would cache a guess.
    String? serviceMatch() {
      for (final g in serviceUuids) {
        for (final e in entries) {
          if (serviceIsEntry(e, g.str128)) return e.id;
        }
      }
      return null;
    }

    String? adMatch() {
      for (final e in entries) {
        if (e.scanCompanyIds.any(manufacturerCompanyIds.contains) ||
            e.scanServiceData.any((u) => serviceDataUuids.contains(Guid(u)))) {
          return e.id;
        }
      }
      return null;
    }

    final scanName = advName.isNotEmpty ? advName : platformName;
    final adUuids = [for (final g in serviceUuids) g.str128];
    String? nameMatch() => hintedNameMatch(
        entries, adUuids, scanName.toLowerCase(),
        requireHint: false);

    final svcMatch = hintedNameMatch(entries, adUuids,
            label?.toLowerCase() ?? '') ??
        serviceMatch() ??
        adMatch();
    if (svcMatch != null) confirmed?[key] = svcMatch;
    final match = confirmed?[key] ?? svcMatch ?? nameMatch();
    // Keep cached OS names separate from real advertisements, and remember
    // disproved guesses so the OS cache cannot resurrect them later.
    final best = (bandSeen ?? BandEvidenceLedger()).observe(key,
      advertisedServiceUuids: adUuids,
      advertisedName: cleanDeviceLabel(advName),
      cachedName: cleanDeviceLabel(platformName),
      serviceDataUuids: [for (final g in serviceDataUuids) g.str128],
    );
    if (match == null &&
        (unfilteredScan || serviceUuids.any(hints.contains))) {
      return null;
    }
    final entryId = match ?? entries.first.id;
    return (
      device: device,
      label: label,
      rssi: rssi,
      entryId: entryId,
      // An entry that IS the band is not "also" a band, unless only the name
      // matched: then the uncertain identity rides along, so nobody reads a
      // WHOOP model off the name-matched entry.
      alsoBand: best != null && (best.entry.id != entryId || !best.modelCertain)
          ? best
          : null,
    );
  }

  /// The OS-level service filter for a scan over [entries]: every entry's
  /// service plus its [BandEntry.scanHints], or none at all when any entry
  /// sets [BandEntry.scanByName]. Both platforms OR the filter's UUIDs.
  @visibleForTesting
  static List<Guid> scanServiceFilter(List<BandEntry> entries) =>
      entries.any((e) => e.scanByName)
          ? const <Guid>[]
          : <Guid>{
              for (final e in entries) ...[
                Guid(e.service),
                for (final h in e.scanHints) Guid(h),
              ],
            }.toList();

  /// The advertisement filters OR'd with [scanServiceFilter]: every entry's
  /// [BandEntry.scanCompanyIds] and [BandEntry.scanServiceData]. Empty when
  /// the service filter is (an unfiltered scan), since any filter at all
  /// would narrow it.
  @visibleForTesting
  static ({List<MsdFilter> msd, List<ServiceDataFilter> serviceData})
      scanAdFilters(List<BandEntry> entries) {
    if (scanServiceFilter(entries).isEmpty) {
      return (msd: const [], serviceData: const []);
    }
    return (
      msd: [
        for (final id in {for (final e in entries) ...e.scanCompanyIds})
          MsdFilter(id),
      ],
      serviceData: [
        for (final u in {for (final e in entries) ...e.scanServiceData})
          ServiceDataFilter(Guid(u)),
      ],
    );
  }

  /// The order [scanForAny]'s connected-device lookup asks the OS in. The
  /// generic Heart Rate entry goes after the specific ones: the lookup matches
  /// on a peripheral's GATT, a Coros exposes 0x180D too, and the first entry
  /// to claim a remote id keeps it.
  ///
  /// Polar PMD goes after generic, not before it. Having the PMD service is
  /// not having PPI: an H10 carries PMD for ECG/accel only, the PMD adapter
  /// ends its session when PPI start is refused, and 0x180D works on every
  /// Polar. A connected, silent Verity Sense lands on generic HR as a result.
  ///
  /// Only a service that fingerprints one board outranks generic: a 128-bit
  /// UUID no other entry uses. A 16-bit custom service (0xfff0 and the like)
  /// or one several boards share (the Nordic UART UUID) says nothing about
  /// what the peripheral is, so a strap carrying one beside 0x180D stays a
  /// heart rate strap.
  @visibleForTesting
  static List<BandEntry> systemDeviceQueryOrder(List<BandEntry> entries) {
    bool generic(BandEntry e) =>
        Guid(e.service) == Guid(kHeartRateServiceUuid);
    bool pmd(BandEntry e) => e.id == kPolarPmd.id;
    bool fingerprint(BandEntry e) =>
        !e.service.toLowerCase().endsWith('-0000-1000-8000-00805f9b34fb') &&
        entries.where((o) => Guid(o.service) == Guid(e.service)).length == 1;
    final specific = entries.where((e) => !generic(e) && !pmd(e));
    return [
      ...specific.where(fingerprint),
      ...entries.where(generic),
      ...specific.where((e) => !fingerprint(e)),
      ...entries.where(pmd),
    ];
  }

  static List<BandCandidate> _ranked(Map<String, BandCandidate> seen) =>
      // Connected-to-the-phone rows (no rssi) first: it is almost always the
      // one the user is holding.
      seen.values.toList()
        ..sort((a, b) => (b.rssi ?? 0).compareTo(a.rssi ?? 0));

  /// Why the phone's own stack cannot scan, or null when it can.
  ///
  /// A deliberate second copy of `BleEngine._detectBlocker`: that one is
  /// private on an engine INSTANCE this file has no reference to and must not
  /// grow one — the point of the sensor link is that it never routes through
  /// the band's engine. The classifier itself ([classifyBleBlocker]) is
  /// shared, which is the half that has to stay in one place.
  static Future<BleBlocker?> _detectBlocker() async {
    try {
      final s = await FlutterBluePlus.adapterState
          .firstWhere((s) => s != BluetoothAdapterState.unknown)
          .timeout(_blockerProbe,
              onTimeout: () => BluetoothAdapterState.unknown);
      return classifyBleBlocker(adapterState: s.name);
    } catch (e) {
      return classifyBleBlocker(error: e);
    }
  }

  /// One sentence saying why a scan should not be STARTED on this phone yet,
  /// or null when it may run. Not an error — a warning the screen shows before
  /// it does something it cannot take back within this app launch.
  ///
  /// THE iOS PROBLEM (ASSUMPTIONS I9), and it is real on this build. Verified
  /// rather than assumed, because the whole question is whether a
  /// `CBCentralManager` already exists by the time anyone reaches the pairing
  /// screen — if one does, this scan changes nothing and the guard is theatre:
  ///
  ///  * `flutter_blue_plus_darwin` creates its central lazily, on the first
  ///    method call that needs one — but `setLogLevel` and `setOptions` return
  ///    BEFORE that init block, so `main()`'s two startup calls do not create
  ///    one. Every other entry point (`getAdapterState`, `startScan`,
  ///    `connect`) passes through it, so the first of those wins.
  ///  * `AppState._initSteps` reaches flutter_blue_plus only under
  ///    `if (isPaired)`.
  ///
  /// So on a phone with no WHOOP paired, no central exists, and starting one
  /// here would make `AccessorySetup.showPicker()` fail with "CBManager is
  /// active with global permissions" for the rest of the process. It is not
  /// permanent — the next launch starts with no central — which is exactly
  /// what the sentence has to say, because the alternative is a WHOOP that
  /// silently cannot be paired and no way to guess why.
  ///
  /// Gated on `provisionedId() == null` and not on "is a band paired": once
  /// ASK has provisioned the WHOOP the picker is not needed again, and a phone
  /// that already has a live session already has a central anyway.
  static Future<String?> scanHeldBackReason() async {
    if (!Platform.isIOS) return null;
    if (!await AccessorySetup.isSupported()) return null;
    try {
      if (await AccessorySetup.provisionedId() != null) return null;
    } catch (_) {
      // ASK not ready: unknown, so hold the scan without claiming "not paired".
      return 'Could not check whether your main band is paired yet, so the '
          'search is on hold. Try again in a moment.';
    }
    return 'If you search now, you will have to restart the app before you can '
        'pair a WHOOP. No WHOOP? Search anyway.';
  }

  // ── pairing: the device row ───────────────────────────────────────────────

  /// The `device.id` to store a peripheral under.
  ///
  /// MINTED, never the BLE remote id: that is a per-app CBPeripheral UUID on
  /// iOS and a rotating RPA on Android, and letting one become the primary key
  /// fragments one sensor into N identities whose rows can never be rejoined.
  /// Never [LocalDb.kPrimaryDeviceId] either — `''` is the primary band,
  /// permanently — which the `${entry.id}-` prefix makes structurally
  /// impossible.
  ///
  /// DERIVED from the remote id rather than random, so re-pairing the same
  /// sensor on the same phone lands back on its own row and its own history
  /// instead of minting a stranger. When the remote id does rotate, the stored
  /// one no longer connects either, so a new row is the truth: we cannot tell
  /// it is the same strap.
  static String mintDeviceId(BandEntry entry, String remoteId) =>
      '${entry.id}-${_fnv1a(remoteId).toRadixString(16).padLeft(8, '0')}';

  /// FNV-1a, 32-bit. `String.hashCode` is deliberately not used: Dart only
  /// promises it is consistent within ONE run, and this value is a primary key
  /// that has to name the same sensor after a restart.
  static int _fnv1a(String s) {
    var h = 0x811c9dc5;
    for (final unit in s.codeUnits) {
      h = (h ^ unit) & 0xffffffff;
      h = (h * 0x01000193) & 0xffffffff;
    }
    return h;
  }

  /// Connect to [device], check it really exposes what [entry] requires, and
  /// write the `device` row that makes it reachable. Returns null on success,
  /// or a user-facing sentence on failure.
  ///
  /// The default pairing step for a notify-class band, which is the whole of
  /// what a heart-rate strap needs: no handshake, no key, no clock. A band
  /// that DOES need a key exchange supplies its own step to the screen and
  /// never calls this.
  ///
  /// [tier] defaults to null and is only worth passing explicitly when a
  /// caller knows better than the entry's own declared signals. Left null, it
  /// is derived from [declaredSignals]: [kBandSourceTier] for a band role
  /// entry (a watch, ring or strap is an optical source, never R-peak),
  /// `'beatToBeat'` for a sensor that declares RR intervals ([kBleHrs],
  /// [kPolarPmd]), null for anything else — same "NULL is a refusal, not a default" rule
  /// `oura_link.dart` states for its own row. A band whose measurement
  /// quality differs from that must say so rather than inherit it — the tier
  /// is what decides precedence between two sources, so a wrong one is a
  /// silent wrong number.
  ///
  /// Nothing is written unless the peripheral passed the characteristic check:
  /// a row pointing at a device that cannot answer is a sensor that appears
  /// paired and never produces a beat.
  ///
  /// Pulled out of [pairNotifySensor] so the derivation itself — the part a
  /// future adapter can get wrong — is reachable by a test that has no
  /// `BluetoothDevice` to connect.
  @visibleForTesting
  static String? deriveTier(String? explicit, String adapterId) =>
      explicit ??
      (declaredSignals(adapterId).isEmpty
          ? null
          : kBandRegistry.firstWhereOrNull((e) => e.id == adapterId)?.role ==
                  DeviceRole.band
              ? kBandSourceTier
              : declaredSignals(adapterId).contains(InputSignal.rrIntervals)
                  ? 'beatToBeat'
                  : null);

  /// Why a connected peripheral that has [entry]'s characteristics is still
  /// not [entry], as a user-facing sentence, or null when nothing says so.
  /// [services] is what discovery found; [pmdFeatures] the PMD control
  /// point's READ value (Polar only).
  ///
  /// A Coros is found by name, and its required characteristic (battery) is
  /// one any watch has: the vendor service is the identity check, compared in
  /// full — its 8-character prefix is the Nordic UART one.
  ///
  /// Having the PMD service is not having PPI: an ECG chest strap carries PMD
  /// and refuses PPI start, so every session would end before a beat. Its own
  /// feature bitmap says so. A reply that is not a feature bitmap is let
  /// through; the session's START check still stands behind it.
  @visibleForTesting
  static String? identityRefusal(
    BandEntry entry, {
    required List<Guid> services,
    List<int>? pmdFeatures,
  }) {
    if (entry.id == kCoros.id && !services.contains(Guid(kCorosService))) {
      return 'That device answered, but it is not a ${entry.label}. Nothing '
          'was saved.';
    }
    if (entry.id == kPolarPmd.id &&
        polarPmdSupportsPpi(pmdFeatures ?? const <int>[]) == false) {
      return 'This Polar sensor does not stream PPI over PMD; pair it as a '
          '${kBleHrs.label} instead. Nothing was saved.';
    }
    return null;
  }

  /// Pairs [entry] on [device]; the decision itself is [pairNotifyDevice].
  /// [earlierBand] is what the scan already knew ([BandCandidate.alsoBand]) and
  /// [confirmation] the user's explicit "pair it as a sensor anyway".
  static Future<PairOutcome> pairNotifySensor(
    BandEntry entry,
    BluetoothDevice device, {
    String? label,
    String? tier,
    BandIdentity? earlierBand,
    PairConfirmation? confirmation,
  }) async {
    final scanEvidence = _scanBandEvidence;
    _pairLog('${entry.id}: connecting to "${device.platformName}"');
    try {
      await device.connect(timeout: _connectTimeout);
    } catch (e) {
      _pairLog('${entry.id}: connect failed: $e');
      return const PairOutcome.failed(
          'That sensor did not answer. It may have gone back to sleep, or it '
          'may already be connected to another phone or app.');
    }
    final io = _DevicePairingIo(entry, device);
    try {
      final outcome = await pairNotifyDevice(
        entry: entry,
        remoteId: device.remoteId.str,
        io: io,
        confirmation: confirmation,
        earlierBand: earlierBand,
        latestBand: () => scanEvidence.identityFor(device.remoteId.str,
            fallback: earlierBand),
        label: label,
        tier: tier,
      );
      _pairLog('${entry.id}: ${outcome.saved ? 'saved' : outcome.isBand != null ? 'refused, it is a band (${outcome.isBand!.id})' : 'failed: ${outcome.error}'}');
      return outcome;
    } catch (e, st) {
      _pairLog('${entry.id}: setup failed: $e\n$st');
      return const PairOutcome.failed('That sensor disconnected before it '
          'could be set up. Nothing was saved.');
    } finally {
      io.close();
      // The pairing connection is not the session. `arm()` opens its own when
      // a workout starts, and holding this one would be a second GATT link
      // nobody asked for.
      try {
        await device.disconnect();
      } catch (_) {/* already gone */}
    }
  }

  /// Forget a paired sensor. Generic over WHICH adapter paired it — this is
  /// the one entry point the UI calls for any non-band row.
  ///
  /// THE PROMISE IS "this removes the source, not the data". The `device` row
  /// goes; every second and beat it wrote keeps its `device_id` in
  /// `decoded_onehz` / `decoded_rr`, so the history stays attributable and a
  /// re-pair of the same sensor ([mintDeviceId] is derived) finds it again.
  ///
  /// Refuses [LocalDb.kPrimaryDeviceId] outright: that row is the band, and
  /// unpairing the band is a different flow with a different promise.
  ///
  /// DISPATCHES ON `adapter_id` BEFORE TOUCHING ANYTHING. Every adapter with
  /// its own dedicated `*Link` class and session needs its own case here —
  /// falling through to the generic branch below disarms the completely
  /// unrelated `instance` (the ble_hrs chest-strap session) instead of the
  /// session that actually owns this device. An Oura or Mi Band row carries a
  /// secret this class knows nothing about — [OuraLink.forgetRing] and
  /// [MiBand234Link.forgetBand] drop the stored key and the row together, and
  /// calling `disarm()` on either here would leave that key behind while
  /// looking like a complete forget. A row whose family this build no longer
  /// supports has no link of its own and falls through to the plain delete.
  static Future<void> forgetDevice(String id) async {
    if (id == LocalDb.kPrimaryDeviceId) {
      debugPrint('[hrs] refusing to forget the primary band from here.');
      return;
    }
    // Before the first await: an arm still reading its row has published no
    // `_armingDeviceId` yet for [ownsSession] to match. See the check in
    // [_arm]. Both the stamp (a forget that began after the arm's snapshot)
    // and the in-flight count (one that began before it and has not deleted
    // the row yet) are needed: the arm's row read can beat either's delete.
    instance._forgottenAt[id] = ++instance._forgets;
    instance._forgetting[id] = (instance._forgetting[id] ?? 0) + 1;
    PolarPmdLink.instance.forgetStarted(id);
    try {
      final row = await LocalDb.deviceRow(id);
      await _forgetDevice(id);
      await AccessorySetup.noteForgotten(
          row?['adapter_id'] as String?, row?['remote_id'] as String?);
    } finally {
      PolarPmdLink.instance.forgetEnded(id);
      final n = (instance._forgetting[id] ?? 1) - 1;
      if (n <= 0) {
        instance._forgetting.remove(id);
      } else {
        instance._forgetting[id] = n;
      }
    }
  }

  /// Whether [id] is being forgotten right now: the session that ends for it
  /// has nothing left to say about the device.
  static bool isForgetting(String id) => instance._forgetting.containsKey(id);

  static Future<void> _forgetDevice(String id) async {
    final row = (await LocalDb.deviceRows())
        .where((r) => r['id'] == id)
        .firstOrNull;
    // THE ASK APPROVAL IS DELIBERATELY LEFT ALONE — do not "fix" this by
    // dropping it here.
    //
    // An ASK-paired sensor keeps its approval after its row goes; the next
    // pairing opens the sheet past it ([AccessorySetup.pickSensor]). Revoking
    // it would be worse. `ASAccessorySession.removeAccessory` does not just withdraw
    // this app's grant: Apple's answer is that it removes the accessory "from
    // the system and for all apps … this call will always remove it from the
    // system", bond included. So forgetting a ring HERE would unpair it from
    // the phone entirely — the Oura app loses it too, nothing in this app can
    // put it back, and until the user re-pairs with the vendor app the ring
    // does not even advertise, which presents as a silent, timeout-less connect
    // that names nothing.
    //
    // "Forget this device in OpenStrap" cannot reasonably mean "unpair it from
    // your phone for every app". The same reasoning already reverted the same
    // call on the picker path (`2068fd4b`) and closed #520; it applies to an
    // explicit forget just as much, because the collateral is identical and the
    // user asked for neither.
    if (row?['adapter_id'] == kOura.id) {
      await OuraLink.forgetRing(id);
      return;
    }
    if (row?['adapter_id'] == kCoros.id) {
      await CorosLink.forget(id);
      return;
    }
    if (row?['adapter_id'] == kGarmin.id) {
      await GarminLink.forget(id);
      return;
    }
    if (row?['adapter_id'] == kUltrahuman.id) {
      await UltrahumanLink.forgetRing(id);
      return;
    }
    if (row?['adapter_id'] == kMiBand234.id) {
      await MiBand234Link.forgetBand(id);
      return;
    }
    if (row?['adapter_id'] == kPebble.id) {
      await PebbleLink.forgetPebble(id);
      return;
    }
    if (row?['adapter_id'] == kPolarLoop.id) {
      await PolarLoopLink.forgetLoop(id);
      return;
    }
    if (row?['adapter_id'] == kColmi.id) {
      await ColmiLink.forgetRing(id);
      return;
    }
    if (row?['adapter_id'] == kHelioStrap.id) {
      await HelioStrapLink.forgetStrap(id);
      return;
    }
    final session = SessionLink.forId(row?['adapter_id'] as String?);
    if (session != null) {
      await session.forget(id);
      return;
    }
    // Before the row goes, not after: a live session would keep writing rows
    // under an id nothing can explain any more. Every live-session link
    // capable of writing under this id gets disarmed, not just this class's
    // own — a Polar row's live sensor is `PolarPmdLink`, not `instance`. GATED
    // ON THE ROW BEING THE ARMED HRS SENSOR for the `instance` branch, not
    // called unconditionally — this fallback used to run for ANY adapter
    // without its own branch above, which would tear down a live chest-strap
    // session while forgetting an unrelated device (e.g. a Colmi ring paired
    // alongside one). AND ON THE ARMED SESSION BEING THIS ROW'S: two straps of
    // the same family can both be paired (each remote id mints its own row),
    // and only one is armed at a time — forgetting the old strap must
    // not drop the new one's live session mid-workout.
    // "This row's" covers an arm still connecting for it, not only a
    // published session — see [ownsSession].
    if (row?['adapter_id'] == kPolarPmd.id) {
      if (PolarPmdLink.instance.ownsSession(id)) {
        await PolarPmdLink.instance.disarm();
      }
    } else if (row?['adapter_id'] == kBleHrsAdapter.id) {
      if (instance.ownsSession(id)) await instance.disarm();
    }
    await LocalDb.deleteDevice(id);
  }

  /// Connect to the paired sensor and start logging.
  /// No-op (returns false) when nothing is paired — this is opt-in hardware.
  ///
  /// Never scans: it connects straight to the stored remote id, so arming a
  /// workout cannot contend with the band's scan.
  ///
  /// WHAT IS ACTUALLY GUARANTEED — and every caller fires this `unawaited`,
  /// while the body awaits a database read, a 12 s connect and service
  /// discovery before it publishes anything:
  ///
  ///  * TWO CONCURRENT CALLS ARE ONE ATTEMPT, and get the same future. A
  ///    second call used to sail past the `_armed` check while the first was
  ///    still connecting and overwrite `_device`, `_link` and `_host` — the
  ///    first one's session then ran forever with nothing holding it.
  ///  * A CALL DURING A TEARDOWN WAITS IT OUT AND THEN ARMS. `_armed` stays
  ///    TRUE through every await in [disarm] — `_host.stop()`'s final flush,
  ///    the subscription cancel, the disconnect — so a call landing in that
  ///    window used to hit the `_armed` fast path, answer "already armed" and
  ///    start nothing; the teardown then finished underneath it, leaving no
  ///    session, no error, and a caller holding `true` with no reason to
  ///    retry. Ordinary sequence — stop a workout, start another inside the
  ///    same second. It waits out a teardown that FAILS too: only "it is
  ///    over" matters here, and [_disarm]'s `finally` leaves "not armed" true
  ///    whichever way it ended.
  ///  * AN ATTEMPT A [disarm] CANCELLED IS NEVER HANDED OUT AGAIN, because
  ///    `disarm` clears `_arming`. So `arm() → disarm() → arm()` inside one
  ///    connect window gives the LAST call a fresh attempt that can still
  ///    succeed. It used to be handed the first call's future, which the
  ///    disarm had already doomed: both callers got `false`, nothing was
  ///    armed, and the second call had never even tried. The same reason
  ///    [_arm]'s failure paths are generation-aware — a cancelled attempt
  ///    that called the full [disarm] on its way out would cancel the fresh
  ///    one instead.
  ///
  /// WHAT IS NOT GUARANTEED is that the answer is `true`. A cancelled or
  /// failed attempt answers `false` — never a half-armed state, and never a
  /// throw — and the caller retries or does not.
  ///
  /// Setting `_armed = false` at the top of [disarm] would NOT fix any of it.
  /// That only moves the race: the arm would then start a fresh session and
  /// the disarm still running behind it would tear that one down instead.
  Future<bool> arm() {
    final teardown = _disarming;
    // Identity of the returned future is deliberately not preserved across a
    // teardown — there is nothing yet to be identical to — but the no-teardown
    // path below still hands back the same `_arming` to every caller, which is
    // what dedupes the ordinary double-arm.
    if (teardown != null) return _armAfter(teardown);
    if (_armed) return Future.value(true);
    final existing = _arming;
    if (existing != null) return existing;
    late final Future<bool> mine;
    // Identity-guarded on the way out for the same reason `_disarming` and
    // `_scanOwner` are: a [disarm] may have cleared this slot and a LATER arm
    // filled it, and a cancelled attempt completing must not null out the
    // live one's memo.
    mine = _arm().whenComplete(() {
      if (identical(_arming, mine)) {
        _arming = null;
        _armingDeviceId = null;
      }
    });
    return _arming = mine;
  }

  /// Arm once [teardown] is over, whether it succeeded or THREW. Its error
  /// belongs to whoever called that [disarm] — the rule `_disarmAfter`
  /// already follows — and letting it through here would break this chain:
  /// `arm()` would never run and a caller that only asked to be armed would
  /// get a thrown future instead of `false`.
  Future<bool> _armAfter(Future<void> teardown) async {
    final disarmsAtStart = _disarms;
    try {
      await teardown;
    } catch (_) {/* the disarm caller's error, not ours */}
    // A [disarm] asked for after this arm wins: the workout may be gone.
    if (_disarms != disarmsAtStart) return false;
    return arm();
  }

  /// The in-flight [arm], or null — cleared by [disarm], which is what makes a
  /// cancelled attempt un-reusable. See [arm].
  Future<bool>? _arming;

  /// The row id the in-flight [arm] read, from the moment it reads the row
  /// until it publishes or fails — the window where [deviceId] is still null.
  /// Cleared with `_arming`. See [ownsSession].
  String? _armingDeviceId;

  /// The sensor whose connect just failed, so the next [arm] tries another
  /// paired one first. Cleared by [disarm]: a new workout starts at the newest.
  String? _failedId;

  /// The in-flight [disarm] chain, or null when nothing is being torn down.
  /// [arm] waits on it; see its doc for what goes wrong otherwise.
  Future<void>? _disarming;

  /// How many times [disarm] has run. An [arm] whose count moved under it has
  /// been cancelled and must not publish — see the check in [_arm].
  int _disarms = 0;

  /// Bumped by every [forgetDevice]; [_forgottenAt] keeps the count at which
  /// each id was last forgotten. Ids are derived ([mintDeviceId]), so a
  /// re-pair reuses one — compared by count, not by membership.
  int _forgets = 0;
  final Map<String, int> _forgottenAt = {};
  final Map<String, int> _forgetting = {};

  /// Test barrier at the row-read boundary of [_arm].
  @visibleForTesting
  Future<void> Function()? afterRowReadForTest;

  Future<bool> _arm() async {
    final disarmsAtStart = _disarms;
    final forgetsAtStart = _forgets;
    // A sensor armed before a "delete everything" never writes after it, even
    // if the disarm the reset sent did not reach this attempt.
    final resetGen = ResetGate.generation;
    // Rule R6: a sensor whose flag is off is never armed, so nothing it
    // reads reaches a live trace, a workout's score or the day.
    if (!await wearableEnabled(kBleHrsAdapter.id)) return false;
    final row = await nextSensorRow(kBleHrsAdapter.id, failed: _failedId);
    await afterRowReadForTest?.call();
    if (row == null) return false;
    final deviceId = row['id'] as String?;
    final remoteId = row['remote_id'] as String?;
    if (deviceId == null || remoteId == null || remoteId.isEmpty) return false;
    if (deviceId == LocalDb.kPrimaryDeviceId) {
      // The primary band's id, permanently. A sensor writing under it would
      // interleave its seconds with the band's in one REPLACE-keyed table.
      debugPrint('[hrs] refusing to arm: the sensor row claims the primary '
          'device id — re-pair it with a minted id.');
      return false;
    }
    // A forget of this row that started after this attempt did ran its
    // [ownsSession] check before `_armingDeviceId` below existed, so it did
    // not disarm us, and the row read above may have beaten its delete.
    if ((_forgottenAt[deviceId] ?? 0) > forgetsAtStart ||
        (_forgetting[deviceId] ?? 0) > 0) {
      return false;
    }
    // Only while this attempt is still the live one: a cancelled attempt
    // must not re-label the slot a [disarm] just cleared.
    if (_disarms == disarmsAtStart) _armingDeviceId = deviceId;
    // Declared OUT here so the catch can reach it: `_device` is not a
    // substitute, because the whole point of the cleanup below is the case
    // where a [disarm] has already nulled it (or a fresher arm has replaced
    // it) and only this frame still knows which peripheral it opened.
    final device = BluetoothDevice.fromId(remoteId);
    try {
      _device = device;
      // A cap on concurrent SECONDARY links (never the band's own connect —
      // see ble_state.dart's kMaxConcurrentSecondaryLinks doc). Acquired
      // before connect, released only when the link tears down in [disarm]
      // — a live GATT connection is the resource being capped, not the act
      // of opening one.
      await acquireSecondaryLinkSlot();
      if (_disarms != disarmsAtStart) {
        // Disarmed while queued for a slot — release it and bail without
        // ever connecting.
        releaseSecondaryLinkSlot();
        return false;
      }
      _holdsSecondaryLinkSlot = true;
      await device.connect(timeout: const Duration(seconds: 12));
      // Connect, bond, MTU and discovery are HOST work and stay on this side
      // of the seam. The adapter is handed the result and nothing else.
      final services = await device.discoverServices();
      // A `disarm()` that landed WHILE this was connecting has already torn
      // the session down — it nulls `_device`. Publishing on top of it would
      // set `_armed = true` over no device, so every later `arm()` would
      // short-circuit on `_armed`: the sensor stays dead for the rest of the
      // process. Reachable by the most ordinary thing a user does — start a
      // workout and stop it inside twelve seconds.
      if (_disarms != disarmsAtStart) {
        debugPrint('[hrs] arm abandoned: it was disarmed while connecting.');
        await _disconnectAbandoned(device);
        return false;
      }
      final link = GattBandLink(
        entry: kBleHrsAdapter.entry,
        services: services,
        onLog: (m) => debugPrint('[hrs] $m'),
      );
      _link = link;
      final missing =
          link.missingCharacteristics(kBleHrsAdapter.entry.requiredCharacteristics);
      if (missing.isNotEmpty) {
        debugPrint('[hrs] ${kBleHrsAdapter.label}: missing required '
            'characteristic(s) ${missing.map((u) => u.substring(0, 8)).join(", ")}.');
        await _teardownFailed(deviceId);
        return false;
      }
      final host = BandHost(
        resetGeneration: resetGen,
        adapter: kBleHrsAdapter,
        deviceId: deviceId,
        onLog: (m) => debugPrint('[hrs] $m'),
      );
      _host = host;
      host.reading.addListener(() => _reading.value = host.reading.value);
      // A SESSION THAT ENDS ON ITS OWN MUST STILL RELEASE. `BandHost.run`
      // completes when the adapter's stream ends OR errors — it turns an
      // adapter error into normal completion and cancels only its own flush
      // timer. Nothing else noticed: `_armed` stayed true and the
      // secondary-link slot stayed held for the life of the process, so the
      // strap could never be armed again and one of two slots was gone.
      //
      // Gated on the disarm counter, not on `_host == host`: when it is
      // `disarm()` ITSELF that ended the run (via `_host.stop()`), `_host` is
      // still this host — disarm nulls it only after that await returns — so
      // an identity check would re-enter disarm from inside its own teardown.
      // The counter has already moved by then, because `disarm` increments it
      // synchronously. A host left over from an earlier arm generation is
      // excluded by the same test.
      unawaited(host.run(link).whenComplete(() {
        if (_disarms != disarmsAtStart) return;
        debugPrint('[hrs] session ended on its own — releasing the link.');
        unawaited(disarm());
      }));
      // A sensor that walks out of range mid-session ends the log there rather
      // than leaving the link claiming to be armed when it is gone.
      _connSub = device.connectionState.listen((s) {
        if (s == BluetoothConnectionState.disconnected) unawaited(disarm());
      });
      _armed = true;
      // "Live, nothing yet" — a distinct state from "no sensor", and the one
      // a surface shows for the seconds a strap spends finding a signal.
      _reading.value = const HrsReading();
      return true;
    } catch (e) {
      // GENERATION-AWARE, and it has to be. A [disarm] that landed while this
      // attempt was connecting has ALREADY torn the shared state down, and a
      // fresher [arm] may own it by now: calling the full [disarm] here would
      // increment `_disarms` and cancel THAT one, which is how
      // `arm() → disarm() → arm()` inside one connect window ended with
      // nothing armed even once the memo was fixed. Ours to clean up is only
      // the connection nobody else has a reference to.
      if (_disarms != disarmsAtStart) {
        debugPrint('[hrs] arm failed after it was already disarmed: $e');
        await _disconnectAbandoned(device);
      } else {
        await _teardownFailed(deviceId);
      }
      return false;
    }
  }

  /// Tear down after a failed [_arm], swallowing the teardown's own failure.
  ///
  /// [_arm] is already answering `false`; a flush that threw on the way out
  /// must not turn that into a THROWN `arm()`, which — with every caller
  /// firing it `unawaited` — would land as an unhandled async error while the
  /// caller still never learns it is not armed. [_disarm]'s `finally` leaves
  /// "not armed" true either way, which is what makes swallowing it safe.
  Future<void> _teardownQuietly() async {
    try {
      await disarm();
    } catch (e) {
      debugPrint('[hrs] teardown after a failed arm threw: $e');
    }
  }

  /// [_teardownQuietly] for an attempt on [id] that did not connect. The id is
  /// set after [disarm]'s synchronous part has cleared it, and before the
  /// first await, so an [arm] waiting on this teardown already sees it.
  Future<void> _teardownFailed(String id) {
    final done = _teardownQuietly();
    _failedId = id;
    return done;
  }

  /// Disconnect [device] on behalf of an arm generation that has been
  /// cancelled — but only when no NEWER one has claimed the radio.
  ///
  /// A cancelled arm usually has nothing left to close: the [disarm] that
  /// cancelled it disconnects whatever `_device` held, which is this same
  /// peripheral. It has something to close when its own `connect()` landed
  /// AFTER that disconnect — nobody else holds a reference to it, so skipping
  /// this would leak a live GATT connection for the life of the process.
  ///
  /// What it must NOT do is disconnect a peripheral a LATER [arm] has since
  /// connected. `BluetoothDevice.fromId` mints a fresh object per call and
  /// `flutter_blue_plus` connections are per PERIPHERAL, not per object, so a
  /// blind disconnect here kills that session — and the strap it kills is the
  /// one the user just asked for. `_device` identity is the discriminator:
  /// null means nobody owns the radio, a different object means someone
  /// newer does.
  ///
  /// [identical], NOT `==`: `BluetoothDevice.==` compares remote ids, and both
  /// generations connect to the SAME sensor, so `==` reads every generation as
  /// the current one and this guard would never fire.
  Future<void> _disconnectAbandoned(BluetoothDevice device) async {
    if (_device != null && !identical(_device, device)) return;
    try {
      await device.disconnect();
    } catch (_) {/* already gone */}
  }

  /// Stop logging, flush the tail and drop the link. Safe to call when not
  /// armed. AWAIT it before a finish screen reads the session back — an
  /// unawaited stop is how the last buffered batch goes missing.
  ///
  /// SERIALISED against itself and against [arm]. Two teardowns in flight at
  /// once each called `_host.stop()` on the same host and could land a
  /// `disconnect()` on the peripheral a later [arm] had just reconnected.
  Future<void> disarm() {
    // Synchronous, before anything is awaited and before the chain below:
    // `_arm` reads this counter to notice it has been cancelled mid-connect,
    // and an increment deferred behind a queued future would let an in-flight
    // arm publish a session on top of this teardown.
    _disarms++;
    // AND THE MEMO GOES WITH IT. The attempt that future belongs to has just
    // been cancelled by the counter above — it can only answer `false` now —
    // so leaving it in place would hand it to the next [arm] as if it were a
    // live attempt. `arm()` identity-guards its own clear, so this cannot
    // strand a LATER attempt's memo.
    _arming = null;
    _armingDeviceId = null;
    _failedId = null;
    final prev = _disarming;
    late final Future<void> mine;
    mine = _disarmAfter(prev).whenComplete(() {
      // Only the LAST teardown clears the gate; an earlier link in the chain
      // completing must not tell `arm()` the queue is empty.
      if (identical(_disarming, mine)) _disarming = null;
    });
    return _disarming = mine;
  }

  /// [prev] is awaited but its failure is SWALLOWED — it belongs to whoever
  /// called that disarm, and one teardown that threw must not wedge the chain
  /// (the same reason `withScanLock` swallows its body's error).
  Future<void> _disarmAfter(Future<void>? prev) async {
    if (prev != null) {
      try {
        await prev;
      } catch (_) {/* the previous caller's error, not ours */}
    }
    await _disarm();
  }

  /// A FAILED TEARDOWN STILL LEAVES "NOT ARMED" TRUE — that is what the
  /// `finally` is for, and it is not theoretical: `_host.stop()` awaits
  /// `_commit(all: true)`, a database write, and a throw there used to skip
  /// every line below it. `_armed` stayed TRUE over a dead session, so the
  /// next [arm] answered "already armed" and started nothing; the
  /// secondary-link slot stayed held for the life of the process; and the
  /// last reading stayed on screen. The error still propagates — a caller
  /// that awaited a flush before reading the session back must learn it
  /// failed — it just no longer takes the state with it.
  Future<void> _disarm() async {
    final d = _device;
    try {
      // Before the host's run subscription is cancelled: an adapter's
      // `finally` can still write on the way out, and that write must not
      // reach the radio.
      _link?.close();
      failTeardownForTest?.call();
      await _host?.stop();
    } finally {
      // Cancelled here, unconditionally, and BEFORE the disconnect below —
      // not chained after `_host?.stop()` inside the `try`. A throw there
      // used to skip this line entirely: the reference was nulled but the
      // subscription stayed live, so `d.disconnect()` a few lines down could
      // still fire this listener's own `disarm()` call — un-generation-gated,
      // able to tear down whatever session started in the meantime.
      await _connSub?.cancel();
      _link = null;
      _host = null;
      _connSub = null;
      _device = null;
      _armed = false;
      // The link tears down here, not at the connect call site — see
      // acquireSecondaryLinkSlot's doc comment for why the two are split.
      if (_holdsSecondaryLinkSlot) {
        _holdsSecondaryLinkSlot = false;
        releaseSecondaryLinkSlot();
      }
      // Null, not the last reading: a number left on screen after the link
      // died is the one lie this surface can tell.
      _reading.value = null;
      // In the `finally` too, and captured before it: a peripheral left
      // connected because the flush threw is a leaked GATT link, and the
      // throw is exactly when nobody is coming back for it.
      if (d != null) {
        try {
          await d.disconnect();
        } catch (_) {/* already gone */}
      }
    }
  }

  /// Forced failure inside [_disarm]'s body, for the test that proves a
  /// teardown which throws still leaves the sensor cleanly NOT armed. The real
  /// thrower is `BandHost.stop()` → `_commit(all: true)` → a `sqflite` write,
  /// which no test can make fail on demand without a fake host — and a fake
  /// host would prove the fake, not this `finally`.
  @visibleForTesting
  static void Function()? failTeardownForTest;

  /// Feed raw notification bytes as if a sensor with [deviceId] were armed,
  /// and write them. The only way in: the real entry point is a BLE
  /// notification and `flutter_blue_plus` has no simulator path, so without
  /// this seam nothing below the parser could be exercised at all.
  ///
  /// It replays through the SAME [BandHost] the radio drives, over a
  /// [ReplayBandLink]. A test seam that skipped the host would prove the
  /// wrong thing.
  @visibleForTesting
  Future<void> ingestForTest(
    String deviceId,
    List<(int, List<int>)> arrivals,
  ) async {
    final host = BandHost(
      adapter: kBleHrsAdapter,
      deviceId: deviceId,
      onLog: (m) => debugPrint('[hrs] $m'),
    );
    // As `_arm` does, and for a reason a test can see: [deviceId] is how a
    // consumer of [reading] attributes a beat, so a seam that left it null
    // would prove the parser and nothing about attribution.
    _host = host;
    final link = ReplayBandLink();
    final done = host.run(link);
    for (final (sec, value) in arrivals) {
      link.feed(kHeartRateMeasurementUuid, value, atSec: sec);
    }
    // Close, then wait for `run()` to actually finish, rather than guessing at
    // a delay: the adapter's `await for` is asynchronous and a flush racing it
    // would silently drop the tail.
    await link.close();
    await done;
    // Captured BEFORE stop(), which clears the host's own reading: a real
    // session leaves its last beat on screen until disarm() is called, and
    // ingestForTest has to leave the same thing true for a test to observe.
    _reading.value = host.reading.value;
    await host.stop();
    _host = null;
  }
}

/// [PairingIo] over a connected [BluetoothDevice] and [LocalDb]. Holds the GATT
/// link discovery builds so the PMD read and the bond write reuse it.
class _DevicePairingIo implements PairingIo {
  _DevicePairingIo(this.entry, this.device);
  final BandEntry entry;
  final BluetoothDevice device;
  GattBandLink? _link;

  @override
  Future<List<DiscoveredService>> discoverServices() async {
    final services = await device.discoverServices();
    _link = GattBandLink(
      entry: entry,
      services: services,
      onLog: _pairLog,
    );
    _pairLog('${entry.id}: discovered ${services.length} services: '
        '${[for (final s in services) '${s.uuid.str128}[${[for (final c in s.characteristics) '${c.uuid.str128}:${c.properties.read ? 'r' : ''}${c.properties.write ? 'w' : ''}${c.properties.writeWithoutResponse ? 'x' : ''}${c.properties.notify ? 'n' : ''}${c.properties.indicate ? 'i' : ''}'].join(',')}]'].join(' ')}');
    return [
      for (final s in services)
        DiscoveredService(s.uuid.str128,
            [for (final c in s.characteristics) c.uuid.str128]),
    ];
  }

  @override
  Future<List<int>?> readPmdFeatures() async =>
      _link?.read(kPolarPmdControlChar);

  // Some notify-class bands (Pebble) gate everything past this point on
  // OS-level bonding, triggered by a write here rather than by an app-layer
  // key — see `BandEntry.bondTriggerCharacteristic`.
  @override
  Future<bool> triggerBond() async {
    final ok = await _link?.write(entry.bondTriggerCharacteristic!,
            entry.bondTriggerValue) ??
        false;
    _pairLog('${entry.id}: bond-trigger write ${ok ? 'accepted' : 'refused'}');
    return ok;
  }

  @override
  Future<void> persist(PairedDevice d) async {
    await LocalDb.upsertDevice(
      id: d.id,
      adapterId: d.adapterId,
      remoteId: d.remoteId,
      label: d.label,
      tier: d.tier,
    );
    if (kWorkoutArmedSensors.contains(d.adapterId)) {
      await noteSensorPaired(d.id, d.adapterId);
    }
    await adoptPairedWearable(d.id, d.adapterId);
  }

  void close() => _link?.close();
}

/// A pairing line, to the console and to the sync log the issue report ships.
void _pairLog(String m) {
  debugPrint('[hrs] pair: $m');
  unawaited(FileLog.write('[hrs] pair: $m'));
}

bool _hasCharacteristic(List<DiscoveredService> services, String required) {
  final want = required.substring(0, 8).toLowerCase();
  return services.any((s) =>
      s.characteristics.any((c) => normalizeGattUuid(c).startsWith(want)));
}

/// The real pairing decision [HrsLink.pairNotifySensor] delegates to, after it
/// has connected: discovery, persistence and the two device writes/reads come
/// through [io] so no Bluetooth is needed.
///
/// Order: discover (a throw gives a failed outcome), band cross-check
/// (it needs only the services, so a band missing a characteristic still
/// gets the band choice), required characteristics, Garmin multi-link check,
/// own-identity check (Coros, Polar PPI), bond trigger, THEN persist. Nothing is written or persisted on
/// any refusal.
///
/// The band cross-check: the band is whatever GATT shows
/// ([bandIdentityFromGatt]), else [earlierBand] (advertisement, company id or
/// name evidence: standard-only discovery cannot erase it). It refuses with
/// [PairOutcome.band] unless it is [entry] itself or [confirmation] names this
/// [remoteId] AND that band entry.
Future<PairOutcome> pairNotifyDevice({
  required BandEntry entry,
  required String remoteId,
  required PairingIo io,
  PairConfirmation? confirmation,
  BandIdentity? earlierBand,
  BandIdentity? Function()? latestBand,
  String? label,
  String? tier,
}) async {
  final List<DiscoveredService> services;
  try {
    services = await io.discoverServices();
  } catch (_) {
    return const PairOutcome.failed('That sensor disconnected before it '
        'could be set up. Nothing was saved.');
  }
  final gattBand = bandIdentityFromGatt([for (final s in services) s.uuid]);
  BandIdentity? currentEvidence() => latestBand != null ? latestBand() : earlierBand;
  PairOutcome? bandRefusal() {
    final evidence = currentEvidence();
    final band = gattBand ?? evidence?.entry;
    if (band == null || band.id == entry.id) return null;
    if (confirmation?.remoteId == remoteId && confirmation?.bandEntryId == band.id) return null;
    return PairOutcome.band(band,
        modelCertain: gattBand != null || evidence?.modelCertain != false);
  }
  final initialRefusal = bandRefusal();
  if (initialRefusal != null) return initialRefusal;
  final missing = [
    for (final u in entry.requiredCharacteristics)
      if (!_hasCharacteristic(services, u)) u,
  ];
  if (missing.isNotEmpty) {
    return PairOutcome.failed('That device answered, but it does not expose '
        'the ${entry.label} data this needs '
        '(missing ${missing.map((u) => u.substring(0, 8)).join(", ")}). '
        'Nothing was saved.');
  }
  // A Garmin watch's data characteristic varies, so the generic list cannot
  // name it; its own check stands in.
  if (entry.id == kGarmin.id) {
    final ml = [
      for (final s in services)
        if (normalizeGattUuid(s.uuid) == normalizeGattUuid(kGarminService))
          for (final c in s.characteristics) normalizeGattUuid(c),
    ];
    if (garminMlPair(ml) == null) {
      return PairOutcome.failed('That device answered, but it does not expose '
          'the ${entry.label} data this needs. Nothing was saved.');
    }
  }
  final refusal = HrsLink.identityRefusal(
    entry,
    services: [for (final s in services) Guid(s.uuid)],
    pmdFeatures: entry.id == kPolarPmd.id ? await io.readPmdFeatures() : null,
  );
  if (refusal != null) return PairOutcome.failed(refusal);
  if (entry.bondTriggerCharacteristic != null && !await io.triggerBond()) {
    return const PairOutcome.failed('That device did not accept Bluetooth '
        'pairing. Nothing was saved.');
  }
  // Pending platform lookups may finish even after scan shutdown times out.
  final finalRefusal = bandRefusal();
  if (finalRefusal != null) return finalRefusal;
  final band = gattBand ?? currentEvidence()?.entry;
  final confirmedBand = band != null && band.id != entry.id;
  try {
    await io.persist((
      id: HrsLink.mintDeviceId(entry, remoteId),
      adapterId: entry.id,
      remoteId: remoteId,
      label: label,
      // A band the user kept as a plain sensor is still a wrist (or finger)
      // optical source: deriveTier would rank it beat-to-beat off the
      // heart-rate adapter's declared signals, above the band tier, on the
      // R-peak rung and first for live heart rate.
      tier: confirmedBand ? kBandSourceTier : HrsLink.deriveTier(tier, entry.id),
    ));
  } catch (_) {
    return const PairOutcome.failed(
        'That sensor could not be saved. Nothing was saved.');
  }
  return const PairOutcome.saved();
}
