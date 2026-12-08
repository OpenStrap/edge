// Real shell + real page fixtures for the cross-cutting r2 guard. The scene table is independent of the guide definitions; coverage is checked exactly.
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:flutter/material.dart'; import 'package:flutter_test/flutter_test.dart'; import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart'; import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart'; import 'package:openstrap_edge/ui2/activity/day_strain.dart';
import 'package:openstrap_edge/ui2/activity/live.dart'; import 'package:openstrap_edge/ui2/activity/picker.dart';
import 'package:openstrap_edge/ui2/activity/setup.dart'; import 'package:openstrap_edge/ui2/activity/zones.dart';
import 'package:openstrap_edge/ui2/guides/guide.dart'; import 'package:openstrap_edge/ui2/guides/guide_catalogue.dart';
import 'package:openstrap_edge/ui2/guides/guide_run.dart'; import 'package:openstrap_edge/ui2/guides/guide_runner.dart';
import 'package:openstrap_edge/ui2/guides/guide_target.dart'; import 'package:openstrap_edge/ui2/guides/live_guide_overlay.dart';
import 'package:openstrap_edge/ui2/profile/alarm.dart'; import 'package:openstrap_edge/ui2/screens/detected_activities.dart';
import 'package:openstrap_edge/ui2/screens/log_workout.dart'; import 'package:openstrap_edge/ui2/screens/naps.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart'; import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/ui2/profile/connected_apps.dart'; import 'package:openstrap_edge/ui2/profile/profile.dart'; import 'package:openstrap_edge/ui2/profile/settings.dart' show MoreSettings, SettingsSection;
import 'package:openstrap_edge/ui2/screens/coach.dart' show CoachSetup; import 'package:path/path.dart' as p; import 'package:sqflite_common_ffi/sqflite_ffi.dart'; import 'live_guide_harness.dart';
const r2Size = Size(412, 915); final r2Locale = lookupAppLocalizations(const Locale('en')); Guide r2Guide(String id) => kGuideCatalogue.firstWhere((e) => e.guide.id == id).guide;
Finder r2Tabs({bool hidden = false}) => find.byWidgetPredicate( (w) => w.runtimeType.toString() == '_TabBar', skipOffstage: !hidden);
Finder r2Tab(int index, {bool hidden = false}) => find.descendant( of: r2Tabs(hidden: hidden), matching: find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_Tab', skipOffstage: !hidden), skipOffstage: !hidden).at(index);
class R2Scene { final String guide, step; final Widget Function()? page; final bool history, staged, manual;
  /// Taps the run has already seen on this page: a step that waits for the previous step's tap (requiresPreviousTap).
  final int priorTaps;
  /// The AI settings form's provider, chosen before the run starts (null: the form's own default).
  final String? provider;
  const R2Scene(this.guide, this.step, {this.page, this.history = false, this.staged = false, this.manual = false, this.priorTaps = 0, this.provider});
  String get id => '$guide/$step'; bool get shell => page == null; } final r2Scenes = <R2Scene>[ const R2Scene('heart-rate-zones', 'open-strain'),
  R2Scene('heart-rate-zones', 'open-zones', page: () => const DayStrainDetail()),
  R2Scene('heart-rate-zones', 'set-own-zones', page: () => const ZonesDetail()), const R2Scene('alarm-schedule', 'open-alarm'),
  R2Scene('alarm-schedule', 'pick-day', page: () => AlarmScreenView( connected: true, schedule: fillDefaultAlarmSchedule(const []))),
  R2Scene('alarm-schedule', 'set-wake-time', page: () => AlarmScreenView( connected: true, schedule: fillDefaultAlarmSchedule([
      const AlarmScheduleEntry(weekday: 1, hour: 7, minute: 30)]))), const R2Scene('add-nap', 'open-naps'),
  R2Scene('add-nap', 'log-nap', page: () => const NapsScreen()), const R2Scene('remove-detected', 'open-detected'),
  R2Scene('remove-detected', 'discard', page: () => const DetectedActivitiesScreen()), const R2Scene('fix-sleep-times', 'change-times'),
  const R2Scene('fix-sleep-times', 'back-to-automatic', manual: true), const R2Scene('delete-workout', 'open-history'),
  const R2Scene('delete-workout', 'delete-session', history: true), const R2Scene('start-workout', 'start-card'),
  R2Scene('start-workout', 'choose-activity', page: () => const ActivityPicker(weightKg: 70)),
  R2Scene('start-workout', 'start', page: () => ActivitySetup(quickStart.first, weightKg: 70)),
  R2Scene('start-workout', 'finish', page: () => liveFor(quickStart.first, weightKg: 70)),
  const R2Scene('log-past-workout', 'open-history'), const R2Scene('log-past-workout', 'log-past', history: true),
  R2Scene('log-past-workout', 'log-it', page: () => const LogWorkout()), const R2Scene('coach-setup', 'coach-open-profile'),
  R2Scene('coach-setup', 'coach-open-app-settings', page: () => const ProfileHome()),
  R2Scene('coach-setup', 'coach-open-connected-apps', page: () => const MoreSettings(section: SettingsSection.app)),
  R2Scene('coach-setup', 'coach-open-ai-coach', page: () => const ConnectedApps()),
  R2Scene('coach-setup', 'coach-pick-provider', page: () => const CoachSetup()),
  R2Scene('coach-setup', 'coach-local-address', page: () => const CoachSetup(), priorTaps: 1, provider: 'Ollama'),
  // The form opens on OpenAI (CoachConfig.defaultBaseUrl): the key field.
  R2Scene('coach-setup', 'coach-paste-key', page: () => const CoachSetup(), priorTaps: 1),
  R2Scene('coach-setup', 'coach-openrouter', page: () => const CoachSetup(), priorTaps: 1, provider: 'OpenRouter'),
  R2Scene('coach-setup', 'coach-chatgpt', page: () => const CoachSetup(), priorTaps: 1, provider: 'ChatGPT'),
  R2Scene('coach-setup', 'coach-list-models', page: () => const CoachSetup(), priorTaps: 2),
  R2Scene('coach-setup', 'coach-pick-model', page: () => const CoachSetup(), priorTaps: 3),
  R2Scene('coach-setup', 'coach-save', page: () => const CoachSetup(), priorTaps: 4), ];
/// Chooses [provider] on the AI settings form. ChatGPT opens its terms sheet at once; the sheet is dismissed (the
/// sign-in cancelled), which leaves the form on ChatGPT with "Continue with ChatGPT" showing.
Future<void> coachPickProvider(WidgetTester t, String provider) async {
  final tile = find.text(provider).first; await t.ensureVisible(tile); await settleLiveGuide(t); await t.tap(tile); await settleLiveGuide(t);
  if (provider == 'ChatGPT') { await t.tapAt(const Offset(10, 10)); await settleLiveGuide(t); } }
/// The coach's settings for a scene whose screens read them (and the keychain behind them); null for every other guide.
CoachConfig? r2CoachConfig(String guide) { if (guide != 'coach-setup') return null; FlutterSecureStorage.setMockInitialValues({}); return CoachConfig(); }
Future<void> r2OpenDb(String name) async { sqfliteFfiInit(); databaseFactory = databaseFactoryFfi; await LocalDb.close();
  LocalDb.dbName = name; await databaseFactory.deleteDatabase(p.join(await databaseFactory.getDatabasesPath(), name)); }
class R2Mounted { final LiveGuideApp app; final GuideRun run; final OverlayEntry? entry; final TargetResolution? initialTarget;
  R2Mounted(this.app, this.run, this.entry, {this.initialTarget}); void removeOverlay() { if (entry == null) { app.runner.exit(); }
    else if (entry!.mounted) { entry!.remove(); } } }
// Shell scenes use the shipped runner; pushed scenes install the actual overlay/run after page preparation under the real shell. Staging Discard
// prepares a fixture; the dedicated pointer tests prove input pass-through.
Future<R2Mounted> pumpR2Scene(WidgetTester t, R2Scene scene, {Size size = r2Size, Brightness brightness = Brightness.light,
  bool singlePending = true, GuideFakeRepo? repo, GlobalKey? captureKey, double devicePixelRatio = 1}) async {
  final guide = r2Guide(scene.guide); repo ??= GuideFakeRepo(sleepSource: scene.manual ? 'manual' : 'auto', singlePending: singlePending);
  // The alarm buzzes the band, so its door only shows with one paired.
  final app = await pumpLiveGuideApp(t, size: size, repo: repo, brightness: brightness, captureKey: captureKey, devicePixelRatio: devicePixelRatio,
      coachConfig: r2CoachConfig(scene.guide), paired: scene.guide == 'alarm-schedule' ? PairedDevice('guide', 'guide-band', generation: 'gen4') : null); if (scene.shell) {
    // Use the shipped runner here: tab-navigation signals may be owned by GuideRunner. A separately inserted run would bypass that real seam.
    final started = await app.runner.start(guide, band: null); expect(started, isA<GuideStarted>());
    final run = (started as GuideStarted).run;
    // Undo scenes represent a run that has already opened the time editor.
    // Starting fresh on an existing manual night is covered separately.
    if (scene.manual) run.targetTapped();
    if (scene.history) { await settleLiveGuide(t, frames: 12);
      await t.tap(find.text(r2Locale.workoutTabHistory)); } final mounted = R2Mounted(app, run, null);
    addTearDown(() { mounted.removeOverlay(); run.dispose(); }); return mounted; }
  final index = [GuideStart.today, GuideStart.sleep, GuideStart.activity, GuideStart.health, GuideStart.settings].indexOf(guide.start);
  await t.tap(r2Tab(index)); await settleLiveGuide(t); if (scene.page != null) {
    // Pin the review's pending data at entry: unrelated remembered moment follow-ups must not select another day in this activity-only fixture.
    final page = scene.guide == 'remove-detected' ? DetectedActivitiesScreen(preloaded: await repo.pendingActivities()) : scene.page!();
    app.navigator.push(MaterialPageRoute<void>(builder: (_) => page)); await settleLiveGuide(t);
    if (scene.provider != null) await coachPickProvider(t, scene.provider!); }
  final run = GuideRun(guide: guide, variant: (guide.variantFor(null) as GuideVariantFound).variant);
  final entry = OverlayEntry(builder: (_) => LiveGuideOverlay(run: run, navigatorKey: app.navigatorKey, routes: app.runner.routes,
    onExit: run.exit, onBackToGuide: () => app.navigator.maybePop())); app.navigator.overlay!.insert(entry);
  // Tap through the earlier steps on this page until the run is on the scene's own step. A real tap rebuilds the
  // form (setState), which re-plans the overlay and so re-observes the page; the bare targetTapped() changes nothing
  // on screen, so the scene observes for it.
  for (var i = 0; i < scene.priorTaps * 3 && run.currentStep?.id != scene.step; i++) {
    await settleLiveGuide(t); if (run.currentStep?.id == scene.step) break; run.targetTapped(); run.observe(app.runner.routes.page, r2Locale); }
  if (scene.priorTaps > 0) { await settleLiveGuide(t); expect(run.currentStep?.id, scene.step, reason: '${scene.id}: the earlier taps reach the step'); }
  final initial = run.variant.steps.firstWhere((s) => s.id == scene.step).target .resolve(app.runner.routes.page!, r2Locale);
  final mounted = R2Mounted(app, run, entry, initialTarget: initial); addTearDown(() { mounted.removeOverlay(); run.dispose(); }); return mounted; }
Future<void> disposeR2(WidgetTester t, R2Mounted mounted) async { mounted.removeOverlay(); await t.pumpWidget(const SizedBox()); mounted.app.dispose(); await t.pump(); }
