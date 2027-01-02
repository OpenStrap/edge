// Daytime stress from the stored beat sums to the screen: which beats are
// kept, what each day is compared with, and that every view lays out.
//
// SHOTS=/some/dir writes a PNG of each view there.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/derive_prepare.dart';
import 'package:openstrap_edge/compute/stress_archive_fill.dart';
import 'package:openstrap_edge/compute/stress_day.dart';
import 'package:openstrap_edge/compute/substrate.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/screens/calm_breathing.dart';
import 'package:openstrap_edge/ui2/screens/stress_screen.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Nothing can be read.
class _Broken implements LocalRepository {
  @override
  Future<Map<String, dynamic>> getDayStress(String d) async =>
      throw StateError('closed');
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Its notes cannot be written, and it takes a second to say so.
class _Full implements LocalRepository {
  @override
  Future<void> putStressNote(StressNote note) =>
      Future.delayed(const Duration(seconds: 1), () => throw StateError('full'));
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Reads that never come back.
class _Slow implements LocalRepository {
  @override
  Future<Map<String, dynamic>> getDayStress(String d) => Completer<Map<String, dynamic>>().future;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

typedef _Day = ana.DaytimeStressLevel;

String _ago(int n) {
  final t = DateTime.now();
  return dayLabelOf(DateTime(t.year, t.month, t.day - n));
}

/// A simulated day's stored beats, 07:00 to [until], with [rmssd] as its truth.
String _stored(String day, double Function(double hour) rmssd,
    {double until = 22, String family = 'gen5'}) {
  final d = DateTime.parse(day);
  final rng = math.Random(day.hashCode);
  double gauss() =>
      math.sqrt(-2 * math.log(1 - rng.nextDouble())) *
      math.cos(2 * math.pi * rng.nextDouble());
  final v = <double>[], t = <double>[];
  for (var m = 7 * 60; m < until * 60; m += 5) {
    // Walking about around 08:30 and 13:00: nothing still to read.
    if ((m >= 500 && m < 560) || (m >= 780 && m < 840)) continue;
    final start = DateTime(d.year, d.month, d.day, 0, m).millisecondsSinceEpoch;
    for (var ms = start + 800.0; ms < start + 290e3; ms += v.last) {
      v.add(800 + rmssd(m / 60) / math.sqrt2 * gauss());
      t.add(ms);
    }
  }
  return jsonEncode({
    'family': family,
    'blocks': [for (final b in ana.daytimeBeatBlocks(v, t)) b.toJson()],
  });
}

/// An ordinary day that swings gently; Tuesdays go wrong after lunch.
double Function(double) _usual(String day) {
  final n = DateTime.parse(day);
  return (h) {
    final wave = .3 * math.sin(h * 1.3 + n.day);
    final bad = (n.weekday == 2 && h >= 14 && h < 17) ||
        (n.day % 9 == 0 && h >= 10 && h < 12);
    return 42 * math.exp(wave - (bad ? 1.1 : 0) + (h > 20 ? .35 : 0));
  };
}

Future<void> _loadType() async {
  for (final (family, path) in [
    for (final f in Directory('assets/fonts/Manrope').listSync())
      if (f.path.endsWith('.ttf')) ...[
        ('Manrope', f.path),
        ('.SF Pro Text', f.path),
      ],
  ]) {
    await (FontLoader(family)
          ..addFont(File(path)
              .readAsBytes()
              .then((b) => ByteData.sublistView(b))))
        .load();
  }
  final cfg = jsonDecode(await File('.dart_tool/package_config.json')
      .readAsString())['packages'] as List;
  final root = Uri.parse(
          cfg.firstWhere((e) => e['name'] == 'lucide_icons_flutter')['rootUri']
              as String)
      .toFilePath();
  for (final f in Directory('$root/assets').listSync(recursive: true)) {
    if (!f.path.endsWith('lucide.ttf')) continue;
    await (FontLoader('packages/lucide_icons_flutter/Lucide')
          ..addFont(File(f.path)
              .readAsBytes()
              .then((b) => ByteData.sublistView(b))))
        .load();
  }
}

void main() {
  late List<StressDay> days;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _loadType();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_daytime_stress_app_test.db';
    final f = File(p.join(await getDatabasesPath(), LocalDb.dbName));
    if (f.existsSync()) f.deleteSync();

    final stored = [
      for (var i = 50; i >= 1; i--) (_ago(i), _stored(_ago(i), _usual(_ago(i)))),
      (
        _ago(0),
        _stored(
            _ago(0), (h) => 42 * math.exp(.3 * math.sin(h) - (h > 10 ? 1.1 : 0)),
            until: 12)
      ),
    ];
    final clock = Stopwatch()..start();
    days = stressDays(stored, from: _ago(34));
    debugPrint('35 days in ${clock.elapsedMilliseconds} ms');
  });

