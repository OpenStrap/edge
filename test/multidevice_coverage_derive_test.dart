// M5's DB-backed integration gate (spec-m5.md §8.1/§8.2): a hand-built
// two-device night derives through the REAL pipeline (DerivationEngine.
// runDays -> _prepareTargetDay -> _derivePreparedDay -> LocalDb.putDayResult)
// and the resolved coverage spans written into the bundle are re-derived
// independently, via the same production calls the engine itself makes
// (LocalDb.coverageIntervals/signalPriority + resolveOwnership), and compared
// for exact equality — the "equality invariant" spec §8.2 assertion 2 names.
//
// Documentation-safe ids only (never a real device serial): '' is the
// primary band, 'ring-TEST-0001' a synthetic ring. All timestamps derive from
// fixed local `DateTime(...)` literals, never `DateTime.now()`.
//
// Assertion 4 (the charging-masks-wrong-device regression) is added in M5
// commit 5, once the per-owner masking call site lands — this file only
// carries assertions 2, 3(structural) and 5 for now.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;
import 'package:openstrap_edge/ble/adapters/signals.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/derive_prepare.dart' show napBoundaryBufferSec;
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/coverage_resolver.dart';
import 'package:openstrap_edge/data/db.dart';

const _primary = LocalDb.kPrimaryDeviceId; // ''
const _ring = 'ring-TEST-0001';
const _dayId = '2025-09-02'; // fixed, not `now`

int _sec(int y, int mo, int d, int h, int mi) =>
    DateTime(y, mo, d, h, mi).millisecondsSinceEpoch ~/ 1000;

// Region boundaries, fixed local wall-clock instants (spec §8.1).
final _primaryStart = _sec(2025, 9, 1, 22, 0); // prior day 22:00
final _primaryEnd = _sec(2025, 9, 2, 2, 0); // this day 02:00
final _ringStart = _sec(2025, 9, 2, 1, 30); // this day 01:30 (the handover)
final _ringEnd = _sec(2025, 9, 2, 7, 0); // this day 07:00
final _chargeOn = _sec(2025, 9, 2, 3, 0); // inside the RING-owned window
final _chargeOff = _sec(2025, 9, 2, 4, 0);

