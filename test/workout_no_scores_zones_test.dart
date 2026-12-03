// Vitals only on Activity › For you: the Training load card (fitness, fatigue,
// form, heart points) is a score, so it gives way to a card of the same shape
// built from minutes in each heart-rate zone. One stacked bar a day, and the
// week's split under it. Off, the Training load card is back and the zone
// week is never read.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/locale_controller.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/scrub_surface_laws.dart';

/// Today has 10/20/30/4/1 (65 min); each day further back has 10 fewer
/// zone-1 minutes. Three days ago has no zone block.
const _gapBack = 3, _scrubbedBack = 5;

List<int> _zonesFor(int back) => [10 + 10 * (6 - back) - 60, 20, 30, 4, 1]
    .map((v) => v < 0 ? 0 : v)
    .toList();

class _Repo extends LocalRepository {
  _Repo(
      {this.empty = false,
      this.configured = true,
      this.failDays = false,
      this.failBack});
  final bool empty;
  // Only this many days back throws; the other six read as usual.
  final int? failBack;
  // Every day read throws (a locked database), not a day without minutes.
  final bool failDays;
  // What zonesConfigured() answers: true, false (no age, no measured max)
  // or null (the boundaries could not be read).
  final bool? configured;
  final asked = <String>[];

  @override
  Future<Map<String, dynamic>> getProfile() async => {};

  @override
  Future<Map<String, dynamic>> getInsights() async => {
        'load': {
          'value': {'ctl': 34.0, 'atl': 40.0}
        }
      };

  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from,
          int? to,
          Set<String> signals = const {},
          Set<String> extra = const {}}) async =>
      {'points': const []};

  @override
  Future<bool?> zonesConfigured() async => configured;

  @override
  Future<List<int>?> getDayZoneMinutes(String date) async {
    asked.add(date);
    if (failDays) throw const FormatException('database is locked');
    if (empty) return null;
    final n = DateTime.now();
    for (var back = 0; back < 7; back++) {
      if (date == dayLabelOf(DateTime(n.year, n.month, n.day - back))) {
        if (back == failBack) {
          throw const FormatException('database is locked');
        }
        return back == _gapBack ? null : _zonesFor(back);
      }
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>> getWorkouts({String range = 'month'}) async =>
      {'workouts': const []};

  @override
  Future<Map<String, dynamic>> getRecords() async => {};
}

Future<_Repo> _pump(WidgetTester t,
    {double scale = 1,
    bool empty = false,
    bool? configured = true,
    bool failDays = false,
    int? failBack,
    bool seek = true}) async {
  phone(t, 390, 700);
  final app = AppState.forTesting();
  addTearDown(app.dispose);
  final repo =
      _Repo(
          empty: empty,
          configured: configured,
          failDays: failDays,
          failBack: failBack);
  app.repo = repo;
  await t.pumpWidget(scaledApp(
      scale,
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: app),
          ChangeNotifierProvider<LocaleController>.value(
              value: LocaleController.seed(null)),
        ],
        child: const Scaffold(body: WorkoutScreen()),
      )));
  await t.pumpAndSettle();
  if (seek) await _scrollTo(t, 'Time in zones');
  return repo;
}

