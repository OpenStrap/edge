// A database restore that brings back only rows (a food log, journal
// entries) and no day used to report "Nothing was imported": the row count
// reached the per-file line and never the outcome the headline, the screen
// reader and the onboarding gate read. And a file that added nothing said
// "everything in it is already on this phone" without anything checking that.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _Spy extends AppState {
  _Spy(this.rows) : super.forTesting();
  final int rows;

  @override
  Future<int> importEdgeBackup(String path, {int? resetGeneration}) async {
    lastImportRowsRestored = rows;
    return 0; // no day
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late String backup;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('import_report_rows_');
    backup = (File(p.join(tmp.path, 'openstrap_backup.db'))
          ..writeAsStringSync('not read by the spy'))
        .path;
  });
  tearDown(() => tmp.delete(recursive: true));

  test('rows with no day are an import, not nothing', () async {
    final out = await runImport(_Spy(4), [backup]);
    expect(out.rowsRestored, 4);
    expect(out.nothingLanded, isFalse);
    expect(out.files.single.summary, '4 entries added');
    expect(out.files.single.problem, isFalse);
  });

  test('the onboarding gate moves on after a rows-only restore', () async {
    final app = _Spy(4);
    final out = await runImport(app, [backup]);
    expect(await settleOnboardImport(app, out), isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isNotEmpty,
        reason: 'the onboarding choice was recorded');
  });

  test('a restore that changed nothing does not claim it was all here',
      () async {
    final out = await runImport(_Spy(0), [backup]);
    expect(out.nothingLanded, isTrue);
    expect(out.files.single.summary, 'Nothing new was imported');
    expect(out.files.single.summary, isNot(contains('already on this phone')));
  });
}
