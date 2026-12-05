// A session is priced on the same per-method-family quiet levels as its day.
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/quiet_level.dart';
import 'package:openstrap_edge/data/db.dart';

import 'support/ed2a_recalc_fixture.dart';

void main() {
  setUpAll(edInit);
  setUp(() => edFresh('quiet_level_family.db'));
  tearDown(edDrop);

  test('a wearable session ignores band levels, and the reverse', () async {
    final db = await LocalDb.instance;
    Future<void> level(String d, double v, String family) async {
      await LocalDb.putMetricSeriesValue(d, 'quiet_hrr', v);
      await db.insert('metric_method', {
        'date': d,
        'key': 'quiet_hrr',
        'method': 'test',
        'family': family,
        'class': 'measured',
      });
    }

    for (final d in ['2026-09-01', '2026-09-02', '2026-09-03']) {
      await level(d, 0.1, 'hr_1hz');
    }
    await level('2026-09-04', 0.3, 'hr_1min');
    await level('2026-09-05', 0.3, 'hr_1min');

    final watch =
        await personalQuietLevelBefore('2026-09-06', deviceFamily: 'garmin');
    expect(watch.present, isFalse, reason: 'two watch levels is below three');
    final band =
        await personalQuietLevelBefore('2026-09-06', deviceFamily: 'gen4');
    expect(band.value!.days, 3);
  });

  test('repass gates read the day family, null falls back to band', () async {
    final db = await LocalDb.instance;
    Future<void> level(String d, String family) async {
      await LocalDb.putMetricSeriesValue(d, 'quiet_hrr', 0.2);
      await db.insert('metric_method', {
        'date': d,
        'key': 'quiet_hrr',
        'method': 'test',
        'family': family,
        'class': 'measured',
      });
    }

    for (final d in ['2026-09-01', '2026-09-02', '2026-09-03']) {
      await level(d, 'hr_1hz');
    }
    final engine = DerivationEngine();
    const blocked = {
      'scalars': {'strain': null},
      'absent_notes': {'strain': 'need_baseline:have=2,need=3'},
    };
    // band has 3 levels (reachable, owed); the watch has none (nothing pending,
    // so provably unreachable and not owed).
    expect(await engine.debugQuietLevelUnreachable('2026-09-06', 'gen4'),
        isFalse);
    expect(await engine.debugQuietLevelUnreachable('2026-09-06', 'garmin'),
        isTrue);
    expect(await engine.debugQuietLevelUnreachable('2026-09-06'), isFalse);
    expect(await engine.debugQuietRepassOwed('2026-09-06', blocked, 'gen4'),
        isTrue);
    expect(await engine.debugQuietRepassOwed('2026-09-06', blocked, 'garmin'),
        isFalse);
    expect(await engine.debugQuietRepassOwed('2026-09-06', blocked), isTrue);
  });

  test('imported days never set the level', () async {
    final db = await LocalDb.instance;
    Future<void> day(String d, {required bool imported}) async {
      await LocalDb.putDayResult(
        dayId: d,
        algoVersion: 1,
        payloadJson:
            imported ? '{"date":"$d","imported":true}' : '{"date":"$d"}',
        windowJson: '{}',
        finalized: true,
        source: imported ? 'whoop_export' : 'band',
        series: {'quiet_hrr': 0.2},
      );
      await db.insert('metric_method', {
        'date': d,
        'key': 'quiet_hrr',
        'method': 'test',
        'family': 'hr_1hz',
        'class': 'measured',
      });
    }

    await day('2026-09-01', imported: false);
    await day('2026-09-02', imported: false);
    for (final d in ['2026-09-03', '2026-09-04', '2026-09-05']) {
      await day(d, imported: true);
    }
    final lvl =
        await personalQuietLevelBefore('2026-09-06', deviceFamily: 'gen4');
    expect(lvl.present, isFalse, reason: 'two measured days is below three');
  });
}
