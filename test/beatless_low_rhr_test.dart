// Half an hour of a night where the band reports ~45 bpm and hands over no
// beats: resting HR must come from the rest of the night.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/synthetic_day.dart';

const String _day = '2026-10-04';
const Profile _profile =
    Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');

Future<double?> _rhr(String db, void Function(SyntheticDay) edit) async {
  await LocalDb.close();
  LocalDb.dbName = db;
  final path = p.join(await databaseFactory.getDatabasesPath(), db);
  await databaseFactory.deleteDatabase(path);
  final synth = SyntheticDay(DateTime(2026, 10, 4));
  edit(synth);
  for (final (raws, samples) in synth.primaryBatches()) {
    await LocalDb.commitSyncBatch(raws, samples);
  }
  await DerivationEngine().runDays(_profile, {_day}, force: true);
  final row = await LocalDb.dayResult(_day);
  await LocalDb.close();
  await databaseFactory.deleteDatabase(path);
  return (row?['rhr'] as num?)?.toDouble();
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('a low stretch with no beats does not become the resting HR', () async {
    final clean = await _rhr('beatless_clean_test.db', (_) {});
    final loose = await _rhr('beatless_loose_test.db', (s) {
      final from = SyntheticDay.sec(DateTime(2026, 10, 4, 4));
      for (var t = from; t < from + 1800; t++) {
        s.hr[t] = 35;
        s.rr[t] = const [];
      }
    });
    expect(clean, isNotNull);
    expect(loose, isNotNull);
    expect(loose!, closeTo(clean!, 2));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
