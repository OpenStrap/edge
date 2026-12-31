import 'dart:async';
// The standard Bluetooth heart-rate sensor path: 0x2A37 in, `decoded_onehz` /
// `decoded_rr` out.
//
// THE DECODE ITSELF (`parseHeartRateMeasurement`) IS NOT PINNED HERE — it is
// pure protocol and its own tests live with it in the protocol package. This
// file is the WRITE half: given already-decoded bytes, do they land in the
// substrate correctly attributed. Still EXPERIMENTAL (ASSUMPTIONS R6) —
// nobody on this project owns a strap and `flutter_blue_plus` has no
// simulator path, so this proves the write is correct, not that any real
// strap sends these exact bytes.

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' show Guid;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/ble/ble_state.dart'
    show acquireSecondaryLinkSlot, releaseSecondaryLinkSlot;
import 'package:openstrap_edge/ble/hrs_link.dart';
import 'package:openstrap_edge/ble/polar_pmd_link.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart'
    show noteSensorPaired, wearableEnabledCursor;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/sync/paired_device.dart' show kBandSourceTier;

/// Frames as the three common flag shapes put them on the wire.
///
/// The RR-Interval flag (bit 4) is OPTIONAL in the spec, and [bpmOnly] is the
/// case that matters most: plenty of optical armbands never set it, and the
/// parser has to degrade to "HR, no beats" rather than assume beats are there.
const List<int> kBpmOnly = <int>[0x00, 61]; // flags 0x00 — RR bit CLEAR
const List<int> kBpmOnlyWithContact = <int>[0x06, 61]; // contact reported
const List<int> kHrWithTwoRr = <int>[
  0x16, // uint8 HR + contact supported/detected + RR present
  120,
  0xF4, 0x01, // 500 ticks = 488 ms
  0x00, 0x02, // 512 ticks = 500 ms
];

