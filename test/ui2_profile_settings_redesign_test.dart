// The Profile and Settings redesign: Profile's groups, the five Settings pages,
// Re-analyze on the Data & storage menu (not inside Storage), the up-right
// arrow on rows that leave the app, and the sex picker's tiles.

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/profile/data.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _pump(WidgetTester t, Widget home) async {
  // Tall enough that the lazy list builds every group.
  t.view.physicalSize = const Size(390 * 3, 3000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(
      MaterialApp(theme: buildTheme(Brightness.light), home: home));
  await t.pump();
}

SetRow _row(WidgetTester t, String title) =>
    t.widget<SetRow>(find.byWidgetPredicate((w) => w is SetRow && w.title == title));

void main() {
  testWidgets('Profile: groups in order, Settings opens each page', (t) async {
    final opened = <SettingsSection>[];
    await _pump(t, ProfileHomeView(onSection: opened.add, version: '1.0 (1)'));
    final titles = t
        .widgetList<Section>(find.byType(Section))
        .map((s) => s.title)
        .toList();
    expect(titles, ['Profile', 'Settings', 'Community', 'About']);
    for (final row in ['Device settings', 'App settings', 'Data & storage',
        'Privacy', 'Advanced']) {
      await t.tap(find.text(row));
    }
    expect(opened, SettingsSection.values);
  });

  testWidgets('no band: Device settings says background sync (Android) or points at '
      'Heart rate alert (iOS), and is always reachable', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await _pump(t, const ProfileHomeView(hasBand: false));
    expect(_row(t, 'Device settings').sub, 'Keep syncing in the background');
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await _pump(t, const ProfileHomeView(hasBand: false, version: 'x'));
    expect(_row(t, 'Device settings').sub, 'Heart rate alert');
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('rows that leave the app end in an up-right arrow', (t) async {
    await _pump(t, const ProfileHomeView(version: '1.0 (1)'));
    for (final title in ['GitHub', 'Reddit', 'Discord', 'Sponsor',
        'Notices and licences']) {
      expect(_row(t, title).external, isTrue, reason: title);
    }
    for (final title in ['My devices', 'Edit profile', 'Help']) {
      expect(_row(t, title).external, isFalse, reason: title);
    }
    expect(find.byIcon(LucideIcons.arrowUpRight), findsNWidgets(5));
  });

  testWidgets('Data & storage: Re-analyze is on the menu and runs', (t) async {
    var ran = 0;
    await _pump(
        t,
        MoreSettingsView(
            section: SettingsSection.data, onReanalyze: () => ran++));
    final titles = t
        .widgetList<SetRow>(find.byType(SetRow))
        .map((r) => r.title)
        .toList();
    expect(titles.take(5),
        ['Export', 'Backup', 'Import', 'Storage', 'Re-analyze everything']);
    expect(titles, contains('Reset all data'));
    await t.tap(find.text('Re-analyze everything'));
    expect(ran, 1);
  });

  testWidgets('Re-analyze cannot be started twice', (t) async {
    var ran = 0;
    await _pump(
        t,
        MoreSettingsView(
            section: SettingsSection.data,
            reanalyzing: true,
            reanalyzeProgress: 'Analyzing…',
            onReanalyze: () => ran++));
    expect(find.text('Analyzing…'), findsOneWidget);
    await t.tap(find.text('Re-analyze everything'));
    expect(ran, 0);
  });

  testWidgets('a re-analyze already running is not reported as a finished '
      'run', (t) async {
    final app = AppState()..reanalyzing = true;
    late BuildContext ctx;
    await _pump(t, Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    }));
    // ('', false) shows nothing; "0 days re-analyzed" would read as done.
    expect(await reanalyzeEverything(ctx, app), ('', false));
  });

  testWidgets('Edit profile uses the tiles, and explains Prefer not to say',
      (t) async {
    await _pump(
        t,
        EditProfileView(
            initial: const {'sex': 'm'}, onSave: (_) async {}));
    expect(find.byType(ChoiceTiles<String>), findsOneWidget);
    expect(find.textContaining('Calories use the mean'), findsNothing);
    await t.tap(find.text('Prefer not to say'));
    await t.pump();
    expect(find.textContaining('Calories use the mean'), findsOneWidget);
  });

  testWidgets('the sex picker is one row of equal tiles', (t) async {
    String? picked = 'm';
    await _pump(
        t,
        StatefulBuilder(
            builder: (c, set) => Scaffold(
                  body: ChoiceTiles<String>(
                    options: const [
                      ('m', 'Male'),
                      ('f', 'Female'),
                      ('other', 'Prefer not to say'),
                    ],
                    selected: picked,
                    onPick: (k) => set(() => picked = k),
                  ),
                )));
    final widths = ['Male', 'Female', 'Prefer not to say']
        .map((l) => t.getSize(find.ancestor(
            of: find.text(l), matching: find.byType(Container)).first).width)
        .toSet();
    expect(widths, hasLength(1));
    await t.tap(find.text('Female'));
    await t.pump();
    expect(picked, 'f');
  });
}
