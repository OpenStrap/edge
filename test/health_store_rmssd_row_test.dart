// The Apple Health page lists iOS 27's RMSSD type as its own row, so a denied
// RMSSD no longer hides behind the SDNN's "Allowed".
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/profile/health_store.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';

class _AppleApp extends AppState {
  _AppleApp() : super.forTesting();
  @override
  bool get healthIsApple => true;
  @override
  String get healthStoreName => 'Apple Health';
  @override
  Future<void> refreshHealthPermissions() async {}
}

void main() {
  Future<void> pump(
      WidgetTester t, Map<String, HealthWriteAuth> permissions) async {
    t.view.physicalSize = const Size(1170, 6000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = _AppleApp()
      ..healthSyncEnabled = true
      ..healthPermissions = permissions;
    addTearDown(app.dispose);
    await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: app,
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const HealthStoreScreen(),
      ),
    ));
    await t.pumpAndSettle();
  }

  testWidgets('a denied RMSSD shows on its own row, right after SDNN',
      (t) async {
    await pump(t, {
      'hrv': HealthWriteAuth.authorized,
      'hrv_rmssd': HealthWriteAuth.denied,
    });
    expect(find.text('HRV'), findsNothing);
    final hrv = t.getCenter(find.text('HRV (SDNN)')).dy;
    final rmssd = t.getCenter(find.text('HRV (RMSSD)')).dy;
    expect(t.getCenter(find.text('Allowed')).dy, closeTo(hrv, 1));
    expect(t.getCenter(find.text('Denied')).dy, closeTo(rmssd, 1));
    expect(rmssd, greaterThan(hrv));
    expect(t.getCenter(find.text('Respiratory rate')).dy, greaterThan(rmssd));
  });

  testWidgets('no RMSSD row where the OS has no such type', (t) async {
    await pump(t, {'hrv': HealthWriteAuth.authorized});
    expect(find.text('HRV'), findsOneWidget);
    expect(find.text('HRV (SDNN)'), findsNothing);
    expect(find.text('HRV (RMSSD)'), findsNothing);
  });
}
