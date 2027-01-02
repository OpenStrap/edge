import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import 'ai/briefing.dart' show BriefingPeriod;
import 'coach/coach_config.dart';
import 'ble/garmin_link.dart' show GarminLink;
import 'ble/helio_strap_link.dart' show HelioStrapLink;
import 'data/db.dart';
import 'data/backup_extras.dart' show settingsRestoredSignal;
import 'l10n/app_localizations.dart';
import 'notify/notification_service.dart';
import 'notify/tap_router.dart';
import 'platform/activity_relaunch.dart';
import 'state/app_lock.dart';
import 'state/app_state.dart';
import 'state/clock_format.dart';
import 'state/locale_controller.dart';
import 'state/prefs.dart';
import 'state/units_controller.dart';
import 'telemetry/telemetry_service.dart';
import 'theme/theme_controller.dart';
import 'theme/theme_switcher.dart';
import 'widget/widget_service.dart';
import 'ui2/activity/catalogue.dart';
import 'ui2/activity/live.dart';
import 'ui2/onboarding/pairing.dart' show OnboardingBypass;
import 'ui2/onboarding/profile_setup.dart';
import 'ui2/pairing/device_picker.dart';
import 'ui2/onboarding/splash.dart';
import 'ui2/onboarding/welcome.dart';
import 'ui2/profile/alarm.dart';
import 'ui2/profile/profile.dart';
import 'ui2/screens/ai_briefing.dart';
import 'ui2/screens/athlete_type.dart';
import 'ui2/screens/calm_breathing.dart';
import 'ui2/screens/what_changed.dart';
import 'ui2/screens/health_screen.dart';
import 'ui2/screens/home_screen.dart';
import 'ui2/screens/journal_compose.dart';
import 'ui2/screens/log_workout.dart';
import 'models/activity_suggestion.dart' show ActivityKind;
import 'ui2/screens/detected_activities.dart';
import 'ui2/screens/nutrition_screen.dart';
import 'ui2/screens/sleep_tab.dart';
import 'ui2/screens/wellness_screen.dart';
import 'ui2/screens/workout_screen.dart';
import 'ui2/ui2.dart';
import 'ui2/guides/guide_runner.dart';
import 'ui2/profile/settings.dart' show MoreSettings;
import 'ui2/guides/guide_dim.dart';
import 'ui2/skeleton/unit_paint.dart' show GuideScrollBehavior;

class OpenStrapApp extends StatefulWidget {
  const OpenStrapApp({super.key});
  @override
  State<OpenStrapApp> createState() => _OpenStrapAppState();
}

/// Whether screen reads may use the reader connection at this lifecycle state.
/// Null (no report yet) counts as visible; the observer corrects it on the
/// first report.
@visibleForTesting
bool screenReadsForeground(AppLifecycleState? state) =>
    state != AppLifecycleState.hidden &&
    state != AppLifecycleState.paused &&
    state != AppLifecycleState.detached;

/// A wearable that sends its detail only live has its night recorded from here
/// (`ble/night_stream.dart`), at launch and on every return to the app. A no-op
/// unless its switch is on.
void armNights() {
  unawaited(GarminLink.instance.armNight());
  unawaited(HelioStrapLink.instance.armNight());
}

class _OpenStrapAppState extends State<OpenStrapApp> with WidgetsBindingObserver {
  final _navigatorKey = GlobalKey<NavigatorState>();
  late final _guideRunner = GuideRunner(navigatorKey: _navigatorKey);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    settingsRestoredSignal.addListener(_onSettingsRestored);
    unawaited(LocalDb.setForeground(
        screenReadsForeground(WidgetsBinding.instance.lifecycleState)));
    // Hand the BYOK provider config to AppState (briefing generation + the
    // key-aware AI notification schedule live there).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<AppState>().attachCoachConfig(context.read<CoachConfig>());
      context.read<AppState>().attachLocale(context.read<LocaleController>());
      // Native surfaces hold pre-translated text; re-publish when the
      // language changes, not only on the next derive.
      final loc = context.read<LocaleController>();
      var lastCode = loc.code;
      loc.addListener(() {
        if (!mounted || loc.code == lastCode) return;
        lastCode = loc.code;
        unawaited(WidgetService.refresh(context.read<AppState>().repo));
      });

