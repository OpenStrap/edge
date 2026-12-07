// Observe the real CoachSetup page after each scroll position change.
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/guides/guide.dart';
import 'package:openstrap_edge/ui2/guides/guide_navigation.dart';
import 'package:openstrap_edge/ui2/guides/guide_run.dart';
import 'package:openstrap_edge/ui2/guides/guide_target.dart';
import 'package:openstrap_edge/ui2/screens/coach.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

import '../support/guide_text.dart';

final _english = lookupAppLocalizations(const Locale('en'));

GuideRun _coachRun() {
  final guide = Guide(
    id: 'coach-provider-scroll',
    title: fnText((_) => 'Choose a provider'),
    start: GuideStart.today,
    variants: [
      GuideVariant(steps: [
        GuideStep(
          id: 'choose',
          node: GuideNode.coachSetup,
          target: GuideTarget.label(fnText((_) => 'OpenAI')),
          anchor: GuideTarget.label(fnText((_) => 'OpenAI')),
          action: GuideAction.tap,
          caption: fnText((_) => 'Choose OpenAI'),
        ),
        GuideStep(
          id: 'details',
          node: GuideNode.coachSetup,
          target: GuideTarget.label(fnText((_) => 'Base URL')),
          anchor: GuideTarget.label(fnText((_) => 'Base URL')),
          enterBelow: GuideTarget.key(CoachSetup.providerDetailsDivider),
          action: GuideAction.scrollThenTap,
          caption: fnText((_) => 'Review the provider details'),
        ),
      ]),
    ],
  );
  return GuideRun(guide: guide, variant: (guide.variantFor(null) as GuideVariantFound).variant);
}

Future<(GuideRun, ScrollPosition)> _mount(WidgetTester t) async {
  t.view.physicalSize = const Size(390, 500);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final config = CoachConfig();
  addTearDown(config.dispose);
  final run = _coachRun();
  addTearDown(run.dispose);
  await t.pumpWidget(ChangeNotifierProvider<CoachConfig>.value(
    value: config,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const CoachSetup(),
    ),
  ));
  await t.pumpAndSettle();
  expect(find.byType(CoachSetup), findsOneWidget);
  expect(GuideNavigation.location(t.element(find.byType(CoachSetup))), GuideNode.coachSetup);
  final position = t.state<ScrollableState>(find.descendant(
    of: find.byType(CoachSetup),
    matching: find.byType(Scrollable),
  ).first).position;
  expect(position.maxScrollExtent, greaterThan(0));
  run.observe(t.element(find.byType(CoachSetup)), _english);
  expect(run.state, isA<GuideAtStep>().having((s) => s.index, 'index', 0));
  return (run, position);
}

void _observe(WidgetTester t, GuideRun run) =>
    run.observe(t.element(find.byType(CoachSetup)), _english);

void _expectStep(GuideRun run, int index) => expect(
  run.state,
  isA<GuideAtStep>().having((s) => s.index, 'index', index),
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets('reversing above the details divider returns to the chooser', (t) async {
    // why: after a provider tap, a short downward scroll can be reversed before
    // the details reach the viewport midpoint. The pending details step must
    // release the chooser when the wearer moves back toward the provider rows.
    // catches: treating targetTapped's pending step as permanently past the divider.
    final (run, position) = await _mount(t);
    await t.ensureVisible(find.text('OpenAI'));
    await t.pump();
    await t.tap(find.text('OpenAI'));
    await t.pumpAndSettle();
    position.jumpTo(0);
    await t.pump();
    run.targetTapped();
    _expectStep(run, 1);
    position.jumpTo(80);
    await t.pump();
    _observe(t, run);
    _expectStep(run, 1);
    position.jumpTo(20);
    await t.pump();
    expect(find.byKey(CoachSetup.providerDetailsDivider), findsOneWidget);
    expect(t.getRect(find.byKey(CoachSetup.providerDetailsDivider)).top,
        greaterThan(500 / 2), reason: 'details have not reached the viewport midpoint');
    _observe(t, run);
    _expectStep(run, 0);
  });

  testWidgets('a fast jump to the bottom enters details', (t) async {
    // why: ListView can unmount the zero-height divider before a frame observes
    // it crossing the viewport. The visible details still mean step 2.
    // catches: using the last chooser step as the side of a missing divider.
    final (run, position) = await _mount(t);
    position.jumpTo(position.maxScrollExtent);
    await t.pump();
    expect(find.text('Save').hitTestable(), findsOneWidget,
        reason: 'the provider details are the visible destination');
    _observe(t, run);
    _expectStep(run, 1);
  });

  testWidgets('a fast jump back from details restores the chooser', (t) async {
    // why: a jump to the top can skip the divider-crossing frame in reverse.
    // The chooser is visible again even if details were the last observed step.
    // catches: retaining the details side solely from the previous observation.
    final (run, position) = await _mount(t);
    final dividerTop = t.getRect(find.byKey(CoachSetup.providerDetailsDivider)).top;
    position.jumpTo(
      (dividerTop - 200).clamp(0.0, position.maxScrollExtent).toDouble(),
    );
    await t.pump();
    expect(find.byKey(CoachSetup.providerDetailsDivider), findsOneWidget);
    expect(t.getRect(find.byKey(CoachSetup.providerDetailsDivider)).top,
        lessThan(500 / 2), reason: 'the divider has crossed into details');
    _observe(t, run);
    _expectStep(run, 1);
    position.jumpTo(position.maxScrollExtent);
    await t.pump();
    _observe(t, run);
    _expectStep(run, 1);
    position.jumpTo(0);
    await t.pump();
    expect(find.text('Ollama').hitTestable(), findsOneWidget);
    _observe(t, run);
    _expectStep(run, 0);
  });
}