Future<void> _insertOneHzRun(
  Database db, {
  required String deviceId,
  required int fromSec,
  required int toSec,
  required int hr,
  int stepSec = 10, // coarser than 1 Hz — mechanical correctness only, not
  // staging quality; the resolver's own coverage grid is seeded separately
  // (device_coverage) and does not depend on this density.
}) async {
  final batch = db.batch();
  var counter = 0;
  for (var ts = fromSec; ts < toSec; ts += stepSec) {
    batch.insert('decoded_onehz', {
      'device_id': deviceId,
      'ts_ms': ts * 1000,
      'rec_ts': ts,
      'counter': counter++,
      'hr': hr,
      'ax': 0.0,
      'ay': 0.0,
      'az': 1.0,
      'device_family': 'gen4',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  await batch.commit(noResult: true);
}

Future<void> _seedCoverageAndPriority(Database db) async {
  Future<void> coverage(String deviceId, String signal, int from, int to) =>
      db.insert('device_coverage', {
        'device_id': deviceId,
        'signal': signal,
        'start_ts': from,
        'end_ts': to,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
  for (final sig in const ['hr1Hz', 'rrIntervals']) {
    await coverage(_primary, sig, _primaryStart, _primaryEnd);
    await coverage(_ring, sig, _ringStart, _ringEnd);
  }
  Future<void> priority(String signal, String deviceId, int rank) =>
      db.insert('signal_priority', {
        'signal': signal,
        'device_id': deviceId,
        'rank': rank,
        'user_set': 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
  // The ring outranks the primary for both signals — the handover this
  // fixture exists to exercise.
  for (final sig in const ['hr1Hz', 'rrIntervals']) {
    await priority(sig, _ring, 0);
    await priority(sig, _primary, 1);
  }
}

Future<void> _seedCharging(Database db) async {
  await db.insert('band_events', {
    'device_id': _primary,
    'hex': 'chargeon',
    'event_id': proto.EventId.chargingOn,
    'name': proto.EventId.name(proto.EventId.chargingOn),
    'ts': _chargeOn,
    'captured_at': _chargeOn * 1000,
  });
  await db.insert('band_events', {
    'device_id': _primary,
    'hex': 'chargeoff',
    'event_id': proto.EventId.chargingOff,
    'name': proto.EventId.name(proto.EventId.chargingOff),
    'ts': _chargeOff,
    'captured_at': _chargeOff * 1000,
  });
}

/// Independently reconstructs the SAME union window + ownership resolution
/// `_prepareTargetDay` computes, using only public calls (the real
/// production code, not a re-implementation) — so comparing against it
/// proves the wiring, not agreement between two hand-written formulas.
Future<Map<InputSignal, List<OwnedSpan>>> _expectedOwnership() async {
  final range = DerivationEngine().debugTargetDayWindow(_dayId);
  final dayStart = _sec(2025, 9, 2, 0, 0);
  final dayEnd = _sec(2025, 9, 3, 0, 0);
  final onsetSec = _primaryStart; // the override forces this exact window
  final offsetSec = _ringEnd;
  final unionFrom = [dayStart, range.$1, onsetSec].reduce(math.min);
  final unionTo =
      [dayEnd - 1 + napBoundaryBufferSec, range.$2, offsetSec].reduce(math.max);
  final out = <InputSignal, List<OwnedSpan>>{};
  for (final sig in const [InputSignal.hr1Hz, InputSignal.rrIntervals]) {
    final raw = await LocalDb.signalPriority(sig);
    out[sig] = resolveOwnership(
      coverage: await LocalDb.coverageIntervals(sig, unionFrom, unionTo + 1),
      priority: raw.isEmpty ? const [LocalDb.kPrimaryDeviceId] : raw,
      from: unionFrom,
      to: unionTo + 1,
      signal: sig,
    );
  }
  return out;
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'multidevice_coverage_derive_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('two-device night: coverage spans in the bundle equal the resolver\'s '
      'own independent recomputation, and the charging event stays inside '
      'the ring-owned window (no mask)', () async {
    final db = await LocalDb.instance;
    await _insertOneHzRun(
      db,
      deviceId: _primary,
      fromSec: _primaryStart,
      toSec: _primaryEnd,
      hr: 60,
    );
    await _insertOneHzRun(
      db,
      deviceId: _ring,
      fromSec: _ringStart,
      toSec: _ringEnd,
      hr: 100,
    );
    await _seedCoverageAndPriority(db);
    await _seedCharging(db);
    // Force the sleep window rather than relying on auto-staging over
    // synthetic accel — this test's claim is about OWNERSHIP RESOLUTION,
    // not staging quality.
    await LocalDb.putSleepOverride(
      dayId: _dayId,
      onsetTs: _primaryStart,
      offsetTs: _ringEnd,
      source: 'manual',
    );

    final done =
        await DerivationEngine().runDays(const Profile(), {_dayId}, force: true);
    expect(done, 1, reason: 'the day must actually derive, not be skipped');

    final row = await LocalDb.dayResult(_dayId);
    expect(row, isNotNull);
    final bundle = jsonDecode(row!['payload_json'] as String) as Map;

    // ── assertion 2: the equality invariant ──────────────────────────────
    final expected = await _expectedOwnership();
    final series = (bundle['series'] as Map).cast<String, dynamic>();
    expect(series.containsKey('coverage'), isTrue,
        reason: 'two real contributors this day — the key must be present');
    final coverage = (series['coverage'] as Map).cast<String, dynamic>();
    final inBundleHr1Hz = coverageFromJson(coverage['hr1Hz']);
    expect(inBundleHr1Hz, expected[InputSignal.hr1Hz],
        reason: 'records compare by value — this is the exact span list '
            '_prepareTargetDay resolved, not an approximation of it');
    final inBundleRr = coverageFromJson(coverage['rrIntervals']);
    expect(inBundleRr, expected[InputSignal.rrIntervals]);

    // ── assertion 3 (structural): the handover landed on the ring, and the
    // primary is not still claiming seconds only the ring covered ─────────
    expect(inBundleHr1Hz.length, greaterThan(1),
        reason: 'a real handover produces more than the identity single span');
    final atHandoverPlusHysteresis =
        spanAt(inBundleHr1Hz, _ringStart + 3 * kOwnershipBucketSeconds);
    expect(atHandoverPlusHysteresis?.deviceId, _ring,
        reason: 'three buckets after the ring first covers a bucket, it '
            'must own the span (hysteresis has resolved by then)');

    // ── assertion 4: the charging event belonging to the NON-OWNING device
    // (the primary) changed nothing. Re-derive with the primary's
    // chargingOn/chargingOff rows deleted; assert an identical payload.
    // This is the §5.1(b) regression — it is invisible in the span set
    // alone, which is why it needs a second real derive to catch. ────────
    final atCharge = spanAt(inBundleHr1Hz, _chargeOn);
    expect(atCharge?.deviceId, _ring,
        reason: 'the charging event this fixture seeds sits in a window the '
            'ring owns — the primary\'s charging must not be able to mask it');

    await db.delete('band_events',
        where: 'device_id = ? AND event_id IN (?, ?)',
        whereArgs: [_primary, proto.EventId.chargingOn, proto.EventId.chargingOff]);
    final done2 =
        await DerivationEngine().runDays(const Profile(), {_dayId}, force: true);
    expect(done2, 1);
    final row2 = await LocalDb.dayResult(_dayId);
    expect(row2!['payload_json'], row['payload_json'],
        reason: 'the primary\'s charging event sat inside a window the ring '
            'owned, so removing it must not change the derived payload at '
            'all — a day whose only charging event belongs to the '
            'non-owning device must stage identically to a day with no '
            'charging event at all');

    // ── decoded_onehz still holds BOTH devices' original rows — filtering
    // happens at substrate-load time only, never by deleting data. ────────
    final counts = await db.rawQuery(
      'SELECT device_id, COUNT(*) AS n FROM decoded_onehz GROUP BY device_id',
    );
    final byDevice = {for (final r in counts) r['device_id'] as String: r['n'] as int};
    expect(byDevice[_primary], greaterThan(0));
    expect(byDevice[_ring], greaterThan(0));
  });

  test('single device: no coverage key at all (the identity case)', () async {
    await LocalDb.close();
    LocalDb.dbName = 'multidevice_coverage_derive_single_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    final db = await LocalDb.instance;

    const dayId = '2025-09-05';
    final start = _sec(2025, 9, 4, 22, 0);
    final end = _sec(2025, 9, 5, 6, 0);
    await _insertOneHzRun(db, deviceId: _primary, fromSec: start, toSec: end, hr: 58);
    // device_coverage for the primary ONLY — no second device, no
    // signal_priority row (matches every real single-device install today).
    for (final sig in const ['hr1Hz', 'rrIntervals']) {
      await db.insert('device_coverage', {
        'device_id': _primary,
        'signal': sig,
        'start_ts': start,
        'end_ts': end,
      });
    }
    await LocalDb.putSleepOverride(
      dayId: dayId,
      onsetTs: start,
      offsetTs: end,
      source: 'manual',
    );

    final done = await DerivationEngine()
        .runDays(const Profile(), {dayId}, force: true);
    expect(done, 1);

    final row = await LocalDb.dayResult(dayId);
    expect(row, isNotNull);
    final bundle = jsonDecode(row!['payload_json'] as String) as Map;
    final series = (bundle['series'] as Map).cast<String, dynamic>();
    expect(series.containsKey('coverage'), isFalse,
        reason: 'one contributor this day — the key is OMITTED, not `{}`');

    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    LocalDb.dbName = 'multidevice_coverage_derive_test.db';
    await LocalDb.instance;
  });

  test(
      'a device paired AFTER signal_priority already has stored rows is not '
      'excluded — its coverage is unioned in below the stored ranking, '
      'ranked devices keep priority where they overlap it', () async {
    await LocalDb.close();
    LocalDb.dbName = 'multidevice_coverage_derive_late_pair_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    final db = await LocalDb.instance;

    const dayId = '2025-09-08';
    const late = 'ring-TEST-LATE'; // paired after priority was customized
    final t0 = _sec(2025, 9, 7, 22, 0);
    final t1 = _sec(2025, 9, 8, 2, 0); // primary/ring handover, as above
    final t2 = _sec(2025, 9, 8, 6, 0); // only `late` covers [t1, t2)
    final t3 = _sec(2025, 9, 8, 7, 0);

    await _insertOneHzRun(db, deviceId: _primary, fromSec: t0, toSec: t1, hr: 58);
    await _insertOneHzRun(db, deviceId: _ring, fromSec: t2, toSec: t3, hr: 100);
    await _insertOneHzRun(db, deviceId: late, fromSec: t1, toSec: t2, hr: 70);

    Future<void> coverage(String deviceId, String signal, int from, int to) =>
        db.insert('device_coverage', {
          'device_id': deviceId,
          'signal': signal,
          'start_ts': from,
          'end_ts': to,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
    for (final sig in const ['hr1Hz', 'rrIntervals']) {
      await coverage(_primary, sig, t0, t1);
      await coverage(_ring, sig, t2, t3);
      // `late` declares real coverage but has no stored signal_priority row
      // — the scenario the bug leaves unhandled.
      await coverage(late, sig, t1, t2);
    }
    Future<void> priority(String signal, String deviceId, int rank) =>
        db.insert('signal_priority', {
          'signal': signal,
          'device_id': deviceId,
          'rank': rank,
          'user_set': 1,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
    // Customized BEFORE `late` was ever paired — only these two rows exist.
    for (final sig in const ['hr1Hz', 'rrIntervals']) {
      await priority(sig, _primary, 0);
      await priority(sig, _ring, 1);
    }

    await LocalDb.putSleepOverride(dayId: dayId, onsetTs: t0, offsetTs: t3, source: 'manual');

    final done = await DerivationEngine().runDays(const Profile(), {dayId}, force: true);
    expect(done, 1);

    final row = await LocalDb.dayResult(dayId);
    final bundle = jsonDecode(row!['payload_json'] as String) as Map;
    final series = (bundle['series'] as Map).cast<String, dynamic>();
    final coverageOut = (series['coverage'] as Map).cast<String, dynamic>();
    final spans = coverageFromJson(coverageOut['hr1Hz']);

    // The window only `late` ever covered must be owned by `late`, not
    // dropped to null — this is the exact regression.
    final atLateOnly = spanAt(spans, t1 + 3 * kOwnershipBucketSeconds);
    expect(atLateOnly?.deviceId, late,
        reason: 'a device declaring real coverage after priority was '
            'customized must still be a candidate, not silently excluded');

    // Ranked devices keep their resolved windows unaffected by the union.
    expect(spanAt(spans, t0)?.deviceId, _primary);
    expect(spanAt(spans, t3 - 1)?.deviceId, _ring);

    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    LocalDb.dbName = 'multidevice_coverage_derive_test.db';
    await LocalDb.instance;
  });

  group('composeOneHzFrames — field-level splice for accel1Hz/ppgRedIr/'
      'skinTempRaw (edge#441-class bug: those three rode on hr1Hz ownership '
      'and a user\'s priority for them had no effect)', () {
    Map<String, dynamic> row(String deviceId, int recTs, {
      int? hr,
      double? ax,
      int? skinTempRaw,
    }) =>
        {
          'rec_ts': recTs,
          'device_id': deviceId,
          'hr': ?hr,
          if (ax != null) ...{'ax': ax, 'ay': 0.0, 'az': 1.0},
          'skin_temp_raw': ?skinTempRaw,
        };

    test('skinTempRaw priority is honored independently of the hr1Hz owner',
        () {
      // Ring owns hr1Hz for this second; primary owns skinTempRaw — the
      // opposite order, exactly the multi-device pairing the bug describes.
      final rows = [
        row(_primary, 100, hr: 58, skinTempRaw: 500),
        row(_ring, 100, hr: 100, skinTempRaw: 900),
      ];
      final ownership = <InputSignal, List<OwnedSpan>>{
        InputSignal.hr1Hz: [(start: 0, end: 200, deviceId: _ring)],
        InputSignal.skinTempRaw: [(start: 0, end: 200, deviceId: _primary)],
      };
      final frames = composeOneHzFrames(rows, ownership);
      // Exactly one frame survives for the second — the hr1Hz owner's row —
      // with skin_temp_raw re-attributed from the skinTempRaw owner.
      expect(frames.length, 1);
      expect(frames.single['device_id'], _ring);
      expect(frames.single['hr'], 100, reason: 'hr always follows hr1Hz');
      expect(frames.single['skin_temp_raw'], 500,
          reason: 'skinTempRaw priority names the primary — before the fix '
              'this read 900 (the hr1Hz owner\'s own value), because the '
              'whole row was gated on hr1Hz alone');
    });

    test('accel1Hz splices independently of hr1Hz and skinTempRaw', () {
      final rows = [
        row(_primary, 100, hr: 58, ax: 0.1, skinTempRaw: 500),
        row(_ring, 100, hr: 100, ax: 0.9, skinTempRaw: 900),
      ];
      final ownership = <InputSignal, List<OwnedSpan>>{
        InputSignal.hr1Hz: [(start: 0, end: 200, deviceId: _ring)],
        InputSignal.accel1Hz: [(start: 0, end: 200, deviceId: _primary)],
        InputSignal.skinTempRaw: [(start: 0, end: 200, deviceId: _ring)],
      };
      final frames = composeOneHzFrames(rows, ownership);
      expect(frames.single['ax'], 0.1, reason: 'accel1Hz names the primary');
      expect(frames.single['skin_temp_raw'], 900,
          reason: 'skinTempRaw names the ring, same as the hr1Hz owner here '
              '— no splice needed, base value passes through');
    });

    test('a null column in the owner\'s field group is copied too, not left '
        'as the base row\'s stale value (CodeRabbit #444)', () {
      // Ring owns ppgRedIr and has ONLY the red channel this second — its
      // own IR reading is genuinely absent, not merely unset by the fixture.
      final rows = [
        {
          'rec_ts': 100,
          'device_id': _primary,
          'hr': 58,
          'spo2_red_raw': 111,
          'spo2_ir_raw': 222,
        },
        {
          'rec_ts': 100,
          'device_id': _ring,
          'hr': 100,
          'spo2_red_raw': 333,
          'spo2_ir_raw': null,
        },
      ];
      final ownership = <InputSignal, List<OwnedSpan>>{
        InputSignal.hr1Hz: [(start: 0, end: 200, deviceId: _primary)],
        InputSignal.ppgRedIr: [(start: 0, end: 200, deviceId: _ring)],
      };
      final frames = composeOneHzFrames(rows, ownership);
      expect(frames.single['spo2_red_raw'], 333, reason: 'ring\'s red channel');
      expect(frames.single['spo2_ir_raw'], null,
          reason: 'the ring owns ppgRedIr and genuinely has no IR reading '
              'this second — before the fix this stayed at the primary\'s '
              '222, silently mixing two devices\' PPG channels in one frame');
    });

    test('a single contributing device never enters the splice path '
        '(byte-identical to a plain single-device day)', () {
      final rows = [row(_primary, 100, hr: 58, skinTempRaw: 500)];
      final ownership = <InputSignal, List<OwnedSpan>>{
        InputSignal.hr1Hz: [(start: 0, end: 200, deviceId: null)],
      };
      expect(composeOneHzFrames(rows, ownership), rows);
    });

    test('no ownership resolved for any spliced signal falls back to the '
        'plain hr1Hz row filter unchanged', () {
      final rows = [
        row(_primary, 100, hr: 58, skinTempRaw: 500),
        row(_ring, 100, hr: 100, skinTempRaw: 900),
      ];
      final ownership = <InputSignal, List<OwnedSpan>>{
        InputSignal.hr1Hz: [(start: 0, end: 200, deviceId: _ring)],
      };
      final frames = composeOneHzFrames(rows, ownership);
      expect(frames.length, 1);
      expect(frames.single['device_id'], _ring);
      expect(frames.single['skin_temp_raw'], 900);
    });
  });

  test('a page from one device is not spliced, even with every span resolved',
      () {
    final rows = <Map<String, dynamic>>[
      {'rec_ts': 1, 'device_id': 'a', 'ax': 1},
      {'rec_ts': 2, 'device_id': 'a', 'ax': 2},
    ];
    const spans = [(start: 0, end: 10, deviceId: 'a')];
    final frames = composeOneHzFrames(rows, const {
      InputSignal.accel1Hz: spans,
      InputSignal.ppgRedIr: spans,
    });
    expect(frames, same(rows));
  });

  group('trailingRecTsGroupStart — a contended second must never be split '
      'across a decoded_onehz page boundary', () {
    Map<String, dynamic> r(int recTs) => {'rec_ts': recTs};

    test('the last row is alone: nothing to hold back', () {
      expect(trailingRecTsGroupStart([r(1), r(2), r(3)]), 2);
    });

    test('the trailing group spans several rows (one per contending device)',
        () {
      expect(trailingRecTsGroupStart([r(1), r(2), r(2), r(2)]), 1);
    });

    test('the whole batch shares one rec_ts — pathological, index 0', () {
      expect(trailingRecTsGroupStart([r(9), r(9), r(9)]), 0);
    });

    test('a single row is trivially its own group', () {
      expect(trailingRecTsGroupStart([r(5)]), 0);
    });
  });
}
