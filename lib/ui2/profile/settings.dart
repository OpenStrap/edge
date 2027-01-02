
import 'dart:async';

import '../../l10n/display_text.dart';
import 'step_calibration.dart';
import 'voice_cues_screen.dart';
// Settings, and editing the profile.
//
// Two deliberate departures from the reference design:
//
//   · "Log out" is "Reset all data". Logging out of an app with no server is
//     theatre — it clears a session that does not exist while leaving every
//     byte on disk. The destructive action here is the honest one, and it says
//     what it destroys.
//   · Email, username, bio, location and date of birth are gone from the edit
//     form. None of them feed a metric, and a field that changes nothing is a
//     field that implies an account.


import 'package:flutter/foundation.dart' show defaultTargetPlatform, listEquals, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, FilteringTextInputFormatter;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../compute/hr_max.dart' show plausibleMaxHr;
import '../../compute/profile.dart'
    show plausibleAgeYears, plausibleHeightCm, plausibleWeightKg;
import '../../data/off_lookup.dart';
import '../../health/health_export.dart' show HealthExporter, HealthLinkState;
import '../../health/health_import_state.dart';
import '../../health/health_permission_status.dart'
    show HealthPermissionSummary, HealthWriteAuth;
import '../../health/health_profile_import.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_lock.dart';
import '../../platform/tasker_bridge.dart';
import '../../notify/notification_prefs.dart';
import '../../notify/notification_service.dart';
import '../../platform/app_icon.dart';
import '../../state/app_state.dart';
import '../../state/clock_format.dart';
import '../../state/locale_controller.dart';
import '../../state/prefs.dart';
import '../../state/units_controller.dart';
import '../../state/vitals_only.dart';
import '../../telemetry/health_uploader.dart';
import '../../theme/theme_controller.dart';
import '../ui2.dart';
import '../guides/help_entry.dart';
import 'alarm.dart';
import 'band_notifications.dart';
import 'data.dart';
import 'gallery.dart';
import 'gestures.dart';
import 'health_store.dart';
import 'profile.dart';
import 'wearable_numbers.dart' show WearableDisplay, wearableSettingsGroup;
import '../activity/tiles.dart'
    show liveMapOn, setLiveMapOn, setWorkoutMapOn, workoutMapOn;

/// Unwind the profile stack back to the gate.
///
/// `_Gate` is `MaterialApp.home` — the BOTTOM of the navigator stack — so an
/// action that changes `AppState.route` swaps what is under everything without
/// popping any of it. Resetting all data, forgetting the band and asking to
/// pair again are all route changes taken from a pushed screen, and all three
/// used to leave the user staring at the screen they tapped from, describing a
/// state that no longer existed.
void backToRoot(BuildContext c) =>
    Navigator.of(c).popUntil((r) => r.isFirst);

// ══════════════════ MORE SETTINGS ══════════════════

/// Taps on the version row that reveal the developer group. The conventional
/// gesture, for the conventional reason: it is discoverable by anyone who
/// already knows it and invisible to everyone else.
const kDevTaps = 7;

/// The one developer unlock, behind both version rows (Profile's About and
/// the full Settings page). [tap] is true on the tap that turns it on.
class DevUnlock {
  int _taps = 0;

  bool tap() {
    if (Prefs.getBool(Prefs.devMode, false) || ++_taps < kDevTaps) return false;
    _taps = 0;
    Prefs.setBool(Prefs.devMode, true);
    WearableDisplay.instance.loadDevices().catchError((Object _) {});
    return true;
  }
}

/// The six pages the Profile screen's Settings group opens. Each is this one
/// screen filtered to its groups, so every toggle keeps its one owner.
enum SettingsSection { band, app, analytics, data, privacy, advanced }

String settingsSectionTitle(BuildContext c, SettingsSection s) {
  final l = AppLocalizations.of(c);
  return switch (s) {
    SettingsSection.band => l?.profileSettingsDevice ?? 'Device settings',
    SettingsSection.app => l?.profileSettingsApp ?? 'App settings',
    SettingsSection.analytics => l?.profileSettingsAnalytics ?? 'Analytics',
    SettingsSection.data => l?.profileSettingsData ?? 'Data & storage',
    SettingsSection.privacy => l?.settingsGroupPrivacy ?? 'Privacy',
    SettingsSection.advanced => l?.settingsGroupAdvanced ?? 'Advanced',
  };
}

class MoreSettings extends StatefulWidget {
  /// Null draws every group, as the single Settings page did.
  final SettingsSection? section;
  const MoreSettings({super.key, this.section});

  @override
  State<MoreSettings> createState() => _MoreSettingsState();
}

class _MoreSettingsState extends State<MoreSettings>
    with WidgetsBindingObserver {
  bool _dev = Prefs.getBool(Prefs.devMode, false);

  // Barcode lookup and the workout map are read straight off Prefs on every
  // build and tap, never cached: a backup restore rewrites both while this
  // screen is mounted.
  String _version = '';
  final _unlock = DevUnlock();

  /// The home-screen icon, asked of the OS rather than stored — see
  /// lib/platform/app_icon.dart. Null until the answer arrives, and the row is
  /// not drawn at all where the OS cannot change it.
  AppIconChoice? _icon;

  /// Android's battery-optimization exemption, asked of the OS. Null until it
  /// answers and always null elsewhere, which keeps the row off iOS.
  bool? _bgExempt;
  bool _oemAutostart = false;

  @override
  void initState() {
    super.initState();
    // A backup restore can flip it while this screen is open.
    VitalsOnlyMode.instance.addListener(_vitalsOnlyChanged);
    AppLock.instance.addListener(_vitalsOnlyChanged);
    _readVersion();
    _readIcon();
    if (defaultTargetPlatform == TargetPlatform.android) {
      WidgetsBinding.instance.addObserver(this);
      _readBackground();
    }
    // The developer wearable toggles list the paired devices; best-effort.
    if (_dev) {
      WearableDisplay.instance.loadDevices().catchError((Object _) {});
    }
  }

  @override
  void dispose() {
    VitalsOnlyMode.instance.removeListener(_vitalsOnlyChanged);
    AppLock.instance.removeListener(_vitalsOnlyChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _vitalsOnlyChanged() {
    if (mounted) setState(() {});
  }

  /// The exemption dialog and the OEM screen both answer out of band, by the
  /// user coming back to the app, so the rows re-read the OS on resume rather
  /// than guessing from the tap.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _readBackground();
  }

  Future<void> _readBackground() async {
    final app = context.read<AppState>();
    final exempt = await app.isIgnoringBatteryOptimizations();
    final oem = await app.hasOemAutostartSettings();
    if (mounted) {
      setState(() {
        _bgExempt = exempt;
        _oemAutostart = oem;
      });
    }
  }

  Future<void> _readIcon() async {
    if (!await AppIcon.available()) return;
    final now = await AppIcon.current();
    if (mounted) setState(() => _icon = now);
  }

  /// iOS puts up its own confirmation alert, so there is nothing to confirm
  /// here — but it can also be refused, and a refused change must not be drawn
  /// as if it happened. The row re-reads the OS either way.
  Future<void> _pickIcon(AppIconChoice choice) async {
    if (choice == _icon) return;
    await AppIcon.set(choice);
    final now = await AppIcon.current();
    if (mounted) setState(() => _icon = now);
  }

  Future<void> _readVersion() async {
    try {
      final i = await PackageInfo.fromPlatform();
      if (mounted) setState(() => _version = '${i.version} (${i.buildNumber})');
    } catch (_) {/* no version, no row — and no way in */}
  }

  void _tapVersion() {
    if (_unlock.tap()) setState(() => _dev = true);
  }

  /// The one preference here that is awaited. A revocation that never reached
  /// storage is back ON at the next launch, so it does not get to fail quietly
  /// — the switch still moves (in-session it really is off, nothing is sent),
  /// and the person is told it did not stick.
  Future<void> _toggleAppLock(BuildContext c) async {
    final l = AppLocalizations.of(c);
    final messenger = ScaffoldMessenger.of(c);
    final lock = AppLock.instance;
    String? msg;
    if (lock.enabled) {
      if (!await lock.disable()) msg = l?.settingsAppLockSaveFailed;
    } else {
      switch (await lock.enable(l?.appLockReason ?? 'Unlock OpenStrap')) {
        case AppLockChange.unsupported:
          msg = l?.settingsAppLockUnavailable ??
              'Set a screen lock on this phone first.';
        case AppLockChange.failed:
          msg = l?.settingsAppLockSaveFailed;
        case AppLockChange.done:
        case AppLockChange.cancelled:
          break;
      }
    }
    if (msg != null && messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(msg)));
    }
    if (mounted) setState(() {});
  }

  Future<void> _toggleBarcode(BuildContext c) async {
    final want = !offLookupAllowed;
    final messenger = ScaffoldMessenger.of(c);
    final saved = await setOffLookupAllowed(want);
    if (!mounted) return;
    setState(() {});
    if (!saved) {
      final l = AppLocalizations.of(context);
      messenger.showSnackBar(SnackBar(
        content: Text(l?.settingsBarcodeSaveFailed ??
            'That could not be saved — it may be back next time you '
                'open the app.'),
      ));
    }
  }

  /// Awaited like the barcode switch: an off that never reached storage is
  /// back on at the next launch, so the person is told it did not stick.
  Future<void> _toggleLiveMap(BuildContext c) async {
    final messenger = ScaffoldMessenger.of(c);
    // Resolved before the await: `c` is unusable once Settings is popped.
    final failed = AppLocalizations.of(c)?.settingsBarcodeSaveFailed ??
        'That could not be saved — it may be back next time you '
            'open the app.';
    final saved = await setLiveMapOn(!liveMapOn);
    if (!saved) messenger.showSnackBar(SnackBar(content: Text(failed)));
    if (mounted) setState(() {});
  }

  void _setDev(bool on) {
    Prefs.setBool(Prefs.devMode, on);
    if (on) WearableDisplay.instance.loadDevices().catchError((Object _) {});
    setState(() => _dev = on);
  }

  @override
  Widget build(BuildContext c) {
    // Only what the rows draw: AppState notifies about once a second with a
    // band live. A field read below but missing here goes stale.
    c.select((AppState a) => (
          a.reanalyzing,
          a.reanalyzeProgress,
          a.isPaired,
          a.cycleTrackingEnabled,
          a.autoPause,
          a.bedtimeGuardEnabled,
          a.zoneAlertEnabled,
          a.zoneAlertTargetZone,
          !a.isConnected || a.engine.isWhoopLink,
          a.hrBroadcastEnabled,
          a.hrBroadcastBusy,
          a.phoneStepsEnabled,
          a.sleepHmmStagesEnabled,
          a.sleepStagesV2Enabled,
          a.countRepsEnabled,
          a.telemetryConsent,
          a.healthShareConsent,
          a.updateChecksAvailable,
          a.updateChecksEnabled,
          a.updateAvailable,
          a.updateMandatory,
          a.hrAlertEnabled ? a.hrAlertTarget : null,
          // Stored values a backup restore rewrites under this screen.
          offLookupAllowed,
          workoutMapOn,
          liveMapOn,
          Prefs.logDayRollover,
          AppLock.instance.enabled,
        ));
    final app = c.read<AppState>();
    final units = c.watch<UnitsController>();
    final theme = c.watch<ThemeController>();
    final clock = c.watch<ClockFormatController>();
    final l = AppLocalizations.of(c);
    return MoreSettingsView(
      section: widget.section,
      reanalyzing: app.reanalyzing,
      reanalyzeProgress: app.reanalyzeProgress,
      onReanalyze: () async {
        // The result goes to a snackbar: this page has no status card, and
        // the run outlives a back-swipe, so it is captured before the await.
        final messenger = ScaffoldMessenger.of(c);
        final l = AppLocalizations.of(c);
        String text;
        try {
          (text, _) = await reanalyzeEverything(c, app);
        } catch (e) {
          // A failed readiness read throws rather than returning a note; the
          // Data screen's runner caught it, and so must this row.
          text = l?.dataReanalyzeFailed('$e') ?? 'Re-analysis failed: $e';
        }
        if (text.isEmpty || !messenger.mounted) return;
        messenger.showSnackBar(SnackBar(content: Text(text)));
      },
      // The band's own features (its alarm, buzz alerts, double-tap, step
      // calibration) only where a band is paired; a wearable-only install
      // would open screens that can only say "the band is not connected".
      hasBand: app.isPaired,
      version: _version,
      devMode: _dev,
      onVersionTap: _tapVersion,
      onToggleDev: () => _setDev(false),
      onGallery: () => goto(c, const GalleryScreen()),
      units: (units.system == UnitSystem.imperial
              ? l?.settingsUnitsImperial
              : l?.settingsUnitsMetric) ??
          units.system.label,
      appearance: switch (theme.choice) {
        AppThemeChoice.system => l?.settingsAppearanceSystem ?? theme.choice.label,
        AppThemeChoice.light => l?.settingsAppearanceLight ?? theme.choice.label,
        AppThemeChoice.dark => l?.settingsAppearanceDark ?? theme.choice.label,
      },
      clockFormat: clock.format,
      vitalsOnly: VitalsOnlyMode.instance.on,
      cycleTracking: app.cycleTrackingEnabled,
      workoutMap: workoutMapOn,
      // Read off Prefs on every build, not cached: a backup restore rewrites
      // it while this screen is still mounted, and a cached copy would show
      // the old choice and flip the wrong way on the next tap.
      liveMap: liveMapOn,
      logDayRollover: Prefs.logDayRollover,
      autoPause: app.autoPause,
      bedtimeGuard: app.bedtimeGuardEnabled,
      onToggleBedtimeGuard: () =>
          app.setBedtimeGuardEnabled(!app.bedtimeGuardEnabled),
      zoneAlertEnabled: app.zoneAlertEnabled,
      zoneAlertZone: app.zoneAlertTargetZone,
      showHrBroadcast: !app.isConnected || app.engine.isWhoopLink,
      hrBroadcast: app.hrBroadcastEnabled,
      hrBroadcastBusy: app.hrBroadcastBusy,
      appIcon: _icon,
      onPickIcon: _pickIcon,
      backgroundExempt: _bgExempt,
      showOemAutostart: _oemAutostart,
      onRequestBackgroundExempt: app.requestIgnoreBatteryOptimizations,
      onOpenOemAutostart: app.openOemAutostartSettings,
      phoneSteps: app.phoneStepsEnabled,
      sleepHmm: app.sleepHmmStagesEnabled,
      sleepStagesV2: app.sleepStagesV2Enabled,
      countReps: app.countRepsEnabled,
      showCountReps: !app.isConnected || app.engine.isWhoopLink,
      telemetry: app.telemetryConsent,
      barcodeLookup: offLookupAllowed,
      // Shown when the build has the feature OR when this install already
      // consented under an older build. A consent that cannot be withdrawn is
      // not consent, and the old `lib/ui` toggle died with that package while
      // the pref — and the daily whole-database upload it authorises — did not.
      showHealthShare: kHealthDataContributionEnabled || app.healthShareConsent,
      healthShare: app.healthShareConsent,
      showUpdateChecks: app.updateChecksAvailable,
      updateChecks: app.updateChecksEnabled,
      updateAvailable: app.updateAvailable,
      updateMandatory: app.updateMandatory,
      onAlarm: () => goto(c, const AlarmScreen()),
      onNotifications: () => goto(c, const NotificationSettings()),
      onData: () => goto(c, const DataScreen()),
      onAutomation: () => goto(c, const AutomationSettings()),
      onCycleUnits: () => units.setSystem(units.isImperial
          ? UnitSystem.metric
          : UnitSystem.imperial),
      onCycleAppearance: () => theme.setChoice(AppThemeChoice.values[
          (theme.choice.index + 1) % AppThemeChoice.values.length]),
      // the wind-down body bakes the time in when it's armed, re-arm it now
      onCycleClockFormat: () async {
        try {
          await clock.cycle();
        } finally {
          await app.refreshAiReminders();
        }
      },
      onToggleCycleTracking: () =>
          app.setCycleTrackingEnabled(!app.cycleTrackingEnabled),
      onCycleLogDay: () async {
        final messenger = ScaffoldMessenger.of(c);
        final failed = AppLocalizations.of(c)?.journalComposeSaveFailed ??
            'Could not save it.';
        final i = Prefs.logDayChoices.indexOf(Prefs.logDayRollover);
        final ok = await app.setLogDayRollover(
            Prefs.logDayChoices[(i + 1) % Prefs.logDayChoices.length]);
        if (!ok) {
          messenger.showSnackBar(SnackBar(content: Text(failed)));
        }
        if (mounted) setState(() {});
      },
      onToggleAutoPause: () => app.setAutoPause(!app.autoPause),
      onToggleLiveMap: () => _toggleLiveMap(c),
      onToggleWorkoutMap: () {
        setWorkoutMapOn(!workoutMapOn);
        setState(() {});
      },
      onToggleVitalsOnly: () {
        // The listener rebuilds this screen.
        VitalsOnlyMode.instance.set(!VitalsOnlyMode.instance.on);
        // AppState listens and re-pushes the widgets and reminders.
      },
      onTogglePhoneSteps: () async {
        if (app.phoneStepsEnabled) return app.disablePhoneSteps();
        final messenger = ScaffoldMessenger.of(c);
        final l = AppLocalizations.of(c);
        if (!await app.requestPhoneSteps() && messenger.mounted) {
          messenger.showSnackBar(SnackBar(
              content: Text(l?.settingsStepsPermissionDenied ??
                  'Steps stayed off: motion access was not granted. '
                      'Allow it in system settings.')));
        }
      },
      onToggleSleepStagesV2: () =>
          app.setSleepStagesV2(!app.sleepStagesV2Enabled),
      onToggleSleepHmm: () =>
          app.setSleepHmmStages(!app.sleepHmmStagesEnabled),
      onToggleCountReps: () => app.setCountReps(!app.countRepsEnabled),
      onToggleTelemetry: () async {
        final messenger = ScaffoldMessenger.of(c);
        final saveFailed = AppLocalizations.of(c)?.settingsBarcodeSaveFailed;
        try {
          await app.setTelemetryConsent(!app.telemetryConsent);
        } catch (_) {
          // Collection already follows the tap this session; only the save failed.
          if (!messenger.mounted) return;
          messenger.showSnackBar(SnackBar(
              content: Text(saveFailed ??
                  "Couldn't save that choice. It may reset when the "
                      'app restarts.')));
        }
      },
      onToggleBarcodeLookup: () => _toggleBarcode(c),
      appLock: AppLock.instance.enabled,
      onToggleAppLock: () => _toggleAppLock(c),
      onToggleHealthShare: () => _toggleHealthShare(c, app),
      onToggleUpdateChecks: () =>
          app.setUpdateChecksEnabled(!app.updateChecksEnabled),
      hrAlertTarget: app.hrAlertEnabled ? app.hrAlertTarget : null,
      onHrAlert: () => _editHrAlert(c, app),
      onToggleZoneAlert: () =>
          app.setZoneAlertEnabled(!app.zoneAlertEnabled),
      onCycleZoneAlertZone: () => app.setZoneAlertTargetZone(
          app.zoneAlertTargetZone >= 5 ? 1 : app.zoneAlertTargetZone + 1),
      onToggleHrBroadcast: () => _toggleHrBroadcast(c, app),
      onReset: () => _confirmReset(c, app),
    );
  }
}

