// The import report for a NOOP backup whose dates the app already holds, or
// whose days failed to derive. Both used to land on "Nothing was imported —
// the file was read but there was nothing in it this app could use", because
// the only thing that reached the report was the count of days derived.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/import/noop_import.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';

class _Spy extends AppState {
  _Spy(this.result) : super.forTesting();
  final NoopImportResult result;

  @override
  Future<int> importNoopCsv(String path,
      {void Function(int days)? onProgress, int? resetGeneration}) async {
    lastNoopImport = result;
    return result.days;
  }
}

const _noopCsv = 'unix_s,iso_utc,stream,hr_bpm,rr_ms,grav_x,grav_y,grav_z\n'
    '1754000000,2026-08-01T00:00:00Z,hr,61,,,,\n';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late String file;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('noop_reimport_report_');
    file = (File('${tmp.path}/backup.csv')
          ..writeAsBytesSync(utf8.encode(_noopCsv)))
        .path;
  });
  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  test('a backup the app already holds reports its kept days, not nothing',
      () async {
    final kept = {for (var d = 1; d <= 67; d++) 'day-$d'};
    final out = await runImport(
        _Spy(NoopImportResult(0, 0, 0, 0, const {}, const {}, kept)), [file]);

    expect(out.skippedDays, 67);
    expect(out.nothingLanded, isFalse,
        reason: '"already here" is an answer, not "nothing usable"');
    expect(out.readError, isNull);
  });

  test('days that failed to derive are named, not folded into nothing',
      () async {
    final out = await runImport(
        _Spy(NoopImportResult(1, 10, 0, 0, const {}, const {}, const {}, {
          '2026-08-25': 'TimeoutException: day-bundle timed out after 0:01:30',
          '2026-08-26': 'StateError: boom',
        })),
        [file]);

    expect(out.days, 1);
    expect(out.readError, contains('2 days could not be calculated'));
    expect(out.readError, contains('2026-08-25'));
    expect(out.readError, contains('timed out'));
  });
}
