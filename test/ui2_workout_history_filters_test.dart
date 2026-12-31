// History filters (#1341): period chips, activity-type chips, the count line
// and Monday-week headers over the History list.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/grammar.dart';
import 'package:openstrap_edge/ui2/screens/history_filter.dart';
import 'package:openstrap_edge/ui2/screens/workout_screen.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

DateTime _daysAgo(int n, int hour) {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day - n, hour);
}

int _ts(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;

class _Repo extends LocalRepository {
  final bool yearThrows;
  final ranges = <String>[];
  _Repo({this.yearThrows = false});

  @override
  Future<Map<String, dynamic>> getProfile() async => {'weight_kg': 70.0};
  @override
  Future<Map<String, dynamic>> getInsights() async => {};
  @override
  Future<Map<String, dynamic>> getRecords() async => {'workouts_tracked': 3};
  @override
  Future<Map<String, dynamic>> getChart(
    String metric, {
    int? from,
    int? to,
    Set<String> signals = const {},
  }) async => {'points': []};
  @override
  Future<Map<String, dynamic>> getWorkouts({String range = 'month'}) async {
    ranges.add(range);
    if (range == 'year' && yearThrows) throw StateError('year read failed');
    return {
      'workouts': [
        {
          'id': 'run',
          'type': 'running',
          'start_ts': _ts(_daysAgo(0, 0)),
          'duration_min': 30,
        },
        {
          'id': 'walk3',
          'type': 'walking',
          'start_ts': _ts(_daysAgo(3, 8)),
          'duration_min': 40,
        },
        {
          'id': 'walk20',
          'type': 'walking',
          'start_ts': _ts(_daysAgo(20, 8)),
          'duration_min': 50,
        },
      ],
    };
  }
}

/// Nothing in the last month; one walk 60 days ago, which only the year read
/// returns (as the real repo does). [tracked] is the lifetime session count.
class _OldRepo extends _Repo {
  final int tracked;
  _OldRepo({this.tracked = 1});

  @override
  Future<Map<String, dynamic>> getRecords() async => {
    'workouts_tracked': tracked,
  };
  @override
  Future<Map<String, dynamic>> getWorkouts({String range = 'month'}) async {
    ranges.add(range);
    return {
      'workouts': [
        if (range == 'year' && tracked > 0)
          {
            'id': 'old',
            'type': 'walking',
            'start_ts': _ts(_daysAgo(60, 8)),
            'duration_min': 40,
          },
      ],
    };
  }
}

/// Month and year reads given row by row; [recordsThrow] makes the lifetime
/// count unknown (getRecords fails).
class _RowsRepo extends _Repo {
  final List<Map<String, dynamic>> month, year;
  final bool recordsThrow;
  _RowsRepo(this.month, this.year, {this.recordsThrow = false});

  @override
  Future<Map<String, dynamic>> getRecords() async {
    if (recordsThrow) throw StateError('records failed');
    return {'workouts_tracked': 3};
  }

  @override
  Future<Map<String, dynamic>> getWorkouts({String range = 'month'}) async {
    ranges.add(range);
    return {'workouts': range == 'year' ? year : month};
  }
}

class _DeleteRepo extends _RowsRepo {
  _DeleteRepo(List<Map<String, dynamic>> month) : super(month, const []);

  @override
  Future<void> deleteWorkout(String id) async =>
      month.removeWhere((r) => r['id'] == id);
}

Map<String, dynamic> _row(
  String id,
  String type,
  DateTime at, {
  double? strain,
}) => {
  'id': id,
  'type': type,
  'start_ts': _ts(at),
  'duration_min': 30,
  'strain': ?strain,
};

/// The value printed above a summary tile's [label].
String _tile(WidgetTester t, String label) => t
    .widget<Text>(
      find
          .descendant(
            of: find
                .ancestor(of: find.text(label), matching: find.byType(Surface))
                .first,
            matching: find.byType(Text),
          )
          .first,
    )
    .data!;

Future<void> _mount(
  WidgetTester t,
  _Repo repo, {
  Locale locale = const Locale('en'),
  double scale = 1.0,
  Size size = const Size(800, 3000),
}) async {
  // Tall enough that the lazy list builds every row and header.
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final app = AppState.forTesting()..repo = repo;
  addTearDown(app.dispose);
  await t.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<UnitsController>(
          create: (_) => UnitsController.seed(UnitSystem.metric),
        ),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const Scaffold(body: WorkoutScreen()),
      ),
    ),
  );
  await t.pumpAndSettle();
  final l = lookupAppLocalizations(locale);
  await t.ensureVisible(find.text(l.workoutTabHistory));
  await t.pumpAndSettle();
  await t.tap(find.text(l.workoutTabHistory));
  await t.pumpAndSettle();
}

