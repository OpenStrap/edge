// What is stored about her cycle: an upgrade from the schema before v68 with
// the rows real installs hold, and every kind of change read back.

import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart';
import 'package:openstrap_edge/data/cycle_store.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const name = 'openstrap_cycle_store_test.db';
  final t = cycleDayOf('2027-01-20');

  Future<String> path() async =>
      p.join(await databaseFactory.getDatabasesPath(), name);

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LocalDb.close();
    await databaseFactory.deleteDatabase(await path());
    LocalDb.lastRebuild = null;
    LocalDb.dbName = name;
  });
  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(await path());
  });

  Future<CycleRecord> read([Map<String, dynamic>? profile]) async =>
      cycleRecordOf(await LocalDb.cycleLogs(), await LocalDb.cycleSymptoms(),
          profile, t);
  List<(String, String?)> shown(CycleRecord r) => [
        for (final x in r.log.periods)
          (cycleDayLabel(x.start), x.end == null ? null : cycleDayLabel(x.end!))
      ];

  test('v67 to v68: every logged start is still her period', () async {
    final old = await databaseFactory.openDatabase(await path(),
        options: OpenDatabaseOptions(
            version: 67,
            onCreate: (db, _) async {
              await db.execute('CREATE TABLE cycle_log (date TEXT PRIMARY KEY, '
                  'kind TEXT NOT NULL, note TEXT)');
              await db.execute('CREATE TABLE cycle_symptom (date TEXT PRIMARY '
                  'KEY, symptoms_json TEXT NOT NULL, note TEXT, '
                  'updated_at INTEGER)');
              for (final (d, k, n) in [
                ('2026-09-12', 'start', null),
                ('2026-10-10', 'start', 'after the trip'),
                // Two days of one period, both logged as a start.
                ('2026-11-08', 'start', null),
                ('2026-11-10', 'start', null),
                // From an imported sheet.
                ('2026-12-06', 'start', null),
                ('2026-12-09', 'end', null),
                ('2027-01-04', 'start', null),
                // A mistyped year stays where it is and counts for nothing.
                ('2028-01-04', 'start', null),
              ]) {
                await db.insert('cycle_log', {'date': d, 'kind': k, 'note': n});
              }
              await db.insert('cycle_symptom', {
                'date': '2026-12-06',
                'symptoms_json': '["cramps","fatigue"]',
                'note': 'bad night',
                'updated_at': 1,
              });
            }));
    final before = await old.query('cycle_log', orderBy: 'date');
    await old.close();

    final db = await LocalDb.instance;
    expect(LocalDb.lastRebuild, isNull, reason: 'upgraded, not rebuilt');
    expect(await db.getVersion(), LocalDb.schemaVersion);
    expect(
        await db.query('cycle_log',
            columns: ['date', 'kind', 'note'], orderBy: 'date'),
        before);
    final r = await read();
    expect(shown(r), [
      ('2026-09-12', '2026-09-15'),
      ('2026-10-10', '2026-10-13'),
      ('2026-11-08', '2026-11-11'),
      ('2026-12-06', '2026-12-09'),
      ('2027-01-04', '2027-01-07'),
    ]);
    expect(r.log.isGuess(cycleDayOf('2026-11-10'), t), isFalse);
    expect(r.symptoms[cycleDayOf('2026-12-06')], ['cramps', 'fatigue']);
    expect(r.log.mode, CycleMode.unsaid);

    // Changing one period leaves every other row alone and keeps its note.
    await saveCycleRecord(
        r, r.withLog(r.log.endOn(cycleDayOf('2026-10-12'), t)), null);
    final rows = await db.query('cycle_log', orderBy: 'date');
    expect(rows.length, before.length);
    final edited = rows.firstWhere((x) => x['date'] == '2026-10-10');
    expect(edited['end_date'], '2026-10-12');
    expect(edited['note'], 'after the trip');
    expect(rows.last['date'], '2028-01-04');
  });

  test('each change reads back the same, and Undo restores it', () async {
    Map<String, dynamic> profile = {'repro_state': 'cycling'};
    Future<void> save(CycleRecord a, CycleRecord b) => saveCycleRecord(
        a, b, (x) async => profile = {...profile, ...x});
    void same(CycleRecord a, CycleRecord b) {
      String s(CycleRecord r) => [
            for (final x in r.log.periods)
              // A guessed end follows her usual length, so it may move.
              '${x.start} ${x.guessedEnd ? 'guess' : x.end} ${x.afterGap}',
            {
              for (final e in r.log.bleeding.entries)
                if (e.value.isNotEmpty) e.key: e.value
            },
            r.log.mode, r.log.modeBefore, r.log.pausedOn, r.log.closedByPause,
            r.log.waitingAfterPause, r.log.notYetOn, r.log.stillGoingOn,
            r.log.tellFertile, r.log.toldFertileIn, r.homeDoneOn,
          ].join('|');
      expect(s(a), s(b));
    }

    var r = await read(profile);
    Future<void> step(CycleLog Function(CycleLog, CycleView) f,
        {int? home}) async {
      final next = r.withLog(f(r.log, r.view(t)), homeDoneOn: home);
      await save(r, next);
      final back = await read(profile);
      same(back, CycleRecord(next.log.settled(t), homeDoneOn: next.homeDoneOn));
      await save(back, r);
      same(await read(profile), r);
      await save(r, next);
      r = await read(profile);
    }

    await step((l, v) => l.start(t - 60, v));
    await step((l, v) => l.start(t - 31, v));
    await step((l, v) => l.endOn(t - 28, t));
    await step((l, v) => l.start(t - 33, v)); // moved earlier
    await step((l, v) => l.start(t - 2, v), home: t);
    await step((l, v) => l.bled(t - 2, 'light'));
    await step((l, v) => l.bled(t - 2, 'heavy'));
    await step((l, v) => l.stillGoing(t));
    await step((l, v) => l.remove(t - 2, t));
    await step((l, v) => l.withMode(CycleMode.none, t));
    expect(profile['repro_state'], 'none');
    await step((l, v) => l.withMode(CycleMode.natural, t));
    await step((l, v) => l.copyWith(tellFertile: true).toldFertile());
    await step((l, v) => l.notYet(t));
  });

  test('bleeding and symptoms on one day do not erase each other', () async {
    const day = '2027-01-10';
    await LocalDb.saveCycle(const [], {day: 'light'});
    await LocalDb.toggleCycleSymptom(day, 'cramps');
    expect((await LocalDb.cycleSymptoms()).single['bleeding'], 'light');
    await LocalDb.toggleCycleSymptom(day, 'cramps');
    expect((await LocalDb.cycleSymptoms()).single['bleeding'], 'light');
    await LocalDb.saveCycle(const [], {day: null});
    expect(await LocalDb.cycleSymptoms(), isEmpty);
  });

  test('a start after the clocks change is the day she tapped', () {
    for (final d in ['2026-03-29', '2026-10-25', '2026-11-01']) {
      expect(cycleDayLabel(cycleDayOf(d)), d);
    }
  });

  test('no periods chosen before pauses were kept: nothing is expected and '
      'the next length is not counted', () async {
    await LocalDb.saveCycle([
      (from: '', before: '', row: {'date': '2026-12-01', 'kind': 'start'}),
    ], {});
    final r = await read({'repro_state': 'none'});
    expect(r.view(t).next, isNull);
    final back = r.log.withMode(CycleMode.natural, t);
    expect(back.waitingAfterPause, isTrue);
  });

  test('the coach logs a period once, never a future or a second one',
      () async {
    Map<String, dynamic> profile = {'repro_state': 'none'};
    final repo = LocalRepositoryImpl(
        getProfileMap: () => profile,
        saveProfileFields: (x) async => profile = {...profile, ...x});
    final now = cycleDayOf(todayLabel());
    String ago(int n) => cycleDayLabel(now - n);
    expect(await repo.logPeriod(ago(-1)), isFalse);
    expect(await repo.logPeriod(ago(1)), isTrue);
    expect(await repo.logPeriod(ago(0)), isFalse);
    expect((await LocalDb.cycleLogs()).single['date'], ago(1));
  });

  test('nights: one device, its own unit, no other app\'s days', () async {
    final db = await LocalDb.instance;
    Future<void> night(int ago, String? family, double temp,
        {int version = 9999, String? source}) async {
      final date = cycleDayLabel(t - ago);
      await db.insert('metric_series_version', {
        'date': date,
        'algo_version': version,
        'device_family': family,
        'source': source,
      });
      for (final (k, v) in [
        ('skin_temp_adc', temp),
        ('rhr', 55.0),
        ('resp_rate', 14.5),
      ]) {
        await db.insert('metric_series', {'date': date, 'key': k, 'value': v});
      }
    }

    await night(3, 'gen4', 812);
    await night(2, 'gen5', 3391);
    await night(1, 'gen5', 3402);
    var n = await cycleNights(t);
    expect(n[CycleSignal.celsius]!.keys, [t - 2, t - 1]);
    expect(n[CycleSignal.celsius]![t - 1], closeTo(34.02, 1e-9));
    expect(n[CycleSignal.heartRate]!.length, 2);
    expect(n[CycleSignal.breathing]![t - 2], 14.5);

    // A newer day from another app does not change which device is hers.
    await night(-1, null, 0, source: 'import');
    n = await cycleNights(t + 1);
    expect(n[CycleSignal.celsius]!.keys, [t - 2, t - 1]);
    expect(n[CycleSignal.heartRate]!.length, 2);

    await night(0, 'gen4', 820);
    await night(4, 'gen4', 700, version: 1); // another channel back then
    n = await cycleNights(t);
    expect(n[CycleSignal.counts], {t - 3: 812.0, t: 820.0});
    expect(n.containsKey(CycleSignal.celsius), isFalse);
  });

  Future<void> rows(List<Map<String, Object?>> all) async {
    final db = await LocalDb.instance;
    for (final r in all) {
      await db.insert('cycle_log', r);
    }
  }

  Future<List<Object?>> notes() async => [
        for (final r in await LocalDb.cycleLogs())
          if (r['note'] != null) r['note']
      ];

  test('every note survives an edit, a removal and Undo', () async {
    await rows([
      {'date': '2026-12-06', 'kind': 'start', 'note': 'first'},
      {'date': '2026-12-08', 'kind': 'start', 'note': 'second'},
      {'date': '2026-12-10', 'kind': 'end', 'note': 'third'},
    ]);
    final r = await read();
    expect(shown(r), [('2026-12-06', '2026-12-10')]);

    final edited = r.withLog(r.log.endOn(cycleDayOf('2026-12-09'), t));
    await saveCycleRecord(r, edited, null);
    expect(await notes(), ['first', 'second', 'third']);
    expect(shown(await read()), [('2026-12-06', '2026-12-09')]);

    // Moved a day earlier, then taken out, then back.
    final moved = edited.withLog(
        edited.log.start(cycleDayOf('2026-12-05'), edited.view(t)));
    await saveCycleRecord(edited, moved, null);
    expect(await notes(), ['first', 'second', 'third']);
    final gone = moved.withLog(moved.log.copyWith(periods: const []));
    await saveCycleRecord(moved, gone, null);
    expect(shown(await read()), isEmpty);
    await saveCycleRecord(gone, edited, null);
    expect(shown(await read()), [('2026-12-06', '2026-12-09')]);
    final first = (await LocalDb.cycleLogs()).first;
    expect((first['kind'], first['note']), ('start', 'first'));
    expect(await notes(), ['first', 'second', 'third']);
  });

  test('a day logged twice as a start stays a day she bled', () async {
    await rows([
      {'date': '2026-11-08', 'kind': 'start'},
      {'date': '2026-11-14', 'kind': 'start'},
    ]);
    final r = await read(), at = cycleDayOf('2026-11-14');
    expect(r.log.isGuess(at, t), isFalse);
    final moved = r.withLog(r.log.start(cycleDayOf('2026-11-07'), r.view(t)));
    await saveCycleRecord(r, moved, null);
    final back = await read();
    expect(shown(back), [('2026-11-07', '2026-11-14')]);
    expect(back.log.isGuess(at, t), isFalse);
    await saveCycleRecord(back, r, null);
    expect((await read()).log.isGuess(at, t), isFalse);
  });

  test('a profile that cannot be saved leaves no half-logged period', () async {
    await rows([
      {'date': '2026-11-08', 'kind': 'start', 'note': 'mine'},
    ]);
    Map<String, dynamic> profile = {'repro_state': 'none'};
    var fails = true;
    final repo = LocalRepositoryImpl(
        getProfileMap: () => profile,
        saveProfileFields: (x) async => fails
            ? throw StateError('full')
            : profile = {...profile, ...x});
    final date = todayLabel();
    final before = await LocalDb.cycleLogs();
    await expectLater(repo.logPeriod(date), throwsStateError);
    expect(await LocalDb.cycleLogs(), before);
    fails = false;
    expect(await repo.logPeriod(date), isTrue);
    expect((await LocalDb.cycleLogs()).last['date'], date);
    expect(profile['repro_state'], isNot('none'));
  });

  test('a failed save takes back only itself, and nothing after a reset',
      () async {
    await rows([
      {'date': '2026-11-08', 'kind': 'start'},
    ]);
    final start = cycleDayOf('2026-11-08');
    final a = await read();
    final b = a.withLog(a.log.endOn(start + 2, t), homeDoneOn: t);
    final c = b.withLog(b.log.endOn(start + 1, t));
    var gate = Completer<void>();
    final first = expectLater(
        saveCycleRecord(a, b, (_) => gate.future), throwsStateError);
    final second = saveCycleRecord(b, c, null);
    await pumpEventQueue();
    gate.completeError(StateError('full'));
    await first;
    await second;
    expect((await LocalDb.cycleLogs()).single['end_date'], '2026-11-09');

    gate = Completer<void>();
    final wiped = expectLater(
        saveCycleRecord(
            c, c.withLog(c.log.extendTo(start + 3), homeDoneOn: t - 1),
            (_) => gate.future),
        throwsStateError);
    final queued =
        saveCycleRecord(c, c.withLog(c.log.extendTo(start + 4)), null);
    while ((await LocalDb.cycleLogs()).single['end_date'] != '2026-11-11') {
      await pumpEventQueue();
    }
    ResetGate.enter();
    await (await LocalDb.instance).delete('cycle_log');
    ResetGate.leave();
    gate.completeError(StateError('gone'));
    await wiped;
    await queued;
    expect(await LocalDb.cycleLogs(), isEmpty);
  });

  test('a note left without its period does not block that period on import',
      () async {
    final db = await LocalDb.instance;
    await rows([
      {'date': '2026-11-08', 'kind': 'note', 'note': 'mine'},
    ]);
    expect(shown(await read()), isEmpty);
    expect(
        await LocalDb.addCycleLogIfAbsent(db, '2026-11-08', 'start',
            note: 'mine', end: '2026-11-12'),
        ImportRowFate.added);
    expect(shown(await read()), [('2026-11-08', '2026-11-12')]);
    expect(await notes(), ['mine']);
  });
}
