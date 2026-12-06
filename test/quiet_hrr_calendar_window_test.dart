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
    final db = await LocalDb.instance;
    await db.delete('metric_series');
    await db.delete('decoded_onehz');
  });

  test('levels older than 28 calendar days are dropped after a wear gap',
      () async {
    for (var d = 1; d <= 30; d++) {
      await LocalDb.putMetricSeriesValue(
          '2026-01-${d.toString().padLeft(2, '0')}', 'quiet_hrr', 0.18);
    }
    // ten weeks later the whole old window is stale
    expect(await quietHrrLevelsBefore('2026-04-10', null), isEmpty);
    // recent days alongside stale ones: only the recent ones remain
    await LocalDb.putMetricSeriesValue('2026-04-08', 'quiet_hrr', 0.12);
    await LocalDb.putMetricSeriesValue('2026-04-09', 'quiet_hrr', 0.13);
    expect(await quietHrrLevelsBefore('2026-04-10', null), [0.12, 0.13]);
  });

  // boundary check across a month edge: the oldest in-window day is kept, the
  // day before it dropped. Not a DST test; the day math is calendar-based.
  test('a hole mid-window shortens the window, not the row count', () async {
    for (var i = 1; i <= 10; i++) {
      await LocalDb.putMetricSeriesValue(
          '2026-01-${i.toString().padLeft(2, '0')}', 'quiet_hrr', 0.18);
    }
    for (var i = 25; i <= 30; i++) {
      await LocalDb.putMetricSeriesValue('2026-01-$i', 'quiet_hrr', 0.18);
    }
    // 16 rows; cutoff is 2026-01-03, so Jan 1-2 fall outside
    expect(await quietHrrLevelsBefore('2026-01-31', null), hasLength(14));
  });

  test('28-day boundary keeps the oldest in-window day, drops the one before',
      () async {
    await LocalDb.putMetricSeriesValue('2026-02-19', 'quiet_hrr', 0.21);
    await LocalDb.putMetricSeriesValue('2026-02-20', 'quiet_hrr', 0.22);
    await LocalDb.putMetricSeriesValue('2026-03-19', 'quiet_hrr', 0.23);
    expect(
        await quietHrrLevelsBefore('2026-03-20', null), [0.22, 0.23]);
  });

  test('engine gates count only calendar-window levels',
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

  test('pending count ignores stale substrate days, keeps in-window ones',
      () async {
    final db = await LocalDb.instance;
    Future<void> raw(String d) async {
      final q = d.split('-').map(int.parse).toList();
      final t = DateTime(q[0], q[1], q[2], 9).millisecondsSinceEpoch ~/ 1000;
      await db.insert('decoded_onehz', {
        'device_id': '',
        'ts_ms': t * 1000,
        'rec_ts': t,
        'counter': t,
        'hr': 62,
        'ax': 0.0,
        'ay': 0.0,
        'az': 1.0,
        'device_family': 'gen4',
      });
    }

    final engine = DerivationEngine();
    for (final d in ['2026-02-01', '2026-02-02', '2026-02-03']) {
      await raw(d);
    }
    // three underived days, all older than the 28 day window: not pending
    expect(await engine.debugQuietLevelUnreachable('2026-04-10'), isTrue);
    for (final d in ['2026-04-05', '2026-04-06', '2026-04-07']) {
      await raw(d);
    }
    // three underived days inside the window can still add levels
    expect(await engine.debugQuietLevelUnreachable('2026-04-10'), isFalse);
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
