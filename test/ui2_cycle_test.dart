// Cycle on Home, in Health and on its own screen: what each day of a cycle
// shows, what an answer stores, and that nothing overflows.
//
// CYCLE_SHOTS=<dir> also writes the real screens there as PNGs.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' hide Metric;
import 'package:openstrap_edge/data/cycle_store.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/bundled_fonts.dart';

final _jan1 = cycleDayOf('2027-01-01');

/// Invented: periods every 26 to 31 days, five days each, the last from 2 Jan.
/// Days count from 1 Jan 2027 = 1, as [today] does.
CycleRecord _her(int today,
    {int? start,
    bool open = false,
    CycleMode mode = CycleMode.natural,
    bool tell = false}) {
  const starts = [-141, -112, -86, -55, -27, 2];
  const how = ['medium', 'heavy', 'medium', 'light', 'spotting'];
  int at(int d) => _jan1 + d - 1;
  final periods = [
    for (final s in starts) CyclePeriod(at(s), at(s + 4)),
    if (start != null) CyclePeriod(at(start), open ? null : at(start + 4)),
  ];
  if (open && start == null) {
    periods.last = CyclePeriod(periods.last.start, null);
  }
  return CycleRecord(
    CycleLog(
        periods: periods,
        mode: mode,
        tellFertile: tell,
        bleeding: {
          for (final p in periods)
            for (var i = 0; i < 5; i++)
              if (p.start + i < at(today)) p.start + i: how[i]
        }),
    symptoms: {
      for (final s in starts) ...{
        at(s): const ['cramps'],
        at(s + 1): const ['cramps', 'fatigue'],
      }
    },
  );
}

/// The same woman with nights behind her: a cool first half, a warmer second.
CycleRecord _nights(int today) {
  final log = _her(today).log;
  final temp = <int, double>{};
  for (var d = log.periods.first.start; d < _jan1 + today; d++) {
    final p = log.periods.lastWhere((p) => p.start <= d);
    final next = log.periods.where((q) => q.start > d).firstOrNull?.start ??
        p.start + 28;
    temp[d] = (next - d <= 13 ? 36.5 : 36.2) + .05 * math.sin(d * 2.3);
  }
  return CycleRecord(log, nights: {CycleSignal.celsius: temp});
}

class _Repo extends LocalRepository {
  _Repo(this.record);
  CycleRecord record;
  final saved = <CycleRecord>[];
  bool fails = false;
  Completer<CycleRecord>? held;

  @override
  Future<CycleRecord> getCycle() async =>
      fails ? throw StateError('closed') : await held?.future ?? record;
  @override
  Future<void> saveCycle(CycleRecord before, CycleRecord after) async =>
      saved.add(record = after);
  @override
  Future<List<String>> toggleCycleSymptom(String date, String symptom) async {
    final day = cycleDayOf(date), now = [...?record.symptoms[day]];
    now.contains(symptom) ? now.remove(symptom) : now.add(symptom);
    record = CycleRecord(record.log,
        symptoms: {...record.symptoms, day: now}, homeDoneOn: record.homeDoneOn);
    return now;
  }
}

final _shot = GlobalKey();

Widget _app(Widget screen,
    {Brightness b = Brightness.dark,
    double scale = 1,
    Locale? locale,
    LocalRepository? repo}) {
  final app = AppState.forTesting();
  if (repo != null) app.repo = repo;
  app.user = {'sex': 'f'};
  addTearDown(app.dispose);
  final theme = ThemeController.seed(AppThemeChoice.dark, Brightness.dark);
  addTearDown(theme.dispose);
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<ThemeController>.value(value: theme),
    ],
    child: RepaintBoundary(
      key: _shot,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(b),
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (c, child) => MediaQuery(
            data: MediaQuery.of(c)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!),
        home: screen,
      ),
    ),
  );
}

void _size(WidgetTester t, double w, double h) {
  t.view.physicalSize = Size(w * 2, h * 2);
  t.view.devicePixelRatio = 2;
  addTearDown(t.view.reset);
}

