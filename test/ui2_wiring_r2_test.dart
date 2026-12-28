// R2 wiring regressions — the numbers the screens were reading wrong.
//
// Each group below pins one bug that shipped, so the fix cannot quietly come
// undone:
//
//  · the cross-day rollup was served VERBATIM, with no version and no date, so
//    every readiness driver, the sleep coach and the body clock could be weeks
//    old under an older algorithm with nothing on screen to say so;
//  · chart points lost their timestamps, so "Today" and "N days ago" were
//    counted off the ARRAY INDEX and a sync gap read as continuous;
//  · the sleep trend captioned itself "vs your need" while subtracting the
//    28-day average;
//  · "days with a derived record in the last month" counted every derived day
//    since install, so anyone past their first month read "30 of 30".

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show ProfileAvatar;
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';

/// A [CoachConfig] that just answers the one question Home asks it, without a
/// keychain or a prefs store behind it.
class _Coach extends CoachConfig {
  _Coach(this._on);
  final bool _on;
  @override
  bool get configured => _on;
}

/// Local noon of `today - back`, the stamp `getChart` puts on a stored point.
int _noon(int back) {
  final n = DateTime.now();
  return DateTime(n.year, n.month, n.day - back, 12).millisecondsSinceEpoch ~/
      1000;
}

String _day(int back) {
  final n = DateTime.now();
  return dayLabelOf(DateTime(n.year, n.month, n.day - back));
}

class _FakeRepo extends LocalRepository {
  final Map<String, dynamic> insights;
  final List<String> days;
  final Map<String, dynamic> today;

  /// day id -> the `daytime_hrv` block `getDayHeart` serves for it.
  final Map<String, Map<String, dynamic>> daytimeHrv;

  /// day id -> the night `getDaySleepV2` serves for it.
  final Map<String, Map<String, dynamic>> nights;

  /// The `baselines` block `getDayHeart` serves for today.
  final Map<String, dynamic>? baselines;

  /// metric -> the stored points `getChart` serves for it.
  final Map<String, List<Map<String, num>>> charts;

  _FakeRepo(
      {this.insights = const {},
      this.days = const [],
      this.today = const {},
      this.daytimeHrv = const {},
      this.nights = const {},
      this.baselines,
      this.charts = const {}});

  int dayReads = 0;
  final chartReads = <String>[];

  @override
  Future<Map<String, dynamic>> getDayHeart(String date) async {
    dayReads++;
    return {
      'daytime_hrv': ?daytimeHrv[date],
      if (date == _day(0)) 'baselines': ?baselines,
    };
  }
  @override
  Future<Map<String, dynamic>> getDaySleepV2(String date) async {
    dayReads++;
    return nights[date] ?? const {};
  }

  @override
  Future<Map<String, dynamic>> getToday() async => today;
  @override
  Future<Map<String, dynamic>> getInsights() async => insights;
  @override
  Future<Map<String, dynamic>> getProfile() async => const {};
  @override
  Future<List<String>> availableDays() async => days;
  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async {
    chartReads.add(metric);
    return {'points': charts[metric] ?? const []};
  }
  // Health reads the wear block for the night's off-wrist stretches and the
  // day's naps. Absent here on purpose: an empty map is "we never looked",
  // which is what a fake with no fixture is.
  @override
  Future<Map<String, dynamic>> getDayWear(String date) async => const {};
  @override
  Future<Map<String, dynamic>> getDayNaps(String date) async => const {};
}

