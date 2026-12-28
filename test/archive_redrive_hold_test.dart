// The archive replay runs on a budget and can stop in the middle of an old day.
// Derived then, that day would be scored on half its night, locked, and its
// rows pruned; it has to wait until the replay is done.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// An old-firmware v12 record at its 88-byte length.
String _v12(int counter, int ts) {
  final b = Uint8List(88);
  final d = ByteData.sublistView(b);
  b[0] = 0x2F;
  b[1] = 12;
  d.setUint32(3, counter, Endian.little);
  d.setUint32(7, ts, Endian.little);
  b[17] = 60;
  d.setFloat32(44, 1.0, Endian.little);
  return b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    LocalDb.dbName = 'archive_redrive_hold_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('a day the replay has half filled is neither derived nor pruned',
      () async {
    final noon = DateTime(2025, 7, 1, 12);
    final t0 = noon.millisecondsSinceEpoch ~/ 1000;
    final day = dayLabelOf(noon);
    for (var i = 0; i < 600; i++) {
      await LocalDb.archiveRawRecord(ArchiveRecord(
        counter: i,
        hex: _v12(i, t0 + i),
        packetType: 0x2F,
        capturedAt: (t0 + 700) * 1000,
        reason: 'undecodable_rec_v12',
      ));
    }
    // The data edge, ten days on.
    final edge = t0 + 10 * 86400;
    await LocalDb.commitSyncBatch(
      [
        RawRecord(
          counter: 9000, packetType: 0x2F, hex: '2f18aabbccdd',
          capturedAt: edge * 1000, recTs: edge,
        ),
      ],
      <Sample?>[
        Sample(
          tsEpoch: edge, counter: 9000, hr: 62, ax: 0.1, ay: 0.2, az: 0.9,
          spo2RedRaw: 100, spo2IrRaw: 200, skinTempRaw: 300,
        ),
      ],
    );
    Future<int> stored() async => (await (await LocalDb.instance).rawQuery(
          'SELECT COUNT(*) AS n FROM decoded_onehz '
          'WHERE rec_ts BETWEEN ? AND ?',
          [t0, t0 + 599],
        ))
            .single['n'] as int;

    expect(await LocalDb.archiveRedriveUnfinished(), isFalse);
    // Out of budget after the first page of 500.
    expect(await LocalDb.redriveArchiveOnce(budget: Duration.zero), 500);
    expect(await LocalDb.archiveRedriveUnfinished(), isTrue);

    // A background pass, which does not carry the replay on.
    await DerivationEngine(background: true).run(const Profile(), heavy: true);
    expect(await LocalDb.dayResult(day), isNull);
    expect(await stored(), 500);

    expect(await LocalDb.redriveArchiveOnce(), 100);
    expect(await LocalDb.archiveRedriveUnfinished(), isFalse);
    await DerivationEngine(background: true).run(const Profile(), heavy: true);
    expect(await LocalDb.dayResult(day), isNotNull);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
