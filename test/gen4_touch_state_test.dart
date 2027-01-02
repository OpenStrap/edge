// WHOOP 4 touch sensor: the state in a v24 record's inner[14] reaches
// Sample.touchState and decoded_onehz.touch_state on both decode paths, NULL
// wherever it is unknown, and no derive read asks for it.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/gen4_touch_state.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// The v24 record from gen4_skin_temp_cand_test.dart. inner[14] is 0x54.
const _v24 =
    '2f1805f13ced01c261d2698848805454016202d802f5010000000000609f0fff80de233d'
    '3dda19be5c87a9be7b14803f0020dc463dda19be5c87a9be7b14803f16028402bc028602'
    '5e01000b010c020c0000000000370001510c000000000000';

// inner[14] -> stored code. The low bits are not part of the state.
const _codes = {0x08: 0, 0x54: 1, 0x40: 1, 0x80: 2, 0x84: 2};

// No state bit, and two at once: unknown, never "not touching".
const _unknown = [0x00, 0x14, 0x48, 0xc0];

/// [_v24] with inner[14] = [status], [sec] seconds later.
String _hex(int status, {int sec = 0}) {
  final b = proto.hexToBytes(_v24);
  b[14] = status;
  b[7] += sec; // low byte of the u32 timestamp, 0xc2: room for 61
  return [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();
}

Sample _map(String hex) {
  final b = proto.hexToBytes(hex);
  return sampleFromGen4Historical(
    proto.FirmwareAwareR24Decoder().decode(b)!,
    b,
  );
}

RawRecord _raw(String hex, int ts, int counter) => RawRecord(
  counter: counter,
  packetType: 0x2f,
  hex: hex,
  capturedAt: ts * 1000,
  recTs: ts,
);

/// Insert one record per status, a second apart. [live] hands over the drain's
/// own sample; without it insertRecord decodes the hex itself.
Future<void> _insert(List<int> statuses, {required bool live}) async {
  for (final (i, status) in statuses.indexed) {
    final hex = _hex(status, sec: i);
    final s = _map(hex);
    await LocalDb.insertRecord(_raw(hex, s.tsEpoch, i + 1), live ? s : null);
  }
}

Future<List<Object?>> _stored() async => [
  for (final r in await (await LocalDb.instance).query(
    'decoded_onehz',
    columns: ['touch_state'],
    orderBy: 'rec_ts',
  ))
    r['touch_state'],
];

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  late Directory tmp;

  Future<void> dropDb() async => databaseFactory.deleteDatabase(
    p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
  );

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = await Directory.systemTemp.createTemp('openstrap_touch_');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    LocalDb.dbName = 'openstrap_gen4_touch_state_test.db';
  });

  setUp(() async {
    await LocalDb.close();
    await dropDb();
  });

  tearDownAll(() async {
    await LocalDb.close();
    await dropDb();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('each state maps to its fixed code, anything else to null', () {
    _codes.forEach((status, code) {
      expect(_map(_hex(status)).touchState, code, reason: '$status');
    });
    for (final status in _unknown) {
      expect(_map(_hex(status)).touchState, isNull, reason: '$status');
    }
  });

  test('another record version or length has no state', () {
    final b = proto.hexToBytes(_v24);
    expect(gen4TouchStateCode(b), 1);
    expect(gen4TouchStateCode(b.sublist(0, 95)), isNull);
    b[1] = 25;
    expect(gen4TouchStateCode(b), isNull);
  });

  test('a re-stamped sample keeps its state', () {
    expect(_map(_hex(0x08)).copyWith(tsEpoch: 1785000000).touchState, 0);
  });

  for (final live in [true, false]) {
    test('${live ? 'the live drain' : 'a raw replay'} stores it, unknown as '
        'NULL', () async {
      await _insert([0x08, 0x40, 0x80, 0x00, 0x48], live: live);
      expect(await _stored(), [0, 1, 2, null, null]);
      final row = (await (await LocalDb.instance).query(
        'decoded_onehz',
        orderBy: 'rec_ts',
        limit: 1,
      )).single;
      expect(Sample.fromDecodedRow(row).touchState, 0);
    });
  }

  test('a record from another band stores NULL', () async {
    await LocalDb.insertRecord(
      _raw('feed01', 1785000000, 1),
      Sample(tsEpoch: 1785000000, counter: 1, hr: 60, stepCount: 5),
    );
    expect(await _stored(), [null]);
  });

  test('a database without the column gains it: old rows stay NULL, no schema '
      'version is spent', () async {
    await _insert([0x08], live: true);
    var db = await LocalDb.instance;
    final before = (await db.query('decoded_onehz')).single;
    final version = await db.getVersion();
    await db.execute('ALTER TABLE decoded_onehz DROP COLUMN touch_state');
    await LocalDb.close();

    db = await LocalDb.instance;
    expect(
      (await db.query('decoded_onehz')).single,
      {...before, 'touch_state': null},
      reason: 'the row is otherwise untouched',
    );
    expect(await db.getVersion(), version);

    await _insert([0x08, 0x80], live: true);
    expect(await _stored(), [0, 2], reason: 'new records fill it');
  });

  test('a backup restores every state, and one without the column restores as '
      'unknown', () async {
    await _insert([0x08, 0x40, 0x80, 0x00], live: true);
    final snapshot = await LocalDb.exportCopy();
    addTearDown(() => databaseFactory.deleteDatabase(snapshot));

    await (await LocalDb.instance).delete('decoded_onehz');
    await LocalDb.importFromDbFile(snapshot);
    expect(await _stored(), [0, 1, 2, null]);

    final old = await databaseFactory.openDatabase(snapshot);
    await old.execute('ALTER TABLE decoded_onehz DROP COLUMN touch_state');
    await old.close();
    await (await LocalDb.instance).delete('decoded_onehz');
    await LocalDb.importFromDbFile(snapshot);
    expect(await _stored(), [null, null, null, null]);
  });

  test('the derive read does not ask for it', () async {
    await _insert([0x08], live: true);
    final rows = await LocalDb.decodedOneHzBatchByRecTsRange(
      limit: 10,
      fromRecTs: 0,
      toRecTs: 4000000000,
    );
    expect(rows.single.containsKey('touch_state'), isFalse);
  });
}