/// Pick the home-screen icon, with both options drawn so the choice is made by
/// looking rather than by reading a word.
///
/// Not a [SetRow]: a cycling value row would flip the icon on every tap, and
/// each flip on iOS is a system confirmation alert. Two targets, one tap, no
/// wrong taps to undo.
class _IconRow extends StatelessWidget {
  final AppIconChoice chosen;
  final ValueChanged<AppIconChoice>? onPick;

  const _IconRow({required this.chosen, this.onPick});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: S.x3),
      child: Row(children: [
        Container(
          width: 32,
          height: 32,
          alignment: Alignment.center,
          decoration:
              BoxDecoration(color: p.wash(C.indigo), borderRadius: R.rSm),
          child: Icon(LucideIcons.image, size: 16, color: p.on(C.indigo)),
        ),
        const SizedBox(width: S.x3),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(l?.settingsIconRowTitle ?? 'Icon',
                style: F.body.copyWith(color: p.ink)),
            // The cost, stated where the choice is made. iOS shows its own
            // alert on every change and there is no way to turn that off.
            Text(l?.settingsIconRowConfirmHint ?? 'iPhone will ask you to confirm',
                style: F.over.copyWith(color: p.ink3)),
          ]),
        ),
        const SizedBox(width: S.x2),
        for (final choice in AppIconChoice.values) ...[
          if (choice != AppIconChoice.values.first) const SizedBox(width: S.x2),
          _IconChoice(
            choice: choice,
            selected: choice == chosen,
            onTap: onPick == null ? null : () => onPick!(choice),
          ),
        ],
      ]),
    );
  }
}

class _IconChoice extends StatelessWidget {
  final AppIconChoice choice;
  final bool selected;
  final VoidCallback? onTap;

  const _IconChoice(
      {required this.choice, required this.selected, this.onTap});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    // Decoded at the size it is drawn at: the source is the 1024 px launcher
    // master, and decoding that in full to paint a 36 pt thumbnail is 4 MB of
    // bitmap per option.
    final px = (36 * MediaQuery.devicePixelRatioOf(c)).round();
    return Pressable(
      onTap: onTap,
      semanticLabel:
          '${l?.settingsIconChoiceLabel(choice.label) ?? '${choice.label} icon.'}'
          '${selected ? (l?.settingsSelectedSuffix ?? ' Selected.') : ''}',
      child: Container(
        padding: const EdgeInsets.all(S.x1 / 2),
        decoration: BoxDecoration(
          borderRadius: R.rMd,
          border: Border.all(
              color: selected ? p.on(C.indigo) : p.line, width: selected ? 2 : 1),
        ),
        child: ClipRRect(
          borderRadius: R.rSm,
          child: Image.asset(choice.asset,
              width: 36, height: 36, cacheWidth: px, cacheHeight: px),
        ),
      ),
    );
  }
}

/// Turn the Apple Health / Health Connect EXPORT on or off.
///
/// `setHealthSync` already requests the OS permission and kicks a first sync;
/// the settings row used to be the only thing that was ever missing. Until it
/// existed the app shipped a write entitlement, a usage string and ten Android
/// WRITE_* permissions for a code path that could not run — see
/// docs/internal/UNREACHABLE.md P1. The switch itself now lives on the
/// [HealthStoreScreen]; this is the shared toggle behind it.
///
/// Health Connect has two failure modes that are not refusals and must not be
/// reported as one: it may not be installed, or it may be too old. Both are
/// answered with the action that fixes them rather than an error.
Future<void> toggleHealthSync(AppState app) async {
  if (app.healthSyncEnabled) {
    await app.setHealthSync(false);
    return;
  }
  await app.setHealthSync(true);
  switch (app.healthState) {
    case HealthLinkState.notInstalled:
    case HealthLinkState.needsUpdate:
      await app.installHealthConnect();
    // Just declined: the row says so and opens Health Connect on tap, rather
    // than throwing the user into it.
    case HealthLinkState.needsPermission:
    case HealthLinkState.ready:
    case HealthLinkState.unsupported:
    case HealthLinkState.unknown:
      break;
  }
}

/// One line saying what the export is actually doing right now.
String healthSyncSub(
    BuildContext c, bool on, HealthLinkState state, String store) {
  final l = AppLocalizations.of(c);
  if (!on) {
    return l?.settingsHealthSyncOff(store) ?? 'Off. Nothing is written to $store';
  }
  return switch (state) {
    HealthLinkState.ready => l?.settingsHealthSyncReady(store) ??
        'Writes each day’s sleep, resting heart rate, '
            'HRV, respiratory rate, energy and workouts to $store once it is final',
    HealthLinkState.needsPermission =>
      l?.settingsHealthSyncNeedsPermission(store) ??
          '$store has not granted write access. Tap to open it',
    HealthLinkState.notInstalled => l?.settingsHealthSyncNotInstalled ??
        'Health Connect is not installed. Tap to '
            'get it',
    HealthLinkState.needsUpdate => l?.settingsHealthSyncNeedsUpdate ??
        'Health Connect is too old to write to. Tap to update it',
    HealthLinkState.unsupported => l?.settingsHealthSyncUnsupported ??
        'This device has no health store to write to',
    HealthLinkState.unknown =>
      l?.settingsHealthSyncChecking(store) ?? 'Checking $store…',
  };
}

/// The Connections health-store row's sub-line. Off-state as before; when the write is ON,
/// the per-type permission read decides — a grant revoked in OS Settings
/// shows here immediately (re-read on every foreground resume), instead of
/// only surfacing as a silently skipped export.
String healthStoreSub(BuildContext c, bool on, HealthLinkState state,
    String store, Map<String, HealthWriteAuth> perms) {
  final l = AppLocalizations.of(c);
  if (!on) {
    return l?.settingsHealthSyncOff(store) ?? 'Off. Nothing is written to $store';
  }
  final s = HealthPermissionSummary(perms);
  if (s.anyDenied) {
    return l?.settingsHealthSyncPermsDenied(s.denied, s.total, store) ??
        '${s.denied} of ${s.total} permissions denied in $store — tap to review';
  }
  if (s.allAuthorized) {
    return l?.settingsHealthSyncPermsOk(s.total, store) ??
        'All ${s.total} permissions granted in $store';
  }
  // Permission counts are only meaningful on Apple, where the status read is
  // native. On Android the read is all-unknown by design, so fall through to
  // the availability copy (notInstalled / needsUpdate / ready) instead of
  // printing misleading counts.
  if (HealthExporter.isApple && s.total > 0) {
    // Unreadable is NOT "not decided": unknown means the store did not answer.
    if (s.unknown > 0) {
      return l?.settingsHealthSyncPermsUnknown(s.unknown, s.total, store) ??
          'Permission status could not be read from $store — ${s.unknown} of ${s.total} types unknown';
    }
    // Only notDetermined remains here — "not decided yet" is accurate for it.
    return l?.settingsHealthSyncPermsPartial(s.authorized, s.total, store) ??
        '${s.authorized} of ${s.total} permissions granted in $store — some not decided yet';
  }
  return healthSyncSub(c, on, state, store);
}

/// Set or clear the out-of-workout heart-rate target.
Future<void> _editHrAlert(BuildContext c, AppState app) async {
  final messenger = ScaffoldMessenger.of(c);
  final l = AppLocalizations.of(c);
  // null = dismissed, -1 = turn off, else the bpm.
  final res = await showDialog<int>(
    context: c,
    animationStyle: sheetMotion(c),
    builder: (_) => HrAlertDialog(
        current: app.hrAlertTarget, canTurnOff: app.hrAlertEnabled),
  );
  if (res == null) return;
  await app.setHrAlert(res < 0 ? null : res);
  // Ask in context (foreground) so the alert never needs a background prompt.
  if (res < 0) return;
  if (!await NotificationService.instance.ensurePermission() &&
      messenger.mounted) {
    messenger.showSnackBar(SnackBar(
        content: Text(l?.settingsHrAlertNotifBlocked ??
            'Notifications are blocked, so the alert cannot show. '
                'Allow them in system settings.'),
        action: SnackBarAction(
            label: l?.settingsOpenSystemSettings ?? 'Settings',
            onPressed: NotificationService.instance.openSystemSettings)));
  }
}

