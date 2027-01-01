// record() before load() must not overwrite last session's persisted outbox.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/telemetry/telemetry_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/src/exception.dart'; // ignore: implementation_imports

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('early record keeps the previous crash, older first', () async {
    SharedPreferences.setMockInitialValues({
      'telemetry_outbox': jsonEncode([
        {'kind': 'crash', 'message': 'last session', 'ts': 1},
      ]),
    });
    final t = TelemetryService.instance..debugResetOutbox();

    t.record(kind: 'error', message: 'early');
    await Future<void>.delayed(Duration.zero);
    await t.load();

    expect(t.outboxSnapshot.map((e) => e['message']), ['last session', 'early']);
    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString('telemetry_outbox')!) as List;
    expect(saved.map((e) => e['message']), ['last session', 'early']);
  });

  test('a database error is recorded without its SQL arguments', () {
    SharedPreferences.setMockInitialValues({});
    final t = TelemetryService.instance..debugResetOutbox();
    final flutterHook = FlutterError.onError;
    final platformHook = PlatformDispatcher.instance.onError;
    addTearDown(() {
      FlutterError.onError = flutterHook;
      PlatformDispatcher.instance.onError = platformHook;
    });
    FlutterError.onError = null;
    t.installErrorHandlers();
    final error = SqfliteDatabaseException('database is locked', {
      'sql': 'UPDATE sessions SET hrr_bpm = ? WHERE id = ?',
      'arguments': [37, 'session-abc'],
    });
    expect('$error', contains('session-abc'));

    PlatformDispatcher.instance.onError!(error, StackTrace.empty);
    FlutterError.onError!(FlutterErrorDetails(exception: error));

    const safe = "DatabaseException(database is locked) sql "
        "'UPDATE sessions SET hrr_bpm = ? WHERE id = ?'";
    expect(t.outboxSnapshot.map((e) => e['message']), [safe, safe]);
  });
}
