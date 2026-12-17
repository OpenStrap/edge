import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A stand-in for the platform health store, driven over the `health` plugin's
/// own method channel — the only seam `HealthExporter` reaches the store
/// through. Records every call so a test can assert what the exporter did
/// AFTER a delete came back false, which is the whole point: the bug was that
/// it wrote anyway.
class _FakeHealthStore {
  _FakeHealthStore({required this.deleteResult, this.deleteThrows = false});

  /// What `delete` answers. On Health Connect a `false` here means the delete
  /// genuinely failed and whatever we wrote before is STILL in the store.
  final bool deleteResult;
  final bool deleteThrows;

  final calls = <String>[];

  static const _channel = MethodChannel('flutter_health');

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          calls.add(call.method);
          switch (call.method) {
            case 'delete':
              if (deleteThrows) {
                throw PlatformException(code: 'delete-failed');
              }
              return deleteResult;
            case 'writeWorkoutData':
              return true;
            default:
              return null;
          }
        });
  }

  void remove() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  }
}

Map<String, Object?> _session() {
  final start = DateTime(2026, 8, 26, 18, 30);
  final end = DateTime(2026, 8, 26, 19, 15);
  return {
    'status': 'done',
    'type': 'run',
    'start_ts': start.millisecondsSinceEpoch ~/ 1000,
    'end_ts': end.millisecondsSinceEpoch ~/ 1000,
    'calories': 412,
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('healthDeleteClearedRange', () {
    // The fact the whole gate hinges on, pinned so a future reader does not
    // "simplify" it back to a bare `deleted`. Verified against the plugin
    // sources in health 12.2.1 and Apple's own docs:
    //
    //   * HealthPlugin.kt `deleteData` -> deleteRecords over a time range,
    //     `result.success(true)` unless it threw. Zero matches is a success.
    //   * SwiftHealthPlugin.swift `delete` -> HKSampleQuery scoped to
    //     HKSource.default(), then HKHealthStore.delete(samples) with whatever
    //     came back — including an EMPTY array, which Apple documents as
    //     "Deleting an empty array fails with an errorInvalidArgument error".
    //
    // So on Apple a false delete is what every first export sees, and gating
    // the write on it would mean no workout ever reaches HealthKit at all.
    test('Health Connect false is a genuine failure', () {
      expect(healthDeleteClearedRange(deleted: false, ios: false), isFalse);
      expect(healthDeleteClearedRange(deleted: true, ios: false), isTrue);
    });

    test('HealthKit false is the documented empty-range answer', () {
      expect(healthDeleteClearedRange(deleted: false, ios: true), isTrue);
      expect(healthDeleteClearedRange(deleted: true, ios: true), isTrue);
    });
  });

  group('exportWorkout delete-then-write', () {
    // These exercise the Health-Connect reading of `delete`. Pinned, not left
    // to the host: on a Mac the host VM is macOS, `isApple` was true, and the
    // first test failed there while passing in CI (Linux).
    late _FakeHealthStore store;

    tearDown(() => store.remove());

    test('a failed delete does not write a duplicate on top of it', () async {
      store = _FakeHealthStore(deleteResult: false)..install();

      final ok = await HealthExporter(isApple: false).exportWorkout(_session());

      expect(ok, isFalse, reason: 'the caller must retry this workout');
      expect(store.calls, contains('delete'));
      expect(
        store.calls,
        isNot(contains('writeWorkoutData')),
        reason:
            'the previously exported copy survived the delete, so writing '
            'would leave two of this workout in the store — and the false '
            'return drives a retry that would write a third',
      );
    });

    test('a thrown delete does not write either', () async {
      store = _FakeHealthStore(deleteResult: true, deleteThrows: true)
        ..install();

      final ok = await HealthExporter(isApple: false).exportWorkout(_session());

      expect(ok, isFalse);
      expect(store.calls, isNot(contains('writeWorkoutData')));
    });

    test('a successful delete still writes', () async {
      store = _FakeHealthStore(deleteResult: true)..install();

      final ok = await HealthExporter(isApple: false).exportWorkout(_session());

      expect(ok, isTrue);
      expect(store.calls, containsAllInOrder(['delete', 'writeWorkoutData']));
    });

    test(
        'a reconciled orphan (end_ts_fabricated) is never written, even '
        'though it looks like any other finished row', () async {
      store = _FakeHealthStore(deleteResult: true)..install();

      final ok = await HealthExporter(isApple: false).exportWorkout({
        ..._session(),
        'end_ts_fabricated': 1,
      });

      expect(ok, isFalse);
      expect(store.calls, isNot(contains('writeWorkoutData')),
          reason: 'end_ts here is reconcile-time, not a measurement — this '
              'must never reach Health, on the periodic export path either');
      expect(store.calls, isNot(contains('delete')),
          reason: 'a real, previously-exported workout could still be '
              'sitting in this window — deleting it here, only to then '
              'refuse to write the replacement, would erase it for nothing');
    });
  });

  group('private sessions', () {
    late _FakeHealthStore store;

    tearDown(() => store.remove());

    test('a private session clears its window and is never written', () async {
      store = _FakeHealthStore(deleteResult: true)..install();

      await HealthExporter(isApple: false).exportWorkout({..._session(), 'private': 1});

      expect(store.calls, contains('delete'),
          reason: 'the stop-time export wrote it before the flag landed');
      expect(store.calls, isNot(contains('writeWorkoutData')));
    });
  });

  group('sessions scored from an imported workout', () {
    // The import's original is already in the health store; the day export
    // writing the scored copy as well listed the workout twice.
    late _FakeHealthStore store;

    tearDown(() => store.remove());

    test('are never written to the health store', () async {
      store = _FakeHealthStore(deleteResult: true)..install();

      final ok = await HealthExporter(isApple: false).exportWorkout(
          {..._session(), 'source': kScoredImportSessionSource});

      expect(ok, isFalse);
      expect(store.calls, isNot(contains('writeWorkoutData')));
      expect(store.calls, isNot(contains('delete')));
    });

    test('an ordinary manual session still is', () async {
      store = _FakeHealthStore(deleteResult: true)..install();

      final ok = await HealthExporter(isApple: false)
          .exportWorkout({..._session(), 'source': 'manual'});

      expect(ok, isTrue);
      expect(store.calls, contains('writeWorkoutData'));
    });
  });

  group('deleteWorkoutWindow (retime cleanup)', () {
    // setWorkoutWindow only has the OLD [start,end] before it overwrites the
    // row — this is what it calls to clear that range so a narrowed/moved
    // retime doesn't leave the previous Health sample stranded outside the
    // new window (which is all `exportWorkoutId`'s own delete ever reaches).
    late _FakeHealthStore store;

    tearDown(() => store.remove());

    test('clears the old window when health sync is on', () async {
      SharedPreferences.setMockInitialValues({'health_sync': true});
      store = _FakeHealthStore(deleteResult: true)..install();

      final oldStart = DateTime(2026, 8, 26, 18, 30);
      final oldEnd = DateTime(2026, 8, 26, 19, 15);
      await HealthExporter.deleteWorkoutWindow(
        oldStart.millisecondsSinceEpoch ~/ 1000,
        oldEnd.millisecondsSinceEpoch ~/ 1000,
      );

      expect(store.calls, contains('delete'));
      expect(store.calls, isNot(contains('writeWorkoutData')));
    });

    test('no-ops when health sync is off', () async {
      SharedPreferences.setMockInitialValues({'health_sync': false});
      store = _FakeHealthStore(deleteResult: true)..install();

      await HealthExporter.deleteWorkoutWindow(0, 100);

      expect(store.calls, isEmpty);
    });

    test('retimeWorkout keeps the lock from the delete through the write',
        () async {
      SharedPreferences.setMockInitialValues({'health_sync': true});
      store = _FakeHealthStore(deleteResult: true)..install();
      final order = <String>[];

      final inWrite = Completer<void>();
      final retime = HealthExporter.retimeWorkout<int>(0, 100, () async {
        order.add('write-start');
        inWrite.complete();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        order.add('write-end');
        return 1;
      });
      // an export queued once the retime holds the lock (delete done, row not
      // yet written) must wait for the row write
      await inWrite.future;
      final queued = HealthExporter.shared
          .debugRunLocked(() async => order.add('queued-export'));
      await Future.wait([retime, queued]);

      expect(store.calls, contains('delete'));
      expect(order, ['write-start', 'write-end', 'queued-export']);
    });

    test('retimeWorkout still writes when health sync is off', () async {
      SharedPreferences.setMockInitialValues({'health_sync': false});
      store = _FakeHealthStore(deleteResult: true)..install();

      final r = await HealthExporter.retimeWorkout<int>(0, 100, () async => 7);

      expect(r, 7);
      expect(store.calls, isEmpty);
    });
  });

  group('exportWorkoutId reads the row under the lock (#1174 review)', () {
    // Confirm fires exportWorkoutId without awaiting it, so it can sit behind
    // another export holding the workout lock while the user retimes the
    // session. Whatever it writes must be the row as it is when it gets the
    // lock, never a snapshot taken before it queued.
    late _FakeHealthStore store;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await LocalDb.close();
      LocalDb.dbName = 'health_export_id_lock_test.db';
      await databaseFactory.deleteDatabase(
          p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    });
    tearDown(() async {
      store.remove();
      await LocalDb.close();
      await databaseFactory.deleteDatabase(
          p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    });

    test('a retime that lands while it waits is what gets exported', () async {
      SharedPreferences.setMockInitialValues({'health_sync': true});
      final written = <Object?>[];
      store = _FakeHealthStore(deleteResult: true)..install();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('flutter_health'),
              (call) async {
        store.calls.add(call.method);
        if (call.method == 'writeWorkoutData') {
          written.add((call.arguments as Map)['startTime']);
        }
        return true;
      });
      final old = _session();
      await LocalDb.putSession(
          {...old, 'id': 's1', 'source': 'manual', 'created_at': 1});

      final held = Completer<void>();
      final holder = HealthExporter.shared.debugRunLocked(() => held.future);
      final export = HealthExporter.exportWorkoutId('s1');
      await pumpEventQueue();
      final newStart = (old['start_ts'] as int) + 600;
      await LocalDb.putSession({
        ...old,
        'id': 's1',
        'source': 'manual',
        'created_at': 1,
        'start_ts': newStart,
      });
      held.complete();
      await holder;

      expect(await export, isTrue);
      expect(written, [newStart * 1000]);
    });
  });
}
