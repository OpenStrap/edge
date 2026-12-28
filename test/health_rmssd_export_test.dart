// iOS 27 RMSSD export (#599): the nightly `rmssd` goes to HealthKit's RMSSD
// type next to the SDNN; an older iOS or an ungranted type is a no-op, never
// a held day; the export cursor is replayed once, after the grant; and an
// undecided type is asked for once.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:openstrap_edge/health/health_rmssd_export.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const plugin = MethodChannel('flutter_health');
  const appleSleep = MethodChannel('openstrap/healthkit_sleep');
  const rmssd = MethodChannel('openstrap/healthkit_rmssd');

  final calls = <MethodCall>[];
  var status = 'authorized';
  var replaceReply = 'written';

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_health_rmssd_test.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    await LocalDb.putDayResult(
      dayId: '2026-08-01',
      algoVersion: 41,
      payloadJson: '{"scalars":{"rhr":52.0,"rmssd":48.5,"sdnn_window":61.0}}',
      windowJson: '{}',
      finalized: true,
    );
    await LocalDb.putDayResult(
      dayId: '2026-08-02',
      algoVersion: 41,
      // A night with no RMSSD: our old sample must be cleared, not kept.
      payloadJson: '{"scalars":{"rhr":53.0}}',
      windowJson: '{}',
      finalized: true,
    );
    messenger.setMockMethodCallHandler(
        plugin, (call) async => call.method == 'delete' || call.method == 'writeData' ? true : null);
    messenger.setMockMethodCallHandler(appleSleep, (_) async => true);
    messenger.setMockMethodCallHandler(rmssd, (call) async {
      calls.add(call);
      return call.method == 'replace' ? replaceReply : status;
    });
  });

  tearDownAll(() async {
    for (final c in [plugin, appleSleep, rmssd]) {
      messenger.setMockMethodCallHandler(c, null);
    }
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  List<Map> replaces() => [
        for (final c in calls)
          if (c.method == 'replace') c.arguments as Map,
      ];

  test('each day replaces its RMSSD; a night without one is cleared', () async {
    calls.clear();
    expect(await HealthExporter(isApple: true).exportAll(), 2);
    final r = replaces();
    expect(r, hasLength(2));
    final day1 = r.firstWhere((a) => a.containsKey('valueMs'));
    expect(day1['valueMs'], 48.5); // the RMSSD, not the SDNN
    expect(day1['time'], greaterThanOrEqualTo(day1['cleanupStartTime']));
    expect(day1['time'], lessThan(day1['cleanupEndTime']));
    expect(r.where((a) => !a.containsKey('valueMs')), hasLength(1));
    expect(await LocalDb.getCursor(kHealthRmssdBackfillCursor), '1');
  });

  test('a failed RMSSD write holds the day; notAuthorized does not', () async {
    replaceReply = 'failed';
    expect(await HealthExporter(isApple: true).exportAll(reset: true), 0);
    replaceReply = 'notAuthorized';
    expect(
        await HealthExporter(isApple: true).exportAll(reset: true), 2);
    // Refused after the pass read the grant: the backfill re-arms.
    expect(await LocalDb.getCursor(kHealthRmssdBackfillCursor), '');
    replaceReply = 'written';
  });

  test('no native writer (non-iOS host) reads as unsupported, not failed',
      () async {
    final writer =
        HealthKitRmssdWriter(channel: const MethodChannel('nothing/here'));
    final t = DateTime(2026, 8, 1);
    expect(
        await writer.replace(
            start: t, end: t.add(const Duration(days: 1)), at: t, valueMs: 40),
        isTrue);
    expect(await writer.status(), 'unsupported');
  });

  test('asks for the RMSSD type only while it is undecided, only on Apple',
      () async {
    Future<List<String>> asked(String reply, {bool apple = true}) async {
      status = reply;
      calls.clear();
      final did =
          await HealthExporter(isApple: apple).requestRmssdIfUndecided();
      final methods = [for (final c in calls) c.method];
      expect(did, methods.contains('requestAuthorization'));
      return methods;
    }

    expect(await asked('notDetermined'), ['status', 'requestAuthorization']);
    for (final reply in ['authorized', 'denied', 'unsupported']) {
      expect(await asked(reply), ['status']);
    }
    expect(await asked('notDetermined', apple: false), isEmpty);
    status = 'authorized';
  });

  test('the RMSSD grant is its own permission, only where the OS has the type',
      () async {
    const auth = MethodChannel('openstrap/health_auth');
    messenger.setMockMethodCallHandler(
        auth,
        (call) async => [
              for (final t in (call.arguments as Map)['types'] as List)
                {'type': t, 'status': 'authorized'},
            ]);
    addTearDown(() => messenger.setMockMethodCallHandler(auth, null));
    Future<Map<String, HealthWriteAuth>> read(String reply,
        {bool apple = true}) {
      status = reply;
      return HealthExporter(isApple: apple).permissionStatuses();
    }

    const key = 'hrv_rmssd';
    final denied = await read('denied');
    expect(denied[key], HealthWriteAuth.denied);
    expect(denied['hrv'], HealthWriteAuth.authorized); // SDNN, unaffected
    expect((await read('notDetermined'))[key], HealthWriteAuth.notDetermined);
    expect((await read('authorized'))[key], HealthWriteAuth.authorized);
    expect((await read('failed'))[key], HealthWriteAuth.unknown);
    // iOS < 27 and Android: no row, and no extra type in the counts.
    expect((await read('unsupported')).containsKey(key), isFalse);
    expect((await read('denied', apple: false)).containsKey(key), isFalse);
    status = 'authorized';
  });

  test('the backfill replays once per grant, and a revoke re-arms it',
      () async {
    const exported = '2026-08-02';
    final cursors = <String, String>{'health_export_through': exported};
    Future<bool> replays(String status) async {
      cursors['health_export_through'] = exported;
      await ensureHealthRmssdBackfill(
        getCursor: (n) async => cursors[n],
        setCursor: (n, v) async => cursors[n] = v,
        status: () async => status,
      );
      return cursors['health_export_through'] == '';
    }

    expect(await replays('notDetermined'), isFalse); // no grant yet
    expect(await replays('authorized'), isTrue); // first grant
    expect(await replays('authorized'), isFalse); // once only
    expect(await replays('failed'), isFalse); // a bad read is not a revoke
    expect(await replays('authorized'), isFalse);
    expect(await replays('denied'), isFalse); // revoked: re-arm, no replay
    expect(await replays('authorized'), isTrue); // re-granted: replay again
  });
}