  test('beats while moving, asleep or training are left out', () {
    const t0 = 1790000100;
    final s = Substrate(
      tsSec: [for (var i = 0; i < 900; i++) t0 + i],
      hr: List.filled(900, 70),
      rrTsMs: [for (var i = 0; i < 900; i++) (t0 + i) * 1000.0],
      rrMs: List.filled(900, 850),
      ax: List.filled(900, 0),
      ay: List.filled(900, 0),
      az: List.filled(900, 1),
      spo2Red: const [], spo2Ir: const [],
      skinTemp: const [], skinContact: const [],
    );
    int pairs(List<(int, int)> away, List<bool> still) =>
        (DerivationEngine.daytimeBeats(s, away, still)!['blocks'] as List)
            .fold(0, (a, b) => a + (b as Map)['n1'] as int);
    final still = List.filled(900, true);
    final all = pairs(const [], still);
    expect(all, greaterThan(800));
    expect(pairs([(t0, t0 + 600)], still), inInclusiveRange(290, 300));
    expect(pairs(const [], [for (var i = 0; i < 900; i++) i < 300]),
        inInclusiveRange(290, 300));
    // No quiet cut for this strap: nothing stored, not an empty day.
    expect(DerivationEngine.daytimeBeats(s, const [], null), isNull);
  });

  test('a stressed stretch reads stressed and a gap stays a gap', () {
    final today = days.last;
    expect(today.day, _ago(0));
    expect(today.slots.last.level, _Day.stressed);
    expect(today.stressedRuns.last.end, 24);
    // 08:20 to 09:20 was spent moving.
    expect(today.slots.map((s) => s.index), isNot(contains(17)));
    expect(today.minutes(_Day.calm) + today.minutes(_Day.steady) +
        today.minutes(_Day.stressed), today.readMin);
    final tuesdays = days
        .where((d) => DateTime.parse(d.day).weekday == 2 && d.day != _ago(0));
    for (final d in tuesdays) {
      expect(d.level, _Day.stressed, reason: d.day);
    }
  });

  test('only the minutes read are counted', () {
    final six = StressDay('d', [
      for (var i = 20; i < 26; i++) StressSlot(i, -.9, 0, readings: 1),
    ]);
    expect(six.minutes(_Day.stressed), 30);
    expect(six.readMin, 30);
    expect(six.runMin(six.stressedRuns.single), 30);
    expect(six.level, isNot(_Day.stressed));
    // And a stored day counts its blocks, one to each of six half hours.
    final beats = jsonDecode(_stored(_ago(0), (_) => 30)) as Map;
    final seen = <int>{};
    final one = [
      for (final b in beats['blocks'] as List)
        if (seen.length < 6 && seen.add(((b as Map)['t'] as int) ~/ 1800)) b,
    ];
    final today = stressDays([
      for (var i = 20; i >= 1; i--) (_ago(i), _stored(_ago(i), _usual(_ago(i)))),
      (_ago(0), jsonEncode({...beats, 'blocks': one})),
    ], from: _ago(0)).single;
    expect(today.slots, hasLength(6));
    expect(today.readMin, 30);
  });

