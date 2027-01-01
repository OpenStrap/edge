// "Delete everything" — one rule for every path that persists.
//
// A session captures [ResetGate.generation] when it STARTS and every write it
// makes checks `ResetGate.changedSince` against that, so nothing that began
// before a reset writes after it, even once the gate has lowered again. The
// reset itself ends what it can before it lowers the gate: the primary link,
// the derive pass, the secondary links. A failed lookup aborts it before
// anything is deleted.
//
// The database-level and derive-lock halves run for real. The rest is pinned
// structurally, for the reason `reset_quiesces_ingest_test.dart` gives: the
// paths need a radio or the whole plugin stack, and the failure mode is a new
// path that forgets the check.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/vendor_sleep.dart' show VendorEpoch;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/observation.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';

String _read(String path) => File(path).readAsStringSync();

String _resetBody() {
  final src = _read('lib/state/app_state.dart');
  final at = src.indexOf('Future<String?> resetAllData() async');
  return src.substring(at, src.indexOf('\n  BandHost _newPrimaryBandHost()', at));
}

void main() {
  group('the commit gate checks the writer\'s own generation', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });
    setUp(() async {
      await LocalDb.close();
      LocalDb.dbName = 'reset_generation_rule_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    });
    tearDown(() async {
      ResetGate.resetForTest();
      await LocalDb.close();
    });

    test('a batch from a session that started before a finished reset is '
        'refused, though the gate is down again', () async {
      await LocalDb.instance;
      final startedUnder = ResetGate.generation;
      ResetGate.enter();
      await LocalDb.wipeAll();
      ResetGate.leave();
      expect(ResetGate.active, isFalse);
      await expectLater(
          LocalDb.commitSyncBatch(const [], const [],
              resetGeneration: startedUnder),
          throwsStateError);
      // A session that started after it commits normally.
      await LocalDb.commitSyncBatch(const [], const [],
          resetGeneration: ResetGate.generation);
    });

    test('vendor values and a vendor night are held to the same rule',
        () async {
      await LocalDb.instance;
      final startedUnder = ResetGate.generation;
      ResetGate.enter();
      await LocalDb.wipeAll();
      ResetGate.leave();
      final row = Observation(
        at: DateTime(2026, 10, 4, 12),
        sourceKind: ObservationSource.vendor,
        vendorKey: 'steps',
        value: 100,
        attribution: 'Test',
      );
      await expectLater(
          LocalDb.putObservations([row],
              deviceId: 'w-1', resetGeneration: startedUnder),
          throwsStateError);
      await expectLater(
          LocalDb.putVendorSleepEpochs(
              const [VendorEpoch(1790000000, 1790000600, 'deep')],
              deviceId: 'w-1',
              source: 'test',
              resetGeneration: startedUnder),
          throwsStateError);
      final db = await LocalDb.instance;
      expect(await db.query('observation'), isEmpty);
      expect(await db.query('vendor_sleep_epoch'), isEmpty);
      expect(
          await LocalDb.putObservations([row],
              deviceId: 'w-1', resetGeneration: ResetGate.generation),
          1);
    });
  });

  test('a sensor session hands its generation to every vendor write', () {
    final host = _read('lib/ble/adapters/host.dart');
    for (final call in [
      'LocalDb.putVendorSleepEpochs(',
      'LocalDb.putObservations(',
    ]) {
      final at = host.indexOf(call);
      expect(at, greaterThan(0), reason: call);
      expect(
          host
              .substring(at, host.indexOf(');', at))
              .contains('resetGeneration: _resetGeneration'),
          isTrue,
          reason: call);
    }
  });

  group('the derive lock', () {
    tearDown(() => DerivationEngine.debugRunning = false);

    test('the reset waits for a running pass, then no pass can start',
        () async {
      DerivationEngine.debugRunning = true; // a pass in flight
      expect(
          await DerivationEngine.acquireForReset(
              bound: const Duration(milliseconds: 300)),
          isFalse,
          reason: 'a pass that will not finish is not waited for forever');
      DerivationEngine.debugRunning = false;
      expect(await DerivationEngine.acquireForReset(), isTrue);
      expect(await DerivationEngine().run(const Profile()), 0,
          reason: 'a pass that tries to start during the wipe is skipped');
      DerivationEngine.releaseForReset();
      expect(DerivationEngine().running, isFalse);
    });

    test('resetAllData holds it from before the wipe until the finally', () {
      final body = _resetBody();
      final take = body.indexOf('await DerivationEngine.acquireForReset()');
      final wipe = body.indexOf('LocalDb.wipeAll()');
      final fin = body.indexOf('} finally {');
      final release =
          body.indexOf('DerivationEngine.releaseForReset()', fin);
      final lower = body.indexOf('ResetGate.leave();', fin);
      expect(take, greaterThanOrEqualTo(0));
      expect(take, lessThan(wipe));
      expect(release, greaterThan(fin));
      expect(release, lessThan(lower));
    });

    test('a derive pass that will not finish stops the reset before anything '
        'is touched', () {
      final body = _resetBody();
      final take = body.indexOf('await DerivationEngine.acquireForReset()');
      final thrown = body.indexOf('throw StateError(', take);
      expect(take, greaterThanOrEqualTo(0));
      expect(thrown, greaterThan(take));
      for (final later in [
        'ResetGate.enter();',
        'deleteAutomaticBackups()',
        'telemetryConsent = false;',
        '_stopSecondaryLinksForReset();',
        'LocalDb.wipeAll()',
      ]) {
        expect(thrown, lessThan(body.indexOf(later)), reason: later);
      }
    });
  });

  group('resetAllData', () {
    test('a failed sensor lookup aborts it before anything is deleted', () {
      final src = _read('lib/state/app_state.dart');
      final helper = src.substring(
          src.indexOf('Future<List<String>> _secondaryDeviceIdsForReset()'));
      final helperBody = helper.substring(0, helper.indexOf('\n  }\n'));
      expect(helperBody.contains('rethrow;'), isTrue);
      expect(helperBody.contains('return const []'), isFalse,
          reason: 'an empty list wipes the rows and skips the key deletes');

      final body = _resetBody();
      final ids = body.indexOf('await _secondaryDeviceIdsForReset();');
      for (final destructive in [
        'backup.deleteAutomaticBackups()',
        '_stopSecondaryLinksForReset()',
        'LocalDb.wipeAll()',
      ]) {
        expect(ids, lessThan(body.indexOf(destructive)),
            reason: 'the lookup runs before $destructive');
      }
    });

    test('the primary link ends before the gate lowers, on every exit', () {
      final body = _resetBody();
      final fin = body.indexOf('} finally {');
      final tail = body.substring(fin);
      final disconnect =
          tail.indexOf('if (!primaryEnded) await engine.disconnect();');
      final banks = tail.indexOf('await engine.settleShutdownBanks();');
      final rebuild = tail.indexOf('_bandHost = _newPrimaryBandHost();');
      final lower = tail.indexOf('ResetGate.leave();');
      expect(disconnect, greaterThanOrEqualTo(0),
          reason: 'an exit before signOut must still close the link');
      expect(banks, greaterThan(disconnect));
      expect(rebuild, greaterThan(banks),
          reason: 'the replacement host must never serve the old link');
      expect(lower, greaterThan(rebuild));
      expect(body.indexOf('primaryEnded = true;'),
          greaterThan(body.indexOf('await signOut();')));
    });

    test('an abort before the wipe leaves the generation and the band alone',
        () {
      // Raising the gate moves the generation for good, so every open
      // session would have its commits refused after a reset that deleted
      // nothing. The sensor lookup and derive wait run above it, and above the
      // try whose finally disconnects the band.
      final body = _resetBody();
      final ids = body.indexOf('await _secondaryDeviceIdsForReset();');
      final take = body.indexOf('await DerivationEngine.acquireForReset()');
      final enter = body.indexOf('ResetGate.enter();');
      final tryAt = body.indexOf('    try {', enter);
      final queue = body.indexOf('return backup.withBackupsQuiescedForReset(');
      final storage = body.indexOf(
        '() => withStorageOperation(() => _resetAllDataLocked(secondaryIds))',
        queue,
      );
      expect(ids, greaterThanOrEqualTo(0));
      expect(take, greaterThan(ids));
      expect(enter, greaterThan(take));
      expect(tryAt, greaterThan(enter));
      // Nothing between the start and the gate writes to the store.
      final before = body.substring(0, enter);
      // The third await is the Helio pairing lock the gate is raised in: it
      // only waits for a pairing's persist to finish, it writes nothing.
      // The fourth puts the held import files out of reach, or aborts.
      expect('await '.allMatches(before).length, 4);
      expect(before.contains('await dropHeldNoopImports();'), isTrue);
      expect(before.contains('await HelioStrapLink.exclusive('), isTrue);
      expect(queue, greaterThan(ids));
      expect(storage, greaterThan(queue));
    });

    test('a surface cleanup that throws does not skip signOut', () {
      final body = _resetBody();
      for (final call in [
        'await NotificationService.instance.cancelAll();',
        'await WidgetService.clear();',
      ]) {
        final at = body.indexOf(call);
        expect(at, greaterThanOrEqualTo(0), reason: call);
        final before = body.substring(0, at).trimRight();
        expect(before.endsWith('try {'), isTrue, reason: '$call is not caught');
      }
    });

    test('manual backup status is not written after a reset', () {
      final src = _read('lib/state/app_state.dart');
      final at = src.indexOf('Future<BackupOutcome> runBackupNow() async');
      final body = src.substring(at, src.indexOf('\n  }\n', at));
      final generation = body.indexOf('final resetGeneration = ResetGate.generation;');
      final run = body.indexOf('final outcome = await runBackup();');
      final changed = body.indexOf('ResetGate.changedSince(resetGeneration)');
      final record = body.indexOf('_recordBackupOutcome(outcome);');
      final mark = body.indexOf('_markBackupRun(DateTime.now());');

      expect(generation, greaterThanOrEqualTo(0));
      expect(generation, lessThan(run));
      expect(changed, greaterThan(run));
      expect(changed, lessThan(record));
      expect(changed, lessThan(mark));
    });
  });

  test('every secondary link captures the generation before its first await '
      'and hands it to the host it builds', () {
    for (final f in [
      'ultrahuman',
      'colmi',
      'garmin',
      'pebble',
      'coros',
      'miband',
    ]) {
      final src = _read('lib/ble/${f}_link.dart');
      final sync = src.indexOf(RegExp(r'Future<bool> _sync\([^)]*\) async \{'));
      expect(sync, greaterThanOrEqualTo(0), reason: f);
      final firstAwait = src.indexOf('await ', sync);
      final cap = src.indexOf('final resetGen = ResetGate.generation;', sync);
      expect(cap, greaterThan(sync), reason: f);
      expect(cap, lessThan(firstAwait), reason: '$f reads it after an await');
      expect(
          src.contains(
              'if (_deviceId != deviceId || ResetGate.changedSince(resetGen))'),
          isTrue,
          reason: '$f: a sync parked on the slot must see the reset');
      expect(src.contains('resetGeneration: resetGen'), isTrue,
          reason: '$f builds its host without the session\'s generation');
    }
    for (final f in ['hrs', 'polar_pmd']) {
      final src = _read('lib/ble/${f}_link.dart');
      expect(src.contains('resetGeneration: resetGen,'), isTrue, reason: f);
    }
  });

  test('every BandHost commit carries the host\'s generation into the gate',
      () {
    final host = _read('lib/ble/adapters/host.dart');
    var at = host.indexOf('LocalDb.commitSyncBatch(');
    var n = 0;
    while (at >= 0) {
      final end = host.indexOf(');', at);
      expect(host.substring(at, end).contains('resetGeneration: _resetGeneration'),
          isTrue,
          reason: 'commit at offset $at');
      n++;
      at = host.indexOf('LocalDb.commitSyncBatch(', at + 1);
    }
    expect(n, 3);
  });

  test('a forget during the key read stops a keyed sync from connecting', () {
    for (final (f, forget) in [
      ('miband', 'static Future<bool> forgetBand(String id) async {'),
      ('oura', 'static Future<bool> forgetRing(String id) async {'),
      ('colmi', 'static Future<bool> forgetRing(String id) async {'),
      ('coros', 'static Future<bool> forget(String id) async {'),
      ('garmin', 'static Future<bool> forget(String id) async {'),
      ('pebble', 'static Future<bool> forgetPebble(String id) async {'),
      ('ultrahuman', 'static Future<bool> forgetRing(String id) async {'),
    ]) {
      final src = _read('lib/ble/${f}_link.dart');
      final fg = src.indexOf(forget);
      final bump = src.indexOf('instance._forgets++;', fg);
      expect(bump, greaterThan(fg), reason: f);
      expect(bump, lessThan(src.indexOf('await ', fg)),
          reason: '$f bumps the count after an await');
      final sync = src.indexOf(RegExp(r'Future<bool> _sync\([^)]*\) async \{'));
      final cap = src.indexOf('final forgets = _forgets;', sync);
      expect(cap, greaterThan(sync), reason: f);
      expect(cap, lessThan(src.indexOf('await ', sync)), reason: f);
      final slot = src.indexOf('withSecondaryLinkSlot(', sync);
      // Oura re-reads its key/cursor first and folds this into a wider guard,
      // so match the comparison, not the exact `if` line.
      final check = src.indexOf('_forgets != forgets', slot);
      expect(check, greaterThan(slot), reason: f);
      expect(check, lessThan(src.indexOf('.connect(', slot)), reason: f);
    }
  });

  test('a rejected Ultrahuman cursor write fails the sync', () {
    final src = _read('lib/ble/ultrahuman_link.dart');
    final w = src.indexOf('void _writeCursor(int index) {');
    final body = src.substring(w, src.indexOf('\n  }\n', w));
    expect(body.contains('_drainFailed = true;'), isTrue);
    expect(
        src.contains('!(host?.sessionFailed ?? false) &&\n'
            '            !ResetGate.changedSince(resetGen);'),
        isTrue);
  });

  test('a sync that did not save everything does not report success', () {
    for (final (f, result) in [
      ('garmin', 'return !lastSyncRefused && !host.sessionFailed;'),
      ('miband', 'return lastSyncFailure == null && !host.sessionFailed;'),
      ('pebble',
          'return lastSyncHeard && !lastSyncWriteRefused && !host.sessionFailed;'),
      ('colmi', 'return !lastSyncUnanswered && !host.sessionFailed;'),
      ('coros', 'return !host.sessionFailed;'),
      ('session', 'return !host.sessionFailed;'),
    ]) {
      expect(_read('lib/ble/${f}_link.dart').contains(result), isTrue,
          reason: f);
    }
  });

  test('a SessionLink session stopped while it ran does not report success',
      () {
    final src = _read('lib/ble/session_link.dart');
    final run = src.indexOf('await h.run(link)');
    final ret = src.indexOf('return !host.sessionFailed;', run);
    final window = src.substring(run, ret);
    expect(window.contains('if (stopped()) return false;'), isTrue,
        reason: 'a forget during the run would fire the done-hook');
  });

  test('the headless drain checks the generation it started under', () {
    final bg = _read('lib/sync/background_sync.dart');
    expect(bg.contains('bool stale() => ResetGate.changedSince(resetGen);'),
        isTrue);
    expect(bg.contains('resetGeneration: resetGen,'), isTrue,
        reason: 'its host');
    final run = bg.substring(bg.indexOf('Future<bool> runHeadlessSync('));
    final derive = run.indexOf('await DerivationEngine(');
    final check = run.lastIndexOf('if (ResetGate.changedSince(runGen))', derive);
    expect(check, greaterThanOrEqualTo(0),
        reason: 'no derive over a store a reset emptied mid-drain');
  });

  test('a workout\'s route is never written after a reset', () {
    final wc = _read('lib/state/workout_controller.dart');
    final at = wc.indexOf('final tracker = RouteTracker(');
    final sink = wc.substring(at, wc.indexOf('LocalDb.appendRoutePoints', at));
    expect(sink.contains('ResetGate.changedSince(resetGen)'), isTrue);
  });
}
