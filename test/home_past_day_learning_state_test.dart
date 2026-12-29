// A past day on Home said "Recovery · No reason recorded." while the baseline
// was still filling, a state Home already draws for today ("Learning your
// usual · N of 14 nights").
//
// The chain this pins, on one synthetic night at night 12 of 14:
//   1. derive: the composite abstains with `need_baseline:have=12,need=14`
//      (analytics), and the bundle stores it twice — on
//      `clinical.readiness_composite.note` and `readiness_absent_diag.note`;
//   2. store: `putDayResult` keeps both, and `LocalDb.readinessAbsentDiag`
//      reads the note back;
//   3. read: `getDayOverview` serves readiness with that note, as `getToday`
//      does, so Home's `_gap` and the detail screen can say why. It used to
//      serve a bare number, which lost the note, and the diag translators Home
//      falls back to only know `need_inputs:` and `unstable_baseline:`.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/compute/derivation_engine.dart'
    show kAlgoVersion;
import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const int _t0 = 1786700000; // a fixed epoch second, mid-August 2026
const int _nightSec = 4 * 3600; // past the 3 h resting-HR floor
const String _day = '2026-08-14'; // a settled past day, never "today"
const int _have = 12; // nights of baseline behind this one
const String _zDay = '2026-08-10'; // a z-capped past day, hand-built below

/// One night, derived by the real pipeline with [_have] prior nights of HRV
/// and resting-HR baseline: every measured input is short of its 14.
Map<String, dynamic> _derive() {
  final rr = <double>[], ts = <double>[];
  var t = _t0 * 1000.0;
  for (var i = 0; i < _nightSec; i++) {
    final v = 1000.0 + 16.0 * math.sin(2 * math.pi * i / 12);
    t += v;
    rr.add(v);
    ts.add(t);
  }
  final sleepTs = <int>[for (var i = 0; i < _nightSec; i++) _t0 + i];
  final hr = List<int>.filled(_nightSec, 58);
  return deriveDayBundle(
    DayBundleInput(
      date: _day,
      dayTsSec: sleepTs,
      dayHr: hr,
      sleepTsSec: sleepTs,
      sleepHr: hr,
      sleepRrMs: rr,
      sleepRrTsMs: ts,
      sleepSkinTemp: List<int>.filled(_nightSec, 0),
      sleepJson: const <String, dynamic>{'tst_sec': _nightSec},
      hypnoStages: const [],
      sleepOnsetSec: _t0,
      sleepOffsetSec: (ts.last / 1000).ceil() + 1,
      profile: const {'age': 30, 'sex': 'm', 'weight_kg': 70, 'height_cm': 175},
      deviceFamily: 'gen5',
      lnRmssdHistory: [for (var i = 0; i < _have; i++) 3.4 + 0.05 * (i % 3)],
      rhrHistory: [for (var i = 0; i < _have; i++) 56.0 + (i % 4)],
    ).toJson(),
  );
}

void main() {
  late Map<String, dynamic> bundle;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_home_past_day_learning_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    bundle = _derive();
    await LocalDb.putDayResult(
      dayId: _day,
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode(bundle),
      windowJson: '{}',
      finalized: true,
    );
    // A day whose composite computed but was held back by the z-cap: the
    // composite's own note is prose that names a driver, and the stored diag
    // carries the real reason (edge#305). Synthetic, not derived.
    await LocalDb.putDayResult(
      dayId: _zDay,
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode({
        'date': _zDay,
        'scalars': {'readiness': null},
        'clinical': {
          'readiness_composite': {
            'value': {'score': 99.0},
            'note': 'Composite of 3 inputs. Refused: temp (synthetic prose).',
          },
        },
        'readiness_absent_diag': {
          'note': 'unstable_baseline:z=9.100,cap=$kReadinessZCap',
        },
      }),
      windowJson: '{}',
      finalized: true,
    );
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  final repo = LocalRepositoryImpl(getProfileMap: () => const {'age': 30});

  test('derive makes the need_baseline note, and storage keeps it', () async {
    // Made: readiness abstains on a short baseline, and says so.
    expect((bundle['scalars'] as Map)['readiness'], isNull);
    final env = (bundle['clinical'] as Map)['readiness_composite'] as Map;
    expect('${env['note']}', startsWith('need_baseline:have=$_have,need=14'));
    // Stored: the diag Home and the detail screen read is on disk.
    final diag = await LocalDb.readinessAbsentDiag(_day);
    expect('${diag?['note']}', startsWith('need_baseline:have=$_have,need=14'));
  });

  test('the past-day read serves the note with the absent readiness', () async {
    final r = (await repo.getDayOverview(_day))['readiness'] as Map;
    expect(r['value'], '—');
    expect('${r['note']}', startsWith('need_baseline:have=$_have,need=14'));
  });

  test(
    'on a z-capped day the stored reason wins over the composite prose',
    () async {
      final r = (await repo.getDayOverview(_zDay))['readiness'] as Map;
      expect('${r['note']}', startsWith('unstable_baseline:'));
    },
  );

  testWidgets(
    'Home on that past day shows the learning state, not "No reason"',
    (t) async {
      final d = (await t.runAsync(() => HomeData.loadForDay(repo, _day)))!;
      expect(d.readiness.value, isNull);

      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(body: HomeScreen(hour: 15, data: d)),
        ),
      );
      await t.pumpAndSettle();

      // The Recovery gap row is what read "Recovery · No reason recorded." on
      // the phone. A calibrating ring is progress, not a gap, so it has none.
      // (This synthetic night has no daytime activity, so Strain keeps its own
      // gap row; that one is not B11.)
      final recoveryGap = find.byKey(const ValueKey('home-note:gap:recovery'));
      expect(
        find.descendant(
          of: recoveryGap,
          matching: find.text('No reason recorded.'),
        ),
        findsNothing,
      );
      expect(recoveryGap, findsNothing);
      // What today's ring shows at the same point in the baseline.
      expect(find.text('Learning your usual'), findsOneWidget);
      expect(find.text('$_have of 14 nights'), findsOneWidget);
    },
  );

  testWidgets(
    'the Recovery detail for that day says how many nights are left',
    (t) async {
      final d = (await t.runAsync(() => ReadinessData.loadForDay(repo, _day)))!;

      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: ReadinessDetail(data: d, day: _day),
          ),
        ),
      );
      await t.pumpAndSettle();

      // Today's detail at night 13 says "Need 1 more night"; 14 − 12 = 2.
      expect(find.textContaining('Nothing recorded says why'), findsNothing);
      expect(find.textContaining('Need 2 more nights'), findsOneWidget);
    },
  );
}
