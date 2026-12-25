// A wearable that banks its own raw seconds (heart rate, acceleration, beats):
// its night is staged by our stager and its HRV read off its own beats, ahead
// of the hypnogram it hands over; without them nothing changes.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart' show TimeAnchor;
import 'package:openstrap_edge/ble/adapters/adapter.dart' show NeutralSample;
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/inputs/garmin_inputs.dart';
import 'package:openstrap_edge/compute/inputs/raw_inputs.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/vendor_sleep.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/synthetic_day.dart';

final _truth = SyntheticDay(DateTime(2026, 10, 4));
const _day = '2026-10-04';
const _id = 'polar-1';
const _profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');

Future<void> _put(List<NeutralSample> rows) => LocalDb.commitSyncBatch(
    const [], const [],
    deviceId: _id, deviceFamily: kPolarLoopFamily, neutrals: rows);

NeutralSample _s(int t,
        {int? hr, (double, double, double)? g, List<int> rr = const []}) =>
    NeutralSample(
        anchor: TimeAnchor.measured,
        tsEpoch: t,
        hr: hr,
        accelG: g,
        rrMs: rr,
        beatTsMs: rr.isEmpty ? null : [for (final _ in rr) t * 1000 + 500]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'raw_wearables_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(
        id: _id,
        adapterId: kPolarLoopFamily,
        remoteId: 'AA:BB:CC:00:00:09',
        label: 'Polar Loop');
    await LocalDb.setCursor(kActiveWearableCursor, _id);
    await LocalDb.setCursor(wearableEnabledCursor(kPolarLoopFamily), '1');
  });

  tearDownAll(LocalDb.close);

  test('a second keeps its heart rate, acceleration and beats whichever '
      'arrives last', () async {
    const t = 1700000000;
    await _put([_s(t, hr: 61)]);
    await _put([_s(t, g: (0.1, -0.2, 0.97))]);
    await _put([_s(t, rr: [980])]);
    await _put([_s(t, hr: 61)]); // the history, read again at the next sync
    final db = await LocalDb.instance;
    final row = (await db.query('decoded_onehz', where: 'rec_ts = $t')).single;
    expect([row['hr'], row['ax'], row['ay'], row['az']], [61, 0.1, -0.2, 0.97]);
    expect((await db.query('decoded_rr', where: 'rec_ts = $t')).single['rr_ms'],
        980);
  });

  test('sparse rows pass through; a second-by-second run is folded', () {
    Map<String, Object?> r(int t, int hr) => {'rec_ts': t, 'hr': hr};
    final sparse = [for (var i = 0; i < 20; i++) r(i * 300, 60 + i)];
    expect(thinToCadence(sparse, 300), sparse);
    final out = thinToCadence(
        [r(0, 70), for (var t = 300; t < 600; t++) r(t, 80), r(900, 90)], 300);
    expect([for (final x in out) (x['rec_ts'], x['hr'])],
        [(0, 70), (300, 80), (900, 90)]);
  });

  test('raw seconds stage the night and time its beats, ahead of the '
      "device's own", () async {
    final blocks = _truth.hypnogramBlocks();
    final from = SyntheticDay.sec(_truth.start), to = SyntheticDay.sec(_truth.end);
    // The five-minute heart rate and the hypnogram every Loop hands over.
    await _put([
      for (var t = from; t < to; t += 300)
        if (_truth.hr[t] case final int hr) _s(t, hr: hr),
    ]);
    await LocalDb.putVendorSleepEpochs([
      for (final (a, b, s) in blocks)
        VendorEpoch(a, b, s == Stage.wake ? 'wake' : s.name),
    ], deviceId: _id, source: kPolarLoopFamily, wholeNights: true);

    Future<(Map, Map<String, Map<String, Object?>>)> derive() async {
      await DerivationEngine().runDays(_profile, {_day}, force: true);
      return (
        jsonDecode((await LocalDb.dayResult(_day))!['payload_json'] as String)
            as Map,
        (await dayCells(_day))!
      );
    }

    final (before, cellsBefore) = await derive();
    expect(before['sleep_source'], 'vendor_staged');
    expect(before.containsKey('raw_night'), isFalse);
    expect(cellsBefore['sleep_stages']!['class'], isNot('ours'));
    expect(cellsBefore['hrv']!['class'], isNot('ours'));

    await _put([
      for (var t = from; t < to; t++)
        if (_truth.accel[t] case final g?)
          _s(t, hr: _truth.hr[t], g: g, rr: _truth.rr[t] ?? const []),
    ]);
    await _put([
      for (var t = from; t < to; t += 60)
        NeutralSample(
            anchor: TimeAnchor.measured, tsEpoch: t, skinTempC: 33.5),
    ]);
    final (after, cells) = await derive();
    expect(after['sleep_source'], 'auto');
    expect(after['raw_night'], {'stages': true, 'beats': true, 'temp': true});
    expect(cells['sleep_stages']!['class'], 'ours');
    expect(cells['sleep_stages']!['method'], kRawStagesMethod);
    expect(((after['scalars'] as Map)['skin_temp_adc'] as num?)?.round(), 3350);
    expect(cells['skin_temp']!['reason'], Why.needsThreeNightsTemp.name);
    expect(cells['hrv']!['class'], 'ours');
    expect(cells['hrv']!['method'], 'rr_ring');

    final night = (await wearableNight(from, to))!;
    expect(night.source, kRawNightSource);
    expect((night.epochs.first.startSec - blocks.first.$1).abs(),
        lessThan(45 * 60));
    expect((night.epochs.last.endSec - blocks.last.$2).abs(), lessThan(45 * 60));

    // Same resting heart rate method and nearly the same number: the day is
    // still read at the device's cadence.
    expect(cells['resting_hr']!['method'], cellsBefore['resting_hr']!['method']);
    expect(
        ((cells['resting_hr']!['value'] as num) -
                (cellsBefore['resting_hr']!['value'] as num))
            .abs(),
        lessThanOrEqualTo(4));
  });

  test('a hole in the recording stays unobserved and does not move the stages '
      'after it', () async {
    final from = SyntheticDay.sec(_truth.start);
    final holeLo = from + 4 * 3600, holeHi = holeLo + 20 * 60;
    Map<int, String> stages(bool Function(int t) keep) {
      final night = rawNightFrom(kPolarLoopFamily, _id, [
        for (var t = from; t < SyntheticDay.sec(_truth.end); t++)
          if (_truth.accel[t] case final g? when keep(t))
            {'rec_ts': t, 'hr': _truth.hr[t], 'ax': g.$1, 'ay': g.$2, 'az': g.$3},
      ], const [], _day)!;
      return {
        for (final e in night.epochs)
          for (var t = e.startSec; t < e.endSec; t++) t: e.stage,
      };
    }

    final whole = stages((_) => true);
    final holed = stages((t) => t < holeLo || t >= holeHi);
    expect(
        holed.keys.where((t) => t > holeLo + 60 && t < holeHi - 60), isEmpty);
    double agreement(int shift) {
      final after = [
        for (final t in whole.keys)
          if (t > holeHi + 1800 && holed.containsKey(t + shift)) t,
      ];
      return after.where((t) => whole[t] == holed[t + shift]).length /
          after.length;
    }

    expect(agreement(0), greaterThan(0.9));
    expect(agreement(0), greaterThan(agreement(20 * 60)));
  });

  test('too little of a night is left to the device', () async {
    final from = SyntheticDay.sec(_truth.start);
    expect(
        await rawNight(kPolarLoopFamily, _id, from, from + 2 * 3600), isNull);
  });
}
