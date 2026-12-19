// A settings-only restore that writes some preferences and then fails on one:
// the ones already written are real, so they take effect and are reported,
// rather than the import saying it brought nothing in.

import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/import/own_export_import.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'backup_support.dart';

/// Refuses the write of one key, accepts the rest.
class _RefusesOne extends InMemorySharedPreferencesStore {
  _RefusesOne(this.refused) : super.empty();
  final String refused;
  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      key.endsWith(refused) ? false : super.setValue(valueType, key, value);
}

void main() {
  late BackupEnv env;
  setUpAll(() async => env = await BackupEnv.create('bkx_partial_write_test.db'));
  tearDownAll(() async => env.dispose());
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('settings written before a failed one are kept, counted and reported',
      () async {
    await env.wipe();
    final scratch = await Directory.systemTemp.createTemp('settings_partial_');
    addTearDown(() => scratch.delete(recursive: true));
    final csv = File(p.join(scratch.path, 'openstrap_settings.csv'))
      ..writeAsStringSync('key,type,value\n'
          'clock_format,string,24h\n'
          'notif_quiet_start,int,22\n');
    final db = await settingsCsvToBackupDb(csv.path, scratch);

    SharedPreferencesStorePlatform.instance = _RefusesOne('notif_quiet_start');
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await app.importEdgeBackup(db);

    expect(app.lastImportPrefsRestored, 1);
    expect(app.lastImportPartial, contains('restored 1 setting'));
    expect(app.lastImportPartial, contains('notif_quiet_start'));
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('clock_format'), '24h');
    expect(prefs.containsKey('notif_quiet_start'), isFalse);
  });
}