      final app = context.read<AppState>();
      if (app.isPaired) app.openSession();
    });
  }

  void _onSettingsRestored() {
    if (!mounted) return;
    unawaited(_reloadRestoredSetting('theme_choice',
        context.read<ThemeController>().reloadFromPrefs));
    unawaited(_reloadRestoredSetting('locale_override',
        context.read<LocaleController>().reloadFromPrefs));
    unawaited(_reloadRestoredSetting('units_system',
        context.read<UnitsController>().reloadFromPrefs));
    unawaited(_reloadRestoredSetting('clock_format',
        context.read<ClockFormatController>().reloadFromPrefs));
  }

  Future<void> _reloadRestoredSetting(
      String key, Future<void> Function() reload) async {
    try {
      await reload();
    } catch (error, stack) {
      // Controllers parse before replacing their value, so a malformed pref
      // leaves the current/default choice active while other reloads continue.
      debugPrint('[import] $key reload failed: $error');
      TelemetryService.instance.recordNonFatal(error, stack,
          reason: 'restored $key reload failed');
    }
  }

  @override
  void dispose() {
    settingsRestoredSignal.removeListener(_onSettingsRestored);
    WidgetsBinding.instance.removeObserver(this);
    _guideRunner.dispose();
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() {
    // Keep the app in sync with the OS when the user is on "System".
    context.read<ThemeController>().updatePlatformBrightness(
        WidgetsBinding.instance.platformDispatcher.platformBrightness);
  }

  @override
  void didHaveMemoryPressure() {
    context.read<AppState>().handleMemoryPressure();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final app = context.read<AppState>();
    AppLock.instance.onLifecycle(state);
    if (state == AppLifecycleState.resumed) {
      AppLock.instance.onResume();
      unawaited(LocalDb.setForeground(true));
      armNights();
      app.resumeDerivationRetention();
      // The user may have flipped our notification switch either way in OS
      // Settings while we were backgrounded. Drop the cached authorization
      // decision so the next present/schedule re-reads reality — a denial used
      // to latch for the whole process, silencing every notification and
      // scheduled reminder until a full app restart.
      NotificationService.instance.invalidatePermissionCache();
      // A background relaunch while the phone was locked cannot read the
      // keychain, so the BYOK key can be missing from an otherwise healthy
      // process. Coming to the foreground means the phone is unlocked — take
      // the chance to read it. No-op unless a key is known to exist and is
      // currently unreadable.
      unawaited(context.read<CoachConfig>().refreshKeyOnResume());
      app.maybeFinishFromLiveActivity();
      unawaited(app.retryRouteAfterSettings());
      unawaited(app.maybeStopBreathingFromLiveActivity());
      app.refreshAppStatus(); // re-check OTA + admin banner on every foreground
      app.runCadenceChecks(); // evening wind-down / weekly recap nudges (best-effort)
      // Write access to Apple Health / Health Connect can be revoked in OS
      // Settings while we are backgrounded, and an ungranted HealthKit write
      // silently no-ops — so re-read the per-type status here instead of
      // discovering the revocation on a silently skipped export.
      if (app.healthSyncEnabled) {
        unawaited(app.checkHealth());
        unawaited(app.refreshHealthPermissions());
        unawaited(app.maybeRequestRmssdHealth());
      }
      // A Siri "start breathing" App Intent may have just foregrounded an
      // already-running process (openAppWhenRun doesn't guarantee a fresh
      // launch) — the constructor-time check alone would miss that case.
      unawaited(app.checkPendingSiriRoute());
      unawaited(app.syncExerciseClips());
      // Backups run on foreground, when due — there is no background scheduler
      // that works on both platforms, and a schedule that claims "daily" while
      // delivering whenever the OS feels like it is worse than one that is
      // honest about when it fires.
      unawaited(app.runBackupIfDue());
      // Re-publish the widget snapshot. `has_data` is decided WHEN THE
      // SNAPSHOT IS WRITTEN (WidgetService.push evaluates isStale there), and
      // the widget process never runs Dart — so a snapshot written while fresh
      // stays `has_data: true` forever, and the staleness rule can only ever
      // fire if something re-evaluates it. Foreground is the one moment we
      // know the app is alive and the numbers may have aged: it is cheap (one
      // repository read) and it is what stops a week-old readiness sitting on
      // a lock screen looking current.
      unawaited(WidgetService.refresh(app.repo));
      // Also with no band paired: it lifts the background hold on derivation.
      app.openSession();
      unawaited(app.syncWearableOnOpen());
      app.startScaleWatcher();
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(LocalDb.setForeground(false));
      AppLock.instance.onBackground();
      if (state == AppLifecycleState.paused) {
        // Backgrounded: hand the band to the iOS restore path so it can wake-and-drain
        // in the background (no-op on Android, where the foreground service holds it).
        app.pauseForBackground();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeController>();
    final locale = context.watch<LocaleController>();
    locale.useForPresentation();
    final twelveHour = !context.watch<ClockFormatController>().resolve24h(
        MediaQuery.alwaysUse24HourFormatOf(context));
    return ChangeNotifierProvider<GuideRunner>.value(
      value: _guideRunner,
      // A guide run's dim and skeleton are painted by the components themselves;
      // the scope carries the plan (guides/guide_dim.dart).
      child: GuideDimScope(controller: _guideRunner.dim, child: MaterialApp(
      scrollBehavior: const GuideScrollBehavior(),
      navigatorKey: _navigatorKey,
      title: 'OpenStrap',
      debugShowCheckedModeBanner: false,
      // The palette is the design system's, the CHOICE is still the user's.
      theme: buildTheme(Brightness.light),
      darkTheme: buildTheme(Brightness.dark),
      themeMode: theme.materialThemeMode,
      locale: locale.locale, // null = follow the OS locale
      // First, so a 12-hour choice reaches the time pickers (see the delegate).
      localizationsDelegates: [
        ClockMaterialLocalizationsDelegate(twelveHour: twelveHour),
        ...AppLocalizations.localizationsDelegates,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      // Runs even when `locale:` above has a user override — Flutter still
      // calls this callback, just with [locale.locale] as the sole
      // "device" candidate instead of the real device list, so an override
      // resolves through the same language-match path below and comes back
      // unchanged (LocaleController only ever holds a bare language code
      // that's already in supportedLocales). Flutter's own default
      // resolution falls back to supportedLocales.first when nothing
      // matches — which is whichever language sorts first alphabetically
      // among our .arb files (currently German), not English. Match by
      // language only (none of our locales carry a country/script code)
      // and fall back to English explicitly instead of leaving that to
      // alphabetical luck.
      localeListResolutionCallback: (deviceLocales, supported) {
        for (final deviceLocale in deviceLocales ?? const <Locale>[]) {
          for (final s in supported) {
            if (s.languageCode == deviceLocale.languageCode) return s;
          }
        }
        return const Locale('en');
      },
      builder: (context, child) => _ClockScope(
          child: AppLockScope(
              child: ThemeSwitchOverlay(key: themeSwitchKey, child: child!))),
      navigatorObservers: [TelemetryNavigatorObserver(), _guideRunner.routes],
      home: const _Gate(),
    )));
  }
}

/// Applies the 12/24-hour choice: overrides MediaQuery for time pickers (a
/// 12-hour dial in de/es/fr/pt also needs [ClockMaterialLocalizationsDelegate]),
/// hands the locale's AM/PM text to `formatClock*`, and rebuilds everything
/// below once when either flips, since those context-free helpers can't
/// register a dependency.
class _ClockScope extends StatefulWidget {
  const _ClockScope({required this.child});
  final Widget child;

  @override
  State<_ClockScope> createState() => _ClockScopeState();
}

class _ClockScopeState extends State<_ClockScope> {
  (bool, Locale)? _last;

  @override
  Widget build(BuildContext context) {
    final use24 = context
        .watch<ClockFormatController>()
        .resolve24h(MediaQuery.alwaysUse24HourFormatOf(context));
    bindClockLocalizations(MaterialLocalizations.of(context));
    final now = (use24, Localizations.localeOf(context));
    if (_last != null && _last != now) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        void mark(Element e) {
          e.markNeedsBuild();
          e.visitChildren(mark);
        }

        (context as Element).visitChildren(mark);
      });
    }
    _last = now;
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: use24),
      child: widget.child,
    );
  }
}

