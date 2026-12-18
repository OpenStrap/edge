// issue #127: the workout summary showed max HR 160 while the HR page (minute-
// mean) peak was the true 143. Root cause was a raw `hr.reduce(math.max)` over
// the 1 Hz samples, so a single 1–2 s PPG motion spike defined the session max.
//
// These tests pin the fix at two levels:
//   • the shared smoother (compute/hr_max.dart) — a 1–2 s spike is excluded, a
//     genuine sustained peak is preserved, and the streaming (live) accumulator
//     agrees with the batch recompute;
//   • the repo seam over the REAL LocalDb (sqflite_ffi) — getWorkout AND
//     getWorkouts both report the smoothed peak, never the raw spike, so the
//     detail screen and the workout list agree.

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/hr_max.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_edge/state/app_state.dart' show LiveWorkoutState;

RawRecord _raw(int ts, int counter) => RawRecord(
      counter: counter,
      packetType: 47,
      hex: 'beef$counter',
      capturedAt: ts * 1000,
      recTs: ts,
    );

Sample _sample(int ts, int counter, int hr) => Sample(
      tsEpoch: ts,
      counter: counter,
      hr: hr,
      rrIntervalsMs: const [],
      ax: 0,
      ay: 0,
      az: 0,
      spo2RedRaw: 0,
      spo2IrRaw: 0,
      skinTempRaw: 0,
    );

Future<void> _insertHr(int fromTs, int toTs, int Function(int ts) hrOf,
    {required int counterBase}) async {
  final raws = <RawRecord>[];
  final samples = <Sample?>[];
  var c = counterBase;
  for (var ts = fromTs; ts <= toTs; ts++) {
    raws.add(_raw(ts, c));
    samples.add(_sample(ts, c, hrOf(ts)));
    c++;
  }
  await LocalDb.insertRecordsBatch(raws, samples);
}

