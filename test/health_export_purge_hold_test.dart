import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/health_export.dart';

/// A day held behind the legacy steps purge, or behind a delete still running,
/// stays pending: no attempt is charged and nothing is written beside the
/// delete.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_health');
  const appleSleep = MethodChannel('openstrap/healthkit_sleep');
  final now = DateTime.now();
  final y = DateTime(now.year, now.month, now.day - 1);
  String two(int x) => x.toString().padLeft(2, '0');
  final day = '${y.year}-${two(y.month)}-${two(y.day)}';
  final noon = DateTime(y.year, y.month, y.day, 12).millisecondsSinceEpoch ~/ 1000;
  final writes = <String>[];
  var purgeFails = false;
  Completer<bool>? hangRhr;

  Future<void> putDay(Map<String, dynamic> payload) => LocalDb.putDayResult(
        dayId: day,
        algoVersion: 120,
        payloadJson: jsonEncode(payload),
        windowJson: '{}',
        finalized: false,
      );

  Future<Map<String, dynamic>> retryState() async {
    final raw = await LocalDb.getCursor('health_export_retry_state') ?? '';
    return raw.isEmpty
        ? const {}
        : (jsonDecode(raw) as Map).cast<String, dynamic>();
  }

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_health_purge_hold_test.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments is Map ? call.arguments as Map : const {};
      final type = args['dataTypeKey'];
      if (call.method == 'delete') {
        if (type == 'STEPS' && args['startTime'] == 0 && purgeFails) {
          throw PlatformException(code: 'busy');
        }
        final hang = hangRhr;
        if (type == 'RESTING_HEART_RATE' && hang != null) return hang.future;
        return true;
      }
      if (call.method == 'writeData') writes.add('$type');
      return call.method == 'writeData' ? true : null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(appleSleep, (_) async => true);
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(appleSleep, null);
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });

  test('a day held behind a failing steps purge spends no attempt', () async {
    final exporter = HealthExporter();
    await putDay({
      'steps': {
        'source': 'strap_counter',
        'band_measured': 400,
        'spans': [
          {'start_ts': noon, 'end_ts': noon + 3600, 'steps': 400},
        ],
      },
    });
    purgeFails = true;
    await exporter.exportAll(forceRetry: true);
    expect(writes, isNot(contains('STEPS')));
    expect((await retryState())[day], isNull,
        reason: 'a purge hold is not a failed export');

    purgeFails = false;
    await exporter.exportAll(forceRetry: true);
    expect(writes, contains('STEPS'));
  });

  test('no scalar is written beside a delete still running', () async {
    final exporter =
        HealthExporter(deleteTimeout: const Duration(milliseconds: 50));
    await putDay({
      'scalars': {'rhr': 55},
    });
    writes.clear();
    hangRhr = Completer<bool>();
    await exporter.exportAll(forceRetry: true);
    await exporter.exportAll(forceRetry: true);
    expect(writes, isNot(contains('RESTING_HEART_RATE')));

    final hang = hangRhr!;
    hangRhr = null;
    hang.complete(true);
    await Future<void>.delayed(Duration.zero);
    await exporter.exportAll(forceRetry: true);
    expect(writes, contains('RESTING_HEART_RATE'));
  });

  test('a failed boundary lookup keeps the day pending', () async {
    SharedPreferences.setMockInitialValues({});
    final exporter = HealthExporter();
    await putDay({
      'scalars': {'rhr': 55},
    });
    final db = await LocalDb.instance;
    await db.insert('decoded_onehz',
        {'rec_ts': noon, 'ts_ms': noon * 1000, 'counter': 1, 'hr': 70});
    await LocalDb.setCursor('health_export_retry_state', '');
    await exporter.exportAll(forceRetry: true);
    expect((await retryState())[day]?['attempts'], isNull,
        reason: 'baseline exports clean');
    await LocalDb.setCursor('health_export_retry_state', '');
    firstRetainedHrMinuteLookup = (_, _, _) async => throw StateError('boom');
    addTearDown(() => firstRetainedHrMinuteLookup = firstRetainedHrMinute);
    await exporter.exportAll(forceRetry: true);
    expect((await retryState())[day]?['attempts'], isNotNull,
        reason: 'the clear could not start at the right minute, so retry');
  });

  test('the clear boundary is read in the same transaction as the samples', () async {
    SharedPreferences.setMockInitialValues({});
    final exporter = HealthExporter();
    await putDay({
      'scalars': {'rhr': 55},
    });
    final db = await LocalDb.instance;
    await db.insert('decoded_onehz',
        {'rec_ts': noon + 1, 'ts_ms': (noon + 1) * 1000, 'counter': 2, 'hr': 70});
    await LocalDb.setCursor('health_export_retry_state', '');
    final seen = <DatabaseExecutor>[];
    firstRetainedHrMinuteLookup = (e, a, b) async {
      seen.add(e);
      return firstRetainedHrMinute(e, a, b);
    };
    addTearDown(() => firstRetainedHrMinuteLookup = firstRetainedHrMinute);
    await exporter.exportAll(forceRetry: true);
    expect(seen, isNotEmpty);
    expect(seen.every((e) => e is! Database), isTrue,
        reason: 'a transaction, not the shared connection');
  });
}
