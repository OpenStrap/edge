import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/integrations/tcx.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  late Directory tmp;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = await Directory.systemTemp.createTemp('openstrap_tcx_');
    PathProviderPlatform.instance = _Paths(tmp.path);
    LocalDb.dbName = 'openstrap_tcx_frozen_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
  });
  tearDownAll(() async {
    await LocalDb.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('aged workout (no 1 Hz rows) takes HR from the frozen trace', () async {
    const st = 1_714_600_000;
    await LocalDb.putSession({
      'id': 'old',
      'start_ts': st,
      'end_ts': st + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'created_at': st * 1000,
      'trace_json': jsonEncode({
        'hr': [
          for (var i = 0; i < 10; i++) {'t': st + i * 60, 'v': 120 + i},
        ],
      }),
    });
    final a = await tcxActivityForSession('old');
    expect(a, isNotNull);
    expect(a!.hr.length, 10);
    expect(a.hr.last.bpm, 129);
  });
}
