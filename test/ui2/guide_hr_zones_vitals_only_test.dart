// Guide #1 (heart-rate zones) with Settings › Vitals only on. Today has no
// Strain ring there, so the guide starts on Activity › For you instead:
// "Time in zones" -> "How these are set" -> ZonesDetail. Real shell, real
// screens, real taps (test/support/live_guide_harness.dart).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/app.dart' show AppMainShell;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/activity/zones.dart' show ZonesDetail;
import 'package:openstrap_edge/ui2/guides/guide_run.dart';
import 'package:openstrap_edge/ui2/guides/guide_step_card.dart';
import 'package:openstrap_edge/ui2/guides/help_screen.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/live_guide_harness.dart';

AppLocalizations _l(WidgetTester t) => AppLocalizations.of(
    t.element(find.byType(AppMainShell, skipOffstage: false)))!;

Finder _label(String s) => find.byWidgetPredicate((w) =>
    w is Text &&
    (w.data ?? w.textSpan?.toPlainText() ?? '').trim().toLowerCase() ==
        s.trim().toLowerCase());

String _caption(WidgetTester t) => t
    .widget<RichText>(find
        .descendant(
            of: find.byKey(GuideStepCard.captionKey),
            matching: find.byType(RichText))
        .first)
    .text
    .toPlainText();

int _step(LiveGuideApp app) =>
    (app.runner.activeRun!.state as GuideAtStep).index;

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'guide_hr_zones_vitals_only_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
  });
  tearDownAll(() async => LocalDb.close());

  testWidgets('starts on For you, opens zones from Time in zones', (t) async {
    final app = await pumpLiveGuideApp(t);
    VitalsOnlyMode.instance.set(true);
    addTearDown(() => VitalsOnlyMode.instance.set(false));
    await settleLiveGuide(t);

    app.navigator
        .push(MaterialPageRoute<void>(builder: (_) => const HelpScreen()));
    await settleLiveGuide(t);
    final row = find.byKey(HelpScreen.guideRowKey('heart-rate-zones'));
    await t.ensureVisible(row);
    await t.pump();
    await t.tap(row);
    await settleLiveGuide(t, frames: 18);

    final l = _l(t);
    expect(find.byType(WorkoutScreen), findsOneWidget);
    expect(_step(app), 0);
    expect(
        _caption(t),
        l
            .guideHrZonesStep2(l.workoutTimeInZonesTitle, l.dayStrainHowSet)
            .replaceAll('**', ''));

    await t.scrollUntilVisible(_label(l.dayStrainHowSet), 300,
        scrollable: find
            .descendant(
                of: find.byType(WorkoutScreen), matching: find.byType(Scrollable))
            .first);
    await settleLiveGuide(t);
    await t.tap(_label(l.dayStrainHowSet));
    await settleLiveGuide(t, frames: 18);
    expect(find.byType(ZonesDetail), findsOneWidget);
    expect(_step(app), 1);
  });
}
