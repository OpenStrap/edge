// APPLE HEALTH / HEALTH CONNECT — the sub-screen behind the Data-group row in
// Settings. Top: the on/off switch for writing. Below it, only while on: the
// per-type WRITE authorization the store currently reports, plus the two ways
// to change it.
//
// WHY THIS SCREEN EXISTS: on iOS a write grant can be revoked in OS Settings
// at any moment, and an ungranted HealthKit write silently no-ops — the old
// row only noticed on a failed export. The status is read natively
// (`openstrap/health_auth`, because HealthKit answers authorizationStatus for
// the share side while the `health` plugin cannot see it) on every resume and
// every open of this screen, and anything unreadable shows as "Unknown", never
// as a guessed grant.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../health/health_export.dart' show HealthLinkState;
import '../../health/health_permission_status.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../ui2.dart';
import 'profile.dart' show SetRow, settingsGroup;
import 'settings.dart' show healthStoreSub, toggleHealthSync;

/// The route behind the "Apple Health" / "Health Connect" row in Settings → Data.
class HealthStoreScreen extends StatefulWidget {
  const HealthStoreScreen({super.key});

  @override
  State<HealthStoreScreen> createState() => _HealthStoreScreenState();
}

class _HealthStoreScreenState extends State<HealthStoreScreen>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from the HealthKit grant sheet or OS Settings: re-read the status.
    if (state == AppLifecycleState.resumed) _refresh();
  }

  // x-apple-health:// opens the Health app (declared in Info.plist's
  // LSApplicationQueriesSchemes). Launch directly and fall back to this app's
  // own Settings page only if the launch actually fails; canLaunchUrl alone is
  // not reliable for it.
  Future<void> _openHealthApp() async {
    try {
      if (await launchUrl(Uri.parse('x-apple-health://'),
          mode: LaunchMode.externalApplication)) {
        return;
      }
    } catch (_) {}
    await launchUrl(Uri.parse('app-settings:'),
        mode: LaunchMode.externalApplication);
  }

  void _refresh() {
    final app = context.read<AppState>();
    if (app.healthSyncEnabled) unawaited(app.refreshHealthPermissions());
  }

  @override
  Widget build(BuildContext c) {
    c.select<AppState, (bool, Object, String, Object)>((a) => (
        a.healthSyncEnabled,
        a.healthState,
        a.healthStoreName,
        a.healthPermissions));
    final app = c.read<AppState>();
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final store = app.healthStoreName;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(store),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                settingsGroup(c, l?.settingsGroupWrite ?? 'Write', [
                  SetRow(LucideIcons.heartPulse, C.red,
                      l?.settingsWriteToHealthStoreRowTitle(store) ??
                          'Write to $store',
                      sub: healthStoreSub(c, app.healthSyncEnabled,
                          app.healthState, store, app.healthPermissions),
                      trailing: Switch(
                          value: app.healthSyncEnabled,
                          onChanged: (_) => unawaited(toggleHealthSync(app))),
                      chevron: false,
                      // the sub says "tap to open/get/update it" in those
                      // states, so the row does that; the Switch is the only
                      // off control
                      onTap: !app.healthSyncEnabled
                          ? () => unawaited(toggleHealthSync(app))
                          : switch (app.healthState) {
                              HealthLinkState.notInstalled ||
                              HealthLinkState.needsUpdate =>
                                () => unawaited(app.installHealthConnect()),
                              HealthLinkState.needsPermission => () =>
                                  unawaited(app.openHealthConnect()),
                              // The sub says "tap to review" after a denial.
                              _ when app.healthIsApple &&
                                      app.healthPermissions.values
                                          .contains(HealthWriteAuth.denied) =>
                                () => unawaited(_openHealthApp()),
                              _ => null,
                            }),
                ]),
                if (app.healthSyncEnabled) ...[
                  if (app.healthIsApple)
                    settingsGroup(
                        c, l?.settingsGroupPermissions ?? 'Permissions', [
                      for (final t in app.healthPermTypes)
                        _permRow(c, l, t, app.healthPermissions[t.key]),
                    ])
                  else
                    settingsGroup(
                        c, l?.settingsGroupPermissions ?? 'Permissions', [
                      SetRow(LucideIcons.externalLink, C.blue,
                          l?.settingsHealthManageStoreRowTitle(store) ??
                              'Manage in $store',
                          sub: l?.settingsHealthManageStoreRowSub(store) ??
                              'Permissions are granted per app in the $store app',
                          onTap: () => app.openHealthConnect()),
                    ]),
                  if (app.healthIsApple)
                    settingsGroup(c, l?.settingsGroupManage ?? 'Manage', [
                      // HealthKit only shows its grant sheet for types that
                      // are still NOT decided — an answered allow/deny is
                      // never re-prompted, so this row is a request, not
                      // "manage"; existing choices change in the system
                      // settings (path in the sub-line and the row below).
                      // and once every type is answered it can do nothing
                      if (app.healthPermTypes.any((t) =>
                          switch (app.healthPermissions[t.key]) {
                            HealthWriteAuth.authorized ||
                            HealthWriteAuth.denied =>
                              false,
                            _ => true,
                          }))
                      SetRow(LucideIcons.sliders, C.blue,
                          l?.settingsHealthRequestPermsTitle ??
                              'Request permissions',
                          sub: l?.settingsHealthRequestPermsSub(store) ??
                              'Asks $store about any type you have not decided on yet',
                          onTap: () async {
                        await app.requestHealth();
                        if (!c.mounted) return;
                        await app.refreshHealthPermissions();
                      }),
                      SetRow(LucideIcons.settings, C.blue,
                          l?.settingsHealthOpenSystemTitle ?? 'Open Health app',
                          sub: l?.settingsHealthOpenSystemSub(store) ??
                              'To change a $store choice: Settings → Health → Data Access & Devices',
                          onTap: _openHealthApp),
                    ]),
                ],
              ],
            ),
          ),
        ]),
      ),
    );
  }

  /// One data type: icon + localized name + a status chip. The chip is the
  /// honest answer — denied is red, "not asked" and unreadable are distinct
  /// and never shown as granted.
  Widget _permRow(
      BuildContext c, AppLocalizations? l, HealthPermType t, HealthWriteAuth? s) {
    final a = s ?? HealthWriteAuth.unknown;
    // Plain "HRV" is ambiguous once the RMSSD row sits below it.
    final sdnn = t == HealthPermType.hrv &&
        c.read<AppState>().healthPermTypes.contains(HealthPermType.hrvRmssd);
    final name = sdnn ? '${_typeLabel(l, t)} (SDNN)' : _typeLabel(l, t);
    // Allowed is the normal state: plain text. Badges are for the exceptions.
    if (a == HealthWriteAuth.authorized) {
      return SetRow(_typeIcon(t), _typeColor(t), name,
          value: l?.healthPermAuthorized ?? 'Allowed', chevron: false);
    }
    final (color, icon, label) = switch (a) {
      HealthWriteAuth.authorized => throw StateError('returned above'),
      HealthWriteAuth.denied => (
          C.red,
          LucideIcons.x,
          l?.healthPermDenied ?? 'Denied'
        ),
      HealthWriteAuth.notDetermined => (
          C.orange,
          LucideIcons.circle,
          l?.healthPermNotDetermined ?? 'Not asked'
        ),
      HealthWriteAuth.unknown => (
          C.orange,
          LucideIcons.circleHelp,
          l?.healthPermUnknown ?? 'Unknown'
        ),
    };
    final p = P.of(c);
    // At large text the chip would squeeze the type name off the row, so the
    // status goes under the name instead.
    final big = bigText(c);
    return SetRow(_typeIcon(t), _typeColor(t), name,
        value: big ? label : '',
        trailing: big ? null : Container(
          padding:
              const EdgeInsets.symmetric(horizontal: S.x2, vertical: S.x1 / 2),
          decoration:
              BoxDecoration(color: p.wash(color), borderRadius: R.rSm),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 12, color: p.on(color)),
            const SizedBox(width: S.x1),
            Text(label,
                style: F.cap
                    .copyWith(color: p.on(color), fontWeight: FontWeight.w600)),
          ]),
        ),
        chevron: false);
  }

  static IconData _typeIcon(HealthPermType t) => switch (t) {
        HealthPermType.sleep => LucideIcons.moonStar,
        HealthPermType.restingHr => LucideIcons.heartPulse,
        HealthPermType.hrv || HealthPermType.hrvRmssd => LucideIcons.waves,
        HealthPermType.respRate => LucideIcons.wind,
        HealthPermType.heartRate => LucideIcons.gauge,
        HealthPermType.activeEnergy => LucideIcons.flame,
        HealthPermType.basalEnergy => LucideIcons.flame,
        HealthPermType.steps => LucideIcons.footprints,
        HealthPermType.workout => LucideIcons.medal,
        HealthPermType.weight => LucideIcons.scale,
      };

  static Color _typeColor(HealthPermType t) => switch (t) {
        HealthPermType.sleep => C.indigo,
        HealthPermType.restingHr => C.red,
        HealthPermType.hrv || HealthPermType.hrvRmssd => C.blue,
        HealthPermType.respRate => C.teal,
        HealthPermType.heartRate => C.red,
        HealthPermType.activeEnergy => C.orange,
        HealthPermType.basalEnergy => C.yellow,
        HealthPermType.steps => C.teal,
        HealthPermType.workout => C.purple,
        HealthPermType.weight => C.sky,
      };

  static String _typeLabel(AppLocalizations? l, HealthPermType t) =>
      switch (t) {
        HealthPermType.sleep => l?.healthTypeSleep ?? 'Sleep',
        HealthPermType.restingHr => l?.healthTypeRestingHr ?? 'Resting heart rate',
        HealthPermType.hrv => l?.healthTypeHrv ?? 'HRV',
        HealthPermType.hrvRmssd => '${l?.healthTypeHrv ?? 'HRV'} (RMSSD)',
        HealthPermType.respRate => l?.healthTypeRespRate ?? 'Respiratory rate',
        HealthPermType.heartRate => l?.healthTypeHeartRate ?? 'Heart rate',
        HealthPermType.activeEnergy =>
          l?.healthTypeActiveEnergy ?? 'Active energy',
        HealthPermType.basalEnergy => l?.healthTypeBasalEnergy ?? 'Basal energy',
        HealthPermType.steps => l?.healthTypeSteps ?? 'Steps',
        HealthPermType.workout => l?.healthTypeWorkout ?? 'Workouts',
        HealthPermType.weight => l?.healthTypeWeight ?? 'Weight',
      };
}
