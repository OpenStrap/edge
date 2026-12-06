// quiet_hrr "trailing 28 days" is calendar days, not the last 28 rows: after
// a wear gap the stale levels must not be priced as the current quiet level.
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/quiet_level.dart';
import 'package:openstrap_edge/data/db.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_quiet_calendar_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  setUp(() async {
    await (await LocalDb.instance).delete('metric_series');
  });

  test('levels older than 28 calendar days are dropped after a wear gap',
      () async {
    for (var d = 1; d <= 30; d++) {
      await LocalDb.putMetricSeriesValue(
          '2026-01-${d.toString().padLeft(2, '0')}', 'quiet_hrr', 0.18);
    }
    // ten weeks later the whole old window is stale
    expect(await quietHrrLevelsBefore('2026-04-10', null), isEmpty);
    // a day or two after the last row, the levels still count
    expect(await quietHrrLevelsBefore('2026-01-31', null), hasLength(28));
    // recent days alongside stale ones: only the recent ones remain
    await LocalDb.putMetricSeriesValue('2026-04-08', 'quiet_hrr', 0.12);
    await LocalDb.putMetricSeriesValue('2026-04-09', 'quiet_hrr', 0.13);
    expect(await quietHrrLevelsBefore('2026-04-10', null), [0.12, 0.13]);
  });

  // boundary check across a month edge: the oldest in-window day is kept, the
  // day before it dropped. Not a DST test; the day math is calendar-based.
  test('28-day boundary keeps the oldest in-window day, drops the one before',
      () async {
    await LocalDb.putMetricSeriesValue('2026-02-19', 'quiet_hrr', 0.21);
    await LocalDb.putMetricSeriesValue('2026-02-20', 'quiet_hrr', 0.22);
    await LocalDb.putMetricSeriesValue('2026-03-19', 'quiet_hrr', 0.23);
    expect(
        await quietHrrLevelsBefore('2026-03-20', null), [0.22, 0.23]);
  });

  test('engine gates and sweep window count only calendar-window levels',
      () async {
    for (var d = 1; d <= 5; d++) {
      await LocalDb.putMetricSeriesValue(
          '2026-01-${d.toString().padLeft(2, '0')}', 'quiet_hrr', 0.18);
    }
    final engine = DerivationEngine();
    // right after the levels they count: not unreachable
    expect(await engine.debugQuietLevelUnreachable('2026-01-10'), isFalse);
    // after a wear gap the stale levels no longer count, so unreachable
    expect(await engine.debugQuietLevelUnreachable('2026-04-10'), isTrue);
    // an owed marker must not stay wedged on stale levels either
    final blocked = {
      'scalars': {'strain': null},
      'absent_notes': {'strain': 'need_baseline:quiet_hrr'},
    };
    expect(await engine.debugQuietRepassOwed('2026-04-10', blocked), isFalse);
    expect(await engine.debugQuietRepassOwed('2026-01-10', blocked), isTrue);
  });

  test('the scorer abstains on stale levels after a wear gap', () async {
    for (var d = 1; d <= 10; d++) {
      await LocalDb.putMetricSeriesValue(
          '2026-01-${d.toString().padLeft(2, '0')}', 'quiet_hrr', 0.18);
    }
    expect((await personalQuietLevelBefore('2026-01-11')).value, isNotNull);
    expect((await personalQuietLevelBefore('2026-04-10')).value, isNull);
  });
}