  test('another strap is not compared with, and a week is needed', () {
    final mine = [
      for (var i = 6; i >= 0; i--) (_ago(i), _stored(_ago(i), _usual(_ago(i)))),
    ];
    final short = stressDays(mine, from: _ago(0)).single;
    expect(short.slots, isEmpty);
    expect(short.learning, isTrue);
    final other = (_ago(7), _stored(_ago(7), _usual(_ago(7)), family: 'gen4'));
    expect(stressDays([other, ...mine], from: _ago(0)).single.slots, isEmpty);
    final same = (_ago(7), _stored(_ago(7), _usual(_ago(7))));
    expect(stressDays([same, ...mine], from: _ago(0)).single.slots, isNotEmpty);
    // A day from before this was stored, or an imported one.
    expect(stressDays([(_ago(1), null)], from: _ago(1)), isEmpty);
  });

  test('stored beats read the same with and without JSON1', () async {
    for (final i in [2, 1]) {
      await LocalDb.putDayResult(
        dayId: _ago(i),
        algoVersion: kAlgoVersion,
        payloadJson: jsonEncode({
          'scalars': {'rhr': 50},
          if (i == 1)
            'sleep_periods': {
              'periods': [
                {'onset_ts': 100, 'wake_ts': 200},
              ],
            },
          if (i == 1) 'daytime_beats': jsonDecode(_stored(_ago(1), (_) => 40)),
        }),
        windowJson: '{}',
      );
    }
    LocalDb.debugJson1 = true;
    final a = await LocalDb.recentDaytimeBeats(5);
    LocalDb.debugJson1 = false;
    final b = await LocalDb.recentDaytimeBeats(5);
    LocalDb.debugJson1 = null;
    expect([for (final r in a) r.$1], [_ago(2), _ago(1)]);
    expect(a.first.$2, isNull);
    expect(b.first.$2, isNull);
    expect(jsonDecode(a.last.$2!), jsonDecode(b.last.$2!));
    expect(sleepSpans(a.last.$3), [(100, 200)]);
    expect(sleepSpans(b.last.$3), [(100, 200)]);
    expect(sleepSpans(a.first.$3), isEmpty);
  });

  test('a note follows its stretch, is replaced, cleared and deleted', () async {
    Future<List<Map<String, dynamic>>> all() =>
        LocalDb.stressNotesSince(_ago(3));
    await LocalDb.putStressNote(
        startSec: 1000, endSec: 2800, date: _ago(1), mood: 1, tags: ['work']);
    // The stretch now starts earlier: still one note.
    await LocalDb.putStressNote(
        startSec: 400, endSec: 2800, date: _ago(1), mood: 2, tags: ['work']);
    expect((await all()).single['start_sec'], 400);
    // And now later: the old one does not stay behind.
    await LocalDb.putStressNote(
        startSec: 1900, endSec: 2800, date: _ago(1), mood: 2, tags: ['work']);
    expect((await all()).single['start_sec'], 1900);
    await LocalDb.putStressNote(startSec: 1000, endSec: 2000, date: _ago(1));
    expect(await all(), isEmpty);
    await LocalDb.putStressNote(
        startSec: 400, endSec: 2800, date: _ago(1), tags: ['travel']);
    await LocalDb.deleteDays({_ago(1)});
    expect(await all(), isEmpty);
  });

  test('a note stays on a stretch that moved or split', () {
    const n = StressNote(1000, 4600, 'd', mood: 1, tags: ['work']);
    for (final (from, to) in [(2800, 4600), (1000, 1900), (400, 1900)]) {
      final on = stressNoteOn(const [n], 'd', from, to);
      expect(on.mood, 1);
      expect(on.tags, ['work']);
      expect((on.startSec, on.endSec), (math.min(from, 1000), 4600));
    }
    expect(stressNoteOn(const [n], 'd', 4600, 6400).tags, isEmpty);
    // Two stretches that became one keep what was said on both.
    expect(
        stressNoteOn(const [
          n,
          StressNote(6400, 8200, 'd', tags: ['travel']),
        ], 'd', 1000, 8200).tags,
        ['work', 'travel']);
  });