/// Owns its controller, so it is disposed with the route and not mid-exit.
@visibleForTesting
class HrAlertDialog extends StatefulWidget {
  const HrAlertDialog({super.key, required this.current, required this.canTurnOff});
  final int? current;
  final bool canTurnOff;
  @override
  State<HrAlertDialog> createState() => HrAlertDialogState();
}

class HrAlertDialogState extends State<HrAlertDialog> {
  late final ctl = TextEditingController(text: widget.current?.toString() ?? '');
  String? err;

  @override
  void dispose() {
    ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext d) {
    final l = AppLocalizations.of(d);
    return AlertDialog(
      scrollable: true,
      title: Text(l?.settingsHrAlertRowTitle ?? 'Heart rate alert'),
      content: TextField(
        controller: ctl,
        autofocus: true,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        decoration: InputDecoration(
            hintText: l?.settingsHrAlertDialogHint ?? 'Target (bpm)',
            errorText: err),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(d).pop(),
            child: Text(l?.actionCancel ?? 'Cancel')),
        if (widget.canTurnOff)
          TextButton(
              onPressed: () => Navigator.of(d).pop(-1),
              child: Text(l?.settingsHrAlertTurnOff ?? 'Turn off')),
        TextButton(
            onPressed: () {
              final v = int.tryParse(ctl.text);
              if (v == null || v < 60 || v > 220) {
                setState(() => err = l?.settingsHrAlertRange ??
                    'Enter a value from 60 to 220 bpm');
                return;
              }
              Navigator.of(d).pop(v);
            },
            child: Text(l?.settingsOk ?? 'OK')),
      ],
    );
  }
}

/// Grant or withdraw the whole-database health contribution.
///
/// Asymmetric on purpose. Granting is confirmed first — it authorises a daily
/// upload of the ENTIRE database, raw signal included, which is the largest
/// thing this app can ever send anywhere. Withdrawing takes effect
/// IMMEDIATELY, with no dialog in the way, and only then says what had already
/// been sent: a revocation you have to confirm is a revocation that can be
/// mis-tapped into staying on.
Future<void> _toggleHealthShare(BuildContext c, AppState app) async {
  if (app.healthShareConsent) {
    await app.setHealthShareConsent(false);
    final last = await HealthUploader.instance.lastUploadAt();
    if (!c.mounted) return;
    final l = AppLocalizations.of(c);
    final t = last?.toLocal();
    final when = t == null
        ? ''
        : '${MaterialLocalizations.of(c).formatMediumDate(t)} '
            '${formatClockMinute(t.hour * 60 + t.minute)}';
    await showDialog<void>(
      context: c,
      animationStyle: sheetMotion(c),
      builder: (d) => AlertDialog(
        scrollable: true,
        title: Text(l?.settingsHealthShareOffTitle ?? 'Contribution off'),
        content: Text(
          last == null
              ? (l?.settingsHealthShareOffNeverUploaded ??
                  'Nothing was ever uploaded. Nothing will be.')
              // What we KNOW, not what we hope: the revocation is posted
              // once, unawaited, with no retry queue, so offline it never
              // arrives and nothing here can tell.
              : (l?.settingsHealthShareOffDetail(when) ??
                  'Nothing further will be uploaded.\n\n'
                      'One copy of your database was uploaded on '
                      '$when. The server '
                      'keeps only the most recent copy per device. We tried to '
                      'tell it your consent is withdrawn — that message is sent '
                      'once and is not retried, so if this phone is offline it '
                      'will not have arrived, and we cannot show you that the copy '
                      'is gone either.'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(d).pop(),
              child: Text(l?.settingsOk ?? 'OK')),
        ],
      ),
    );
    return;
  }
  final l = AppLocalizations.of(c);
  final ok = await showDialog<bool>(
    context: c,
    animationStyle: sheetMotion(c),
    builder: (d) => AlertDialog(
      scrollable: true,
      title: Text(
          l?.settingsHealthShareOnTitle ?? 'Contribute your health data?'),
      content: Text(
        l?.settingsHealthShareOnBody ??
            'Once a day, on Wi-Fi and while charging, a compressed copy of your '
                'ENTIRE database is uploaded — every day of scores and every raw sensor '
                'row the band has sent. It is used to improve the algorithms.\n\n'
                'It is not anonymous in any meaningful sense: it is your whole health '
                'history. You can switch this off at any time, and nothing further '
                'is sent from that moment.',
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(d).pop(false),
            child: Text(l?.settingsNo ?? 'No')),
        TextButton(
            onPressed: () => Navigator.of(d).pop(true),
            child: Text(l?.settingsContribute ?? 'Contribute')),
      ],
    ),
  );
  if (ok == true) await app.setHealthShareConsent(true);
}

Future<void> _confirmReset(BuildContext c, AppState app) async {
  final l = AppLocalizations.of(c);
  final ok = await showDialog<bool>(
    context: c,
    animationStyle: sheetMotion(c),
    builder: (d) => AlertDialog(
      scrollable: true,
      title: Text(l?.settingsResetTitle ?? 'Delete everything?'),
      // Enumerated, because the previous wording ("every measured day, session
      // and profile field") was false in about twenty places: it deleted the
      // derived days and left the labs, the meals, the doses, the breathing
      // sessions, the logged sets, the baselines, the consent flags, the
      // install id, the stored API key and the home-screen widget standing.
      // It now removes all of that, so it can say so.
      content: Text(
        withIosUninstallWarning(c, l?.settingsResetBody ??
            'This permanently deletes this app\'s data on this device:\n\n'
                '· every measured day, sleep, workout and route\n'
                '· every lab result, meal, medication dose, habit, breathing session '
                'and logged set\n'
                '· your journal, cycle log and what the app has learned as your usual\n'
                '· your profile, every preference and any stored AI key\n'
                '· the home-screen widget and every scheduled reminder\n\n'
                'Exported copies and backups in previous or unavailable folders '
                'may remain. Delete those separately.\n\n'
                'The band is unpaired, and it cannot re-send history it has already '
                'handed over. Export from Data & storage first if you want a copy.'),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(d).pop(false),
            child: Text(l?.settingsResetKeepData ?? 'Keep my data')),
        TextButton(
            onPressed: () => Navigator.of(d).pop(true),
            child: Text(l?.settingsResetDeleteEverything ?? 'Delete everything')),
      ],
    ),
  );
  if (ok != true || !c.mounted) return;
  final messenger = ScaffoldMessenger.of(c);
  String? backupCleanupError;
  // The wipe takes a while: show it, and keep a second tap out.
  final nav = Navigator.of(c, rootNavigator: true);
  showDialog<void>(
    context: c,
    animationStyle: sheetMotion(c),
    barrierDismissible: false,
    builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
            content: Text(l?.settingsResetting ?? 'Deleting everything…'))),
  );
  try {
    backupCleanupError = await app.resetAllData();
  } catch (e) {
    nav.pop();
    if (c.mounted) {
      ScaffoldMessenger.of(c).showSnackBar(SnackBar(
        content: Text(l?.dataFailed(e.toString()) ?? 'Failed: $e'),
      ));
    }
    return;
  }
  CommunityNudge.resetSession();
  // resetAllData swaps the gate to Welcome, which is UNDER this screen —
  // without this the user stays on Settings, reading a profile that has been
  // deleted.
  nav.popUntil((r) => r.isFirst);
  if (backupCleanupError != null && messenger.mounted) {
    messenger.showSnackBar(SnackBar(
      content: Text(l?.settingsResetBackupWarning ??
          'App data deleted. Backup cleanup was incomplete. '
              'Some files or folder access may remain.'),
    ));
  }
  if (app.resetLeftChatGpt && messenger.mounted) {
    messenger.showSnackBar(SnackBar(
      content: Text(l?.settingsResetChatGptWarning ??
          'App data deleted, but the ChatGPT sign-in may not be fully removed. '
              'Disconnect OpenStrap in ChatGPT settings to make sure its access is revoked. '
              'Deleting everything again only retries removing what is left on this device.'),
    ));
  }
  if (app.resetLeftIntegrationCreds && messenger.mounted) {
    messenger.showSnackBar(SnackBar(
      content: Text(l?.settingsResetIntegrationCredsWarning ??
          'App data deleted, but an intervals.icu or Hue login could not be removed '
              'from secure storage. Delete everything again to retry.'),
    ));
  }
  if (app.resetLeftPairingKeys && messenger.mounted) {
    messenger.showSnackBar(SnackBar(
      content: Text(l?.settingsResetPairingKeyWarning ??
          'App data deleted, but a sensor pairing key could not be removed '
              'from secure storage. Delete everything again to retry.'),
    ));
  }
}

Future<void> _toggleHrBroadcast(BuildContext c, AppState app) async {
  if (app.hrBroadcastBusy) return;
  final messenger = ScaffoldMessenger.of(c);
  final l = AppLocalizations.of(c);
  if (!app.isConnected) {
    messenger.showSnackBar(SnackBar(
      content: Text(l?.settingsHrBroadcastNeedConnection ??
          'Connect to your band first'),
    ));
    return;
  }
  final r = await app.setHrBroadcast(!app.hrBroadcastEnabled);
  if (r == HrBroadcastResult.applied || !c.mounted) return;
  messenger.showSnackBar(SnackBar(
    content: Text(r == HrBroadcastResult.notSaved
        ? (l?.settingsHrBroadcastNotSaved ??
            'Band updated, but the setting could not be saved')
        : (l?.settingsHrBroadcastFailed ??
            "Couldn't update the band. Try again when it's connected.")),
  ));
}

class MoreSettingsView extends StatelessWidget {
  final String units, appearance;

  /// 12- or 24-hour clock, or whatever the OS says ("System", the default).
  final ClockFormat clockFormat;
  final bool phoneSteps, telemetry, barcodeLookup, cycleTracking, appLock;

  /// The route drawn on the workout screen. Off: a single start pin.
  final bool workoutMap;
  final bool liveMap;
  final bool autoPause;

  /// Minutes past midnight the habits/journal day rolls over at; 0 = midnight.
  final int logDayRollover;

  /// Vitals only: on shows one screen of vitals instead of the four tabs.
  final bool vitalsOnly;

  /// EXPERIMENTAL HMM sleep staging (PR #628 review) — off by default.
  final bool sleepHmm;
  final bool sleepStagesV2;
  final bool countReps, showCountReps;

  /// The live-workout HR-zone-crossing haptic. Off by default; [zoneAlertZone]
  /// (1..5) is only meaningful — and only drawn — while this is on.
  final bool zoneAlertEnabled;
  final int zoneAlertZone;

  /// Out-of-workout heart-rate target in bpm, or null while the alert is off.
  final int? hrAlertTarget;
  /// Buzz when the heart rate stays raised well after the usual bedtime.
  final bool bedtimeGuard;
  final VoidCallback? onToggleBedtimeGuard;
  final bool showHrBroadcast;
  final bool hrBroadcast;
  final bool hrBroadcastBusy;

  /// The home-screen icon, or null where the OS will not change it — Android,
  /// and the managed iOS configurations that refuse. Null means the row is not
  /// drawn: a control that cannot do its one job is worse than no control.
  final AppIconChoice? appIcon;
  final ValueChanged<AppIconChoice>? onPickIcon;

  /// Android only: whether the app is exempt from battery optimization. Null
  /// draws no row — iOS has no such switch, and an unanswered check is not a
  /// reason to show "Allow". Without the exemption Doze, or an OEM task
  /// killer, stops the tracking service and the night never syncs.
  final bool? backgroundExempt;

  /// Android only, on phone makers that keep a separate autostart allowlist
  /// the stock exemption does not cover. The OS cannot say whether it is
  /// granted, so the row is an action, not a state.
  final bool showOemAutostart;
  final VoidCallback? onRequestBackgroundExempt, onOpenOemAutostart;

  /// The health-contribution row appears only where it means something: a
  /// build that has the feature, or an install that already said yes to it.
  final bool showHealthShare, healthShare;


  /// The update-check row appears only on a build that can check.
  final bool showUpdateChecks, updateChecks;

  /// What the last check ANSWERED. The check itself was already running and
  /// already storing its answer; this row is the only place in the app that
  /// says what it found, so without these two the whole poll was a no-op.
  final bool updateAvailable, updateMandatory;

  /// `0.9.26 (57)`, or empty until package_info answers — the About group is
  /// the whole reveal gesture, so it is not drawn against a blank.
  final String version;

  /// Off by default and off on every fresh install. The group it gates is not
  /// a feature: nothing in it is for anyone who has not deliberately asked.
  final bool devMode;

  final VoidCallback? onVersionTap, onToggleDev, onGallery;

  /// Which page this is; null draws every group.
  final SettingsSection? section;

  /// Re-analyze everything, on the Analytics page. [reanalyzeProgress]
  /// is AppState's own progress line; the row is disabled while it runs.
  final bool reanalyzing;
  final String reanalyzeProgress;
  final VoidCallback? onReanalyze;

  /// A band is paired: its own rows show (alarm, zone-alert buzz,
  /// double-tap, step calibration). Default true (gallery, tests).
  final bool hasBand;

  final VoidCallback? onAlarm,
      onNotifications,
      onData,
      onAutomation,
      onCycleUnits,
      onCycleAppearance,
      onCycleClockFormat,
      onToggleVitalsOnly,
      onTogglePhoneSteps,
      onToggleSleepHmm,
      onToggleSleepStagesV2,
      onToggleCountReps,
      onToggleTelemetry,
      onToggleBarcodeLookup,
      onToggleAppLock,
      onToggleCycleTracking,
      onToggleWorkoutMap,
      onToggleLiveMap,
      onCycleLogDay,
      onToggleAutoPause,
      onToggleHealthShare,
      onToggleUpdateChecks,
      onToggleZoneAlert,
      onCycleZoneAlertZone,
      onHrAlert,
      onToggleHrBroadcast,
      onReset;