const _periodKey = ValueKey('history-period');
const _typeKey = ValueKey('history-type');

String? _selected(WidgetTester t, Key key) {
  final f = find.byKey(key);
  if (f.evaluate().isEmpty) return null;
  final s = t.widget<SubTabs>(f);
  return s.index >= 0 && s.index < s.items.length ? s.items[s.index] : null;
}

Future<void> _tapChip(WidgetTester t, Key row, String label) async {
  final chip = find.descendant(of: find.byKey(row), matching: find.text(label));
  await t.ensureVisible(chip);
  await t.pumpAndSettle();
  await t.tap(chip);
  await t.pumpAndSettle();
}

/// History rows titled [name] — the type chip with the same label excluded.
int _rows(String name) =>
    find.text(name).evaluate().length -
    find
        .descendant(of: find.byKey(_typeKey), matching: find.text(name))
        .evaluate()
        .length;

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    await LocalDb.close();
    LocalDb.dbName = 'ui2_workout_history_filters_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    await LocalDb.instance;
  });
  tearDownAll(() async => LocalDb.close());

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    // reload, not ensureLoaded: Prefs keeps the previous test's instance.
    await Prefs.reload();
  });

  testWidgets('defaults to 30 days and shows every session in it', (t) async {
    await _mount(t, _Repo());
    expect(_selected(t, _periodKey), '30 days');
    expect(_selected(t, _typeKey), 'All');
    expect(find.text('3 sessions'), findsOneWidget);
    expect(_rows('Walking'), 2);
    expect(_rows('Running'), 1);
  });

  testWidgets('a session still running is not listed as a past one', (t) async {
    await _mount(
      t,
      _RowsRepo([
        {..._row('now', 'running', _daysAgo(0, 0)), 'status': 'live'},
        {..._row('walk', 'walking', _daysAgo(0, 0)), 'status': 'done'},
      ], const []),
    );
    expect(find.text('1 session'), findsOneWidget);
    expect(_rows('Running'), 0);
    expect(_rows('Walking'), 1);
  });

  testWidgets('a session with no stored minutes shows its start to end time', (
      t) async {
    final at = _daysAgo(1, 8);
    await _mount(
      t,
      _RowsRepo([
        {
          ..._row('killed', 'running', at),
          'duration_min': null,
          'end_ts': _ts(at) + 45 * 60,
          'status': 'done',
        },
      ], const []),
    );
    expect(find.textContaining('45:00'), findsOneWidget);
  });

  testWidgets('deleting a workout tells the other tabs', (t) async {
    final l = lookupAppLocalizations(const Locale('en'));
    final repo = _DeleteRepo([_row('run', 'running', _daysAgo(1, 8))]);
    await _mount(t, repo);
    final app = t.element(find.byType(WorkoutScreen)).read<AppState>();
    final before = app.insightsRevision.value;
    final delete = find.byWidgetPredicate((w) =>
        w is Pressable && w.semanticLabel == l.workoutDeleteSessionLabel);
    await t.ensureVisible(delete);
    await t.pumpAndSettle();
    await t.tap(delete);
    await t.pumpAndSettle();
    await t.tap(find.text(l.voiceCuesRemove));
    await t.pumpAndSettle();
    expect(repo.month, isEmpty);
    expect(app.insightsRevision.value, greaterThan(before));
    expect(_rows('Running'), 0);
  });

  testWidgets('period and type chips narrow the list; a type survives an '
      'empty period', (t) async {
    final l = lookupAppLocalizations(const Locale('en'));
    await _mount(t, _Repo());
    await _tapChip(t, _periodKey, '7 days');
    expect(find.text('2 sessions'), findsOneWidget);
    expect(_rows('Walking'), 1);

    await _tapChip(t, _typeKey, 'Walking');
    expect(find.text('1 session · Walking'), findsOneWidget);
    expect(_rows('Running'), 0);

    await _tapChip(t, _periodKey, 'Today');
    expect(find.text(l.historyNoMatch), findsOneWidget);
    expect(find.text(l.workoutNoSessionsTitle), findsNothing);
    expect(_rows('Walking'), 0);
    // Review Focus 2: the selected type is still offered, and still selected.
    expect(_selected(t, _typeKey), 'Walking');
  });

  testWidgets('12 months reads the year; 30 days goes back to the month read', (
    t,
  ) async {
    final repo = _Repo();
    await _mount(t, repo);
    expect(repo.ranges, isNot(contains('year')));
    await _tapChip(t, _periodKey, '12 months');
    expect(repo.ranges.last, 'year');
    final years = repo.ranges.where((r) => r == 'year').length;
    await _tapChip(t, _periodKey, '30 days');
    expect(repo.ranges.where((r) => r == 'year').length, years);
    expect(repo.ranges.last, 'month');
    expect(find.text('3 sessions'), findsOneWidget);
  });

  testWidgets('a failed year read shows the retry card, not "no sessions"', (
    t,
  ) async {
    final l = lookupAppLocalizations(const Locale('en'));
    await _mount(t, _Repo(yearThrows: true));
    await _tapChip(t, _periodKey, '12 months');
    expect(find.text(l.workoutLoadFailedTitle), findsOneWidget);
    expect(find.text(l.workoutNoSessionsTitle), findsNothing);
    // The way back stays on screen: the period is remembered, so a year read
    // that always fails must not lock History behind it.
    await _tapChip(t, _periodKey, '30 days');
    expect(find.text(l.workoutLoadFailedTitle), findsNothing);
    expect(find.text('3 sessions'), findsOneWidget);
  });

  testWidgets('the period is remembered; the type is not', (t) async {
    await _mount(t, _Repo());
    await _tapChip(t, _periodKey, '7 days');
    await _tapChip(t, _typeKey, 'Walking');
    expect(Prefs.getString(Prefs.workoutsRange, ''), '7d');
    await t.pumpWidget(const SizedBox());
    await _mount(t, _Repo());
    expect(_selected(t, _periodKey), '7 days');
    expect(_selected(t, _typeKey), 'All');
  });

  testWidgets('week headers: one per Monday week with its range and count', (
    t,
  ) async {
    await _mount(t, _Repo());
    await _tapChip(t, _typeKey, 'Walking');
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final start = historyPeriodStart(HistoryPeriod.days30, now);
    final fmt = DateFormat.MMMd('en');
    for (final walk in [_daysAgo(3, 8), _daysAgo(20, 8)]) {
      final m = mondayOf(walk);
      final from = m.isBefore(start) ? start : m;
      final sun = DateTime(m.year, m.month, m.day + 6);
      final to = sun.isAfter(today) ? today : sun;
      expect(
        find.text('${fmt.format(from)} – ${fmt.format(to)} · 1'),
        findsOneWidget,
      );
    }
  });

  testWidgets('an empty month still offers 12 months, and does not say '
      '"no sessions recorded"', (t) async {
    final l = lookupAppLocalizations(const Locale('en'));
    await _mount(t, _OldRepo());
    expect(_selected(t, _periodKey), '30 days');
    expect(find.text(l.historyNothingInPeriod), findsOneWidget);
    expect(find.text(l.workoutNoSessionsTitle), findsNothing);
    await _tapChip(t, _periodKey, '12 months');
    expect(find.text('1 session'), findsOneWidget);
    expect(_rows('Walking'), 1);
  });

  testWidgets('with nothing ever recorded the full empty card stays', (
    t,
  ) async {
    final l = lookupAppLocalizations(const Locale('en'));
    await _mount(t, _OldRepo(tracked: 0));
    expect(find.text(l.workoutNoSessionsTitle), findsOneWidget);
    expect(find.text(l.historyNothingInPeriod), findsNothing);
    expect(find.text(l.workoutLogPastFix), findsOneWidget);
  });

  testWidgets('12 months does not change the tiles above History', (t) async {
    final l = lookupAppLocalizations(const Locale('en'));
    final month = [
      _row('run', 'running', _daysAgo(0, 0), strain: 8),
      _row('walk', 'walking', _daysAgo(3, 8)),
    ];
    // As the real repo does: the year read is the month's rows plus older
    // ones. The lifetime count fails, so Tracked falls back to a list length.
    final repo = _RowsRepo(month, [
      ...month,
      _row('old', 'walking', _daysAgo(60, 8)),
    ], recordsThrow: true);
    await _mount(t, repo);
    final tracked = _tile(t, l.workoutTrackedLabel);
    final week = _tile(t, l.workoutThisWeek);
    final load = _tile(t, l.workoutWeeklyLoadLabel);
    expect(tracked, '2');
    await _tapChip(t, _periodKey, '12 months');
    expect(find.text('3 sessions'), findsOneWidget);
    expect(_tile(t, l.workoutTrackedLabel), tracked);
    expect(_tile(t, l.workoutThisWeek), week);
    expect(_tile(t, l.workoutWeeklyLoadLabel), load);
  });

  testWidgets('12 months keeps the month read\'s 200-import limit for the '
      'tiles', (t) async {
    final l = lookupAppLocalizations(const Locale('en'));
    final at = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 3600;
    await t.runAsync(() => LocalDb.putImportedWorkouts([
          for (var i = 0; i < 201; i++)
            {
              'uuid': 'cap$i',
              'start_ts': at - i,
              'end_ts': at - i + 600,
              'kind': 'walking',
              'source': 'Apple Health',
            },
        ]));
    addTearDown(() => t.runAsync(() async =>
        (await LocalDb.instance).delete('imported_workout')));
    await _mount(t, _RowsRepo(const [], const []));
    final week = _tile(t, l.workoutThisWeek);
    await _tapChip(t, _periodKey, '12 months');
    expect(_tile(t, l.workoutThisWeek), week);
  });

  testWidgets('12 months notes that imported workouts may be incomplete', (
      t) async {
    final l = lookupAppLocalizations(const Locale('en'));
    await _mount(t, _Repo());
    expect(find.text(l.historyImportsPartial), findsNothing);
    await _tapChip(t, _periodKey, '12 months');
    expect(find.text(l.historyImportsPartial), findsOneWidget);
    // The empty branch too; relies on 12 months, remembered, carrying over
    // to this second mount.
    await t.pumpWidget(const SizedBox());
    await _mount(t, _RowsRepo(const [], const []));
    expect(find.text(l.historyImportsPartial), findsOneWidget);
  });

  testWidgets('a session dated tomorrow is not in any period', (t) async {
    await _mount(
      t,
      _RowsRepo([
        _row('soon', 'cycling', _daysAgo(-1, 8)),
        _row('run', 'running', _daysAgo(0, 0)),
      ], const []),
    );
    expect(find.text('1 session'), findsOneWidget);
    expect(_rows('Cycling'), 0);
    await _tapChip(t, _periodKey, 'Today');
    expect(find.text('1 session'), findsOneWidget);
  });

  testWidgets('a selected type stays offered when the whole read is empty', (
    t,
  ) async {
    final l = lookupAppLocalizations(const Locale('en'));
    await _mount(
      t,
      _RowsRepo([_row('walk', 'walking', _daysAgo(3, 8))], const []),
    );
    await _tapChip(t, _typeKey, 'Walking');
    await _tapChip(t, _periodKey, '12 months');
    expect(_selected(t, _typeKey), 'Walking');
    expect(find.text(l.historyNoMatch), findsOneWidget);
    await _tapChip(t, _typeKey, 'All');
    expect(find.byKey(_typeKey), findsNothing);
    expect(find.text(l.historyNothingInPeriod), findsOneWidget);
    expect(find.text(l.historyNoMatch), findsNothing);
  });

  testWidgets('a type with nothing in the period says the filters match '
      'nothing', (t) async {
    final l = lookupAppLocalizations(const Locale('en'));
    await _mount(
      t,
      _RowsRepo([
        _row('ride', 'cycling', _daysAgo(0, 0)),
        _row('run', 'running', _daysAgo(3, 8)),
      ], const []),
    );
    await _tapChip(t, _typeKey, 'Running');
    await _tapChip(t, _periodKey, 'Today');
    expect(find.text(l.historyNoMatch), findsOneWidget);
    expect(find.text(l.historyNothingInPeriod), findsNothing);
  });

  testWidgets('an unknown lifetime count is not "no sessions recorded"', (
    t,
  ) async {
    final l = lookupAppLocalizations(const Locale('en'));
    await _mount(t, _RowsRepo(const [], const [], recordsThrow: true));
    expect(find.text(l.workoutNoSessionsTitle), findsNothing);
    expect(find.text(l.historyNothingInPeriod), findsOneWidget);
    expect(find.byKey(_periodKey), findsOneWidget);
  });

  for (final scale in [1.0, 1.3]) {
    testWidgets('German at 390 px and ${scale}x: chips scroll sideways', (
      t,
    ) async {
      final l = lookupAppLocalizations(const Locale('de'));
      await _mount(
        t,
        _Repo(),
        locale: const Locale('de'),
        scale: scale,
        size: const Size(390, 844),
      );
      expect(t.takeException(), isNull);
      for (final (key, label) in [
        (_periodKey, l.historyPeriod12m),
        (_typeKey, l.historyTypeAll),
      ]) {
        final chip = find.descendant(
          of: find.byKey(key),
          matching: find.text(label),
        );
        expect(chip, findsOneWidget);
        expect(
          find.ancestor(
            of: chip,
            matching: find.byWidgetPredicate(
              (w) =>
                  w is SingleChildScrollView &&
                  w.scrollDirection == Axis.horizontal,
            ),
          ),
          findsOneWidget,
        );
      }
      await t.pumpWidget(const SizedBox());
    });
  }
}