  test('a workout and the half hour after it are not read, whenever it is '
      'logged', () {
    final stored = [
      for (var i = 20; i >= 0; i--) (_ago(i), _stored(_ago(i), _usual(_ago(i)))),
    ];
    final d = DateTime.parse(_ago(0));
    int at(int h, [int m = 0]) =>
        DateTime(d.year, d.month, d.day, h, m).millisecondsSinceEpoch ~/ 1000;
    List<int> read(List<Map<String, dynamic>> w) => [
          for (final s in stressDays(stored,
              from: _ago(0), away: workoutSpans(w)).single.slots)
            s.index,
        ];
    expect(read(const []), containsAll([20, 21, 22, 23]));
    final after = read([{'start_ts': at(10), 'end_ts': at(11)}]);
    for (final i in [20, 21, 22]) {
      expect(after, isNot(contains(i)));
    }
    expect(after, contains(23));
    // Started the day before and ran past midnight.
    expect(read([{'start_ts': at(-2), 'end_ts': at(7)}]), isNot(contains(14)));
    // Still going, two days in.
    expect(read([{'start_ts': at(-48), 'status': 'live'}]), isEmpty);
    // Done, with an end nobody wrote down.
    expect(read([{'start_ts': at(-48), 'status': 'done'}]),
        containsAll([20, 21]));
    expect(read([{'start_ts': at(10)}]).last, lessThan(20));
  });

  test('the screen read leaves out naps and workouts, old and edited ones too',
      () async {
    final db = await LocalDb.instance;
    final d = DateTime.parse(_ago(0));
    int at(int h) =>
        DateTime(d.year, d.month, d.day, h).millisecondsSinceEpoch ~/ 1000;
    Future<void> put(int i, {List<Object> naps = const []}) =>
        LocalDb.putDayResult(
          dayId: _ago(i),
          algoVersion: kAlgoVersion,
          payloadJson: jsonEncode({
            'scalars': {'rhr': 50},
            'sleep_periods': {'periods': naps},
            'daytime_beats': jsonDecode(_stored(_ago(i), _usual(_ago(i)))),
          }),
          windowJson: '{}',
        );
    for (var i = 12; i >= 0; i--) {
      await put(i);
    }
    Future<List<int>> read() async => [
          for (final s in (await LocalRepositoryImpl(getProfileMap: () => {}).getDaytimeStress())
              .single
              .slots)
            s.index,
        ];
    expect(await read(), containsAll([14, 20, 21]));
    await put(0, naps: [{'onset_ts': at(10), 'wake_ts': at(11)}]);
    expect(await read(), isNot(anyElement(anyOf(20, 21))));
    await put(0); // the nap was taken back
    expect(await read(), containsAll([20, 21]));
    await put(1, naps: [{'onset_ts': at(-1), 'wake_ts': at(8)}]);
    expect(await read(), isNot(anyElement(anyOf(14, 15))));
    await put(1);
    // Started months back and ended just inside today's first half hour.
    await db.insert('sessions', {
      'id': 'w1', 'type': 'hiking', 'status': 'done', 'created_at': 0,
      'start_ts': at(-90 * 24), 'end_ts': at(7) + 60,
    });
    expect(await read(), isNot(contains(14)));
    await db.delete('sessions');
    await LocalDb.deleteDays({for (var i = 0; i <= 12; i++) _ago(i)});
  });

