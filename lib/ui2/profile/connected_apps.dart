import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../gps/gps_source.dart';
import '../../integrations/calendar.dart';
import '../../integrations/hue.dart';
import '../../integrations/intervals_icu.dart';
import '../../integrations/weather.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/display_text.dart';
import '../../state/app_state.dart';
import '../../state/vitals_only.dart';
import '../ui2.dart';
import 'health_store.dart';
import 'profile.dart' show SetRow, settingsGroup, goto;
import 'settings.dart' show healthStoreSub;

/// Everything OpenStrap connects to, in one list. Each row says whether it is
/// on and what it does; nothing here is on until the user turns it on.
class ConnectedApps extends StatefulWidget {
  const ConnectedApps({super.key});
  @override
  State<ConnectedApps> createState() => _ConnectedAppsState();
}

class _ConnectedAppsState extends State<ConnectedApps> {
  final _intervals = IntervalsIcu.instance;
  // Busy until the first load finishes, so a tap cannot be overwritten by it.
  bool _weather = false, _calendar = false, _busy = true;
  HueBridge? _hue;
  HueRoom? _hueRoom;
  bool _hueRoomSet = false; // a room is stored; its name may still be loading

  @override
  void initState() {
    super.initState();
    _intervals.addListener(_refresh);
    _load().whenComplete(() {
      if (mounted) setState(() => _busy = false); // even if a lookup threw
    });
  }