// ══════════════════ THE ONBOARDING GATE ══════════════════

/// The gate, as a pure function of its inputs. Onboarding order bugs are
/// the ones users hit exactly once and never forgive, so this is testable
/// without a band, a database or a widget tree.
///
/// [AppRoute.pairing] short-circuits before AppState ever looks at the
/// profile, so a skipped pairing falls through to profile setup rather than
/// straight to the shell — we still want the four numbers.
///
/// [onboarded] is the difference between "has never had a band" and "has no
/// band right now". `AppState.route` only knows the second: a user who forgets
/// their strap after months of use goes `isPaired == false` →
/// [AppRoute.pairing], and `pairingSkipped` is false for anyone who actually
/// paired, so they landed in FIRST-RUN onboarding with all their data behind
/// it and "Skip for now" as the only way back. Onboarding happens once.
AppRoute resolveRoute(AppRoute route,
    {required bool pairingSkipped,
    required bool profileSeen,
    bool onboarded = false}) {
  var r = route;
  if (onboarded && (r == AppRoute.pairing || r == AppRoute.profile)) {
    return AppRoute.shell;
  }
  if (r == AppRoute.pairing && pairingSkipped) r = AppRoute.profile;
  if (r == AppRoute.profile && profileSeen) return AppRoute.shell;
  return r;
}