  const MoreSettingsView({
    super.key,
    this.section,
    this.reanalyzing = false,
    this.reanalyzeProgress = '',
    this.onReanalyze,
    this.units = 'Metric',
    this.appearance = 'System',
    this.clockFormat = ClockFormat.system,
    this.vitalsOnly = false,
    this.appIcon,
    this.onPickIcon,
    this.backgroundExempt,
    this.showOemAutostart = false,
    this.onRequestBackgroundExempt,
    this.onOpenOemAutostart,
    this.phoneSteps = false,
    this.sleepHmm = false,
    this.sleepStagesV2 = false,
    this.countReps = false,
    this.showCountReps = true,
    this.telemetry = false,
    this.barcodeLookup = true,
    this.cycleTracking = false,
    this.workoutMap = false,
    this.liveMap = true,
    this.logDayRollover = 0,
    this.autoPause = false,
    this.bedtimeGuard = false,
    this.onToggleBedtimeGuard,
    this.zoneAlertEnabled = false,
    this.zoneAlertZone = 3,
    this.hrAlertTarget,
    this.onHrAlert,
    this.showHrBroadcast = true,
    this.hrBroadcast = false,
    this.hrBroadcastBusy = false,
    this.showHealthShare = false,
    this.healthShare = false,
    this.showUpdateChecks = false,
    this.updateChecks = true,
    this.updateAvailable = false,
    this.updateMandatory = false,
    this.version = '',
    this.devMode = false,
    this.onVersionTap,
    this.onToggleDev,
    this.onGallery,
    this.onAlarm,
    this.hasBand = true,
    this.onNotifications,
    this.onData,
    this.onAutomation,
    this.onCycleUnits,
    this.onCycleAppearance,
    this.onCycleClockFormat,
    this.onToggleVitalsOnly,
    this.onTogglePhoneSteps,
    this.onToggleSleepHmm,
    this.onToggleSleepStagesV2,
    this.onToggleCountReps,
    this.onToggleTelemetry,
    this.onToggleBarcodeLookup,
    this.onToggleAppLock,
    this.appLock = false,
    this.onToggleCycleTracking,
    this.onToggleWorkoutMap,
    this.onToggleLiveMap,
    this.onCycleLogDay,
    this.onToggleAutoPause,
    this.onToggleHealthShare,
    this.onToggleUpdateChecks,
    this.onToggleZoneAlert,
    this.onCycleZoneAlertZone,
    this.onToggleHrBroadcast,
    this.onReset,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final on = l?.stateOn ?? 'On';
    final off = l?.stateOff ?? 'Off';
    final sec = section;
    bool show(SettingsSection s) => sec == null || sec == s;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(sec == null
                ? (l?.settingsNavTitle ?? 'Settings')
                : settingsSectionTitle(c, sec)),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                // No "Edit profile" here. It lives in one place — Quick access
                // on the Profile screen — because two doors to one form is how
                // a user ends up unsure which one is the real setting.
                if (show(SettingsSection.band))
                settingsGroup(c, l?.settingsGroupTheBand ?? 'The band', [
                  if (hasBand) ...[
                  SetRow(LucideIcons.alarmClock, C.orange,
                      l?.settingsAlarmRowTitle ?? 'Alarm',
                      sub: l?.settingsAlarmRowSub ??
                          'Buzzes on your wrist',
                      onTap: onAlarm),
                  SetRow(LucideIcons.moon, C.purple,
                      l?.settingsBedtimeGuardRowTitle ?? 'Bedtime guard',
                      sub: l?.settingsBedtimeGuardRowSub ??
                          'Buzzes if your heart rate stays 15 to 44 bpm over '
                              'resting for 10 minutes, any time in the 3 hours '
                              'after your usual bedtime. Not during workouts. '
                              'Heart rate only. Needs the app running and the '
                              'band connected. At most two alerts a night.',
                      toggle: bedtimeGuard,
                      chevron: false,
                      onTap: onToggleBedtimeGuard),
                  // Off by default — an existing user did not ask their band
                  // to start buzzing mid-workout. The target-zone row below
                  // only appears once this is on; a target for an alert
                  // that's off is furniture, same rule as battery/water above.
                  SetRow(LucideIcons.heartPulse, C.red,
                      l?.settingsZoneAlertRowTitle ?? 'HR zone alert',
                      sub: l?.settingsZoneAlertRowSub ??
                          'Buzz when your heart rate crosses into or out of '
                              'the target zone during a live workout',
                      toggle: zoneAlertEnabled,
                      chevron: false,
                      onTap: onToggleZoneAlert),
                  if (zoneAlertEnabled)
                    SetRow(LucideIcons.target, C.red,
                        l?.settingsZoneAlertTargetRowTitle ?? 'Target zone',
                        value: l?.settingsZoneAlertTargetRowValue(
                                zoneAlertZone) ??
                            'Zone $zoneAlertZone',
                        chevron: false,
                        onTap: onCycleZoneAlertZone),
                  // The picker died with the old ui tree and the engine kept
                  // running against a mapping nothing could set — the whole
                  // feature was live code pinned at "do nothing".
                  Builder(
                      builder: (c) => SetRow(
                          LucideIcons.hand, C.orange,
                          AppLocalizations.of(c)?.settingsDoubleTapRowTitle ??
                              'Double-tap',
                          sub: AppLocalizations.of(c)
                                  ?.settingsDoubleTapRowSub ??
                              'What a double-tap on the band does',
                          onTap: () => goto(c, const BandGestures()))),
                  if (showCountReps)
                    SetRow(
                      LucideIcons.repeat2,
                      C.purple,
                      l?.settingsCountRepsRowTitle ?? 'Count reps',
                      sub: l?.settingsCountRepsRowSub ??
                          'Curls and triceps, band arm only. Experimental, numbers may be wrong',
                      value: countReps ? on : off,
                      chevron: false,
                      onTap: onToggleCountReps,
                    ),
                  if (showHrBroadcast)
                    SetRow(
                      LucideIcons.radio,
                      C.blue,
                      l?.settingsHrBroadcastRowTitle ?? 'HR broadcast',
                      sub: l?.settingsHrBroadcastRowSub ??
                          'Broadcast live heart rate over standard Bluetooth to gym equipment and fitness apps',
                      value: hrBroadcastBusy ? '…' : '',
                      toggle: hrBroadcastBusy ? null : hrBroadcast,
                      chevron: false,
                      onTap: hrBroadcastBusy ? null : onToggleHrBroadcast,
                    ),
                  ],
                  // Out-of-workout target. Prefs only, off until a number is set.
                  SetRow(LucideIcons.heartPulse, C.red,
                      l?.settingsHrAlertRowTitle ?? 'Heart rate alert',
                      sub: l?.settingsHrAlertRowSub ??
                          'Notify when your heart rate is at or above a target '
                              'while you are not in a workout. Only works while '
                              'a heart rate sensor is connected and the app is '
                              'running. A reminder you set, not a medical alert.',
                      value: hrAlertTarget == null
                          ? off
                          : (l?.settingsHrAlertRowValue(hrAlertTarget!) ??
                              '$hrAlertTarget bpm'),
                      chevron: false,
                      onTap: onHrAlert),
                  if (backgroundExempt != null)
                    SetRow(LucideIcons.batteryCharging, C.green,
                        l?.settingsKeepAliveRowTitle ??
                            'Keep syncing in the background',
                        sub: l?.settingsKeepAliveRowSub ??
                            'So battery saving doesn’t stop the overnight sync',
                        value: backgroundExempt!
                            ? on
                            : (l?.settingsKeepAliveAllow ?? 'Allow'),
                        // Once granted it can only be revoked in the OS
                        // battery settings, so the row stops being a button.
                        chevron: !backgroundExempt!,
                        onTap: backgroundExempt!
                            ? null
                            : onRequestBackgroundExempt),
                  if (showOemAutostart)
                    SetRow(LucideIcons.power, C.green,
                        l?.settingsAutostartRowTitle ?? 'Allow auto-start',
                        sub: l?.settingsAutostartRowSub ??
                            'This phone’s maker needs one more setting before '
                                'the app can keep syncing overnight',
                        onTap: onOpenOemAutostart),
                ]),
                // Band, App, Analytics, Data, Privacy, Advanced: named for what
                // is in them, so nothing needs a sub-line listing its contents.
                // App splits three ways: how the app reads (language, units,
                // the clock, notifications), how it looks, and how a workout
                // behaves. Connections is its own row on Profile.
                if (show(SettingsSection.app))
                settingsGroup(c, l?.settingsGroupGeneral ?? 'General', [
                  Builder(builder: (c) => SetRow(
                      LucideIcons.languages, C.blue,
                      AppLocalizations.of(c)?.profileLanguage ?? 'Language',
                      // Nullable: view-only hosts (tests, gallery) have no controller.
                      sub: languageLabel(c, c.watch<LocaleController?>()?.code),
                      onTap: () => pickLanguage(c))),
                  SetRow(LucideIcons.ruler, C.blue,
                      l?.settingsUnitsRowTitle ?? 'Units',
                      value: units,
                      chevron: false,
                      onTap: onCycleUnits),
                  SetRow(LucideIcons.clock, C.teal,
                      l?.settingsClockFormatRowTitle ?? 'Time format',
                      value: switch (clockFormat) {
                        ClockFormat.system =>
                          l?.settingsClockFormatSystem ?? clockFormat.label,
                        ClockFormat.h24 =>
                          l?.settingsClockFormat24h ?? clockFormat.label,
                        ClockFormat.h12 =>
                          l?.settingsClockFormat12h ?? clockFormat.label,
                      },
                      chevron: false,
                      onTap: onCycleClockFormat),
                  SetRow(LucideIcons.sunMoon, C.indigo,
                      l?.settingsLogDayRowTitle ?? 'Day rolls over at',
                      sub: l?.settingsLogDayRowSub ??
                          'Habits, journal entries and your daily check-in count as the '
                              'previous day until this time. Strain, sleep, '
                              'recovery, water, caffeine and alcohol still follow '
                              'the calendar day.',
                      value: logDayRollover == 0
                          ? (l?.settingsLogDayMidnight ?? 'Midnight')
                          : formatClockMinute(logDayRollover),
                      chevron: false,
                      onTap: onCycleLogDay),
                  SetRow(LucideIcons.bell, C.blue,
                      l?.settingsManageNotificationsRowTitle ??
                          'Manage notifications',
                      sub: l?.settingsManageNotificationsRowSub ??
                          'What may interrupt you, quiet hours, and off '
                              'switches for all of them',
                      onTap: onNotifications),
                  // Opt-in, and it says what it does rather than what it is
                  // about — "Cycle tracking" alone leaves you guessing whether
                  // switching it off throws the entries away.
                  SetRow(LucideIcons.droplet, C.pink,
                      l?.settingsCycleTrackingRowTitle ?? 'Cycle tracking',
                      sub: l?.settingsCycleTrackingRowSubHealth ??
                          'Adds Cycle to Health. Off hides it and keeps '
                              'everything already logged',
                      toggle: cycleTracking,
                      onTap: onToggleCycleTracking),
                ]),
                if (show(SettingsSection.app))
                settingsGroup(c, l?.settingsGroupAppearance ?? 'Appearance', [
                  SetRow(LucideIcons.sun, C.yellow,
                      l?.settingsThemeRowTitle ?? 'Theme',
                      value: appearance,
                      chevron: false,
                      onTap: onCycleAppearance),
                  if (appIcon != null)
                    _IconRow(chosen: appIcon!, onPick: onPickIcon),
                  SetRow(LucideIcons.activity, C.red,
                      l?.settingsVitalsOnlyRowTitle ?? 'Vitals only',
                      sub: l?.settingsVitalsOnlyRowSub ??
                          'Only shows vitals and hides scores. Scores '
                              'are still calculated and saved',
                      toggle: vitalsOnly,
                      chevron: false,
                      onTap: onToggleVitalsOnly),
                ]),
                if (show(SettingsSection.app))
                settingsGroup(c, l?.settingsGroupWorkouts ?? 'Workouts', [
                  SetRow(LucideIcons.volume2, C.teal,
                      l?.voiceCuesTitle ?? 'Voice cues',
                      sub: l?.voiceCuesRowSub ??
                          'Spoken rest and finish prompts in workouts',
                      onTap: () => goto(c, const VoiceCuesScreen())),
                  SetRow(LucideIcons.map, C.green,
                      l?.settingsWorkoutMapRowTitle ?? 'Map on workouts',
                      sub: l?.settingsWorkoutMapRowSub ??
                          'Off shows only where the workout started',
                      toggle: workoutMap,
                      chevron: false,
                      onTap: onToggleWorkoutMap),
                  SetRow(LucideIcons.mapPin, C.green,
                      l?.settingsLiveMapRowTitle ?? 'Live map',
                      sub: l?.settingsLiveMapRowSub ??
                          'Street map under your route during a run, walk or '
                              'ride. Asks CARTO for the tiles around your '
                              'position. Off, the route draws on its own',
                      toggle: liveMap,
                      chevron: false,
                      onTap: onToggleLiveMap),
                  SetRow(LucideIcons.pause, C.orange,
                      l?.settingsAutoPauseRowTitle ?? 'Auto-pause',
                      sub: l?.settingsAutoPauseRowSub ??
                          'Pauses a GPS run, walk or ride when you stop and '
                              'resumes once you are moving fast enough again',
                      toggle: autoPause,
                      chevron: false,
                      onTap: onToggleAutoPause),
                ]),
                // How metrics are worked out: experimental algorithms, step
                // sources and calibration, and re-scoring stored days.
                if (show(SettingsSection.analytics))
                settingsGroup(c, l?.profileSettingsAnalytics ?? 'Analytics', [
                  SetRow(LucideIcons.bedDouble, C.indigo,
                      l?.settingsSleepStagesV2Title ?? 'New sleep stages',
                      sub: l?.settingsSleepStagesV2Sub ??
                          'Experimental. Sorts light, deep and REM a new way.',
                      toggle: sleepStagesV2,
                      chevron: false,
                      onTap: onToggleSleepStagesV2),
                  SetRow(LucideIcons.moonStar, C.indigo,
                      l?.settingsSleepHmmRowTitle ??
                          'Experimental sleep staging (HMM)',
                      sub: l?.settingsSleepHmmRowSub ??
                          'Research algorithm, not a medical device. Off by '
                              'default; applies from the next sync',
                      toggle: sleepHmm,
                      chevron: false,
                      onTap: onToggleSleepHmm),
                  SetRow(LucideIcons.footprints, C.teal,
                      l?.settingsStepsRowTitle ?? 'Steps',
                      sub: l?.settingsStepsRowSub ??
                          'This phone’s own step counter, for the hours the '
                              'band doesn’t cover',
                      toggle: phoneSteps,
                      onTap: onTogglePhoneSteps),
                  // Step calibration. A per-wearer correction for the strap's
                  // own 100 Hz pedometer — see step_calibration.dart for why it
                  // must be measured rather than assumed, and for what makes it
                  // different from the guided calibration app_state.dart
                  // records as removed.
                  if (hasBand)
                  SetRow(
                      LucideIcons.footprints,
                      C.teal,
                      l?.settingsStepCalibration ?? 'Step calibration',
                      sub: l?.settingsStepCalibrationSub ??
                          'Learns how your strap over- or under-counts your own '
                              'walking, and corrects for it',
                      onTap: () => goto(c, const StepCalibrationScreen())),
                  // A repair people go looking for after a flight or an import.
                  // The one-page layout reaches it through the Data group's
                  // Export row (Your data carries it), so only the Analytics
                  // page draws it here.
                  if (sec != null)
                    SetRow(LucideIcons.refreshCcw, C.blue,
                        l?.dataReanalyzeEverything ?? 'Re-analyze everything',
                        sub: l?.dataReanalyzeEverythingSub ??
                            'Scores every day again from what is stored. Needed '
                                'after a long-haul flight, and after an import that '
                                'landed days out of order',
                        value: reanalyzeProgress,
                        chevron: false,
                        onTap: reanalyzing ? null : onReanalyze),
                ]),
                if (show(SettingsSection.data))
                settingsGroup(c, l?.settingsGroupData ?? 'Data', [
                  if (sec == null)
                    SetRow(LucideIcons.download, C.green,
                        l?.settingsExportBackupImportRowTitle ??
                            'Export, backup, import',
                        sub: l?.settingsExportBackupImportRowSub ??
                            'Spreadsheets, a full copy, and bringing history in',
                        onTap: onData)
                  else ...[
                    // Each its own page: the one Your data screen did all four.
                    SetRow(LucideIcons.download, C.green,
                        l?.dataExportGroup ?? 'Export',
                        sub: l?.dataExportRowSub ??
                            'Spreadsheets, heart rate, the database',
                        onTap: () =>
                            goto(c, const DataScreen(section: DataSection.export))),
                    SetRow(LucideIcons.hardDriveDownload, C.purple,
                        l?.dataBackupTitle ?? 'Backup',
                        sub: l?.dataBackupRowSub ??
                            'Automatic copies and backing up now',
                        onTap: () =>
                            goto(c, const DataScreen(section: DataSection.backup))),
                    SetRow(LucideIcons.upload, C.orange,
                        l?.dataImportTitle ?? 'Import',
                        sub: l?.dataImportRowSub ??
                            'A file, or readings from your phone',
                        onTap: () =>
                            goto(c, const DataScreen(section: DataSection.import))),
                    SetRow(LucideIcons.database, C.teal,
                        l?.dataStorageGroup ?? 'Storage',
                        sub: l?.dataStorageRowSub ??
                            'Raw readings, compacting and re-analysing',
                        onTap: () =>
                            goto(c, const DataScreen(section: DataSection.storage))),
                  ],
                ]),
                if (show(SettingsSection.privacy))
                settingsGroup(c, l?.settingsGroupPrivacy ?? 'Privacy', [
                  SetRow(LucideIcons.bug, C.orange,
                      l?.settingsCrashReportsRowTitle ?? 'Crash reports',
                      sub: l?.settingsCrashReportsRowSub ??
                          'Crash reports and usage counts, tied to a random install ID. No health data',
                      toggle: telemetry,
                      onTap: onToggleTelemetry),
                  // The food log's one outbound call. Named by what it sends,
                  // not by the feature it powers — a scan is the only thing
                  // that triggers it and the barcode is the whole payload.
                  SetRow(LucideIcons.scanBarcode, C.domFood,
                      l?.settingsBarcodeLookupRowTitle ??
                          'Look barcodes up online',
                      sub: l?.settingsBarcodeLookupRowSub ??
                          'Sends a scanned barcode to openfoodfacts.org',
                      toggle: barcodeLookup,
                      onTap: onToggleBarcodeLookup),
                  SetRow(LucideIcons.lock, C.blue,
                      l?.settingsAppLockRowTitle ?? 'App lock',
                      sub: l?.settingsAppLockRowSub ??
                          'Ask for Face ID, fingerprint or passcode when '
                              'the app opens',
                      toggle: appLock,
                      onTap: onToggleAppLock),
                  if (showHealthShare)
                    SetRow(LucideIcons.cloudUpload, C.red,
                        l?.settingsContributeHealthDataRowTitle ??
                            'Contribute my health data',
                        sub: l?.settingsContributeHealthDataRowSub ??
                            'Uploads your whole database once a day, on '
                                'Wi-Fi and charging, to improve the algorithms',
                        toggle: healthShare,
                        onTap: onToggleHealthShare),
                  if (showUpdateChecks)
                    SetRow(LucideIcons.refreshCw, C.blue,
                        l?.settingsCheckForUpdatesRowTitle ??
                            'Check for updates',
                        sub: updateMandatory
                            ? (l?.settingsUpdateBelowMinimum ??
                                'This build is below the minimum supported '
                                    'build. Install the newer release from GitHub')
                            : updateAvailable
                                ? (l?.settingsUpdateAvailable ??
                                    'A newer build is published on GitHub')
                                : (l?.settingsUpdateCheckSub ??
                                    'Asks the release server on launch. It sees '
                                        'your IP address and when you open the app'),
                        toggle: updateChecks,
                        onTap: onToggleUpdateChecks),
                ]),
                if (show(SettingsSection.advanced))
                settingsGroup(c, l?.settingsGroupAdvanced ?? 'Advanced', [
                  SetRow(LucideIcons.workflow, C.indigo,
                      l?.settingsTaskerShortcutsRowTitle ??
                          'Tasker and Shortcuts',
                      // The row states the asymmetry rather than leaving it to
                      // the screen: someone on an iPhone should learn what they
                      // are not getting before they tap into it.
                      sub: defaultTargetPlatform == TargetPlatform.android
                          ? (l?.settingsAutomationSubAndroid ??
                              'React to a sync, or buzz the band')
                          : (l?.settingsAutomationSubIos ??
                              'Buzz the band from a shortcut'),
                      onTap: onAutomation),
                ]),
                // How a non-WHOOP wearable's numbers are drawn. Developer
                // only while every wearable is (rule R6).
                if (devMode && show(SettingsSection.analytics))
                  wearableSettingsGroup(c),
                // On the sectioned pages About lives on the Profile screen,
                // which also carries the version row's developer unlock.
                if (sec == null)
                settingsGroup(c, l?.settingsGroupAbout ?? 'About', [
                  if (version.isNotEmpty)
                    SetRow(LucideIcons.info, C.n500,
                        l?.settingsVersionRowTitle ?? 'Version',
                        value: version, chevron: false, onTap: onVersionTap),
                  // Where the licences of what this app uses are written out
                  // in full. Open Food Facts' ODbL asks for the notice to be
                  // reachable, not only for the credit beside the numbers.
                  SetRow(LucideIcons.scale, C.n500,
                      l?.settingsNoticesLicencesRowTitle ??
                          'Notices and licences',
                      sub: l?.settingsNoticesLicencesRowSub ??
                          'Trademarks, data sources, open-source licences',
                      external: true,
                      onTap: () => launchUrl(
                          Uri.parse(
                              'https://openstrap.github.io/edge/notice.html'),
                          mode: LaunchMode.externalApplication)),
                ]),
                if (devMode && show(SettingsSection.advanced))
                  settingsGroup(c, l?.settingsGroupDeveloper ?? 'Developer', [
                    SetRow(LucideIcons.layoutGrid, C.purple,
                        l?.settingsComponentGalleryRowTitle ??
                            'Component gallery',
                        sub: l?.settingsComponentGalleryRowSub ??
                            'Every component, at any text scale, in either '
                                'theme',
                        onTap: onGallery),
                    SetRow(LucideIcons.code, C.n500,
                        l?.settingsDeveloperModeRowTitle ?? 'Developer mode',
                        value: on, chevron: false, onTap: onToggleDev),
                  ]),
                if (show(SettingsSection.data)) ...[
                const SizedBox(height: S.x6),
                Surface(
                  pad: const EdgeInsets.symmetric(horizontal: S.x4),
                  child: SetRow(LucideIcons.trash2, C.red,
                      l?.settingsResetAllDataRowTitle ?? 'Reset all data',
                      danger: true, chevron: false, onTap: onReset),
                ),
                ],
                HelpReportFooter(onHelp: () => openHelp(c)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ══════════════════ NOTIFICATIONS ══════════════════
//
// There are exactly three things this app may put in your notification shade:
// the alarm, the day's aggregated exception, and the weekly lookback when the
// week contained something. The app used to be able to emit around twenty-two
// kinds — hydration slots, step goals, posture nudges, AI briefings — and none
// of them had a switch anywhere in the app, so the only way to stop any of it
// was the OS. A notification the user cannot turn off is a bug, which makes
// this screen part of the fix rather than a nicety on top of it.
//
// The alarm is deliberately not switchable here: its off switch is cancelling
// the alarm, and burying a second one in settings is how an alarm silently
// fails to wake someone.
//
// The water reminder is on this screen and IS a shade entry — a strap buzz and
// a phone notification at the same minute, because a buzz alone needs a live
// link and a live isolate and so is not a reminder. It reminds you to LOG a
// drink — the app measures no hydration and this screen may never imply it
// does. See MT-14 in IDEAS.md.

class NotificationSettings extends StatefulWidget {
  const NotificationSettings({super.key});

  @override
  State<NotificationSettings> createState() => _NotificationSettingsState();
}

class _NotificationSettingsState extends State<NotificationSettings>
    with WidgetsBindingObserver {
  NotificationPrefs? _prefs;
  bool _granted = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from OS Settings: re-read the real grant, or the "off at the system
    // level" card stays up after the user has already fixed it.
    if (state == AppLifecycleState.resumed) _recheck();
  }

  Future<void> _recheck() async {
    final granted = await NotificationService.instance.hasPermission();
    if (mounted && granted != _granted) setState(() => _granted = granted);
  }

  Future<void> _load() async {
    final p = await NotificationPrefs.load();
    final granted = await NotificationService.instance.hasPermission();
    if (!mounted) return;
    setState(() {
      _prefs = p;
      _granted = granted;
    });
  }

  /// Whether the strap-buzz relay exists on this platform. Android only —
  /// iOS gives no app access to another app's notifications — and the row is
  /// absent rather than disabled there, so there is nothing to explain.
  bool get _relaySupported {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    // It buzzes the band: no band, no row.
    try {
      return context.read<AppState>().isPaired;
    } catch (_) {
      return true; // no AppState above (gallery): as before
    }
  }

  /// Null hides the row: not iOS, or no band to buzz.
  bool? get _callBuzz {
    if (defaultTargetPlatform != TargetPlatform.iOS) return null;
    try {
      final app = context.read<AppState>();
      return app.isPaired ? app.callBuzzer.enabled : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _setCallBuzz(bool on) async {
    final ok = await context.read<AppState>().callBuzzer.setEnabled(on);
    if (!mounted) return;
    setState(() {});
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(
              AppLocalizations.of(context)?.settingsBarcodeSaveFailed ??
                  'That could not be saved — it may be back next time you '
                      'open the app.')));
    }
  }

  Future<void> _apply(NotificationPrefs next) async {
    setState(() => _prefs = next);
    // Read now: none of this may be skipped because the screen was left while
    // the save or the reminder pass was still running.
    final app = context.read<AppState>();
    await next.save();
    // the water buzz is an in-memory timer, not an OS slot — re-arm it here or
    // the switch only takes effect at the next launch.
    await app.armWaterReminder(next);
    // the low-battery threshold is restored once per process — push the new
    // value into the alert pipeline or it applies only after a restart.
    await app.refreshBatteryThreshold(next);
    // Re-run the scheduler so a switch that was just turned off actually
    // cancels what it was standing for, rather than taking effect at some
    // later resume.
    //
    // Through AppState, not straight at the NotificationCenter: the medication
    // slots need the med schedule and the check-in needs today's journal, and
    // only AppState can read either. Calling the centre directly cancels what
    // the switch turned off and arms nothing back, so meds stayed silent until
    // the next foreground pass.
    await app.refreshAiReminders();
  }

  /// The one contextual moment left where prompting is honest: the user is
  /// standing in the notifications screen, having just asked for one.
  ///
  /// Once the OS holds a denial the request is a silent no — the dialog never
  /// shows again — so a refusal sends the user to the system page instead of
  /// leaving the button doing nothing. The OS gives no way to tell a denial
  /// from just now apart from one made at pairing, so both land there.
  Future<void> _requestPermission() async {
    final svc = NotificationService.instance;
    final ok = await svc.ensurePermission();
    if (mounted) setState(() => _granted = ok);
    if (!ok && mounted) await svc.openSystemSettings();
  }

  @override
  Widget build(BuildContext c) {
    final p = _prefs;
    return NotificationSettingsView(
      prefs: p ?? const NotificationPrefs(),
      loaded: p != null,
      granted: _granted,
      relaySupported: _relaySupported,
      callBuzz: _callBuzz,
      onCallBuzzChanged: _setCallBuzz,
      onChanged: _apply,
      onRequestPermission: _requestPermission,
    );
  }
}

class NotificationSettingsView extends StatelessWidget {
  final NotificationPrefs prefs;
  final bool loaded, granted;

  /// Android only. False hides the strap-buzz relay row entirely rather than
  /// showing a control that cannot work.
  final bool relaySupported;

  /// iOS only: buzz the strap while a call rings. Null hides the row.
  final bool? callBuzz;
  final ValueChanged<bool>? onCallBuzzChanged;

  final Future<void> Function(NotificationPrefs next)? onChanged;
  final VoidCallback? onRequestPermission;

  const NotificationSettingsView({
    super.key,
    this.prefs = const NotificationPrefs(),
    this.loaded = true,
    this.granted = true,
    this.relaySupported = false,
    this.callBuzz,
    this.onCallBuzzChanged,
    this.onChanged,
    this.onRequestPermission,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    void set(NotificationPrefs next) => onChanged?.call(next);
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(l?.settingsNotificationsNavTitle ?? 'Notifications'),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                // Above the banner: it needs no notification permission, so
                // "nothing below can reach you" is not about it.
                if (loaded) ...[
                  if (callBuzz case final on?) ...[
                    settingsGroup(c, l?.settingsGroupTheStrap ?? 'The strap', [
                      SetRow(LucideIcons.phoneIncoming, C.green,
                          l?.settingsCallBuzzRowTitle ??
                              'Buzz on incoming calls',
                          sub: l?.settingsCallBuzzRowSub ??
                              'The band vibrates while a call rings',
                          toggle: on,
                          chevron: false,
                          onTap: () => onCallBuzzChanged?.call(!on)),
                    ]),
                    // Shown before it is switched on too: the cost is what
                    // the choice is about.
                    StatusCard(
                      l?.settingsCallBuzzWarnTitle ??
                          'Batteries will drain faster',
                      l?.settingsCallBuzzWarnBody ??
                          'To notice calls with the screen locked, the app keeps live heart rate on all the time. The band and the phone will need charging more often. Swiping the app away stops call alerts.',
                      icon: LucideIcons.triangleAlert,
                    ),
                  ],
                ],
                if (loaded && !granted)
                  StatusCard(
                    l?.settingsNotificationsOffSystemTitle ??
                        'Notifications are off at the system level',
                    l?.settingsNotificationsOffSystemBody ??
                        'Nothing below can reach you until the OS lets it.',
                    fix: l?.settingsTurnThemOn ?? 'Turn them on',
                    icon: LucideIcons.bellOff,
                    onFix: onRequestPermission,
                  ),
                if (loaded) ...[
                  settingsGroup(
                      c,
                      l?.settingsGroupManageNotifications ??
                          'Manage notifications', [
                    SetRow(LucideIcons.heartPulse, C.red,
                        l?.settingsHealthExceptionsRowTitle ??
                            'Health exceptions',
                        sub: l?.settingsHealthExceptionsRowSub ??
                            'One a day at most, and only when something moved away from your usual',
                        toggle: prefs.healthEnabled,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            healthEnabled: !prefs.healthEnabled))),
                    SetRow(LucideIcons.watch, C.orange,
                        l?.settingsBandAlertsRowTitle ?? 'Band alerts',
                        sub: l?.settingsBandAlertsRowSub ??
                            'Flat battery, on the charger, gone quiet',
                        toggle: prefs.deviceEnabled,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            deviceEnabled: !prefs.deviceEnabled))),
                    // On by default, unlike the reminders below: this exists to
                    // catch a wake alarm that silently isn't going to fire, and
                    // starting silent would defeat the point.
                    SetRow(LucideIcons.alarmClock, C.red,
                        l?.settingsAlarmLatchFailedRowTitle ??
                            'Alarm not confirmed',
                        sub: l?.settingsAlarmLatchFailedRowSub ??
                            'Warn when the band never confirms an alarm this '
                                'app just armed',
                        toggle: prefs.alarmLatchFailedEnabled,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            alarmLatchFailedEnabled:
                                !prefs.alarmLatchFailedEnabled))),
                    // Also on by default, same reasoning: silent whenever an
                    // alarm IS armed for tonight, so it only ever speaks up
                    // about a real gap.
                    SetRow(LucideIcons.moon, C.red,
                        l?.settingsAlarmNightCheckRowTitle ??
                            'No-alarm check-in',
                        sub: l?.settingsAlarmNightCheckRowSub ??
                            'A 7pm heads-up on any night with no wake alarm '
                                'armed — silent otherwise',
                        toggle: prefs.alarmNightCheckEnabled,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            alarmNightCheckEnabled:
                                !prefs.alarmNightCheckEnabled))),
                    // The low-battery levels, only while band alerts are on —
                    // a level for a muted alert is furniture, same rule as
                    // the water row below.
                    if (prefs.deviceEnabled)
                      SetRow(LucideIcons.batteryLow, C.orange,
                          l?.settingsAlertMeAtRowTitle ?? 'Alert me at',
                          sub: l?.settingsBatteryLevelsRowSub ??
                              'One warning at each level as the band drains',
                          value: batteryLevelsLabel(
                              prefs.batteryAlertLevels, l),
                          onTap: () async {
                        final next =
                            await _pickBatteryLevels(c, prefs.batteryAlertLevels);
                        if (next != null) {
                          set(prefs.copyWith(batteryAlertLevels: next));
                        }
                      }),
                    // The retained recovery-channel switch, now with a real
                    // event behind it again: the morning "recovery is ready"
                    // note. It was cut in the three-class cull and sat dead —
                    // emitted, classified null, dropped. Settings › Vitals
                    // only never sends it (the note is the score), so the
                    // switch goes with it.
                    if (!VitalsOnlyMode.instance.on)
                    SetRow(LucideIcons.activity, C.green,
                        l?.settingsRecoveryReadyRowTitle ?? 'Recovery ready',
                        sub: l?.settingsRecoveryReadyRowSub ??
                            'A note when your morning recovery score lands or '
                                'your athlete type changes',
                        toggle: prefs.recoveryEnabled,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            recoveryEnabled: !prefs.recoveryEnabled))),
                    // Says what it DOES now: the finding is computed from the
                    // week's own crossday rollup (medical flags first, then a
                    // plainly-stated resting-HR drift), and most weeks still
                    // say nothing — which is the point.
                    SetRow(LucideIcons.calendarDays, C.purple,
                        l?.settingsWeeklyLookbackRowTitle ??
                            'Weekly lookback',
                        sub: l?.settingsWeeklyLookbackRowSub ??
                            'Sunday evening, but only for a week that '
                                'actually found something. Most weeks are quiet',
                        toggle: prefs.remindersEnabled,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            remindersEnabled: !prefs.remindersEnabled))),
                    SetRow(LucideIcons.radar, C.green,
                        l?.settingsDetectedWorkoutsRowTitle ?? 'Detected workouts',
                        sub: l?.settingsDetectedWorkoutsSub ??
                            'Notifies you when a workout is detected. It is listed in Detected activities either way',
                        toggle: prefs.autoDetectEnabled, chevron: false,
                        onTap: () => set(prefs.copyWith(autoDetectEnabled: !prefs.autoDetectEnabled))),
                    SetRow(LucideIcons.moon, C.blue,
                        l?.activityNapAlerts ?? 'Detected naps',
                        sub: l?.settingsDetectedNapsSub ??
                            'Notifies you when a nap needs review. It waits in Detected activities either way',
                        toggle: prefs.napDetectEnabled, chevron: false,
                        onTap: () => set(prefs.copyWith(napDetectEnabled: !prefs.napDetectEnabled))),
                    // Off by default, and it is the switch that lets the nudge
                    // be scheduled at all — see
                    // NotificationService.schedulableIds. It had none, so it
                    // was refused there and had never once fired. Covers BOTH
                    // sedentary surfaces: the OS-scheduled two-hour-still
                    // one-shot, and the foreground desk-posture check (which
                    // also buzzes the band when it fires).
                    SetRow(LucideIcons.footprints, C.orange,
                        l?.settingsMovementNudgeRowTitle ?? 'Movement nudge',
                        sub: l?.settingsMovementNudgeRowSub ??
                            'Two hours after the app last picked up movement from your band, or after 90 minutes at a desk. A phone notification plus a buzz on the band when it’s connected',
                        toggle: prefs.movementEnabled,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            movementEnabled: !prefs.movementEnabled))),
                    // The wind-down nudge. Silent until the Sleep Coach has
                    // actually LEARNED a bedtime — the nudge's whole content
                    // is that time, so there is no honest fallback.
                    SetRow(LucideIcons.moonStar, C.indigo,
                        l?.settingsWindDownRowTitle ?? 'Wind-down',
                        sub: l?.settingsWindDownRowSub ??
                            'A heads-up about 45 minutes before the bedtime '
                                'learned from your own nights, kept clear of your '
                                'quiet hours. Appears after about a week of wear',
                        toggle: prefs.windDownEnabled,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            windDownEnabled: !prefs.windDownEnabled))),
                    // The step-goal achievement's off switch. On by default:
                    // once a day at most, and only on a real crossing.
                    SetRow(LucideIcons.trophy, C.orange,
                        l?.settingsStepGoalAlertsRowTitle ??
                            'Step goal alerts',
                        sub: l?.settingsStepGoalAlertsRowSub ??
                            'Tells you once when today crosses your steps '
                                'goal',
                        toggle: prefs.stepGoalEnabled,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            stepGoalEnabled: !prefs.stepGoalEnabled))),
                    // The one prompt whose time is not a guess: it is the
                    // schedule already typed into the Medication tab. Only a
                    // dose still due is armed, and the notification names no
                    // drug — it lands on a lock screen in front of whoever is
                    // in the room.
                    SetRow(LucideIcons.pill, C.blue,
                        l?.settingsMedicationRemindersRowTitle ??
                            'Medication reminders',
                        sub: l?.settingsMedicationRemindersRowSub ??
                            'One notification per scheduled dose, plus a buzz on the band when it’s connected. Skipped for doses already marked',
                        toggle: prefs.medsEnabled,
                        chevron: false,
                        onTap: () =>
                            set(prefs.copyWith(medsEnabled: !prefs.medsEnabled))),
                    // ONE prompt for the whole journal, not one per field —
                    // mood, energy, stress and the rest are all the same
                    // screen, so five rows would be five interruptions for one
                    // minute of typing.
                    SetRow(LucideIcons.notebookPen, C.purple,
                        l?.settingsDailyCheckInRowTitle ?? 'Daily check-in',
                        sub: l?.settingsDailyCheckInRowSub ??
                            'One prompt in the evening to write the day — '
                                'mood, energy, stress. Skipped once the day '
                                'already has a rating in it',
                        toggle: prefs.checkInEnabled,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            checkInEnabled: !prefs.checkInEnabled))),
                    // A prompt to log, not a reading. The app measures no
                    // hydration and this row may never imply it does.
                    SetRow(LucideIcons.glassWater, C.teal,
                        l?.settingsWaterReminderRowTitle ?? 'Water reminder',
                        sub: l?.settingsWaterReminderRowSub ??
                            'A buzz on the strap and a notification on your '
                                'phone through your waking hours, to remind you to '
                                'log a drink',
                        toggle: prefs.waterEnabled,
                        chevron: false,
                        onTap: () => set(
                            prefs.copyWith(waterEnabled: !prefs.waterEnabled))),
                    // only while it's on — the group is dense enough, and an
                    // interval for a reminder nobody armed is furniture.
                    if (prefs.waterEnabled)
                      SetRow(LucideIcons.timer, C.teal,
                          l?.settingsRemindMeEveryRowTitle ??
                              'Remind me every',
                          value: _everyLabel(prefs.waterIntervalMin),
                          chevron: false,
                          onTap: () => set(prefs.copyWith(
                              waterIntervalMin:
                                  _nextEvery(prefs.waterIntervalMin)))),
                  ]),
                  if (relaySupported)
                    settingsGroup(c, l?.settingsGroupTheStrap ?? 'The strap', [
                      // The other direction: not what this app sends you, but
                      // what your phone's apps make the band do. The permission
                      // for it has been in the manifest all along with nothing
                      // in the app that could reach it.
                      SetRow(LucideIcons.bellRing, C.purple,
                          l?.settingsBuzzOnAppNotificationsRowTitle ??
                              'Buzz on app notifications',
                          sub: l?.settingsBuzzOnAppNotificationsRowSub ??
                              'Pick which phone apps make the strap buzz',
                          onTap: () => goto(c, const BandNotifications())),
                    ]),
                  settingsGroup(c, l?.settingsGroupQuietHours ?? 'Quiet hours', [
                    SetRow(LucideIcons.moon, C.indigo,
                        l?.settingsQuietHoursRowTitle ?? 'Quiet hours',
                        sub: l?.settingsQuietHoursRowSubHeld ??
                            'Skips notifications in this window. Your alarm and any medication reminders you turned on still go off',
                        toggle: prefs.quietEnabled,
                        chevron: false,
                        onTap: () => set(
                            prefs.copyWith(quietEnabled: !prefs.quietEnabled))),
                    if (prefs.quietEnabled) ...[
                        SetRow(
                          LucideIcons.sunset,
                          C.blue,
                          l?.settingsQuietHoursStartsRowTitle ?? 'Starts',
                          value: _hhmm(prefs.quietStartMin),
                          chevron: false,
                          onTap: () async {
                            final v = await _pickMinute(c, prefs.quietStartMin);
                            if (v != null) {
                              set(prefs.copyWith(quietStartMin: v));
                            }
                          },
                        ),
                    SetRow(LucideIcons.sunrise, C.yellow,
                        l?.settingsQuietHoursEndsRowTitle ?? 'Ends',
                        value: _hhmm(prefs.quietEndMin),
                        chevron: false,
                        onTap: () async {
                          final v = await _pickMinute(c, prefs.quietEndMin);
                          if (v != null) set(prefs.copyWith(quietEndMin: v));
                        }),
                    SetRow(LucideIcons.triangleAlert, C.red,
                        l?.settingsHealthExceptionsBreakThroughRowTitle ??
                            'Health exceptions break through',
                        toggle: prefs.criticalOverridesQuiet,
                        chevron: false,
                        onTap: () => set(prefs.copyWith(
                            criticalOverridesQuiet:
                                !prefs.criticalOverridesQuiet))),
                    ],
                  ]),
                ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The water intervals on offer, all inside
  /// [NotificationPrefs.waterIntervalMinAllowed]..[NotificationPrefs.waterIntervalMaxAllowed].
  /// None of them is "recommended" — we have no basis for one.
  static const waterEvery = [
    (30, '30m'),
    (60, '1h'),
    (90, '90m'),
    (120, '2h'),
    (180, '3h'),
    (240, '4h'),
  ];

  static String _everyLabel(int min) =>
      waterEvery.firstWhere((e) => e.$1 == min, orElse: () => (min, '${min}m'))
          .$2;

  /// Tapped through in place, like Units and Appearance. An unknown stored
  /// value (an older build, a hand-edited pref) lands on the first choice.
  static int _nextEvery(int min) {
    final i = waterEvery.indexWhere((e) => e.$1 == min);
    return waterEvery[(i + 1) % waterEvery.length].$1;
  }

  /// "30%, 15%, 5%" for the row, highest first; "Off" when none is on.
  @visibleForTesting
  static String batteryLevelsLabel(List<int> levels, AppLocalizations? l) {
    if (levels.isEmpty) return l?.settingsBatteryLevelsOff ?? 'Off';
    final sorted = [...levels]..sort((a, b) => b - a);
    return sorted.map((v) => '$v%').join(', ');
  }

  /// One switch per level in NotificationPrefs.batteryLevelChoices. Returns
  /// the levels on when the sheet closes (highest first), or null if nothing
  /// changed. Each level is independent: turning on 40% does not imply the
  /// others, and turning every one off is a real choice (no low-battery
  /// alerts) that the row then shows as "Off".
  static Future<List<int>?> _pickBatteryLevels(
      BuildContext c, List<int> current) async {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final on = {...current};
    await showModalBottomSheet<void>(
      context: c,
      backgroundColor: p.card,
      showDragHandle: true,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(c),
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x4),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                      l?.settingsBatteryLevelsSheetTitle ??
                          'Low battery alerts',
                      style: F.t2.copyWith(color: p.ink)),
                  const SizedBox(height: S.x2),
                  Text(
                      l?.settingsBatteryLevelsSheetNote ??
                          'Each level you turn on warns once as the band '
                              'drains past it. It warns again after the band '
                              'is charged, or after the battery climbs 10 '
                              'points above it.',
                      style: F.body.copyWith(color: p.ink2)),
                  const SizedBox(height: S.x3),
                  for (final level in NotificationPrefs.batteryLevelChoices)
                    SetRow(LucideIcons.batteryLow, C.orange, '$level%',
                        toggle: on.contains(level),
                        chevron: false,
                        onTap: () => setSheet(() {
                              if (!on.remove(level)) on.add(level);
                            })),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final next = [
      for (final level in NotificationPrefs.batteryLevelChoices)
        if (on.contains(level)) level,
    ];
    final before = {...current};
    if (before.length == next.length && next.every(before.contains)) {
      return null;
    }
    return next;
  }

  static String _hhmm(int minuteOfDay) => formatClockMinute(minuteOfDay);

  static Future<int?> _pickMinute(BuildContext c, int current) async {
    final picked = await showTimePicker(
      context: c,
      initialTime: TimeOfDay(hour: (current ~/ 60) % 24, minute: current % 60),
    );
    return picked == null ? null : picked.hour * 60 + picked.minute;
  }
}

