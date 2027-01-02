// What the rough-night card is told about a drink, read from the store: only a
// settled night is asked about, and one the user already logged is not.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart'
    show CycleLog, CyclePeriod, cycleDayOf;
import 'package:openstrap_edge/data/cycle_store.dart';
import 'package:openstrap_edge/data/day_label.dart' show todayLabel;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/ui2/screens/rough_night.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Repo extends LocalRepository {
  final journal = <String, List<String>>{};
  double? units;
  String overnight = 'ready';
  bool failReads = false;

  var cycleReads = 0;
  @override
  Future<CycleRecord> getCycle() async {
    cycleReads++;
    final t = cycleDayOf(todayLabel());
    return CycleRecord(CycleLog(periods: [
      for (final ago in [110, 82, 54, 26]) CyclePeriod(t - ago, t - ago + 4),
    ]));
  }

  @override
  Future<Map<String, dynamic>> getToday() async => {
    'status': {'overnight_state': overnight},
  };
  @override
  Future<List<Map<String, dynamic>>> getJournal({String range = '30d'}) async {
    if (failReads) throw StateError('disk');
    return [
      for (final e in journal.entries)
        {'date': e.key, 'tags': e.value, 'note': ''},
    ];
  }
  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(
    String date,
  ) async => {
    if (units != null && date == '2026-09-09')
      'alcohol_units': JournalMetricValue(units!),
  };
}

/// Nine ordinary nights, then a high resting heart rate and a low HRV with the
/// skin temperature where it always is.
final _nights = <String, (double, double, double, double)>{
  for (var i = 1; i <= 9; i++)
    '2026-09-0$i': (58.0 + i % 3, 50.0 - i % 4, 30.0 + i % 3, (i % 3 - 1) / 10),
  '2026-09-10': (75.0, 20.0, 31.0, 0.0),
};

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_rough_night_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    for (final MapEntry(key: day, value: v) in _nights.entries) {
      await LocalDb.putMetricSeriesValue(day, 'rhr', v.$1);
      await LocalDb.putMetricSeriesValue(day, 'rmssd', v.$2);
      await LocalDb.putMetricSeriesValue(day, 'dip_pct', v.$3);
      await LocalDb.putMetricSeriesValue(day, 'skin_temp_z', v.$4);
    }
  });
  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  Future<RoughNightDrink> read(_Repo repo) async => (await loadRoughNight(
    repo,
    '2026-09-10',
    now: DateTime(2026, 9, 10, 12),
  ))!.drink;

  test('asks once today has settled, and not before', () async {
    final repo = _Repo();
    expect(await read(repo), RoughNightDrink.ask);
    repo.overnight = 'building';
    expect(await read(repo), RoughNightDrink.none);
  });

  test('an unreadable journal is kept apart from a night that does not fit',
      () async {
    final repo = _Repo()..failReads = true;
    expect(await read(repo), RoughNightDrink.unread);
    repo.overnight = 'building';
    expect(await read(repo), RoughNightDrink.none);
  });

  test('a drink logged on the evening before counts', () async {
    final repo = _Repo()..journal['2026-09-09'] = ['alcohol'];
    expect(await read(repo), RoughNightDrink.yes);
    expect(await read(_Repo()..units = 2), RoughNightDrink.yes);
    // On the wake day it belongs to the night that follows.
    final later = _Repo()..journal['2026-09-10'] = ['alcohol'];
    expect(await read(later), RoughNightDrink.ask);
  });

  test('with cycle tracking off, her cycle is neither read nor mentioned',
      () async {
    final repo = _Repo();
    Future<Iterable<String>> luteal(bool cycle) async => (await loadRoughNight(
          repo,
          '2026-09-10',
          now: DateTime(2026, 9, 10, 12),
          cycle: cycle,
        ))!.knows.where((k) => k.contains('luteal'));
    expect(await luteal(true), hasLength(1));
    repo.cycleReads = 0;
    expect(await luteal(false), isEmpty);
    expect(repo.cycleReads, 0);
  });
}