void main() {
  // ── The shared smoother: pure, no DB ─────────────────────────────────────
  group('smoothedMaxHr', () {
    test('excludes a 1–2 s transient spike (issue #127)', () {
      // 40 s at 143 with a lone 2 s jump to 200 — the reported failure shape.
      final hr = [
        for (var i = 0; i < 40; i++) (i == 20 || i == 21) ? 200 : 143,
      ];
      expect(smoothedMaxHr(hr, age: 30), 143);
    });

    test('rejects an isolated single-sample spike', () {
      final hr = [for (var i = 0; i < 30; i++) i == 15 ? 205 : 138];
      expect(smoothedMaxHr(hr, age: 30), 138);
    });

    test('preserves a genuine sustained peak above the baseline', () {
      // Baseline 140 with a real 15 s plateau at 158 — a brief peak that a
      // minute-mean would flatten, so it must NOT be suppressed.
      final hr = [
        for (var i = 0; i < 60; i++) (i >= 20 && i < 35) ? 158 : 140,
      ];
      expect(smoothedMaxHr(hr, age: 30), 158);
    });

    test('reports the index at the smoothed peak (time-to-peak)', () {
      final hr = [for (var i = 0; i < 60; i++) (i >= 30 && i < 45) ? 160 : 130];
      final at = smoothedMaxHrAt(hr, age: 30);
      expect(at, isNotNull);
      expect(at!.$1, 160);
      // First window whose median is 160 centres at the plateau's 3rd sample.
      expect(at.$2, inInclusiveRange(30, 44));
    });

    test('physiological reject drops an impossible reading', () {
      // 250 bpm is above the age-30 ceiling; the plausible max is 140.
      final hr = [for (var i = 0; i < 20; i++) i == 10 ? 250 : 140];
      expect(smoothedMaxHr(hr, age: 30), 140);
    });

    test('series shorter than a window falls back to the plausible max', () {
      expect(smoothedMaxHr([150], age: 30), 150);
      expect(smoothedMaxHr(const [], age: 30), isNull);
    });

    test('ceiling has headroom above 220 − age but hard-caps at 220', () {
      expect(hrCeilingForAge(30), 215); // (220-30)+25
      expect(hrCeilingForAge(70), 200); // floored, not (220-70)+25=175
      expect(hrCeilingForAge(10), 220); // capped, not 235
      expect(hrCeilingForAge(null), 220);
    });
  });

  // ── The min counterpart: symmetric spike suppression ─────────────────────
  group('smoothedMinHr', () {
    test('excludes a 1–2 s low dropout', () {
      // 40 s at 138 with a lone 2 s dip to 45 — the low-side of issue #127.
      final hr = [
        for (var i = 0; i < 40; i++) (i == 20 || i == 21) ? 45 : 138,
      ];
      expect(smoothedMinHr(hr, age: 30), 138);
    });

    test('preserves a genuine sustained low below the baseline', () {
      // Baseline 150 with a real 15 s trough at 132 — a brief genuine low that
      // must NOT be smoothed away.
      final hr = [
        for (var i = 0; i < 60; i++) (i >= 20 && i < 35) ? 132 : 150,
      ];
      expect(smoothedMinHr(hr, age: 30), 132);
    });

    test('physiological floor drops sub-30 garbage before the min', () {
      // 15 bpm is below the floor; the plausible min is 140.
      final hr = [for (var i = 0; i < 20; i++) i == 10 ? 15 : 140];
      expect(smoothedMinHr(hr, age: 30), 140);
    });

    test('series shorter than a window falls back to the plausible min', () {
      expect(smoothedMinHr([132], age: 30), 132);
      expect(smoothedMinHr(const [], age: 30), isNull);
    });
  });

  // ── The live accumulator agrees with the batch recompute ─────────────────
  group('RollingMaxHr (live accrual)', () {
    test('streaming max matches smoothedMaxHr over the same series', () {
      final hr = [
        for (var i = 0; i < 60; i++)
          (i == 25 || i == 26) ? 205 : (i >= 40 && i < 55 ? 158 : 141),
      ];
      final live = RollingMaxHr(age: 30);
      for (final v in hr) {
        live.add(v);
      }
      expect(live.max, 158); // spike rejected, genuine plateau kept
      expect(live.max, smoothedMaxHr(hr, age: 30));
    });

    test('LiveWorkoutState.accrueHr suppresses a spike in maxHrSeen', () {
      final w = LiveWorkoutState(
          startTime: DateTime.now(), targetKcal: 300, age: 30);
      for (var i = 0; i < 40; i++) {
        w.accrueHr((i == 18 || i == 19) ? 200 : 142);
      }
      expect(w.maxHrSeen, 142);
    });
  });

  // ── Repo seam over the real DB: detail + list both smoothed and agree ─────
  group('workout max HR over LocalDb', () {
    late LocalRepositoryImpl repo;

    const start = 800000;
    const end = 800600; // 10 min

    // Seed once so each test is self-contained and order-independent: a session
    // with baseline 143, a genuine 20 s plateau at 152, 2 s / 1 s HIGH motion
    // spikes to 200 / 210, and a 2 s LOW dropout to 40 plus a 1 s garbage 20 —
    // plus a spiked max_hr=160 already on the row (as the old live path left it).
    Future<void> seedSpikeSession() async {
      await LocalDb.putSession({
        'id': 'w-spike',
        'start_ts': start,
        'end_ts': end,
        'type': 'run',
        'status': 'done',
        'duration_min': 10,
        // The recompute must OVERRIDE this, not floor against it.
        'max_hr': 160,
        'source': 'manual',
        'created_at': start * 1000,
      });
      await _insertHr(start, end - 1, (ts) {
        final o = ts - start;
        if (o >= 200 && o < 220) return 152; // real brief peak
        if (o == 400 || o == 401) return 200; // 2 s high motion spike
        if (o == 450) return 210; // 1 s high motion spike
        if (o == 300 || o == 301) return 40; // 2 s low dropout
        if (o == 350) return 20; // 1 s sub-physiological garbage
        return 143;
      }, counterBase: 40000);
    }

    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      LocalDb.dbName = 'openstrap_max_hr_spike_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
      repo = LocalRepositoryImpl(getProfileMap: () => {'age': 30}); // maxHr 190
      await seedSpikeSession();
    });

    tearDownAll(() async {
      await LocalDb.close();
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    });

    test('getWorkout reports the smoothed peak, not a 1–2 s spike', () async {
      final w = await repo.getWorkout('w-spike');
      expect(w['max_hr'], 152); // genuine peak kept, spikes + stored 160 gone
      expect(w['min_hr'], 143); // 40 dropout + 20 garbage excluded, not the min
      // time-to-peak lands on the real plateau (~200 s in → 3 min), not a spike.
      expect(w['time_to_peak_min'], inInclusiveRange(3, 4));
    });

    test('getWorkouts list agrees with the detail screen', () async {
      final res = await repo.getWorkouts(range: 'all');
      final workouts = (res['workouts'] as List).cast<Map>();
      final w = workouts.firstWhere((e) => e['id'] == 'w-spike');
      expect(w['max_hr'], 152); // same smoothed peak as getWorkout
      expect(w['min_hr'], 143); // same smoothed trough as getWorkout
    });

    test('list leaves max_hr null for an all-junk window', () async {
      const s0 = 900000;
      for (final (id, hr, off) in [('w-low', 12, 0), ('w-high', 230, 1000)]) {
        await LocalDb.putSession({
          'id': id,
          'start_ts': s0 + off,
          'end_ts': s0 + off + 60,
          'type': 'run',
          'status': 'done',
          'duration_min': 1,
          'source': 'manual',
          'created_at': (s0 + off) * 1000,
        });
        await _insertHr(s0 + off, s0 + off + 59, (_) => hr,
            counterBase: 50000 + off);
      }
      final res = await repo.getWorkouts(range: 'all');
      final ws = (res['workouts'] as List).cast<Map>();
      expect(ws.firstWhere((e) => e['id'] == 'w-low')['max_hr'], isNull);
      expect(ws.firstWhere((e) => e['id'] == 'w-high')['max_hr'], isNull);
      expect(ws.firstWhere((e) => e['id'] == 'w-low')['avg_hr'], isNot(12));
      expect(ws.firstWhere((e) => e['id'] == 'w-high')['avg_hr'], isNot(230));
      expect(ws.firstWhere((e) => e['id'] == 'w-low')['min_hr'], isNot(0));
      expect(ws.firstWhere((e) => e['id'] == 'w-high')['min_hr'], isNot(230));
    });
  });

  // TS-03a: there used to be five HRmax formulas across the app, two of which
  // banded the same user's day timeline and session zones on different
  // ceilings. One function now — Tanaka, on age alone.
  group('estimatedMaxHr is the one ceiling', () {
    test('Tanaka, not 220 - age', () {
      expect(estimatedMaxHr(30, 'gen4'), closeTo(187.0, 0.001));
      expect(estimatedMaxHr(30, 'gen5'), closeTo(187.0, 0.001));
      // NOT 220 - age, which is what two of the five call sites used: 190 here.
      expect(estimatedMaxHr(30, 'gen4'), isNot(closeTo(190.0, 0.001)));
    });

    // REGRESSION: this used to be device-gated, so every pre-schema-41 day
    // (device_family NULL, never backfilled) lost zones, TRIMP, strain,
    // calories and max_hr_used. Tanaka reads no sensor — the strap cannot move
    // it, so an unstamped strap gets the same age estimate, labelled `tanaka`.
    test('an unknown or unstamped strap still gets the age estimate', () {
      expect(estimatedMaxHr(30, null), closeTo(187.0, 0.001));
      expect(estimatedMaxHr(30, ''), closeTo(187.0, 0.001));
      expect(estimatedMaxHr(30, 'polar-h10'), closeTo(187.0, 0.001));
      expect(trainingZones(age: 30)?.source, 'tanaka');
    });

    test('no age, no ceiling', () {
      expect(estimatedMaxHr(null, 'gen4'), isNull);
      expect(estimatedMaxHr(0, 'gen4'), isNull);
    });

    test('the artefact-plausibility bound is a different number on purpose', () {
      // hrCeilingForAge exists to drop impossible SAMPLES and carries headroom
      // above the estimate; folding the two together would clip real effort.
      expect(hrCeilingForAge(30), greaterThan(estimatedMaxHr(30, 'gen4')!));
    });
  });

  // CV-08 — the one-sample "HR dropped 24 bpm" is noisy; tau fits the whole
  // decay. It is NOT intensity-invariant and the gate abstains often, which is
  // the point: it is published alongside HRR-60, never instead of it.
  group('recoveryTau fits the decay or abstains', () {
    List<int> tsOf(int n, {int t0 = 1750000000}) => <int>[
      for (var i = 0; i < n; i++) t0 + i,
    ];

    test('recovers the time constant of a clean exponential decay', () {
      const tau = 60.0, c = 70.0, a = 80.0;
      final hr = <int>[
        for (var i = 0; i < 200; i++) (c + a * math.exp(-i / tau)).round(),
      ];
      final got = DerivationEngine.recoveryTau(hr, tsOf(200), 0);
      expect(got, isNotNull);
      expect(got!, closeTo(tau, 8));
    });

    test('abstains on a tail that is not a single decay', () {
      // A flat plateau then a cliff: one exponential cannot describe it, and
      // the residual gate is what stops us publishing a number anyway.
      final hr = <int>[
        for (var i = 0; i < 100; i++) 150,
        for (var i = 0; i < 100; i++) 70,
      ];
      expect(DerivationEngine.recoveryTau(hr, tsOf(200), 0), isNull);
    });

    test('abstains when there is no fall, and when the tail is short', () {
      final flat = <int>[for (var i = 0; i < 200; i++) 120];
      expect(DerivationEngine.recoveryTau(flat, tsOf(200), 0), isNull);
      const tau = 60.0;
      final short = <int>[
        for (var i = 0; i < 70; i++) (70 + 80 * math.exp(-i / tau)).round(),
      ];
      expect(
        DerivationEngine.recoveryTau(short, tsOf(70), 0),
        isNull,
        reason: '70 s of tail is one time constant of curve, not a fit',
      );
    });

    test('a hole in the tail stops it, it never joins across the gap', () {
      const tau = 60.0;
      final hr = <int>[
        for (var i = 0; i < 200; i++) (70 + 80 * math.exp(-i / tau)).round(),
      ];
      // 60 s of samples, then a five-minute hole.
      final ts = <int>[
        for (var i = 0; i < 60; i++) 1750000000 + i,
        for (var i = 60; i < 200; i++) 1750000000 + i + 300,
      ];
      expect(DerivationEngine.recoveryTau(hr, ts, 0), isNull);
    });
  });

  group('cadence-aware peak', () {
    test('a 1 Hz spike stays suppressed beside a minute-HR sample', () {
      final hr = [100, 100, 100, 100, 160, 100, 100, 100];
      final caps = [60, 1, 1, 1, 1, 1, 1, 1];
      expect(cadenceAwareMaxHrAt(hr, caps)!.$1, 100);
    });

    test("a wearable's hardest minute is its peak, not a five-minute median", () {
      final hr = [100, 100, 160, 100, 100];
      final at = cadenceAwareMaxHrAt(hr, [60, 60, 60, 60, 60])!;
      expect(at.$1, 160);
      expect(at.$2, 2, reason: 'the index is into the full stream');
    });
  });
}