  test('an older day gets its beats back from the archive, nothing else moves',
      () async {
    final day = _ago(20), d = DateTime.parse(day);
    final ten =
        DateTime(d.year, d.month, d.day, 10).millisecondsSinceEpoch ~/ 1000;
    final db = await LocalDb.instance;
    final b = db.batch();
    for (var i = 0; i < 7200; i++) {
      final ts = ten + i;
      b.insert('decoded_onehz', {
        'device_id': '', 'ts_ms': ts * 1000, 'rec_ts': ts, 'counter': i,
        'hr': 70, 'ax': 0.0, 'ay': 0.0, 'az': 1.0, 'device_family': 'gen4',
      });
      b.insert('decoded_rr', {
        'device_id': '', 'ts_ms': ts * 1000, 'rec_ts': ts, 'beat_index': 0,
        'rr_ts_ms': ts * 1000, 'rr_ms': 850 + 20 * (i % 3),
        'beat_ts_ms': ts * 1000,
      });
    }
    await b.commit(noResult: true);
    // What a derive of this day stores, with the night over the first 50 min.
    final live = DerivationEngine.archivedDaytimeBeats(
        substrateFromDecodedPage(
          await LocalDb.decodedOneHzBatchByRecTsRange(
              limit: 9000, fromRecTs: ten, toRecTs: ten + 7200),
          await LocalDb.decodedRrByRecTsRange(
              fromRecTs: ten, toRecTs: ten + 7200),
        ),
        [(ten, ten + 50 * 60)]);
    expect((live!['blocks'] as List).length, inInclusiveRange(13, 15));
    final payload = {
      'scalars': {'rhr': 50, 'strain': 11.2},
      'device_family': 'gen4',
    };
    Future<void> put(String id, Map<String, Object?> v) => LocalDb.putDayResult(
        dayId: id, algoVersion: 150, payloadJson: jsonEncode(v),
        windowJson: id != day
            ? '{}'
            : jsonEncode({'onset_ms': (ten - 3600) * 1000, 'offset_ms': (ten + 50 * 60) * 1000}),
        finalized: true);
    await put(day, payload);
    await put(_ago(21), {...payload, 'imported': true});
    await put(_ago(22), payload); // nothing archived
    // Looked at while its rows are still live: not given up on.
    expect(await fillStressFromArchive(budget: const Duration(minutes: 1)), 0);
    expect(await LocalDb.pruneDecodedBeforeRecTs(ten + 7200), greaterThan(0));
    expect(await db.query('decoded_rr'), isEmpty);

    expect(
        await fillStressFromArchive(
            budget: const Duration(minutes: 1), shouldStop: () => true),
        0);
    // A second call beside it does nothing.
    expect(
        await Future.wait([
          for (var i = 0; i < 2; i++)
            fillStressFromArchive(budget: const Duration(minutes: 1)),
        ]),
        [1, 0]);
    final row = (await LocalDb.dayResult(day))!;
    expect(row['algo_version'], 150);
    final now = jsonDecode(row['payload_json'] as String) as Map;
    expect(now.remove('daytime_beats'), jsonDecode(jsonEncode(live)));
    expect(now, payload);
    for (final id in [_ago(21), _ago(22)]) {
      expect((await LocalDb.dayResult(id))!['payload_json'],
          isNot(contains('daytime_beats')));
    }
    // Done days are not read again.
    expect(
        await fillStressFromArchive(budget: const Duration(minutes: 1)), 0);
  });

  Future<void> show(WidgetTester t, Widget w,
      {double scale = 1, bool dark = false, String lang = 'en', bool settle = true}) async {
    t.view.devicePixelRatio = 2;
    t.view.physicalSize = const Size(780, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(brightness: dark ? Brightness.dark : Brightness.light),
      locale: Locale(lang),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (c, child) => MediaQuery(
          data: MediaQuery.of(c)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!),
      home: w,
    ));
    if (settle) await t.pumpAndSettle();
  }

