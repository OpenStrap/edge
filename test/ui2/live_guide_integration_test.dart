// LIVE GUIDES ON THE REAL APP: the real AppMainShell (AppShell + the four real tab screens), the real Help list, a real GuideRunner and the real overlay,
// fed by a fake repository (test/support/live_guide_harness.dart). Nothing of the guide machinery is stubbed.
//
// The first test is the harness's own check and passes today; the rest are RED until the green phase implements GuideRun, GuideRunner, LiveGuideOverlay and
// the shell's registration (AppMainShell -> GuideRunner.attachShell).
//
// Covered guides: #1 heart-rate zones (all three steps, every locale for step 1), #7 start a workout (step 1 -> 2) and #8 log a past workout (steps
// 1 -> 3). Cross-cutting claims: skeletonizes the REAL screen, the real target tap advances the run, wrong navigation shows the off-path card, Exit leaves
// the app where the user is.
import '../support/live_guide_focus.dart';
import '../support/guide_r7_scenes.dart'; import 'package:flutter/material.dart'; import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:flutter_test/flutter_test.dart'; import 'dart:convert' show jsonEncode;
import 'package:http/http.dart' as http; import 'package:http/testing.dart' show MockClient;
import 'package:openstrap_edge/app.dart' show AppMainShell; import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/prefs.dart'; import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/activity/day_strain.dart' show DayStrainDetail;
import 'package:openstrap_edge/ui2/activity/zones.dart' show ZonesDetail; import 'package:openstrap_edge/ui2/guides/guide.dart';
import 'package:openstrap_edge/ui2/guides/guide_catalogue.dart'; import 'package:openstrap_edge/ui2/guides/guide_run.dart';
import 'package:openstrap_edge/ui2/guides/guide_runner.dart'; import 'package:openstrap_edge/ui2/guides/guide_step_card.dart';
import 'package:openstrap_edge/ui2/guides/help_screen.dart'; import 'package:openstrap_edge/ui2/guides/live_guide_overlay.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart'; import 'package:openstrap_edge/ui2/grammar.dart' show BigButton, Surface;
import 'package:flutter_secure_storage/flutter_secure_storage.dart'; import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show ProfileAvatar;
import 'package:path/path.dart' as p; import 'package:sqflite_common_ffi/sqflite_ffi.dart'; import '../support/live_guide_harness.dart';
// skipOffstage: false - while Help is open the shell is offstage under it.
AppLocalizations _l(WidgetTester t) => AppLocalizations.of(t.element(find.byType(AppMainShell, skipOffstage: false)))!;
/// A text finder ignoring letter case: Home and the tab bar print some labels in capitals.
Finder _label(String s) => find.byWidgetPredicate( (w) => w is Text && (w.data ?? w.textSpan?.toPlainText() ?? '').trim().toLowerCase() == s.trim().toLowerCase());
String _plain(String markup) => markup.replaceAll('**', '');
/// The caption the card shows, without the bold markup.
String _caption(WidgetTester t) => t.widget<RichText>(find.descendant(of: find.byKey(GuideStepCard.captionKey), matching: find.byType(RichText)).first).text.toPlainText();
LiveGuideOverlayState _overlay(WidgetTester t) => t.state<LiveGuideOverlayState>(find.byType(LiveGuideOverlay)); GuideRun _run(LiveGuideApp app) => app.runner.activeRun!;
int _step(LiveGuideApp app) => (_run(app).state as GuideAtStep).index; Guide _guide(String id) => kGuideCatalogue.firstWhere((e) => e.guide.id == id).guide;
/// Opens the real Help list on top of the shell and taps [guideId]'s row, as a
/// user would, then lets the run bring the app to the start and reveal step 1.
Future<void> _startFromHelp(WidgetTester t, LiveGuideApp app, String guideId) async {
  app.navigator.push(MaterialPageRoute<void>(builder: (_) => const HelpScreen())); await settleLiveGuide(t);
  final row = find.byKey(HelpScreen.guideRowKey(guideId));
  // The list is lazy: a row far down is not built until the list scrolls towards it.
  await t.scrollUntilVisible(row, 200, scrollable: find.descendant(of: find.byType(HelpScreen), matching: find.byType(Scrollable)).first); await t.pump();
  expect(row.hitTestable(), findsOneWidget, reason: 'the Help row is visible before the user taps it'); await t.tap(row); await settleLiveGuide(t, frames: 18); }
