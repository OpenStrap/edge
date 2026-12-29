// The swim screen caches its lap rows between clock ticks; adding or removing
// a lap must still redraw them.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

void main() {
  testWidgets('lap rows follow the lap buttons', (t) async {
    t.view.physicalSize = const Size(1170, 4000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: LiveSwim(activityByName('swimming')!),
    ));
    final add = find.text('LAP');
    await t.tap(add);
    await t.pump(const Duration(seconds: 1));
    await t.tap(add);
    await t.pump(const Duration(seconds: 1));
    expect(find.text('Lap 2'), findsOneWidget);
    await t.tap(find.bySemanticsLabel('One lap fewer'));
    await t.pump();
    expect(find.text('Lap 2'), findsNothing);
    expect(find.text('Lap 1'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