  Future<void> shot(WidgetTester t, String name) async {
    final dir = Platform.environment['SHOTS'];
    if (dir == null) return;
    await t.runAsync(() async {
      final view = t.binding.renderViews.first;
      final img = await (view.debugLayer! as OffsetLayer)
          .toImage(Offset.zero & t.view.physicalSize);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      File('$dir/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
    });
  }

  StressData data() {
    final bad = days.lastWhere((d) => d.day != _ago(0) &&
        d.level == _Day.stressed);
    return StressData(days: days, night: 'low', notes: [
      StressNote(bad.secAt(bad.stressedRuns.first.start),
          bad.secAt(bad.stressedRuns.first.end), bad.day,
          mood: 1, tags: const ['work', 'caffeine']),
    ]);
  }

  testWidgets('every view lays out', (t) async {
    for (final (i, name) in ['day', 'week', 'month'].indexed) {
      for (final (scale, dark, lang) in [
        (1.0, false, 'en'), (1.0, true, 'en'), (2.0, false, 'de'),
        (1.0, false, 'ru'), (1.3, false, 'hi'),
      ]) {
        await show(t,
            StressScreen(key: UniqueKey(), data: data(), tab: i),
            scale: scale, dark: dark, lang: lang);
        await shot(t, '$name-$lang-$scale${dark ? '-dark' : ''}');
        expect(t.takeException(), isNull, reason: '$name $lang $scale');
      }
    }
  });

  testWidgets('while it loads', (t) async {
    final app = AppState.forTesting()..repo = _Slow();
    addTearDown(app.dispose);
    for (var tab = 0; tab < 3; tab++) {
      await show(
          t,
          ChangeNotifierProvider<AppState>.value(
              value: app, child: StressScreen(key: UniqueKey(), tab: tab)),
          settle: false);
      await t.pump(const Duration(seconds: 1));
      await shot(t, 'loading$tab');
      expect(find.bySemanticsLabel('Loading'), findsWidgets);
      // The placeholder's own "0 stressed days" is never announced.
      expect(find.bySemanticsLabel(RegExp('stressed|Getting')), findsNothing);
      expect(t.takeException(), isNull);
    }
  });

  testWidgets('first days, and the Home card', (t) async {
    final fresh = StressDay(_ago(0), const [], learning: true);
    await show(t, StressScreen(data: StressData(days: [fresh])));
    await shot(t, 'learning');
    expect(find.text('Getting to know you'), findsOneWidget);
    await show(
        t,
        Scaffold(
          body: SafeArea(
            child: Column(children: [
              ActiveStressCard(day: days.last),
              ActiveStressCard(day: fresh),
              Builder(builder: (c) => Surface(child: stressRow(c, days.last))),
            ]),
          ),
        ));
    await shot(t, 'home');
    expect(find.textContaining('Active stress'), findsNWidgets(2));
    expect(find.text('Stressed'), findsAtLeast(1));
  });

  testWidgets('the arrows move a day, a hold reads a half hour', (t) async {
    await show(t, StressScreen(data: data()));
    await t.tap(find.bySemanticsLabel('Previous day'));
    await t.pumpAndSettle();
    expect(find.textContaining('Today'), findsNothing);
    await t.tap(find.bySemanticsLabel('Next day'));
    await t.pumpAndSettle();
    expect(find.textContaining('Today'), findsOneWidget);
    await t.tap(find.text('Add a note').first);
    await t.pumpAndSettle();
    await shot(t, 'note');
    expect(find.text('How did you feel?'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('a failed read says so and can be tried again', (t) async {
    final app = AppState.forTesting()..repo = _Broken();
    addTearDown(app.dispose);
    await show(t, ChangeNotifierProvider<AppState>.value(
        value: app, child: const StressScreen()));
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('no reading today is not the first days', (t) async {
    await show(t, Scaffold(body: ActiveStressCard(day: StressDay(_ago(0), const []))));
    expect(find.text('No reading'), findsOneWidget);
  });

  testWidgets('the card follows Vitals only on a rebuild', (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    addTearDown(() => VitalsOnlyMode.instance.set(false));
    late StateSetter again;
    await show(t, Scaffold(body: StatefulBuilder(builder: (_, set) {
      again = set;
      return ActiveStressCard(day: days.last);
    })));
    expect(find.textContaining('Active stress'), findsOneWidget);
    VitalsOnlyMode.instance.set(true);
    again(() {});
    await t.pump();
    expect(find.textContaining('Active stress'), findsNothing);
  });

  testWidgets('a stretch that ended is not open, and this half hour counts in '
      'neither week', (t) async {
    final n = DateTime.now();
    final now = (n.hour * 60 + n.minute) ~/ 30;
    if (now == 0) return; // nothing earlier today to draw
    final sec = n.millisecondsSinceEpoch ~/ 1000;
    await show(t, StressScreen(data: StressData(days: [
      StressDay(_ago(0), [StressSlot(now - 1, -.9, sec - 1200)]),
    ])));
    expect(find.textContaining('to now'), findsNothing);
    await show(t, StressScreen(key: UniqueKey(), tab: 1, data: StressData(days: [
      for (var i = 13; i >= 0; i--)
        StressDay(_ago(i), [
          for (var s = 0; s < (i == 0 ? now + 1 : 48); s++)
            StressSlot(s, s == now ? -.9 : .9, 0),
        ]),
    ])));
    expect(find.textContaining('As much stress'), findsOneWidget);
  });

  testWidgets('a full day with two slivers fits the week bars', (t) async {
    await show(t, StressScreen(data: StressData(days: [
      StressDay(_ago(0), [
        for (var i = 20; i < 36; i++) StressSlot(i, -.9, 0),
        const StressSlot(36, .9, 0, readings: 1),
        const StressSlot(37, 0, 0, readings: 1),
      ]),
    ])));
    await t.tap(find.text('Week'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  });

  testWidgets('a week or month with nothing read is not zero stress',
      (t) async {
    for (final tab in [1, 2]) {
      for (final (i, want) in [(0, 'Getting to know you'), (20, 'No reading')]) {
        if (tab == 2 && i == 20) continue; // in the month
        await show(t, StressScreen(key: UniqueKey(), tab: tab, data: StressData(
            days: [StressDay(_ago(i), [if (i > 0) const StressSlot(20, 0, 0)])])));
        expect(find.textContaining(want), findsOneWidget);
        expect(find.textContaining(RegExp('^0')), findsNothing);
      }
    }
  });

  testWidgets('a day half stressed, half calm is steady, not unread',
      (t) async {
    await show(t, StressScreen(data: StressData(days: [
      StressDay(_ago(1), [
        for (var i = 20; i < 26; i++) StressSlot(i, i < 23 ? -.9 : .9, 0),
      ]),
    ])));
    await t.tap(find.bySemanticsLabel('Previous day'));
    await t.pumpAndSettle();
    expect(find.text('No reading'), findsNothing);
    expect(find.text('Steady'), findsNWidgets(2)); // the day, and its total
  });

  testWidgets('a screen reader steps over a gap', (t) async {
    final h = t.ensureSemantics();
    await show(t, StressScreen(data: StressData(days: [
      StressDay(_ago(0), const [
        StressSlot(20, -.9, 0), StressSlot(24, .9, 0), StressSlot(30, 0, 0),
      ]),
    ])));
    final bars = find.byType(Scrubber);
    String value() => t.getSemantics(bars).value;
    final it = find.semantics.byLabel('Your day');
    for (final (a, want) in [
      (t.semantics.increase, 'Stressed'),
      (t.semantics.increase, 'Calm'),
      (t.semantics.increase, 'Steady'),
      (t.semantics.decrease, 'Calm'),
    ]) {
      a(it);
      await t.pump();
      expect(value(), endsWith(want));
    }
    h.dispose();
  });

  testWidgets('a note that fails to save keeps its draft', (t) async {
    final app = AppState.forTesting()..repo = _Full();
    addTearDown(app.dispose);
    await show(t, ChangeNotifierProvider<AppState>.value(
        value: app, child: StressScreen(data: data())));
    await t.tap(find.text('Add a note').first);
    await t.pumpAndSettle();
    await t.tap(find.text('Awful'));
    await t.ensureVisible(find.text('Save'));
    await t.tap(find.text('Save'));
    await t.pump();
    // Nothing can be changed under the write.
    bool on(String s) => t.widget<Pressable>(find.ancestor(
        of: find.text(s), matching: find.byType(Pressable)).first).onTap != null;
    expect(on('Good'), isFalse);
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(on('Good'), isTrue);
    expect(find.textContaining('Could not save it'), findsOneWidget);
    expect(find.text('How did you feel?'), findsOneWidget);
  });

  test('the breathing pattern the button asks for exists', () {
    expect(patternsFor(null).map((e) => e.key), contains('four_seven_eight'));
  });
}
