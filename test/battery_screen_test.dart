// Widget tests for BatteryUsageScreen, BatteryReportScreen, and DeviceDetail
// battery navigation and invalidation.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/support/issue_report.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_edge/ui2/profile/battery_usage.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'package:openstrap_edge/ui2/skeleton/skeleton.dart' show SkeletonBar;
import 'package:openstrap_edge/ui2/ui2.dart' show BigButton;
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/app_state_workout_harness.dart' show PlatformSpies;
import 'support/bundled_fonts.dart';
import 'support/pair_ui_support.dart';

class _ReportPaths extends PathProviderPlatform {
  final String path;
  _ReportPaths(this.path);
  @override
  Future<String?> getTemporaryPath() async => path;
}

Future<List<int>> _pixelsAt(
  WidgetTester t,
  GlobalKey key,
  List<Offset> pts,
) async {
  final (bytes, w) = (await t.runAsync(() async {
    final img =
        await (key.currentContext!.findRenderObject() as RenderRepaintBoundary)
            .toImage(pixelRatio: 1);
    final data = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    final width = img.width;
    img.dispose();
    return (data, width);
  }))!;
  return [
    for (final p in pts) bytes.getUint32((p.dy.floor() * w + p.dx.floor()) * 4),
  ];
}

Future<void> _scrollTo(
  WidgetTester t,
  Finder f, {
  double d = 300,
  double? align,
}) async {
  await t.scrollUntilVisible(f, d, scrollable: find.byType(Scrollable).first);
  if (align != null)
    await Scrollable.ensureVisible(t.element(f), alignment: align);
  await t.pumpAndSettle();
}

Future<void> _selectDays(WidgetTester t, int days) async {
  final dd = find.byType(DropdownButton<int>);
  await _scrollTo(t, dd, d: 400);
  await t.tap(dd);
  await t.pumpAndSettle();
  await t.tap(find.text('Last $days days').last);
  await t.pumpAndSettle();
}

Map<String, dynamic> _row(
  int ts,
  double pct, {
  int? charging = 0,
  String band = 'BANDA17',
  String? fw,
  int? obsAt,
  String? src,
  String? domain,
}) => {
  'ts': ts,
  'battery_pct': pct,
  'resolution_pct': 1.0,
  'charging': charging,
  'physical_band_id': band,
  'firmware_version': ?fw,
  'firmware_observed_at': ?obsAt,
  'source': ?src,
  'timestamp_domain': ?domain,
};

typedef _PendingRead = (
  BatteryUsageQuery,
  Completer<List<Map<String, dynamic>>>,
);

Future<(List<_PendingRead>, void Function(String))> _pumpControlled(
  WidgetTester t, {
  GlobalKey? key,
  Size size = const Size(412, 915),
}) async {
  final pending = <_PendingRead>[];
  var band = 'BANDA17';
  late void Function(String) setBand;
  await pumpPair(
    t,
    StatefulBuilder(
      builder: (_, set) {
        setBand = (next) => set(() => band = next);
        return BatteryUsageScreen(
          physicalBandId: band,
          read: (q) {
            final c = Completer<List<Map<String, dynamic>>>();
            pending.add((q, c));
            return c.future;
          },
        );
      },
    ),
    settle: false,
    size: size,
    wrap: key == null ? null : (c) => RepaintBoundary(key: key, child: c),
  );
  return (pending, setBand);
}

Future<void> _withDetail(
  WidgetTester t, {
  required String dbName,
  required String serial,
  String family = 'gen4',
  String name = 'WHOOP',
  String? deviceId,
  required Future<void> Function(AppState app, Database db) seed,
  required Future<void> Function(AppState app) body,
  bool drainAfter = false,
}) async {
  SharedPreferences.setMockInitialValues({});
  final spies = PlatformSpies();
  late AppState app;
  await t.runAsync(() async {
    app = AppState.forTesting()
      ..paired = PairedDevice('AA:BB:CC:DD:EE:FF', serial, generation: family);
    await LocalDb.close();
    LocalDb.dbName = dbName;
    final db = await LocalDb.instance;
    await db.delete('band_battery');
    await seed(app, db);
  });
  try {
    final source = HealthSource(
      name: name,
      kind: 'Band',
      tier: SourceTier.beatToBeat,
      icon: Icons.watch,
      isBand: true,
      family: family,
      deviceId: deviceId,
      connected: false,
    );
    await pumpPair(
      t,
      DeviceDetail(source),
      size: const Size(412, 1100),
      wrap: (c) => ChangeNotifierProvider<AppState>.value(value: app, child: c),
    );
    await body(app);
  } finally {
    await t.pumpWidget(const SizedBox());
    if (drainAfter) await t.pump(const Duration(hours: 1));
    app.dispose();
    spies.dispose();
    await t.runAsync(LocalDb.close);
  }
}

