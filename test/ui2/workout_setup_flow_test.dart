import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/activity/setup.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues(const {});
    await Prefs.ensureLoaded();
  });

  testWidgets('band row follows the link, and a refused Start is on screen',
      (t) async {
    t.view.physicalSize = const Size(320 * 3, 568 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final link = ValueNotifier(false);
    await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ActivitySetup(activityByName('running')!,
            host: ActivityHost(
              onStart: (_) async => false,
              connection: link,
              connectedNow: () => link.value,
              runningType: () => 'running',
            ))));
    expect(find.text('No band connected'), findsOneWidget);
    link.value = true;
    await t.pump();
    expect(find.text('Band connected'), findsOneWidget);

    await t.tap(find.text('Start'));
    await t.pumpAndSettle();
    expect(find.text('A session is already running').hitTestable(),
        findsOneWidget);
    // No draft: the running type is enough to offer the way back.
    expect(find.text('Open the running session').hitTestable(), findsOneWidget);
  });

  test('a session with no draft opens on its own start', () {
    addTearDown(LiveDraft.clear);
    LiveDraft.clear();
    final a = activityByName('running')!;
    expect(LiveDraft.currentOrOpen(a, null), isNull);
    final start = DateTime.now().subtract(const Duration(minutes: 10));
    final d = LiveDraft.currentOrOpen(a, start)!;
    expect(d.elapsedSec, greaterThanOrEqualTo(600));
    expect(LiveDraft.currentOrOpen(a, DateTime.now()), same(d));
  });

  test('an ended draft read back is not saved again', () {
    addTearDown(LiveDraft.clear);
    final d = LiveDraft.begin(activityByName('running')!);
    LiveDraft.clear();
    LiveDraft.readAs(d, () => LiveDraft.current!.put('session_id', 's'));
    LiveDraft.debugForget();
    expect(LiveDraft.current, isNull);
  });
}
