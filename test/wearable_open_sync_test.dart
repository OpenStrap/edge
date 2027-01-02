// Opening the app syncs a wearable-only install, at most every 15 minutes.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/sync_policy.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test('due: the first time, after the floor, and when the clock stepped back',
      () {
    final at = DateTime(2026, 1, 1, 12);
    expect(WearableOpenSync.due(at, null), isTrue);
    expect(WearableOpenSync.due(at.add(const Duration(minutes: 14)), at),
        isFalse);
    expect(
        WearableOpenSync.due(at.add(WearableOpenSync.floor), at), isTrue);
    expect(WearableOpenSync.due(at.subtract(const Duration(hours: 1)), at),
        isTrue);
  });

  test('opening syncs a paired wearable once per floor, and only in front',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'wearable_open_sync_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    addTearDown(LocalDb.close);
    // Away from the front while the row is read, so only the calls below sync.
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    var now = DateTime(2026, 1, 1, 12);
    var syncs = 0;
    Future<void> open() => app.syncWearableOnOpen(
        sync: () async {
          syncs++;
          throw StateError('out of reach'); // must not escape
        },
        clock: () => now);

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await open();
    expect(syncs, 0, reason: 'nothing is paired');

    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await LocalDb.upsertDevice(
        id: 'helio-1',
        adapterId: 'helio_strap',
        remoteId: 'AA:BB',
        label: 'Helio');
    await LocalDb.setCursor(kActiveWearableCursor, 'helio-1');
    await LocalDb.setCursor(wearableEnabledCursor('helio_strap'), '1');
    await app.refreshWearableSource();
    expect(app.hasSource, isTrue);
    await open();
    expect(syncs, 0, reason: 'the app is not in front');

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await open();
    await open();
    expect(syncs, 1);
    now = now.add(WearableOpenSync.floor);
    await open();
    expect(syncs, 2);

    // Another device of the same make has never been synced: no floor.
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await LocalDb.upsertDevice(
        id: 'helio-2',
        adapterId: 'helio_strap',
        remoteId: 'CC:DD',
        label: 'Helio');
    await LocalDb.setCursor(kActiveWearableCursor, 'helio-2');
    await app.refreshWearableSource();
    await Future<void>.delayed(Duration.zero); // its own try, not in front
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await open();
    expect(syncs, 3);
  });
}
