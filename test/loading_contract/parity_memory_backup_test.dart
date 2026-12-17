import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/backup_extras.dart';
import 'package:openstrap_edge/data/db.dart';
import '../backup/backup_support.dart';

void main() {
  // why: anonymous geometry belongs to one install, including crafted imports.
  // catches: M-306 export-or-restore-presentation-cache
  // reaches: actual exporter and importer both carry ordinary prefs as positive controls.
  test(
    'actual full export and crafted restore exclude exact geometry cache',
    () async {
      final env = await BackupEnv.create('loading_memory_red.db');
      addTearDown(env.dispose);
      const key = 'ui.load_memory.v1';
      await setPrefs({key: '{"shape":180}', 'ui.shell_tab.v2': 2});
      final path = await LocalDb.exportCopy();
      final exported = (await exportedPrefs(path))!;
      expect(exported['ui.shell_tab.v2'], ('int', '2'));
      // Exercise the restore even when the export assertion is currently RED.
      final db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      await db.insert('backup_prefs', {
        'key': key,
        'type': 'string',
        'value': '{"foreign":999}',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await db.close();
      await setPrefs({});
      await restoreBackupPrefs(path, {}, freshInstall: true);
      final restored = await SharedPreferences.getInstance();
      expect(restored.getInt('ui.shell_tab.v2'), 2);
      expect(
        {
          'exported': exported.containsKey(key),
          'restored': restored.containsKey(key),
        },
        {'exported': false, 'restored': false},
      );
    },
  );
}
