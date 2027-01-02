// Repository-layer P0 regressions, against the REAL LocalRepositoryImpl +
// LocalDb over sqflite_ffi.
//
// 10. getRecords() computes only `workouts_tracked` — the one key its only
//     caller reads. It used to `recentDayResults(3650)` (SELECT r.*, hr_curve
//     + hypnogram + HRV series for TEN YEARS) and jsonDecode every one on the
//     main isolate; then day/night counts from SQL plus a full personal-record
//     sweep; all of it for a screen that wanted an integer.

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';

void main() {
  late LocalRepositoryImpl repo;
  // Mutable so a test can declare a reproductive state (WH-07). Unset is the
  // conservative default and the cases below that want a phase say so.
  final profile = <String, dynamic>{'track_cycle': true};

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_repo_p0_test.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    repo = LocalRepositoryImpl(getProfileMap: () => profile);
  });

  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  setUp(() async {
    profile
      ..clear()
      ..addAll({'track_cycle': true});
    final db = await LocalDb.instance;
    await db.delete('journal');
    await db.delete('journal_metric');
    await db.delete('cycle_log');
    await db.delete('day_result');
    await db.delete('metric_series');
    await db.delete('sessions');
  });

  // ── fix 10 ───────────────────────────────────────────────────────────────
  test(
    'getRecords answers the ONE key its caller reads, touching no day_result '
    'payload at all',
    () async {
      String bundle(int? tstSec) => tstSec == null
          ? '{"scalars":{}}'
          : '{"sleep":{"accounting":{"value":{"tst_sec":$tstSec}}}}';

      await LocalDb.putDayResult(
        dayId: '2026-01-01',
        algoVersion: 41,
        payloadJson: bundle(21600),
        windowJson: '{}',
        series: const {'rhr': 52.0},
      );
      await LocalDb.putDayResult(
        dayId: '2026-01-02',
        algoVersion: 41,
        payloadJson: '<<truncated write>>', // not JSON at all
        windowJson: '{}',
      );

      final records = await repo.getRecords();
      // workout_screen reads ['workouts_tracked'] and nothing else, so nothing
      // else is computed — the day/night counts, the personal records, the
      // streaks and the resting-HR drift all had zero consumers.
      expect(records.keys, ['workouts_tracked']);
      expect(records['workouts_tracked'], 0);
    },
  );

  // ── MT-06 + MIND-04 ──────────────────────────────────────────────────────
  test('the caffeine CLOCK TIME reaches the correlation, and a 0/1 habit comes '
      'back as a group difference instead of being dropped', () async {
    // 30 days. Sleep efficiency falls with a later last cup; the habit is
    // ticked on the days efficiency is high, which is exactly the confound
    // the screen states and exactly what a difference of means measures.
    for (var i = 0; i < 30; i++) {
      final d = DateTime(2026, 6, 1 + i);
      final date = '2026-06-${(1 + i).toString().padLeft(2, '0')}';
      final late = i.isEven; // late coffee on alternate days
      await LocalDb.putJournalMetrics(date, {
        'caffeine_mg': JournalMetricValue(
          200,
          atMinuteOfDay: late ? 19 * 60 : 8 * 60,
        ),
        'walk': JournalMetricValue(late ? 0 : 1),
      });
      await LocalDb.putMetricSeriesValue(
        date,
        'efficiency',
        late ? 80.0 + (i % 3) : 92.0 + (i % 3),
      );
      expect(d.year, 2026);
    }

    final j = await repo.getJournalInsights(range: 'all');
    final rows = (j['numeric_insights'] as List).cast<Map<String, dynamic>>();

    // MT-06: `at_min` used to be dropped three lines before the analysis.
    final caffeine = rows.where((r) => r['field'] == 'caffeine_last_min');
    expect(
      caffeine,
      isNotEmpty,
      reason: 'the last cup never reached the correlation',
    );
    expect(caffeine.first['binary'], isFalse);

    // MIND-04: a tick box has no rho by construction, and the old guard
    // (`rho == null`) threw every one of them away.
    final walk = rows.where((r) => r['field'] == 'walk');
    expect(walk, isNotEmpty, reason: 'the habit half was dropped again');
    expect(walk.first['binary'], isTrue);
    expect(walk.first['delta'], isNotNull);
    expect(walk.first['n_with'], isNotNull);
    expect(walk.first['n_without'], isNotNull);
    expect(walk.first['rho'], isNull);
  });

  test("a wearable's estimated outcome never reaches the journal analysis",
      () async {
    // The caffeine set-up above, but every efficiency value is a wearable's
    // estimate (metric_method class): not a measured outcome to correlate.
    final db = await LocalDb.instance;
    for (var i = 0; i < 30; i++) {
      final date = '2026-06-${(1 + i).toString().padLeft(2, '0')}';
      final late = i.isEven;
      await LocalDb.putJournalMetrics(date, {
        'caffeine_mg': JournalMetricValue(
          200,
          atMinuteOfDay: late ? 19 * 60 : 8 * 60,
        ),
      });
      await LocalDb.putMetricSeriesValue(
          date, 'efficiency', late ? 80.0 + (i % 3) : 92.0 + (i % 3));
      await db.insert('metric_method', {
        'date': date,
        'key': 'efficiency',
        'method': 'hr_5min',
        'family': 'colmi',
        'class': 'estimated',
      });
    }
    final j = await repo.getJournalInsights(range: 'all');
    final rows = (j['numeric_insights'] as List).cast<Map<String, dynamic>>();
    expect(rows.where((r) => r['outcome'] == 'efficiency'), isEmpty);
    expect(rows, isEmpty);
  });

  // ── MIND-02 (edge keys) ──────────────────────────────────────────────────
  test(
    "an evening's alcohol is paired with the night that FOLLOWED, even when "
    'the next day has no journal entry',
    () async {
      // Alcohol logged every other evening only. Efficiency for date D is the
      // night that ended on the morning of D, so the truth here is
      // efficiency[D+1] = 95 - 3 * alcohol[D]. The logged day's own
      // efficiency comes from an un-logged evening and is unrelated.
      // March, not June: the test above marks June's efficiency as a
      // wearable estimate in metric_method, which setUp does not clear.
      String label(int i) =>
          '2026-03-${(1 + i).toString().padLeft(2, '0')}';
      for (var i = 0; i < 30; i += 2) {
        final units = (i ~/ 2) % 5;
        await LocalDb.putJournalMetrics(label(i), {
          'alcohol_units': JournalMetricValue(units.toDouble()),
        });
        await LocalDb.putMetricSeriesValue(
          label(i + 1),
          'efficiency',
          95.0 - 3 * units,
        );
        // Same-day value: an unrelated pattern, the wrong night.
        await LocalDb.putMetricSeriesValue(
          label(i),
          'efficiency',
          80.0 + ((i * 7) % 11),
        );
      }

      final j = await repo.getJournalInsights(range: 'all');
      final rows = (j['numeric_insights'] as List).cast<Map<String, dynamic>>();
      final alcohol = rows.where(
        (r) => r['field'] == 'alcohol_units' && r['outcome'] == 'efficiency',
      );
      expect(
        alcohol,
        isNotEmpty,
        reason: 'alcohol was paired with the night before it was drunk, or '
            'every pairing was dropped because the next day had no entry',
      );
      expect(alcohol.first['rho'] as double, lessThan(-0.9));
      expect(alcohol.first['n'], 15);
      expect(alcohol.first['helped'], isFalse);
    },
  );

  test(
    'a tagged evening is paired with the night that FOLLOWED, even when the '
    'next day has no journal entry',
    () async {
      // Journal rows only on Fridays (alcohol) and Tuesdays (nothing tagged),
      // nightly HRV every day, ~20 ms lower on the night after drinking. The
      // night that follows each entry (Saturday / Wednesday) is never
      // journaled, so the outcome axis has to reach past the journal rows.
      final start = DateTime.utc(2025, 1, 3); // a Friday
      String label(DateTime d) =>
          '${d.year.toString().padLeft(4, '0')}-'
          '${d.month.toString().padLeft(2, '0')}-'
          '${d.day.toString().padLeft(2, '0')}';
      for (var i = 0; i < 120; i++) {
        final d = start.add(Duration(days: i));
        final afterDrinking = d.weekday == DateTime.saturday;
        await LocalDb.putMetricSeriesValue(
          label(d),
          'rmssd',
          (afterDrinking ? 42.0 : 62.0) + (i * 7) % 5,
        );
        if (d.weekday == DateTime.friday) {
          await LocalDb.putJournal(label(d), '["alcohol"]', '');
        } else if (d.weekday == DateTime.tuesday) {
          await LocalDb.putJournal(label(d), '[]', '');
        }
      }

      final j = await repo.getJournalInsights(range: 'all');
      final rows = (j['insights'] as List).cast<Map<String, dynamic>>();
      final alcohol = rows.where(
        (r) => r['tag'] == 'alcohol' && r['outcome'] == 'rmssd',
      );
      expect(
        alcohol,
        isNotEmpty,
        reason: 'the night after a tagged evening was dropped because that '
            'day had no journal row of its own',
      );
      expect(alcohol.first['delta_pct'] as double, lessThan(-20));
      expect(alcohol.first['helped'], isFalse);
      expect(alcohol.first['n_with'], greaterThanOrEqualTo(15));
    },
  );

  test('the alignment caption reads the lag the correlation used', () {
    expect(journalFieldLag('caffeine_mg'), 1);
    expect(journalFieldLag('caffeine_last_min'), 1);
    expect(journalFieldLag('alcohol_units'), 1);
    expect(journalFieldLag('water_ml'), 1);
    expect(journalFieldLag('screens_min'), 1);
    expect(journalFieldLag('mood'), 0);
    expect(journalFieldLag('sleep_quality'), 0);
    // An unclassified custom field: neither direction is claimed.
    expect(journalFieldLag('my_custom_field'), isNull);
  });

  // ── MIND-12 ──────────────────────────────────────────────────────────────
  test(
    'the weekday test refuses under its history floor, and says why',
    () async {
      for (var i = 0; i < 20; i++) {
        await LocalDb.putMetricSeriesValue(
          '2026-06-${(1 + i).toString().padLeft(2, '0')}',
          'readiness',
          70.0 + i % 5,
        );
      }
      final w = await repo.getWeekdayEffect();
      expect(w['present'], isFalse);
      expect(w['note'], contains('need_history'));
      expect(w['meaningful'], isNull, reason: 'absent is not "no effect"');
    },
  );
}
