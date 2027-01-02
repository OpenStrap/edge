// sparseHrRecTsMaxByDay / ouraRecTsMaxByDay now take one MAX(rec_ts) per
// 15 minutes from SQL instead of every row. Differential check against the
// old per-row walk, kept here as the oracle. Run under several TZ values.
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/inputs/garmin_inputs.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<Map<String, int>> _oldSparse(String family, String id,
    {String where = 'hr > 0'}) async {
  final db = await LocalDb.instance;
  final out = <String, int>{};
  var end = -1, last = 0;
  String? day;
  for (final r in await db.rawQuery(
    'SELECT rec_ts FROM decoded_onehz WHERE device_id = ? '
    'AND device_family = ? AND $where ORDER BY rec_ts',
    [id, family],
  )) {
    final t = (r['rec_ts'] as num).toInt();
    if (t >= end) {
      if (day != null) out[day] = last;
      final dt = DateTime.fromMillisecondsSinceEpoch(t * 1000);
      day = dayLabelOf(dt);
      end = DateTime(dt.year, dt.month, dt.day + 1).millisecondsSinceEpoch ~/ 1000;
    }
    last = t;
  }
  if (day != null) out[day] = last;
  return out;
}

Future<Map<String, int>> _oldOura(String id) async {
  final out = await _oldSparse('oura', id);
  final db = await LocalDb.instance;
  for (final r in await db.rawQuery(
    'SELECT rec_ts FROM decoded_onehz WHERE device_id = ? AND device_family = ? '
    'AND skin_temp_c >= 30 AND skin_temp_c <= 42 ORDER BY rec_ts',
    [id, 'oura'],
  )) {
    final t = (r['rec_ts'] as num).toInt();
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t * 1000));
    if (t > (out[day] ?? 0)) out[day] = t;
  }
  return out;
}

void main() {
  late int n;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'rec_ts_max_bucket_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    n = 0;
  });
  tearDownAll(() async => LocalDb.close());

  Future<void> put(String id, String fam, int t, int hr, double? temp) async {
    final db = await LocalDb.instance;
    await db.rawInsert(
      'INSERT OR REPLACE INTO decoded_onehz '
      '(device_id, ts_ms, rec_ts, counter, hr, skin_temp_c, device_family) '
      'VALUES (?,?,?,?,?,?,?)',
      [id, t * 1000, t, n++, hr, temp, fam],
    );
  }

  test('empty and single', () async {
    expect(await sparseHrRecTsMaxByDay('garmin', 'none'), isEmpty);
    expect(await ouraRecTsMaxByDay('none'), isEmpty);
    await put('one', 'garmin', 1760000000, 60, null);
    expect(await sparseHrRecTsMaxByDay('garmin', 'one'),
        await _oldSparse('garmin', 'one'));
  });

  test('seeded random, around local midnights and DST', () async {
    final rnd = Random(7);
    // Spring/autumn transitions for several zones plus plain days.
    final anchors = [
      DateTime(2026, 3, 8), DateTime(2026, 3, 29), DateTime(2026, 10, 25),
      DateTime(2026, 11, 1), DateTime(2026, 6, 1),
    ];
    for (var k = 0; k < 300; k++) {
      final a = anchors[rnd.nextInt(anchors.length)];
      final base = a.millisecondsSinceEpoch ~/ 1000 + rnd.nextInt(5 * 86400) - 86400;
      final fam = k.isEven ? 'garmin' : 'oura';
      final hr = rnd.nextInt(5) == 0 ? 0 : 50 + rnd.nextInt(60);
      final temp = rnd.nextInt(3) == 0 ? 25.0 + rnd.nextInt(20) : null;
      await put('r', fam, base, hr, temp);
      // Rows hugging the local midnight and the 900 s bucket edge.
      if (k % 10 == 0) {
        final mid = DateTime(a.year, a.month, a.day + rnd.nextInt(4))
                .millisecondsSinceEpoch ~/
            1000;
        for (final d in [-901, -900, -1, 0, 1, 899, 900]) {
          await put('r', fam, mid + d, 70, 33.0);
        }
      }
    }
    for (final fam in ['garmin', 'oura']) {
      expect(await sparseHrRecTsMaxByDay(fam, 'r'), await _oldSparse(fam, 'r'));
    }
    expect(await ouraRecTsMaxByDay('r'), await _oldOura('r'));
  });

  test('epoch boundary and a midnight inside a bucket (historic offsets)', () async {
    // -1/0 sit either side of the epoch; 62988269/70 straddle local midnight
    // in Africa/Monrovia (-00:44:30 until 1972), run with that TZ too.
    for (final t in [-1, 0, 62988269, 62988270]) {
      await put('edge', 'oura', t, 70, 33.0);
    }
    expect(await sparseHrRecTsMaxByDay('oura', 'edge'),
        await _oldSparse('oura', 'edge'));
    expect(await ouraRecTsMaxByDay('edge'), await _oldOura('edge'));
  });

  test('beats alone put a day up, at their own times, when they make a heart rate',
      () async {
    final db = await LocalDb.instance;
    Future<Map<String, int>> days(String id, int rec, List<int> atSec,
        {int rr = 1000}) async {
      for (final (i, t) in atSec.indexed) {
        await db.rawInsert(
          'INSERT INTO decoded_rr (device_id, ts_ms, rec_ts, beat_index, '
          'rr_ts_ms, rr_ms, device_family) VALUES (?,?,?,?,?,?,?)',
          [id, rec * 1000, rec, i, t * 1000, rr, 'oura'],
        );
      }
      return ouraRecTsMaxByDay(id);
    }

    final mid = DateTime(2026, 6, 2).millisecondsSinceEpoch ~/ 1000;
    final five = [for (var i = 5; i > 0; i--) mid - i];
    // The record is stamped after midnight, its beats are the day before's.
    expect(await days('beats', mid + 1, five), {'2026-06-01': mid - 1});
    expect(await days('few', mid, five.sublist(1)), isEmpty);
    expect(await days('wild', mid, five, rr: 3000), isEmpty);
    expect(await days('split', mid, [for (final t in five) t + 3]), isEmpty,
        reason: 'neither 5-minute bucket has enough');
  });

  test('a year of 60 s rows stays correct and returns 365 days', () async {
    final db = await LocalDb.instance;
    final start = DateTime(2026, 1, 1).millisecondsSinceEpoch ~/ 1000;
    final b = db.batch();
    for (var i = 0; i < 365 * 1440; i++) {
      final t = start + i * 60;
      b.rawInsert(
        'INSERT OR REPLACE INTO decoded_onehz '
        '(device_id, ts_ms, rec_ts, counter, hr, device_family) '
        'VALUES (?,?,?,?,?,?)',
        ['year', t * 1000, t, 1000000 + i, 60, 'garmin'],
      );
    }
    await b.commit(noResult: true);
    final sw = Stopwatch()..start();
    final got = await sparseHrRecTsMaxByDay('garmin', 'year');
    final newMs = sw.elapsedMilliseconds;
    sw
      ..reset()
      ..start();
    final old = await _oldSparse('garmin', 'year');
    // ignore: avoid_print
    print('new ${newMs}ms old ${sw.elapsedMilliseconds}ms');
    expect(got, old);
    expect(got.length, greaterThanOrEqualTo(364));
  });
}
