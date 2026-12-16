import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/support/issue_report.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

// The compatible existing `other` category avoids inventing a receiver category.
const _evidence = <String, Object?>{
  'type': 'battery_life', 'schema_version': 1,
  'physical_band_id': 'BANDA17',
  'from_ts': 100, 'to_ts': 400, 'generated_at': '2026-12-13T18:00:00Z',
  'app_version': '0.1.0+7',
  'observations': [
    {'ts': 210, 'battery_pct': 67, 'charging': false,
     'firmware_version': '50.1.3', 'source': 'device',
     'timestamp_domain': 'phone_utc'},
  ],
  'firmware_periods': [{'version': '50.1.3', 'known_since': 100}],
  'wearer_answers': {'runtime_hours': 36, 'acquired_month': '2025-03'},
  'complete_command_history': false,
};

class _NoHealthApp extends AppState {
  _NoHealthApp() : super.forTesting();
  @override
  DeviceState get device =>
      throw StateError('Health/device snapshot must not be collected');
}

class _Paths extends PathProviderPlatform {
  final String path;
  _Paths(this.path);
  @override
  Future<String?> getTemporaryPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() async { dir = await Directory.systemTemp.createTemp('battery-report-'); });
  tearDown(() async { await dir.delete(recursive: true); });

  Future<Archive> build({required bool logs}) async {
    final db = File('${dir.path}/physiological.db.gz')
      ..writeAsStringSync('PRIVATE_PHYSIOLOGICAL_DATABASE');
    final file = await writeReportZip('${dir.path}/focused.zip',
      draft: ReportDraft(category: ReportCategory.other, title: 'Battery drains',
        description: 'Runtime below expectation', batteryEvidence: _evidence,
        includeActivityLogs: logs, includeDatabase: true, fullDatabase: true),
      meta: const {'appVersion': '0.1.0+7'},
      device: const {'band': {'serial': 'BANDA17'}},
      state: const {'heartRate': 123, 'sleep': 'PRIVATE_HEALTH_STATE'},
      syncLog: 'ACTIVITY_SENTINEL\n${'x' * (kReportLogBytes + 50)}',
      telemetry: const [{'event': 'PRIVATE_TELEMETRY'}], databaseGz: db,
    );
    return ZipDecoder().decodeBytes(await file.readAsBytes());
  }

  // why: beyond the launch budget: privacy must be proven on actual archive bytes,
  // even when a general-report caller accidentally supplies health attachments.
  // catches: routing a focused export through the general physiological bundle.
  test('focused archive with logs off contains reviewed battery evidence only', () async {
    final zip = await build(logs: false);
    final names = zip.files.map((f) => f.name).toList();
    expect(names, contains('user.txt')); // positive archive witness
    expect(names, ['manifest.json', 'meta.json', 'device.json', 'battery.json', 'user.txt']);
    expect(jsonDecode(utf8.decode(zip.findFile('battery.json')!.content)), _evidence);
    final manifest = jsonDecode(utf8.decode(zip.findFile('manifest.json')!.content)) as Map;
    expect((manifest['files'] as List).map((f) => f['path']).toList(), names);
    expect(names.where((p) => p.startsWith('logs/')), isEmpty);
    expect(names.where((p) => p.contains('database') || p == 'state.json'), isEmpty);
  });

  // why: optional activity is bounded raw evidence, never a full command ledger.
  // catches: attaching telemetry/database or exceeding bounded log coverage after opt-in.
  test('activity opt-in adds bounded sync log without adding physiological files', () async {
    final zip = await build(logs: true);
    final names = zip.files.map((f) => f.name).toList();
    expect(names, contains('logs/sync.log')); // proves opted-in activity is exercised
    expect(names.toSet(), {'manifest.json', 'meta.json', 'device.json',
      'battery.json', 'user.txt', 'logs/sync.log'});
    final log = zip.findFile('logs/sync.log')!.content;
    expect(log.length, lessThanOrEqualTo(kReportLogBytes));
    expect(log, isNotEmpty);
    expect(jsonDecode(utf8.decode(zip.findFile('battery.json')!.content)), _evidence);
    expect(names.where((p) => p.contains('database') || p == 'state.json'), isEmpty);
  });
  // why: extra test prevents server metadata advertising a physiological snapshot omitted by focused-report policy.
  // catches: deriving upload flags from requested rather than effective contents.
  test('focused server flags describe effective contents despite a general database request', () {
    final general = reportServerMeta(const ReportDraft(category: ReportCategory.other,
      title: 'General', description: 'General', includeDatabase: true),
      const {'rawDays': 14});
    expect(general['hasDatabase'], isTrue);
    final focused = reportServerMeta(const ReportDraft(category: ReportCategory.other,
      title: 'Battery', description: 'Battery', includeDatabase: true,
      batteryEvidence: _evidence, includeActivityLogs: false),
      const {'rawDays': 14});
    expect(focused['category'], 'other');
    expect(focused['hasDatabase'], isFalse);
    expect(focused.containsKey('rawDays'), isFalse);
  });
  // why: extra test protects irreversible disclosure at the real collector, before archive filtering.
  test(
    'production focused collector never reads health snapshot or unselected logs',
    () async {
      final oldPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(dir.path);
      var logReads = 0;
      debugReportRecentLog = () async {
        logReads++;
        return 'derive 2026-12-13: kept the banked night (25200 s) over this pass’s 18000 s — less substrate, not a shorter night';
      };
      final app = _NoHealthApp()
        ..deviceId = '12345678-1234-1234-1234-123456789abc';
      var staticReads = 0;
      debugReportStaticDevice = () async {
        staticReads++;
        return {
          'platform': 'android',
          'os_version': 'Android 16',
          'model': 'Test model',
        };
      };
      try {
        for (final include in [false, true]) {
          final draft = ReportDraft(
            category: ReportCategory.other,
            title: 'Battery',
            description: 'Drain',
            batteryEvidence: _evidence,
            includeActivityLogs: include,
            includeDatabase: true,
            fullDatabase: true,
          );
          final collected = await collectReport(app, draft);
          expect(collected.meta.containsKey('installId'), isFalse);
          expect(reportServerMeta(draft, collected.meta).containsKey('installId'), isFalse);
          expect(collected.meta['platform'], 'android');
          final receipt = Platform.environment['BATTERY_REPORT_RECEIPTS'];
          if (receipt != null) {
            await Directory(receipt).create(recursive: true);
            await File('$receipt/meta-$include.json').writeAsString(
              jsonEncode(reportServerMeta(draft, collected.meta)),
            );
          }
          final zip = ZipDecoder().decodeBytes(
            await collected.zip.readAsBytes(),
          );
          expect(zip.files.map((f) => f.name).toList(), draft.inventory);
          expect(logReads, include ? 1 : 0);
          expect(
            zip.findFile('logs/sync.log')?.content,
            include ? utf8.encode('derive 2026-12-13: kept the banked night (25200 s) over this pass’s 18000 s — less substrate, not a shorter night') : isNull,
          );
          expect(staticReads, include ? 2 : 1);
          expect(
            reportServerMeta(draft, collected.meta)['hasDatabase'],
            isFalse,
          );
          expect(
            jsonDecode(utf8.decode(zip.findFile('battery.json')!.content)),
            _evidence,
          );
        }
      } finally {
        debugReportRecentLog = null;
        debugReportStaticDevice = null;
          PathProviderPlatform.instance = oldPaths;
        app.dispose();
      }
    },
  );
}
