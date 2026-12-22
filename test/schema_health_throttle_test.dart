import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const key = 'db.health_ok_ms.v${LocalDb.schemaVersion}';

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_health_throttle_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
  });

  tearDownAll(() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
  });

  // A fresh AppState stands in for a cold start.
  Future<bool> launchReportsFailure() async {
    final app = AppState.forTesting();
    await app.debugCheckSchemaHealth();
    return app.logLines.any((l) => l.contains('schemaHealth FAILED'));
  }

  test('a passing check is not repeated on the next launch for 24 h', () async {
    expect(await launchReportsFailure(), isFalse);
    expect(Prefs.getInt(key, 0), greaterThan(0));

    // Break the schema: only a launch that really checks will notice.
    await (await LocalDb.instance).execute('DROP TABLE lab_result');
    expect(await launchReportsFailure(), isFalse);

    final stale = DateTime.now()
        .subtract(const Duration(hours: 25))
        .millisecondsSinceEpoch;
    await Prefs.setIntAcked(key, stale);
    expect(await launchReportsFailure(), isTrue);
    // A failing run is not stamped, so the next launch checks again.
    expect(Prefs.getInt(key, 0), stale);
    expect(await launchReportsFailure(), isTrue);
  });
}
