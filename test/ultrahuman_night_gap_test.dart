// A ring record with no usable HR inside the night (off the finger, a sensor
// error) is an off-skin sample to the HR-led window, not a hole that ends it.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/inputs/ultrahuman_inputs.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/synthetic_day.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'ultrahuman_night_gap_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('three no-contact records at 04:00 do not cut the night', () async {
    final d = SyntheticDay(DateTime(2026, 10, 4));
    final lost = SyntheticDay.sec(DateTime(2026, 10, 4, 4));
    for (final b in d.ultrahumanRecords()) {
      final ts = parseUltrahumanRecord(b, 0)!.tsA;
      if (ts >= lost && ts < lost + 900) b[7] = kUltrahumanHrQualityNoContact;
      await LocalDb.archiveRawRecord(
        ArchiveRecord(
          hex: b.map((x) => x.toRadixString(16).padLeft(2, '0')).join(),
          packetType: 0,
          recTs: ts,
          capturedAt: ts * 1000,
          reason: 'ultrahuman_record',
        ),
        deviceId: 'ring',
      );
    }

    final night = (await ultrahumanNight(
        'ring', SyntheticDay.sec(d.start), SyntheticDay.sec(d.end)))!;
    expect((night.onsetSec - SyntheticDay.sec(d.sleepOnset)).abs(),
        lessThanOrEqualTo(25 * 60));
    expect((night.offsetSec - SyntheticDay.sec(d.sleepOffset)).abs(),
        lessThanOrEqualTo(20 * 60));
    // The lost quarter hour is no stage of ours.
    final gap = night.epochs.where((e) => e.stage == 'unobserved').single;
    expect((gap.startSec, gap.endSec), (lost, lost + 900));
  });
}
