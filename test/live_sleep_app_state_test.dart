// The live "going to bed" / "I'm awake" taps write the existing manual
// sleep_override row, before the band has synced anything.

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/compute/derivation_engine.dart' show kAlgoVersion;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/health/health_nap_export.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/live_sleep_policy.dart';
import 'package:openstrap_edge/state/prefs.dart';

/// Answers every day with the one detected night it holds.
class _NightRepo extends LocalRepository {
  _NightRepo(this.onset, this.wake);
  final DateTime onset, wake;
  @override
  Future<Map<String, dynamic>> getDaySleep(String date) async => {
        'has_sleep': true,
        'onset_ts': onset.millisecondsSinceEpoch ~/ 1000,
        'wake_ts': wake.millisecondsSinceEpoch ~/ 1000,
      };
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_live_sleep_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    await (await LocalDb.instance).delete('sleep_override');
  });

  final bed = DateTime(2026, 12, 4, 23, 0);
  final wake = DateTime(2026, 12, 5, 7, 0);

  test('wake tap with no recordings stores the manual row, unapplied',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await app.startSleepLive(bed);
    expect(app.sleepLiveStart, bed.millisecondsSinceEpoch ~/ 1000);

    final r = await app.endSleepLive(wake);
    expect(r?.dayId, dayLabelOf(wake));
    expect(app.sleepLiveStart, isNull);
    final row = await LocalDb.getSleepOverride('2026-12-05');
    expect(row?['source'], 'manual');
    expect(row?['onset_ts'], bed.millisecondsSinceEpoch ~/ 1000);
    expect(row?['offset_ts'], wake.millisecondsSinceEpoch ~/ 1000);
    // the set the next derive pass force-includes
    expect(await LocalDb.sleepOverrideDays(), contains('2026-12-05'));
  });

  test('an afternoon tap is a nap and leaves the night alone', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    addTearDown(() async {
      final db = await LocalDb.instance;
      await db.delete('sleep_nap');
      await db.delete('day_result');
    });
    await app.startSleepLive(bed);
    await app.endSleepLive(wake);

    final lie = DateTime(2026, 12, 5, 14), up = DateTime(2026, 12, 5, 14, 40);
    await app.startSleepLive(lie);
    final r = await app.endSleepLive(up);
    expect(r?.nap, isTrue);
    expect(app.sleepLiveStart, isNull);
    final night = await LocalDb.getSleepOverride('2026-12-05');
    expect(night?['onset_ts'], bed.millisecondsSinceEpoch ~/ 1000);
    expect(night?['offset_ts'], wake.millisecondsSinceEpoch ~/ 1000);
    final naps = await LocalDb.napEdits('2026-12-05');
    expect(naps.single['start_ts'], lie.millisecondsSinceEpoch ~/ 1000);
    expect(naps.single['end_ts'], up.millisecondsSinceEpoch ~/ 1000);
  });

  test('a nap over one the user confirmed is refused and stays pending',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    addTearDown(
        () async => (await LocalDb.instance).delete('sleep_nap'));
    int sec(int h, int m) =>
        DateTime(2026, 12, 5, h, m).millisecondsSinceEpoch ~/ 1000;
    await LocalDb.putNapEdit(
        dayId: '2026-12-05',
        startTs: sec(14, 5),
        endTs: sec(14, 30),
        source: 'confirmed');
    await app.startSleepLive(DateTime(2026, 12, 5, 14));
    final r = await app.endSleepLive(DateTime(2026, 12, 5, 14, 40));
    expect(r?.verdict, LiveSleepVerdict.napOverlap);
    expect(app.sleepLiveStart, sec(14, 0));
    expect(await LocalDb.napEdits('2026-12-05'), hasLength(1));
  });

  test('a nap over a night stored meanwhile is refused and stays pending',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    int sec(int h, int m) =>
        DateTime(2026, 12, 5, h, m).millisecondsSinceEpoch ~/ 1000;
    await app.startSleepLive(DateTime(2026, 12, 5, 14));
    // Hold the nap back until the night is in.
    final night = Completer<void>();
    final held = HealthNapExporter.shared.synchronized(() => night.future);
    final wakeTap = app.endSleepLive(DateTime(2026, 12, 5, 14, 40));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await LocalDb.putSleepOverride(
        dayId: '2026-12-05',
        onsetTs: sec(13, 0),
        offsetTs: sec(14, 20),
        source: 'manual');
    night.complete();
    await held;
    expect((await wakeTap)?.verdict, LiveSleepVerdict.nightOverlap);
    expect(app.sleepLiveStart, sec(14, 0));
    expect(await LocalDb.napEdits('2026-12-05'), isEmpty);
  });

  test('a second start keeps the first; wake before start writes nothing',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await app.startSleepLive(bed);
    await app.startSleepLive(wake);
    expect(app.sleepLiveStart, bed.millisecondsSinceEpoch ~/ 1000);
    expect(await app.endSleepLive(bed.subtract(const Duration(hours: 1))),
        isNotNull);
    expect(await LocalDb.sleepOverrideDays(), isEmpty);
    expect(app.sleepLiveStart, isNotNull);
  });

  test('over 16 h is not written and the start stays pending', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await app.startSleepLive(bed);
    await app.endSleepLive(bed.add(const Duration(hours: 20)));
    expect(await LocalDb.sleepOverrideDays(), isEmpty);
    expect(app.sleepLiveStart, isNotNull);
    app.cancelSleepLive();
    expect(app.sleepLiveStart, isNull);
  });

  test('the default write still refuses a day with no recordings', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await expectLater(app.setSleepOverride('2026-12-05', bed, wake),
        throwsA(isA<SleepCorrectionUnavailable>()));
    await app.setSleepOverride('2026-12-05', bed, wake,
        requireSubstrate: false);
    expect(await LocalDb.sleepOverrideDays(), contains('2026-12-05'));
  });

  test('a pruned day is refused even without the substrate requirement',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final cut = DateTime(2026, 12, 10).millisecondsSinceEpoch ~/ 1000;
    await LocalDb.setCursor('decoded_pruned_before', '$cut');
    addTearDown(() async => (await LocalDb.instance).delete('sync_cursor',
        where: 'name = ?', whereArgs: ['decoded_pruned_before']));
    await expectLater(
        app.setSleepOverride('2026-12-05', bed, wake, requireSubstrate: false),
        throwsA(isA<SleepCorrectionUnavailable>()));
  });

  test('a newer bedtime recorded during the write is not cleared', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await app.startSleepLive(bed);
    final pending = app.endSleepLive(wake);
    // the write is in flight; another screen replaces the start
    Prefs.setInt(AppState.kSleepLiveStartPref,
        wake.millisecondsSinceEpoch ~/ 1000 + 3600);
    await pending;
    expect(app.sleepLiveStart, wake.millisecondsSinceEpoch ~/ 1000 + 3600);
  });

  test('a start whose night is already saved is dropped, a fresh one kept',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await app.setSleepOverride('2026-12-05', bed, wake,
        requireSubstrate: false);
    // the process died before the clear
    Prefs.setInt(AppState.kSleepLiveStartPref, bed.millisecondsSinceEpoch ~/ 1000);
    await app.dropCommittedSleepLive();
    expect(app.sleepLiveStart, isNull);
    await app.startSleepLive(wake);
    await app.dropCommittedSleepLive();
    expect(app.sleepLiveStart, wake.millisecondsSinceEpoch ~/ 1000);
  });

  test('a stretch too long for a nap after a detected night asks and writes nothing', () async {
    final app = AppState.forTesting()..repo = _NightRepo(bed, wake);
    addTearDown(app.dispose);
    await app.startSleepLive(DateTime(2026, 12, 5, 14));
    final r = await app.endSleepLive(DateTime(2026, 12, 5, 18));
    expect(r?.verdict, LiveSleepVerdict.dayHasNight);
    expect(r?.savedOnsetSec, bed.millisecondsSinceEpoch ~/ 1000);
    expect(r?.savedWakeSec, wake.millisecondsSinceEpoch ~/ 1000);
    expect(await LocalDb.sleepOverrideDays(), isEmpty);
    expect(app.sleepLiveStart, isNotNull);
  });

  test('the previous night served for an underived day does not ask', () async {
    final app = AppState.forTesting()
      ..repo = _NightRepo(DateTime(2026, 12, 3, 23), DateTime(2026, 12, 4, 7));
    addTearDown(app.dispose);
    await app.startSleepLive(bed);
    expect((await app.endSleepLive(wake))?.verdict, LiveSleepVerdict.ok);
    expect(await LocalDb.sleepOverrideDays(), contains('2026-12-05'));
  });

  test('the second half of a split night replaces the first only when told to',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final up = DateTime(2026, 12, 5, 3), back = DateTime(2026, 12, 5, 3, 30);
    await app.setSleepOverride('2026-12-05', bed, up, requireSubstrate: false);
    await app.startSleepLive(back);
    expect((await app.endSleepLive(wake))?.verdict,
        LiveSleepVerdict.dayHasNight);
    var row = await LocalDb.getSleepOverride('2026-12-05');
    expect(row?['offset_ts'], up.millisecondsSinceEpoch ~/ 1000);

    int sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
    // Agreed to another night than the one now saved: asks again.
    expect((await app.endSleepLive(wake, (sec(bed), sec(up) - 60)))?.verdict,
        LiveSleepVerdict.dayHasNight);
    expect((await app.endSleepLive(wake, (sec(bed), sec(up))))?.verdict,
        LiveSleepVerdict.ok);
    row = await LocalDb.getSleepOverride('2026-12-05');
    expect(row?['onset_ts'], back.millisecondsSinceEpoch ~/ 1000);
    expect(app.sleepLiveStart, isNull);
  });

  test('a stretch overlapping the saved night corrects it without asking',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await app.setSleepOverride('2026-12-05', bed, wake,
        requireSubstrate: false);
    final later = bed.add(const Duration(minutes: 30));
    await app.startSleepLive(later);
    expect((await app.endSleepLive(wake))?.verdict, LiveSleepVerdict.ok);
    final row = await LocalDb.getSleepOverride('2026-12-05');
    expect(row?['onset_ts'], later.millisecondsSinceEpoch ~/ 1000);
  });

  test('a night over a logged nap is refused and stays pending', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    addTearDown(() async => (await LocalDb.instance).delete('sleep_nap'));
    int sec(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;
    // On the day the night started, not the day it is filed under.
    await LocalDb.putNapEdit(
        dayId: '2026-12-04',
        startTs: sec(DateTime(2026, 12, 4, 23, 10)),
        endTs: sec(DateTime(2026, 12, 4, 23, 40)),
        source: 'manual');
    await app.startSleepLive(bed);
    final r = await app.endSleepLive(wake);
    expect(r?.verdict, LiveSleepVerdict.napOverlap);
    expect(app.sleepLiveStart, sec(bed));
    expect(await LocalDb.getSleepOverride('2026-12-05'), isNull);
  });

  test('a corrected night over a logged nap is refused', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    addTearDown(() async => (await LocalDb.instance).delete('sleep_nap'));
    int sec(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;
    await LocalDb.putNapEdit(
        dayId: '2026-12-04',
        startTs: sec(DateTime(2026, 12, 4, 23, 10)),
        endTs: sec(DateTime(2026, 12, 4, 23, 40)),
        source: 'manual');
    await expectLater(
        app.setSleepOverride('2026-12-05', bed, wake, requireSubstrate: false),
        throwsA(isA<SleepCorrectionUnavailable>()
            .having((e) => e.napOverlap, 'napOverlap', isTrue)));
    expect(await LocalDb.getSleepOverride('2026-12-05'), isNull);
  });

  group('sleep corrections over confirmed naps (#1496)', () {
    const day = '2026-12-05';
    final onset = DateTime(2026, 12, 5, 1);
    int sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
    late AppState app;

    setUp(() {
      app = AppState.forTesting();
      addTearDown(app.dispose);
      addTearDown(() async => (await LocalDb.instance).delete('sleep_nap'));
    });

    Future<void> nap(int start, int end, {bool auto = true}) async {
      await (await LocalDb.instance).insert('sleep_nap', {
        'day_id': day,
        'start_ts': sec(onset) + start * 60,
        'end_ts': sec(onset) + end * 60,
        'source': 'confirmed',
        'created_at': sec(onset) + end * 60,
        'payload_json': auto
            ? '{"source":"confirmed","auto_logged":true}'
            : '{"source":"confirmed"}',
      });
    }

    Future<bool> save(DateTime end) =>
        app.setSleepOverride(day, onset, end, requireSubstrate: false);

    final conflict = throwsA(isA<SleepCorrectionUnavailable>()
        .having((e) => e.napOverlap, 'napOverlap', isTrue));

    test('absorbed automatic naps allow unchanged, shorter and longer nights',
        () async {
      await nap(15, 60);
      await nap(75, 120);
      for (final hour in [5, 4, 6]) {
        final end = DateTime(2026, 12, 5, hour);
        await save(end);
        expect((await LocalDb.getSleepOverride(day))?['offset_ts'], sec(end));
      }
      expect(await LocalDb.napEdits(day), hasLength(2));
    });

    test('an automatic nap must be at least half covered', () async {
      await nap(180, 240);
      final halfway = DateTime(2026, 12, 5, 4, 30);
      await expectLater(save(halfway.subtract(const Duration(seconds: 1))), conflict);
      expect(await LocalDb.getSleepOverride(day), isNull);
      await save(halfway);
      expect((await LocalDb.getSleepOverride(day))?['offset_ts'], sec(halfway));
    });

    test('Put it back protects an auto-logged nap from a sleep correction',
        () async {
      await nap(15, 60);
      final start = sec(onset) + 15 * 60;
      await LocalDb.putNapEdit(
        dayId: day,
        startTs: start,
        endTs: sec(onset) + 60 * 60,
        source: 'rejected',
      );
      expect((await LocalDb.napEdits(day)).single['source'], 'rejected');

      await LocalDb.deleteNapEdit(day, start);
      expect((await LocalDb.napEdits(day)).single['source'], 'confirmed');
      await expectLater(save(wake), conflict);
      expect(await LocalDb.getSleepOverride(day), isNull);
    });

    test('a tapped confirmation still blocks after an absorbed nap', () async {
      await nap(15, 60);
      await nap(75, 120, auto: false);
      await expectLater(save(wake), conflict);
      expect(await LocalDb.getSleepOverride(day), isNull);
    });
  });

  test('a start already saved as a confirmed nap is dropped', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    addTearDown(() async {
      final db = await LocalDb.instance;
      await db.delete('sleep_nap');
      await db.delete('day_result');
    });
    final lie = DateTime(2026, 12, 5, 14).millisecondsSinceEpoch ~/ 1000;
    await LocalDb.putNapEdit(
        dayId: '2026-12-05',
        startTs: lie,
        endTs: lie + 3600,
        source: 'confirmed');
    Prefs.setInt(AppState.kSleepLiveStartPref, lie);
    await app.dropCommittedSleepLive();
    expect(app.sleepLiveStart, isNull);
  });

  test('exactly 10 minutes is saved', () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await app.startSleepLive(bed);
    final r = await app.endSleepLive(bed.add(const Duration(minutes: 10)));
    expect(r?.verdict, LiveSleepVerdict.ok);
    expect(await LocalDb.sleepOverrideDays(), isNotEmpty);
    expect(app.sleepLiveStart, isNull);
  });

  test('a no-recordings day whose stored night the prune cut into is refused',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final db = await LocalDb.instance;
    await db.insert('day_result', {
      'day_id': '2026-12-05',
      'algo_version': kAlgoVersion,
      'rhr': 55.0,
      'payload_json': '{}',
      'computed_at': 1,
    });
    // cut at midnight starting the wake day: the day is not pruned whole, but
    // the typed bedtime (the evening before) is behind the cut
    final cut = DateTime(2026, 12, 5).millisecondsSinceEpoch ~/ 1000;
    await LocalDb.setCursor('decoded_pruned_before', '$cut');
    addTearDown(() async {
      await db.delete('day_result');
      await db.delete('sync_cursor',
          where: 'name = ?', whereArgs: ['decoded_pruned_before']);
    });
    await expectLater(
        app.setSleepOverride('2026-12-05', bed, wake, requireSubstrate: false),
        throwsA(isA<SleepCorrectionUnavailable>()
            .having((e) => e.eveningPruned, 'eveningPruned', true)));
    expect(await LocalDb.sleepOverrideDays(), isEmpty);
  });
}