// ══════════════════ EDIT PROFILE ══════════════════

class EditProfile extends StatelessWidget {
  const EditProfile({super.key});

  @override
  Widget build(BuildContext c) {
    final app = c.read<AppState>();
    return EditProfileView(
      initial: app.user ?? const {},
      photo: true,
      liveWeightKg: () => app.user?['weight_kg'] as num?,
      // The app SHOWED lb and EDITED kg: Health converted on the way out, this
      // form did not convert on the way in, so typing back the 172 lb the app
      // had just printed stored 172 kg.
      units: c.watch<UnitsController>(),
      // The read lives on the form it fills. It used to be three taps away on
      // a settings screen, which is a long way to go to keep a weight current
      // — and the weight is the one the calorie and BMR estimates read.
      //
      // The merge policy (weight and height win, age and sex only fill a gap)
      // stays in `mergeHealthProfile` and is not re-decided here. The fields
      // come back so the form shows what arrived rather than claiming it.
      onImport: () async {
        final importer = HealthProfileImporter();
        final l = AppLocalizations.of(c);
        // Asked HERE, on the tap, and for these four types only. Nothing at
        // launch and nothing in onboarding: a permission sheet for data the
        // user has not asked us to read is how the whole set gets denied at
        // once.
        if (!await importer.requestPermission()) {
          return (
            l?.settingsImportNoPermission(storeName) ??
                '$storeName did not grant those fields. Nothing was read.',
            true,
            null,
          );
        }
        final snap = await importer.read();
        if (snap.isEmpty) {
          return (
            isAppleHealth
                ? (l?.settingsImportEmptyWithBirthday(storeName) ??
                    'Nothing came back. $storeName holds no height, weight, '
                        'birthday or sex for you — type them in here instead.')
                : (l?.settingsImportEmpty(storeName) ??
                    'Nothing came back. $storeName holds no height, weight'
                        ' or sex for you — type them in here instead.'),
            false,
            null,
          );
        }
        await markImported(HealthImport.profile);
        if (!c.mounted) return ('', false, null);
        final app = c.read<AppState>();
        final changes = healthProfileChanges(app.user, snap);
        final before = Map<String, dynamic>.from(app.user ?? const {});
        final merged = mergeHealthProfile(before, snap);
        // Nothing to write is not a write of the same thing: `updateProfile`
        // persists the profile and notifies every listener. And nothing
        // changed means no field to rewrite, so an unsaved edit stays.
        if (changes.isEmpty) {
          return (
            l?.settingsImportNoChange(snap.found.join(', ')) ??
                'Read ${snap.found.join(', ')}. Your profile already says the '
                    'same thing, so nothing changed.',
            false,
            const <String, dynamic>{},
          );
        }
        // Only what the import changed, both written and handed back. The
        // whole merged map written back would restore every other field as
        // it stood at `before` — a photo saved meanwhile, say, whose old
        // file is already deleted. And the form rewrites just these, so a
        // field the user is typing in and the store left alone keeps the
        // typed value.
        final changed = {
          for (final e in merged.entries)
            if (before[e.key] != e.value) e.key: e.value,
        };
        final previous = app.user;
        await app.updateProfile(changed);
        unawaited(app.rederiveAfterBodyEdit(previous));
        return (
          l?.settingsImportUpdated(changes.join(', '), storeName) ??
              'Updated ${changes.join(', ')} from $storeName.',
          false,
          changed,
        );
      },
      onSave: (fields) async {
        // A field the user CLEARED must be removed, not merged over — the
        // profile map is a merge, so writing only what is present would keep
        // a stale value alive and score the day against a body that is no
        // longer described.
        final previous = app.user;
        await app.updateProfile({
          for (final k in const [
            'name',
            'sex',
            'age',
            'height_cm',
            'weight_kg',
            'max_hr',
          ])
            k: fields[k],
        });
        unawaited(app.rederiveAfterBodyEdit(previous));
        // Awaited: the pop must run while the form still counts as saving, or
        // it asks to discard what was just saved.
        if (c.mounted) await Navigator.of(c).maybePop();
      },
    );
  }
}