void main() {
  // ── the artifact behind four screens ──
  group('crossDayStaleReason', () {
    Map<String, dynamic> artifact({int? version, String? builtFor}) => {
          'algo_version': version ?? kAlgoVersion,
          'built_for_day': ?builtFor,
          'readiness_glassbox': const {'drivers': []},
        };

    test('an artifact stamped with today and this algo version is served', () {
      expect(
        LocalRepositoryImpl.crossDayStaleReason(
            artifact(builtFor: _day(0)), _day(0)),
        isNull,
      );
    });

    test('yesterday is still fine — the families are multi-day by design', () {
      expect(
        LocalRepositoryImpl.crossDayStaleReason(
            artifact(builtFor: _day(1)), _day(0)),
        isNull,
      );
    });

    test('past the age ceiling it is withheld, with the day it was built for',
        () {
      final r = LocalRepositoryImpl.crossDayStaleReason(
          artifact(
              builtFor: _day(LocalRepositoryImpl.crossDayMaxAgeDays + 1)),
          _day(0));
      expect(r?['kind'], 'stale');
      expect(r?['built_for_day'],
          _day(LocalRepositoryImpl.crossDayMaxAgeDays + 1));
    });

    test('an OLDER algo version is withheld however fresh the day', () {
      // The sharp case: a bump that changes the bundle SHAPE would otherwise be
      // served from the pre-bump artifact for the rest of the day, and the new
      // family silently sees nothing on the very pass the bump existed for.
      final r = LocalRepositoryImpl.crossDayStaleReason(
          artifact(version: kAlgoVersion - 1, builtFor: _day(0)), _day(0));
      expect(r?['kind'], 'algo_version');
    });

    test('an UNSTAMPED artifact cannot be shown to be fresh, so it is not', () {
      expect(
          LocalRepositoryImpl.crossDayStaleReason(
              artifact(builtFor: null), _day(0))?['kind'],
          'unstamped');
      expect(
          LocalRepositoryImpl.crossDayStaleReason(
              {'readiness_glassbox': const {}}, _day(0))?['kind'],
          'algo_version');
    });

    test('a day in the FUTURE is a clock that moved, not freshness', () {
      final n = DateTime.now();
      final ahead = dayLabelOf(DateTime(n.year, n.month, n.day + 40));
      expect(
          LocalRepositoryImpl.crossDayStaleReason(
              artifact(builtFor: ahead), _day(0))?['kind'],
          'stale');
    });
  });

  // ── the seam that dropped `t` ──
  group('chart points keep their date', () {
    test('pointsOf carries t through; seriesOf is still values-only', () {
      final chart = {
        'points': [
          {'t': _noon(2), 'v': 51},
          {'t': _noon(0), 'v': 54.5},
        ],
      };
      expect(pointsOf(chart).map((e) => e.v).toList(), [51.0, 54.5]);
      expect(pointsOf(chart).last.t, _noon(0));
      expect(seriesOf(chart), [51.0, 54.5]);
    });

    test('a point with no timestamp is not a dated point', () {
      expect(pointsOf({'points': [{'v': 51}]}), isEmpty);
    });

    test('a gap is a HOLE, not a shorter line', () {
      // The bug in one assertion: three stored points spread over seven days
      // used to be drawn as three evenly spaced samples, and the line ran
      // straight through the four missing days as though they were measured.
      final dense = denseDays([
        (t: _noon(6), v: 50.0),
        (t: _noon(2), v: 54.0),
        (t: _noon(0), v: 52.0),
      ], 7);
      expect(dense, [50.0, null, null, null, 54.0, null, 52.0]);
      expect(dense.length, 7);
    });

    test('a point outside the window is dropped, not clamped into it', () {
      expect(denseDays([(t: _noon(40), v: 50.0)], 7), List.filled(7, null));
    });

    test('the label counts REAL days, not array positions', () {
      // Two stored points a fortnight apart. Labelling off the index called the
      // older one "1 day ago" and the newer one "Today" whatever their dates.
      expect(axisDay(_noon(0)), 'Today');
      expect(axisDay(_noon(0), todayWord: 'Last night'), 'Last night');
      expect(axisDay(_noon(14)), '14 days ago');
      expect(axisDay(_noon(14), unitWord: 'nights'), '14 nights ago');
      expect(axisDay(null), '');
      expect(daysBehind(_noon(3)), 3);
    });

    test('a day is a calendar day, DST boundary or not', () {
      // Spring forward, America/New_York: local midnight on the 8th to local
      // midnight on the 10th is 47 hours, and `inDays` truncated that to ONE.
      // `denseDays` then wrote the 8th and the 9th into the same slot and the
      // older of the two vanished.
      //
      // These assertions are exact in every zone; they only had teeth in a
      // DST one, which is where the bug was reproduced.
      expect(
          calendarDaysBetween(
              DateTime(2026, 3, 8, 23, 59), DateTime(2026, 3, 10, 0, 1)),
          2);
      expect(
          calendarDaysBetween(DateTime(2026, 3, 9), DateTime(2026, 3, 10)), 1);
      // Autumn back, the 25-hour day.
      expect(
          calendarDaysBetween(DateTime(2026, 11, 1), DateTime(2026, 11, 2)), 1);
      // Time of day never counts: one minute before midnight and one minute
      // after are a whole day apart, not zero.
      expect(
          calendarDaysBetween(
              DateTime(2026, 6, 1, 23, 59), DateTime(2026, 6, 2, 0, 1)),
          1);
    });
  });

  // ── the last thirty CALENDAR days ──
  group('HealthData.load', () {
    test('consistency counts the last 30 calendar days, not all history', () async {
      final repo = _FakeRepo(
        // 45 derived days, but only 10 of them inside the last month.
        days: [
          for (var i = 0; i < 10; i++) _day(i),
          for (var i = 40; i < 75; i++) _day(i),
        ],
      );
      expect((await HealthData.load(repo)).daysWithData, 10);
    });

    test('a withheld rollup arrives as a reason, not as silence', () async {
      final d = await HealthData.load(_FakeRepo(insights: const {
        'stale': {'kind': 'algo_version'},
      }));
      expect(d.insightsStale?['kind'], 'algo_version');
      expect(d.need.value, isNull);
    });

    // The HRV and resting HR cards take their band from the pipeline's own
    // baseline, read off getDayHeart, never from the chart. The chart below
    // is flat at 50, so a priorTo band would say "Normal"; only the baseline
    // (centre 60, spread 4: 55.0-65.0) says tonight's 50 is below usual.
    testWidgets('HRV and resting HR are judged against the pipeline baseline',
        (t) async {
      List<Map<String, num>> flat(num v) => [
            for (var i = 20; i >= 0; i--) {'t': _noon(i), 'v': v},
          ];
      final d = await t.runAsync(() => HealthData.load(_FakeRepo(
            charts: {'hrv': flat(50), 'resting_hr': flat(50)},
            baselines: const {
              'hrv': {'baseline': 60, 'spread': 4, 'n_valid': 30},
              'resting_hr': {'baseline': 60, 'spread': 4, 'n_valid': 30},
            },
          )));
      expect(d!.baselines?['hrv'], isNotNull);
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(body: HealthScreen(data: d, tab: 2)),
      ));
      await t.pumpAndSettle();
      // Both cards read below: bad news for HRV, good news for resting HR.
      expect(find.text('Below usual'), findsNWidgets(2));
      expect(find.text('· −10 ms from your usual 60 ms'), findsOneWidget);
      expect(find.text('· −10 bpm from your usual 60 bpm'), findsOneWidget);
    });
  });

  // ── the caption and the number have to be the same subtraction ──
  group('Health · Trends', () {
    HealthData sleepFixture({Metric need = Metric.empty}) => HealthData(
          today: const {
            'sleep': {
              'duration_min': {
                'value': 420,
                'confidence': .8,
                'tier': 'ESTIMATE',
              },
            },
          },
          charts: {
            'sleep': [
              for (var i = 29; i >= 1; i--) (t: _noon(i), v: 400.0),
              (t: _noon(0), v: 420.0),
            ],
          },
          need: need,
        );

    Future<void> pump(WidgetTester t, HealthData d) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        // Trends. Explore was inserted at index 1, so Trends moved to 2.
        home: Scaffold(body: HealthScreen(data: d, tab: 2)),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('with no sleep need, the verdict is against your usual range',
        (t) async {
      // 28 nights alternating 6h 30m / 6h 50m: usual 6h 40m, and tonight's
      // 7h is above the band. Same subtraction as the words under it.
      await pump(
          t,
          HealthData(charts: {
            'sleep': [
              for (var i = 28; i >= 1; i--)
                (t: _noon(i), v: i.isEven ? 390.0 : 410.0),
              (t: _noon(0), v: 420.0),
            ],
          }));
      expect(find.text('Above usual'), findsOneWidget);
      expect(find.text('· +20m from your usual 6h 40m'), findsOneWidget);
    });

    testWidgets('captioned "vs your need", the delta IS vs the need',
        (t) async {
      // The bug: the caption changed and the subtraction did not, so the user
      // read 20m — the distance from their own average — under the words "vs
      // your 7h 42m need". The real shortfall is 42m.
      await pump(
          t,
          sleepFixture(
              need: const Metric(
                  value: 462, unit: 'min', confidence: .7, tier: MetricTier.estimate)));
      expect(find.text('42m'), findsOneWidget);
      expect(find.text('20m'), findsNothing);
      expect(find.text('vs your 7h 42m need'), findsOneWidget);
    });

    testWidgets('under two weeks it abstains and says how many days it has',
        (t) async {
      // "vs your 28-day average" used to be printed from the SECOND stored
      // value. Now there is no comparison at all until the range exists.
      await pump(
          t,
          HealthData(charts: {
            'sleep': [(t: _noon(1), v: 400.0), (t: _noon(0), v: 420.0)],
          }));
      expect(
          find.text('Your usual range appears after 15 days. 2 so far.'),
          findsOneWidget);
      expect(find.text('Above usual'), findsNothing);
    });
  });

  // ── an older night is not today's number ──
  //
  // This used to say the opposite: getToday holds the last scored night over
  // until today's settles, and Home printed it with one sentence naming the
  // night. On a phone the sentence loses — a figure in the today slot reads as
  // today's, so a morning the strap was never worn showed last week's sleep as
  // this morning's. The numbers stop at the loader now and the reason travels
  // in their place.
  group('held-over overnight', () {
    Map<String, dynamic> bundle(String state, {bool prior = true}) => {
          'status': {
            'today_day': '2026-05-20',
            'overnight_state': state,
            'overnight_day': '2026-05-16',
            'showing_prior_overnight': prior,
          },
          'daily': {
            'readiness': {'value': 82, 'confidence': .8, 'tier': 'HIGH'},
            'resting_hr': {'value': 51, 'confidence': .8, 'tier': 'HIGH'},
          },
          'sleep': {
            'duration_min': {'value': 430, 'confidence': .8, 'tier': 'HIGH'},
          },
        };

    test('the three overnight figures are refused', () async {
      final d = await HomeData.load(_FakeRepo(today: bundle('missing')));
      expect(d.readiness.value, isNull);
      expect(d.sleepMin.value, isNull);
      expect(d.rhr.value, isNull);
      // The night is still resolvable — it is just no longer a reading.
      expect(d.heldOverNight, '2026-05-16');
      // ...and nothing arrived for today: not a night that is settling.
      expect(d.overnightBuilding, isFalse);
    });

    // A night still computing and a night that never happened are different
    // absences: one resolves itself, the other wants a sync.
    test('the absence says which of the two it is', () async {
      final building = await HomeData.load(_FakeRepo(today: bundle('building')));
      expect(building.readiness.note, contains('still being worked out'));
      expect(building.overnightBuilding, isTrue);

      final missing = await HomeData.load(_FakeRepo(today: bundle('missing')));
      expect(missing.readiness.note, contains('reached the app'));
    });

    test("today's own night is served as itself", () async {
      final d = await HomeData.load(
          _FakeRepo(today: bundle('ready', prior: false)));
      expect(d.readiness.value, 82);
      expect(d.rhr.value, 51);
      expect(d.heldOverNight, isNull);
    });

    Widget frame(HomeData d) => MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(body: HomeScreen(data: d, hour: 20)));

    testWidgets('a day with nothing of its own says where the data stops',
        (t) async {
      await t.pumpWidget(frame(
          const HomeData(dayId: '2026-05-20', heldOverNight: '2026-05-16')));
      expect(find.text('Nothing recorded for today'), findsOneWidget);
      expect(find.textContaining('16 May'), findsOneWidget);
    });

    // The same empty screen, on an install that has never scored anything, is
    // a first run and gets the first-run words.
    testWidgets('a genuine first run keeps its own card', (t) async {
      await t.pumpWidget(frame(const HomeData(dayId: '2026-05-20')));
      expect(find.text('No nights scored yet'), findsOneWidget);
    });

    // A bare day during a live workout is missing COMPUTE, not data: the
    // session holds derivation (DeriveScheduler.setWorkoutActive), so "sync
    // the band" is a false answer — the sync completes and changes nothing.
    // The card must name the workout instead.
    testWidgets('a bare day during a live workout blames the workout, not sync',
        (t) async {
      await t.pumpWidget(MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(
              body: HomeScreen(
                  data: HomeData(
                      dayId: '2026-05-20', heldOverNight: '2026-05-16'),
                  hour: 20,
                  workoutLive: true))));
      expect(find.text('A workout is still running'), findsOneWidget);
      expect(find.text('Nothing recorded for today'), findsNothing);
      expect(find.text('Sync your device'), findsNothing);
    });
  });

  // ── the one observation Home is allowed to make ──
  //
  // The watch earns Home because of WHEN it is useful, not how alarming it is:
  // amber has no notification, so before this the earliest signal the app
  // produces could only be found by opening Health and scrolling to it.
  group('illness watch on Home', () {
    Widget frame(HomeData d, {DateTime? now}) => MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
            body: HomeScreen(
                data: d, hour: 9, now: now ?? DateTime(2026, 5, 20, 9))));

    const base = HomeData(dayId: '2026-05-20');

    testWidgets('amber shows — this is the whole point of the change',
        (t) async {
      await t.pumpWidget(frame(base.copyOrIllness('amber', '2026-05-20', 2.4)));
      expect(find.textContaining('outside your normal range'), findsOneWidget);
    });

    // The watch is a verdict about the newest SETTLED night. While the night
    // just ended is still arriving (night_in_progress — the ring says
    // "Sleeping…") or finishing (provisional), the only verdict there is is
    // an older night's, shown above that ring as if it were last night.
    testWidgets('held back while the night just ended is still settling',
        (t) async {
      for (final s in ['night_in_progress', 'provisional']) {
        await t.pumpWidget(frame(base.copyOrIllness('amber', '2026-05-20', 2.4,
            recoveryState: s)));
        expect(find.textContaining('normal range'), findsNothing, reason: s);
        expect(find.textContaining('add up to a raised'), findsNothing,
            reason: s);
      }
      // Settled: the same verdict is shown.
      await t.pumpWidget(frame(base.copyOrIllness('amber', '2026-05-20', 2.4,
          recoveryState: 'final')));
      expect(find.textContaining('outside your normal range'), findsOneWidget);
    });

    // A held-over night only means "settling" when today's records actually
    // arrived and are being worked out (overnight_state 'building'). When
    // nothing arrived ('missing' — the band was not worn or not synced) there
    // is no settling night: the DATED verdict is still true and stays.
    testWidgets('held back while a held-over night is still being built',
        (t) async {
      await t.pumpWidget(frame(base.copyOrIllness('red', '2026-05-20', 3.1,
          recoveryState: 'final',
          heldOverNight: '2026-05-19',
          overnightBuilding: true)));
      expect(find.textContaining('add up to a raised'), findsNothing);
      expect(find.textContaining('normal range'), findsNothing);
    });

    testWidgets('a stale held-over night keeps the dated verdict', (t) async {
      await t.pumpWidget(frame(base.copyOrIllness('amber', '2026-05-19', 2.2,
          recoveryState: 'final',
          heldOverNight: '2026-05-16',
          overnightBuilding: false)));
      expect(find.textContaining('The night ending'), findsOneWidget);
      expect(find.textContaining('19 May'), findsOneWidget);
    });

    testWidgets('red shows, and claims no streak it cannot back',
        (t) async {
      await t.pumpWidget(frame(base.copyOrIllness('red', '2026-05-20', 3.1)));
      expect(find.textContaining('add up to a raised resting heart rate'), findsOneWidget);
      // Accumulated evidence, not a streak: one high night can turn it red.
      expect(find.textContaining('in a row'), findsNothing);
      expect(find.textContaining('running above'), findsNothing);
    });

    testWidgets('green is SILENT, not a card saying you are fine', (t) async {
      await t.pumpWidget(frame(base.copyOrIllness('green', '2026-05-20', 0.2)));
      expect(find.textContaining('normal range'), findsNothing);
      expect(find.textContaining('add up to a raised'), findsNothing);
    });

    testWidgets('no state at all is silent too — the CUSUM wants 7 nights',
        (t) async {
      await t.pumpWidget(frame(base));
      expect(find.textContaining('normal range'), findsNothing);
    });

    testWidgets('a negative z says BELOW while the run is still up', (t) async {
      // The stored z is the latest night's own deviation and can be negative
      // while the accumulator is still raised — it only clears after two
      // nights back under. Printing "1.3 deviations" without a direction read
      // as "above your baseline, 1.3 below it".
      await t.pumpWidget(frame(base.copyOrIllness('red', '2026-05-20', -1.3)));
      expect(find.textContaining('though that night alone was below it'),
          findsOneWidget);
    });

    testWidgets('an older night is named rather than called last night',
        (t) async {
      // The day label is the morning that night ENDED on; the title says so
      // ("the night ending …") instead of leaving it readable as the night of
      // that date — the night after it.
      await t.pumpWidget(frame(base.copyOrIllness('amber', '2026-05-19', 2.2)));
      expect(find.textContaining('The night ending'), findsOneWidget);
      expect(find.textContaining('19 May'), findsOneWidget);
      expect(find.textContaining('Last night'), findsNothing);
    });

    // The watch publishes the newest SETTLED night, which after a few days off
    // the wrist is days old — and the red title carries no date, so it would
    // read as current. Older verdicts live in Observations, not on Home.
    testWidgets('a verdict older than yesterday stays off Home', (t) async {
      await t.pumpWidget(frame(base.copyOrIllness('red', '2026-05-16', 3.1)));
      expect(find.textContaining('add up to a raised'), findsNothing);
      expect(find.textContaining('normal range'), findsNothing);
    });

    testWidgets('an undated verdict renders nothing', (t) async {
      await t.pumpWidget(frame(base.copyOrIllness('red', null, 3.1)));
      expect(find.textContaining('add up to a raised'), findsNothing);
    });

    // A screen that stays mounted across midnight with no new sync keeps the
    // payload it loaded; the verdict ages by the CLOCK, not by the payload.
    testWidgets('the card expires when the calendar moves on', (t) async {
      final d = base.copyOrIllness('red', '2026-05-19', 3.1);
      await t.pumpWidget(frame(d, now: DateTime(2026, 5, 20, 9)));
      expect(find.textContaining('add up to a raised'), findsOneWidget);
      await t.pumpWidget(frame(d, now: DateTime(2026, 5, 21, 9)));
      expect(find.textContaining('add up to a raised'), findsNothing);
    });

    testWidgets("yesterday's night is not called last night on a new day",
        (t) async {
      // Loaded on the 20th about the 20th's night; it is now the 21st.
      await t.pumpWidget(frame(base.copyOrIllness('amber', '2026-05-20', 2.4),
          now: DateTime(2026, 5, 21, 9)));
      expect(find.textContaining('20 May sat outside'), findsOneWidget);
      expect(find.textContaining('Last night'), findsNothing);
    });
  });

  // The date is the WAKE day (the morning the night ended on). The title says
  // so in the reader's own language instead of leaving "{day} sat outside…"
  // readable as the night of that date.
  test('the earlier night is named as the night that ended that day', () {
    const enOut = 'The night ending Friday, 25 December sat outside your '
        'normal range';
    final en = lookupAppLocalizations(const Locale('en'));
    expect(en.homeIllnessAmberOtherNight('Friday, 25 December'), enOut);
    expect(en.healthIllnessDayTitle('Friday, 25 December'), enOut);
    final de = lookupAppLocalizations(const Locale('de'));
    expect(de.homeIllnessAmberOtherNight('Freitag, 25 Dezember'),
        'Die Nacht auf Freitag, 25 Dezember lag außerhalb deines '
        'Normalbereichs');
    expect(de.healthIllnessDayTitle('Freitag, 25 Dezember'),
        'Die Nacht auf Freitag, 25 Dezember lag außerhalb deines normalen '
        'Bereichs');
    // Portuguese: "dia" is gender-neutral, so the title works for every
    // weekday (segunda-feira is feminine, sábado/domingo are masculine).
    final pt = lookupAppLocalizations(const Locale('pt'));
    expect(
        pt.homeIllnessAmberOtherNight('Sábado, 25 de dezembro'),
        'A noite que terminou no dia Sábado, 25 de dezembro ficou fora da '
        'sua faixa normal');
    expect(
        pt.healthIllnessDayTitle('Segunda-feira, 20 de maio'),
        'A noite que terminou no dia Segunda-feira, 20 de maio ficou fora '
        'da sua faixa normal');
  });

  // Health's copy of the watch takes the same freshness rule as Home and the
  // push, judged against the day the payload was built for.
  group('illness watch on Health', () {
    Future<void> pump(WidgetTester t, String? illnessDay,
        {DateTime? now, String state = 'red'}) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: HealthScreen(
            now: now ?? DateTime(2026, 5, 20, 9),
            data: HealthData(today: {
              'status': {'today_day': '2026-05-20'},
              'illness': {'state': state, 'date': illnessDay, 'z': 3.1},
            }),
          ),
        ),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('a red night yesterday shows', (t) async {
      await pump(t, '2026-05-19');
      expect(find.textContaining('add up to a raised resting heart rate'), findsOneWidget);
      expect(find.textContaining('in a row'), findsNothing);
      expect(find.textContaining('running above'), findsNothing);
    });

    testWidgets('a red night four days back does not', (t) async {
      await pump(t, '2026-05-16');
      expect(find.textContaining('add up to a raised resting heart rate'), findsNothing);
    });

    testWidgets('an undated verdict renders nothing', (t) async {
      await pump(t, null);
      expect(find.textContaining('add up to a raised resting heart rate'), findsNothing);
    });

    testWidgets('the card expires when the calendar moves on', (t) async {
      // Same cached payload (built for the 20th), but it is now the 21st.
      await pump(t, '2026-05-19', now: DateTime(2026, 5, 21, 9));
      expect(find.textContaining('add up to a raised resting heart rate'), findsNothing);
    });

    // "Last night" and the gate read the same clock: an amber verdict about
    // the clock's own day is last night, one about the day before is named.
    testWidgets('amber names the night by the same clock the gate uses',
        (t) async {
      await pump(t, '2026-05-20', state: 'amber');
      expect(find.textContaining('Last night sat outside'), findsOneWidget);
      await pump(t, '2026-05-20', state: 'amber', now: DateTime(2026, 5, 21, 9));
      expect(find.textContaining('Last night sat outside'), findsNothing);
      expect(find.textContaining('20 May sat outside'), findsOneWidget);
    });
  });

  // ── a rebuild the user never hears about is data quietly vanishing ──
  group('dbRebuiltCard', () {
    test('says nothing when nothing was rebuilt', () {
      expect(dbRebuiltCard(null), isNull);
    });

    test('names the EMPTY tables, not just the recovered count', () {
      final card = dbRebuiltCard((
        cause: 'database disk image is malformed',
        quarantinePath: '/data/openstrap.corrupt.1755300000.db',
        salvaged: const {'day_result': 412, 'food_entry': 0, 'med_dose': 0},
      ), null, null, true)!;
      // The reassuring half.
      expect(card.why, contains('day_result 412'));
      // The half that actually tells someone their food log is gone. A summed
      // "412 rows recovered" would have read as good news.
      expect(card.why, contains('Empty:'));
      expect(card.why, contains('food_entry'));
      expect(card.why, contains('med_dose'));
      // And the original is still on disk — never imply a delete.
      expect(card.why, contains('/data/openstrap.corrupt.1755300000.db'));
      expect(card.why, contains('nothing was '));
    });

    test('Home leaves out table names, the path and the cause', () {
      final card = dbRebuiltCard((
        cause: 'database disk image is malformed',
        quarantinePath: '/data/x.db',
        salvaged: const {'decoded_onehz': 9, 'food_entry': 0},
      ))!;
      expect(card.why, contains('Empty: Food log.'));
      expect(card.why, contains('kept on this phone'));
      expect(card.why, isNot(contains('decoded_onehz')));
      expect(card.why, isNot(contains('/data/x.db')));
      expect(card.why, isNot(contains('malformed')));
      expect(card.why, isNot(contains('Nothing could be read back')));
    });

    test('does not pretend when nothing came back', () {
      final card = dbRebuiltCard((
        cause: 'file is not a database',
        quarantinePath: '/data/x.db',
        salvaged: const {'day_result': 0},
      ))!;
      expect(card.why, contains('Nothing could be read back'));
    });
  });

  // ── the absence diagnostic reaches the user, not just Firebase ──
  //
  // `readiness_absent_diag` is produced on every day readiness comes back
  // absent — which input was missing, how many of your own nights are behind
  // each — and its only destination was a telemetry breadcrumb.
  group('why is this blank', () {
    Future<void> pump(WidgetTester t, Widget w) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
          theme: buildTheme(Brightness.light), home: Scaffold(body: w)));
      await t.pumpAndSettle();
    }

    testWidgets('the empty hero on Home is a door, not a dead end', (t) async {
      await pump(
          t,
          HomeScreen(
              hour: 10,
              data: const HomeData(
                  dayId: '2026-05-20',
                  steps: Metric(
                      value: 4200,
                      unit: 'steps',
                      confidence: .9,
                      tier: MetricTier.high))));
      expect(find.text('Recovery is not scored today'), findsOneWidget);
      expect(find.text('See what was missing'), findsOneWidget);
    });

    testWidgets('the detail names each input and QUOTES the pipeline',
        (t) async {
      await pump(
          t,
          const ReadinessDetail(
              data: ReadinessData(
                  readiness: Metric(note: 'need_baseline:have=6,need=14'),
                  absentDiag: {
            'hrv': {'value': true, 'baseline_n': 6, 'baseline_sd': 0.11},
            'rhr': {'value': false, 'baseline_n': 6, 'baseline_sd': 1.2},
            'note': 'need_baseline:have=6,need=14',
          })));
      expect(find.text('What went into it'), findsNothing);
      expect(find.text('What was missing'), findsOneWidget);
      // Presence and history are separate facts, and both are the pipeline's.
      expect(find.textContaining('Measured · 6 of 14 nights'), findsOneWidget);
      expect(find.textContaining('Not measured · 6 of 14 nights'),
          findsOneWidget);
      // The banner says it once, off the note. 14 − 6 = 8.
      expect(find.textContaining('Need 8 more nights'), findsOneWidget);
      expect(find.textContaining('before recovery can score'), findsNothing);
    });

    testWidgets('a scored day carries no diagnostic at all', (t) async {
      await pump(
          t,
          const ReadinessDetail(
              data: ReadinessData(
                  readiness: Metric(
                      value: 74, confidence: .8, tier: MetricTier.high))));
      expect(find.text('What was missing'), findsNothing);
    });

    const diag = {
      'hrv': {'value': true, 'baseline_n': 6, 'baseline_sd': 0.11},
      'rhr': {'value': true, 'baseline_n': 6, 'baseline_sd': 1.2},
      'note': 'need_inputs:have=1,need=2,weight=0.4,need_weight=0.5',
    };

    testWidgets('a need_baseline note does not print the reason twice',
        (t) async {
      await pump(
          t,
          const ReadinessDetail(
              data: ReadinessData(
                  readiness: Metric(note: 'need_baseline:have=6,need=14'),
                  absentDiag: {
            'hrv': {'value': true, 'baseline_n': 6, 'baseline_sd': 0.11},
            'rhr': {'value': true, 'baseline_n': 6, 'baseline_sd': 1.2},
            'note': 'need_baseline:have=6,need=14',
          })));
      expect(find.textContaining('before recovery can score'), findsNothing);
      expect(find.textContaining('Need 8 more nights'), findsOneWidget);
    });

    testWidgets('a held-over night still shows the reason once', (t) async {
      await pump(
          t,
          const ReadinessDetail(
              data: ReadinessData(
                  heldOverNight: '2026-05-16', absentDiag: diag)));
      expect(find.textContaining('The last night scored was'), findsOneWidget);
      expect(find.textContaining('before recovery can score'),
          findsOneWidget);
    });
  });

  // ── L4: the coverage denominator under a long trend ──
  group('wear strip', () {
    Future<void> pump(WidgetTester t, MetricData d) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(body: MetricDetail('resting_hr', data: d))));
      await t.pumpAndSettle();
    }

    testWidgets('says how much of the window was actually worn', (t) async {
      // Twelve worn days inside a thirty-day window. The line above is drawn
      // from the same twelve and used to be the only thing on the card.
      await pump(
          t,
          MetricData(
            daysAvailable: 40,
            series: [for (var i = 11; i >= 0; i--) (t: _noon(i), v: 54.0)],
            wear: [for (var i = 11; i >= 0; i--) (t: _noon(i), v: 480.0)],
          ));
      // The screen opens on Today; the denominator is a long-range thing.
      await t.tap(find.text('30 days'));
      await t.pumpAndSettle();
      expect(find.text('Worn'), findsOneWidget);
      expect(find.textContaining('12 of these 30 days have a wear record'),
          findsOneWidget);
    });

    testWidgets('a seven-day window does not get one', (t) async {
      // A week you either wore or did not; the denominator changes nothing.
      await pump(
          t,
          MetricData(
            daysAvailable: 40,
            series: [for (var i = 11; i >= 0; i--) (t: _noon(i), v: 54.0)],
            wear: [for (var i = 11; i >= 0; i--) (t: _noon(i), v: 480.0)],
          ));
      await t.tap(find.text('7 days'));
      await t.pumpAndSettle();
      expect(find.text('Worn'), findsNothing);
    });
  });

  // ── a tile opens today, not the widest range the install can fill ──
  group('MetricDetail default range', () {
    Future<void> pump(WidgetTester t, String key, MetricData d) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(body: MetricDetail(key, data: d))));
      await t.pumpAndSettle();
    }

    // The old default was index 2, clamped to whatever the install could fill
    // — so it landed on 30 days, or on 7 for a young install, and moved as the
    // install aged. It was never today.
    testWidgets('opens on today however much history there is', (t) async {
      await pump(
          t,
          'resting_hr',
          MetricData(
            daysAvailable: 400,
            series: [for (var i = 200; i >= 0; i--) (t: _noon(i), v: 54.0)],
          ));
      expect(find.text('Today'), findsWidgets);
      // Today's headline is today's reading, not a window average.
      expect(find.textContaining('Daily average'), findsNothing);
    });

    testWidgets('the range switcher still goes wide', (t) async {
      await pump(
          t,
          'resting_hr',
          MetricData(
            daysAvailable: 400,
            series: [for (var i = 200; i >= 0; i--) (t: _noon(i), v: 54.0)],
          ));
      await t.tap(find.text('30 days'));
      await t.pumpAndSettle();
      expect(find.textContaining('Daily average'), findsOneWidget);
    });
  });

  // ── the coach is findable before it is set up ──
  group('the coach chip on Today', () {
    Widget frame(bool configured) => MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ChangeNotifierProvider<CoachConfig>.value(
          value: _Coach(configured),
          child: const Scaffold(
              body: HomeScreen(data: HomeData(dayId: '2026-05-20'), hour: 20)),
        ));

    testWidgets('no model: the chip invites setting the coach up', (t) async {
      await t.pumpWidget(frame(false));
      expect(find.byIcon(LucideIcons.sparkles), findsOneWidget);
      expect(find.text('Set up the coach'),
          findsOneWidget);
      // Profile is the avatar every tab carries, not a gear on Home.
      expect(find.byType(ProfileAvatar), findsOneWidget);
      expect(find.byIcon(LucideIcons.settings), findsNothing);
    });

    testWidgets('a configured coach: the chip asks it', (t) async {
      await t.pumpWidget(frame(true));
      expect(find.byIcon(LucideIcons.sparkles), findsOneWidget);
      expect(find.text('Ask the coach'), findsOneWidget);
    });
  });

  // ── the breakdown describes today, so it only shows on today ──
  group('steps breakdown', () {
    Future<void> pump(WidgetTester t) async {
      t.view.physicalSize = const Size(390 * 3, 2400 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
              body: MetricDetail('steps',
                  data: MetricData(
                    daysAvailable: 400,
                    series: [
                      for (var i = 60; i >= 0; i--) (t: _noon(i), v: 8000.0),
                    ],
                  )))));
      await t.pumpAndSettle();
    }

    testWidgets('it is there on today, and it is called Breakdown', (t) async {
      await pump(t);
      expect(find.text('Breakdown'), findsOneWidget);
      // The old name said "today's" while sitting under a month of days.
      expect(find.textContaining("Where today's came from"), findsNothing);
    });

    testWidgets('it is gone on a wider range', (t) async {
      await pump(t);
      await t.tap(find.text('30 days'));
      await t.pumpAndSettle();
      expect(find.text('Breakdown'), findsNothing);
    });
  });

  // ── the screen is called "Nerd stats" everywhere the user can read it ──
  //
  // The file, the class and the gallery keys still say `investigate`; that is
  // deliberate and invisible. What must never come back is the old word on
  // screen, in either of the two places it appeared: the scaffold's overline
  // and the link row every detail screen ends with.
  group('Nerd stats naming', () {
    testWidgets('the screen and its door both say Nerd stats', (t) async {
      t.view.physicalSize = const Size(390 * 3, 3000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Investigate('hrv', data: InvestigateData(day: _day(0))),
      ));
      await t.pumpAndSettle();
      expect(find.text('NERD STATS'), findsOneWidget);
      expect(find.textContaining('INVESTIGATE'), findsNothing);

      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: Builder(builder: (c) => investigateRow(c, () {})),
        ),
      ));
      await t.pumpAndSettle();
      expect(find.text('Nerd stats'), findsOneWidget);
      expect(find.text('Investigate'), findsNothing);
    });
  });

  // ── the whole-night RMSSD row never borrows the nightly headline ──
  //
  // The "Time domain" table is the whole-night `hrv_time` envelope. When that
  // RMSSD was refused, the row used to fall back to `d.hrv['rmssd']`, the
  // sleep-session mean of 5-min windows: a different statistic under the
  // whole-night label. The headline now has its own, labelled row.
  group('Time-domain RMSSD rows', () {
    testWidgets('a refused whole-night RMSSD drops its row; nightly has its own',
        (t) async {
      t.view.physicalSize = const Size(390 * 3, 3000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Investigate('hrv',
            data: InvestigateData(day: _day(0), hrv: {
              'rmssd': 61.0,
              'rmssd_sleep_session': {'value': 61.0, 'confidence': 0.82},
              'hrv_time': {
                'value': {'sdnn_ms': 70.0, 'n_beats': 20000},
                'confidence': 0.3,
                'tier': 'HIGH',
              },
            })),
      ));
      await t.pumpAndSettle();
      expect(find.text('SDNN'), findsOneWidget, reason: 'the table rendered');
      expect(find.text('RMSSD, whole night (one pass)'), findsNothing,
          reason: 'whole-night RMSSD is absent, so its row is dropped');
      expect(find.text('RMSSD, nightly (mean of 5-min windows)'),
          findsOneWidget);
      expect(find.text('61.0 ms'), findsOneWidget);
    });

    testWidgets('a refused nightly leaves a whole-night row named as one',
        (t) async {
      // OS-DKD0PH, Dec 23: the session estimator refused the night, and the
      // only RMSSD left on the screen was the whole-night 229 ms. Under a bare
      // "RMSSD" it read as the nightly HRV, against a 125 ms baseline.
      t.view.physicalSize = const Size(390 * 3, 3000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Investigate('hrv',
            data: InvestigateData(day: _day(0), hrv: {
              'rmssd_sleep_session': {
                'value': '—',
                'confidence': 0,
                'note': 'rmssd_refused:acf1=-0.385',
              },
              'hrv_time': {
                'value': {
                  'rmssd_ms': 229.0,
                  'sdnn_ms': 201.1,
                  'n_beats': 22118,
                },
                'confidence': 0.3,
                'tier': 'HIGH',
              },
            })),
      ));
      await t.pumpAndSettle();
      expect(find.text('RMSSD, whole night (one pass)'),
          findsOneWidget);
      expect(find.text('229.0 ms'), findsOneWidget);
      expect(find.text('RMSSD'), findsNothing,
          reason: 'no bare RMSSD label to mistake for the nightly figure');
      expect(find.text('RMSSD, nightly (mean of 5-min windows)'), findsNothing);
    });

    testWidgets('a legacy fallback RMSSD is not labelled the 5-min-window mean',
        (t) async {
      // A bundle derived before `rmssd` became one estimator: the stored value
      // is the NREM median, beside an absent session envelope.
      t.view.physicalSize = const Size(390 * 3, 3000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Investigate('hrv',
            data: InvestigateData(day: _day(0), hrv: {
              'rmssd': 48.3,
              'rmssd_sleep_session': {
                'value': '—',
                'confidence': 0,
                'note': 'no valid 5-min windows for sleep-session RMSSD',
              },
              'hrv_time': {
                'value': {'sdnn_ms': 70.0, 'n_beats': 25000},
                'confidence': 0.62,
                'tier': 'HIGH',
              },
            })),
      ));
      await t.pumpAndSettle();
      expect(find.text('RMSSD, nightly (mean of 5-min windows)'), findsNothing);
      expect(find.text('RMSSD, nightly (earlier estimate)'), findsOneWidget);
      expect(find.text('48.3 ms'), findsOneWidget);
    });
  });

  // ── CV-10: three states, and "not screened" is not "clear" ──
  group('irregular-rhythm strip', () {
    testWidgets('counts the days it ran and refuses to reassure', (t) async {
      t.view.physicalSize = const Size(390 * 3, 3000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Investigate('hrv',
            data: InvestigateData(day: _day(0), rhythmPoints: [
              for (var i = 9; i >= 0; i--) (t: _noon(i), v: i == 3 ? 1.0 : 0.0),
            ])),
      ));
      await t.pumpAndSettle();
      expect(find.text('Irregular-rhythm screen'), findsOneWidget);
      expect(find.textContaining('Ran on 10 days, raised its flag on 1'),
          findsOneWidget);
      // The permanent line. Not a tooltip, and not optional.
      expect(find.textContaining('A clear strip is not a negative result'),
          findsOneWidget);
    });
  });

  // ── CV-09: daytime HRV by hour, weekly median, today excluded ──
  //
  // The gate is the feature (an ungated bin of walking enters as low HRV), so
  // the aggregation on top of it must not undo the honesty: never today alone,
  // never a mean an outlier can drag, and an hour with too few quiet stretches
  // behind it is ABSENT rather than drawn.
  group('daytime HRV by hour', () {
    /// One `daytime_hrv` block: bins at [hour] on the day [back] days ago.
    Map<String, dynamic> block(int back, int hour, List<double> vs) {
      final n = DateTime.now();
      final base = DateTime(n.year, n.month, n.day - back, hour)
              .millisecondsSinceEpoch ~/
          1000;
      return {
        'timeline': [
          for (var i = 0; i < vs.length; i++)
            {'t': base + i * 300, 'rmssd': vs[i], 'n': 9},
        ],
      };
    }

    test('an hour needs three stretches, and takes their middle value',
        () async {
      final d = await CircadianData.load(_FakeRepo(
        days: [for (var i = 1; i <= 3; i++) _day(i)],
        daytimeHrv: {
          // 09:00 gets three bins across three days -> drawn, median 40.
          _day(1): block(1, 9, [10, 40]),
          _day(2): block(2, 9, [90]),
          // 14:00 gets two -> not enough, absent.
          _day(3): block(3, 14, [50, 55]),
        },
      ));
      expect(d.hourly[9], 40, reason: 'the middle of 10, 40, 90 — not the mean');
      expect(d.hourly[14], isNull, reason: 'two stretches is not an hour');
      expect(d.hourlyN[9], 3);
      expect(d.hourlyDays, 3);
    });

    test('the default view reads no per-day bundle', () async {
      final repo = _FakeRepo(days: [_day(1), _day(2)]);
      await CircadianData.load(repo, nights: false);
      expect(repo.dayReads, 0);
    });

    test('what changed reads each history once', () async {
      final repo = _FakeRepo(days: [_day(1)]);
      await WhatChangedData.load(repo);
      expect(repo.chartReads.toSet().length, repo.chartReads.length);
    });

    test('today is never in it', () async {
      final d = await CircadianData.load(_FakeRepo(
        days: [_day(0), _day(1)],
        daytimeHrv: {
          _day(0): block(0, 9, [10, 10, 10, 10]),
          _day(1): block(1, 20, [30, 30, 30]),
        },
      ));
      expect(d.hourly[9], isNull,
          reason: "today's own bins are a handful of windows, not a median");
      expect(d.hourly[20], 30);
      expect(d.hourlyDays, 1);
    });

    testWidgets('the card refuses to read as a stress meter', (t) async {
      t.view.physicalSize = const Size(390 * 3, 2600 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final data = CircadianData(
        hourly: [for (var h = 0; h < 24; h++) h.isEven ? 40.0 + h : null],
        hourlyN: List<int>.filled(24, 5),
        hourlyDays: 7,
        jetlag: const Metric(value: 1.5, confidence: .6, tier: MetricTier.estimate),
        midFreeH: 4.5,
        midWorkH: 3.0,
        nFree: 3,
        nWork: 9,
      );
      // The hourly chart is a research view now, behind Advanced.
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: CircadianDetail(data: data),
      ));
      await t.pumpAndSettle();
      expect(find.textContaining('still five-minute stretches'), findsNothing);
      expect(find.text('1h 30m later'), findsOneWidget);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: CircadianDetail(data: data, advanced: true),
      ));
      await t.pumpAndSettle();
      expect(find.textContaining('not stress'), findsOneWidget);
      // How deep each drawn hour is, not just a grand total.
      expect(find.textContaining('middle of 5–5 still five-minute stretches'),
          findsOneWidget);
      expect(find.textContaining('12 of 24 hours'), findsOneWidget);
      // The InsightCard this section was paid for with is gone, and its one
      // extra fact — the DIRECTION, which is the sign of free minus work — is
      // on the row it belongs to.
      expect(find.textContaining('free-day clock runs'), findsNothing);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: CircadianDetail(data: data),
      ));
      await t.pumpAndSettle();
      expect(find.text('1h 30m later'), findsOneWidget);
      expect(find.text('3 / 9'), findsOneWidget);
    });
  });

  // ── MIND-11: a shape and a window, and an abstention that must stay ────────
  //
  // The item's own note is that the abstention is what gets quietly removed
  // later if it is not pinned first. So it is pinned first.
  group('alertness forecast', () {
    Future<CircadianData> loadWithNight(int back) {
      final d = DateTime.parse(_day(back));
      final wake = DateTime(d.year, d.month, d.day, 7);
      return CircadianData.load(_FakeRepo(days: [_day(back)], nights: {
        _day(back): {
          'onset_ts': wake.millisecondsSinceEpoch ~/ 1000 - 7 * 3600,
          'wake_ts': wake.millisecondsSinceEpoch ~/ 1000,
          'duration_min': 420,
        },
      }));
    }

    test('last night drives the forecast', () async {
      expect((await loadWithNight(0)).alertness.value, isNotNull);
    });

    test('a weeks-old night is not last night, so no forecast', () async {
      expect((await loadWithNight(9)).alertness.value, isNull);
    });

    Future<void> pumpC(WidgetTester t, CircadianData d,
        {double scale = 1, bool advanced = true}) async {
      t.view.physicalSize = Size(390 * 3, 4000 * 3 * scale);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          // The forecast is a research view, behind Advanced.
          home: CircadianDetail(data: d, advanced: advanced),
        ),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('no judged night, no forecast — and no explanation either',
        (t) async {
      await pumpC(t, const CircadianData());
      // Not an empty card, not a placeholder, not "we need more data". The
      // section is absent, because a model prediction nobody asked for is not
      // owed an apology.
      expect(find.text('Today, predicted'), findsNothing);
      expect(find.textContaining('flattest stretch'), findsNothing);
    });

    testWidgets('a shape, a named window, and the refusal on the card',
        (t) async {
      await pumpC(
        t,
        CircadianData(
          alertness: ana.alertnessForecast(
            wakeLocalHour: 7.0,
            sleepDurationHours: 7.5,
            circadianAcrophaseHours: 16.0,
          ),
        ),
      );
      expect(find.text('Today, predicted'), findsOneWidget);
      expect(find.textContaining('flattest stretch lands in'), findsOneWidget);
      // The unit slot says there is no scale; no second line about it.
      expect(find.textContaining('No scale'), findsNothing);
      // The safety refusal is COPY, on the card, in both directions.
      expect(find.textContaining('not a fitness-to-drive check'), findsOneWidget);
      expect(find.textContaining('does not say you are impaired'),
          findsOneWidget);
      expect(find.textContaining('A prediction, not a reading'), findsOneWidget);
    });

    testWidgets('the axis ends where the curve does', (t) async {
      ClockFormatController.seed(ClockFormat.h24);
      addTearDown(ClockFormatController.debugReset);
      await pumpC(
        t,
        CircadianData(
          alertness: ana.alertnessForecast(
              wakeLocalHour: 7.0, sleepDurationHours: 8.0),
        ),
      );
      for (final s in ['07:00', '15:00', '23:00']) {
        expect(find.text(s), findsOneWidget, reason: s);
      }
    });

    testWidgets('the weekend shift goes the short way round midnight',
        (t) async {
      await pumpC(
        t,
        const CircadianData(
          jetlag:
              Metric(value: 2.5, confidence: .6, tier: MetricTier.estimate),
          midFreeH: 2.0,
          midWorkH: 23.5,
        ),
        advanced: false,
      );
      expect(find.text('2h 30m later'), findsOneWidget);
    });

    testWidgets('the card survives 3.1x text', (t) async {
      // Any RenderFlex overflow anywhere in the pumped page fails this.
      await pumpC(
        t,
        CircadianData(
          alertness: ana.alertnessForecast(
              wakeLocalHour: 7.0, sleepDurationHours: 7.5),
        ),
        scale: 3.1,
      );
      expect(find.textContaining('flattest stretch lands in'), findsOneWidget);
    });

    testWidgets('the jargon battery is behind a tap, not on the screen',
        (t) async {
      await pumpC(
          t,
          const CircadianData(
              rhythmV: {'IS': .62, 'IV': .81, 'RA': .74},
              cosinorV: {'acrophase_hours': 15.2}),
          advanced: false);
      expect(find.text('Day-to-day stability'), findsNothing);
      await t.tap(find.text('Show'));
      await t.pumpAndSettle();
      expect(find.text('Day-to-day stability'), findsOneWidget);
    });
  });

  // ── RESP-01: across nights, never on one, and it may not reassure ─────────
  group('the across-nights breathing screen', () {
    /// [n] nights all at [rate], newest first, with the last [recent] raised.
    List<ana.CvhrNight> nights(int n,
        {double rate = 2.0, int recent = 0, double recentRate = 40.0}) => [
          for (var i = 0; i < n; i++)
            ana.CvhrNight(
              dayKey: _day(i),
              cvhrPerHour: i < recent ? recentRate : rate,
              analyzedHours: 6,
            ),
        ];

    Future<void> pumpI(WidgetTester t, ana.Metric<ana.CvhrDistribution> m,
        {double scale = 1}) async {
      t.view.physicalSize = Size(390 * 3, 4000 * 3 * scale);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Investigate('resp_rate',
              data: InvestigateData(day: _day(0), cvhrDist: m)),
        ),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('it names no condition, no number and no severity', (t) async {
      await pumpI(t, ana.cvhrPersonalDistribution(nights(20, recent: 3)));
      expect(find.textContaining('ACROSS 20 OF YOUR OWN NIGHTS'), findsOneWidget);
      expect(find.textContaining('running higher'), findsOneWidget);
      // The vocabulary that turns a screen into a diagnosis, in any casing.
      final page = t
          .widgetList<Text>(find.byType(Text))
          .map((w) => (w.data ?? '').toLowerCase())
          .join(' ');
      for (final banned in const [
        'apnea',
        'apnoea',
        'hypopnea',
        'ahi',
        'mild',
        'moderate',
        'severe',
        'you have',
        'disorder',
      ]) {
        expect(page.contains(banned), isFalse, reason: 'said "$banned"');
      }
    });

    testWidgets('a quiet screen refuses to clear anything', (t) async {
      await pumpI(t, ana.cvhrPersonalDistribution(nights(20)));
      // The same-card refusal, in the state where a user most wants it to be
      // reassurance. Not a footnote, not a tooltip, not conditional.
      expect(find.textContaining('nothing here is a negative result'),
          findsOneWidget);
      expect(find.textContaining('a clinician can test that properly'),
          findsOneWidget);
      // And it never generalises from the aggregate to a night.
      expect(find.textContaining('says anything about any one night'),
          findsOneWidget);
    });

    testWidgets('too few nights says so instead of showing a partial one',
        (t) async {
      await pumpI(t, ana.cvhrPersonalDistribution(nights(3)));
      expect(find.text('Not enough nights for the across-nights view'),
          findsOneWidget);
      expect(find.textContaining('running higher'), findsNothing);
      // The pipeline's own reason, VERBATIM. This is Nerd stats — the raw
      // diagnostic is what the surface is FOR, and the prettifier that used to
      // rewrite `need_baseline:nights=3/5` into English threw away the one
      // detail someone opening this screen came for.
      expect(find.textContaining('need_baseline:nights=3/5'), findsOneWidget);
    });

    testWidgets('the card survives 3.1x text', (t) async {
      await pumpI(t, ana.cvhrPersonalDistribution(nights(20)), scale: 3.1);
      expect(find.textContaining('nothing here is a negative result'),
          findsOneWidget);
    });
  });

  // ── SLP-08: which two nights, and only over pairs the mask accepted ────────
  group('the pair that broke your regularity', () {
    /// The `regularity` envelope as `crossday_pipeline` emits it, with the two
    /// dates it resolves each pair's day index into.
    Map<String, dynamic> reg(List<(String, String, double)> pairs) => {
          'value': {
            'sri': 62.0,
            'days': pairs.length + 1,
            'cases': 1440 * pairs.length,
            'pairs': [
              for (final (a, b, s) in pairs)
                {'prev_date': a, 'date': b, 'sri': s, 'cases': 1440},
            ],
          },
          'tier': 'high',
          'confidence': .8,
        };

    Future<void> pumpR(WidgetTester t, CircadianData d,
        {double scale = 1}) async {
      t.view.physicalSize = Size(390 * 3, 4000 * 3 * scale);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: CircadianDetail(data: d),
        ),
      ));
      await t.pumpAndSettle();
    }

    test('the worst accepted pair leads, and a thin pair never gets here',
        () async {
      // The 12→13 pair is the worst of the three the analytics EMITTED. A pair
      // the validity mask left too thin is dropped upstream (phillipsSri's
      // `minPairCases`), so a half-unobserved weekend cannot top this list for
      // having no data — the fixture models that by simply not carrying it.
      final d = await CircadianData.load(_FakeRepo(insights: {
        'regularity': reg(const [
          ('2026-08-10', '2026-08-11', 71.0),
          ('2026-08-12', '2026-08-13', 18.0),
          ('2026-08-14', '2026-08-15', 55.0),
        ]),
      }));
      expect(d.sriPairs.length, 3);
      expect(d.sriPairs.first['date'], '2026-08-13');
      expect(d.sriPairs.first['sri'], 18.0);
    });

    testWidgets('two rows, behind a tap, and never a verdict', (t) async {
      final d = CircadianData(
        regularity: const Metric(
            value: 62, confidence: .8, tier: MetricTier.high),
        sriPairs: const [
          {'prev_date': '2026-08-12', 'date': '2026-08-13', 'sri': 18.0},
          {'prev_date': '2026-08-14', 'date': '2026-08-15', 'sri': 55.0},
        ],
      );
      await pumpR(t, d);
      // Density 2 is unchanged until it is asked for.
      expect(find.text('Schedule consistency'), findsOneWidget);
      expect(find.text('Nights least alike'), findsNothing);

      await t.tap(find.text('Which nights'));
      await t.pumpAndSettle();
      expect(find.text('12 Aug → 13 Aug'), findsOneWidget);
      expect(find.text('18 / 100'), findsOneWidget);
      // The pair that agreed MOST is not on screen — one row's worth of fact,
      // not a ranking of the user's weeks.
      expect(find.textContaining('14 Aug'), findsNothing);
      // The guard the item is mostly made of.
      expect(find.textContaining('The least alike pair'), findsOneWidget);
      expect(find.textContaining('not a worse night'), findsOneWidget);
    });

    testWidgets('no pairs, no tap', (t) async {
      await pumpR(
        t,
        const CircadianData(
            regularity:
                Metric(value: 62, confidence: .8, tier: MetricTier.high)),
      );
      expect(find.text('Schedule consistency'), findsOneWidget);
      expect(find.text('Which nights'), findsNothing);
    });

    testWidgets('the rows survive 3.1x text', (t) async {
      await pumpR(
        t,
        const CircadianData(
          regularity:
              Metric(value: 62, confidence: .8, tier: MetricTier.high),
          sriPairs: [
            {'prev_date': '2026-08-12', 'date': '2026-08-13', 'sri': 18.0},
          ],
        ),
        scale: 3.1,
      );
      await t.tap(find.text('Which nights'));
      await t.pumpAndSettle();
      expect(find.text('12 Aug → 13 Aug'), findsOneWidget);
    });
  });

  // ── CV-06: a band, holes that stay holes, and no cause anywhere ───────────
  group('the shape of the night', () {
    /// `hrv_night_shape` as the pipeline emits it: [n] bins [width] apart, with
    /// the bins named in [gaps] under the beat floor and therefore null.
    Map<String, dynamic> shape(
            {int n = 9, int width = 1800, Set<int> gaps = const {}}) =>
        {
          'value': {
            'bins': [
              for (var i = 0; i < n; i++)
                {
                  't': i * width,
                  'n_beats': gaps.contains(i) ? 40 : 900,
                  'rmssd_ms': gaps.contains(i) ? null : 30.0 + i * 3,
                  'lo_ms': gaps.contains(i) ? null : 26.0 + i * 3,
                  'hi_ms': gaps.contains(i) ? null : 34.0 + i * 3,
                },
            ],
            'first_third_ms': 33.0,
            'last_third_ms': 51.0,
            'last_over_first': 1.545454,
          },
          'tier': 'high',
          'confidence': .7,
          'origin_ms': DateTime(2026, 8, 15, 23, 30).millisecondsSinceEpoch,
        };

    Future<void> pumpH(WidgetTester t, Map<String, dynamic> hrv,
        {double scale = 1}) async {
      t.view.physicalSize = Size(390 * 3, 6000 * 3 * scale);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Investigate('hrv',
              data: InvestigateData(day: _day(0), hrv: hrv)),
        ),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('the night shape is numbers here; the chart is on Beats',
        (t) async {
      await pumpH(t, {'night_shape': shape()});
      // The chart of the bins lives behind Advanced, on Beats, so it is drawn
      // once in the app. Nerd stats keeps the table.
      expect(find.text('Shape of the night'), findsNothing);
      expect(
          t
              .widgetList<CustomPaint>(find.byType(CustomPaint))
              .map((w) => w.painter)
              .whereType<LineChart>()
              .where((l) => l.axis != null),
          isEmpty);
      // The ratio is a ratio. No adjective, no direction, no colour.
      expect(find.text('1.55'), findsOneWidget);
      expect(find.text('9 of 9'), findsOneWidget);
      // The cut the item made on purpose: "time to the first bin within 10% of
      // the night's max" is not computed and must never be added — it jumps by
      // hours between adjacent nights on identical physiology.
      expect(find.textContaining('first bin'), findsNothing);
    });

    testWidgets('a bin under the beat floor is not counted as read', (t) async {
      await pumpH(t, {'night_shape': shape(gaps: {3, 4})});
      expect(find.text('7 of 9'), findsOneWidget);
    });

    testWidgets('an abstaining night quotes the estimator, not a guess',
        (t) async {
      await pumpH(t, {
        'night_shape': {
          'value': '—',
          'tier': 'high',
          'note': 'night spans 1.2 h — under three 30-min bins there is no '
              'shape to describe',
        }
      });
      expect(find.text('No shape for this night'), findsOneWidget);
      expect(find.textContaining('under three 30-min bins'), findsOneWidget);
      expect(find.text('Shape of the night'), findsNothing);
    });

    testWidgets('a bundle without the key says nothing at all', (t) async {
      await pumpH(t, const {});
      expect(find.text('No shape for this night'), findsNothing);
      expect(find.text('Shape of the night'), findsNothing);
    });

    testWidgets('the panel survives 3.1x text', (t) async {
      await pumpH(t, {'night_shape': shape()}, scale: 3.1);
      expect(find.text('9 of 9'), findsOneWidget);
    });
  });

  // ── RESP-05: a floor, outside sleep, and usually nothing at all ───────────
  group('resting breathing rate while awake', () {
    /// A `resp_day` line: [vs] as {t, v} at five-minute spacing from [from].
    List<Map<String, num>> line(int from, List<double> vs) => [
          for (var i = 0; i < vs.length; i++)
            {'t': from + i * 300, 'v': vs[i]},
        ];

    Future<void> pumpB(WidgetTester t, InvestigateData d,
        {double scale = 1}) async {
      t.view.physicalSize = Size(390 * 3, 5000 * 3 * scale);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Investigate('resp_rate', data: d),
        ),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('the night is not the day — sleep windows are excluded',
        (t) async {
      const night = 1000000, morning = 1030000;
      await pumpB(
        t,
        InvestigateData(
          day: _day(0),
          windowStart: night,
          windowEnd: night + 25000,
          // Four windows inside the sleep window at a low nocturnal rate, three
          // outside it. Only the outside three may be read, so the "lowest" is
          // 14.1 and never the 11.0 the user was asleep for.
          timeline: {
            'resp': [
              ...line(night + 600, const [11.0, 11.4, 11.2, 12.0]),
              ...line(morning, const [15.2, 14.1, 16.8]),
            ],
          },
        ),
      );
      expect(find.text('3'), findsOneWidget);
      expect(find.text('14.1 br/min'), findsOneWidget);
      expect(find.text('16.8 br/min'), findsOneWidget);
      expect(find.textContaining('11.0'), findsNothing);
      // It is a floor and it says so, in both directions.
      expect(find.textContaining('A floor, not a rate for the day'),
          findsOneWidget);
      expect(find.textContaining('breathing while you move cannot be '
          'recovered'), findsOneWidget);
    });

    testWidgets('the common case is nothing, and it is written as such',
        (t) async {
      const night = 1000000;
      await pumpB(
        t,
        InvestigateData(
          day: _day(0),
          windowStart: night,
          windowEnd: night + 25000,
          timeline: {
            'resp': [...line(night + 600, const [11.0, 11.4, 11.2])],
          },
        ),
      );
      expect(find.text('No resting breathing rate away from sleep'),
          findsOneWidget);
      expect(find.textContaining('a day you were moving, not a day anything '
          'went wrong'), findsOneWidget);
      expect(find.text('Lowest'), findsNothing);
    });

    testWidgets("tonight's sleep and a nap are not awake either", (t) async {
      const night = 1000000, nap = 1040000, tonight = 1070000;
      await pumpB(
        t,
        InvestigateData(
          day: _day(0),
          windowStart: night,
          windowEnd: night + 25000,
          timeline: {
            'resp': [
              ...line(nap + 300, const [12.0, 12.2, 12.4]),
              ...line(tonight, const [11.0, 11.4, 11.2]),
            ],
            'naps': const [
              {'start': nap, 'end': nap + 5400},
            ],
            'tonight_onset_ts': tonight,
          },
        ),
      );
      expect(find.text('No resting breathing rate away from sleep'),
          findsOneWidget);
      expect(find.text('Lowest'), findsNothing);
    });

    testWidgets('no sleep window means it abstains rather than counts the night',
        (t) async {
      await pumpB(
        t,
        InvestigateData(
          day: _day(0),
          timeline: {'resp': line(1030000, const [15.2, 14.1, 16.8, 15.9])},
        ),
      );
      // Four windows, and still nothing: with no window there is nothing to
      // subtract, and the stillest stretches of an unsegmented day are exactly
      // the ones that were sleep.
      expect(find.text('No resting breathing rate away from sleep'),
          findsOneWidget);
      expect(find.text('Lowest'), findsNothing);
    });

    testWidgets('the panel survives 3.1x text', (t) async {
      const night = 1000000;
      await pumpB(
        t,
        InvestigateData(
          day: _day(0),
          windowStart: night,
          windowEnd: night + 25000,
          timeline: {'resp': line(1030000, const [15.2, 14.1, 16.8])},
        ),
        scale: 3.1,
      );
      expect(find.text('Breathing at rest, awake'.toUpperCase()),
          findsOneWidget);
    });
  });

  // A band that folds REM into light serves rem_min as null: its light/deep
  // counts still show, with no REM row.
  group('stage minutes, as counted', () {
    testWidgets('a night with no REM figure keeps light and deep', (t) async {
      t.view.physicalSize = const Size(390 * 3, 3000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Investigate('sleep',
            data: InvestigateData(day: _day(0), night: const {
              'light_min': 301,
              'deep_min': 83,
              'rem_min': null,
              'awake_min': 20,
              'duration_min': 384,
            })),
      ));
      await t.pumpAndSettle();
      expect(find.textContaining('301 min · shown as'), findsOneWidget);
      expect(find.textContaining('83 min · shown as'), findsOneWidget);
      expect(find.text('REM'), findsNothing);
    });
  });
}
