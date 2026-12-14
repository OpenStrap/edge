import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_edge/ui2/profile/battery_usage.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'package:openstrap_edge/ui2/skeleton/skeleton.dart' show SkeletonBar;
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'support/app_state_workout_harness.dart' show PlatformSpies;
import 'support/pair_ui_support.dart';
import 'support/bundled_fonts.dart';

const disclosure =
    'Application activity logs may contain health details (such as sleep duration) and device identifiers. Only recent retained history is included.';
Future<void> capture(WidgetTester t, GlobalKey key, String name) async {
  final dir = Platform.environment['BATTERY_CAPTURE_DIR'];
  if (dir == null) return;
  await t.runAsync(() async {
    final image =
        await (key.currentContext!.findRenderObject() as RenderRepaintBoundary)
            .toImage(pixelRatio: 1);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    await Directory(dir).create(recursive: true);
    await File('$dir/$name.png').writeAsBytes(data!.buffer.asUint8List());
    image.dispose();
  });
}

Future<List<int>> pixelsAt(
  WidgetTester t,
  GlobalKey key,
  List<Offset> points,
) async => (await t.runAsync(() async {
  final image =
      await (key.currentContext!.findRenderObject() as RenderRepaintBoundary)
          .toImage(pixelRatio: 1);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  final pixels = [
    for (final point in points)
      bytes!.getUint32((point.dy.floor() * image.width + point.dx.floor()) * 4),
  ];
  image.dispose();
  return pixels;
}))!;