class EditProfileView extends StatefulWidget {
  final Map<String, dynamic> initial;
  final Future<void> Function(Map<String, dynamic> fields) onSave;

  /// Display units for the height and weight fields. Null is metric, which is
  /// also what the storage is — the conversion only exists for imperial.
  final UnitsController? units;

  /// Read these fields from the phone's health store.
  ///
  /// Returns the line to show, whether it failed, and the profile as it now
  /// stands so the form can display what arrived. Null means no button — the
  /// gallery and the golden sweep get the form without a control that would
  /// raise a real health-store prompt from a screenshot.
  final Future<(String note, bool failed, Map<String, dynamic>? fields)>
          Function()?
      onImport;

  /// The profile's weight right now. A paired scale can store a weighing while
  /// the form is open; an untouched weight field saves this, not the value it
  /// opened with.
  final num? Function()? liveWeightKg;

  /// Show the profile-photo picker. It reads and saves through [AppState],
  /// which the gallery and the golden sweep do not provide.
  final bool photo;

  const EditProfileView(
      {super.key,
      required this.onSave,
      this.initial = const {},
      this.units,
      this.onImport,
      this.liveWeightKg,
      this.photo = false});

  @override
  State<EditProfileView> createState() => _EditProfileViewState();
}

class _EditProfileViewState extends State<EditProfileView> {
  late final UnitsController _u =
      widget.units ?? UnitsController.seed(UnitSystem.metric);
  late final _name =
      TextEditingController(text: '${widget.initial['name'] ?? ''}');
  late final _age =
      TextEditingController(text: _s(widget.initial['age']));
  late final _height =
      TextEditingController(text: _u.heightField(widget.initial['height_cm'] as num?));
  late final _weight =
      TextEditingController(text: _u.weightField(widget.initial['weight_kg'] as num?));
  late final _maxHr =
      TextEditingController(text: _s(widget.initial['max_hr']));
  late String? _sex = (widget.initial['sex'] as String?)?.toLowerCase();

