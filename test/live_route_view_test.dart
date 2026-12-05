// The live route on a workout screen, and the lat/lng→unit-box projection it
// shares with the summary.
//
// Two things are pinned here:
//   1. latLngsToUnitBox: the ONE projection both the live screen and the
//      summary draw through, so a route looks the same before and after a run,
//      and a degenerate input never normalises to NaN.
//   2. LiveRouteView honours the map-tiles consent: OFF (the default) it draws
//      the route with NO network and offers a one-tap control; ON it shows the
//      interactive basemap with the required tile credit. Fetching a tile is
//      the app's one outbound-location path, so this gate is load-bearing.

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/gps/route_math.dart' show latLngsToUnitBox;
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/live_map.dart';
import 'package:openstrap_edge/ui2/activity/tiles.dart'
    show setMapTilesAllowed;
import 'package:openstrap_edge/ui2/paint_activity.dart' show RouteMap;
import 'package:openstrap_edge/ui2/ui2.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('latLngsToUnitBox', () {
    test('fewer than two points draws nothing', () {
      expect(latLngsToUnitBox(const []), isEmpty);
      expect(latLngsToUnitBox([const LatLng(1, 1)]), isEmpty);
    });

    test('a degenerate box (one spot) is empty, never NaN', () {
      final pts = List.filled(5, const LatLng(51.5, -0.1));
      expect(latLngsToUnitBox(pts), isEmpty);
    });

    test('every projected point lands inside the 0..1 box', () {
      final box = latLngsToUnitBox(const [
        LatLng(51.50, -0.12),
        LatLng(51.52, -0.10),
        LatLng(51.51, -0.14),
      ]);
      expect(box, hasLength(3));
      for (final o in box) {
        expect(o.dx, inInclusiveRange(0, 1));
        expect(o.dy, inInclusiveRange(0, 1));
        expect(o.dx.isFinite && o.dy.isFinite, isTrue);
      }
    });

    test('north is up: a higher latitude projects to a smaller y', () {
      final box = latLngsToUnitBox(const [
        LatLng(10.0, 0.0), // south
        LatLng(20.0, 0.0), // north
      ]);
      expect(box.last.dy, lessThan(box.first.dy));
    });
  });

  group('LiveRouteView consent gate', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues(const {});
      await Prefs.ensureLoaded();
    });

    final path = const [LatLng(51.50, -0.12), LatLng(51.51, -0.11)];

    Future<void> pump(WidgetTester t) async {
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 300,
              height: 150,
              child: LiveRouteView(
                path: path,
                current: path.last,
                line: const Color(0xFF2196F3),
                pinStart: const Color(0xFF4CAF50),
                pinEnd: const Color(0xFFF44336),
                pinInk: const Color(0xFFFFFFFF),
              ),
            ),
          ),
        ),
      ));
      await t.pump();
    }

    bool hasPaintedRoute(WidgetTester t) => t
        .widgetList(find.byWidgetPredicate(
            (w) => w is CustomPaint && w.painter is RouteMap))
        .isNotEmpty;

    testWidgets('consent off: painted route, no tiles, offers the map',
        (t) async {
      setMapTilesAllowed(false);
      await pump(t);
      expect(hasPaintedRoute(t), isTrue,
          reason: 'with tiles off the route is painted, no network');
      expect(find.byType(FlutterMap), findsNothing);
      expect(find.text('Show streets map'), findsOneWidget);
    });

    testWidgets('consent on: interactive map with the tile credit', (t) async {
      setMapTilesAllowed(true);
      await pump(t);
      expect(find.byType(FlutterMap), findsOneWidget);
      expect(find.byType(RichAttributionWidget), findsOneWidget,
          reason: 'the tile licence requires the credit control to be present');
      expect(find.text('Show streets map'), findsNothing);
      expect(hasPaintedRoute(t), isFalse);
    });

    testWidgets('tapping the control turns the basemap on', (t) async {
      setMapTilesAllowed(false);
      await pump(t);
      expect(find.byType(FlutterMap), findsNothing);

      await t.tap(find.text('Show streets map'));
      await t.pump();
      expect(find.byType(FlutterMap), findsOneWidget,
          reason: 'the control flips the consent and shows the map');
    });

    testWidgets('no route and no fallback renders nothing', (t) async {
      setMapTilesAllowed(true);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const Scaffold(
          body: SizedBox(
            width: 300,
            height: 150,
            child: LiveRouteView(
              path: [],
              line: Color(0xFF2196F3),
              pinStart: Color(0xFF4CAF50),
              pinEnd: Color(0xFFF44336),
              pinInk: Color(0xFFFFFFFF),
            ),
          ),
        ),
      ));
      await t.pump();
      expect(find.byType(FlutterMap), findsNothing);
      expect(find.text('Show streets map'), findsNothing);
      expect(hasPaintedRoute(t), isFalse);
    });
  });
}
