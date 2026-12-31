import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/scale_presence.dart' show kAutoSyncAdapters;
import 'package:openstrap_edge/data/backup_extras.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';

import 'backup_support.dart';

void main() {
  late BackupEnv env;
  setUpAll(() async => env = await BackupEnv.create('bkx_partial_test.db'));
  tearDownAll(() async => env.dispose());
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  tearDown(() => LocalDb.debugBeforePageCommit = null);

  Future<String> backup() async {
    await env.wipe();
    await env.seedData();
    final db = await LocalDb.instance;
    await db.insert('baselines', {
      'key': 'movement_floor', 'payload_json': '{}', 'updated_at': 1,
    });
    final path = await LocalDb.exportCopy();
    await env.wipe();
    return path;
  }

  Future<List<int>> rowCounts() async {
    final db = await LocalDb.instance;
    return [
      for (final t in ['decoded_onehz', 'day_result', 'baselines'])
        (await db.rawQuery('SELECT COUNT(*) AS n FROM $t '
            "WHERE ${t == 'baselines' ? "key = 'movement_floor'" : '1'}"))
            .single['n'] as int,
    ];
  }

  test('a throw after the day_result page reports what already landed',
      () async {
    final path = await backup();
    final progress = RestoreProgress();
    LocalDb.debugBeforePageCommit = (_) async {
      if (progress.phase == 'baselines') throw StateError('boom');
    };
    await expectLater(
        LocalDb.importFromDbFile(path, progress: progress), throwsStateError);
    expect(progress.committed, isTrue);
    expect(progress.phase, 'baselines');
    expect(progress.days, 1);
    expect(progress.counts['decoded_onehz'], 30);
    expect(progress.rows, greaterThanOrEqualTo(31));
    expect(await rowCounts(), [30, 1, 0]);

    // a retry converges on the clean result, no duplicates
    LocalDb.debugBeforePageCommit = null;
    await LocalDb.importFromDbFile(path);
    expect(await rowCounts(), [30, 1, 1]);
  });

  test('a throw on the very first page commits nothing', () async {
    final path = await backup();
    final progress = RestoreProgress();
    LocalDb.debugBeforePageCommit = (_) async => throw StateError('boom');
    await expectLater(
        LocalDb.importFromDbFile(path, progress: progress), throwsStateError);
    expect(progress.committed, isFalse);
    expect(await rowCounts(), [0, 0, 0]);
  });

  test('importEdgeBackup says how far it got instead of failing outright',
      () async {
    final path = await backup();
    var pages = 0;
    LocalDb.debugBeforePageCommit = (_) async => pages++;
    await LocalDb.importFromDbFile(path); // learn the page count
    await env.wipe();
    final total = pages;
    pages = 0;
    LocalDb.debugBeforePageCommit =
        (_) async => ++pages == total ? throw StateError('boom') : null;
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final days = await app.importEdgeBackup(path);
    expect(days, 1);
    expect(app.lastImportPartial,
        startsWith('restored 1 days ('));
    expect(app.lastImportPartial, contains('rows in finished tables), then stopped: '));
    expect(app.lastImportPartial, contains('boom'));

    LocalDb.debugBeforePageCommit = null;
    await app.importEdgeBackup(path);
    expect(app.lastImportPartial, isNull);
    expect(await rowCounts(), [30, 1, 1]);
  });

  test('a restored sensor is listed at once, but a scale without a handle '
      'keeps nothing alive', () async {
    await env.wipe();
    await env.seedData();
    final db = await LocalDb.instance;
    await db.insert('device', {
      'id': 'scale-1', 'adapter_id': kAutoSyncAdapters.first,
      'remote_id': 'AA:BB:CC:DD:EE:01', 'first_seen': 1, 'last_seen': 1,
    });
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await app.refreshSensors();
    expect(app.needsKeepAlive, isTrue, reason: 'a paired scale is listened for');
    final path = await LocalDb.exportCopy();
    await env.wipe();

    final restored = AppState.forTesting();
    addTearDown(restored.dispose);
    await restored.importEdgeBackup(path);
    expect([for (final r in restored.sensors) r['id']], ['scale-1']);
    expect(restored.needsKeepAlive, isFalse);
  });
}
