import 'dart:async';
import 'dart:convert';
import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:openstrap_edge/support/issue_report.dart';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'support/app_state_workout_harness.dart' show PlatformSpies;
import 'package:openstrap_edge/ui2/profile/battery_usage.dart';
import 'support/pair_ui_support.dart';
import 'support/bundled_fonts.dart';
import 'package:openstrap_edge/ui2/ui2.dart' show BigButton;

class _ReportPaths extends PathProviderPlatform {
  final String path;
  _ReportPaths(this.path);
  @override
  Future<String?> getTemporaryPath() async => path;
}

Future<void> _capture(WidgetTester t, GlobalKey key, String name) async {
  final dir = Platform.environment['BATTERY_CAPTURE_DIR'];
  if (dir == null) return;
  await t.pumpAndSettle();
  await t.runAsync(() async {
    final image =
        await (key.currentContext!.findRenderObject() as RenderRepaintBoundary)
            .toImage(pixelRatio: 1);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    await Directory(dir).create(recursive: true);
    await File('$dir/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  setUpAll(loadFonts);
  // why: extra tests pin the approved screen's actual surfaces, honest states, and large-text layout under the inherited themes.
  for (final (name, brightness, scale, kind) in [
    ('ready-dark', Brightness.dark, 1.0, 'ready'),
    ('ready-light', Brightness.light, 1.0, 'ready'),
    ('ready-large', Brightness.dark, 1.6, 'ready'),
    ('empty', Brightness.dark, 1.0, 'empty'),
    ('stale', Brightness.dark, 1.0, 'stale'),
    ('unknown-firmware', Brightness.dark, 1.0, 'unknown'),
    ('charging', Brightness.dark, 1.0, 'charging'),
  ]) {
    testWidgets('usage $name and real focused-report navigation', (t) async {
      final key = GlobalKey();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final rows = <Map<String, dynamic>>[
        if (kind != 'empty')
          for (var h = 0; h < 49; h++)
            {
              'ts': now - (h + (kind == 'stale' ? 48 : 0)) * 3600,
              'battery_pct': 62.0 + h * 38 / 48,
              'charging': kind == 'charging' ? 1 : 0,
              'physical_band_id': 'W5AB12CD34',
              'firmware_version': kind == 'unknown' ? null : '50.40.1.0',
              'firmware_observed_at': now - 48 * 3600,
              'source': 'accepted_poll',
              'timestamp_domain': 'phone_utc',
            },
      ];
      await pumpPair(
        t,
        BatteryUsageScreen(
          physicalBandId: 'W5AB12CD34',
          generation: 'gen5',
          read: (_) async => rows,
        ),
        wrap: (app) => RepaintBoundary(key: key, child: app),
        brightness: brightness,
        textScale: scale,
        size: const Size(412, 915),
      );
      expect(find.text('Band battery'), findsOneWidget);
      expect(
        find.text(kind == 'empty' ? 'No recent reading' : '62%'),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
      Future<void> capture(String suffix) => _capture(t, key, '$name$suffix');

      await capture('');
      await t.scrollUntilVisible(find.text('Report shorter battery life'), 300);
      await t.pumpAndSettle();
      await capture('-usage-details');
      await t.tap(find.text('Report shorter battery life'));
      await t.pumpAndSettle();
      expect(find.byType(BatteryReportScreen), findsOneWidget);
      await capture('-report');
      await t.scrollUntilVisible(
        find.text('Review what you share'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await Scrollable.ensureVisible(
        t.element(find.text('Review what you share')),
        alignment: 0.1,
      );
      await t.pumpAndSettle();
      expect(find.text('Review what you share'), findsOneWidget);
      await capture('-report-review');
      await t.scrollUntilVisible(
        find.text('Back to battery usage'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await capture('-report-actions');
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }
  // why: extra test proves the shipped DeviceDetail state owner wires Battery to the real reader and report route.
  testWidgets(
    'shipped DeviceDetail Battery navigation reads selected-band SQLite rows',
    (t) async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      await t.runAsync(() async {
        await LocalDb.close();
        LocalDb.dbName = 'battery_real_route.db';
        final db = await LocalDb.instance;
        await db.delete('band_battery');
        await LocalDb.insertBandBatterySample(
          ts: DateTime.now().millisecondsSinceEpoch ~/ 1000,
          deviceId: LocalDb.kPrimaryDeviceId,
          batteryPct: 47,
          charging: false,
          source: 'accepted_poll',
          physicalBandId: 'W5AB12CD34',
          timestampDomain: 'phone_utc',
        );
      });
      final spies = PlatformSpies();
      final app = AppState.forTesting()
        ..paired = PairedDevice(
          'AA:BB:CC:DD:EE:FF',
          'W5AB12CD34',
          generation: 'gen5',
        );
      final entryKey = GlobalKey();
      const band = HealthSource(
        name: 'WHOOP 5.0',
        kind: 'Band',
        tier: SourceTier.beatToBeat,
        icon: Icons.watch,
        isBand: true,
        family: 'gen5',
        deviceId: '',
        connected: false,
      );
      await pumpPair(
        t,
        const DeviceDetail(band),
        size: const Size(412, 1100),
        wrap: (child) => RepaintBoundary(
          key: entryKey,
          child: ChangeNotifierProvider<AppState>.value(
            value: app,
            child: child,
          ),
        ),
      );
      await t.ensureVisible(find.text('Battery'));
      await t.pumpAndSettle();
      final captures = Platform.environment['BATTERY_CAPTURE_DIR'];
      if (captures != null) {
        await t.runAsync(() async {
          final image =
              await (entryKey.currentContext!.findRenderObject()
                      as RenderRepaintBoundary)
                  .toImage(pixelRatio: 1);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(
            '$captures/built-band-detail.png',
          ).writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
      await t.tap(find.text('Battery'));
      await t.pump();
      await t.runAsync(
        () => LocalDb.recentBandBatterySamples(physicalBandId: 'W5AB12CD34'),
      );
      await t.pumpAndSettle();
      expect(find.byType(BatteryUsageScreen), findsOneWidget);
      expect(find.text('47%'), findsOneWidget);
      await t.scrollUntilVisible(find.text('Report shorter battery life'), 300);
      await t.pumpAndSettle();
      await t.tap(find.text('Report shorter battery life'));
      await t.pumpAndSettle();
      expect(find.byType(BatteryReportScreen), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      app.dispose();
      spies.dispose();
      await t.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await LocalDb.close();
      });
    },
  );

  // why: extra tests exercise the real preparing/share handler, privacy inventory, and OS success/cancel/failure without a real share target.
  for (final (result, message, logs) in [
    ('target', 'Report shared.', true),
    ('', 'Sharing cancelled. Your report has not been sent.', false),
    ('fail', 'Could not prepare or share the report. Please try again.', false),
  ]) {
    testWidgets(
      'focused report action outcome $result keeps reviewed archive policy',
      (t) async {
        final tmp = (await t.runAsync(
          () => Directory.systemTemp.createTemp('battery-report-ui-'),
        ))!;
        final oldPaths = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _ReportPaths(tmp.path);
        PackageInfo.setMockInitialValues(
          appName: 'OpenStrap',
          packageName: 'site.openstrap.edge',
          version: '0.14.0',
          buildNumber: '86',
          buildSignature: '',
        );
        final app = AppState.forTesting()
          ..deviceId = '12345678-1234-1234-1234-123456789abc';
        final gates = (await t.runAsync(
          () async => (Completer<void>(), Completer<void>(), Completer<void>()),
        ))!;
        final entered = gates.$1, release = gates.$2, shared = gates.$3;
        debugReportStorageStep = (step) async {
          if (step == ReportStorageStep.zip) {
            entered.complete();
            await release.future;
          }
        };
        var calls = 0;
        var logReads = 0;
        debugReportRecentLog = () async {
          logReads++;
          return 'UI_OPTED_ACTIVITY';
        };
        const channel = MethodChannel('dev.fluttercommunity.plus/share');
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
          call,
        ) async {
          expect(call.method, 'shareFiles');
          calls++;
          final path =
              ((call.arguments as Map)['paths'] as List).single as String;
          final zip = ZipDecoder().decodeBytes(File(path).readAsBytesSync());
          expect(zip.files.map((f) => f.name).toList(), [
            'manifest.json',
            'meta.json',
            'device.json',
            'battery.json',
            'user.txt',
            if (logs) 'logs/sync.log',
          ]);
          expect(
            zip.findFile('logs/sync.log')?.content,
            logs ? utf8.encode('UI_OPTED_ACTIVITY') : isNull,
          );
          final evidence =
              jsonDecode(utf8.decode(zip.findFile('battery.json')!.content))
                  as Map;
          expect(evidence['app_version'], '0.14.0+86');
          expect(evidence['physical_band_id'], 'W5AB12CD34');
          shared.complete();
          if (result == 'fail') throw PlatformException(code: 'share-refused');
          return result;
        });
        final captureKey = GlobalKey();
        try {
          await pumpPair(
            t,
            BatteryReportScreen(
              query: (band: 'W5AB12CD34', from: 100, to: 400),
              rows: const [],
            ),
            wrap: (child) => RepaintBoundary(
              key: captureKey,
              child: ChangeNotifierProvider<AppState>.value(
                value: app,
                child: child,
              ),
            ),
          );
          await t.scrollUntilVisible(
            find.byType(CheckboxListTile),
            300,
            scrollable: find.byType(Scrollable).first,
          );
          await Scrollable.ensureVisible(
            t.element(find.byType(CheckboxListTile)),
            alignment: 0.5,
          );
          await t.pumpAndSettle();
          if (logs) {
            await t.tap(find.byType(CheckboxListTile));
            await t.pumpAndSettle();
          }
          expect(
            t.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
            logs,
          );
          await t.scrollUntilVisible(
            find.text('Prepare report'),
            300,
            scrollable: find.byType(Scrollable).first,
          );
          await t.pumpAndSettle();
          expect(t.getCenter(find.text('Prepare report')).dy, lessThan(915));
          final button = t.widget<BigButton>(
            find.ancestor(
              of: find.text('Prepare report'),
              matching: find.byType(BigButton),
            ),
          );
          expect(button.onTap, isNotNull);
          await t.runAsync(() async {
            button.onTap!();
          });
          await t.runAsync(
            () => entered.future.timeout(const Duration(seconds: 5)),
          );
          await t.pump();
          expect(find.text('Preparing report…'), findsWidgets);
          await _capture(t, captureKey, 'report-preparing-$result');
          release.complete();
          await t.runAsync(
            () => shared.future.timeout(const Duration(seconds: 5)),
          );
          await t.pumpAndSettle();
          expect(calls, 1);
          expect(logReads, logs ? 1 : 0);
          await t.scrollUntilVisible(
            find.text(message),
            -100,
            scrollable: find.byType(Scrollable).first,
          );
          expect(find.text(message), findsOneWidget);
          await _capture(t, captureKey, 'report-outcome-$result');
        } finally {
          if (!release.isCompleted) release.complete();
          debugReportStorageStep = null;
          debugReportRecentLog = null;
          t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          );
          await t.pumpWidget(const SizedBox());
          app.dispose();
          PathProviderPlatform.instance = oldPaths;
          await t.runAsync(() => tmp.delete(recursive: true));
        }
      },
    );
  }
}