Future<void> _save(WidgetTester t, String name) async {
  final dir = Platform.environment['CYCLE_SHOTS'];
  if (dir == null) return;
  final box =
      _shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await t.runAsync(() async {
    final png = await (await box.toImage(pixelRatio: 2))
        .toByteData(format: ui.ImageByteFormat.png);
    File('$dir/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
  });
}

Widget _on(Widget row) =>
    Scaffold(body: ListView(padding: const EdgeInsets.all(16), children: [row]));

/// The record moved so that its [today] is the real one: Home and Health read
/// the clock themselves.
CycleRecord _now(CycleRecord r, int today) {
  final by = cycleDayOf(todayLabelForTest()) - (_jan1 + today - 1);
  return CycleRecord(
      r.log.copyWith(periods: [
        for (final p in r.log.periods)
          CyclePeriod(p.start + by, p.end == null ? null : p.end! + by)
      ], bleeding: {
        for (final e in r.log.bleeding.entries) e.key + by: e.value
      }),
      symptoms: r.symptoms);
}

String todayLabelForTest() {
  final n = DateTime.now();
  return '${n.year}-${'${n.month}'.padLeft(2, '0')}-${'${n.day}'.padLeft(2, '0')}';
}

void main() {
  setUpAll(loadFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<_Repo> home(WidgetTester t, CycleRecord r, int today,
      {double scale = 1, double w = 390}) async {
    _size(t, w, 844);
    final repo = _Repo(r);
    await t.pumpWidget(_app(_on(CycleHomeRow(key: UniqueKey(), today: _jan1 + today - 1)),
        repo: repo, scale: scale));
    await t.pumpAndSettle();
    return repo;
  }

  testWidgets('Home: nothing on a quiet day, paused, or with nothing logged',
      (t) async {
    await home(t, _her(22), 22);
    expect(find.byType(Surface), findsNothing);
    await home(
        t,
        CycleRecord(
            _her(50).log.withMode(CycleMode.none, _jan1 + 19)),
        50);
    expect(find.byType(Surface), findsNothing);
    await home(t, const CycleRecord(CycleLog()), 5);
    expect(find.byType(Surface), findsNothing);
  });

  testWidgets('Home: an answer is stored once, then Undo takes it back',
      (t) async {
    final repo = await home(t, _her(31), 31);
    expect(find.text('Period started?'), findsOneWidget);
    await t.tap(find.text('Yes'));
    await t.pump();
    expect(find.text('Period added'), findsOneWidget);
    expect(repo.record.log.periods.last.start, _jan1 + 30);
    expect(repo.record.homeDoneOn, _jan1 + 30);
    await t.tap(find.text('Undo'));
    await t.pumpAndSettle();
    expect(repo.record.log.periods.last.start, _jan1 + 1);
    expect(find.text('Period started?'), findsOneWidget);

    await t.tap(find.text('Not yet'));
    await t.pump();
    expect(find.text('We’ll ask tomorrow'), findsOneWidget);
    await t.pump(const Duration(seconds: 5));
    await t.pumpAndSettle();
    expect(find.byType(Surface), findsNothing);
  });

  testWidgets('Home: over, late, bleeding, and the fertile note once', (t) async {
    await home(t, _her(6, open: true), 6);
    expect(find.text('Period over?'), findsOneWidget);
    expect(find.text('Day 5'), findsOneWidget);
    await home(t, _her(38), 38);
    expect(find.text('Later than usual'), findsOneWidget);
    await home(t, _her(3, open: true), 3);
    expect(find.text('Day 2 of your period'), findsOneWidget);
    await home(t, _her(14), 14);
    expect(find.byType(Surface), findsNothing, reason: 'off until turned on');
    final repo = await home(t, _her(14, tell: true), 14);
    expect(find.textContaining('Not for contraception.'), findsOneWidget);
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    expect(find.byType(Surface), findsNothing);
    expect(repo.record.log.toldFertileIn, _jan1 + 1);
  });

  testWidgets('Health: days to go, never a late period', (t) async {
    Future<void> row(int today, CycleRecord r) async {
      await t.pumpWidget(_app(
          _on(CycleHealthRow(key: UniqueKey(), record: r, today: _jan1 + today - 1))));
      await t.pumpAndSettle();
    }

    await row(20, _her(20));
    expect(find.text('Next period'), findsOneWidget);
    await row(3, _her(3, open: true));
    expect(find.text('Day 2'), findsOneWidget);
    await row(38, _her(38));
    expect(find.text('Your month'), findsOneWidget);
    expect(find.textContaining('later'), findsNothing);
  });

  Future<_Repo> screen(WidgetTester t, CycleRecord r, int today,
      {int? sel,
      double w = 390,
      double h = 844,
      double scale = 1,
      Brightness b = Brightness.dark,
      Locale? locale}) async {
    _size(t, w, h);
    final repo = _Repo(r);
    await t.pumpWidget(_app(
        CycleScreen(
            key: UniqueKey(),
            today: _jan1 + today - 1,
            selected: sel == null ? null : _jan1 + sel - 1),
        repo: repo,
        b: b,
        scale: scale,
        locale: locale));
    await t.pumpAndSettle();
    return repo;
  }

  testWidgets('late: no fertile days, no symptoms, nothing about why',
      (t) async {
    await screen(t, _her(38), 38, sel: 37);
    expect(find.textContaining('later than'), findsOneWidget);
    expect(find.textContaining('ertile day'), findsOneWidget,
        reason: 'only the alert switch');
    expect(find.text('Symptoms'), findsNothing);
    expect(find.textContaining('regnan'), findsNothing);
  });

  testWidgets('nothing logged: asks for the last period and takes a day',
      (t) async {
    final repo = await screen(
        t, const CycleRecord(CycleLog(mode: CycleMode.unsaid)), 20);
    await t.tap(find.text('Pick a date'));
    await t.pumpAndSettle();
    await t.tap(find.bySemanticsLabel(RegExp('^Saturday, 9 January')));
    await t.pumpAndSettle();
    expect(repo.record.log.periods.single.start, _jan1 + 8);
    expect(find.text('Undo'), findsOneWidget);
  });

  testWidgets('paused: later days are closed, earlier ones read only, and '
      'her period coming back ends it', (t) async {
    final paused = CycleRecord(
        _her(20).log.withMode(CycleMode.none, _jan1 + 19),
        symptoms: _her(20).symptoms);
    final repo = await screen(t, paused, 27, sel: 3);
    expect(find.textContaining('No periods right'), findsWidgets);
    expect(find.text('Bleeding'), findsOneWidget);
    expect(find.text('Heavy'), findsOneWidget);
    expect(find.text('No period this day'), findsNothing);
    await t.tap(find.text('My period is back'));
    await t.pumpAndSettle();
    expect(repo.record.log.mode, CycleMode.natural);
    expect(repo.record.log.periods.last.start, _jan1 + 26);
    expect(repo.record.log.periods.last.afterGap, isTrue);
  });

  testWidgets('a read that fails offers a retry, not an empty cycle',
      (t) async {
    _size(t, 390, 844);
    final repo = _Repo(_her(20))..fails = true;
    await t.pumpWidget(_app(CycleScreen(today: _jan1 + 19), repo: repo));
    await t.pumpAndSettle();
    expect(find.text('Pick a date'), findsNothing);
    repo.fails = false;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(find.textContaining('Next period in'), findsOneWidget);
  });

  testWidgets('Undo on Home goes once something else changed her cycle',
      (t) async {
    final repo = await home(t, _her(31), 31);
    await t.tap(find.text('Not yet'));
    await t.pump();
    expect(find.text('Undo'), findsOneWidget);
    final r = repo.record;
    repo.record =
        r.withLog(r.log.start(_jan1 + 29, r.view(_jan1 + 30)));
    cycleChanged.value++;
    await t.pumpAndSettle();
    expect(find.text('Undo'), findsNothing);
    expect(repo.record.log.periods.last.start, _jan1 + 29);
  });

  testWidgets('Undo on Cycle keeps the symptoms of now', (t) async {
    final repo = await screen(t, _her(20), 20, sel: 3);
    await t.tap(find.text('Light'));
    await t.pumpAndSettle();
    await t.tap(find.text('Cramps, Fatigue'));
    await t.pumpAndSettle();
    await t.tap(find.text('Headache'));
    await t.pumpAndSettle();
    await t.tap(find.text('Undo'));
    await t.pumpAndSettle();
    expect(repo.record.log.bleeding[_jan1 + 2], 'heavy');
    expect(repo.record.symptoms[_jan1 + 2], contains('headache'));
  });

  testWidgets('a read from before a save never replaces it', (t) async {
    final repo = await home(t, _her(31), 31);
    final old = repo.record;
    final held = repo.held = Completer<CycleRecord>();
    cycleChanged.value++;
    await t.pump();
    repo.held = null;
    await t.tap(find.text('Yes'));
    await t.pump();
    held.complete(old);
    await t.pump(const Duration(seconds: 5));
    await t.pumpAndSettle();
    expect(find.text('Period started?'), findsNothing);
  });

  testWidgets('Home asks again on a new day: open past midnight, or resumed',
      (t) async {
    var day = _jan1 + 30;
    final was = cycleToday;
    cycleToday = () => day;
    addTearDown(() => cycleToday = was);
    _size(t, 390, 844);
    final r = _her(31);
    await t.pumpWidget(_app(_on(const CycleHomeRow()),
        repo: _Repo(r.withLog(r.log.notYet(day)))));
    await t.pumpAndSettle();
    expect(find.text('Period started?'), findsNothing);
    day++;
    await t.pump(const Duration(hours: 25));
    await t.pumpAndSettle();
    expect(find.text('Period started?'), findsOneWidget);
    await t.tap(find.text('Not yet'));
    await t.pump(const Duration(seconds: 5));
    await t.pumpAndSettle();
    expect(find.text('Period started?'), findsNothing);
    day++;
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(find.text('Period started?'), findsOneWidget);
  });

  testWidgets('Health: the Cycle row stays when the other readings fail',
      (t) async {
    _size(t, 390, 844);
    await t.pumpWidget(_app(
        const Scaffold(body: SafeArea(child: HealthScreen())),
        repo: _Repo(_her(20))));
    await t.pumpAndSettle();
    expect(find.text('Try again'), findsWidgets);
    expect(find.byType(CycleHealthRow), findsOneWidget);
  });

  test('switching tracking makes kept-alive screens read again', () async {
    final app = AppState.forTesting()..user = {'sex': 'f'};
    addTearDown(app.dispose);
    await Prefs.ensureLoaded();
    addTearDown(() => app.setCycleTrackingEnabled(true));
    final seen = app.insightsRevision.value;
    await app.setCycleTrackingEnabled(false);
    expect(app.cycleTrackingEnabled, isFalse);
    expect(app.insightsRevision.value, greaterThan(seen));
  });

  testWidgets('no usual length before she has ended a period', (t) async {
    await screen(
        t,
        CycleRecord(CycleLog(periods: [CyclePeriod(_jan1 + 1, null)])), 3);
    expect(find.text('Day 2 of your period'), findsWidgets);
    expect(find.textContaining('Usually'), findsNothing);
    await screen(t, _her(3, open: true), 3);
    expect(find.text('Usually 5 days'), findsOneWidget);
  });

  testWidgets('choosing what applies changes what is shown', (t) async {
    final repo = await screen(t, _her(20), 20);
    await t.ensureVisible(find.text('What applies to you'));
    await t.pumpAndSettle();
    await t.tap(find.text('What applies to you'));
    await t.pumpAndSettle();
    await t.tap(find.text('Hormonal contraception'));
    await t.pumpAndSettle();
    expect(repo.record.log.mode, CycleMode.hormonal);
    expect(
        t.getSemantics(find.bySemanticsLabel(RegExp('^Hormonal'))),
        isSemantics(isChecked: true, isInMutuallyExclusiveGroup: true));
  });

  final stages = <String, (CycleRecord, int, int?)>{
    'normal': (_her(20), 20, null),
    'confirmed': (_nights(22), 22, null),
    'late': (_her(38), 38, null),
    'due': (_her(31), 31, null),
    'over': (_her(6, open: true), 6, null),
    'day-card': (_her(20), 20, 3),
    'fertile': (_her(14), 14, null),
    'hormonal': (_her(20, mode: CycleMode.hormonal), 20, null),
    'paused': (
      CycleRecord(_her(20).log.withMode(CycleMode.none, _jan1 + 19)),
      27,
      null
    ),
    'lost': (_her(60), 60, null),
  };

  test('a seen rise narrows the next period', () {
    final t = _jan1 + 21;
    final plain = _her(22).view(t).next!, seen = _nights(22).view(t).next!;
    expect(seen.last - seen.first, lessThan(plain.last - plain.first));
  });

  for (final l in AppLocalizations.supportedLocales) {
    testWidgets('fits a small phone and large text in $l', (t) async {
      for (final MapEntry(key: name, value: (r, today, sel))
          in stages.entries) {
        for (final (w, h, s) in [(320.0, 568.0, 1.0), (320.0, 568.0, 3.1)]) {
          await screen(t, r, today, sel: sel, w: w, h: h, scale: s, locale: l);
          expect(t.takeException(), isNull, reason: '$name $l $s');
        }
        await t.pumpWidget(_app(
            CycleApplies(mode: () => CycleMode.none, onPick: (_) {}),
            scale: 3.1,
            locale: l));
        await t.pumpAndSettle();
        await t.pumpWidget(_app(
            _on(Column(children: [
              CycleHomeRow(key: UniqueKey(), record: r, today: _jan1 + today - 1),
              CycleHealthRow(key: UniqueKey(), record: r, today: _jan1 + today - 1),
            ])),
            scale: 3.1,
            locale: l));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull, reason: '$name rows $l');
      }
    });
  }

  for (final b in Brightness.values) {
    testWidgets('renders ${b.name}', (t) async {
      for (final MapEntry(key: name, value: (r, today, sel))
          in stages.entries) {
        await screen(t, r, today, sel: sel, b: b);
        await _save(t, 'cycle-$name-${b.name}');
      }
      await screen(t, _her(20), 20, sel: 3, h: 667, w: 375, b: b);
      expect(t.getTopLeft(find.text('Medium')).dy,
          greaterThan(t.getBottomLeft(find.text('Spotting')).dy),
          reason: 'two rows, so no word is broken');
      await _save(t, 'cycle-small-${b.name}');
      _size(t, 390, 844);
      await t.pumpWidget(_app(
          CycleApplies(mode: () => CycleMode.natural, onPick: (_) {}),
          b: b));
      await t.pumpAndSettle();
      await _save(t, 'applies-${b.name}');

      Metric m(num v) => Metric(value: v, confidence: .8);
      for (final (name, r, today) in [
        ('started', _her(31), 31),
        ('over', _her(6, open: true), 6),
        ('day2', _her(3, open: true), 3),
        ('fertile', _her(14, tell: true), 14),
        ('nothing', _her(22), 22),
      ]) {
        await t.pumpWidget(_app(
            Scaffold(
                body: SafeArea(
                    child: HomeScreen(
                        key: UniqueKey(),
                        data: HomeData(
                            readiness: m(72),
                            rhr: m(54),
                            sleepMin: m(447),
                            strain: m(8.4))))),
            repo: _Repo(_now(r, today)),
            b: b));
        await t.pump(const Duration(seconds: 1));
        await t.pump(const Duration(seconds: 1));
        t.takeException();
        await _save(t, 'home-$name-${b.name}');
      }
      await t.pumpWidget(_app(
          Scaffold(
              body: SafeArea(
                  child: HealthScreen(
                      key: UniqueKey(),
                      data: const HealthData(
                          daysWithData: 40,
                          today: {
                            'daily': {'resting_hr': 54},
                            'hrv': {'rmssd': 62, 'confidence': .8},
                            'sleep': {'duration_min': 447},
                          })))),
          repo: _Repo(_now(_her(20), 20)),
          b: b));
      await t.pumpAndSettle();
      await _save(t, 'health-${b.name}');
    });
  }
}