void main() {
  group('substrate write', () {
    const deviceId = 'hrs-0a1b2c3d';

    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      await LocalDb.close();
      LocalDb.dbName = 'hrs_link_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    });

    tearDown(() async => LocalDb.close());

    test('HR and beats land in the real substrate, attributed', () async {
      await HrsLink.instance.ingestForTest(deviceId, const [
        (1_800_000_000, kHrWithTwoRr),
        (1_800_000_001, kBpmOnly),
      ]);

      final db = await LocalDb.instance;
      final onehz = await db.query('decoded_onehz', orderBy: 'ts_ms');
      expect(onehz, hasLength(2));
      expect(onehz.first['device_id'], deviceId);
      expect(onehz.first['device_id'], isNot(LocalDb.kPrimaryDeviceId));
      expect(onehz.first['ts_ms'], 1_800_000_000 * 1000);
      expect(onehz.first['rec_ts'], 1_800_000_000);
      expect(onehz.first['hr'], 120);
      expect(onehz.first['source'], 'ble_hrs');
      expect(onehz.first['device_family'], 'ble_hrs');
      // A strap has no accelerometer, no optical block and no thermistor.
      // Absent is NULL — never a measurement of zero.
      for (final c in ['ax', 'ay', 'az', 'spo2_red_raw', 'skin_temp_raw']) {
        expect(onehz.first[c], isNull, reason: c);
      }
      // The RR-bit-clear second is still a heart rate.
      expect(onehz.last['hr'], 61);

      final rr = await db.query('decoded_rr', orderBy: 'ts_ms, beat_index');
      expect(rr, hasLength(2), reason: 'only the first second carried beats');
      expect(rr.map((r) => r['rr_ms']), [488, 500]);
      expect(rr.map((r) => r['beat_index']), [0, 1]);
      expect(rr.first['device_id'], deviceId);
      expect(rr.first['source'], 'ble_hrs');
      // Each beat keeps its own time: the strap has no clock, but its beats
      // are contiguous, so they chain off one another exactly (488 ms apart
      // here), anchored mid-arrival-second when a chain starts.
      expect(rr.map((r) => r['beat_ts_ms']),
          [1_800_000_000_000, 1_800_000_000_500]);
      expect(rr.first['rr_ts_ms'], 1_800_000_000 * 1000,
          reason: 'the arrival second, which is all the anchor there is');
    });

    test('two notifications in one second do not evict each other', () async {
      // The failure this prevents: writing the second twice restarts
      // `beat_index` at 0 and REPLACE deletes the beats already stored.
      await HrsLink.instance.ingestForTest(deviceId, const [
        (1_800_000_000, kHrWithTwoRr),
        (1_800_000_000, kHrWithTwoRr),
      ]);
      final db = await LocalDb.instance;
      expect(await db.query('decoded_onehz'), hasLength(1));
      final rr = await db.query('decoded_rr', orderBy: 'beat_index');
      expect(rr.map((r) => r['beat_index']), [0, 1, 2, 3]);
    });

    test('an off-chest reading is refused, not stored as a low HR', () async {
      await HrsLink.instance.ingestForTest(deviceId, const [
        (1_800_000_000, <int>[0x04, 45]), // contact bits 0b10 = no contact
      ]);
      final db = await LocalDb.instance;
      expect(await db.query('decoded_onehz'), isEmpty);
    });

    test('the band-only readers cannot see a strap row', () async {
      await HrsLink.instance.ingestForTest(deviceId, const [
        (1_800_000_000, kHrWithTwoRr),
      ]);
      final db = await LocalDb.instance;
      final banded = await db.rawQuery(
        'SELECT COUNT(*) c FROM decoded_onehz WHERE source IS NULL',
      );
      expect(banded.first['c'], 0,
          reason: 'every derive/export read filters `source IS NULL`');
    });

    test('the primary device id is refused outright', () async {
      // `''` is the primary band, permanently (ASSUMPTIONS A1). A sensor
      // writing under it would interleave with the band's own seconds in a
      // REPLACE-keyed table, unrecoverably.
      await LocalDb.upsertDevice(
        adapterId: kBleHrs.id,
        remoteId: 'AA:BB:CC:DD:EE:FF',
      );
      expect(await HrsLink.instance.arm(), isFalse);
    });

    test('nothing paired means nothing armed', () async {
      expect(await HrsLink.instance.arm(), isFalse);
      expect(await HrsLink.pairedSensorRow(), isNull);
    });

    test('forgetting a Polar row deletes it without touching HrsLink',
        () async {
      // The dispatch bug this pins: `forgetDevice`'s non-Oura branch used to
      // call `instance.disarm()` (HrsLink's own) unconditionally, which is a
      // no-op for a row a different link owns. Routing on `adapter_id` must
      // reach a `kPolarPmd` row the same way it already reaches an Oura one,
      // and still leave HrsLink itself untouched (unarmed, as it started).
      await LocalDb.upsertDevice(
        id: 'polar_pmd-11:22:33:44:55:66',
        adapterId: kPolarPmd.id,
        remoteId: '11:22:33:44:55:66',
      );
      await HrsLink.forgetDevice('polar_pmd-11:22:33:44:55:66');
      final rows = await LocalDb.deviceRows();
      expect(rows.where((r) => r['adapter_id'] == kPolarPmd.id), isEmpty);
      expect(HrsLink.instance.deviceId, isNull);
    });

    test('two arms in flight are ONE arm', () async {
      // Every caller fires this `unawaited`, and the body awaits a database
      // read, a 12 s connect and discovery before it publishes anything. A
      // second call used to walk straight past the `_armed` check and overwrite
      // the first one's `_device`, `_link`, `_runSub` and `_flushTimer` — the
      // originals then ran on with nothing holding them. Same future, one
      // attempt.
      final a = HrsLink.instance.arm();
      final b = HrsLink.instance.arm();
      expect(identical(a, b), isTrue);
      expect(await a, isFalse);
      expect(await b, isFalse);
      // And the memo clears, so a later arm is a real attempt again.
      expect(identical(HrsLink.instance.arm(), a), isFalse);
    });

    test(
        'forgetting a row whose family this build no longer has deletes it '
        'and leaves this strap session alone', () async {
      // A device paired under a family later removed from the registry has
      // no link of its own: forget must fall through to the plain delete,
      // never to `disarm()` on the unrelated chest-strap singleton.
      await HrsLink.instance.ingestForTest(deviceId, const [
        (1_800_000_000, kHrWithTwoRr),
      ]);
      expect(HrsLink.instance.reading.value, isNotNull);

      const watch9Id = 'watch9-aa11bb22';
      await LocalDb.upsertDevice(
        id: watch9Id,
        adapterId: 'watch9',
        remoteId: '11:22:33:44:55:66',
      );
      await HrsLink.forgetDevice(watch9Id);

      // `disarm()` unconditionally nulls this on its way out — if it had
      // fired, this would be null too.
      expect(HrsLink.instance.reading.value, isNotNull);
      final row = (await LocalDb.deviceRows())
          .where((r) => r['id'] == watch9Id)
          .toList();
      expect(row, isEmpty, reason: 'the removed-family row is still forgotten');
    });
  });

  group('forgetting one of two paired straps', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      await LocalDb.close();
      LocalDb.dbName = 'hrs_link_two_straps_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    });

    tearDown(() async => LocalDb.close());

    test('leaves the other strap\'s live session alone', () async {
      // Each remote id mints its own `ble_hrs` row, so an old strap and a new
      // one can both be paired while only the new one is armed. Forgetting
      // the old one used to call `disarm()` on adapter alone and drop the new
      // strap's live HR for the rest of the workout.
      const oldId = 'ble_hrs-old11111';
      const newId = 'ble_hrs-new22222';
      await LocalDb.upsertDevice(
        id: oldId,
        adapterId: kBleHrs.id,
        remoteId: 'AA:AA:AA:AA:AA:AA',
      );
      await LocalDb.upsertDevice(
        id: newId,
        adapterId: kBleHrs.id,
        remoteId: 'BB:BB:BB:BB:BB:BB',
      );
      await HrsLink.instance.ingestForTest(newId, const [
        (1_800_000_000, kHrWithTwoRr),
      ]);
      expect(HrsLink.instance.reading.value, isNotNull);

      await HrsLink.forgetDevice(oldId);

      // `disarm()` unconditionally nulls this on its way out.
      expect(HrsLink.instance.reading.value, isNotNull);
      final ids = (await LocalDb.deviceRows()).map((r) => r['id']).toSet();
      expect(ids.contains(oldId), isFalse);
      expect(ids.contains(newId), isTrue);
      await HrsLink.instance.disarm();
    });
  });

  // WHY THESE LIVE AT THIS LEVEL. `flutter_blue_plus` has no simulator path,
  // so a test cannot hold a real 12 s connect open — but it does not have to.
  // `_arm` awaits a secondary-link slot immediately BEFORE `connect()`, so
  // exhausting the cap parks an attempt for as long as the test likes, in
  // pure Dart, at the exact point the traced races happen. Past that point
  // `connect()` throws (no plugin is registered under `flutter test`), which
  // is the failing-arm path these tests want anyway.
  group('arm/disarm serialisation', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      await LocalDb.close();
      LocalDb.dbName = 'hrs_arm_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
      await LocalDb.upsertDevice(
        id: 'hrs-0a1b2c3d',
        adapterId: kBleHrs.id,
        remoteId: 'AA:BB:CC:DD:EE:FF',
        label: 'Test Strap',
        tier: 'beatToBeat',
      );
      // Flag on: an arm with it off returns before the slot these tests park
      // it on.
      await LocalDb.setCursor(wearableEnabledCursor(kBleHrs.id), '1');
    });

    tearDown(() async {
      // Before the disarm, or the cleanup throws the failure the test asked
      // for.
      HrsLink.failTeardownForTest = null;
      await HrsLink.instance.disarm();
      await LocalDb.close();
    });

    /// Both slots, so nothing can get past `_arm`'s acquire until the test
    /// says so. Returns them in the order they must be given back.
    Future<void> takeBothSlots() async {
      expect(await acquireSecondaryLinkSlot(), isTrue);
      expect(await acquireSecondaryLinkSlot(), isTrue);
    }

    /// Until the arm has read its row. That is a real database read, so a
    /// fixed number of event-loop turns is not enough on a slow machine.
    Future<void> parked() async {
      for (var i = 0;
          i < 500 && HrsLink.instance.armingDeviceIdForTest == null;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(HrsLink.instance.armingDeviceIdForTest, isNotNull);
      await pumpEventQueue();
    }

    /// Two acquires only BOTH succeed against a cap of two if the attempts
    /// under test released everything they took.
    Future<void> expectNoSlotLeak() async {
      const wait = Duration(seconds: 2);
      expect(await acquireSecondaryLinkSlot(timeout: wait), isTrue);
      expect(await acquireSecondaryLinkSlot(timeout: wait), isTrue,
          reason: 'a slot was never released');
      releaseSecondaryLinkSlot();
      releaseSecondaryLinkSlot();
    }

    test('forgetting the row an arm is still connecting for cancels it',
        () async {
      await takeBothSlots();
      final a = HrsLink.instance.arm();
      await parked();
      // Parked on the slot: the row is read but nothing is published, so
      // `deviceId` is still null. Gating forget on `deviceId` alone let this
      // attempt finish and write under the row it had just deleted.
      expect(HrsLink.instance.deviceId, isNull);
      expect(HrsLink.instance.armingDeviceIdForTest, 'hrs-0a1b2c3d');

      await HrsLink.forgetDevice('hrs-0a1b2c3d');

      // The disarm cleared the memo, so a later arm is a fresh attempt —
      // and with the row gone it has nothing to arm.
      expect(HrsLink.instance.armingDeviceIdForTest, isNull);
      final b = HrsLink.instance.arm();
      expect(identical(a, b), isFalse);
      releaseSecondaryLinkSlot();
      releaseSecondaryLinkSlot();
      expect(await a, isFalse);
      expect(await b, isFalse);
      await expectNoSlotLeak();
    });

    test('a forget that starts after the arm read its row cancels it',
        () async {
      await takeBothSlots();
      final gate = Completer<void>();
      HrsLink.instance.afterRowReadForTest = () => gate.future;
      addTearDown(() => HrsLink.instance.afterRowReadForTest = null);
      final a = HrsLink.instance.arm();
      await pumpEventQueue();
      // The arm holds its row and has published nothing, so the forget's
      // ownsSession check finds nothing to disarm.
      final f = HrsLink.forgetDevice('hrs-0a1b2c3d');
      await f;
      gate.complete();
      await pumpEventQueue();
      expect(HrsLink.instance.armingDeviceIdForTest, isNull);
      releaseSecondaryLinkSlot();
      releaseSecondaryLinkSlot();
      expect(await a, isFalse);
      await expectNoSlotLeak();
    });

    test('a forget still deleting when the arm passes its row read cancels it',
        () async {
      await takeBothSlots();
      // The forget's ownership check runs before the arm's row read returns
      // and its delete queues behind that read.
      final f = HrsLink.forgetDevice('hrs-0a1b2c3d');
      final a = HrsLink.instance.arm();
      await pumpEventQueue();
      expect(HrsLink.instance.armingDeviceIdForTest, isNull);
      await f;
      releaseSecondaryLinkSlot();
      releaseSecondaryLinkSlot();
      expect(await a, isFalse);
      await expectNoSlotLeak();
    });

    test('forgetting a different strap leaves an arm in flight alone',
        () async {
      await LocalDb.upsertDevice(
        id: 'hrs-99999999',
        adapterId: kBleHrs.id,
        remoteId: '11:22:33:44:55:66',
      );
      await takeBothSlots();
      final a = HrsLink.instance.arm();
      await parked();
      final armingFor = HrsLink.instance.armingDeviceIdForTest;
      expect(armingFor, isNotNull);
      final other =
          armingFor == 'hrs-99999999' ? 'hrs-0a1b2c3d' : 'hrs-99999999';

      await HrsLink.forgetDevice(other);

      expect(HrsLink.instance.armingDeviceIdForTest, armingFor);
      expect(identical(a, HrsLink.instance.arm()), isTrue,
          reason: 'the in-flight attempt must not have been cancelled');
      releaseSecondaryLinkSlot();
      releaseSecondaryLinkSlot();
      expect(await a, isFalse); // connect() has no plugin under a test
      await expectNoSlotLeak();
    });

    test('two paired straps take turns until one connects, newest first',
        () async {
      await LocalDb.upsertDevice(
        id: 'hrs-99999999',
        adapterId: kBleHrs.id,
        remoteId: '11:22:33:44:55:66',
      );
      final db = await LocalDb.instance;
      await db.rawUpdate("UPDATE device SET last_seen = 5 "
          "WHERE id = 'hrs-0a1b2c3d'");
      // The strap one arm tries; its connect then fails (no plugin here).
      Future<String?> tried() async {
        await takeBothSlots();
        final a = HrsLink.instance.arm();
        await parked();
        final id = HrsLink.instance.armingDeviceIdForTest;
        releaseSecondaryLinkSlot();
        releaseSecondaryLinkSlot();
        expect(await a, isFalse);
        return id;
      }

      expect(await tried(), 'hrs-99999999');
      expect(await tried(), 'hrs-0a1b2c3d');
      expect(await tried(), 'hrs-99999999');
      // The workout ends: the next one starts at the newest again.
      await HrsLink.instance.disarm();
      expect(await tried(), 'hrs-99999999');
      await HrsLink.instance.disarm();
      // Pairing the older one again makes it the newest, and only that:
      // last_seen still says when its data last arrived.
      await noteSensorPaired('hrs-0a1b2c3d', kBleHrs.id);
      expect(await tried(), 'hrs-0a1b2c3d');
      expect((await LocalDb.deviceRow('hrs-0a1b2c3d'))!['last_seen'], 5);
      await expectNoSlotLeak();
    });

    test('a sensor whose flag is off is never armed', () async {
      await LocalDb.setCursor(wearableEnabledCursor(kBleHrs.id), '0');
      await takeBothSlots();
      // Answered before the slot: with both held, an arm that went on to
      // acquire one would park here, not answer.
      expect(
          await HrsLink.instance.arm().timeout(const Duration(seconds: 2)),
          isFalse);
      releaseSecondaryLinkSlot();
      releaseSecondaryLinkSlot();
    });

    test('arm → disarm → arm inside one window gives a FRESH attempt',
        () async {
      await takeBothSlots();
      final a = HrsLink.instance.arm();
      // Let it get as far as the acquire, where it now cannot proceed.
      await parked();
      await HrsLink.instance.disarm();
      final b = HrsLink.instance.arm();

      // THE REGRESSION. `_arming` was memoized but not generation-guarded and
      // `disarm()` never cleared it, so `b` was handed `a` — the attempt the
      // disarm had just cancelled, which can only answer `false` now. Both
      // callers got `false`, nothing was armed, and `b` had never tried.
      expect(identical(a, b), isFalse);

      releaseSecondaryLinkSlot();
      releaseSecondaryLinkSlot();
      // `a` was cancelled, so `false` is the honest answer for it. `b` really
      // tried: it took a slot and reached `connect()`, which has no plugin
      // registered under a test.
      expect(await a, isFalse);
      expect(await b, isFalse);
      // And the cancelled attempt did not take the fresh one down with it —
      // no dangling half-armed state either way.
      await expectNoSlotLeak();
    });

    test('the cancelled attempt resolves last and disturbs nothing', () async {
      // Same sequence, opposite wake order: the FRESH attempt finishes before
      // the cancelled one is even woken, so `a`'s cleanup lands on state `b`
      // has already finished with. Both must still answer cleanly and neither
      // may strand a slot.
      //
      // NOT the test for `_arm`'s generation-aware catch — that branch needs
      // the disarm to land INSIDE `connect()`, and `connect()` throws before
      // its first real await under a test (no plugin is registered), so `a`
      // bails at the post-acquire check here instead. That branch is
      // trace-verified only; a seam to reach it would be a fake connect,
      // which proves the fake.
      await takeBothSlots();
      final a = HrsLink.instance.arm();
      await parked();
      await HrsLink.instance.disarm();
      final b = HrsLink.instance.arm();
      releaseSecondaryLinkSlot();
      expect(await b, isFalse);
      releaseSecondaryLinkSlot();
      expect(await a, isFalse);
      await expectNoSlotLeak();
    });

    test('a teardown that throws still releases the slot it held', () async {
      HrsLink.failTeardownForTest = () => throw StateError('tail flush failed');
      // The arm reaches `connect()`, which throws (no plugin); its catch tears
      // down, and the teardown throws on top of that. `_disarm` had no
      // try/finally, so every line below `_host.stop()` was skipped — and the
      // secondary-link slot the arm took before connecting stayed held for the
      // life of the process, so the strap could never be armed again.
      expect(await HrsLink.instance.arm(), isFalse,
          reason: 'a failed teardown must not become a THROWN arm()');
      expect(await HrsLink.instance.arm(), isFalse);
      await expectNoSlotLeak();
    });

    test('a teardown that throws still clears what a surface reads', () async {
      // The rest of that `finally`, and the only part a test with no radio can
      // observe directly: `_reading` is cleared on the LAST line of it, after
      // `_armed = false`, `_host = null` and the slot release, so a null here
      // means all of those ran too. (`_armed` cannot be pinned on its own —
      // proving it stale needs an arm that SUCCEEDED, and `flutter_blue_plus`
      // has no path to one under a test.)
      await HrsLink.instance.ingestForTest('hrs-0a1b2c3d', const [
        (1_800_000_000, kHrWithTwoRr),
      ]);
      expect(HrsLink.instance.reading.value, isNotNull,
          reason: 'a replayed beat is what there is to leave behind');

      HrsLink.failTeardownForTest = () => throw StateError('tail flush failed');
      // The error still reaches the caller — someone awaiting a flush before
      // reading the session back must learn it failed. It just no longer takes
      // the state with it.
      await expectLater(
          HrsLink.instance.disarm(), throwsA(isA<StateError>()));
      expect(HrsLink.instance.reading.value, isNull,
          reason: 'a number left on screen after the link died is a lie');
    });

    test('a disarm after an arm that waits on a teardown cancels it', () async {
      final d = HrsLink.instance.disarm();
      final a = HrsLink.instance.arm(); // chains on that teardown
      var read = false;
      HrsLink.instance.afterRowReadForTest = () async => read = true;
      addTearDown(() => HrsLink.instance.afterRowReadForTest = null);
      final last = HrsLink.instance.disarm();
      await Future.wait([d, last]);
      expect(await a, isFalse);
      expect(read, isFalse, reason: 'the cancelled arm must not start');
      await expectNoSlotLeak();
    });

    test('an arm chained on a FAILING teardown still runs', () async {
      HrsLink.failTeardownForTest = () => throw StateError('tail flush failed');
      final d = HrsLink.instance.disarm();
      final a = HrsLink.instance.arm(); // chains on that teardown
      // The disarm's own caller still learns the flush failed. That error is
      // theirs — which is exactly why the arm must not inherit it.
      await expectLater(d, throwsA(isA<StateError>()));
      // `teardown.then((_) => arm())` had no `onError`: the chain broke, the
      // arm never ran, and a caller that only asked to be armed got the
      // flush's StateError thrown at it instead of an answer.
      expect(await a, isFalse);
      await expectNoSlotLeak();
    });

    test('a WHOOP-only install still exits before it touches anything',
        () async {
      // No `ble_hrs` row at all — the single-device case, which must reach the
      // same early return it always did: no slot taken, no connect, no state.
      await LocalDb.deleteDevice('hrs-0a1b2c3d');
      expect(await HrsLink.pairedSensorRow(), isNull);
      expect(await HrsLink.instance.arm(), isFalse);
      await expectNoSlotLeak();
    });
  });

  group('forgetDevice', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      await LocalDb.close();
      LocalDb.dbName = 'hrs_forget_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    });

    tearDown(() async => LocalDb.close());

    // THE INVERSE OF WHAT THIS ONCE ASSERTED, on purpose. It used to pin that
    // forgetting a ring revoked its ASK approval. That revocation removes the
    // accessory from the SYSTEM and for every app, bond included, so it
    // unpaired the ring from the phone — the Oura app losing it too, and the
    // ring not advertising again until re-paired with the vendor app. See the
    // comment in `HrsLink.forgetDevice`.
    test('a forgotten ring leaves its picker approval alone', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('openstrap/accessory_setup');
      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (c) async {
        calls.add(c);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await LocalDb.upsertDevice(
        id: 'oura-a1b2c3d4',
        adapterId: kOura.id,
        remoteId: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
      );

      await HrsLink.forgetDevice('oura-a1b2c3d4');

      expect(
        calls.where((c) => c.method == 'removeSensor'),
        isEmpty,
        reason: 'revoking the approval would unpair the ring from the phone '
            'for every app, which a forget in this app never asked for',
      );
      // The row still goes, which is what a forget DOES mean.
      final rows = await LocalDb.deviceRows();
      expect(rows.where((r) => r['id'] == 'oura-a1b2c3d4'), isEmpty);
    });
  });

  // Pure derivation, no BLE plugin needed — pulled out of `pairNotifySensor`
  // specifically so this ternary has a test that doesn't need one.
  group('tier derivation', () {
    test('a strap that declares beat-to-beat gets that tier by default', () {
      expect(HrsLink.deriveTier(null, kBleHrs.id), 'beatToBeat');
    });

    test('a plain-paired watch or ring is optical, not beat-to-beat', () {
      for (final e in [kGarmin, kColmi, kUltrahuman, kHelioStrap, kPebble, kCoros]) {
        expect(HrsLink.deriveTier(null, e.id), kBandSourceTier, reason: e.id);
      }
      expect(HrsLink.deriveTier(null, kPolarPmd.id), 'beatToBeat');
    });

    test('a band that declares no signals stays null, not inherited', () {
      expect(HrsLink.deriveTier(null, kThermometer.id), isNull);
    });

    test('a band with signals but no rr intervals is not beat-to-beat', () {
      for (final id in ['pebble', 'colmi']) {
        expect(declaredSignals(id), isNotEmpty);
        expect(HrsLink.deriveTier(null, id), kBandSourceTier, reason: id);
      }
    });

    test('an explicit tier always wins over the derivation', () {
      expect(HrsLink.deriveTier('explicit', kThermometer.id), 'explicit');
      expect(HrsLink.deriveTier('explicit', kBleHrs.id), 'explicit');
    });
  });

  // A connected Coros also exposes 0x180D; asked first, the generic entry
  // would claim it and route it past its own adapter. A Polar H10 exposes PMD
  // without PPI, so PMD must not claim ahead of generic or it never streams.
  test('connected-device lookup: specific, then generic hr, then polar pmd',
      () {
    final order = HrsLink.systemDeviceQueryOrder(
        kBandRegistry.where((e) => !e.isFramed).toList());
    expect(order.last.id, kPolarPmd.id);
    expect(order.indexOf(kBleHrs), lessThan(order.indexOf(kPolarPmd)));
    expect(order.indexOf(kCoros), lessThan(order.indexOf(kBleHrs)));
  });

  // A 16-bit SIG service says nothing about the board; a strap carrying one
  // beside 0x180D must be claimed as a heart rate strap.
  test('connected-device lookup: shared or 16-bit services follow generic hr',
      () {
    final order = HrsLink.systemDeviceQueryOrder(
        kBandRegistry.where((e) => !e.isFramed).toList());
    for (final e in [kThermometer, kMiScaleComposition, kMiScale2]) {
      expect(order.indexOf(kBleHrs), lessThan(order.indexOf(e)), reason: e.id);
    }
  });

  group('scan identity', () {
    final hr = Guid(kHeartRateServiceUuid);
    final notify = kBandRegistry.where((e) => !e.isFramed).toList();

    // A Polar advertises 0x180D and its name, never the PMD service.
    test('a Polar optical sensor on 0x180D is routed to PMD, not generic HR',
        () {
      expect(hintedNameMatch(notify, [hr.str128], 'polar sense 1a2b3c4d'),
          kPolarPmd.id);
      expect(HrsLink.scanServiceFilter([kPolarPmd]), contains(hr));
    });

    test('an H-series chest strap and an unnamed strap stay generic HR', () {
      expect(hintedNameMatch(notify, [hr.str128], 'polar h10 1a2b3c4d'),
          isNull);
      expect(hintedNameMatch(notify, [hr.str128], ''), isNull);
      // A Polar name without the hint is not enough on its own.
      expect(hintedNameMatch(notify, const [], 'polar oh1 1a2b'),
          isNull);
    });

    test('a Coros is found by its name on the shared 0xFEE7 hint', () {
      expect(
          hintedNameMatch(
              notify, [Guid(kColmiAdvertisedHint).str128], 'coros pace 3 a1b2'),
          kCoros.id);
    });
  });

  group('pair-time identity', () {
    test('a Coros must carry its vendor service, not a Nordic UART one', () {
      expect(
          HrsLink.identityRefusal(kCoros,
              services: [Guid('6e400001-b5a3-f393-e0a9-e50e24dcca9e')]),
          isNotNull);
      expect(
          HrsLink.identityRefusal(kCoros, services: [Guid(kCorosService)]),
          isNull);
    });

    test('a PMD sensor without the PPI feature bit is refused', () {
      expect(
          HrsLink.identityRefusal(kPolarPmd,
              services: const [], pmdFeatures: const [0x0F, 0x05]),
          contains('does not stream PPI'));
      expect(
          HrsLink.identityRefusal(kPolarPmd,
              services: const [], pmdFeatures: const [0x0F, 0x08]),
          isNull);
      // No feature reply: the session's START check is left to decide.
      expect(HrsLink.identityRefusal(kPolarPmd, services: const []), isNull);
    });
  });

  group('polar arm vs forget', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    test('a forget while the arm reads its row cancels the arm', () async {
      await LocalDb.close();
      LocalDb.dbName = 'polar_forget_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
      const id = 'polar_pmd-11:22:33:44:55:66';
      await LocalDb.upsertDevice(
        id: id,
        adapterId: kPolarPmd.id,
        remoteId: '11:22:33:44:55:66',
      );
      await LocalDb.setCursor(wearableEnabledCursor(kPolarPmd.id), '1');
      // Both slots taken: an unguarded arm parks on the slot with its id
      // published, which the assertion below catches.
      await acquireSecondaryLinkSlot();
      await acquireSecondaryLinkSlot();
      final gate = Completer<void>();
      final reached = Completer<void>();
      PolarPmdLink.instance.afterRowReadForTest = () {
        reached.complete();
        return gate.future;
      };
      addTearDown(() async {
        releaseSecondaryLinkSlot();
        releaseSecondaryLinkSlot();
        PolarPmdLink.instance.afterRowReadForTest = null;
        await PolarPmdLink.instance.disarm();
        await LocalDb.close();
      });
      final a = PolarPmdLink.instance.arm();
      await reached.future;
      await HrsLink.forgetDevice(id);
      gate.complete();
      await pumpEventQueue();
      expect(PolarPmdLink.instance.armingDeviceIdForTest, isNull);
      expect(await a, isFalse);
    });
  });
}
