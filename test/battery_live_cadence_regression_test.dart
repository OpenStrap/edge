// Regression tests for the live poll and event cadence, from hardening
// rounds 1 and 2. Each test states the intended behaviour.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/notify/battery_forecast.dart';
import 'package:openstrap_edge/notify/battery_usage.dart';
import 'package:openstrap_edge/support/issue_report.dart';
import 'package:openstrap_edge/ui2/profile/battery_usage.dart' show readBatteryUsage;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  final String root;
  _Paths(this.root);
  @override
  Future<String?> getTemporaryPath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

const band = 'W4AB12CD34';

/// Dense synthetic gen4 stress case over [hours]: the engine's
/// GET_BATTERY_LEVEL poll every 300 s (kBatteryPollIntervalSeconds; the reply
/// decodes battery_pct only, no charging, no ts_epoch -> accepted_poll,
/// phone_utc, charging null) interleaved with synthetic live BATTERY_LEVEL
/// events every 180 s (charging false, strap_utc). The 180 s spacing is
/// synthetic and denser than the measured export (median event gap 1,141 s;
/// battery_measured_cadence_test covers the measured distribution).
/// Steady synthetic 2 %/h drain, no charger.
List<Map<String, dynamic>> liveLink(int nowSec, {int hours = 6}) {
  final rows = <Map<String, dynamic>>[];
  double pctAt(int ts) =>
      double.parse((60 + (nowSec - ts) / 3600 * 2).toStringAsFixed(1));
  for (var t = nowSec - hours * 3600; t <= nowSec - 30; t += 300) {
    rows.add({'ts': t, 'battery_pct': pctAt(t), 'resolution_pct': 0.1, 'charging': null,
      'physical_band_id': band, 'firmware_version': null,
      'firmware_observed_at': null, 'timestamp_domain': 'phone_utc',
      'source': 'accepted_poll'});
  }
  for (var t = nowSec - hours * 3600 + 90; t <= nowSec - 60; t += 180) {
    rows.add({'ts': t, 'battery_pct': pctAt(t), 'resolution_pct': 0.1, 'charging': 0,
      'physical_band_id': band, 'firmware_version': null,
      'firmware_observed_at': null, 'timestamp_domain': 'strap_utc',
      'source': 'accepted_event'});
  }
  rows.sort((a, b) => (b['ts'] as int).compareTo(a['ts'] as int));
  return rows;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('S1: a 6 h steady discharge on a live link yields a drain figure', () {
    final now = DateTime.now();
    final nowSec = now.millisecondsSinceEpoch ~/ 1000;
    final rows = liveLink(nowSec);
    final f = forecastBatteryUsage(rows: rows, physicalBandId: band, now: now);
    // Control: the same readings given to the forecaster as one whole-percent
    // gauge.
    final old = const BatteryForecaster().forecast(physicalBandId: 'BANDA17', samples: [
      for (final r in rows)
        BatterySample(physicalBandId: 'BANDA17', resolutionPct: 1.0, tsSec: r['ts'] as int,
            pct: (r['battery_pct'] as num).toDouble(),
            charging: r['charging'] == 1),
    ], now: now, wakeAt: now);
    // ignore: avoid_print
    print('S1 new: usable=${f.isUsable} note=${f.note} used=${f.samplesUsed} '
        '| old: usable=${old.isUsable} rate=${old.drainPctPerHour}');
    expect(old.isUsable, isTrue, reason: 'control');
    expect(f.isUsable, isTrue, reason: 'note=${f.note} used=${f.samplesUsed}');
  });

  test('S2: a single +0.1 % gauge uptick does not end a 6 h event-only run', () {
    final now = DateTime.now();
    final nowSec = now.millisecondsSinceEpoch ~/ 1000;
    final rows = [
      for (var i = 0; i < 120; i++)
        {'ts': nowSec - 60 - i * 180,
         'battery_pct': double.parse((50 + i * 0.1).toStringAsFixed(1)),
         'resolution_pct': 0.1, 'charging': 0, 'physical_band_id': band, 'firmware_version': null,
         'firmware_observed_at': null, 'timestamp_domain': 'strap_utc',
         'source': 'accepted_event'},
    ];
    // 30 min ago the gauge read 0.1 % above the reading before it.
    rows[10]['battery_pct'] = (rows[11]['battery_pct'] as double) + 0.1;
    final f = forecastBatteryUsage(rows: rows, physicalBandId: band, now: now);
    // ignore: avoid_print
    print('S2: usable=${f.isUsable} note=${f.note} used=${f.samplesUsed}');
    expect(f.isUsable, isTrue, reason: 'note=${f.note} used=${f.samplesUsed}');
  });

  test('firmware comparison survives live clocks and renewed firmware witnesses', () {
    final now = DateTime.now();
    final rows = liveLink(now.millisecondsSinceEpoch ~/ 1000);
    for (final row in rows) {
      row['firmware_version'] = '50.1.3';
      row['firmware_observed_at'] = (row['ts'] as int) - 1;
    }
    final windows = firmwareBatteryUsage(rows: rows, physicalBandId: band);
    expect(windows, hasLength(1));
    expect(windows.single.forecast.drainPctPerHour, closeTo(2, 0.03));
  });

  test('gen5 integer polls cannot bias fine event fit or current level', () {
    final now = DateTime.now();
    final nowSec = now.millisecondsSinceEpoch ~/ 1000;
    final rows = liveLink(nowSec);
    for (final row in rows) {
      if (row['source'] == 'accepted_poll') {
        row['resolution_pct'] = 1.0;
        row['battery_pct'] = ((row['battery_pct'] as double) + 2).floorToDouble();
      }
    }
    rows.add({...rows.first, 'ts': nowSec, 'battery_pct': 62.0,
      'source': 'accepted_poll', 'resolution_pct': 1.0, 'charging': null, 'timestamp_domain': 'phone_utc'});
    final f = forecastBatteryUsage(rows: rows, physicalBandId: band, now: now);
    final events = rows.where((r) => r['source'] == 'accepted_event').toList()
      ..sort((a,b) => (b['ts'] as int).compareTo(a['ts'] as int));
    expect(f.isUsable, isTrue);
    expect(f.currentPct, events.first['battery_pct']);
    expect(f.drainPctPerHour, closeTo(2, 0.03));
  });

  test('fresh integer poll keeps a fine anchor younger than two hours usable', () {
    final now = DateTime.now();
    final sec = now.millisecondsSinceEpoch ~/ 1000;
    final rows = liveLink(sec - 31 * 60);
    rows.add({...rows.first, 'ts': sec, 'battery_pct': 62.0,
      'source': 'accepted_poll', 'resolution_pct': 1.0, 'charging': null, 'timestamp_domain': 'phone_utc'});
    final f = forecastBatteryUsage(rows: rows, physicalBandId: band, now: now);
    expect(f.isUsable, isTrue);
    expect(f.currentPct, rows.where((r) => r['source'] == 'accepted_event').first['battery_pct']);
  });

  group('S3 report archive', () {
    late Directory tmp;
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });
    setUp(() async {
      await LocalDb.close();
      tmp = await Directory.systemTemp.createTemp('r1-s3-');
      PathProviderPlatform.instance = _Paths(tmp.path);
      LocalDb.dbName = '${tmp.path}/battery.db';
    });
    tearDown(() async {
      await LocalDb.close();
      await tmp.delete(recursive: true);
    });

    test('focused archive projects every evidence and metadata boundary', () async {
      const observationKeys = {'ts', 'timestamp_domain', 'battery_pct', 'resolution_pct', 'charging',
        'wrist_on', 'millivolts', 'charge_units', 'firmware_version', 'source'};
      const periodKeys = {'version', 'known_since', 'timestamp_domain'};
      const evidenceKeys = {'type', 'schema_version', 'physical_band_id', 'generation',
        'from_ts', 'to_ts', 'generated_at', 'app_version', 'wearer_answers',
        'complete_command_history', 'activity_coverage'};
      const metaKeys = {'appVersion', 'createdAt', 'platform', 'osVersion',
        'deviceModel', 'bandGeneration'};
      final evidence = <String, Object?>{
        for (final key in evidenceKeys) key: 'allowed',
        'observations': [{for (final key in observationKeys) key: 'allowed',
          'device_id': 'PRIVATE', 'future_column': 'PRIVATE'}],
        'firmware_periods': [{for (final key in periodKeys) key: 'allowed',
          'future_column': 'PRIVATE'}],
        'future_column': 'PRIVATE',
      };
      final zip = await writeReportZip('${tmp.path}/allowed.zip',
        draft: ReportDraft(category: ReportCategory.other, title: 'Battery',
          description: '', batteryEvidence: evidence),
        meta: {for (final key in metaKeys) key: 'allowed',
          'installId': 'PRIVATE', 'future_column': 'PRIVATE'},
        device: const {'physical_band_id': band, 'generation': 'gen5',
          'future_column': 'PRIVATE'}, state: const {}, syncLog: '', telemetry: const []);
      final archive = ZipDecoder().decodeBytes(await zip.readAsBytes());
      Map decoded(String name) => jsonDecode(utf8.decode(archive.findFile(name)!.content)) as Map;
      final battery = decoded('battery.json');
      expect(battery.keys.toSet(), {...evidenceKeys, 'observations', 'firmware_periods'});
      expect((battery['observations'] as List).single.keys.toSet(), observationKeys);
      expect((battery['firmware_periods'] as List).single.keys.toSet(), periodKeys);
      expect(decoded('meta.json').keys.toSet(), metaKeys);
      expect(decoded('device.json').keys.toSet(), {'physical_band_id', 'generation'});
    });

    test('battery report excludes undisclosed observation identifiers',
        () async {
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await LocalDb.insertBandBatterySample(ts: nowSec - 60,
          deviceId: LocalDb.kPrimaryDeviceId, batteryPct: 55, charging: false,
          wristOn: true, source: 'accepted_event', physicalBandId: band,
          timestampDomain: 'strap_utc');
      // Exactly what BatteryUsageScreen loads and hands BatteryReportScreen.
      final rows = await readBatteryUsage(
          (band: band, from: nowSec - 86400, to: nowSec));
      final zip = await writeReportZip('${tmp.path}/r.zip',
          draft: ReportDraft(category: ReportCategory.other, title: 't',
              description: '', batteryEvidence: {'observations': rows}),
          meta: const {}, device: const {}, state: const {}, syncLog: '',
          telemetry: const []);
      final a = ZipDecoder().decodeBytes(await zip.readAsBytes());
      final battery = utf8.decode(a.findFile('battery.json')!.content as List<int>);
      // ignore: avoid_print
      print('S3 battery.json: $battery');
      final observation = (jsonDecode(battery)['observations'] as List).single as Map;
      expect(observation.keys.toSet(), {'ts', 'timestamp_domain', 'battery_pct', 'resolution_pct', 'charging', 'wrist_on', 'millivolts', 'charge_units', 'firmware_version', 'source'});
    });
  });
}
