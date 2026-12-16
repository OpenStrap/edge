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
import 'package:openstrap_edge/notify/battery_usage.dart' show batteryUsageMaxSamples;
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

Future<(ByteData, int)> _renderBytes(
  WidgetTester t,
  GlobalKey key,
  ui.ImageByteFormat fmt,
) async => (await t.runAsync(() async {
  final img =
      await (key.currentContext!.findRenderObject() as RenderRepaintBoundary)
          .toImage(pixelRatio: 1);
  final data = (await img.toByteData(format: fmt))!;
  final w = img.width;
  img.dispose();
  return (data, w);
}))!;

Future<void> _capture(WidgetTester t, GlobalKey key, String name) async {
  final dir = Platform.environment['BATTERY_CAPTURE_DIR'];
  if (dir == null) return;
  final (bytes, _) = await _renderBytes(t, key, ui.ImageByteFormat.png);
  await t.runAsync(() async {
    await Directory(dir).create(recursive: true);
    await File('$dir/$name.png').writeAsBytes(bytes.buffer.asUint8List());
  });
}

Future<List<int>> _pixelsAt(
  WidgetTester t,
  GlobalKey key,
  List<Offset> pts,
) async {
  final (bytes, w) = await _renderBytes(t, key, ui.ImageByteFormat.rawRgba);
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
  if (align != null) {
    await Scrollable.ensureVisible(t.element(f), alignment: align);
  }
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
  'battery_pct': pct, 'resolution_pct': 1.0,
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
  required Future<void> Function(AppState app, GlobalKey key) body,
  bool drainAfter = false,
}) async {
  SharedPreferences.setMockInitialValues({});
  final spies = PlatformSpies();
  late AppState app;
  final key = GlobalKey();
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
      wrap: (c) => RepaintBoundary(
        key: key,
        child: ChangeNotifierProvider<AppState>.value(value: app, child: c),
      ),
    );
    await body(app, key);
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

  // why: extra tests pin the approved screen's actual surfaces, honest states, and large-text layout under the inherited themes.
  for (final (name, brightness, scale, kind) in const [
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
      final rows = [
        if (kind != 'empty')
          for (var h = 0; h < 49; h++)
            _row(
              now - (h + (kind == 'stale' ? 48 : 0)) * 3600,
              62.0 + h * 38 / 48,
              charging: kind == 'charging' ? 1 : 0,
              band: 'W5AB12CD34',
              fw: kind == 'unknown' ? null : '50.40.1.0',
              obsAt: now - 48 * 3600,
              src: 'accepted_poll',
              domain: 'phone_utc',
            ),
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
      );
      expect(find.text('Band battery'), findsOneWidget);
      expect(
        find.text(kind == 'empty' ? 'No recent reading' : '62%'),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
      await _capture(t, key, name);
      final reportBtn = find.text('Report shorter battery life');
      await _scrollTo(t, reportBtn);
      await _capture(t, key, '$name-usage-details');
      await t.tap(reportBtn);
      await t.pumpAndSettle();
      expect(find.byType(BatteryReportScreen), findsOneWidget);
      await _capture(t, key, '$name-report');
      final review = find.text('Review what you share');
      await _scrollTo(t, review, align: 0.1);
      expect(review, findsOneWidget);
      await _capture(t, key, '$name-report-review');
      await _scrollTo(t, find.text('Back to battery usage'));
      await _capture(t, key, '$name-report-actions');
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  // why: extra test proves the shipped DeviceDetail state owner wires Battery to the real reader and report route.
  // Subsumes the RED-phase Battery row tap test (DeviceDetail builds DeviceDetailView with onBattery).
  testWidgets(
    'shipped DeviceDetail Battery navigation reads selected-band SQLite rows',
    (t) => _withDetail(
      t,
      dbName: 'battery_real_route.db',
      serial: 'W5AB12CD34',
      family: 'gen5',
      name: 'WHOOP 5.0',
      deviceId: '',
      seed: (_, _) => LocalDb.insertBandBatterySample(
        ts: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        deviceId: LocalDb.kPrimaryDeviceId,
        resolutionPct: 0.1, batteryPct: 47,
        charging: false,
        source: 'accepted_poll',
        physicalBandId: 'W5AB12CD34',
        timestampDomain: 'phone_utc',
      ),
      body: (_, key) async {
        await t.ensureVisible(find.text('Battery'));
        await t.pumpAndSettle();
        await _capture(t, key, 'built-band-detail');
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
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 300)),
        );
      },
    ),
  );

  // why: extra tests exercise the real preparing/share handler, privacy inventory, and OS success/cancel/failure without a real share target.
  for (final (result, message, logs) in const [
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
        final key = GlobalKey();
        try {
          await pumpPair(
            t,
            const BatteryReportScreen(
              query: (band: 'W5AB12CD34', from: 100, to: 400),
              rows: [],
            ),
            wrap: (c) => RepaintBoundary(
              key: key,
              child: ChangeNotifierProvider<AppState>.value(
                value: app,
                child: c,
              ),
            ),
          );
          final box = find.byType(CheckboxListTile);
          await _scrollTo(t, box, align: 0.5);
          if (logs) {
            await t.tap(box);
            await t.pumpAndSettle();
          }
          expect(t.widget<CheckboxListTile>(box).value, logs);
          final prep = find.text('Prepare report');
          await _scrollTo(t, prep);
          expect(t.getCenter(prep).dy, lessThan(915));
          final btn = t.widget<BigButton>(
            find.widgetWithText(BigButton, 'Prepare report'),
          );
          expect(btn.onTap, isNotNull);
          await t.runAsync(() async {
            btn.onTap!();
          });
          await t.runAsync(
            () => entered.future.timeout(const Duration(seconds: 5)),
          );
          await t.pumpAndSettle();
          expect(find.text('Preparing report…'), findsWidgets);
          await _capture(t, key, 'report-preparing-$result');
          release.complete();
          await t.runAsync(
            () => shared.future.timeout(const Duration(seconds: 5)),
          );
          await t.pumpAndSettle();
          expect((calls, logReads), (1, logs ? 1 : 0));
          await _scrollTo(t, find.text(message), d: -100);
          expect(find.text(message), findsOneWidget);
          await _capture(t, key, 'report-outcome-$result');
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

  // why: F1 consent must describe the whole opted-in application log before collection across default and translated locales.
  // catches: an unconditional sleep-data exclusion after activity opt-in.
  for (final (locale, preview, excluded, disclosure, capture) in const [
    (
      Locale('en'),
      'Preview report contents',
      'Heart rate and sleep data: not included',
      'Application activity logs may contain health details (such as sleep duration) and device identifiers. Only recent retained history is included.',
      true,
    ),
    (
      Locale('de'),
      'Berichtsinhalt ansehen',
      'Herzfrequenz- und Schlafdaten: nicht enthalten',
      'Anwendungsprotokolle können Gesundheitsdetails (z. B. Schlafdauer) und Gerätekennungen enthalten. Nur der zuletzt gespeicherte Verlauf ist enthalten.',
      false,
    ),
  ]) {
    testWidgets(
      'report preview discloses optional health details (${locale.languageCode})',
      (t) async {
        final key = GlobalKey();
        await pumpPair(
          t,
          const BatteryReportScreen(
            query: (band: 'BANDA17', from: 10, to: 20),
            rows: [],
          ),
          locale: locale,
          size: const Size(412, 1100),
          wrap: (c) => RepaintBoundary(key: key, child: c),
        );
        await _scrollTo(t, find.text(preview), d: 400);
        await t.tap(find.text(preview));
        await t.pumpAndSettle();
        final off = find.text(excluded);
        expect(off, findsOneWidget);
        await t.ensureVisible(off);
        await t.pumpAndSettle();
        if (capture) await _capture(t, key, 'report-logs-off');
        final box = find.byType(CheckboxListTile);
        await t.ensureVisible(box);
        await t.tap(box);
        await t.pumpAndSettle();
        expect(off, findsNothing);
        final on = find.text(disclosure);
        expect(on, findsNWidgets(2));
        await t.ensureVisible(on.last);
        await t.pumpAndSettle();
        if (capture) await _capture(t, key, 'report-logs-on');
        await t.pumpWidget(const SizedBox());
      },
    );
  }

  // why: direct l10n replacement must preserve comma-decimal drain formatting and dynamic parameter order.
  testWidgets(
    'German locale keeps comma-decimal drain and dynamic parameter order',
    (t) async {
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

  // why: F3 two same-firmware windows must keep their three-line geometry during refresh.
  // catches: DISTINCT-firmware counts and one-bar placeholders moving lower sections.
  testWidgets(
    'same query refresh retains both firmware window slots while masking values',
    (t) async {
      final key = GlobalKey();
      final semantics = t.ensureSemantics();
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
        List<String?> labels() =>
            t.widgetList<Text>(drains).map((w) => w.data).toList();
        final foot = find.text(
          'Observed association does not establish that firmware caused a change.',
        );
        double span() => t.getTopLeft(foot).dy - t.getTopLeft(head).dy;
        void expectCleared() {
          expect(find.text('50.1.3'), findsNothing);
          expect(drains, findsNothing);
          expect(bars, findsNothing);
        }

        expect(labels(), [
          'Daily drain: 48.0 points',
          'Daily drain: 72.0 points',
        ]);
        expect(
          find.bySemanticsLabel('Daily drain: 72.0 points'),
          findsOneWidget,
        );
        final before = span();
        await _capture(t, key, 'refresh-settled');
        await t.tap(find.bySemanticsLabel('Refresh'));
        await t.pumpAndSettle();
        expect((pending.length, span()), (2, before));
        expect(labels(), [
          'Daily drain: 48.0 points',
          'Daily drain: 72.0 points',
        ]);
        expect(drains.hitTestable(), findsNothing);
        expect(find.bySemanticsLabel('Daily drain: 72.0 points'), findsNothing);
        expect(bars, findsNWidgets(6));
        // P.dark.line is #232D3B: sample actual painted centers, not widget presence.
        expect(
          await _pixelsAt(t, key, [
            for (var i = 0; i < 6; i++) t.getCenter(bars.at(i)),
          ]),
          List.filled(6, 0x232D3BFF),
        );
        await _capture(t, key, 'refresh-pending');
        await done(rows(1));
        expect(labels(), [
          'Daily drain: 24.0 points',
          'Daily drain: 48.0 points',
        ]);
        expect(span(), before);
        await _capture(t, key, 'refresh-updated');
        await _selectDays(t, 7);
        expect(
          (pending.last.$1.to - pending.last.$1.from, pending.length),
          (7 * 86400, 3),
        );
        expectCleared();
        await _capture(t, key, 'range-query-pending');
        await done(rows(1));
        expect(labels(), [
          'Daily drain: 24.0 points',
          'Daily drain: 48.0 points',
        ]);
        setBand('BANDB29');
        await t.pumpAndSettle();
        expect((pending.last.$1.band, pending.length), ('BANDB29', 4));
        expectCleared();
        await _capture(t, key, 'band-query-pending');
        await done([]);
        await t.pumpWidget(const SizedBox());
      } finally {
        semantics.dispose();
      }
    },
  );

  // why: extra test prevents obsolete physical-band/range requests showing another band's battery or overwriting retry state.
  testWidgets(
    'actual reader owner rejects obsolete band and range completions',
    (t) async {
      final (pending, setBand) = await _pumpControlled(t);
      expect(pending.single.$1.band, 'BANDA17');
      setBand('BANDB29');
      await t.pump();
      expect(pending.last.$1.band, 'BANDB29');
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
      expect(pending.last.$1.to - pending.last.$1.from, 7 * 86400);
      pending.last.$2.completeError(StateError('read refused'));
      await t.pumpAndSettle();
      final retry = find.text('Retry');
      await _scrollTo(t, retry, d: -300, align: 0.5);
      expect(retry, findsOneWidget);
      expect(t.getCenter(retry).dy, greaterThan(60));
      expect(find.text('37%'), findsNothing);
      await t.tap(retry);
      await t.pump();
      expect(pending, hasLength(4));
      pending.last.$2.complete([]);
      await t.pumpAndSettle();
      expect(find.text('No recent reading'), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );

  // why: extra test witnesses actual expiry refresh; a page left open cannot retain a current estimate indefinitely.
  testWidgets(
    'freshness expiry invokes the real reader owner again and disposal cancels it',
    (t) async {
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

  // why: extra test keeps an all-zero pairing serial from becoming focused-report identity through the read owner.
  testWidgets(
    'unusable pairing serial queries explicitly unattributed history',
    (t) async {
      BatteryUsageQuery? query;
      await pumpPair(
        t,
        BatteryUsageScreen(
          physicalBandId: '0000000000',
          read: (q) async {
            query = q;
            return [];
          },
        ),
      );
      expect(query, isNotNull);
      expect(query!.band, isNull);
      expect(find.text('Unattributed history'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );

  // why: N6 unattributed history has no proven owning band, so Current charge
  // and Charging must abstain rather than display rows.first (AGENTS §3.3).
  testWidgets(
    'unattributed view withholds current charge figure and charging line',
    (t) async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await pumpPair(
        t,
        BatteryUsageScreen(
          physicalBandId: '0000000000',
          read: (_) async => [
            {
              ..._row(now, 62.0, charging: 1, src: 'accepted_event'),
              'physical_band_id': null,
            },
          ],
        ),
      );
      expect(find.text('Unattributed history'), findsWidgets);
      expect(find.text('62%'), findsNothing);
      expect(find.text('Charging'), findsNothing);
      expect(find.text('No recent reading'), findsOneWidget);
      expect(find.text('—'), findsNWidgets(2));
      await t.pumpWidget(const SizedBox());
    },
  );

  for (final transition in const ['expiry', 'unknown', 'charging', 'dispose']) {
    // why: F2 the actual second consumer must invalidate a previously usable estimate.
    // catches: cached DeviceDetail forecast surviving expiry or an accepted unsupported row.
    testWidgets(
      'mounted DeviceDetail invalidates forecast on $transition',
      (t) => _withDetail(
        t,
        dbName: 'battery_detail_fix.db',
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
              resolutionPct: 0.1, batteryPct: 60.0 + h * 2,
              charging: false,
              source: 'accepted_event',
              physicalBandId: 'W4AB12CD34',
              timestampDomain: 'strap_utc',
            );
          }
        },
        body: (app, key) async {
          await t.runAsync(() => LocalDb.recentBandBatterySamples());
          await t.pumpAndSettle();
          final estimate = find.textContaining(RegExp(r'about \d+ h left'));
          expect(estimate, findsOneWidget);
          await _capture(t, key, 'detail-$transition-before');
          if (transition == 'dispose') {
            return; // The widget harness rejects a pending expiry timer at teardown.
          }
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
              final before = app.batteryEvidenceRevision;
              final accepted = Completer<void>();
              void onAccepted() {
                if (app.batteryEvidenceRevision != before &&
                    !accepted.isCompleted) {
                  accepted.complete();
                }
              }

              // The mounted screen registered first, so its forecast read is
              // queued before this listener signals the accepted write.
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
                // This read follows the screen's read on the DB executor.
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
          expect(estimate, transition == 'unknown' ? findsOneWidget : findsNothing);
          await _capture(t, key, 'detail-$transition-after');
        },
      ),
    );
  }

  // why: forecast-only callers (DeviceDetail) pass batteryUsageMaxSamples so
  // SQLite returns at most the forecaster's 400-row budget instead of 20,000.
  test('readBatteryUsage respects an explicit row cap for forecast callers', () async {
    final tmp = await Directory.systemTemp.createTemp('battery-cap-');
    await LocalDb.close();
    LocalDb.dbName = '${tmp.path}/cap.db';
    try {
      final db = await LocalDb.instance;
      final batch = db.batch();
      const start = 1700000000;
      const total = batteryUsageMaxSamples + 5;
      for (var i = 0; i < total; i++) {
        batch.insert('band_battery', {
          'device_id': LocalDb.kPrimaryDeviceId,
          'ts': start + i,
          'battery_pct': 80.0 - i * 0.01,
          'charging': 0,
          'source': 'accepted_event',
          'physical_band_id': 'W5AB12CD34',
        });
      }
      await batch.commit(noResult: true);
      final q = (band: 'W5AB12CD34', from: start, to: start + total);
      final capped = await readBatteryUsage(q, limit: batteryUsageMaxSamples);
      expect(capped, hasLength(batteryUsageMaxSamples));
      expect(capped.first['ts'], start + total - 1);
      expect(capped.last['ts'], start + 5);
      final full = await readBatteryUsage(q);
      expect(full, hasLength(total));
    } finally {
      await LocalDb.close();
      await tmp.delete(recursive: true);
    }
  });
}