void main() {
  setUpAll(loadFonts);
  // why: F1 consent must describe the whole opted-in application log before collection.
  // catches: an unconditional sleep-data exclusion after activity opt-in.
  testWidgets(
    'report preview discloses optional health details before collection',
    (t) async {
      final key = GlobalKey();
      await pumpPair(
        t,
        const BatteryReportScreen(
          query: (band: 'BANDA17', from: 10, to: 20),
          rows: [],
        ),
        size: const Size(412, 1100),
        wrap: (c) => RepaintBoundary(key: key, child: c),
      );
      await t.scrollUntilVisible(
        find.text('Preview report contents'),
        400,
        scrollable: find.byType(Scrollable).first,
      );
      await t.tap(find.text('Preview report contents'));
      await t.pumpAndSettle();
      expect(
        find.text('Heart rate and sleep data: not included'),
        findsOneWidget,
      );
      await t.ensureVisible(
        find.text('Heart rate and sleep data: not included'),
      );
      await t.pumpAndSettle();
      await capture(t, key, 'report-logs-off');
      await t.ensureVisible(find.byType(CheckboxListTile));
      await t.tap(find.byType(CheckboxListTile));
      await t.pumpAndSettle();
      expect(
        find.text('Heart rate and sleep data: not included'),
        findsNothing,
      );
      expect(find.text(disclosure), findsNWidgets(2));
      await t.ensureVisible(find.text(disclosure).last);
      await t.pumpAndSettle();
      await capture(t, key, 'report-logs-on');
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
        final pending = <Completer<List<Map<String, dynamic>>>>[];
        final queries = <BatteryUsageQuery>[];
        var band = 'BANDA17';
        late StateSetter update;
        final n = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        List<Map<String, dynamic>> rows(double rate) => [
          for (var h = 0; h < 10; h++)
            {
              'ts': n - h * 3600,
              'battery_pct': 60.0 + h * (h < 5 ? rate : rate + 1),
              'charging': 0,
              'physical_band_id': 'BANDA17',
              'firmware_version': '50.1.3',
              'firmware_observed_at': n - (h < 5 ? 4 : 9) * 3600,
              'timestamp_domain': h < 5 ? 'phone_utc' : 'strap_utc',
            },
        ];
        await pumpPair(
          t,
          StatefulBuilder(
            builder: (context, set) {
              update = set;
              return BatteryUsageScreen(
                physicalBandId: band,
                read: (query) {
                  queries.add(query);
                  final c = Completer<List<Map<String, dynamic>>>();
                  pending.add(c);
                  return c.future;
                },
              );
            },
          ),
          settle: false,
          size: const Size(412, 1600),
          wrap: (c) => RepaintBoundary(key: key, child: c),
        );
        pending.single.complete(rows(2));
        await t.pumpAndSettle();
        await t.ensureVisible(find.text('Compared with earlier firmware'));
        await t.pumpAndSettle();
        final comparison = find
            .ancestor(
              of: find.text('Compared with earlier firmware'),
              matching: find.byType(Column),
            )
            .first;
        final drains = find.descendant(
          of: comparison,
          matching: find.textContaining('Daily drain:'),
        );
        List<String?> labels() =>
            t.widgetList<Text>(drains).map((w) => w.data).toList();
        expect(labels(), [
          'Daily drain: 48.0 points',
          'Daily drain: 72.0 points',
        ]);
        expect(
          find.bySemanticsLabel('Daily drain: 72.0 points'),
          findsOneWidget,
        );
        final footer = find.text(
          'Observed association does not establish that firmware caused a change.',
        );
        double span() =>
            t.getTopLeft(footer).dy -
            t.getTopLeft(find.text('Compared with earlier firmware')).dy;
        final before = span();
        await capture(t, key, 'refresh-settled');
        await t.tap(find.bySemanticsLabel('Refresh'));
        await t.pumpAndSettle();
        expect(pending, hasLength(2));
        expect(span(), before);
        expect(labels(), [
          'Daily drain: 48.0 points',
          'Daily drain: 72.0 points',
        ]);
        expect(drains.hitTestable(), findsNothing);
        expect(find.bySemanticsLabel('Daily drain: 72.0 points'), findsNothing);
        final bars = find.descendant(
          of: comparison,
          matching: find.byType(SkeletonBar),
        );
        expect(bars, findsNWidgets(6));
        // P.dark.line is #232D3B: sample actual painted centers, not widget presence.
        expect(
          await pixelsAt(t, key, [
            for (var i = 0; i < 6; i++) t.getCenter(bars.at(i)),
          ]),
          List.filled(6, 0x232D3BFF),
        );
        await capture(t, key, 'refresh-pending');
        pending.last.complete(rows(1));
        await t.pumpAndSettle();
        expect(labels(), [
          'Daily drain: 24.0 points',
          'Daily drain: 48.0 points',
        ]);
        expect(span(), before);
        await capture(t, key, 'refresh-updated');
        await t.scrollUntilVisible(find.byType(DropdownButton<int>), 400);
        await t.tap(find.byType(DropdownButton<int>));
        await t.pumpAndSettle();
        await t.tap(find.text('Last 7 days').last);
        await t.pumpAndSettle();
        expect(queries.last.to - queries.last.from, 7 * 86400);
        expect(pending, hasLength(3));
        expect(find.text('50.1.3'), findsNothing);
        expect(drains, findsNothing);
        expect(bars, findsNothing);
        await capture(t, key, 'range-query-pending');
        pending.last.complete(rows(1));
        await t.pumpAndSettle();
        expect(labels(), [
          'Daily drain: 24.0 points',
          'Daily drain: 48.0 points',
        ]);
        update(() => band = 'BANDB29');
        await t.pumpAndSettle();
        expect(queries.last.band, 'BANDB29');
        expect(pending, hasLength(4));
        expect(find.text('50.1.3'), findsNothing);
        expect(drains, findsNothing);
        expect(bars, findsNothing);
        await capture(t, key, 'band-query-pending');
        pending.last.complete([]);
        await t.pumpAndSettle();

        await t.pumpWidget(const SizedBox());
      } finally {
        semantics.dispose();
      }
    },
  );
  for (final transition in ['expiry', 'unknown', 'charging', 'dispose']) {
    // why: F2 the actual second consumer must invalidate a previously usable estimate.
    // catches: cached DeviceDetail forecast surviving expiry or an accepted unsupported row.
    testWidgets('mounted DeviceDetail invalidates forecast on $transition', (
      t,
    ) async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      final spies = PlatformSpies();
      late AppState app;
      final key = GlobalKey();
      await t.runAsync(() async {
        app = AppState.forTesting()
          ..paired = PairedDevice(
            'AA:BB:CC:DD:EE:FF',
            'W4AB12CD34',
            generation: 'gen4',
          );
        await LocalDb.close();
        LocalDb.dbName = 'battery_detail_fix.db';
        final db = await LocalDb.instance;
        await db.delete('band_battery');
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
            batteryPct: 60.0 + h * 2,
            charging: false,
            source: 'accepted_event',
            physicalBandId: 'W4AB12CD34',
            timestampDomain: 'strap_utc',
          );
        }
      });
      const band = HealthSource(
        name: 'WHOOP',
        kind: 'Band',
        tier: SourceTier.beatToBeat,
        icon: Icons.watch,
        isBand: true,
        family: 'gen4',
      );
      await pumpPair(
        t,
        const DeviceDetail(band),
        size: const Size(412, 1100),
        wrap: (c) => RepaintBoundary(
          key: key,
          child: ChangeNotifierProvider<AppState>.value(value: app, child: c),
        ),
      );
      await t.runAsync(() => LocalDb.recentBandBatterySamples());
      await t.pumpAndSettle();
      final estimate = find.textContaining(RegExp(r'about \d+ h left'));
      expect(estimate, findsOneWidget);
      await capture(t, key, 'detail-$transition-before');
      if (transition == 'dispose') {
        await t.pumpWidget(const SizedBox());
        app.dispose();
        spies.dispose();
        await t.runAsync(LocalDb.close);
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
          app.engine.debugAbsorbDecoded(
            transition == 'unknown'
                ? Decoded('cmd_response', {'battery_pct': 59.0})
                : Decoded('event', {
                    'battery_pct': 59.0,
                    'charging': true,
                    'ts_epoch': DateTime.now().millisecondsSinceEpoch ~/ 1000,
                  }),
          );
          await pumpEventQueue(times: 40);
          final latest = (await LocalDb.recentBandBatterySamples(
            physicalBandId: 'W4AB12CD34',
          )).first;
          expect(latest['charging'], transition == 'unknown' ? isNull : 1);
        });
        await t.pumpAndSettle();
      }
      expect(estimate, findsNothing);
      await capture(t, key, 'detail-$transition-after');
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(hours: 1));
      app.dispose();
      spies.dispose();
      await t.runAsync(LocalDb.close);
    });
  }
}