Future<void> _scrollTo(WidgetTester t, String text) async {
  for (var i = 0; i < 20 && find.text(text).evaluate().isEmpty; i++) {
    await t.drag(find.byType(Scrollable).first, const Offset(0, -300));
    await t.pumpAndSettle();
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  group('Vitals only on', () {
    setUp(() => VitalsOnlyMode.instance.set(true));
    tearDown(() => VitalsOnlyMode.instance.set(false));

    testWidgets('zone card in place of Training load, no fitness/fatigue/form',
        (t) async {
      final repo = await _pump(t);
      expect(find.text('Time in zones'), findsOneWidget);
      expect(find.text('Zone minutes by day'), findsWidgets);
      expect(find.byType(ZoneRows), findsOneWidget);
      expect(
          find.byWidgetPredicate((w) =>
              w is CustomPaint && w.painter is ZoneStackBars),
          findsOneWidget);
      for (final gone in ['Training load', 'fitness', 'Fatigue', 'Form',
          'Heart effort by day', "Today's strain"]) {
        expect(find.text(gone), findsNothing, reason: gone);
      }
      // Seven days, each read for itself.
      expect(repo.asked.toSet(), hasLength(7));
    });

    testWidgets('headline is the week total, skipping the gap day', (t) async {
      await _pump(t);
      final total = [
        for (var back = 0; back < 7; back++)
          if (back != _gapBack) ..._zonesFor(back),
      ].reduce((a, b) => a + b);
      expect(find.text('$total min'), findsOneWidget);
      expect(find.text('in zones, last 7 days'), findsOneWidget);
      expect(find.textContaining('6 of the last seven days'), findsOneWidget);
    });

    testWidgets('breakdown is the selected day: today at rest, then the tap',
        (t) async {
      await _pump(t);
      List<double> shown() =>
          t.widget<ZoneRows>(find.byType(ZoneRows).first).minutes;
      List<double> day(int back) =>
          [for (final v in _zonesFor(back)) v.toDouble()];
      expect(shown(), day(0));

      final scrubber = find.descendant(
          of: find.byType(ChartFrame), matching: find.byType(Scrubber));
      await t.ensureVisible(scrubber);
      await t.pumpAndSettle();
      final plot = t.getRect(scrubber);
      Future<void> tapSlot(int slot) async {
        await t.tapAt(Offset(
            plot.left + plot.width * (slot + .5) / 7, plot.center.dy));
        await t.pumpAndSettle();
      }

      await tapSlot(6 - _scrubbedBack);
      expect(shown(), day(_scrubbedBack));

      final before = t.getSize(find.byType(Surface).last);
      await tapSlot(6 - _gapBack);
      expect(find.text('No zone minutes for this day'), findsOneWidget);
      expect(t.getSize(find.byType(Surface).last), before,
          reason: 'a gap day must not resize the card');
    });

    testWidgets('no zone data reads as an empty state, not zero bars',
        (t) async {
      await _pump(t, empty: true, seek: false);
      await _scrollTo(t, 'No zone minutes yet');
      expect(find.text('No zone minutes yet'), findsOneWidget);
      expect(find.byType(ZoneRows), findsNothing);
      expect(find.text('0 min'), findsNothing);
      expect(find.textContaining('Wear the band'), findsOneWidget);
    });

    testWidgets('no zone boundaries name the missing age, not the wear prompt',
        (t) async {
      await _pump(t, empty: true, configured: false, seek: false);
      await _scrollTo(t, 'No zone minutes yet');
      expect(find.textContaining('need your age'), findsOneWidget);
      expect(find.textContaining('Wear the band'), findsNothing);
    });

    testWidgets('an unreadable zone setting is a retry card, not a prompt',
        (t) async {
      await _pump(t, empty: true, configured: null, seek: false);
      await _scrollTo(t, 'Heart-rate zones could not be read');
      expect(find.text('Heart-rate zones could not be read'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.textContaining('Wear the band'), findsNothing);
      expect(find.textContaining('need your age'), findsNothing);
    });

    testWidgets('failed day reads are a retry card, not the wear prompt',
        (t) async {
      await _pump(t, failDays: true, seek: false);
      await _scrollTo(t, 'Heart-rate zones could not be read');
      expect(find.text('Heart-rate zones could not be read'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('No zone minutes yet'), findsNothing);
      expect(find.textContaining('Wear the band'), findsNothing);
    });

    testWidgets('one failed day keeps the chart and adds a retry notice',
        (t) async {
      final repo = await _pump(t, failBack: _scrubbedBack, seek: false);
      await _scrollTo(t, 'Some days could not be read');
      // The days that read still draw; the total leaves the failed day out
      // and says so, instead of passing it off as a day without minutes.
      expect(
          find.byWidgetPredicate((w) =>
              w is CustomPaint && w.painter is ZoneStackBars),
          findsOneWidget);
      final total = [
        for (var back = 0; back < 7; back++)
          if (back != _gapBack && back != _scrubbedBack) ..._zonesFor(back),
      ].reduce((a, b) => a + b);
      expect(find.text('$total min'), findsOneWidget);
      expect(find.text('Some days could not be read'), findsOneWidget);
      expect(find.textContaining('Zone data for 1 of the last seven days'),
          findsOneWidget);
      expect(find.text('Heart-rate zones could not be read'), findsNothing);
      // Try again reads the week again.
      final before = repo.asked.length;
      await t.ensureVisible(find.text('Try again'));
      await t.pumpAndSettle();
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(repo.asked.length, before + 7);
    });

    testWidgets('no zone boundaries also name zones you set yourself',
        (t) async {
      await _pump(t, empty: true, configured: false, seek: false);
      await _scrollTo(t, 'No zone minutes yet');
      expect(find.textContaining('set your own zones'), findsOneWidget);
    });
  });

  testWidgets('off: Training load as before, zone week never read, then live',
      (t) async {
    final repo = await _pump(t, seek: false);
    await _scrollTo(t, 'Training load');
    expect(find.text('Training load'), findsOneWidget);
    expect(find.text('Time in zones'), findsNothing);
    expect(repo.asked, isEmpty);

    VitalsOnlyMode.instance.set(true);
    addTearDown(() => VitalsOnlyMode.instance.set(false));
    await t.pumpAndSettle();
    expect(find.text('Training load'), findsNothing);
    expect(find.text('Time in zones'), findsOneWidget);
    expect(repo.asked.toSet(), hasLength(7));
  });

  group('scrub', () {
    setUp(() => VitalsOnlyMode.instance.set(true));
    tearDown(() => VitalsOnlyMode.instance.set(false));
    defineSurfaceLaws(SurfaceRig(
      name: 'workout zone minutes',
      mount: (t, scale) async {
        await _pump(t, scale: scale);
        expect(find.byType(ChartFrame), findsOneWidget);
      },
      plot: () => find.descendant(
          of: find.byType(ChartFrame), matching: find.byType(Scrubber)),
      slots: 7,
      bars: true,
      scrubbed: 6 - _scrubbedBack,
      gap: 6 - _gapBack,
      valueAt: (slot) =>
          '^${_zonesFor(6 - slot).reduce((a, b) => a + b)}min',
    ));
  });
}
