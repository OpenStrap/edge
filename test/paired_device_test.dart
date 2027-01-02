// PairedDevice — the persisted pairing record, including the generation the
// connect route is chosen by.
//
// What this stands in for: the generation is a DEVICE property that steers
// the bond position of every reconnect. Persist it wrong and a gen5 band runs
// its bond in the wrong place (or a new band inherits the forgotten band's
// identity), so the save/load/clear semantics get pinned directly:
// same-device saves without a generation must preserve the stored one,
// a DIFFERENT remoteId must never inherit it, and a corrupted stored value
// must sanitize to null rather than steer the route.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/step_calibration.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/failing_preferences_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // `PairedDevice` is table-first now (the `device` row, schema 49) with the
  // prefs pair as the mirror that heals a rebuilt database, so both halves
  // have to be real here — mocking prefs alone would exercise neither the
  // authoritative read nor the COALESCE that preserves a known generation.
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_paired_device_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    // Both copies, or one test's pairing steers the next one's.
    await LocalDb.deleteDevice();
  });

  test('save/load round-trips remoteId, serial and generation', () async {
    await PairedDevice.save(
      'AA:BB:CC:DD:EE:FF',
      '5AG0000001',
      generation: 'gen5',
    );
    final p = await PairedDevice.load();
    expect(p!.remoteId, 'AA:BB:CC:DD:EE:FF');
    expect(p.serial, '5AG0000001');
    expect(p.generation, 'gen5');
  });

  for (final throws in [true, false]) {
    for (final key in [
      'paired_remote_id',
      'paired_serial',
      'paired_generation',
      LocalDb.kPendingWornOnPref,
    ]) {
      test(
        'failed mirror $key (throws=$throws) leaves no new pairing',
        () async {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setStringList(LocalDb.kPendingWornOnPref, [
            '',
            '${Wearing.bicep}',
            '1786000000',
          ]);
          final before = {
            for (final key in prefs.getKeys()) key: prefs.get(key),
          };
          final store = SharedPreferencesStorePlatform.instance;
          SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
            store,
            key: key,
            throws: throws,
          );
          addTearDown(() => SharedPreferencesStorePlatform.instance = store);

          await expectLater(
            PairedDevice.save('NEW-UUID', 'NEW001', generation: 'gen5'),
            throwsStateError,
          );

          expect(await LocalDb.deviceRow(), isNull);
          expect(await PairedDevice.load(), isNull);
          expect({
            for (final key in prefs.getKeys()) key: prefs.get(key),
          }, before);
          await prefs.reload();
          expect({
            for (final key in prefs.getKeys()) key: prefs.get(key),
          }, before);
          expect(
            await PairedDevice.load(),
            isNull,
            reason: 'the partial mirror must not heal a failed pairing',
          );

          await PairedDevice.save('NEW-UUID', 'NEW001', generation: 'gen5');
          expect((await PairedDevice.load())?.remoteId, 'NEW-UUID');
          expect(await LocalDb.deviceWearingRaw(), Wearing.bicep);
        },
      );
    }

    for (final key in [
      'paired_remote_id',
      'paired_serial',
      'paired_generation',
    ]) {
      test(
        'failed replacement $key (throws=$throws) preserves the old band',
        () async {
          await PairedDevice.save('OLD-UUID', 'OLD001', generation: 'gen4');
          await LocalDb.setDeviceWearing(Wearing.bicep);
          final row = await LocalDb.deviceRow();
          final prefs = await SharedPreferences.getInstance();
          final mirror = {
            for (final key in prefs.getKeys()) key: prefs.get(key),
          };
          final store = SharedPreferencesStorePlatform.instance;
          SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
            store,
            key: key,
            throws: throws,
          );
          addTearDown(() => SharedPreferencesStorePlatform.instance = store);

          // null fields exercise failed removals of the old serial/generation,
          // not just failed setString calls.
          await expectLater(
            PairedDevice.save('NEW-UUID', null),
            throwsStateError,
          );

          expect(await LocalDb.deviceRow(), row);
          expect((await PairedDevice.load())?.remoteId, 'OLD-UUID');
          await prefs.reload();
          expect({
            for (final key in prefs.getKeys()) key: prefs.get(key),
          }, mirror);
          // The recovery mirror must also name the OLD band after a rebuild.
          await LocalDb.deleteDevice();
          final recovered = await PairedDevice.load();
          expect(recovered?.remoteId, 'OLD-UUID');
          expect(recovered?.serial, 'OLD001');
          expect(recovered?.generation, 'gen4');
        },
      );
    }
  }

  test(
    'a failed save cannot roll back a queued forget and new pairing',
    () async {
      final store = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
        store,
        key: 'paired_serial',
      );
      addTearDown(() => SharedPreferencesStorePlatform.instance = store);

      final failed = expectLater(
        PairedDevice.save('FAILED-UUID', 'FAILED001', generation: 'gen4'),
        throwsStateError,
      );
      final forget = PairedDevice.clear();
      final repair = PairedDevice.save(
        'NEW-UUID',
        'NEW001',
        generation: 'gen5',
      );
      await Future.wait([failed, forget, repair]);

      final paired = await PairedDevice.load();
      expect(paired?.remoteId, 'NEW-UUID');
      expect(paired?.serial, 'NEW001');
      expect(paired?.generation, 'gen5');
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(prefs.getString('paired_remote_id'), 'NEW-UUID');
    },
  );

  test('a failed sensor upsert rolls back its initial insert', () async {
    // WHY: pairing reports nothing saved if the second statement fails.
    final db = await LocalDb.instance;
    await db.execute(
      'CREATE TEMP TRIGGER refuse_sensor_update BEFORE UPDATE ON device '
      "WHEN NEW.id = 'ble_hrs:rollback' BEGIN "
      "SELECT RAISE(ABORT, 'cannot update sensor'); END",
    );
    addTearDown(() => db.execute('DROP TRIGGER IF EXISTS refuse_sensor_update'));
    addTearDown(() => LocalDb.deleteDevice('ble_hrs:rollback'));
    await expectLater(LocalDb.upsertDevice(
      id: 'ble_hrs:rollback', adapterId: 'ble_hrs', remoteId: 'sensor-uuid',
      label: 'Chest strap', tier: 'beatToBeat'),
      throwsA(isA<DatabaseException>()));
    expect(await LocalDb.deviceRow('ble_hrs:rollback'), isNull);
    // Positive control: once the refusal is gone, the same row saves normally.
    await db.execute('DROP TRIGGER refuse_sensor_update');
    await LocalDb.upsertDevice(id: 'ble_hrs:rollback', adapterId: 'ble_hrs',
        remoteId: 'sensor-uuid', label: 'Chest strap', tier: 'beatToBeat');
    expect((await LocalDb.deviceRow('ble_hrs:rollback'))?['remote_id'], 'sensor-uuid');
  });

  test('a failed database update rolls back the initial insert', () async {
    final db = await LocalDb.instance;
    await db.execute(
      'CREATE TEMP TRIGGER refuse_pairing_update '
      'BEFORE UPDATE ON device BEGIN '
      "SELECT RAISE(ABORT, 'cannot update pairing'); END",
    );
    addTearDown(() => db.execute('DROP TRIGGER refuse_pairing_update'));

    await expectLater(
      PairedDevice.save('NEW-UUID', 'NEW001', generation: 'gen5'),
      throwsA(isA<DatabaseException>()),
    );

    expect(await LocalDb.deviceRow(), isNull);
    expect(await PairedDevice.load(), isNull);
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(prefs.getString('paired_remote_id'), isNull);
  });

  test(
    'a same-device save without a generation preserves the stored one',
    () async {
      await PairedDevice.save(
        'AA:BB:CC:DD:EE:FF',
        '5AG0000001',
        generation: 'gen5',
      );
      // The serial-heal save site only carries the serial.
      await PairedDevice.save('AA:BB:CC:DD:EE:FF', '5AG0000002');
      final p = await PairedDevice.load();
      expect(p!.serial, '5AG0000002');
      expect(
        p.generation,
        'gen5',
        reason: 'not knowing the generation is not evidence it changed',
      );
    },
  );

  test(
    'pairing a DIFFERENT remoteId without a generation drops the old one',
    () async {
      await PairedDevice.save(
        'AA:BB:CC:DD:EE:FF',
        '5AG0000001',
        generation: 'gen4',
      );
      await PairedDevice.save('11:22:33:44:55:66', '5AG0000009');
      final p = await PairedDevice.load();
      expect(p!.remoteId, '11:22:33:44:55:66');
      expect(
        p.generation,
        isNull,
        reason:
            'a new band must never inherit the forgotten band\'s '
            'generation — its first connect probes gen5-first instead',
      );
    },
  );

  test(
    'a garbled generation is refused on save and sanitized on load',
    () async {
      await PairedDevice.save('AA:BB:CC:DD:EE:FF', null, generation: 'gen6');
      expect((await PairedDevice.load())!.generation, isNull);
    },
  );

  // BOTH read paths, separately: `load()` answers from the table whenever it
  // has the row, so a corrupted MIRROR is only ever reached with no row —
  // seeding one without deleting the row tests nothing.
  test('a corrupted stored generation never steers the route', () async {
    // The authoritative copy: a junk `adapter_id` on the device row.
    await LocalDb.upsertDevice(
      adapterId: 'banana',
      remoteId: 'AA:BB:CC:DD:EE:FF',
      label: '5AG0000001',
      tier: 'wristOptical',
    );
    var p = await PairedDevice.load();
    expect(p!.remoteId, 'AA:BB:CC:DD:EE:FF');
    expect(
      p.generation,
      isNull,
      reason: 'adapter_id is the whole registry id space; only a framed '
          'generation may route the connect',
    );

    // The mirror, with no row for the table branch to answer from.
    await LocalDb.deleteDevice();
    SharedPreferences.setMockInitialValues({
      'paired_remote_id': 'AA:BB:CC:DD:EE:FF',
      'paired_generation': 'banana',
    });
    p = await PairedDevice.load();
    expect(p!.remoteId, 'AA:BB:CC:DD:EE:FF');
    expect(p.generation, isNull);
    // The heal that just ran must not have written the junk through either.
    expect((await LocalDb.deviceRow())?['adapter_id'], isNull);
  });

  // A FRESH database never runs the v51 rung that stamps the primary row
  // `'primary'`, so the insert has to name the role itself or the same row
  // means two different things depending on install history.
  test('a fresh install gives the primary row the primary role', () async {
    await LocalDb.upsertDevice(remoteId: 'AA:BB:CC:DD:EE:FF');
    await LocalDb.upsertDevice(id: 'oura-A1B2', remoteId: 'oura-A1B2');
    expect((await LocalDb.deviceRow())?['role'], 'primary');
    expect((await LocalDb.deviceRow('oura-A1B2'))?['role'], 'paired');
  });

  test('a notify-only adapter id is not a band generation', () async {
    await LocalDb.upsertDevice(
      adapterId: 'ble_hrs',
      remoteId: 'AA:BB:CC:DD:EE:FF',
      tier: 'wristOptical',
    );
    expect((await PairedDevice.load())!.generation, isNull);
  });

  // The headless sync loads the pairing once, then connects. A forget that
  // lands before its generation heal must not be undone by that heal.
  test('an onlyIfPaired heal does not re-pair a forgotten band', () async {
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', '5AG0000001');
    final stale = await PairedDevice.load();
    await PairedDevice.clear();
    await PairedDevice.save(stale!.remoteId, stale.serial,
        generation: 'gen5', onlyIfPaired: true);
    expect(await PairedDevice.load(), isNull);
    expect((await SharedPreferences.getInstance()).getString('paired_remote_id'),
        isNull);

    // Still paired: the heal writes.
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', '5AG0000001');
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', '5AG0000001',
        generation: 'gen5', onlyIfPaired: true);
    expect((await PairedDevice.load())!.generation, 'gen5');
  });

  // The heal call sites are `unawaited(PairedDevice.save(...))`, so a save can
  // be between its awaits when the user's forget lands. If it wins, the band
  // the user just forgot is paired again on the next launch.
  test('a forget beats a save that was already in flight', () async {
    await PairedDevice.save(
      'AA:BB:CC:DD:EE:FF',
      '5AG0000001',
      generation: 'gen5',
    );

    // Start the save, do not await it, and forget while it is mid-flight.
    final inFlight = PairedDevice.save(
      'AA:BB:CC:DD:EE:FF',
      '5AG0000002',
      generation: 'gen5',
    );
    await PairedDevice.clear();
    await inFlight;

    expect(
      await PairedDevice.load(),
      isNull,
      reason: 'the forget stands — neither copy may be written back',
    );
    expect((await LocalDb.deviceRow())?['remote_id'], isNull);
  });

  // ...and it keeps winning as the forget slides later into that flight.
  // `save()` writes the table, then the mirror keys one at a time. This walks
  // the forget across the save's awaits and requires BOTH copies gone at each
  // one — orphan serial and generation included, since a mirror key written
  // after the forget describes a band the record no longer names.
  //
  // A SWEEP, NOT A PROOF: the hops are event-loop turns, not a handshake with
  // a specific `await`. It pins the invariant broadly; the narrow guarantee it
  // cannot express — that the two writers never overlap at all — is the next
  // test's.
  test('a forget keeps winning as it slides later into an in-flight save',
      () async {
    for (var hops = 0; hops < 14; hops++) {
      SharedPreferences.setMockInitialValues({});
      await LocalDb.deleteDevice();
      await PairedDevice.save(
        'AA:BB:CC:DD:EE:FF',
        '5AG0000001',
        generation: 'gen5',
      );

      final inFlight = PairedDevice.save(
        'AA:BB:CC:DD:EE:FF',
        '5AG0000002',
        generation: 'gen5',
      );
      // Let the save advance `hops` turns of the event loop, then forget.
      for (var i = 0; i < hops; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      await PairedDevice.clear();
      await inFlight;

      expect(
        await PairedDevice.load(),
        isNull,
        reason: 'the forget lost to a save $hops turns in',
      );
      expect(
        (await SharedPreferences.getInstance()).getKeys()
          // Kept on purpose: it names the last band, it does not pair it.
          ..remove(LocalDb.kBandSincePref),
        isEmpty,
        reason: 'a mirror key left behind describes a forgotten band, '
            '$hops turns in',
      );
    }
  });

  // THE GUARANTEE UNDERNEATH BOTH: `save()` and `clear()` are serialized, so
  // three overlapping calls land in CALL order rather than interleaving across
  // each other's awaits. Guarding the windows between those awaits cannot get
  // this right — "a forget happened" is not the same claim as "this mirror is
  // still mine to clean up", so a guard that refuses a stale write is also a
  // guard that can delete the pairing the user just made.
  //
  // A CONTRACT PIN, NOT A REGRESSION CATCHER, and worth saying plainly: under
  // the prefs/sqflite test doubles every write completes in issue order on its
  // own, so this stays green with the queue removed. That is the whole reason
  // the queue is the fix rather than another guard — the ordering these
  // assertions describe should be structural, not a property of how fast the
  // store happens to answer.
  test('overlapping save/clear/save land in call order', () async {
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', 'OLD001', generation: 'gen5');

    // A fire-and-forget heal for the OLD band, the user's forget, and the
    // re-pair — all issued without awaiting the one before it.
    final heal =
        PairedDevice.save('AA:BB:CC:DD:EE:FF', 'OLD002', generation: 'gen5');
    final forget = PairedDevice.clear();
    final repair =
        PairedDevice.save('11:22:33:44:55:66', 'NEW001', generation: 'gen5');
    await Future.wait([heal, forget, repair]);

    final p = await PairedDevice.load();
    expect(p?.remoteId, '11:22:33:44:55:66', reason: 'the last call wins');
    expect(p?.serial, 'NEW001');
    // The mirror is the rebuild-recovery copy, so it has to name the new band
    // too — a stale op reaching back to clean up would cost exactly this.
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('paired_remote_id'), '11:22:33:44:55:66');
    expect(prefs.getString('paired_serial'), 'NEW001');
    expect(prefs.getString('paired_generation'), 'gen5');
  });

  // `load()` reads like an accessor and is not: with no table row it heals one
  // back FROM the mirror. A forget landing inside that read-then-heal would
  // take the one database delete and leave the heal to upsert the forgotten
  // band afterwards — into the copy `load()` answers from first.
  test('a forget landing inside a heal-from-mirror load still sticks',
      () async {
    // The state the heal exists for: a rebuilt/wiped database under a band
    // that is still paired — mirror present, no table row.
    SharedPreferences.setMockInitialValues({
      'paired_remote_id': 'AA:BB:CC:DD:EE:FF',
      'paired_serial': '5AG0000001',
      'paired_generation': 'gen5',
    });
    await LocalDb.deleteDevice();

    final healing = PairedDevice.load();
    final forget = PairedDevice.clear();
    await Future.wait<void>([healing, forget]);

    expect(
      await PairedDevice.load(),
      isNull,
      reason: 'the heal must not put the forgotten band back',
    );
    expect((await LocalDb.deviceRow())?['remote_id'], isNull);
  });

  test('clear removes the whole record, generation included', () async {
    await PairedDevice.save(
      'AA:BB:CC:DD:EE:FF',
      '5AG0000001',
      generation: 'gen5',
    );
    await PairedDevice.clear();
    expect(await PairedDevice.load(), isNull);
    // Re-pairing after a clear starts with no generation at all.
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', null);
    expect((await PairedDevice.load())!.generation, isNull);
  });

  test('junk serials still sanitize to null on load', () async {
    SharedPreferences.setMockInitialValues({
      'paired_remote_id': 'AA:BB:CC:DD:EE:FF',
      'paired_serial': '?*',
    });
    expect((await PairedDevice.load())!.serial, isNull);
  });

  test('forget and re-pair the same band keeps the wearing choice', () async {
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', null, generation: 'gen5');
    await LocalDb.setDeviceWearing(Wearing.bicep);
    final ts = (await LocalDb.deviceRow())!['wearing_set_ts'];
    await PairedDevice.clear();
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', null, generation: 'gen5');
    expect(await LocalDb.deviceWearingRaw(), Wearing.bicep);
    expect((await LocalDb.deviceRow())!['wearing_set_ts'], ts);
  });

  test('a different band after a forget starts at the default', () async {
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', null, generation: 'gen5');
    await LocalDb.setDeviceWearing(Wearing.bicep);
    await PairedDevice.clear();
    final t0 = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await PairedDevice.save('11:22:33:44:55:66', null, generation: 'gen5');
    expect(await LocalDb.deviceWearingRaw(), Wearing.wrist);
    expect((await LocalDb.deviceRow())!['wearing_set_ts'], greaterThanOrEqualTo(t0));
  });

  test('replacing the band without a forget starts at the default', () async {
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', null, generation: 'gen5');
    await LocalDb.setDeviceWearing(Wearing.bicep);
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', '4C2248092');
    expect(await LocalDb.deviceWearingRaw(), Wearing.bicep);
    final t0 = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await PairedDevice.save('11:22:33:44:55:66', null, generation: 'gen5');
    expect(await LocalDb.deviceWearingRaw(), Wearing.wrist);
    expect((await LocalDb.deviceRow())!['wearing_set_ts'], greaterThanOrEqualTo(t0));
  });

  test('a band paired in between does not cost the first its wearing choice',
      () async {
    const a = 'AA:BB:CC:DD:EE:FF', b = '11:22:33:44:55:66';
    await PairedDevice.save(a, null, generation: 'gen5');
    await LocalDb.setDeviceWearing(Wearing.bicep);
    await PairedDevice.clear();
    await PairedDevice.save(b, null, generation: 'gen5');
    final bTs = (await LocalDb.deviceRow())!['wearing_set_ts'];
    await PairedDevice.clear();
    await PairedDevice.save(a, null, generation: 'gen5');
    expect(await LocalDb.deviceWearingRaw(), Wearing.bicep);
    expect((await LocalDb.deviceRow())!['wearing_set_ts'], isNotNull);
    // And the one in between keeps its own.
    await PairedDevice.clear();
    await PairedDevice.save(b, null, generation: 'gen5');
    expect(await LocalDb.deviceWearingRaw(), Wearing.wrist);
    expect((await LocalDb.deviceRow())!['wearing_set_ts'],
        greaterThanOrEqualTo(bTs as int));
  });

  test('re-pairing the last band is no replacement when an older one left a '
      'choice', () async {
    const b = '11:22:33:44:55:66';
    // An older build moved from an arm-worn band to this one without a stamp.
    SharedPreferences.setMockInitialValues({
      LocalDb.kPendingWornOnPref: [
        'AA:BB:CC:DD:EE:FF', '${Wearing.bicep}', '1786000000',
      ],
    });
    await LocalDb.upsertDevice(remoteId: b, adapterId: 'gen5');
    await PairedDevice.clear();
    await PairedDevice.save(b, null, generation: 'gen5');
    expect(await LocalDb.deviceWearingRaw(), Wearing.wrist);
    expect((await LocalDb.deviceRow())!['wearing_set_ts'], isNull);
  });

  test('a wrist band replaced by a wrist band keeps its days calibrated',
      () async {
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', null, generation: 'gen5');
    await PairedDevice.save('11:22:33:44:55:66', null, generation: 'gen5');
    expect(await LocalDb.deviceWearingRaw(), Wearing.wrist);
    expect((await LocalDb.deviceRow())!['wearing_set_ts'], isNull);
  });

  test('charge history restarts with a different band, not a re-pair',
      () async {
    final db = await LocalDb.instance;
    Future<void> charge(int ts, int mv) async {
      await db.insert('band_events', {
        'hex': 'charge$ts',
        'event_id': 7,
        'name': 'CHARGING_ON',
        'ts': ts,
        'payload_json': '{}',
        'captured_at': ts * 1000,
      });
      await db.insert('band_battery',
          {'ts': ts, 'charging': 1, 'millivolts': mv, 'source': 'event'});
    }

    Future<(Object?, Object?)> health() async {
      final h = await LocalDb.batteryHealth();
      return (h['charge_cycles'], h['full_charge_mv']);
    }

    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', null, generation: 'gen5');
    await charge(now - 86400, 4300);
    await PairedDevice.clear();
    await PairedDevice.save('AA:BB:CC:DD:EE:FF', null, generation: 'gen5');
    expect(await health(), (1, 4300));

    await PairedDevice.clear();
    await PairedDevice.save('11:22:33:44:55:66', null, generation: 'gen5');
    expect(await health(), (0, null));
    await charge(now + 60, 4200);
    expect(await health(), (1, 4200));
    await db.delete('band_events');
    await db.delete('band_battery');
  });

  test('a restore before any pairing hands the wearing choice to the next band',
      () async {
    final dir = await databaseFactory.getDatabasesPath();
    final srcPath = p.join(dir, 'paired_device_restore_src.db');
    await databaseFactory.deleteDatabase(srcPath);
    final src = await databaseFactory.openDatabase(srcPath);
    await src.execute('CREATE TABLE device (id TEXT PRIMARY KEY, '
        'remote_id TEXT, wearing INTEGER, wearing_set_ts INTEGER)');
    await src.insert('device', {
      'id': LocalDb.kPrimaryDeviceId,
      'remote_id': 'OLD-PHONE-UUID',
      'wearing': Wearing.bicep,
      'wearing_set_ts': 1786000000,
    });
    await src.close();

    await LocalDb.importFromDbFile(srcPath);
    await PairedDevice.save('NEW-PHONE-UUID', null, generation: 'gen5');
    expect(await LocalDb.deviceWearingRaw(), Wearing.bicep);
    expect((await LocalDb.deviceRow())!['wearing_set_ts'], 1786000000);
    await databaseFactory.deleteDatabase(srcPath);
  });
}
