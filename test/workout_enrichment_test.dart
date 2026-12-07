// Repo-seam tests over the REAL LocalDb (sqflite_ffi):
//   • getWorkout enriches from the decoded_onehz join: hr curve, avg/min/max,
//     zone_bands, recovery_curve, hr_drift_pct, time_to_peak_min, source.
//   • getWorkouts fills per-session avg_hr (the noData heuristic's input).
//   • getChart('hr') returns ONLY today's local-day points (a latest-complete-
//     day fallback curve must not render on today's axis).
//   • getRecords computes local PRs/streaks/counts from metric_series+sessions.
//   • LiveWorkoutState.zoneMinutes → the persisted 5-element zone_min shape.

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'dart:convert';

import 'package:openstrap_edge/data/day_label.dart';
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

String _label(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';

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
  // STAMPED gen4 — since TS-03a the zone ceiling is `estimatedMaxHr(age,
  // family)`, so unstamped rows have no ceiling and draw no zone bands.
  // `commitSyncBatch` is the seam that carries the stamp; `insertRecordsBatch`
  // has none.
  await LocalDb.commitSyncBatch(raws, samples, deviceFamily: 'gen4');
}

void main() {
  // Pure fallback for the Today stress tile — mirrors getDayStress so the tile
  // and the stress screen agree (the "stress pill has no number" fix).
  group('stressSummaryForToday', () {
    test('passes through a real SI-derived score', () {
      final out = stressSummaryForToday({
        'stress': {'score': 41.0, 'si': 120.0},
      }, 82);
      expect(out?['score'], 41.0);
    });
    test('does NOT fabricate a score from readiness when SI abstained', () {
      final out = stressSummaryForToday({
        'stress': {'score': null, 'si': null},
      }, 82);
      expect(out?['score'], isNull);
      expect(out?['si'], isNull);
    });
    test('returns null when there is no stress block at all', () {
      expect(stressSummaryForToday(const {}, null), isNull);
      expect(stressSummaryForToday(const {}, 82), isNull);
    });
  });

  late LocalRepositoryImpl repo;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_workout_enrichment_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    // maxHr = estimatedMaxHr(30, 'gen4') = 208 - 0.7*30 = 187 (TS-03a). It was
    // 220-30 = 190 here and Tanaka 187 in the analytics anchors for the SAME
    // session; one ceiling now, and it takes the strap as well as the age.
    repo = LocalRepositoryImpl(getProfileMap: () => {'age': 30});
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  // Session window: 10 min, first half HR 120, second half HR 150, then a
  // post-end recovery slope for the HRR curve.
  const start = 200000;
  const end = 200600;

  test('getWorkout joins decoded_onehz: curve, stats, zones, drift, HRR',
      () async {
    await LocalDb.putSession({
      'id': 'w-enrich',
      'start_ts': start,
      'end_ts': end,
      'type': 'run',
      'status': 'done',
      'strain': 8.5,
      'duration_min': 10,
      'source': 'manual',
      // Which strap measured it — the zone ceiling dispatches on this.
      'device_family': 'gen4',
      'created_at': start * 1000,
    });
    // In-session: 120 bpm then 150 bpm.
    await _insertHr(start, start + 299, (_) => 120, counterBase: 10000);
    await _insertHr(start + 300, end - 1, (_) => 150, counterBase: 20000);
    // Post-end recovery: 150 → declining 0.2 bpm/s.
    await _insertHr(end + 1, end + 185,
        (ts) => 150 - ((ts - end) * 0.2).floor(),
        counterBase: 30000);

    final w = await repo.getWorkout('w-enrich');

    expect(w['source'], 'manual');
    expect(w['avg_hr'], 135);
    expect(w['min_hr'], 120);
    expect(w['max_hr'], 150);

    final hr = (w['hr'] as List).cast<Map>();
    expect(hr, isNotEmpty);
    for (final e in hr) {
      expect(e['v'], inInclusiveRange(120, 150));
      expect(e['t'], inInclusiveRange(start - 60, end));
    }

    // Zones at maxHr 187: 120 bpm = 64% → Z2, 150 bpm = 80.2% → Z4; 5 min each.
    // 150 sat in Z3 under the old 190 ceiling — the same heartbeat, banded
    // differently by the two conventions the app used to carry at once.
    final bands = (w['zone_bands'] as List).cast<Map>();
    expect(bands.length, 5);
    expect(bands[0]['zone'], 1);
    expect((bands[1]['min'] as num).toDouble(), closeTo(5.0, 0.1)); // Z2
    expect((bands[3]['min'] as num).toDouble(), closeTo(5.0, 0.1)); // Z4
    expect(bands[1]['pct'], 50);
    expect(bands[2]['min'], 0);
    // lo/hi bpm edges follow the 50/60/70/80/90% thresholds of maxHr 187.
    expect(bands[0]['lo'], 94);
    expect(bands[4]['hi'], 187);

    // First 150 bpm sample is 300 s in → 5 min to peak.
    expect(w['time_to_peak_min'], 5);
    // 2nd-half mean 150 vs 1st-half 120 → +25% drift.
    expect((w['hr_drift_pct'] as num).toDouble(), closeTo(25.0, 0.2));

    // Recovery curve: drops grow with time (~12/24/36 bpm at 60/120/180 s).
    final curve = (w['recovery_curve'] as List).cast<Map>();
    expect(curve.map((c) => c['sec']).toList(), [60, 120, 180]);
    final drops = [for (final c in curve) (c['drop'] as num).toDouble()];
    expect(drops[0], closeTo(12, 3));
    expect(drops[1], closeTo(24, 3));
    expect(drops[2], closeTo(36, 3));
  });

  test('getWorkout without any joined HR keeps the honest summary shape',
      () async {
    await LocalDb.putSession({
      'id': 'w-empty',
      'start_ts': 500000,
      'end_ts': 500300,
      'type': 'yoga',
      'status': 'done',
      'duration_min': 5,
      'source': 'manual',
      'created_at': 500000000,
    });
    final w = await repo.getWorkout('w-empty');
    expect(w['hr'], isNull); // no fabricated curve
    expect(w['avg_hr'], isNull); // → the screens' noData state
    expect(w['zone_bands'], isNull);
  });

  test('no age in the profile means NO zones — not a 220-30 ceiling', () async {
    // Age is optional in onboarding. _profileMaxHr used to substitute age 30,
    // so a user who skipped it got zone bars and a persisted zone_min computed
    // against a stranger's 190 bpm ceiling, with nothing saying so. The same
    // refusal now covers a strap with no calibrated ceiling (TS-03a).
    final ageless = LocalRepositoryImpl(getProfileMap: () => const {});
    final w = await ageless.getWorkout('w-enrich');
    expect(w['zone_bands'], anyOf(isNull, isEmpty));

    // A window of its own — the log rejects an overlap with w-enrich.
    await _insertHr(900000, 900299, (_) => 140, counterBase: 90000);
    final logged = await ageless.logManualWorkout(
      startTs: 900000,
      endTs: 900300,
      type: 'run',
    );
    final saved = await ageless.getWorkout(logged['workout_id'] as String);
    expect(saved['zone_min'], isEmpty);
    // The rest of the scoring still lands — only the ceiling is missing.
    expect(saved['avg_hr'], isNotNull);
  });

  test('getWorkouts fills avg_hr per session from the 1 Hz join', () async {
    final res = await repo.getWorkouts(range: 'all');
    final workouts = (res['workouts'] as List).cast<Map>();
    final enriched =
        workouts.firstWhere((w) => w['id'] == 'w-enrich');
    final empty = workouts.firstWhere((w) => w['id'] == 'w-empty');
    expect(enriched['avg_hr'], 135);
    expect(enriched['min_hr'], 120);
    expect(((empty['avg_hr'] as num?) ?? 0), 0); // honest: no HR in window
  });

  // ── getChart('hr'): today-window clipping ─────────────────────────────────

  test("getChart('hr') drops a fallback curve from a previous day", () async {
    final yesterday = DateTime.now().subtract(const Duration(days: 1));
    final yLabel = _label(yesterday);
    final yNoon =
        DateTime(yesterday.year, yesterday.month, yesterday.day, 12)
                .millisecondsSinceEpoch ~/
            1000;
    await LocalDb.putDayResult(
      dayId: yLabel,
      algoVersion: 1,
      payloadJson: jsonEncode({
        'date': yLabel,
        'scalars': {'rhr': 52.0},
        'series': {
          'hr_curve': [
            {'t': yNoon, 'v': 70},
            {'t': yNoon + 600, 'v': 74},
          ],
        },
        'sleep': {
          'accounting': {'value': {'tst_sec': 27900}},
        },
      }),
      windowJson: '{}',
      finalized: false,
      series: const {
        'rhr': 52.0,
        'strain': 15.4,
        'tst_min': 465.0,
        'efficiency': 0.93,
        'steps': 12000.0,
        'readiness': 91.0,
      },
    );

    // No today bundle exists → the seam falls back to yesterday's — but the
    // Today card must NOT get yesterday's curve on a today axis.
    final chart = await repo.getChart('hr');
    expect(chart['points'], isEmpty);
  });

  test("getChart('hr') returns only today's points from today's bundle",
      () async {
    final today = todayLabel();
    final now = DateTime.now();
    final todayMidnight = DateTime(now.year, now.month, now.day)
            .millisecondsSinceEpoch ~/
        1000;
    final t1 = todayMidnight + 3600;
    await LocalDb.putDayResult(
      dayId: today,
      algoVersion: 1,
      payloadJson: jsonEncode({
        'date': today,
        'scalars': {'rhr': 55.0},
        'series': {
          'hr_curve': [
            {'t': todayMidnight - 7200, 'v': 60}, // stale — clipped
            {'t': t1, 'v': 62},
            {'t': t1 + 600, 'v': 66},
          ],
        },
        'sleep': {
          'accounting': {'value': {'tst_sec': 24000}},
        },
      }),
      windowJson: '{}',
      finalized: false,
      series: const {
        'rhr': 55.0,
        'strain': 12.1,
        'tst_min': 400.0,
        'efficiency': 0.88,
        'steps': 8000.0,
        'readiness': 80.0,
      },
    );

    final chart = await repo.getChart('hr');
    final points = (chart['points'] as List).cast<Map>();
    expect(points.length, 2);
    expect(points.first['t'], t1);
  });

  // ── getRecords: the one integer the Workouts tab reads ────────────────────

  test('getRecords returns the workout count and nothing else', () async {
    final r = await repo.getRecords();
    // Finished sessions only — a live one is not a tracked workout yet.
    expect(r['workouts_tracked'], greaterThanOrEqualTo(2));
    // Everything else this used to compute had zero consumers: the records and
    // streaks screens are gone, and the tab awaited a full-history PR sweep,
    // seven metric_series scans, a json_extract over every stored day bundle
    // and a bundle decode to read one count.
    expect(r.keys, ['workouts_tracked']);
  });

  // ── zone_min accumulation shape (#15) ─────────────────────────────────────

  test('LiveWorkoutState.zoneMinutes emits the 5-element Z1..Z5 minutes shape',
      () {
    final w = LiveWorkoutState(startTime: DateTime.now(), targetKcal: 300);
    w.zoneSeconds[0] = 120; // rest — excluded from zone_min
    w.zoneSeconds[2] = 300; // Z2: 5 min
    w.zoneSeconds[3] = 90; // Z3: 1.5 min
    w.zoneSeconds[5] = 30; // Z5: 0.5 min
    expect(w.zoneMinutes(), [0.0, 5.0, 1.5, 0.0, 0.5]);
  });

  // LAST in the file on purpose — it prunes the 1 Hz substrate every test above
  // depends on.
  test('the session trace outlives the substrate (TS-01)', () async {
    const s = 1200000;
    const e = 1200600;
    await LocalDb.putSession({
      'id': 'w-frozen',
      'start_ts': s,
      'end_ts': e,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'created_at': s * 1000,
    });
    await _insertHr(s, s + 299, (_) => 120, counterBase: 110000);
    await _insertHr(s + 300, e - 1, (_) => 150, counterBase: 120000);

    // First open scores it, which is also what freezes the trace.
    final live = await repo.getWorkout('w-frozen');
    expect((live['hr'] as List).isNotEmpty, isTrue);
    expect(live['trace_samples'], 600);
    expect(live['trace_coverage_pct'], 100);

    // The prune cutoff lands mid-session: only the 150 bpm second half is
    // left. That tail must not stand in for the banked full window.
    await LocalDb.pruneDecodedBeforeRecTs(s + 300);
    final tail = await repo.getWorkout('w-frozen');
    expect(tail['hr'], live['hr']);
    expect(tail['avg_hr'], live['avg_hr']);
    expect(tail['time_to_peak_min'], live['time_to_peak_min']);
    expect(tail['trace_samples'], 600);
    final listed = ((await repo.getWorkouts(range: 'all'))['workouts'] as List)
        .cast<Map>()
        .firstWhere((w) => w['id'] == 'w-frozen');
    expect(listed['avg_hr'], live['avg_hr']);
    expect(listed['max_hr'], live['max_hr']);

    // The band's 1 Hz window ages out — which is what used to blank the whole
    // chart half of this screen on day four, permanently.
    await LocalDb.pruneDecodedBeforeRecTs(e + 100000);
    expect(await LocalDb.hrSamplesInRange(s, e), isEmpty);

    final frozen = await repo.getWorkout('w-frozen');
    expect(frozen['hr'], live['hr']);
    expect(frozen['zone_bands'], live['zone_bands']);
    expect(frozen['time_to_peak_min'], live['time_to_peak_min']);
    expect(frozen['hr_drift_pct'], live['hr_drift_pct']);
    expect(frozen['min_hr'], live['min_hr']);
    expect(frozen['trace_samples'], 600);
    // avg_hr survives in its own column, as it already did.
    expect(frozen['avg_hr'], live['avg_hr']);

    // A session that aged out before the column existed gets NO trace — never
    // a reconstructed one.
    await LocalDb.putSession({
      'id': 'w-pre-trace',
      'start_ts': s - 10000,
      'end_ts': s - 9400,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'created_at': (s - 10000) * 1000,
    });
    final none = await repo.getWorkout('w-pre-trace');
    expect(none['hr'], isNull);
    expect(none['zone_bands'], isNull);
    expect(none['trace_samples'], isNull);
  });

  test('list heals a session banked before the hr bounds', () async {
    const s = 1500000;
    const e = 1500600;
    await LocalDb.putSession({
      'id': 'w-prebound',
      'start_ts': s,
      'end_ts': e,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 240,
      'max_hr': 240,
      'trace_samples': 601,
      'strain': 18.0,
      'calories': 900,
      'zone_min_json': '[0,0,0,0,10]',
      'created_at': s * 1000,
    });
    await _insertHr(s, e - 1, (t) => t < s + 30 ? 254 : 120, counterBase: 130000);
    final listed = ((await repo.getWorkouts(range: 'all'))['workouts'] as List)
        .cast<Map>()
        .firstWhere((w) => w['id'] == 'w-prebound');
    expect(listed['avg_hr'], 120);
    // strain/calories came from the rejected seconds. The list heals the
    // session itself: zones are rebinned from the plausible seconds, and a
    // figure the heal could not rescore (no anchors here) is hidden, not the
    // banked 18/900.
    expect(listed['strain'], isNull);
    expect(listed['calories'], isNull);
    expect(listed['zone_min'], [0.0, 9.5, 0.0, 0.0, 0.0]);
    expect((await LocalDb.session('w-prebound'))!['trace_json'], isNotNull);
  });

  test('a drain landing mid-rescore cannot turn a partial score into the heal',
      () async {
    const s = 2500000;
    await LocalDb.putSession({
      'id': 'w-drain-race',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 156,
      'max_hr': 170,
      'trace_json': '{"hr":[],"trace_seconds":600}',
      'trace_samples': 600,
      'created_at': s * 1000,
    });
    // mid-drain: only the first minute is in; the rest lands between the reads
    await _insertHr(s, s + 59, (_) => 120, counterBase: 250000);
    LocalRepositoryImpl.debugAfterStoredRead = () async {
      LocalRepositoryImpl.debugAfterStoredRead = null;
      await _insertHr(s + 60, s + 599, (_) => 160, counterBase: 250100);
    };
    addTearDown(() => LocalRepositoryImpl.debugAfterStoredRead = null);
    await repo.getWorkout('w-drain-race');
    final r = (await LocalDb.session('w-drain-race'))!;
    // scored from the whole window, not the 60 s partial read before the drain
    expect(r['avg_hr'], greaterThan(150));
    expect(r['trace_json'], contains('"trace_seconds":600'));
  });

  test('list hides a trace-less session whose stored hr is all rejected', () async {
    const s = 1600000;
    const e = 1600600;
    await LocalDb.putSession({
      'id': 'w-notrace',
      'start_ts': s,
      'end_ts': e,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 240,
      'max_hr': 240,
      'strain': 18.0,
      'calories': 900,
      'zone_min_json': '[0,0,0,0,10]',
      'created_at': s * 1000,
    });
    await _insertHr(s, e - 1, (t) => 240, counterBase: 140000);
    final listed = ((await repo.getWorkouts(range: 'all'))['workouts'] as List)
        .cast<Map>()
        .firstWhere((w) => w['id'] == 'w-notrace');
    expect(listed['avg_hr'], isNull);
    expect(listed['strain'], isNull);
    expect(listed['calories'], isNull);
  });

  test('list also drops hrr and vo2max of a trace-less all-rejected session', () async {
    const s = 1650000;
    await LocalDb.putSession({
      'id': 'w-notrace2',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 240,
      'max_hr': 240,
      'strain': 18.0,
      'hrr_bpm': 40.0,
      'vo2max_estimate': 50.0,
      'created_at': s * 1000,
    });
    await _insertHr(s, s + 599, (t) => 240, counterBase: 145000);
    final listed = ((await repo.getWorkouts(range: 'all'))['workouts'] as List)
        .cast<Map>()
        .firstWhere((w) => w['id'] == 'w-notrace2');
    expect(listed['hrr60'], isNull);
    expect(listed['vo2max_estimate'], isNull);
  });

  test('banked trace longer than a mostly-plausible tail keeps its trace', () async {
    const s = 2400000;
    await LocalDb.putSession({
      'id': 'w-pb-tail3',
      'start_ts': s,
      'end_ts': s + 1200,
      'type': 'run',
      'status': 'done',
      'duration_min': 20,
      'source': 'manual',
      'avg_hr': 150,
      'max_hr': 170,
      'trace_json': '{"hr":[],"trace_seconds":1200}',
      'trace_samples': 1200,
      'created_at': s * 1000,
    });
    // 600 tail seconds survive, 100 plausible: start was pruned
    await _insertHr(s + 600, s + 1199, (t) => t < s + 1100 ? 240 : 130, counterBase: 240000);
    await repo.getWorkout('w-pb-tail3');
    final r = (await LocalDb.session('w-pb-tail3'))!;
    expect(r['trace_json'], contains('"trace_seconds":1200'));
  });

  // A session scored before the bounds banked its rejected 254s as seconds
  // too, and those rows are still stored. Each seam must treat them as stored,
  // not pruned.
  Future<void> prebound(String id, int s, int banked, int counterBase) async {
    await LocalDb.putSession({
      'id': id,
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 240,
      'max_hr': 240,
      'trace_samples': banked,
      'created_at': s * 1000,
    });
    await _insertHr(s, s + 599, (t) => t < s + 30 ? 254 : 120,
        counterBase: counterBase);
  }

  test('getWorkout redraws a pre-bounds trace without the rejected seconds',
      () async {
    await prebound('w-pb-open', 1600000, 600, 140000);
    final w = await repo.getWorkout('w-pb-open');
    final hr = (w['hr'] as List).map((e) => e is Map ? e['hr'] ?? e['bpm'] : e);
    expect(hr, isNotEmpty);
    expect(hr.where((v) => v == 254), isEmpty);
    expect(w['avg_hr'], 120);
  });

  test('pre-bounds heal still runs when more rows arrived after banking',
      () async {
    // banked 580 s; the window now holds 600 stored, 100 of them rejected
    const s = 1650000;
    await LocalDb.putSession({
      'id': 'w-pb-more',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 240,
      'max_hr': 240,
      'trace_samples': 580,
      'created_at': s * 1000,
    });
    await _insertHr(s, s + 599, (t) => t < s + 100 ? 254 : 120,
        counterBase: 145000);
    await repo.getWorkout('w-pb-more');
    final r = (await LocalDb.session('w-pb-more'))!;
    expect(r['avg_hr'], 120);
    expect(r['trace_json'].toString().contains('254'), isFalse);
  });

  test('setWorkoutWindow rescoring a pre-bounds session is not refused',
      () async {
    await prebound('w-pb-win', 1700000, 600, 150000);
    await repo.setWorkoutWindow('w-pb-win', startTs: 1700000, endTs: 1700600);
    expect((await LocalDb.session('w-pb-win'))!['avg_hr'], 120);
  });

  test('rescore rebuilds an inclusive-window pre-bounds trace once', () async {
    // banked dur+1 (old inclusive window)
    await prebound('w-pb-once', 1800000, 601, 160000);
    await repo.getWorkout('w-pb-once');
    final first = (await LocalDb.session('w-pb-once'))!;
    expect(first['trace_json'], isNotNull);
    expect(first['trace_json'].toString().contains('254'), isFalse);
    await repo.getWorkout('w-pb-once');
    final second = (await LocalDb.session('w-pb-once'))!;
    expect(second['trace_json'], first['trace_json']);
    expect(second['trace_samples'], first['trace_samples']);
  });

  test('pre-bounds session with many rejected seconds drops its inflated score',
      () async {
    const s = 1900000;
    await LocalDb.putSession({
      'id': 'w-pb-heavy',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 200,
      'max_hr': 254,
      'zone_min_json': '[0,0,0,0,10]',
      'trace_samples': 600,
      'created_at': s * 1000,
    });
    // 30% of the window rejected
    await _insertHr(s, s + 599, (t) => t < s + 180 ? 254 : 120,
        counterBase: 170000);
    await repo.getWorkout('w-pb-heavy');
    final r = (await LocalDb.session('w-pb-heavy'))!;
    expect(r['max_hr'], lessThan(200));
    expect(r['zone_min_json'], isNot('[0.0,0.0,0.0,0.0,10.0]'));
    expect(jsonDecode(r['zone_min_json'] as String)[4], 0);
    // banked from the rejected readings, so the heal drops it
    expect(r['vo2max_estimate'], isNull);
  });

  test('heal clears the stale vo2max on the row it returns', () async {
    const s = 2500000;
    await LocalDb.putSession({
      'id': 'w-pb-vo2',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 200,
      'max_hr': 254,
      'trace_samples': 600,
      'vo2max_estimate': 55.0,
      'created_at': s * 1000,
    });
    await _insertHr(s, s + 599, (t) => t < s + 180 ? 254 : 120,
        counterBase: 220000);
    expect((await repo.getWorkout('w-pb-vo2'))['vo2max_estimate'], isNull);
  });

  test('clean inclusive-window session keeps its trace and vo2max', () async {
    const s = 2600000;
    await LocalDb.putSession({
      'id': 'w-clean-incl',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 120,
      'max_hr': 120,
      'trace_json': '{"hr":[],"trace_seconds":601}',
      'trace_samples': 601,
      'vo2max_estimate': 55.0,
      'created_at': s * 1000,
    });
    await _insertHr(s, s + 599, (t) => 120, counterBase: 230000);
    await repo.getWorkout('w-clean-incl');
    final r = (await LocalDb.session('w-clean-incl'))!;
    expect(r['trace_json'], '{"hr":[],"trace_seconds":601}');
    expect(r['vo2max_estimate'], 55.0);
  });

  test('pre-bounds session whose rows are all rejected serves no frozen trace',
      () async {
    const s = 2000000;
    await LocalDb.putSession({
      'id': 'w-pb-all',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 240,
      'max_hr': 240,
      'trace_json': '{"hr":[],"trace_seconds":600}',
      'trace_samples': 600,
      'strain': 18.0,
      'calories': 900,
      'zone_min_json': '[0,0,0,0,10]',
      'vo2max_estimate': 55.0,
      'created_at': s * 1000,
    });
    await _insertHr(s, s + 599, (t) => 240, counterBase: 180000);
    final w = await repo.getWorkout('w-pb-all');
    expect(w['avg_hr'], isNull);
    expect(w['vo2max_estimate'], isNull);
    expect(w['trace_samples'], isNull);
    final r = (await LocalDb.session('w-pb-all'))!;
    expect(r['trace_json'], isNull);
    expect(r['strain'], isNull);
    expect(r['calories'], isNull);
    expect(r['zone_min_json'], isNull);
  });

  test('tiny banked trace with no stored rows is left alone', () async {
    const s = 2300000;
    await LocalDb.putSession({
      'id': 'w-pb-tiny',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 130,
      'max_hr': 150,
      'trace_samples': 1,
      'strain': 9.0,
      'calories': 300,
      'created_at': s * 1000,
    });
    await repo.getWorkout('w-pb-tiny');
    final r = (await LocalDb.session('w-pb-tiny'))!;
    expect(r['avg_hr'], 130);
    expect(r['strain'], 9.0);
    expect(r['calories'], 300);
  });

  test('clearSessionHrTrace skips a row whose window moved', () async {
    const s = 2200000;
    await LocalDb.putSession({
      'id': 'w-pb-moved',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 150,
      'strain': 9.0,
      'created_at': s * 1000,
    });
    expect(
        await LocalDb.clearSessionHrTrace('w-pb-moved',
            ifWindow: (s, s + 500)),
        isFalse);
    expect((await LocalDb.session('w-pb-moved'))!['strain'], 9.0);
    expect(
        await LocalDb.clearSessionHrTrace('w-pb-moved',
            ifWindow: (s, s + 600)),
        isTrue);
    expect((await LocalDb.session('w-pb-moved'))!['strain'], isNull);
  });

  test('partially pruned window with a rejected-only tail keeps its trace',
      () async {
    const s = 2100000;
    await LocalDb.putSession({
      'id': 'w-pb-tail',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 150,
      'max_hr': 170,
      'trace_json': '{"hr":[],"trace_seconds":600}',
      'trace_samples': 600,
      'created_at': s * 1000,
    });
    // only the last 20s survive, all rejected
    await _insertHr(s + 580, s + 599, (t) => 240, counterBase: 190000);
    await repo.getWorkout('w-pb-tail');
    final r = (await LocalDb.session('w-pb-tail'))!;
    expect(r['trace_json'], isNotNull);
    expect(r['avg_hr'], 150);
  });

  test('short banked trace with a longer rejected-only tail keeps its trace',
      () async {
    const s = 2200000;
    await LocalDb.putSession({
      'id': 'w-pb-tail2',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 150,
      'max_hr': 170,
      'trace_json': '{"hr":[],"trace_seconds":60}',
      'trace_samples': 60,
      'created_at': s * 1000,
    });
    // 300 rejected seconds survive from the tail; they do not reach the start
    await _insertHr(s + 300, s + 599, (t) => 240, counterBase: 200000);
    await repo.getWorkout('w-pb-tail2');
    final r = (await LocalDb.session('w-pb-tail2'))!;
    expect(r['trace_json'], isNotNull);
    expect(r['avg_hr'], 150);
  });

  test('vo2max write is window guarded and clears with the scores', () async {
    const s = 2300000;
    await LocalDb.putSession({
      'id': 'w-vo2',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'vo2max_estimate': 40.0,
      'created_at': s * 1000,
    });
    await LocalDb.setSessionVo2max('w-vo2', 55.0, ifWindow: (s, s + 500));
    expect((await LocalDb.session('w-vo2'))!['vo2max_estimate'], 40.0);
    await LocalDb.setSessionScores('w-vo2',
        strain: 1, calories: 1, maxHr: 100, zoneMinJson: '[]',
        ifWindow: (s, s + 600), clearVo2max: true);
    expect((await LocalDb.session('w-vo2'))!['vo2max_estimate'], isNull);
  });

  test('list does not show stored hr of an all-rejected pre-bounds session',
      () async {
    const s = 2200000;
    await LocalDb.putSession({
      'id': 'w-pb-list',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 240,
      'max_hr': 240,
      'trace_samples': 601,
      'created_at': s * 1000,
    });
    await _insertHr(s, s + 599, (t) => 240, counterBase: 200000);
    final listed = ((await repo.getWorkouts(range: 'all'))['workouts'] as List)
        .cast<Map>()
        .firstWhere((w) => w['id'] == 'w-pb-list');
    expect(listed['avg_hr'], isNull);
    expect(listed['max_hr'], isNull);
    expect(listed['strain'], isNull);
    expect(listed['calories'], isNull);
  });

  test('no banked trace and a short rejected-only tail keeps the stored score',
      () async {
    const s = 2300000;
    await LocalDb.putSession({
      'id': 'w-nb-tail',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 150,
      'max_hr': 170,
      'created_at': s * 1000,
    });
    await _insertHr(s + 580, s + 599, (t) => 240, counterBase: 210000);
    await repo.getWorkout('w-nb-tail');
    expect((await LocalDb.session('w-nb-tail'))!['avg_hr'], 150);
  });

  test('partly worn pre-bounds session drops its inflated score', () async {
    const s = 2700000;
    await LocalDb.putSession({
      'id': 'w-pb-part',
      'start_ts': s,
      'end_ts': s + 3600,
      'type': 'run',
      'status': 'done',
      'duration_min': 60,
      'source': 'manual',
      'avg_hr': 200,
      'max_hr': 255,
      'strain': 18.0,
      'calories': 900,
      'zone_min_json': '[0,0,0,0,40]',
      'trace_samples': 2400,
      'created_at': s * 1000,
    });
    // 2400 s worn of 3600, 300 of them rejected
    await _insertHr(s, s + 2399, (t) => t < s + 300 ? 255 : 120,
        counterBase: 240000);
    await repo.getWorkout('w-pb-part');
    final r = (await LocalDb.session('w-pb-part'))!;
    expect(r['max_hr'], lessThan(200));
    expect(jsonDecode(r['zone_min_json'] as String)[4], 0);
  });

  test('list keeps an imported no-trace score over rejected-only band rows',
      () async {
    const s = 2800000;
    await LocalDb.putSession({
      'id': 'w-imp',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'whoop_export',
      'avg_hr': 150,
      'max_hr': 170,
      'strain': 12.0,
      'calories': 400,
      'created_at': s * 1000,
    });
    await _insertHr(s, s + 599, (t) => 240, counterBase: 250000);
    final listed = ((await repo.getWorkouts(range: 'all'))['workouts'] as List)
        .cast<Map>()
        .firstWhere((w) => w['id'] == 'w-imp');
    expect(listed['avg_hr'], 150);
    expect(listed['strain'], 12.0);
  });

  test('detail keeps an imported no-trace score over rejected-only band rows',
      () async {
    const s = 2900000;
    await LocalDb.putSession({
      'id': 'w-imp-d',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'whoop_export',
      'avg_hr': 150,
      'max_hr': 170,
      'strain': 12.0,
      'calories': 400,
      'created_at': s * 1000,
    });
    await _insertHr(s, s + 599, (t) => 240, counterBase: 260000);
    await repo.getWorkout('w-imp-d');
    final r = (await LocalDb.session('w-imp-d'))!;
    expect(r['avg_hr'], 150);
    expect(r['strain'], 12.0);
  });
}