/// One-way latch: this install has reached the app itself at least once.
///
/// Kept here rather than on [OnboardingBypass] because it is not a bypass —
/// nothing was skipped. It is the record that onboarding HAPPENED, which is
/// the only thing that distinguishes a lost band from a first run.
const String _kOnboarded = 'onboard.completed';

bool get _onboarded => Prefs.getBool(_kOnboarded, false);
void _markOnboarded() {
  if (!_onboarded) Prefs.setBool(_kOnboarded, true);
}

/// Telemetry-only: the last AppRoute we logged, so the gate's build (which
/// also re-runs on a plain theme flip) doesn't double-log.
AppRoute? _telemetryLastRoute;

class _Gate extends StatelessWidget {
  const _Gate();

  @override
  Widget build(BuildContext context) {
    // SELECT, not watch: rebuild only when the ROUTE actually changes (rare) —
    // not on every ~1 Hz AppState tick (live HR, log lines). Watching the whole
    // AppState here used to repaint the entire home stack every second, which
    // starved the background BLE connection on long idle stretches.
    final raw = context.select<AppState, AppRoute>((a) => a.route);
    return ValueListenableBuilder<int>(
      valueListenable: OnboardingBypass.revision,
      builder: (context, _, _) {
        final route = resolveRoute(raw,
            pairingSkipped: OnboardingBypass.pairingSkipped,
            profileSeen: OnboardingBypass.profileSeen,
            onboarded: _onboarded);
        if (route != _telemetryLastRoute) {
          _telemetryLastRoute = route;
          TelemetryService.instance.setContext('app_route', route.name);
          TelemetryService.instance.breadcrumb('route: ${route.name}');
        }
        final Widget resolved = switch (route) {
          // Underlay while the boot splash covers the loading phase — and what
          // the user lands on if the splash's safety cap fires before init
          // completes.
          AppRoute.loading => const _Loading(),
          AppRoute.failed => const _InitFailed(),
          AppRoute.welcome => const WelcomeScreen(),
          AppRoute.pairing => DevicePickerScreen(
              onSkip: () => OnboardingBypass.mark(OnboardingBypass.kPairing),
              onBack: () => context.read<AppState>().backToWelcome()),
          AppRoute.profile => ProfileSetupScreen(
              onDone: () => OnboardingBypass.mark(OnboardingBypass.kProfile)),
          AppRoute.shell => const AppMainShell(),
        };
        // Cold-start splash: covers the whole loading phase and cross-fades out
        // the instant AppState finishes initializing, even mid-play. Shown once
        // per launch; BootSplash latches itself off after.
        return BootSplash(ready: route != AppRoute.loading, child: resolved);
      },
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading();
  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Scaffold(
      backgroundColor: p.bg,
      body: Center(child: CircularProgressIndicator(color: p.on(C.green))),
    );
  }
}

/// Start-up threw. The one screen whose job is to not be a spinner.
///
/// It names the failure with the actual message rather than a friendlier guess,
/// says the data is still on the device (it is — nothing here deletes, and an
/// unopenable database rebuilds itself in `LocalDb`), and offers the retry.
class _InitFailed extends StatelessWidget {
  const _InitFailed();
  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final app = c.watch<AppState>();
    final l = AppLocalizations.of(c);
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l?.initFailedTitle ?? 'OpenStrap could not start',
                    style: F.t2.copyWith(color: p.ink)),
                const SizedBox(height: 8),
                Text(
                  l?.initFailedBody ??
                      'Your data is still on this device. Nothing was '
                          'deleted. A start-up step failed.',
                  style: F.body.copyWith(color: p.ink2, height: 1.5),
                ),
                const SizedBox(height: 16),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: p.card2,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: SelectableText(
                    app.initError ??
                        l?.initFailedNoError ??
                        'No error was recorded.',
                    style: F.cap.copyWith(color: p.ink2),
                  ),
                ),
                const SizedBox(height: 20),
                FilledButton(
                  onPressed: app.retryInit,
                  child: Text(l?.homeTryAgain ?? 'Try again'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ══════════════════ THE SHELL ══════════════════

/// A notification's tab index → the domain that now owns that content.
///
/// The indices come from `tap_router.dart`, which still speaks the original
/// five-tab vocabulary (Today · Sleep · Heart · Body · Workouts). Sleep has a
/// tab again; Heart and Body live in Health. Payloads from older builds keep
/// working, which is the whole point — a notification is scheduled days
/// before it is tapped.
ShellDomain domainForTab(int tab) => switch (tab) {
      1 => ShellDomain.sleep,
      2 || 3 => ShellDomain.health,
      4 => ShellDomain.activity,
      _ => ShellDomain.today,
    };

/// The tab a build with the five-tab bar (Home, Health, Nutrition, Workout,
/// Wellness) saved → where that content lives now.
ShellDomain domainForSavedTab(int old) => switch (old) {
      1 || 4 => ShellDomain.health,
      2 || 3 => ShellDomain.activity,
      _ => ShellDomain.today,
    };

/// The tab to open on: the four-tab index once one was saved, otherwise the
/// old five-tab index translated, so an upgrade lands where the user was.
ShellDomain restoredShellTab() {
  final v2 = Prefs.getInt(Prefs.shellTabV2, -1);
  if (v2 >= 0 && v2 < ShellDomain.values.length) return ShellDomain.values[v2];
  return domainForSavedTab(Prefs.getInt(Prefs.shellTab, 0));
}

/// A deep-link sub-screen route → the domain it belongs to.
///
/// Every `kRoute*` in `tap_router.dart` is here, and unknown routes fall back
/// to Today rather than crashing a cold launch on a payload from an older
/// build.
ShellDomain domainForRoute(String route) => switch (routePath(route)) {
      kRouteAiMorning || kRouteAiEvening => ShellDomain.today,
      // Journal, breathing and medication live behind Health's wellbeing
      // doors, so a back from the pushed screen lands there.
      kRouteJournalCompose ||
      kRouteBreathing ||
      kRouteMeds ||
      kRouteHabits =>
        ShellDomain.health,
      // Water is a journal field logged beside food, and food is a section of
      // Activity.
      kRouteWater => ShellDomain.activity,
      // The movement/sedentary nudges, recovery-ready and step-goal notes:
      // all about what is on Today.
      kRouteMovement ||
      kRouteRecovery ||
      kRouteSteps ||
      kRouteWorkoutSuggestion =>
        ShellDomain.today,
      // The detected-activity reviews (naps and workouts alike). The
      // suggestion cards they are about live on the Activity tab, so the
      // pushed review sits over Activity — the tap lands where the content
      // is, not on Home (issue #113's promise, extended to naps).
      kRouteDetectedActivities => ShellDomain.activity,
      // The forgotten-workout nudge. Activity is the destination itself — the
      // live session bar with its finish control is pinned to the shell there
      // — so screenForRoute stays null for it.
      kRouteWorkoutIdle => ShellDomain.activity,
      // Battery and band alerts. Profile is pushed over Today.
      kRouteProfile => ShellDomain.today,
      // The alarm safety notifications and the alarm-fired note: the alarm
      // lives on the Sleep tab now.
      kRouteAlarm => ShellDomain.sleep,
      kRouteRecap || kRouteAthleteType => ShellDomain.health,
      _ => ShellDomain.today,
    };

// `/profile` and `/recap` are declared in `tap_router.dart` alongside every
// other deep link. They used to be private literals here, which is exactly why
// both landed on Home: absent from tap_router's table, they produced no screen
// request, so the shell fell back to the tab index and never consulted
// [domainForRoute] at all.

/// The focused screen a deep link pushes on top of its domain, when one
/// exists. Null means the domain itself is the destination.
///
/// `/workouts/suggestion` used to be in that list, and it was the one route
/// where the fallback was a broken promise: "Tap to log it" landed on the
/// plain Workouts tab, because the screen that could log it was deleted with
/// `lib/ui/workouts/` and nothing read `workout_suggestions`. There is a
/// destination again, and confirming on it writes a real session.
///
/// `/ai/*` used to be in that list too. It now lands on the briefing itself,
/// which also carries the exact snapshot that was sent to produce it.
Widget? screenForRoute(String route) => switch (routePath(route)) {
      kRouteAiMorning =>
        const AiBriefingScreen(period: BriefingPeriod.morning),
      kRouteAiEvening =>
        const AiBriefingScreen(period: BriefingPeriod.evening),
      kRouteJournalCompose => const JournalCompose(),
      kRouteBreathing => const CalmBreathing(),
      // The hydration reminder lands on the food log, where the water tile
      // carries its own − / + beside the food it belongs with. Nutrition is a
      // pushed page of Activity now, so it is pushed here too.
      kRouteWater => const NutritionScreen(page: true),
      // The medication reminder lands on the checklist itself: Wellness is a
      // pushed page now, so the sub-tab is a constructor argument.
      kRouteMeds => const WellnessScreen(tab: WellnessScreen.medsTab),
      kRouteHabits =>
        const WellnessScreen(tab: WellnessScreen.habitsTab),
      // The detected bout, with the three answers to it: log it, adjust the
      // times first, or say it never happened. PUSHED by `_consume`, so every
      // tap builds a fresh one and the id reaches it.
      kRouteDetectedActivities => DetectedActivitiesScreen(focusId: routeId(route)),
      kRouteWorkoutSuggestion =>
        WorkoutSuggestionScreen(focusId: routeId(route)),
      // Battery, band and sources all live behind this one.
      kRouteProfile => const ProfileHome(),
      // The alarm safety notifications land where either can actually be
      // fixed — the schedule itself.
      kRouteAlarm => const AlarmScreen(),
      // The weekly recap used to land on the Health tab and push nothing,
      // because there was no recap screen to push. There is now: the sweep's
      // findings, which the app has been computing every night and delivering
      // only as a notification you could dismiss into nothing.
      kRouteRecap => const WhatChangedScreen(),
      kRouteAthleteType => const AthleteTypeScreen(),
      _ => null,
    };

/// The signed-in app: [AppShell] with the four real tabs, the deep-link
/// plumbing and the running-workout bar. Public so integration tests (live
/// guides) mount the very shell the app runs, not a copy of its tab mapping.
class AppMainShell extends StatefulWidget {
  const AppMainShell({super.key});
  @override
  State<AppMainShell> createState() => _ShellState();
}

class _ShellState extends State<AppMainShell> implements GuideShellLink {
  /// Restore the last-selected tab so a relaunch lands where the user left off.
  late ShellDomain _domain = restoredShellTab();

  /// AppShell owns its own selection and takes only an `initial`, so a
  /// programmatic jump drives it through this notifier instead of re-keying:
  /// recreating AppShell would rebuild the tab stack and lose every visited
  /// tab's state (scroll position included) on a notification deep link.
  late final ValueNotifier<ShellDomain> _selection;

  AppState? _app;
  GuideRunner? _guideRunner;
  GuideShellLink? _guideShell;
  bool _persistSelection = true;
  AppLifecycleListener? _lifecycle;
  // Set when the launch chain (What's New, HealthKit, daily prompt) is over;
  // until then a resume or unlock must not jump the queue.
  bool _launchPromptDone = false;

  @override
  void initState() {
    super.initState();
    // The "How was yesterday?" offer also gets a chance on every resume; it
    // decides for itself whether today's turn has already been used.
    _lifecycle = AppLifecycleListener(onResume: () {
      if (mounted && _launchPromptDone) {
        unawaited(maybeShowDailyLogPrompt(context));
      }
    });
    // Unlocking is the first chance for a user with App Lock: a launch or a
    // resume finds the app locked and skips.
    AppLock.instance.addListener(_lockChanged);
    // A tapped notification asks for a tab via AppState.navRequest. Jump there,
    // then clear the request so it isn't replayed on rebuild.
    _app = context.read<AppState>();
    _selection = ValueNotifier(_domain);
    _guideRunner = context.read<GuideRunner?>();
    // Guide navigation is temporary; only the user's own tab changes persist.
    _guideShell = this;
    _guideRunner?.attachShell(_guideShell!);
    _app!.navRequest.addListener(_consumeSoon);
    _app!.screenRequest.addListener(_consumeSoon);
    // Android relaunch from the launcher: close screens left open on the
    // engine that outlived the closed Activity (#650).
    ActivityRelaunch.listen(_relaunchNavigator);
    // Cold launch from a tapped notification: the route may already be set
    // before this shell mounted (so the listener never fired). Consume it once
    // attached.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Reaching the shell IS the end of onboarding. Latched here rather than
      // at the pairing screen because an install that upgraded into this build
      // never saw one.
      final existingInstall = _onboarded;
      _markOnboarded();
      _consume();
      // One-time "what's new" after an update (no-op on a fresh install or a
      // release with no notes). Fire-and-forget; it guards its own `mounted`.
      // Then ask for the iOS 27 RMSSD type, which a cold start would otherwise
      // only reach on the next resume. After the notes, so the HealthKit sheet
      // never covers them; only in the foreground, because a background
      // relaunch builds this shell with no one looking.
      final app = _app!;
      final seenBefore = Prefs.getString(Prefs.whatsNewSeenVersion, '');
      unawaited(() async {
        try {
          await maybeShowWhatsNew(context, existingInstall: existingInstall);
          app.allowRmssdPrompt();
          if (screenReadsForeground(WidgetsBinding.instance.lifecycleState)) {
            await app.maybeRequestRmssdHealth();
          }
          // Last, so neither the notes nor a HealthKit dialog sits over the
          // Journal this opens; and not on a launch that just showed the
          // notes, so two sheets never arrive back to back.
          if (mounted &&
              Prefs.getString(Prefs.whatsNewSeenVersion, '') == seenBefore) {
            await maybeShowDailyLogPrompt(context);
          }
        } finally {
          _launchPromptDone = true;
        }
      }());
    });
  }

  NavigatorState? _relaunchNavigator() =>
      mounted ? Navigator.of(context) : null;

  bool _pending = false;

  /// Both requests come from ONE tap and are written one after the other, so
  /// whichever listener fires second used to win — and which one that is
  /// inverts between a warm tap (screen, then nav) and a cold launch (the
  /// post-frame callback, in whatever order it reads them). A `/breathing`
  /// notification therefore landed on Wellness or on Home depending on
  /// whether the app happened to be running. Read the pair together, once
  /// both have landed.
  void _consumeSoon() {
    if (_pending) return;
    _pending = true;
    scheduleMicrotask(() {
      _pending = false;
      _consume();
    });
  }

  void _consume() {
    final app = _app;
    // Leave the request standing if there is no shell to act on it — the next
    // one consumes it in its post-frame callback rather than finding it eaten.
    if (app == null || !mounted) return;
    final s = app.screenRequest.value;
    final tab = app.navRequest.value;
    app.screenRequest.value = null;
    app.navRequest.value = -1;
    // A screen route carries its own domain; the tab index alongside it is
    // the base the payload was built with, not a second destination.
    if (s != null && s.isNotEmpty) {
      _go(domainForRoute(s));
      final screen = screenForRoute(s);
      if (screen != null) {
        Navigator.of(context)
            .push(MaterialPageRoute<void>(builder: (_) => screen));
      }
      return;
    }
    if (tab >= 0) _go(domainForTab(tab));
  }

  @override
  void selectTab(ShellDomain tab) => _go(tab, persist: false);

  @override
  Future<void> openSettings() async {
    if (mounted) await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const MoreSettings()));
  }

  void _go(ShellDomain d, {bool persist = true}) {
    if (d == _domain) return;
    setState(() => _domain = d);
    if (persist) Prefs.setInt(Prefs.shellTabV2, d.index);
    // AppShell reports notifier-driven changes through onSelect as well.
    // Keep guide write suppression scoped to that synchronous notification.
    final previous = _persistSelection;
    _persistSelection = persist;
    try {
      _selection.value = d;
    } finally {
      _persistSelection = previous;
    }
  }

  void _lockChanged() {
    if (mounted && _launchPromptDone && !AppLock.instance.locked) {
      unawaited(maybeShowDailyLogPrompt(context));
    }
  }

  @override
  void dispose() {
    if (_guideShell != null) _guideRunner?.detachShell(_guideShell!);
    _app?.navRequest.removeListener(_consumeSoon);
    _app?.screenRequest.removeListener(_consumeSoon);
    ActivityRelaunch.stop(_relaunchNavigator);
    _lifecycle?.dispose();
    AppLock.instance.removeListener(_lockChanged);
    _selection.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // SELECT, not watch: a bool that flips twice a workout, not the ~1 Hz
    // AppState tick.
    final live = context.select<AppState, bool>((a) => a.activeWorkout != null);
    return PendingReview(ActivityKind.workout, (context, n) => AppShell(
      waiting: {if (n > 0) ShellDomain.activity: reviewText(context, n)},
      initial: _domain,
      selection: _selection,
      banner: live ? const _LiveSessionBar() : null,
      onSelect: (d) {
        _domain = d;
        if (_persistSelection) Prefs.setInt(Prefs.shellTabV2, d.index);
        // Manual tab changes (and Back) must update the notifier too:
        // otherwise it goes stale and a later _go to that stale value fires
        // no change event, so AppShell would not follow the deep link.
        _selection.value = d;
      },
      builder: (c, d) => switch (d) {
        ShellDomain.today => const HomeScreen(),
        ShellDomain.sleep => const SleepTab(),
        ShellDomain.activity => const WorkoutScreen(),
        ShellDomain.health => const HealthScreen(),
      },
    ));
  }
}

