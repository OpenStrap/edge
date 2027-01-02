// An average healthy 35-year-old on an Oura ring, minted as ring records,
// synced through the real adapter and derived by the real engine. Prints what
// comes out, and holds the day to it: heart rate all day (from beats where
// there is no reading), the ring's own sleep window and circadian rhythm
// served; strain and calories off its readings, and absent without them.
//
// DAYS=n (default 7). Run twice: with daytime HR as 0x86 bursts, and with only
// 0x80 beats by day, as a Gen 3 ring sent it. Synthetic (rule R6): not a real
// ring.
// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/oura_link.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/fake_oura_ring.dart';

final int _n = int.parse(Platform.environment['DAYS'] ?? '7');
const _ringId = 'oura-avg';
const _key = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
const _profile = Profile(ageYears: 35, weightKg: 72, heightCm: 174, sex: 'm');
int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;

/// 480 minutes, 23:00-07:00: wake 38, light 264, deep 72, REM 106.
/// Codes 0 deep, 1 light, 2 rem, 3 wake.
const List<(int, int)> _night = [
  (3, 10), (1, 25), (0, 30), (1, 25), (2, 10), //
  (1, 25), (0, 25), (1, 30), (2, 18), (3, 6), //
  (1, 45), (0, 17), (1, 25), (2, 25), (3, 7), //
  (1, 55), (2, 28), (3, 5), (1, 34), (2, 25), (3, 10),
];

void main() {
  for (final aohr in [true, false]) {
    test('average person on an Oura ring, daytime ${aohr ? 'readings' : 'beats only'}',
        () => _run(aohr),
        timeout: const Timeout(Duration(minutes: 9)));
  }
}