void main() {
  setUpAll(() async {
    await loadFonts();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    PackageInfo.setMockInitialValues(
      appName: 'OpenStrap',
      packageName: 'site.openstrap.edge',
      version: '0.14.0',
      buildNumber: '86',
      buildSignature: '',
    );
  });

  // why: verify ready layout under dark/light/1.6x text scale, honest empty/stale/
  // unknown-firmware/charging states, and navigation to the focused report route.
  testWidgets('usage states, themes, large text, and report navigation', (
    t,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    List<Map<String, dynamic>> sampleRows(String kind) => [
      if (kind != 'empty')
        for (var h = 0; h < 24; h++)
          _row(
            now - (h + (kind == 'stale' ? 1 : 0)) * 3600,
            62.0 + h * 1.5,
            charging: kind == 'charging' ? 1 : 0,
            band: 'W5AB12CD34',
            fw: kind == 'unknown' ? null : '50.40.1.0',
            obsAt: now - 48 * 3600,
            src: 'accepted_poll',
            domain: 'phone_utc',
          ),
    ];
    for (final (brightness, scale, kind, expectedCopy) in const [
      (Brightness.dark, 1.0, 'ready', '62%'),
      (Brightness.light, 1.0, 'ready', '62%'),
      (Brightness.dark, 1.6, 'ready', '62%'),
      (Brightness.dark, 1.0, 'empty', 'No recent reading'),
      (Brightness.dark, 1.0, 'stale', 'Reconnect to update the estimate'),
      (
        Brightness.dark,
        1.0,
        'unknown',
        'Firmware was not recorded reliably for some observations. Battery history remains available.',
      ),
      (Brightness.dark, 1.0, 'charging', 'Charging'),
    ]) {
      final rows = sampleRows(kind);
      await pumpPair(
        t,
        BatteryUsageScreen(
          physicalBandId: 'W5AB12CD34',
          generation: 'gen5',
          read: (_) async => rows,
        ),
        brightness: brightness,
        textScale: scale,
      );
      expect(find.text('Band battery'), findsOneWidget);
      await _scrollTo(t, find.text(expectedCopy));
      expect(find.text(expectedCopy), findsWidgets);
      if (kind == 'ready' && brightness == Brightness.dark && scale == 1.0) {
        final reportBtn = find.text('Report shorter battery life');
        await _scrollTo(t, reportBtn);
        await t.tap(reportBtn);
        await t.pumpAndSettle();
        expect(find.byType(BatteryReportScreen), findsOneWidget);
        await _scrollTo(t, find.text('Review what you share'), align: 0.1);
        expect(find.text('Review what you share'), findsOneWidget);
        await _scrollTo(t, find.text('Back to battery usage'));
      }
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    }
  });

  // why: DeviceDetail Battery row must open BatteryUsageScreen reading selected-band
  // SQLite rows and reach BatteryReportScreen.
  testWidgets(
    'DeviceDetail Battery navigation reads selected-band SQLite rows',
    (t) => _withDetail(
      t,
      dbName: 'battery_route.db',
      serial: 'W5AB12CD34',
      family: 'gen5',
      name: 'WHOOP 5.0',
      deviceId: '',
      seed: (_, _) => LocalDb.insertBandBatterySample(
        ts: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        deviceId: LocalDb.kPrimaryDeviceId,
        resolutionPct: 0.1,
        batteryPct: 47,
        charging: false,
        source: 'accepted_poll',
        physicalBandId: 'W5AB12CD34',
        timestampDomain: 'phone_utc',
      ),
      body: (_) async {
        await t.ensureVisible(find.text('Battery'));
        await t.pumpAndSettle();
        await t.tap(find.text('Battery'));
        await t.pump();
        await t.runAsync(
          () => LocalDb.recentBandBatterySamples(physicalBandId: 'W5AB12CD34'),
        );
        await t.pumpAndSettle();
        expect(find.byType(BatteryUsageScreen), findsOneWidget);
        expect(find.text('47%'), findsOneWidget);
        final reportBtn = find.text('Report shorter battery life');
        await _scrollTo(t, reportBtn);
        await t.tap(reportBtn);
        await t.pumpAndSettle();
        expect(find.byType(BatteryReportScreen), findsOneWidget);
      },
    ),
  );

  // why: verify preparing state, zip archive policy, opt-in logs, and share
  // success/cancel/failure feedback on BatteryReportScreen.
  for (final (result, message, logs) in const [
    ('target', 'Report shared.', true),
    ('', 'Sharing cancelled. Your report has not been sent.', false),
    ('fail', 'Could not prepare or share the report. Please try again.', false),
  ]) {
    testWidgets(
      'focused report outcome $result keeps reviewed archive policy',
      (t) async {
        final tmp = (await t.runAsync(
          () => Directory.systemTemp.createTemp('battery-ui-report-'),
        ))!;
        final oldPaths = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _ReportPaths(tmp.path);
        final app = AppState.forTesting()
          ..deviceId = '12345678-1234-1234-1234-123456789abc';
        final (entered, release, shared) = (await t.runAsync(
          () async => (Completer<void>(), Completer<void>(), Completer<void>()),
        ))!;
        var calls = 0, logReads = 0;
        debugReportStorageStep = (step) async {
          if (step == ReportStorageStep.zip) {
            entered.complete();
            await release.future;
          }
        };
        debugReportRecentLog = () async {
          logReads++;
          return 'UI_OPTED_ACTIVITY';
        };
        const ch = MethodChannel('dev.fluttercommunity.plus/share');
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, (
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
          final ev =
              jsonDecode(utf8.decode(zip.findFile('battery.json')!.content))
                  as Map;
          expect(
            (ev['app_version'], ev['physical_band_id']),
            ('0.14.0+86', 'W5AB12CD34'),
          );
          shared.complete();
          if (result == 'fail') throw PlatformException(code: 'share-refused');
          return result;
        });
        try {
          await pumpPair(
            t,
            const BatteryReportScreen(
              query: (band: 'W5AB12CD34', from: 100, to: 400),
              rows: [],
            ),
            wrap: (c) =>
                ChangeNotifierProvider<AppState>.value(value: app, child: c),
          );
          final box = find.byType(CheckboxListTile);
          await _scrollTo(t, box, align: 0.5);
          if (logs) {
            await t.tap(box);
            await t.pumpAndSettle();
          }
          await _scrollTo(t, find.text('Prepare report'));
          final btn = t.widget<BigButton>(
            find.widgetWithText(BigButton, 'Prepare report'),
          );
          await t.runAsync(() async {
            btn.onTap!();
          });
          await t.runAsync(
            () => entered.future.timeout(const Duration(seconds: 5)),
          );
          await t.pumpAndSettle();
          expect(find.text('Preparing report…'), findsWidgets);
          release.complete();
          await t.runAsync(
            () => shared.future.timeout(const Duration(seconds: 5)),
          );
          await t.pumpAndSettle();
          expect((calls, logReads), (1, logs ? 1 : 0));
          await _scrollTo(t, find.text(message), d: -100);
          expect(find.text(message), findsOneWidget);
        } finally {
          if (!release.isCompleted) release.complete();
          debugReportStorageStep = null;
          debugReportRecentLog = null;
          t.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
          await t.pumpWidget(const SizedBox());
          app.dispose();
          PathProviderPlatform.instance = oldPaths;
          await t.runAsync(() => tmp.delete(recursive: true));
        }
      },
    );
  }

  // why: consent preview must disclose optional activity-log health details in
  // English and German, and German drain formatting must keep comma decimals.
  testWidgets(
    'report consent preview disclosure (en/de) and German drain formatting',
    (t) async {
      for (final (locale, preview, excluded, disclosure) in const [
        (
          Locale('en'),
          'Preview report contents',
          'Heart rate and sleep data: not included',
          'Application activity logs may contain health details (such as sleep duration) and device identifiers. Only recent retained history is included.',
        ),
        (
          Locale('de'),
          'Berichtsinhalt ansehen',
          'Herzfrequenz- und Schlafdaten: nicht enthalten',
          'Anwendungsprotokolle können Gesundheitsdetails (z. B. Schlafdauer) und Gerätekennungen enthalten. Nur der zuletzt gespeicherte Verlauf ist enthalten.',
        ),
      ]) {
        await pumpPair(
          t,
          const BatteryReportScreen(
            query: (band: 'BANDA17', from: 10, to: 20),
            rows: [],
          ),
          locale: locale,
          size: const Size(412, 1100),
        );
        await _scrollTo(t, find.text(preview), d: 400);
        await t.tap(find.text(preview));
        await t.pumpAndSettle();
        expect(find.text(excluded), findsOneWidget);
        await t.ensureVisible(find.byType(CheckboxListTile));
        await t.tap(find.byType(CheckboxListTile));
        await t.pumpAndSettle();
        expect(find.text(excluded), findsNothing);
        expect(find.text(disclosure), findsNWidgets(2));
        await t.pumpWidget(const SizedBox());
      }
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final rows = [
        for (var h = 0; h < 5; h++)
          _row(
            now - h * 3600,
            60.0 + h * 2,
            fw: '50.1.3',
            obsAt: now - 4 * 3600,
            domain: 'phone_utc',
          ),
      ];
      await pumpPair(
        t,
        BatteryUsageScreen(physicalBandId: 'BANDA17', read: (_) async => rows),
        locale: const Locale('de'),
        size: const Size(412, 1600),
      );
      expect(find.text('Täglicher Verbrauch: 48,0 Punkte'), findsNWidgets(2));
      expect(
        find.text('Über 4 beobachtete Stunden · 5 Messungen'),
        findsNWidgets(2),
      );
      expect(find.text('Aktualisiert vor 0 Min.'), findsOneWidget);
      expect(
        find.textContaining(
          RegExp(r'^Bei diesem Verbrauch noch etwa (29|30) Stunden$'),
        ),
        findsOneWidget,
      );
      expect(find.text('Letzte 14 Tage'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );

  // why: same-query refresh masks both firmware comparison slots in place with
  // SkeletonBars without vertical shift, while range/band changes clear them.
  testWidgets(
    'same-query refresh masks firmware slots without shifting geometry',
    (t) async {
      final key = GlobalKey(), semantics = t.ensureSemantics();
      try {
        final n = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        List<Map<String, dynamic>> rows(double rate) => [
          for (var h = 0; h < 10; h++)
            _row(
              n - h * 3600,
              60.0 + h * (h < 5 ? rate : rate + 1),
              fw: h < 5 ? '50.1.3' : '50.0.9',
              obsAt: n - (h < 5 ? 4 : 9) * 3600,
              domain: h < 5 ? 'phone_utc' : 'strap_utc',
            ),
        ];
        final (pending, setBand) = await _pumpControlled(
          t,
          key: key,
          size: const Size(412, 1600),
        );
        Future<void> done(List<Map<String, dynamic>> r) async {
          pending.last.$2.complete(r);
          await t.pumpAndSettle();
        }

        await done(rows(2));
        final head = find.text('Compared with earlier firmware');
        await t.ensureVisible(head);
        await t.pumpAndSettle();
        final comp = find
            .ancestor(of: head, matching: find.byType(Column))
            .first;
        final drains = find.descendant(
          of: comp,
          matching: find.textContaining('Daily drain:'),
        );
        final bars = find.descendant(
          of: comp,
          matching: find.byType(SkeletonBar),
        );
        final foot = find.text(
          'Observed association does not establish that firmware caused a change.',
        );
        double span() => t.getTopLeft(foot).dy - t.getTopLeft(head).dy;
        List<String?> labels() =>
            t.widgetList<Text>(drains).map((w) => w.data).toList();

        expect(labels(), [
          'Daily drain: 48.0 points',
          'Daily drain: 72.0 points',
        ]);
        final before = span();
        await t.tap(find.bySemanticsLabel('Refresh'));
        await t.pumpAndSettle();
        expect((pending.length, span()), (2, before));
        expect(drains.hitTestable(), findsNothing);
        expect(find.bySemanticsLabel('Daily drain: 72.0 points'), findsNothing);
        expect(bars, findsNWidgets(6));
        expect(
          await _pixelsAt(t, key, [
            for (var i = 0; i < 6; i++) t.getCenter(bars.at(i)),
          ]),
          List.filled(6, 0x232D3BFF),
        );
        await done(rows(1));
        expect(labels(), [
          'Daily drain: 24.0 points',
          'Daily drain: 48.0 points',
        ]);
        expect(span(), before);

        await _selectDays(t, 7);
        expect(
          (pending.last.$1.to - pending.last.$1.from, pending.length),
          (7 * 86400, 3),
        );
        expect(drains, findsNothing);
        expect(bars, findsNothing);
        await done(rows(1));
        setBand('BANDB29');
        await t.pumpAndSettle();
        expect((pending.last.$1.band, pending.length), ('BANDB29', 4));
        expect(drains, findsNothing);
        await done([]);
        await t.pumpWidget(const SizedBox());
      } finally {
        semantics.dispose();
      }
    },
  );

  // why: stale async completions must never overwrite a newer band/range query,
  // errors must offer retry, and freshness expiry reloads until disposed.
  testWidgets(
    'reader rejects obsolete completions, retries errors, and expires cleanly',
    (t) async {
      final (pending, setBand) = await _pumpControlled(t);
      expect(pending.single.$1.band, 'BANDA17');
      setBand('BANDB29');
      await t.pump();
      final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      pending.last.$2.complete([
        _row(ts, 37.0, charging: null, band: 'BANDB29'),
      ]);
      await t.pumpAndSettle();
      expect(find.text('37%'), findsOneWidget);
      pending.first.$2.complete([_row(ts, 91.0)]);
      await t.pumpAndSettle();
      expect(find.text('37%'), findsOneWidget);
      expect(find.text('91%'), findsNothing);

      await _selectDays(t, 7);
      pending.last.$2.completeError(StateError('read refused'));
      await t.pumpAndSettle();
      final retry = find.text('Retry');
      await _scrollTo(t, retry, d: -300, align: 0.5);
      expect(retry, findsOneWidget);
      expect(find.text('37%'), findsNothing);
      await t.tap(retry);
      await t.pump();
      expect(pending, hasLength(4));
      pending.last.$2.complete([]);
      await t.pumpAndSettle();
      expect(find.text('No recent reading'), findsOneWidget);
      await t.pumpWidget(const SizedBox());

      var reads = 0;
      await pumpPair(
        t,
        BatteryUsageScreen(
          physicalBandId: 'BANDA17',
          read: (_) async {
            reads++;
            return [
              _row(
                DateTime.now().millisecondsSinceEpoch ~/ 1000,
                47.0,
                src: 'accepted_poll',
              ),
            ];
          },
        ),
      );
      expect(reads, 1);
      await t.pump(const Duration(minutes: 30, seconds: 1));
      await t.pumpAndSettle();
      expect(reads, 2);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(hours: 1));
      expect(reads, 2);
    },
  );

  // why: an invalid all-zero pairing serial queries unattributed history and
  // withholds current charge percentage and charging state.
  testWidgets(
    'unusable serial queries unattributed history and withholds current charge',
    (t) async {
      BatteryUsageQuery? query;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await pumpPair(
        t,
        BatteryUsageScreen(
          physicalBandId: '0000000000',
          read: (q) async {
            query = q;
            return [
              {
                ..._row(now, 62.0, charging: 1, src: 'accepted_event'),
                'physical_band_id': null,
              },
            ];
          },
        ),
      );
      expect(query?.band, isNull);
      expect(find.text('Unattributed history'), findsWidgets);
      expect(find.text('62%'), findsNothing);
      expect(find.text('Charging'), findsNothing);
      expect(find.text('No recent reading'), findsOneWidget);
      expect(find.text('—'), findsNWidgets(2));
      await t.pumpWidget(const SizedBox());
    },
  );

  // why: DeviceDetail must clear cached forecasts on expiry or charging, keep
  // them on accepted null-charging polls, and cancel timers on dispose.
  for (final transition in const ['expiry', 'unknown', 'charging', 'dispose']) {
    testWidgets(
      'mounted DeviceDetail invalidates forecast on $transition',
      (t) => _withDetail(
        t,
        dbName: 'battery_detail_invalidation.db',
        serial: 'W4AB12CD34',
        drainAfter: transition != 'dispose',
        seed: (app, db) async {
          app.engine.debugInstallFakeLink(
            remoteId: 'AA:BB:CC:DD:EE:FF',
            band: BandProfile.gen4,
            armDrains: false,
            onWrite: (Uint8List raw) async {
              final inner = parseFrame(raw, profile: BandProfile.gen4)!.inner;
              app.engine.debugAbsorbDecoded(
                Decoded('cmd_response', {
                  'opcode': inner[2],
                  'req_seq': inner[1],
                  'cmd_status': 1,
                  'clock_epoch': DateTime.now().millisecondsSinceEpoch ~/ 1000,
                }),
              );
              return true;
            },
          );
          expect(
            await app.engine.debugBootstrapAfterRegistration().timeout(
              const Duration(seconds: 10),
            ),
            isTrue,
          );
          app.engine.debugAbsorbDecoded(
            Decoded('cmd_response', {
              'hello': HelloInfo(serial: 'W4AB12CD34', batteryPct: 60),
            }),
          );
          await pumpEventQueue(times: 40);
          await db.delete('band_battery');
          final n = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 2;
          for (var h = 0; h < 5; h++) {
            await LocalDb.insertBandBatterySample(
              ts: n - h * 3600,
              deviceId: LocalDb.kPrimaryDeviceId,
              resolutionPct: 0.1,
              batteryPct: 60.0 + h * 2,
              charging: false,
              source: 'accepted_event',
              physicalBandId: 'W4AB12CD34',
              timestampDomain: 'strap_utc',
            );
          }
        },
        body: (app) async {
          await t.runAsync(() => LocalDb.recentBandBatterySamples());
          await t.pumpAndSettle();
          final estimate = find.textContaining(RegExp(r'about \d+ h left'));
          expect(estimate, findsOneWidget);
          if (transition == 'dispose') return;
          if (transition == 'expiry') {
            await t.tap(find.text('Battery'));
            await t.pump();
            await t.runAsync(() => LocalDb.recentBandBatterySamples());
            await t.pumpAndSettle();
            await t.pump(const Duration(minutes: 30, seconds: 1));
            Navigator.of(t.element(find.byType(BatteryUsageScreen))).pop();
            await t.pumpAndSettle();
          } else {
            await t.runAsync(() async {
              final before = app.batteryEvidenceRevision,
                  accepted = Completer<void>();
              void onAccepted() {
                if (app.batteryEvidenceRevision != before &&
                    !accepted.isCompleted)
                  accepted.complete();
              }

              app.addListener(onAccepted);
              try {
                app.engine.debugAbsorbDecoded(
                  transition == 'unknown'
                      ? Decoded('cmd_response', {'battery_pct': 59.0})
                      : Decoded('event', {
                          'battery_pct': 59.0,
                          'charging': true,
                          'ts_epoch':
                              DateTime.now().millisecondsSinceEpoch ~/ 1000,
                        }),
                );
                await accepted.future.timeout(const Duration(seconds: 10));
                final latest = (await LocalDb.recentBandBatterySamples(
                  physicalBandId: 'W4AB12CD34',
                )).first;
                expect(
                  latest['charging'],
                  transition == 'unknown' ? isNull : 1,
                );
              } finally {
                app.removeListener(onAccepted);
              }
            });
            await t.pumpAndSettle();
          }
          expect(
            estimate,
            transition == 'unknown' ? findsOneWidget : findsNothing,
          );
        },
      ),
    );
  }
}