  /// The metric values the height/weight fields were last filled from, so an
  /// untouched field saves the value it came from (see
  /// [UnitsController.weightToKgKeeping]).
  late num? _shownHeightCm = widget.initial['height_cm'] as num?;
  late num? _shownWeightKg = widget.initial['weight_kg'] as num?;

  /// When the store last gave us something. Null is "never", which is also
  /// what an unreadable preference reads as — the first-run word on the button
  /// is the safe one either way.
  DateTime? _lastImport;
  bool _importing = false;
  String? _importNote;
  bool _importFailed = false;

  static String _s(Object? v) => v == null ? '' : '$v';

  /// What the form was last filled from, to tell an edit apart on the way out.
  late final List<String?> _clean;
  List<String?> get _fields =>
      [_name.text, _age.text, _height.text, _weight.text, _sex, _maxHr.text];
  bool get _dirty => !listEquals(_fields, _clean);

  @override
  void initState() {
    super.initState();
    _clean = _fields;
    for (final t in [_name, _age, _height, _weight, _maxHr]) {
      t.addListener(() => setState(() {}));
    }
    if (widget.onImport == null) return;
    lastImportAt(HealthImport.profile).then((at) {
      if (mounted) setState(() => _lastImport = at);
    });
  }

  /// Read, then show what arrived in the fields it fills.
  ///
  /// The controllers are rewritten rather than the screen rebuilt from
  /// `AppState`: this form owns its text while it is open, and a value that
  /// changed underneath it without the field moving is a value the user never
  /// sees.
  Future<void> _import() async {
    final job = widget.onImport;
    if (job == null || _importing) return;
    setState(() {
      _importing = true;
      _importNote = null;
    });
    try {
      final (note, failed, fields) = await job();
      if (!mounted) return;
      // Only the keys that came back: anything else is the user's, typed
      // or not, and the import has no business putting the stored value back.
      if (fields != null) {
        if (fields.containsKey('age')) _age.text = _s(fields['age']);
        if (fields.containsKey('height_cm')) {
          _shownHeightCm = fields['height_cm'] as num?;
          _height.text = _u.heightField(_shownHeightCm);
        }
        if (fields.containsKey('weight_kg')) {
          _shownWeightKg = fields['weight_kg'] as num?;
          _weight.text = _u.weightField(_shownWeightKg);
        }
        _sex = (fields['sex'] as String?)?.toLowerCase() ?? _sex;
        // The import has already saved these; they are not unsaved edits.
        for (final (i, k) in const [
          (1, 'age'),
          (2, 'height_cm'),
          (3, 'weight_kg'),
          (4, 'sex'),
        ]) {
          if (fields.containsKey(k)) _clean[i] = _fields[i];
        }
      }
      setState(() {
        _importNote = note;
        _importFailed = failed;
        if (!failed && fields != null) _lastImport = DateTime.now();
      });
    } catch (e) {
      if (mounted) {
        final l = AppLocalizations.of(context);
        setState(() {
          _importNote = l?.settingsImportFailed('$e') ?? 'Failed: $e';
          _importFailed = true;
        });
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _age.dispose();
    _height.dispose();
    _weight.dispose();
    _maxHr.dispose();
    super.dispose();
  }

  /// A field that cannot be read is NOT a cleared field.
  ///
  /// Every key here is written unconditionally, precisely so a cleared one is
  /// removed rather than merged over — which meant a typo ("78 kg", "78,5")
  /// parsed to null and wiped the stored weight while the screen popped as if
  /// it had saved. Blank still clears; a typo now stops the save and says so.
  bool _saving = false;

  Future<void> _save() async {
    if (_saving) return;
    final l = AppLocalizations.of(context);
    final age = Typed.of(_age.text);
    final height = Typed.of(_height.text);
    final weight = Typed.of(_weight.text);
    final maxHr = Typed.of(_maxHr.text);
    final maxHrName = l?.settingsMaxHrFieldName ?? 'Maximum heart rate';
    final bad = [
      if (age.bad) (l?.settingsAgeFieldLabel ?? 'Age'),
      if (height.bad) uiText(context, _u.heightLabel),
      if (weight.bad) uiText(context, _u.weightLabel),
      if (maxHr.bad) maxHrName,
    ];
    if (bad.isNotEmpty) {
      sayUnreadable(context, bad);
      return;
    }
    // An untouched field keeps the stored number. Imperial pre-fills are
    // rounded to whole inches and pounds, so converting them back rewrote
    // 72.5 kg as 72.57 and 178 cm as 177.8 on every save and a rename alone
    // moved the stored body.
    final heightCm =
        height.value == null
            ? null
            : _u.heightToCmKeeping(_height.text, _shownHeightCm);
    final live = widget.liveWeightKg;
    final weightKg = live != null && _weight.text == _clean[3]
        ? live()?.toDouble()
        : weight.value == null
            ? null
            : _u.weightToKgKeeping(_weight.text, _shownWeightKg);
    final off = [
      if (age.value case final a? when !plausibleAgeYears(a))
        (l?.settingsAgeFieldLabel ?? 'Age'),
      if (heightCm != null && !plausibleHeightCm(heightCm))
        uiText(context, _u.heightLabel),
      if (weightKg != null && !plausibleWeightKg(weightKg))
        uiText(context, _u.weightLabel),
      if (maxHr.value case final m? when !plausibleMaxHr(m)) maxHrName,
    ];
    if (off.isNotEmpty) {
      sayImplausible(context, off);
      return;
    }
    // Awaited, and once at a time: a refused save throws on purpose so it
    // is not reported as saved, and a second tap must not race the first.
    _saving = true;
    try {
      await widget.onSave({
        'name': _name.text.trim().isEmpty ? null : _name.text.trim(),
        'sex': _sex,
        'age': age.value?.round(),
        // Typed in the units on the label, stored in metric.
        'height_cm': heightCm,
        'weight_kg': weightKg,
        'max_hr': maxHr.value?.round(),
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(l?.healthCouldNotSaveIt('$e') ??
                'Could not save it: $e')));
      }
    } finally {
      _saving = false;
    }
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        // A save pops while the form still reads as edited.
        if (_saving ||
            !_dirty ||
            await confirmDiscard(
                c, l?.discardChangesTitle ?? 'Discard changes?')) {
          if (c.mounted) Navigator.of(c).pop();
        }
      },
      child: Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(l?.settingsEditProfileNavTitle ?? 'Edit profile',
                // "Speichern" does not fit the one-icon slot.
                trailingWidth: 88,
                trailing: Pressable(
                  semanticLabel: l?.actionSave ?? 'Save',
                  onTap: _save,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(l?.actionSave ?? 'Save',
                        style: F.body.copyWith(
                            color: p.on(C.green), fontWeight: FontWeight.w600)),
                  ),
                )),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                if (widget.photo) ...[
                  const SizedBox(height: S.x2),
                  const Center(child: ProfilePhotoPicker()),
                  const SizedBox(height: S.x4),
                ],
                _text(c, _name, l?.settingsNameFieldLabel ?? 'NAME',
                    TextInputType.name),
                const SizedBox(height: S.x4),
                Text(l?.settingsSexFieldLabel ?? 'SEX',
                    style: F.over.copyWith(color: p.ink3)),
                const SizedBox(height: S.x2),
                // The same tiles as onboarding: one row, equal widths, so the
                // choice sits on the form's grid instead of wrapping as pills.
                ChoiceTiles<String>(
                  options: [
                    ('m', l?.settingsSexMale ?? 'Male'),
                    ('f', l?.settingsSexFemale ?? 'Female'),
                    ('other', l?.settingsSexPreferNotToSay ?? 'Prefer not to say'),
                  ],
                  selected: _sex,
                  onPick: (key) => setState(() => _sex = key),
                ),
                // What "Prefer not to say" does to the numbers, as onboarding
                // says it: a third choice is not a third set of constants.
                if (_sex == 'other') ...[
                  const SizedBox(height: S.x2),
                  Text(
                      l?.profileSetupOtherSexNote ??
                          'Calories use an average of the male and female '
                              'formulas. Training load and strain use the male '
                              'formula.',
                      style: F.cap.copyWith(color: p.ink3, height: 1.45)),
                ],
                const SizedBox(height: S.x4),
                _text(c, _age, l?.settingsAgeYearsFieldLabel ?? 'AGE (YEARS)',
                    TextInputType.number),
                  const SizedBox(height: S.x4),
                  _text(
                    c,
                    _height,
                    l?.localeName.startsWith('ru') == true
                        ? uiText(c, _u.heightLabel)
                        : uiText(c, _u.heightLabel).toUpperCase(),
                    // A plain number keyboard on iOS is digits only, so a weight
                    // pre-filled as 72.5 could not be retyped as 73.4.
                    const TextInputType.numberWithOptions(decimal: true),
                  ),
                  const SizedBox(height: S.x4),
                  _text(
                    c,
                    _weight,
                    l?.localeName.startsWith('ru') == true
                        ? uiText(c, _u.weightLabel)
                        : uiText(c, _u.weightLabel).toUpperCase(),
                    const TextInputType.numberWithOptions(decimal: true),
                  ),
                  ..._importBlock(p, c),
                  const SizedBox(height: S.x6),
                StatusCard(
                  l?.settingsFourFieldsTitle ?? 'These four change your numbers',
                  l?.settingsFourFieldsBody ??
                      'They feed heart-rate zones, calorie estimates and training '
                          'load. Clear one and only the metrics that need it stay '
                          'unavailable.',
                  icon: LucideIcons.info,
                ),
                const SizedBox(height: S.x6),
                _text(
                    c,
                    _maxHr,
                    l?.settingsMaxHrFieldLabel ?? 'MAXIMUM HEART RATE (BPM)',
                    TextInputType.number),
                const SizedBox(height: S.x2),
                Text(
                    l?.settingsMaxHrFieldHelp ??
                        'Only if you know yours, for example from a test. It '
                            'replaces the estimate from your age in strain, '
                            'zones, calories and workout detection. Leave it '
                            'blank to keep the estimate.',
                    style: F.cap.copyWith(color: p.ink3, height: 1.45)),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
    );
  }

  /// The health-store read, on the form it fills. Empty when the caller passed
  /// no [EditProfileView.onImport] — the gallery and the golden sweep must not
  /// carry a control that raises a real permission sheet.
  List<Widget> _importBlock(P p, BuildContext c) {
    if (widget.onImport == null) return const [];
    final l = AppLocalizations.of(c);
    return [
      const SizedBox(height: S.x6),
      Surface(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(
            isAppleHealth
                ? (l?.settingsImportBlockAppleHealth(storeName) ??
                    'Height, weight, birthday and sex from $storeName. Height and weight update every time; age and sex only fill an empty field.')
                : (l?.settingsImportBlockOther(storeName) ??
                    'Height and weight, straight out of $storeName. It has no '
                        'birthday and no sex to read — no app can — so set those '
                        'two above yourself.'),
            style: F.cap.copyWith(color: p.ink3, height: 1.5),
          ),
          const SizedBox(height: S.x4),
          BigButton(
            importLabel(_lastImport, l),
            icon: LucideIcons.scale,
            color: C.purple,
            soft: true,
            onTap: _importing ? null : _import,
          ),
          if (_importNote != null && _importNote!.isNotEmpty) ...[
            const SizedBox(height: S.x3),
            Text(
              _importNote!,
              style: F.cap.copyWith(
                  color: _importFailed ? p.on(C.red) : p.ink2, height: 1.5),
            ),
          ],
        ]),
      ),
    ];
  }

  Widget _text(BuildContext c, TextEditingController ctl, String label,
      TextInputType kind) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: F.over.copyWith(color: p.ink3)),
      TextField(
        controller: ctl,
        keyboardType: kind,
        style: F.head.copyWith(color: p.ink),
        decoration: InputDecoration(
          hintText: l?.settingsNotSetHint ?? 'Not set',
          hintStyle: F.head.copyWith(color: p.ink3),
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(vertical: S.x3),
          enabledBorder:
              UnderlineInputBorder(borderSide: BorderSide(color: p.line)),
          focusedBorder:
              UnderlineInputBorder(borderSide: BorderSide(color: p.on(C.green))),
        ),
      ),
    ]);
  }
}

