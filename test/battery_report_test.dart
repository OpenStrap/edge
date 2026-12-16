// Property tests and examples for focused battery report privacy, allow-list
// projection, bounded activity logs, server metadata, and collection isolation.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/support/issue_report.dart';
import 'package:openstrap_edge/ui2/profile/battery_usage.dart'
    show readBatteryUsage;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _evidenceKeys = {
  'type',
  'schema_version',
  'physical_band_id',
  'generation',
  'from_ts',
  'to_ts',
  'generated_at',
  'app_version',
  'wearer_answers',
  'complete_command_history',
  'activity_coverage',
};
const _obsKeys = {
  'ts',
  'timestamp_domain',
  'battery_pct',
  'resolution_pct',
  'charging',
  'wrist_on',
  'millivolts',
  'charge_units',
  'firmware_version',
  'source',
};
const _periodKeys = {'version', 'known_since', 'timestamp_domain'};
const _metaKeys = {
  'appVersion',
  'createdAt',
  'platform',
  'osVersion',
  'deviceModel',
  'bandGeneration',
};
const _deviceKeys = {'physical_band_id', 'generation'};

const _evidence = <String, Object?>{
  'type': 'battery_life',
  'schema_version': 1,
  'physical_band_id': 'BANDA17',
  'from_ts': 100,
  'to_ts': 400,
  'generated_at': '2026-12-13T18:00:00Z',
  'app_version': '0.1.0+7',
  'observations': [
    {
      'ts': 210,
      'battery_pct': 67,
      'charging': false,
      'firmware_version': '50.1.3',
      'source': 'device',
      'timestamp_domain': 'phone_utc',
    },
  ],
  'firmware_periods': [
    {'version': '50.1.3', 'known_since': 100},
  ],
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
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('battery-report-');
  });
  tearDown(() async {
    await LocalDb.close();
    await dir.delete(recursive: true);
  });

  // why: focused archive must project every JSON boundary strictly to its
  // allow-list and drop health attachments/unselected logs for any extra keys.
  test(
    'property: focused archive projects allow-listed keys and bounds logs',
    () async {
      const seed = 314159;
      final rng = Random(seed);
      final dbFile = File('${dir.path}/physiological.db.gz')
        ..writeAsStringSync('PRIVATE_DB');
      for (var i = 0; i < 8; i++) {
        final includeLogs = i.isOdd;
        final extraKey = 'private_field_${rng.nextInt(10000)}';
        final evidence = <String, Object?>{
          for (final k in _evidenceKeys) k: 'allowed',
          extraKey: 'SECRET',
          'observations': [
            {
              for (final k in _obsKeys) k: 'allowed',
              'device_id': 'PRIVATE',
              extraKey: 'SECRET',
            },
          ],
          'firmware_periods': [
            {for (final k in _periodKeys) k: 'allowed', extraKey: 'SECRET'},
          ],
        };
        final zipFile = await writeReportZip(
          '${dir.path}/focused-$i.zip',
          draft: ReportDraft(
            category: ReportCategory.other,
            title: 'Battery drains',
            description: 'Runtime below expectation',
            batteryEvidence: evidence,
            includeActivityLogs: includeLogs,
            includeDatabase: true,
            fullDatabase: true,
          ),
          meta: {
            for (final k in _metaKeys) k: 'allowed',
            'installId': 'SECRET',
            extraKey: 'SECRET',
          },
          device: {
            'physical_band_id': 'BANDA17',
            'generation': 'gen5',
            extraKey: 'SECRET',
          },
          state: const {'heartRate': 123, 'sleep': 'PRIVATE_HEALTH_STATE'},
          syncLog: 'ACTIVITY_SENTINEL\n${'x' * (kReportLogBytes + 50)}',
          telemetry: const [
            {'event': 'PRIVATE_TELEMETRY'},
          ],
          databaseGz: dbFile,
        );
        final zip = ZipDecoder().decodeBytes(await zipFile.readAsBytes());
        final expectedNames = [
          'manifest.json',
          'meta.json',
          'device.json',
          'battery.json',
          'user.txt',
          if (includeLogs) 'logs/sync.log',
        ];
        expect(
          zip.files.map((f) => f.name).toList(),
          expectedNames,
          reason: 'seed=$seed case=$i',
        );
        Map decoded(String n) =>
            jsonDecode(utf8.decode(zip.findFile(n)!.content)) as Map;
        expect(
          (decoded('manifest.json')['files'] as List)
              .map((f) => f['path'])
              .toList(),
          expectedNames,
        );
        final battery = decoded('battery.json');
        expect(battery.keys.toSet(), {
          ..._evidenceKeys,
          'observations',
          'firmware_periods',
        }, reason: 'seed=$seed case=$i');
        expect(
          (battery['observations'] as List).single.keys.toSet(),
          _obsKeys,
          reason: 'seed=$seed case=$i',
        );
        expect(
          (battery['firmware_periods'] as List).single.keys.toSet(),
          _periodKeys,
          reason: 'seed=$seed case=$i',
        );
        expect(
          decoded('meta.json').keys.toSet(),
          _metaKeys,
          reason: 'seed=$seed case=$i',
        );
        expect(
          decoded('device.json').keys.toSet(),
          _deviceKeys,
          reason: 'seed=$seed case=$i',
        );
        if (includeLogs) {
          final log = zip.findFile('logs/sync.log')!.content;
          expect(log.length, lessThanOrEqualTo(kReportLogBytes));
          expect(log, isNotEmpty);
        }
      }
    },
  );

  // why: SQLite rows loaded via readBatteryUsage carry device_id/physical_band_id/
  // firmware_observed_at/source_origin; the report writer must strip them.
  test(
    'SQLite-loaded observations exclude undisclosed identifiers in battery.json',
    () async {
      final oldPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(dir.path);
      await LocalDb.close();
      LocalDb.dbName = '${dir.path}/battery.db';
      try {
        final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        await LocalDb.insertBandBatterySample(
          ts: nowSec - 60,
          deviceId: LocalDb.kPrimaryDeviceId,
          batteryPct: 55,
          charging: false,
          wristOn: true,
          source: 'accepted_event',
          physicalBandId: 'W4AB12CD34',
          timestampDomain: 'strap_utc',
        );
        final rows = await readBatteryUsage((
          band: 'W4AB12CD34',
          from: nowSec - 86400,
          to: nowSec,
        ));
        final zip = await writeReportZip(
          '${dir.path}/db-rows.zip',
          draft: ReportDraft(
            category: ReportCategory.other,
            title: 't',
            description: '',
            batteryEvidence: {'observations': rows},
          ),
          meta: const {},
          device: const {},
          state: const {},
          syncLog: '',
          telemetry: const [],
        );
        final archive = ZipDecoder().decodeBytes(await zip.readAsBytes());
        final obs =
            (jsonDecode(
                          utf8.decode(
                            archive.findFile('battery.json')!.content,
                          ),
                        )['observations']
                        as List)
                    .single
                as Map;
        expect(obs.keys.toSet(), _obsKeys);
      } finally {
        PathProviderPlatform.instance = oldPaths;
      }
    },
  );

  // why: server upload flags must reflect effective focused-report contents even
  // if general database or screenshot options are requested.
  test(
    'focused server flags describe effective contents despite general flags',
    () {
      final general = reportServerMeta(
        const ReportDraft(
          category: ReportCategory.other,
          title: 'General',
          description: 'General',
          includeDatabase: true,
        ),
        const {'rawDays': 14, 'installId': 'inst-1'},
      );
      expect(
        (general['hasDatabase'], general['rawDays'], general['installId']),
        (true, 14, 'inst-1'),
      );
      final focused = reportServerMeta(
        const ReportDraft(
          category: ReportCategory.other,
          title: 'Battery',
          description: 'Battery',
          includeDatabase: true,
          screenshotPath: '/tmp/a.png',
          batteryEvidence: _evidence,
          includeActivityLogs: false,
        ),
        const {'rawDays': 14, 'installId': 'inst-1'},
      );
      expect(
        (
          focused['category'],
          focused['hasDatabase'],
          focused['hasScreenshot'],
          focused.containsKey('rawDays'),
          focused.containsKey('installId'),
        ),
        ('other', false, false, false, false),
      );
    },
  );

  // why: focused collection must never read AppState.device or unselected logs
  // and must never emit installId.
  test(
    'focused collector never reads health snapshot or unselected logs',
    () async {
      final oldPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(dir.path);
      var logReads = 0, staticReads = 0;
      const sampleLog = 'derive 2026-12-13: kept banked night (25200 s)';
      debugReportRecentLog = () async {
        logReads++;
        return sampleLog;
      };
      debugReportStaticDevice = () async {
        staticReads++;
        return {
          'platform': 'android',
          'os_version': 'Android 16',
          'model': 'Test model',
        };
      };
      final app = _NoHealthApp()
        ..deviceId = '12345678-1234-1234-1234-123456789abc';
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
          expect(
            (
              collected.meta.containsKey('installId'),
              reportServerMeta(draft, collected.meta).containsKey('installId'),
              collected.meta['platform'],
            ),
            (false, false, 'android'),
          );
          final zip = ZipDecoder().decodeBytes(
            await collected.zip.readAsBytes(),
          );
          expect(zip.files.map((f) => f.name).toList(), draft.inventory);
          expect((logReads, staticReads), (include ? 1 : 0, include ? 2 : 1));
          expect(
            zip.findFile('logs/sync.log')?.content,
            include ? utf8.encode(sampleLog) : isNull,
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