Future<void> _run(bool aohr) async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_avg_person_$aohr.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));

    final rng = math.Random(35);
    double gauss() =>
        math.sqrt(-2 * math.log(1 - rng.nextDouble())) *
        math.cos(2 * math.pi * rng.nextDouble());

    final stages = [
      for (final (c, m) in _night) ...List.filled(m * 60, c),
    ];
    final ring = FakeOuraRing(key: _key, installedKey: _key);
    final t0 = _sec(DateTime(2026, 9, 30, 18));
    ring.setClockAt(t0);
    final events = <(int, List<int>)>[];
    void ev(int t, List<int> Function(int ds) build) =>
        events.add((t, build(ring.stampFor(t))));

    var sentBeats = 0, sleepBeatSq = 0.0, sleepBeatN = 0;
    final truth = <String, Map<String, Object>>{};
    for (var d = 1; d <= _n; d++) {
      final onset = _sec(DateTime(2026, 10, d - 1, 23));
      final offset = onset + stages.length;
      final nightHr = gauss() * 1.0, nightTemp = 3530 + (gauss() * 12).round();
      final spo2 = <int>[];
      final pairs = <(int, int)>[];
      final buf = <int>[];
      var clockMs = onset * 1000.0, hrSum = 0.0, sq = 0.0, nq = 0, nadir = 99.0;
      int? prev;
      for (var t = onset; t < offset; t++) {
        final st = stages[t - onset];
        final hr = const [56.0, 59.0, 63.0, 70.0][st] +
            nightHr -
            2 * (t - onset) / stages.length;
        hrSum += hr;
        while (clockMs < (t + 1) * 1000) {
          final ms = (60000 / hr +
                  25 * math.sin(2 * math.pi * 14 / 60 * clockMs / 1000) +
                  gauss() * 25)
              .round();
          clockMs += ms;
          if (prev != null) {
            final dd = (ms - prev) * (ms - prev);
            sq += dd;
            nq++;
            sleepBeatSq += dd;
            sleepBeatN++;
          }
          prev = ms;
          buf.add(ms);
          if (buf.length == 6) {
            final six = List.of(buf);
            ev(clockMs ~/ 1000, (ds) => FakeOuraRing.ibiAmplitude(ds, six));
            sentBeats += 6;
            buf.clear();
          }
        }
        spo2.add((96.5 + gauss() * 0.6).round().clamp(94, 98));
        if (spo2.length == 13) {
          final page = List.of(spo2);
          ev(t, (ds) => FakeOuraRing.spo2(ds, page));
          spo2.clear();
        }
        if ((t - onset) % 300 == 299) {
          final bpm = hrSum / 300;
          if (bpm < nadir) nadir = bpm;
          pairs.add((bpm.round(), math.sqrt(sq / nq).round()));
          hrSum = sq = 0;
          nq = 0;
          if (pairs.length == 6) {
            final six = List.of(pairs);
            ev(t, (ds) => FakeOuraRing.hrv(ds, six));
            pairs.clear();
          }
        }
      }
      for (var page = 0; page * 52 * 30 < stages.length; page++) {
        final codes = [
          for (var i = page * 52; i < (page + 1) * 52; i++)
            if (i * 30 < stages.length) stages[i * 30],
        ];
        final end = onset + (page * 52 + codes.length) * 30;
        ev(end, (ds) => FakeOuraRing.sleepPhasePage(ds, page, codes));
      }
      ev(offset + 1, FakeOuraRing.sleepSummary1);

      // The waking day, 07:00-23:00, a reading every 5 minutes. A moderate
      // 45-minute workout on days 2 and 5 of each week.
      final workout = d % 7 == 2 || d % 7 == 5;
      final w0 = _sec(DateTime(2026, 10, d, 18));
      for (var t = offset + 150; t < onset + 86400; t += 300) {
        final in_ = workout && t >= w0 && t < w0 + 2700;
        final bpm = in_ ? 140 + gauss() * 6 : 74 + gauss() * 6;
        final gq = [
          for (var i = 0; i < 14; i++)
            ((60000 / bpm + gauss() * 20).round(), 1),
        ];
        for (var i = 0; i < 14; i += 7) {
          final seven = gq.sublist(i, i + 7);
          ev(t + i ~/ 2, (ds) => FakeOuraRing.greenIbi(ds, seven));
        }
        sentBeats += 14;
        if (aohr) {
          ev(t + 20, (ds) => FakeOuraRing.aohr(ds,
              beats: [for (var i = 0; i < 5; i++) (bpm.round(), 1)]));
        }
      }
      truth['2026-10-${'$d'.padLeft(2, '0')}'] = {
        'tst_min': stages.where((s) => s != 3).length ~/ 60,
        'deep_min': stages.where((s) => s == 0).length ~/ 60,
        'hr_nadir': nadir.round(),
        'night_temp_c': nightTemp / 100,
        'workout': workout,
      };
      // Skin temperature every 5 minutes, night then day.
      for (var t = onset; t < onset + 86400; t += 300) {
        final asleep = t < offset;
        final c = asleep
            ? nightTemp + (gauss() * 8).round()
            : (3320 -
                    60 * math.sin((t - offset) / 57600 * math.pi) +
                    gauss() * 15)
                .round();
        ev(t + 7, (ds) => FakeOuraRing.tempPeriod(ds, c));
      }
    }
    events.sort((a, b) => a.$1.compareTo(b.$1));
    // The parser refuses an event frame whose length byte is over 18.
    expect(events.every((e) => e.$2[1] <= 18), isTrue);
    ring.history.addAll([for (final e in events) e.$2]);

    await LocalDb.upsertDevice(
        id: _ringId,
        adapterId: kOuraFamily,
        remoteId: 'AA:BB:CC:00:00:35',
        label: 'oura');
    final now = _sec(DateTime(2026, 10, _n, 23, 30));
    await OuraLink.instance
        .ingestForTest(_ringId, _key, ring.reply, nowSeconds: () => now);

    final db = await LocalDb.instance;
    Future<Object?> one(String sql) async =>
        (await db.rawQuery(sql)).first.values.first;
    final hrRows =
        await one('SELECT COUNT(*) FROM decoded_onehz WHERE hr > 0');
    final rrRows = await one('SELECT COUNT(*) FROM decoded_rr');
    print('AOHR=$aohr days=$_n events=${events.length} '
        'hrRows=$hrRows beats sent=$sentBeats stored=$rrRows '
        'truthRmssd=${math.sqrt(sleepBeatSq / sleepBeatN).toStringAsFixed(1)}');
    expect(hrRows as int, greaterThan(50 * _n));

    await LocalDb.setCursor(kActiveWearableCursor, _ringId);
    await LocalDb.setCursor(wearableEnabledCursor(kOuraFamily), '1');
    final ids = truth.keys.toSet();
    for (var i = 0; i < 2; i++) {
      await DerivationEngine().runDays(_profile, ids, force: true);
    }
    final last = truth.keys.last;
    final strain = <bool, List<num>>{};
    for (final id in ids) {
      final cells = await dayCells(id);
      final row = await LocalDb.dayResult(id);
      if (cells == null || row == null) {
        print('$id NO RESULT');
        continue;
      }
      final full = jsonDecode(row['payload_json'] as String) as Map;
      print('$id truth=${jsonEncode(truth[id])}');
      print('$id cells: ${[
        for (final e in cells.entries)
          '${e.key}=${e.value['class'] == 'unavailable' ? 'NA(${e.value['reason']})' : '${e.value['value']}[${e.value['class']}'
              '${e.value['provisional'] == true ? ',prov' : ''}'
              '${e.value['device_value'] == null ? '' : ',dev=${e.value['device_value']}'}]'}'
      ].join('; ')}');
      final s = full['scalars'] as Map;
      final sc = full['scalars'] as Map;
      expect(sc['worn_min'], greaterThan(20 * 60), reason: '$id day HR');
      expect(cells['sleep_window']!['class'], 'device', reason: id);
      expect(cells['sleep_window']!['value'], closeTo(480, 1), reason: id);
      final workout = truth[id]!['workout'] as bool;
      print('$id workout_suggestions=${jsonEncode(full['workout_suggestions'])}');
      // Detection runs, but one HR reading every 5 minutes is past the
      // detector's 90 s gap limit, so no span can form: [] even on a workout
      // day. That is why the cell stays unavailable.
      expect(full['workout_suggestions'], isEmpty, reason: id);
      if (cells['strain']!['class'] == 'ours') {
        (strain[workout] ??= []).add(cells['strain']!['value'] as num);
      }
      if (id == last) {
        for (final row in ['strain', 'calories']) {
          expect(cells[row]!['class'], aohr ? 'ours' : 'unavailable',
              reason: row);
        }
        expect(cells['circadian']!['class'], 'ours');
        // Awake 07:00-23:00, so the peak is mid-afternoon.
        expect(cells['circadian']!['value'], closeTo(15, 2));
      }
      // Day 2 is a cold start (no quiet level yet), so day 5 is the workout
      // held to a figure.
      if (!aohr) {
        // Not in the table, and not in what health export reads either.
        for (final k in ['strain', 'trimp', 'calories', 'calories_total']) {
          expect(sc[k], isNull, reason: '$id $k');
        }
      }
      if (aohr && workout && id == '2026-10-05') {
        expect(cells['calories']!['value'], greaterThan(200), reason: id);
      }
      print('$id day: ${[
        for (final k in ['strain', 'trimp', 'trimp_net', 'calories', 'worn_min', 'quiet_hrr', 'readiness']) '$k=${s[k]}'
      ].join(' ')} steps=${jsonEncode(full['steps'])}');
      if (id == last) {
        print('DIAG ${jsonEncode(full['readiness_absent_diag'])}');
        print('SCALARS ${jsonEncode(full['scalars'])}');
        print('BASELINES ${jsonEncode(full['baselines'])}');
        print('KEYS ${full.keys.toList()} sleep_source=${full['sleep_source']}');
        print('CROSSDAY ${jsonEncode(await crossDayAsOf(id))}');
      }
    }
    if (!aohr) return;
    expect(strain[true]!.reduce(math.min),
        greaterThan((strain[false] ?? [0]).reduce(math.max)),
        reason: 'a workout day outstrains a rest day');
}