Future<void> _reveal(WidgetTester t) => settleLiveGuide(t, frames: 18);
Future<int> _dbChanges() async => ((await (await LocalDb.instance) .rawQuery('SELECT total_changes() AS n')).single['n'] as num).toInt();
void main() { setUpAll(() async { sqfliteFfiInit(); databaseFactory = databaseFactoryFfi; await LocalDb.close();
    LocalDb.dbName = 'live_guide_integration_test.db'; final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName)); }); tearDownAll(() async => LocalDb.close());
  testWidgets('HARNESS: the real shell mounts on Today with the Strain ring and the Help list opens over it', (t) async {
    // why: the other tests assume the fake repository makes the real screens show their guide targets; this one pins it, so a harness gap fails HERE, named.
    final app = await pumpLiveGuideApp(t); final l = _l(t); expect(find.byType(HomeScreen), findsOneWidget);
    expect(_label(l.homeRingStrain), findsOneWidget); app.navigator.push(MaterialPageRoute<void>(builder: (_) => const HelpScreen()));
    await settleLiveGuide(t); expect(find.byType(HelpScreen), findsOneWidget); expect(find.byKey(HelpScreen.guideRowKey('heart-rate-zones')), findsOneWidget); });
  testWidgets('alarm starts on the real Sleep content and stays matched after revealing its lazy target', (t) async {
    // why: a Sleep title must not be ambiguous with the shell's Sleep button, and revealing Alarm can dispose that title in the lazy list.
    // The alarm buzzes the band, so its door only shows with one paired.
    final app = await pumpLiveGuideApp(t, paired: PairedDevice('guide', 'guide-band', generation: 'gen4')); await app.runner.start(_guide('alarm-schedule'), band: null); await _reveal(t); await _reveal(t);
    expect(_step(app), 0); expect(_run(app).currentStep!.id, 'open-alarm'); expect(liveGuideFocus, findsOneWidget);
    final target = _overlay(t).targetRect!; expect(target.overlaps(t.getRect(_label(_l(t).settingsAlarmRowTitle))), isTrue);
    expect(target.top, greaterThanOrEqualTo(0)); expect(target.bottom, lessThanOrEqualTo(844)); expect(t.takeException(), isNull); });
  // why: S2. The real shell's dispose detaches the runner while the element tree is locked; synchronous run notification used to setState the overlay.
  testWidgets('unmounting the real shell during a run ends it without a locked-tree exception', (t) async { final showShell = ValueNotifier(true); addTearDown(showShell.dispose);
    final app = await pumpLiveGuideApp(t, home: ValueListenableBuilder<bool>( valueListenable: showShell,
      builder: (_, show, _) => show ? const AppMainShell() : const SizedBox(), ));
    final run = (await app.runner.start(_guide('heart-rate-zones'), band: null) as GuideStarted).run; await _reveal(t);
    expect(find.byType(LiveGuideOverlay), findsOneWidget); showShell.value = false; await t.pump(); await t.pump();
    expect(t.takeException(), isNull); expect(find.byType(AppMainShell), findsNothing); expect(run.isExited, isTrue);
    expect(app.runner.activeRun, isNull); expect(find.byType(LiveGuideOverlay), findsNothing);
    expect(await app.runner.start(_guide('heart-rate-zones'), band: null), isA<GuideStartNoShell>()); });
  // why: S2 also occurs when the Navigator and its overlay leave with the shell.
  testWidgets('unmounting the entire real app during a run is safe', (t) async { final app = await pumpLiveGuideApp(t);
    final run = (await app.runner.start(_guide('heart-rate-zones'), band: null) as GuideStarted).run; await _reveal(t);
    await t.pumpWidget(const SizedBox()); await t.pump(); expect(t.takeException(), isNull); expect(run.isExited, isTrue); expect(app.runner.activeRun, isNull); });
  // why: S9 / CLAIM(run-memory-only). A recording shell missed the real shell persisting guide-driven tab changes. Measure actual SQLite and prefs
  // through start, off-path navigation, Back to the guide and exit.
  testWidgets('the real shell guide start and Back to the guide write nothing', (t) async { final app = await pumpLiveGuideApp(t);
    final beforeProbePrefs = await t.runAsync(prefsSnapshot); final beforeProbeDb = await t.runAsync(_dbChanges);
    Prefs.setInt('guide-write-probe', 7); await t.runAsync(() => LocalDb.setCursor('guide-write-probe', '1'));
    expect(await t.runAsync(prefsSnapshot), isNot(beforeProbePrefs), reason: 'prefs positive control');
    expect(await t.runAsync(_dbChanges), greaterThan(beforeProbeDb!), reason: 'SQLite positive control');
    final prefs = await t.runAsync(prefsSnapshot); final db = await t.runAsync(_dbChanges);
    // Force an actual tab change, rather than starting a Today guide on Today.
    final run = (await app.runner.start(_guide('log-past-workout'), band: null) as GuideStarted).run; await _reveal(t);
    expect(find.byType(WorkoutScreen), findsOneWidget); expect(run.state, isA<GuideAtStep>());
    expect(await t.runAsync(prefsSnapshot), prefs); expect(await t.runAsync(_dbChanges), db);
    app.navigator.push(MaterialPageRoute<void>(builder: (_) => const HelpScreen())); await _reveal(t);
    expect(run.state, isA<GuideOffPath>()); final back = app.runner.backToGuide(); await _reveal(t); await back; await _reveal(t);
    expect(find.byType(HelpScreen), findsNothing); expect(run.state, isA<GuideAtStep>());
    expect(await t.runAsync(prefsSnapshot), prefs, reason: 'start and return change no preferences');
    expect(await t.runAsync(_dbChanges), db, reason: 'start and return change no database rows');
    // A user-driven tab change legitimately persists its choice. Take a new baseline, then cover Back to the guide's shell-root fallback as well.
    app.state.navRequest.value = 3; await _reveal(t); expect(find.byType(HealthScreen), findsOneWidget);
    expect(run.state, isA<GuideOffPath>()); final userPrefs = await t.runAsync(prefsSnapshot); final userDb = await t.runAsync(_dbChanges);
    expect(userPrefs, isNot(prefs), reason: 'ordinary navigation still saves the selected tab'); final walk = app.runner.backToGuide();
    await _reveal(t); // the walk waits for frames between its hops
    await walk; await _reveal(t); expect(find.byType(WorkoutScreen), findsOneWidget); expect(run.state, isA<GuideAtStep>()); app.runner.exit(); await t.pump();
    expect(await t.runAsync(prefsSnapshot), userPrefs, reason: 'guide fallback and exit change no preferences');
    expect(await t.runAsync(_dbChanges), userDb, reason: 'guide fallback and exit change no database rows'); });
  group('wiring', () { testWidgets('the shell registers itself with the runner: start does not answer "no shell"', (t) async {
      // why: GuideRunner needs the shell\'s tab selection; AppMainShell must attach its link on mount (CLAIM run-no-new-stack needs a shell to select on).
      final app = await pumpLiveGuideApp(t); expect(await app.runner.start(_guide('heart-rate-zones'), band: null), isA<GuideStarted>()); });
    testWidgets('the shell unregisters on dispose: a later start answers "no shell"', (t) async {
      // why: a stale link would select tabs on a disposed shell.
      final app = await pumpLiveGuideApp(t); await t.pumpWidget(const SizedBox());
      expect(await app.runner.start(_guide('heart-rate-zones'), band: null), isA<GuideStartNoShell>()); }); }); group('guide #1 heart-rate zones, on the real screens', () {
    testWidgets('start from Help: Help is gone, Today is on screen, step 1 skeletonizes the REAL Today and keeps the Strain ring', (t) async {
      // why: the headline integration claim: Help -> live overlay on the user\'s own Today tab. Spec phase 1 keeps the whole target Surface legible;
      // RingTrio puts all three rings in that single Surface.
      final app = await pumpLiveGuideApp(t); await _startFromHelp(t, app, 'heart-rate-zones'); final l = _l(t);
      expect(find.byType(HelpScreen), findsNothing, reason: 'popped to the shell root');
      expect(find.byType(LiveGuideOverlay), findsOneWidget); expect(app.navigator.canPop(), isFalse); expect(_step(app), 0);
      expect(_caption(t), _plain(l.guideHrZonesStep1(l.tabToday, l.homeRingStrain)));
      final shapes = _overlay(t).paintedShapes; final ring = t.getRect(_label(l.homeRingStrain)); expect(shapes, isNotEmpty);
      expect(shapes.any((s) => s.rect.overlaps(ring.deflate(1))), isFalse, reason: 'the Strain ring stays legible');
      final recovery = t.getRect(_label(l.homeRingRecovery)); expect(shapes.any((s) => s.rect.overlaps(recovery.deflate(1))), isFalse,
          reason: 'the target Surface stays whole, including its Recovery ring');
      final targetCard = find.ancestor(of: _label(l.homeRingStrain), matching: find.byType(Surface)).first;
      final targetCardRect = t.getRect(targetCard); expect(shapes.any((s) => s.rect.overlaps(targetCardRect.deflate(1))), isFalse,
          reason: 'no part of the kept Surface is skeletonized'); expect(shapes.any((s) => !s.rect.overlaps(targetCardRect)), isTrue,
          reason: 'unrelated visible content is still skeletonized'); });
    testWidgets('tapping the real Strain ring opens the real Day strain screen and the run advances to step 2', (t) async {
      // why: spec "the tap passes through to the real control ... the run advances".
      final app = await pumpLiveGuideApp(t); await _startFromHelp(t, app, 'heart-rate-zones'); final l = _l(t);
      await t.tap(_label(l.homeRingStrain)); await _reveal(t); expect(find.byType(DayStrainDetail), findsOneWidget); expect(_step(app), 1);
      expect(_caption(t), _plain(l.guideHrZonesStep2(l.dayStrainTimeInZonesSection, l.dayStrainHowSet))); expect(find.byKey(GuideStepCard.dotKey(1)), findsOneWidget); });
    testWidgets('all three steps on the real screens, then the Done card with "Another way in"', (t) async {
      // why: the whole path, end to end, with real taps on real controls.
      final app = await pumpLiveGuideApp(t); await _startFromHelp(t, app, 'heart-rate-zones'); final l = _l(t);
      await t.tap(_label(l.homeRingStrain)); await _reveal(t); await t.tap(_label(l.dayStrainHowSet)); await _reveal(t);
      expect(find.byType(ZonesDetail), findsOneWidget); expect(_step(app), 2);
      expect(_caption(t), _plain(l.guideHrZonesStep3(l.activityZonesTitle, l.activityZonesSetYourOwnLink, l.activityZonesEditYourOwnLink))); await t.tap(_label(l.activityZonesSetYourOwnLink)); await _reveal(t);
      // The real control opens the app\'s own editor; the overlay steps aside for it, and the Done card shows once it is closed.
      await t.binding.handlePopRoute(); await _reveal(t); expect(_run(app).state, isA<GuideFinished>());
      expect(find.byKey(GuideStepCard.doneKey), findsOneWidget); expect(find.text(l.guideHrZonesAltTitle), findsOneWidget); });
    testWidgets('wrong navigation (another tab) shows "You\'ve left the path"; "Back to the guide" returns to Today and step 1', (t) async {
      // why: spec off-path card. Switching tabs is the commonest way to leave; the tab bar is chrome, so the tap passes through.
      final app = await pumpLiveGuideApp(t); await _startFromHelp(t, app, 'heart-rate-zones'); final l = _l(t);
      await t.tap(_label(l.tabHealth).last); await _reveal(t); expect(find.byType(HealthScreen), findsOneWidget);
      expect(_run(app).state, isA<GuideOffPath>()); expect(find.byKey(GuideStepCard.offPathKey), findsOneWidget); expect(find.text(l.guideOffPathTitle), findsOneWidget);
      await t.tap(find.byKey(GuideStepCard.backToGuideKey)); await _reveal(t); expect(find.byType(HomeScreen), findsOneWidget);
      expect(_step(app), 0); expect(find.byKey(GuideStepCard.offPathKey), findsNothing); });
    testWidgets('Exit removes the overlay and leaves the app exactly where the user is (on Day strain)', (t) async {
      // why: CLAIM(run-exit-in-place) on the real shell.
      final app = await pumpLiveGuideApp(t); await _startFromHelp(t, app, 'heart-rate-zones'); final l = _l(t);
      await t.tap(_label(l.homeRingStrain)); await _reveal(t); await t.tap(find.byKey(GuideStepCard.exitKey)); await _reveal(t);
      expect(find.byType(LiveGuideOverlay), findsNothing); expect(app.runner.activeRun, isNull);
      expect(find.byType(DayStrainDetail), findsOneWidget, reason: 'still on the screen the user was on');
      // Every control works again (no leftover absorbing layer): Back returns to Today.
      await t.binding.handlePopRoute(); await _reveal(t); expect(find.byType(DayStrainDetail), findsNothing); expect(_label(l.homeRingStrain), findsOneWidget); });
    testWidgets('system Back from step 2 returns to Today and the guide returns to step 1', (t) async {
      // why: spec "system Back works as normal".
      final app = await pumpLiveGuideApp(t); await _startFromHelp(t, app, 'heart-rate-zones'); final l = _l(t);
      await t.tap(_label(l.homeRingStrain)); await _reveal(t); expect(_step(app), 1); await t.binding.handlePopRoute(); await _reveal(t);
      expect(find.byType(DayStrainDetail), findsNothing); expect(_step(app), 0); });
    testWidgets('taps on other real controls of the page pass through on the dim pilot (the Recovery ring opens, the run goes off path)', (t) async {
      // why: r2 owner decision (input per layer): dimmed content is clickable and does its normal thing; the off-path card is the recovery. Changed from the
      // old "absorbed" rule because heart-rate-zones is a dim-look pilot guide.
      final app = await pumpLiveGuideApp(t); await _startFromHelp(t, app, 'heart-rate-zones'); final l = _l(t);
      await t.tap(_label(l.homeRingRecovery), warnIfMissed: false); await _reveal(t); expect(find.byType(ReadinessDetail), findsOneWidget);
      expect(app.runner.activeRun?.state, isA<GuideOffPath>()); });
    for (final locale in const [Locale('en'), Locale('de'), Locale('ru'), Locale('zh'), Locale('hi'), Locale('fr'), Locale('es'), Locale('it')]) {
      testWidgets('step 1 in ${locale.languageCode}: caption quotes the screen\'s own label; card and target do not collide', (t) async {
        // why: the owner\'s language requirement on the live path (text scale 1.3, phone width). The caption is the translated sentence, the card keeps
        // clear of the outline and the pill.
        final app = await pumpLiveGuideApp(t, locale: locale, textScale: 1.3); await _startFromHelp(t, app, 'heart-rate-zones');
        await settleMovingGuide(t);
        final l = lookupAppLocalizations(locale); expect(t.takeException(), isNull); expect(_caption(t), _plain(l.guideHrZonesStep1(l.tabToday, l.homeRingStrain)));
        final card = t.getRect(find.byKey(GuideStepCard.cardKey)); expect(card.overlaps(t.getRect(liveGuideFocus)), isFalse, reason: 'card=$card focus=${t.getRect(liveGuideFocus)} target=${t.state<LiveGuideOverlayState>(find.byType(LiveGuideOverlay)).targetRect} hand=${t.state<LiveGuideOverlayState>(find.byType(LiveGuideOverlay)).handTargets.map((e) => e.rect).toList()}');
        expect(card.overlaps(t.getRect(find.byKey(LiveGuideOverlay.tapPillKey))), isFalse); final tabBar = t.getRect(_label(l.tabToday).last);
        expect(card.bottom, lessThanOrEqualTo(tabBar.top + 1), reason: 'the bottom card sits above the tab bar'); }); } }); group('guide #7 start a workout', () {
    testWidgets('start from Help selects the Activity tab; tapping the real "start a session" card opens the real picker and the run advances', (t) async {
      // why: a second guide, another tab, a pushed route that is not a detail screen.
      final app = await pumpLiveGuideApp(t); await _startFromHelp(t, app, 'start-workout'); final l = _l(t);
      expect(find.byType(WorkoutScreen), findsOneWidget); expect(_step(app), 0); expect(_caption(t), _plain(l.guideStartStep1(l.tabActivity, l.workoutStartSessionLabel)));
      // The StartCard is edge to edge; growing its outline must not draw offscreen.
      final outline = t.getRect(liveGuideFocus); expect(outline.left, greaterThanOrEqualTo(0));
      expect(outline.right, lessThanOrEqualTo(390)); expect(outline.top, greaterThanOrEqualTo(0));
      expect(outline.bottom, lessThanOrEqualTo(844)); await t.tap(_label(l.workoutStartSessionLabel)); await _reveal(t);
      expect(_step(app), 1); expect(_caption(t), _plain(l.guideStartStep2(l.activityPickerSearchLabel))); }); }); group('guide #8 log a past workout', () {
    testWidgets('History tab -> the far "Log a past workout" card is scrolled into view -> the real form', (t) async {
      // why: a third guide, with a scroll step on a real lazy list and a sub-tab tap that changes the same screen (the later anchor appears).
      final app = await pumpLiveGuideApp(t); await _startFromHelp(t, app, 'log-past-workout'); final l = _l(t); expect(_step(app), 0);
      await t.tap(_label(l.workoutTabHistory)); await _reveal(t); expect(_step(app), 1);
      expect(find.byKey(LiveGuideOverlay.scrollMarkerKey), findsNothing, reason: 'revealed and in view: no scroll indicator');
      expect(liveGuideFocus, findsOneWidget); expect(_label(l.workoutLogPastFix), findsOneWidget); await t.tap(_label(l.workoutLogPastFix));
      await _reveal(t); expect(_step(app), 2); expect(_caption(t), _plain(l.guideLogPastStep3(l.logWorkoutWhenGroup, l.logWorkoutLogIt))); }); });
  group('guide #9 set up the AI coach', () {
    testWidgets('avatar -> Profile -> Connections -> AI coach -> a provider -> the key step, on the real screens', (t) async {
      // why: the guide's route runs through pages the navigation tree only learnt for it (ProfileHome, ConnectedApps, CoachSetup
      // under them), and its later steps share one screen and wait for the previous tap instead of jumping ahead on their anchors.
      FlutterSecureStorage.setMockInitialValues({}); final app = await pumpLiveGuideApp(t, coachConfig: CoachConfig());
      await _startFromHelp(t, app, 'coach-setup'); final l = _l(t); expect(_step(app), 0);
      expect(_caption(t), _plain(l.guideCoachStep1(l.homeProfileSettings)));
      await t.tap(find.byType(ProfileAvatar).hitTestable().first); await _reveal(t); expect(_step(app), 1);
      await t.tap(_label(l.profileConnectedApps)); await _reveal(t); expect(_step(app), 2);
      await t.tap(_label('AI coach')); await _reveal(t); expect(find.byType(CoachSetup), findsOneWidget); expect(_step(app), 3,
          reason: 'every control of the form is built at once; the key step must wait for a provider to be picked');
      await t.ensureVisible(_label('OpenAI')); await t.pump(); await t.tap(_label('OpenAI')); await _reveal(t);
      // The steps for a model on your own computer (3), OpenRouter (5) and ChatGPT (6) are passed over for OpenAI.
      expect(_step(app), 5); expect(_caption(t), _plain(l.guideCoachPasteKey(l.coachApiKeyLabel)));
      final field = find.byKey(CoachSetup.apiKeyKey);
      expect(t.getRect(find.byKey(GuideStepCard.cardKey)).overlaps(t.getRect(field)), isFalse, reason: 'the card leaves the key field free to paste into');
      await t.tap(find.descendant(of: field, matching: find.byType(TextField))); await _reveal(t); expect(_step(app), 8);
      expect(_caption(t), _plain(l.guideCoachListModels(l.coachListModels)));
      expect(t.getRect(find.byKey(GuideStepCard.cardKey)).overlaps(t.getRect(field)), isFalse, reason: 'still free while the key is pasted'); });
    Future<(LiveGuideApp, AppLocalizations)> toProvider(WidgetTester t) async {
      FlutterSecureStorage.setMockInitialValues({}); final app = await pumpLiveGuideApp(t, coachConfig: CoachConfig());
      await _startFromHelp(t, app, 'coach-setup'); final l = _l(t);
      await t.tap(find.byType(ProfileAvatar).hitTestable().first); await _reveal(t);
      await t.tap(_label(l.profileConnectedApps)); await _reveal(t);
      await t.tap(_label('AI coach')); await _reveal(t); expect(_step(app), 3); return (app, l); }
    Future<void> tapProvider(WidgetTester t, String name) async {
      await t.ensureVisible(_label(name)); await t.pump(); await t.tap(_label(name)); await _reveal(t); }
    Future<void> tapKeyField(WidgetTester t) async { final field = find.byKey(CoachSetup.apiKeyKey); await t.ensureVisible(field); await t.pump();
      await t.tap(find.descendant(of: field, matching: find.byType(TextField))); await _reveal(t); }
    testWidgets('a tap on OpenRouter\'s step does not carry over when the provider changes: OpenAI still gets its key step', (t) async {
      // why: CodeRabbit on PR #1045. The tap was kept for a branch no longer on screen, so List models came up with no key pasted.
      final (app, _) = await toProvider(t); await tapProvider(t, 'OpenRouter'); expect(_step(app), 6);
      // Its target opens a browser: record the tap the way the overlay does for it.
      _run(app).targetTapped(); await _reveal(t);
      await tapProvider(t, 'OpenAI'); expect(_step(app), 5, reason: 'OpenRouter\'s tap is stale once OpenAI is picked'); });
    testWidgets('a tap on ChatGPT\'s sign-in does not move on while the button is still up', (t) async {
      // why: CodeRabbit on PR #1045. The tap advanced to List models while sign-in was open, cancelled, or had
      // plan usage refused; List models stays disabled until plan usage is allowed.
      final (app, _) = await toProvider(t); await tapProvider(t, 'ChatGPT');
      // Choosing ChatGPT opens the terms sheet first; cancel it and the sign-in button stays.
      await t.tap(find.text('Cancel').last); await _reveal(t); expect(_step(app), 7);
      expect(find.byKey(CoachSetup.chatgptSignInKey), findsOneWidget);
      // Its target opens a browser: record the tap the way the overlay does for it.
      _run(app).targetTapped(); await _reveal(t);
      // List models sits further down the lazy form and the overlay holds the run while it
      // searches for it: read the real page directly, as the Save test does.
      _run(app).observe(app.runner.routes.page!, _l(t));
      expect(_step(app), 7, reason: 'the sign-in button is still there: plan usage is not allowed yet'); });
    Future<void> tapListThenModel(WidgetTester t, AppLocalizations l) async {
      final list = _label(l.coachListModels); await t.ensureVisible(list); await t.pump(); await t.tap(list); await _reveal(t);
      final model = find.descendant(of: find.byKey(CoachSetup.modelKey), matching: find.byType(TextField));
      await t.ensureVisible(model); await t.pump(); await t.tap(model); await _reveal(t); }
    testWidgets('taps after OpenRouter\'s step do not carry Save past OpenAI\'s key step', (t) async {
      // why: CodeRabbit on PR #1045. Model was tapped under OpenRouter, so Save stayed eligible after switching to OpenAI.
      final (app, l) = await toProvider(t); await tapProvider(t, 'OpenRouter'); expect(_step(app), 6);
      _run(app).targetTapped(); await tapKeyField(t); expect(_step(app), 8);
      await tapListThenModel(t, l); expect(_step(app), 10, reason: 'the same provider keeps its progress');
      // The form's list is lazy: scroll back up to the providers.
      final form = find.descendant(of: find.byType(CoachSetup), matching: find.byType(Scrollable)).first;
      await t.scrollUntilVisible(_label('OpenAI'), -200, scrollable: form);
      // On Save's step the overlay shields the provider tiles, so pick OpenAI through the tile's
      // own handler (the provider can also change between steps). Save is scrolled out of the
      // lazy list and the overlay holds the run while it searches: read the real page directly.
      t.widget<Surface>(find.ancestor(of: _label('OpenAI'), matching: find.byType(Surface)).first).onTap!(); await _reveal(t);
      expect(_label('Sign in with OpenRouter'), findsNothing); _run(app).observe(app.runner.routes.page!, l);
      expect(_step(app), 5, reason: 'OpenAI\'s key step was never done'); });
    testWidgets('Back after a refused Save does not finish the guide', (t) async {
      // why: CodeRabbit on PR #1045. Any leave after the Save tap said Done, even when the save had failed.
      final (app, l) = await toProvider(t); await tapProvider(t, 'OpenAI'); await tapKeyField(t); expect(_step(app), 8);
      await tapListThenModel(t, l); expect(_step(app), 10);
      final save = _label(l.actionSave); await t.ensureVisible(save); await t.pump(); await t.tap(save); await _reveal(t);
      expect(find.byType(CoachSetup), findsOneWidget, reason: 'no model: the form stays');
      app.navigator.pop(); await _reveal(t); await _reveal(t);
      expect(find.byType(CoachSetup), findsNothing); expect(_run(app).isExited, isFalse);
      expect(_run(app).state, isNot(isA<GuideFinished>())); });
    testWidgets('a Save that lands after Back still finishes the guide', (t) async {
      // why: CodeRabbit on PR #1045. Back during a slow save moved the run off its last step, and the success
      // that came in after was ignored: the configuration saved but the guide never said Done.
      final (app, l) = await toProvider(t); await tapProvider(t, 'OpenAI'); await tapKeyField(t); expect(_step(app), 8);
      await tapListThenModel(t, l); expect(_step(app), 10);
      // Save tapped (the overlay records it), then Back before the save reports in.
      _run(app).targetTapped(); app.navigator.pop(); await _reveal(t); await _reveal(t);
      expect(find.byType(CoachSetup), findsNothing); expect(_run(app).state, isNot(isA<GuideFinished>()));
      _run(app).lastActionSucceeded(); await _reveal(t);
      expect(_run(app).state, isA<GuideFinished>()); });
    testWidgets('a local provider shows how to let the computer take Wi-Fi requests, below the key field', (t) async {
      // why: R5-7 on PR #1045. These instructions made the local-address card too tall to keep clear of the
      // provider tiles and the key field, so they moved into the form, where the caption points.
      final (app, l) = await toProvider(t); await tapProvider(t, 'Ollama'); expect(_step(app), 4);
      final note = find.text(l.coachLocalServeSteps, skipOffstage: false); expect(note, findsOneWidget);
      expect(t.getRect(note).top, greaterThan(t.getRect(find.byKey(CoachSetup.apiKeyKey, skipOffstage: false)).bottom),
          reason: 'below the key field: above it, it pushes the field under the card');
      await tapProvider(t, 'OpenAI'); expect(find.text(l.coachLocalServeSteps, skipOffstage: false), findsNothing); });
    testWidgets('scrolling the key field out of view does not skip OpenAI\'s key step', (t) async {
      // why: CodeRabbit on PR #1045. The form was a lazily built ListView: once a long model list pushed the key
      // field out of the built range, the key step's branch stopped applying and Save became eligible with no key.
      final models = MockClient((_) async => http.Response(jsonEncode({'data': [for (var i = 0; i < 40; i++) {'id': 'model-$i'}]}), 200));
      await http.runWithClient(() async {
        final (app, l) = await toProvider(t); await tapProvider(t, 'OpenAI'); expect(_step(app), 5);
        // List models without pasting a key (the guide shields the button on this step: use its own handler).
        t.widget<BigButton>(find.byWidgetPredicate((w) => w is BigButton && w.label == l.coachListModels, skipOffstage: false)).onTap!();
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50))); await _reveal(t);
        // Scroll the form to its end, past the key field.
        final form = t.state<ScrollableState>(find.descendant(of: find.byType(CoachSetup), matching: find.byType(Scrollable)).first);
        form.position.jumpTo(form.position.maxScrollExtent); await _reveal(t);
        // Further above than a ListView's default build margin (250 px): a lazy form would have dropped the row.
        // The model list shows eight rows now, so the form ends just past the field.
        expect(t.getRect(find.byKey(CoachSetup.apiKeyKey, skipOffstage: false)).bottom,
            lessThan(t.getRect(find.descendant(of: find.byType(CoachSetup), matching: find.byType(Scrollable)).first).top),
            reason: 'the key field is out of view');
        _run(app).observe(app.runner.routes.page!, l);
        expect(_step(app), 5, reason: 'the key step was never done'); }, () => models); });
    testWidgets('Save finishes the guide only once it saved: a refused save keeps the step up', (t) async {
      // why: CodeRabbit on PR #1045. Save with no model stays on the form, so the guide must not say Done.
      final (app, l) = await toProvider(t); await tapProvider(t, 'OpenAI'); await tapKeyField(t); expect(_step(app), 8);
      final list = _label(l.coachListModels); await t.ensureVisible(list); await t.pump(); await t.tap(list); await _reveal(t);
      expect(_step(app), 9); final model = find.descendant(of: find.byKey(CoachSetup.modelKey), matching: find.byType(TextField));
      await t.ensureVisible(model); await t.pump(); await t.tap(model); await _reveal(t); expect(_step(app), 10);
      final save = _label(l.actionSave); await t.ensureVisible(save); await t.pump(); await t.tap(save); await _reveal(t);
      expect(find.byType(CoachSetup), findsOneWidget, reason: 'no model: the form stays');
      expect(_run(app).state, isA<GuideAtStep>().having((s) => s.index, 'index', 10));
      await t.enterText(model, 'gpt-test'); await _reveal(t);
      // A cloud provider saved without a key stays on the form and says so.
      await t.enterText(find.descendant(of: find.byKey(CoachSetup.apiKeyKey), matching: find.byType(TextField), matchRoot: true), 'sk-test'); await _reveal(t);
      await t.ensureVisible(save); await t.pump(); await t.tap(save); await _reveal(t); await _reveal(t);
      expect(find.byType(CoachSetup), findsNothing, reason: 'saved: the form closes');
      expect(_run(app).state, isA<GuideFinished>()); }); }); }