  @override
  void dispose() {
    _intervals.removeListener(_refresh);
    _intervals.cancelSignIn();
    // After this frame: the messenger outlives the screen and cannot rebuild
    // while the tree is being torn down.
    if (_hueToast != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _hushHueSearching());
    }
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    await _intervals.load();
    final w = await weatherEnabled(), cal = await calendarEnabled();
    final hue = await HueBridge.load();
    final room = await hueRoom();
    if (!mounted) return;
    setState(() {
      _weather = w;
      _calendar = cal;
      _hue = hue;
      _hueRoomSet = hue != null && room != null;
      _busy = false;
    });
    // Name lookup hits the network: fill it in without keeping the rows dead.
    if (hue != null && room != null) {
      hue.rooms().then((rs) {
        if (mounted && _hue == hue && _hueRoom == null) {
          final n = rs.where((r) => r.id == room).firstOrNull;
          setState(() {
            _hueRoom = n;
            if (n == null) _hueRoomSet = false; // room deleted on the bridge
          });
        }
      }).catchError((_) {}); // bridge unreachable right now: the row still shows linked
    }
  }

  void _say(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(uiText(context, msg))));
  }

  /// The search toast, while it is up.
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _hueToast;

  /// Up while the bridge is being reached, which can take 10 seconds.
  void _sayHueSearching() {
    // Nothing queued ahead, so it is the current one until it closes.
    final messenger = ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..removeCurrentSnackBar();
    final toast = _hueToast = messenger.showSnackBar(SnackBar(
        duration: Motion.searchToast,
        content: Text(AppLocalizations.of(context)?.hueSearching ??
            'Looking for your Hue bridge.')));
    toast.closed.whenComplete(() {
      if (identical(_hueToast, toast)) _hueToast = null;
    });
  }

  void _hushHueSearching() {
    final toast = _hueToast;
    _hueToast = null;
    toast?.close();
  }

  /// One wrapper for every action on this screen: a spinner-free busy guard
  /// and the failure said in the exception's own words. A tap while an
  /// intervals.icu sign-in waits means the browser was closed: end it.
  Future<void> _run(Future<void> Function() f) async {
    if (_busy) {
      _intervals.cancelSignIn();
      return;
    }
    setState(() => _busy = true);
    try {
      await f();
    } catch (e) {
      _say('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // The redirect lands on a loopback listener in this app, so the page must
  // open in an in-app browser (see oauth_loopback.dart).
  Future<bool> _open(Uri u) => launchUrl(u, mode: LaunchMode.inAppBrowserView);
  Future<void> _closeBrowser() async {
    try {
      if (await supportsCloseForLaunchMode(LaunchMode.inAppBrowserView)) {
        await closeInAppWebView();
      }
    } catch (_) {}
  }

  // ── intervals.icu ─────────────────────────────────────────────────────────
  Future<void> _tapIntervals() => _run(() async {
        if (_intervals.authFailed) await _intervals.signOut();
        if (!mounted) return;
        if (_intervals.signedIn) {
          final choice = await showModalBottomSheet<String>(
            context: context,
            sheetAnimationStyle: sheetMotion(context),
            builder: (s) => SafeArea(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                ListTile(
                    leading: const Icon(LucideIcons.upload),
                    title: Text(uiText(s, 'Send the last 7 days now')),
                    onTap: () => Navigator.pop(s, 'push')),
                ListTile(
                    leading: Icon(_intervals.autoPush ? LucideIcons.pause : LucideIcons.play),
                    title: Text(_intervals.autoPush
                        ? AppLocalizations.of(s)?.connectedAppsStopAuto ?? 'Stop sending automatically'
                        : AppLocalizations.of(s)?.connectedAppsSendAuto ?? 'Send automatically'),
                    onTap: () => Navigator.pop(s, 'auto')),
                ListTile(
                    leading: const Icon(LucideIcons.unlink),
                    title: Text(uiText(s, 'Disconnect')),
                    onTap: () => Navigator.pop(s, 'out')),
              ]),
            ),
          );
          if (choice == 'push') {
            final n = await _intervals.pushRecent();
            if (!mounted) return;
            final l = AppLocalizations.of(context);
            _say(n == 0
                ? l?.connectedAppsNothingToSend ?? 'Nothing to send yet.'
                : l?.connectedAppsSentDays(n) ?? 'Sent $n days to intervals.icu.');
          } else if (choice == 'auto') {
            await _intervals.setAutoPush(!_intervals.autoPush);
          } else if (choice == 'out') {
            if (!mounted) return;
            final l = AppLocalizations.of(context);
            if (!await confirmRemove(context,
                title: l?.intervalsDisconnectTitle ?? 'Disconnect intervals.icu?',
                body: l?.intervalsDisconnectBody ??
                    'Nothing more is sent. You will need to sign in again.',
                remove: 'Disconnect',
                icon: LucideIcons.unlink)) {
              return;
            }
            await _intervals.signOut();
          }
          return;
        }
        if (_intervals.oauthAvailable) {
          try {
            await _intervals.signIn(_open);
          } finally {
            await _closeBrowser();
          }
        } else {
          final creds = await _apiKeyDialog();
          if (creds == null) return;
          await _intervals.saveApiKey(creds.$1, creds.$2);
        }
        final n = await _intervals.pushRecent();
        if (!mounted) return;
        _say(AppLocalizations.of(context)?.connectedAppsIntervalsConnected(n) ??
            'intervals.icu connected. Sent $n days.');
      });

  Future<(String, String)?> _apiKeyDialog() {
    final id = TextEditingController(), key = TextEditingController();
    return showDialog<(String, String)>(
      context: context,
      animationStyle: sheetMotion(context),
      builder: (d) => AlertDialog(
        scrollable: true,
        title: Text(uiText(d, 'Connect intervals.icu')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(uiText(d, 'On intervals.icu open Settings, then Developer Settings, and copy your athlete ID and API key.'),
              style: F.cap),
          TextField(controller: id, decoration: InputDecoration(labelText: uiText(d, 'Athlete ID'))),
          TextField(
              controller: key,
              obscureText: true,
              decoration: InputDecoration(labelText: uiText(d, 'API key'))),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: Text(uiText(d, 'Cancel'))),
          ListenableBuilder(
              listenable: Listenable.merge([id, key]),
              builder: (_, _) => TextButton(
                  onPressed: id.text.trim().isEmpty || key.text.trim().isEmpty
                      ? null
                      : () => Navigator.pop(d, (id.text.trim(), key.text.trim())),
                  child: Text(uiText(d, 'Connect')))),
        ],
      ),
    ).whenComplete(() {
      id.dispose();
      key.dispose();
    });
  }

  // ── weather / calendar ────────────────────────────────────────────────────
  Future<void> _tapWeather() => _run(() async {
        // An approximate location is enough for the weather.
        if (!_weather &&
            !const {GpsPermissionStatus.granted, GpsPermissionStatus.approximate}
                .contains(await GpsSource.ensurePermission())) {
          if (!mounted) return;
          _say(AppLocalizations.of(context)?.connectedAppsWeatherNeedsLocation ??
              'Weather needs location access. Allow it in the phone settings.');
          return;
        }
        final saved = await setWeatherEnabled(!_weather);
        if (!mounted) return;
        setState(() => _weather = !_weather);
        if (!saved) {
          _say(AppLocalizations.of(context)?.settingsBarcodeSaveFailed ??
              'That could not be saved — it may be back next time you '
                  'open the app.');
        }
      });

  Future<void> _tapCalendar() => _run(() async {
        if (!await setCalendarEnabled(!_calendar)) {
          if (!mounted) return;
          _say(AppLocalizations.of(context)?.connectedAppsCalendarRefused ??
              'Calendar access was refused. Allow it in the phone settings.');
          return;
        }
        if (!mounted) return;
        setState(() => _calendar = !_calendar);
      });

  // Room 0 is ours ("All lights"); every other name is the user's own.
  String _roomName(BuildContext c, HueRoom r) =>
      r.id == '0' ? uiText(c, r.name) : r.name;

  // ── Hue ───────────────────────────────────────────────────────────────────
  Future<void> _tapHue() => _run(() async {
        var hue = _hue;
        if (hue == null) {
          _sayHueSearching();
          final ips = await HueBridge.discover().catchError((_) => <String>[]);
          _hushHueSearching();
          final ip = ips.isNotEmpty ? ips.first : await _askIp();
          if (ip == null) return;
          if (!mounted) return;
          showDialog<void>(
            context: context,
            animationStyle: sheetMotion(context),
            barrierDismissible: false,
            builder: (d) => PopScope(
              canPop: false,
              child: AlertDialog(
                title: Text(uiText(d, 'Press the button on your Hue bridge')),
                content: Text(uiText(d, 'The round button on top. Waiting up to 30 seconds.')),
              ),
            ),
          );
          try {
            hue = await HueBridge.link(ip);
          } finally {
            if (mounted) Navigator.of(context).pop();
          }
          // link() already persisted the credentials, so adopt the bridge now.
          if (mounted) setState(() => _hue = hue);
        }
        var rooms = const <HueRoom>[];
        String? roomsError;
        if (mounted) _sayHueSearching();
        try {
          rooms = await hue.rooms();
        } catch (e) {
          // A bridge that cannot be reached can still be forgotten.
          roomsError = '$e';
        }
        _hushHueSearching();
        if (!mounted) return;
        final pick = await showModalBottomSheet<String>(
          context: context,
          sheetAnimationStyle: sheetMotion(context),
          builder: (s) => SafeArea(
            child: ListView(shrinkWrap: true, children: [
              ListTile(title: Text(uiText(s, 'Which lights follow your sleep?'), style: F.over)),
              if (roomsError != null) ListTile(title: Text(uiText(s, roomsError))),
              for (final r in rooms)
                ListTile(title: Text(_roomName(s, r)), onTap: () => Navigator.pop(s, r.id)),
              if (_hue != null)
                ListTile(
                    leading: const Icon(LucideIcons.unlink),
                    title: Text(uiText(s, 'Forget this bridge')),
                    onTap: () => Navigator.pop(s, '__forget')),
            ]),
          ),
        );
        if (pick == '__forget') {
          if (!mounted) return;
          final l = AppLocalizations.of(context);
          if (!await confirmRemove(context,
              title: l?.hueForgetTitle ?? 'Forget this bridge?',
              body: l?.hueForgetBody ??
                  'To link it again you will need to press the button on the bridge.',
              remove: l?.hueForgetConfirm ?? 'Forget',
              icon: LucideIcons.unlink)) {
            return;
          }
          final cleared = await hueClearAll();
          await hue.forget();
          await setHueRoom(null);
          if (!mounted) return;
          setState(() {
            _hue = null;
            _hueRoom = null;
            _hueRoomSet = false;
          });
          if (!cleared) {
            _say(AppLocalizations.of(context)?.connectedAppsBridgeUnreachable ??
                'The bridge could not be reached, so a scheduled light change may still run once.');
          }
          return;
        }
        if (pick == null) {
          setState(() => _hue = hue);
          return;
        }
        // Schedules already on the bridge point at the old room: drop them, the
        // next alarm and wind-down arm the new one.
        await hueClearAll();
        await setHueRoom(pick);
        if (!mounted) return;
        // An alarm already on the band is not armed again, so give it its
        // sunrise now.
        final app = context.read<AppState?>();
        final epoch = app?.alarmEpoch;
        if (epoch != null) {
          final at = DateTime.fromMillisecondsSinceEpoch(epoch * 1000);
          if (at.isAfter(DateTime.now()) &&
              app!.alarms.any((a) => a.enabled && a.matchesInstant(at))) {
            unawaited(hueSunriseFor(at));
          }
        }
        setState(() {
          _hue = hue;
          _hueRoom = rooms.firstWhere((r) => r.id == pick);
          _hueRoomSet = true;
        });
        _say(AppLocalizations.of(context)?.connectedAppsHueSet ??
            'Room selected.');
      });

  Future<String?> _askIp() {
    final ip = TextEditingController();
    return showDialog<String>(
      context: context,
      animationStyle: sheetMotion(context),
      builder: (d) => AlertDialog(
        title: Text(uiText(d, 'No bridge found')),
        content: TextField(
            controller: ip,
            // signed + decimal: the iOS number pad has no "."
            keyboardType:
                const TextInputType.numberWithOptions(signed: true, decimal: true),
            decoration: InputDecoration(labelText: uiText(d, 'Bridge IP address'), hintText: '192.168.1.20')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: Text(uiText(d, 'Cancel'))),
          TextButton(
              onPressed: () => Navigator.pop(d, ip.text.trim().isEmpty ? null : ip.text.trim()),
              child: Text(uiText(d, 'Connect'))),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    String t(String s) => uiText(c, s);
    final l = AppLocalizations.of(c);
    final on = l?.stateOn ?? 'On', off = l?.stateOff ?? 'Off';
    // Nullable: view-only hosts (tests, guide scenes) have no AppState.
    // Only what the row draws: AppState notifies about once a second.
    final health = c.select((AppState? a) => a == null
        ? null
        : (
            a.healthStoreName,
            a.healthSyncEnabled,
            a.healthState,
            a.healthPermissions,
          ));
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(AppLocalizations.of(c)?.profileConnectedApps ??
                'Connections'),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                // Apple Health / Health Connect, named after the store itself
                // because "your health app" is not somewhere a user can go and
                // grant a permission. The row OPENS the sub-screen (switch +
                // per-type permissions) rather than toggling in place, so a
                // revoked grant is visible and fixable here.
                if (health != null)
                  settingsGroup(c, AppLocalizations.of(c)?.healthTitle ?? 'Health', [
                    SetRow(LucideIcons.heartPulse, C.red, health.$1,
                        sub: healthStoreSub(
                            c, health.$2, health.$3, health.$1, health.$4),
                        value: health.$2 ? on : off,
                        onTap: () => goto(c, const HealthStoreScreen())),
                  ]),
                settingsGroup(c, l?.homeTraining ?? 'Training', [
                  SetRow(LucideIcons.chartLine, C.blue, 'intervals.icu',
                      sub: _intervals.authFailed
                          ? l?.connectedAppsSignInExpired ?? 'Sign-in expired. Tap to reconnect.'
                          : _intervals.signedIn
                          ? !_intervals.autoPush
                              ? l?.connectedAppsAutoOff ?? 'Connected. Automatic sending is off.'
                              // Vitals only sends no score (pushRecent).
                              : t(VitalsOnlyMode.instance.on
                                  ? 'Sends HRV, resting heart rate, sleep, SpO2, respiration and steps each day'
                                  : 'Sends recovery, HRV, resting heart rate, sleep, SpO2, respiration and steps each day')
                          : t(VitalsOnlyMode.instance.on
                              ? 'Send sleep, vitals, SpO2, respiration and steps (last 7 days at once), upload workouts'
                              : 'Send recovery and sleep, upload workouts'),
                      value: _intervals.signedIn ? on : '',
                      onTap: _tapIntervals),
                ]),
                settingsGroup(c, l?.connectedAppsCoachContext ?? 'Coach context', [
                  SetRow(LucideIcons.cloudSun, C.teal, l?.connectedAppsWeather ?? 'Weather and air',
                      sub: '${l?.connectedAppsWeatherSub ?? 'Lets the coach check weather, air quality and pollen, adds a heat or air note to outdoor workouts, and compares your nights after bad-air days in Health.'} $kWeatherAttribution',
                      value: _weather ? on : off,
                      chevron: false,
                      onTap: _tapWeather),
                  SetRow(LucideIcons.calendar, C.indigo, l?.connectedAppsCalendar ?? 'Calendar',
                      sub: l?.connectedAppsCalendarSub ?? 'Lets the coach read your calendar and add events you approve',
                      value: _calendar ? on : off,
                      chevron: false,
                      onTap: _tapCalendar),
                ]),
                settingsGroup(c, l?.connectedAppsHomeGroup ?? 'Home', [
                  SetRow(LucideIcons.lightbulb, C.yellow, 'Philips Hue',
                      sub: _hue == null || (_hueRoom == null && _hueRoomSet)
                          ? l?.connectedAppsHueSub ??
                              'Sunrise before your alarm, dim lights at wind-down'
                          : _hueRoom == null
                              ? l?.connectedAppsHueLinked ?? 'Bridge linked. Pick a room.'
                              : _roomName(c, _hueRoom!),
                      value: _hue != null && _hueRoomSet ? on : '',
                      onTap: _tapHue),
                ]),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}