// ══════════════════ AUTOMATION ══════════════════
//
// THE TWO PLATFORMS ARE NOT SYMMETRIC AND THIS SCREEN SAYS SO.
//
// Android gets real outbound event triggers: the app broadcasts an intent an
// automation app can start a profile on. iOS does NOT — there is no public
// mechanism for a Shortcuts personal automation to trigger on an arbitrary
// app-donated intent; that trigger list is a fixed system set, and
// `donate`/INInteraction buys Siri suggestions and discoverability, not an
// event trigger. So the iOS half of this screen names what iOS can do (invoke
// the app) and what it cannot (be invoked by it), rather than describing the
// Android feature in language vague enough to read as parity.
//
// And nothing that leaves here is a measurement. A Shortcut that receives
// `readiness=0` has recreated the fabricated-number problem outside the app,
// where there is no tier and no note to explain it — so the one event that
// ships carries facts about the SYNC and no metric at all.

class AutomationSettings extends StatefulWidget {
  const AutomationSettings({super.key});

  @override
  State<AutomationSettings> createState() => _AutomationSettingsState();
}

class _AutomationSettingsState extends State<AutomationSettings> {
  String? _token;
  bool _copied = false;

  @override
  void initState() {
    super.initState();
    TaskerBridge.authToken().then((t) {
      if (mounted) setState(() => _token = t);
    });
  }

  Future<void> _copy() async {
    final t = _token;
    if (t == null) return;
    await Clipboard.setData(ClipboardData(text: t));
    if (mounted) setState(() => _copied = true);
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final android = defaultTargetPlatform == TargetPlatform.android;
    final token = _token;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(l?.settingsAutomationNavTitle ?? 'Automation'),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                Section(
                  l?.settingsSyncFinishesSectionTitle ??
                      'When a sync finishes',
                  Surface(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            android
                                ? (l?.settingsSyncFinishesAndroidBody ??
                                    'The app broadcasts an intent your automation app can react to. Filter on the action below; it says how many records arrived and when.')
                                : (l?.settingsSyncFinishesIosBody ??
                                    'iOS can’t do this: Shortcuts automations only start on Apple’s own fixed events, and apps can’t add one. This is an iOS limit, not a setting.'),
                            style: F.body.copyWith(color: p.ink2, height: 1.4),
                          ),
                          if (android) ...[
                            const SizedBox(height: S.x3),
                            SelectableText(
                              'wtf.openstrap.openstrap_edge.SYNC_COMPLETE',
                              style: F.cap.copyWith(color: p.ink),
                            ),
                            const SizedBox(height: S.x1),
                            Text(
                                l?.settingsSyncFinishesExtras ??
                                    'Extras: records (int), at (unix seconds)',
                                style: F.over.copyWith(color: p.ink3)),
                          ],
                        ]),
                  ),
                ),
                const SizedBox(height: S.x5),
                Section(
                  l?.settingsBuzzFromShortcutSectionTitle ??
                      'Buzzing the band from a shortcut',
                  Surface(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            android
                                ? (l?.settingsBuzzFromShortcutAndroidSteps ??
                                    'Send the broadcast '
                                        'wtf.openstrap.openstrap_edge.BUZZ_STRAP with '
                                        'Package set to wtf.openstrap.openstrap_edge '
                                        'and this token as the “token” string extra. '
                                        'Without both, nothing happens.')
                                : (l?.settingsBuzzFromShortcutIosSteps ??
                                    'In the Shortcuts app, add the “Buzz Band” action. '
                                        'It buzzes only while Edge is connected to the '
                                        'band.'),
                            style: F.body.copyWith(color: p.ink2, height: 1.4),
                          ),
                          if (android) ...[
                            const SizedBox(height: S.x4),
                            if (token == null)
                              Text(
                                  l?.settingsNoTokenYet ??
                                      'No token yet — reopen this screen.',
                                  style: F.cap.copyWith(color: p.ink3))
                            else ...[
                              SelectableText(token,
                                  style: F.cap.copyWith(color: p.ink)),
                              const SizedBox(height: S.x3),
                              BigButton(
                                  _copied
                                      ? (l?.settingsCopied ?? 'Copied')
                                      : (l?.settingsCopyTheToken ??
                                          'Copy the token'),
                                  icon: _copied
                                      ? LucideIcons.check
                                      : LucideIcons.copy,
                                  color: C.indigo,
                                  soft: true,
                                  onTap: _copy),
                            ],
                          ],
                        ]),
                  ),
                ),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}