/// The way back into a session that is running while its screen is not on
/// screen — minimised, or left behind when the app was killed and relaunched.
///
/// Without it, leaving the live screen orphaned the session: `activeWorkout`
/// stayed open, every later workout was refused, and the only control that
/// could end it was the iOS Live Activity's Finish button. Android had
/// nothing at all.
///
/// No clock: the elapsed time would be stale the moment it was painted, and a
/// per-second rebuild of the whole shell to keep one number honest is not a
/// trade worth making. The number is on the screen this taps through to.
class _LiveSessionBar extends StatelessWidget {
  const _LiveSessionBar();

  /// The activity behind the open session.
  ///
  /// The draft FIRST (it carries the private flag and the entered weight), but
  /// `activeWorkout.type` as the fallback — a session started by the gesture
  /// path creates no draft, and neither does one rehydrated from a `sessions`
  /// row after a crash. Keying on the draft alone meant both of those left the
  /// workout open with no way to reach or end it, and `startWorkout` refuses
  /// every later workout while one is open.
  static Activity? _activityFor(AppState app) => activityByName(
      LiveDraft.current?.activityKey ?? app.activeWorkout?.type);

  /// A second tap while the history loads would open a second live screen on
  /// the same session, and both write its sets.
  static bool _opening = false;

  Future<void> _resume(BuildContext c) async {
    final app = c.read<AppState>();
    final a = _activityFor(app);
    if (a == null || _opening) return;
    final draft = LiveDraft.currentOrOpen(a, app.activeWorkout?.startTime);
    final session = app.activeWorkout?.workoutId;
    final nav = Navigator.of(c);
    final messenger = ScaffoldMessenger.maybeOf(c);
    final failed = AppLocalizations.of(c)?.activityLoadFailed ??
        'Could not load activities. Try again.';
    // The lifter's previous and best. Absent renders as "First time on this
    // lift", which would be a false claim on a resumed session.
    final Map<String, SetHistory> history;
    _opening = true;
    try {
      history = await loadSetHistory();
      await fillDraftSets(draft, session);
    } catch (_) {
      // Not opened on an empty log: its next write would replace the sets.
      messenger?.showSnackBar(SnackBar(content: Text(failed)));
      return;
    } finally {
      _opening = false;
    }
    // Ended, or replaced by another, while the history loaded: a screen for
    // this one must not attach to that.
    if (app.activeWorkout?.workoutId != session ||
        !identical(LiveDraft.current, draft)) {
      return;
    }
    await nav.push(MaterialPageRoute<void>(
      builder: (_) => liveFor(a,
          private: draft?.private,
          weightKg: draft?.weightKg,
          host: activityHost(app, history: history)),
    ));
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final app = c.read<AppState>();
    final a = _activityFor(app);
    final l = AppLocalizations.of(c);
    // A session the app is holding but this build cannot draw — an older
    // build's type key, say. Never nothing: the bar is the ONLY control that
    // can end an open session, and hiding it left the workout open forever
    // with every later one refused. Offer the one action that is certainly
    // right rather than a button that opens the wrong screen.
    if (a == null) {
      final finish =
          l?.shellSessionRunningFinish ?? 'Session running — tap to finish';
      return Container(
        decoration: BoxDecoration(
          color: p.card,
          border: Border(top: BorderSide(color: p.line)),
        ),
        child: Pressable(
          semanticLabel: finish,
          onTap: () => app.stopWorkout(),
          child: Padding(
            padding:
                const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x3),
            child: Row(children: [
              Expanded(
                child: Text(finish, style: F.body.copyWith(color: p.ink)),
              ),
              Icon(LucideIcons.square, size: 18, color: p.ink3),
            ]),
          ),
        ),
      );
    }
    final name = a.displayName(c);
    return Container(
      decoration: BoxDecoration(
        color: p.card,
        border: Border(top: BorderSide(color: p.line)),
      ),
      child: Pressable(
        semanticLabel:
            l?.shellBackToSession(name) ?? 'Back to your $name session',
        onTap: () => _resume(c),
        child: Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: S.x4, vertical: S.x3),
          child: Row(children: [
            Container(
              width: 30,
              height: 30,
              decoration:
                  BoxDecoration(color: p.wash(a.color), borderRadius: R.rSm),
              child: Icon(a.icon, size: 16, color: p.on(a.color)),
            ),
            const SizedBox(width: S.x3),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name,
                        style: F.body.copyWith(
                            color: p.ink, fontWeight: FontWeight.w600),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    Text(l?.shellSessionRunning ?? 'Session running',
                        style: F.over.copyWith(color: p.ink3)),
                  ]),
            ),
            Icon(LucideIcons.chevronUp, size: 20, color: p.ink3),
          ]),
        ),
      ),
    );
  }
}
