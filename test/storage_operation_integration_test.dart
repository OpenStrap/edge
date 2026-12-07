import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/disk_space.dart';
import 'package:openstrap_edge/data/storage_operation.dart';
import 'package:openstrap_edge/import/import_container.dart';
import 'package:openstrap_edge/import/noop_import.dart';
import 'package:openstrap_edge/import/whoop_import.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late String livePath;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('storage_operation_test_');
    await LocalDb.close();
    LocalDb.dbName = '${p.basename(tmp.path)}.db';
    livePath = p.join(await getDatabasesPath(), LocalDb.dbName);
    await LocalDb.instance;
    debugFreeDiskBytes = () async => 12 << 30;
  });

  tearDown(() async {
    debugFreeDiskBytes = null;
    DerivationEngine.debugRunning = false;
    ResetGate.resetForTest();
    await LocalDb.close();
    await deleteDatabase(livePath);
    await tmp.delete(recursive: true);
  });

  Future<File> backup() async {
    final source = File('${tmp.path}/source.sqlite');
    final db = await openDatabase(source.path, singleInstance: false);
    await db.execute(
      'CREATE TABLE metric_series '
      '(date TEXT, key TEXT, value REAL, PRIMARY KEY(date, key))',
    );
    await db.insert('metric_series', {
      'date': '2026-10-10',
      'key': 'rhr',
      'value': 51.0,
    });
    await db.close();
    return File(
      '${tmp.path}/backup.db.gz',
    ).writeAsBytes(gzip.encode(await source.readAsBytes()));
  }

  Future<Object?> importQueuedAfterReset(Future<Object?> Function() start) async {
    final blockerEntered = Completer<void>();
    final releaseBlocker = Completer<void>();
    final blocker = withStorageOperation(() async {
      blockerEntered.complete();
      await releaseBlocker.future;
    });
    await blockerEntered.future;

    final reset = withStorageOperation(() async {
      final acquired = await DerivationEngine.acquireForReset(
        bound: const Duration(seconds: 2),
      );
      expect(acquired, isTrue);
      ResetGate.enter();
      try {
        await LocalDb.wipeAll();
      } finally {
        ResetGate.leave();
        DerivationEngine.releaseForReset();
      }
    });
    Object? error;
    final observed = start().then<void>(
      (_) {},
      onError: (Object value) {
        error = value;
      },
    );

    releaseBlocker.complete();
    await Future.wait([blocker, reset, observed])
        .timeout(const Duration(seconds: 5));
    return error;
  }

  test(
    'restore holds storage through merge and temporary-file cleanup',
    () async {
      final source = await backup();
      final scratch = await Directory('${tmp.path}/scratch').create();
      final secondOutput = await Directory('${tmp.path}/second').create();
      final cleanupStarted = Completer<void>();
      final releaseCleanup = Completer<void>();
      var queries = 0;
      debugFreeDiskBytes = () async {
        queries++;
        return 12 << 30;
      };
      final restore = IOOverrides.runZoned(
        () => LocalDb.importFromDbFile(source.path),
        getSystemTempDirectory: () =>
            _CleanupRoot(scratch, cleanupStarted, releaseCleanup),
      );
      await cleanupStarted.future.timeout(const Duration(seconds: 15));
      final second = inflateGzip(source.path, secondOutput);
      var compactionQueried = false;
      var cleanupFinishedBeforeCompaction = false;
      final compact = DerivationEngine().compactStorage(
        freeDiskBytes: () async {
          compactionQueried = true;
          cleanupFinishedBeforeCompaction = scratch.listSync().isEmpty;
          return 12 << 30;
        },
      );
      try {
        final db = await LocalDb.instance;
        expect(
          (await db.query(
            'metric_series',
            where: 'date = ? AND key = ?',
            whereArgs: ['2026-10-10', 'rhr'],
          )).single['value'],
          51.0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(queries, 1);
        expect(compactionQueried, isFalse);
        expect(scratch.listSync(), isNotEmpty);
        expect(
          await DerivationEngine.ifIdle(false, () async => true),
          isTrue,
          reason: 'a queued compaction must not hold the derive latch',
        );
        expect(
          await DerivationEngine.ifIdle(-2, () => LocalDb.vacuumIfBloated()),
          -1,
          reason: 'automatic VACUUM must defer without waiting on storage',
        );
      } finally {
        releaseCleanup.complete();
        await Future.wait<Object?>([restore, second, compact]);
      }
      expect(compactionQueried, isTrue);
      expect(cleanupFinishedBeforeCompaction, isTrue);
      expect((await compact).vacuumed, isTrue);
      expect(queries, 2);
      expect(scratch.listSync(), isEmpty);
      expect(await source.exists(), isTrue);
    },
  );

  test('extraction cannot sample capacity during a compaction', () async {
    final source = await backup();
    final output = await Directory('${tmp.path}/output').create();
    final entered = Completer<void>();
    final release = Completer<void>();
    var inflateQueried = false;
    debugFreeDiskBytes = () async {
      inflateQueried = true;
      return 12 << 30;
    };
    final compact = DerivationEngine().compactStorage(
      freeDiskBytes: () async {
        entered.complete();
        await release.future;
        return 12 << 30;
      },
    );
    await entered.future.timeout(const Duration(seconds: 15));
    final inflate = inflateGzip(source.path, output);
    try {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(inflateQueried, isFalse);
      expect(output.listSync(), isEmpty);
    } finally {
      release.complete();
      await Future.wait<Object?>([compact, inflate]);
    }
    expect((await compact).vacuumed, isTrue);
    expect(inflateQueried, isTrue);
    expect(await File((await inflate)!).exists(), isTrue);
  });

  test(
    'failed restore cleans up and releases storage for the next job',
    () async {
      final source = await File(
        '${tmp.path}/broken.db.gz',
      ).writeAsBytes(gzip.encode('not a database'.codeUnits));
      final scratch = await Directory('${tmp.path}/scratch').create();
      await IOOverrides.runZoned(
        () => expectLater(
          LocalDb.importFromDbFile(source.path),
          throwsA(isA<ImportFormatException>()),
        ),
        getSystemTempDirectory: () => scratch,
      );
      expect(scratch.listSync(), isEmpty);
      final result = await DerivationEngine().compactStorage(
        freeDiskBytes: () async => 12 << 30,
      );
      expect(result.vacuumed, isTrue);
      expect(await source.exists(), isTrue);
    },
  );

  test('restore queued behind reset cannot repopulate the wiped store',
      () async {
    await backup();
    final source = File('${tmp.path}/source.sqlite');
    final blockerEntered = Completer<void>();
    final releaseBlocker = Completer<void>();
    final blocker = withStorageOperation(() async {
      blockerEntered.complete();
      await releaseBlocker.future;
    });
    await blockerEntered.future;

    final reset = withStorageOperation(() async {
      final acquired = await DerivationEngine.acquireForReset(
        bound: const Duration(seconds: 2),
      );
      expect(acquired, isTrue);
      ResetGate.enter();
      try {
        await LocalDb.wipeAll();
      } finally {
        ResetGate.leave();
        DerivationEngine.releaseForReset();
      }
    });
    await Future<void>.delayed(Duration.zero);
    Object? restoreError;
    final observedRestore = LocalDb.importFromDbFile(source.path).then<void>(
      (_) {},
      onError: (Object error) {
        restoreError = error;
      },
    );

    releaseBlocker.complete();
    await Future.wait([blocker, reset, observedRestore])
        .timeout(const Duration(seconds: 5));
    expect(restoreError, isA<StateError>());
    expect(await (await LocalDb.instance).query('metric_series'), isEmpty);
  });

  test('NOOP import queued behind reset is rejected, a later one is accepted',
      () async {
    final source = File('${tmp.path}/noop.csv');
    await source.writeAsString(
      'unix_s,iso_utc,stream,step_counter\n'
      '1785488400,x,steps,100\n'
      '1785488401,x,steps,110\n',
    );

    final error = await importQueuedAfterReset(
      () => NoopImporter.importFile(
        source.path,
        const Profile(),
        DerivationEngine(),
      ),
    );
    final db = await LocalDb.instance;
    expect(error, isA<StateError>());
    expect(await db.query('live_coverage'), isEmpty);

    final imported = await NoopImporter.importFile(
      source.path,
      const Profile(),
      DerivationEngine(),
    );
    expect(imported.steps, 10);
    expect(await db.query('live_coverage'), isNotEmpty);
  });

  test('WHOOP import queued behind reset is rejected, a later one is accepted',
      () async {
    final source = File('${tmp.path}/whoop.csv');
    await source.writeAsString(
      'Cycle start time,Wake onset,Recovery score %,Resting heart rate (bpm),'
      'Heart rate variability (ms),Day Strain,Energy burned (cal),'
      'Asleep duration (min)\n'
      '2026-03-09 07:15:00,2026-03-09 07:15:00,55,60,70,9.1,2200,420\n',
    );

    final error = await importQueuedAfterReset(
      () => WhoopImporter.importFiles([source.path]),
    );
    final db = await LocalDb.instance;
    expect(error, isA<StateError>());
    expect(await db.query('day_result'), isEmpty);

    final imported = await WhoopImporter.importFiles([source.path]);
    expect(imported.days, 1);
    expect(await db.query('day_result'), isNotEmpty);
  });
}

class _CleanupRoot extends Fake implements Directory {
  _CleanupRoot(this.directory, this.started, this.release);
  final Directory directory;
  final Completer<void> started;
  final Completer<void> release;

  @override
  Future<Directory> createTemp([String? prefix]) async =>
      _CleanupDirectory(await directory.createTemp(prefix), started, release);
}

class _CleanupDirectory extends Fake implements Directory {
  _CleanupDirectory(this.directory, this.started, this.release);
  final Directory directory;
  final Completer<void> started;
  final Completer<void> release;

  @override
  String get path => directory.path;

  @override
  bool existsSync() => directory.existsSync();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    started.complete();
    await release.future;
    return directory.delete(recursive: recursive);
  }
}
