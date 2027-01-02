// The band alarm.
//
// This screen exists because the alarm is the one thing in the app that keeps
// working when the app does not. It is armed on the STRAP's own real-time
// clock, so it survives the app being killed, the phone rebooting, and the
// phone being out of range entirely.
//
// The strap itself holds ONE armed alarm epoch at a time. The unified alarms
// list below (recurring multi-day rules and specific one-time alarms) is
// orchestrated phone-side: `AppState` and headless background sync compute the
// single earliest upcoming occurrence and send SET_ALARM_TIME (or DISABLE_ALARM
// when none are active).
//
// The honesty problem is confirmation. Writing SET_ALARM to the band is not
// evidence that the band latched it; the strap says so separately, by emitting
// event 56 (or echoing the wake time in the reply), and it might never arrive.
// Three different states, and the screen says which one it is rather than
// drawing a confident green tick over all three.

import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/cupertino.dart'
    show CupertinoDatePicker, CupertinoDatePickerMode, CupertinoTextThemeData,
        CupertinoTheme, CupertinoThemeData;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../data/day_label.dart' show calendarDaysBetween, dayLabelOf;
import '../../l10n/app_localizations.dart';
import '../../state/alarm_schedule.dart';
import '../../state/auto_wake.dart';
import '../../state/app_state.dart';
import '../../state/clock_format.dart' show formatClock, use24HourClock;
import '../../state/wake_context.dart';
import '../screens/home_screen.dart' show go, weekdayShortName;
import '../screens/metric_detail.dart' show detailLinkRow;
import '../skeleton/shown.dart' show Fast;
import '../ui2.dart';
import 'profile.dart' show OnOffSwitch, SetRow;

/// What we actually know about the armed alarm.
enum AlarmArmState {
  /// Nothing armed.
  none,

  /// Written to the band; its confirmation event may still be in flight.
  pending,

  /// The band emitted ALARM_SET (or echoed the wake time) — it latched.
  confirmed,

  /// Armed, but unconfirmed: either the band never acknowledged the write, or
  /// this is an alarm from a previous run of the app and there is no live
  /// confirmation to read. Both mean the same thing to the user — we cannot
  /// promise it will fire — so they share one state rather than being dressed
  /// up as two.
  unknown,
}

/// The armed instant and what we know about it. Shared by this screen and
/// Home's door so the two can never disagree. Reading it arms nothing.
(DateTime?, AlarmArmState) alarmArmOf(AppState app) {
  final epoch = app.alarmEpoch;
  if (epoch == null) return (null, AlarmArmState.none);
  return (
    DateTime.fromMillisecondsSinceEpoch(epoch * 1000),
    app.alarmConfirmed
        ? AlarmArmState.confirmed
        : app.alarmPending
            ? AlarmArmState.pending
            : AlarmArmState.unknown,
  );
}

/// Home's door onto the alarm: the next armed day and time plus its state,
/// or "Set an alarm". A plain [detailLinkRow], not a card. An epoch already
/// behind [now] fired or was missed while the link was down (only a live
/// event or the next connect clears it), so it says so instead of passing a
/// spent alarm off as the next one.
Widget alarmDoor(BuildContext c, DateTime? at, AlarmArmState state,
        {DateTime? now, bool inCard = false}) =>
    _AlarmTick.wrap(at, now, (n) {
      final l = AppLocalizations.of(c);
      final String sub;
      if (at == null) {
        sub = l?.alarmSetAnAlarm ?? 'Set an alarm';
      } else {
        final what = at.isAfter(n)
            ? AlarmScreenView._localizedStateLabel(c, state)
            : (l?.alarmInThePast ??
                'In the past — it has already fired or been missed');
        sub = '${AlarmScreenView._dayAndTime(c, at)} · $what';
      }
      final title = l?.alarmNavTitle ?? 'Alarm';
      void open() => go(c, const AlarmScreen());
      return inCard
          ? SetRow(LucideIcons.alarmClock, C.domSleep, title,
              sub: sub, onTap: open)
          : detailLinkRow(c, LucideIcons.alarmClock, title, sub, open);
    });

/// The same facts as [alarmDoor], as an "At a glance" tile: the armed time
/// (or "Not set") and, under it, which day and what we know about it. The
/// icon takes the state's colour, so an unconfirmed alarm is not drawn in the
/// same calm tone as a confirmed one.
Widget alarmGlanceCard(BuildContext c, DateTime? at, AlarmArmState state,
        {DateTime? now}) =>
    _AlarmTick.wrap(at, now, (n) {
      final l = AppLocalizations.of(c);
      // Read from app state, not a screen's load model: never slow.
      return Fast(child: SignalCard(
        LucideIcons.alarmClock,
        AlarmScreenView._stateColor(state),
        l?.alarmNavTitle ?? 'Alarm',
        at == null
            ? (l?.alarmStateNotSet ?? 'Not set')
            : AlarmScreenView._hhmm(at),
        sub: at == null
            ? (l?.alarmSetAnAlarm ?? 'Set an alarm')
            : at.isAfter(n)
                ? '${AlarmScreenView._whichDay(c, at, n)} · '
                    '${AlarmScreenView._localizedStateLabel(c, state)}'
                : (l?.alarmGlanceInThePast ?? 'Fired or missed'),
        onTap: () => go(c, const AlarmScreen()),
      ));
    });

/// Rebuilds [build] at the two moments its text goes stale on its own: when
/// the armed alarm passes (upcoming → fired or missed) and at local midnight
/// (Tomorrow → Later today). Home rebuilds only on new data or a changed
/// alarm, so with the band out of range nothing else would — and the row
/// went on calling an alarm that had already passed the next one.
class _AlarmTick extends StatefulWidget {
  final DateTime? at;
  final Widget Function(DateTime now) build;

  const _AlarmTick(this.at, this.build);

  /// A pinned [now] (tests, goldens) is a frozen clock: nothing to wait for.
  static Widget wrap(DateTime? at, DateTime? now,
          Widget Function(DateTime now) build) =>
      now != null ? build(now) : _AlarmTick(at, build);

  @override
  State<_AlarmTick> createState() => _AlarmTickState();
}

class _AlarmTickState extends State<_AlarmTick> {
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(_AlarmTick old) {
    super.didUpdateWidget(old);
    if (old.at != widget.at) _schedule();
  }

  void _schedule() {
    final now = clock.now();
    final midnight = DateTime(now.year, now.month, now.day + 1);
    final at = widget.at;
    final next =
        at != null && at.isAfter(now) && at.isBefore(midnight) ? at : midnight;
    _t?.cancel();
    _t = Timer(next.difference(now), () {
      if (!mounted) return;
      setState(() {});
      _schedule();
    });
  }

  @override
  Widget build(BuildContext c) => widget.build(clock.now());

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }
}

class AlarmScreen extends StatefulWidget {
  const AlarmScreen({super.key});

  @override
  State<AlarmScreen> createState() => _AlarmScreenState();
}

class _AlarmScreenState extends State<AlarmScreen> {
  Timer? _onceExpiryTimer;
  DateTime? _scheduledExpiryAt;
  bool _expiryInFlight = false;
  // A timer that fires while an expiry is awaiting BLE arming must not be
  // dropped: if that arm is rejected nothing else notifies, so the due alarm
  // would stay enabled. Run once more after the in-flight one completes.
  bool _expiryPending = false;

  // Failed expiries (a reload that throws after SQLite already disabled the
  // row) retry a few times while the screen is open; a clean pass resets it.
  int _expiryRetries = 0;
  Timer? _expiryRetryTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(context.read<AppState>().refreshAutoWakeSleepNeed());
      }
    });
  }

  void _triggerOnceExpiry() {
    if (!mounted) return;
    if (_expiryInFlight) {
      _expiryPending = true;
      return;
    }
    _expiryInFlight = true;
    final app = context.read<AppState>();
    unawaited(() async {
      var failed = false;
      try {
        await app.expireSpentOneTimeAlarms();
        _expiryRetries = 0;
      } catch (e) {
        failed = true;
        debugPrint('[alarm] one-time expiry failed: $e');
      }
      _expiryInFlight = false;
      if (!mounted) return;
      if (failed && _expiryRetries < 3) {
        _expiryRetries++;
        _expiryRetryTimer?.cancel();
        _expiryRetryTimer =
            Timer(alarmExpiryRetryDelay(_expiryRetries), _triggerOnceExpiry);
      }
      if (_expiryPending) {
        _expiryPending = false;
        _triggerOnceExpiry();
      }
    }());
  }

  void _syncOnceExpiryTimer(AppState app) {
    final now = clock.now();
    final preserve = armedEpochWithinSkewGrace(
      connected: app.isConnected,
      armedEpoch: app.alarmEpoch,
      now: now,
    );
    DateTime? soonestFireAt;
    var hasImmediatelyExpired = false;
    for (final a in app.alarms) {
      if (!a.enabled || !a.isOneTime) continue;
      final at = a.onceDateTime();
      if (at == null) {
        hasImmediatelyExpired = true;
        continue;
      }
      final epoch = at.millisecondsSinceEpoch ~/ 1000;
      final isArmedOnStrap = app.isConnected && app.alarmEpoch == epoch;
      // On a connected strap, wait out the skew grace before expiring the
      // currently-armed alarm so a slightly slow RTC always fires first.
      final expireAt = isArmedOnStrap ? at.add(kAlarmSkewGrace) : at;
      if (!expireAt.isAfter(now) && preserve != epoch) {
        hasImmediatelyExpired = true;
      } else if (expireAt.isAfter(now) &&
          (soonestFireAt == null || expireAt.isBefore(soonestFireAt))) {
        soonestFireAt = expireAt;
      }
    }
    if (hasImmediatelyExpired) {
      _onceExpiryTimer?.cancel();
      _onceExpiryTimer = null;
      _scheduledExpiryAt = null;
      if (_expiryInFlight) {
        // seen mid-pass: run again when it finishes, nothing else will notify
        _expiryPending = true;
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) => _triggerOnceExpiry());
      }
      return;
    }
    if (soonestFireAt == _scheduledExpiryAt) return;
    _onceExpiryTimer?.cancel();
    _scheduledExpiryAt = soonestFireAt;
    if (soonestFireAt == null) return;
    _onceExpiryTimer = Timer(
      soonestFireAt.difference(now) + Motion.tick,
      () {
        if (!mounted) return;
        _scheduledExpiryAt = null;
        _triggerOnceExpiry();
      },
    );
  }

  @override
  void dispose() {
    _onceExpiryTimer?.cancel();
    _expiryRetryTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext c) {
    final app = c.watch<AppState>();
    _syncOnceExpiryTimer(app);
    final (armedAt, state) = alarmArmOf(app);
    final l = AppLocalizations.of(c);
    final notOnBand = l?.alarmSavedNotOnBand ??
        "Saved, but the band hasn't taken it yet — it's sent again on the next sync";
    Future<void> onBand(Future<bool> write) async {
      if (!await write) throw Exception(notOnBand);
    }
    return AlarmScreenView(
      armedAt: armedAt,
      state: state,
      firedAt: app.alarmFiredAt,
      connected: app.isConnected,
      alarms: app.alarms,
      autoWake: app.autoWakeConfig,
      autoWakePlan: app.autoWakePlan,
      autoWakeSpentNight: app.autoWakeSpentNight,
      autoWakeSleepNeed: app.autoWakeSleepNeed,
      onSaveAlarm: (alarm) => onBand(app.saveAlarm(alarm)),
      onToggleAlarm: (id, enabled) => onBand(app.toggleAlarm(id, enabled)),
      onDeleteAlarm: (id) => onBand(app.deleteAlarm(id)),
      onDisableAll: () => onBand(app.disableAllAlarms()),
      onSaveAutoWake: (config) => onBand(app.saveAutoWakeConfig(config)),
      onTest: app.testAlarmBuzz,
      backToSleep: app.backToSleepEnabled,
      onToggleBackToSleep: () async =>
          app.setBackToSleepEnabled(!app.backToSleepEnabled),
    );
  }
}

class AlarmScreenView extends StatelessWidget {
  final DateTime? armedAt;
  final AlarmArmState state;
  final bool connected;

  /// When the band last fired the alarm, shown for the rest of that day.
  final DateTime? firedAt;

  /// Injectable clock. "Tomorrow" vs "Later today" is relative, so tests pin
  /// this for deterministic output.
  final DateTime? now;

  /// Unified list of recurring and one-time alarms, sorted by time of day.
  final List<AlarmItem> alarms;

  final Future<void> Function(AlarmItem alarm)? onSaveAlarm;
  final Future<void> Function(String id, bool enabled)? onToggleAlarm;
  final Future<void> Function(String id)? onDeleteAlarm;
  final Future<void> Function()? onDisableAll;
  final Future<void> Function()? onTest;

  /// Re-buzz if the heart rate settles back to sleep after the alarm fired.
  final bool backToSleep;
  final Future<void> Function()? onToggleBackToSleep;
  final AutoWakeConfig? autoWake;
  final AutoWakeActivePlan? autoWakePlan;
  final String? autoWakeSpentNight;
  final AutoWakeSleepNeed? autoWakeSleepNeed;
  final ActiveWakeContext? wakeContext;
  final Future<void> Function(AutoWakeConfig config)? onSaveAutoWake;

  const AlarmScreenView({
    super.key,
    this.armedAt,
    this.state = AlarmArmState.none,
    this.connected = false,
    this.firedAt,
    this.now,
    this.alarms = const [],
    this.onSaveAlarm,
    this.onToggleAlarm,
    this.onDeleteAlarm,
    this.onDisableAll,
    this.onTest,
    this.backToSleep = false,
    this.onToggleBackToSleep,
    this.autoWake,
    this.autoWakePlan,
    this.autoWakeSpentNight,
    this.autoWakeSleepNeed,
    this.wakeContext,
    this.onSaveAutoWake,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final currentNow = now ?? clock.now();
    final at = armedAt;
    final fired = firedAt;
    final autoConfig = autoWake ?? AutoWakeConfig.defaults;
    final autoOn = autoConfig.isEffective;
    final wake = wakeContext ??
        resolveActiveWakeContext(
          alarms: alarms,
          config: autoConfig,
          plan: autoWakePlan,
          spentNightLabel: autoWakeSpentNight,
          pairedRemoteId: autoWakePlan?.armedRemoteId,
          now: currentNow,
        );
    final anyEnabled = alarms.any((a) => a.enabled) || autoOn;
    final armedLabel = labelForArmedAlarm(at, alarms);
    final showSameDayNote = hasMultipleAlarmsSameDay(alarms, currentNow);
    final wakeAtMatches = at != null &&
        wake.targetArmAt != null &&
        at.millisecondsSinceEpoch ~/ 1000 ==
            wake.targetArmAt!.millisecondsSinceEpoch ~/ 1000;
    // Only an arm still ahead of us AND confirmed by the band may claim the
    // alarm is on the strap; pending/unknown/offline reads are honest targets.
    final armedConfirmed = at != null &&
        state == AlarmArmState.confirmed &&
        at.isAfter(currentNow);
    // Turned off, deleted or changed here, but the band was not told yet.
    final stale = at != null &&
        at.isAfter(currentNow) &&
        !alarms.any((a) => a.enabled && a.matchesInstant(at)) &&
        !(wakeAtMatches && wake.source != WakeSource.none) &&
        !autoWakeArmedInstantIsCurrent(
          armedAt: at,
          config: autoConfig,
          plan: autoWakePlan,
          pairedRemoteId: autoWakePlan?.armedRemoteId ?? '',
          spentNightLabel: autoWakeSpentNight,
          now: currentNow,
        );
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(
              l?.alarmNavTitle ?? 'Alarm',
              sub: l?.alarmNavSub ?? 'Wakes you on the band, not the phone',
              trailing: Pressable(
                semanticLabel: l?.alarmNewTitle ?? 'New alarm',
                onTap: () => _openEditor(c, null, currentNow),
                child: Icon(
                  LucideIcons.plus,
                  size: 22,
                  color: p.on(C.domSleep),
                ),
              ),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                if (fired != null &&
                    calendarDaysBetween(fired, currentNow) == 0) ...[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Pill(
                      l?.alarmFiredAt(_hhmm(fired)) ??
                          'Fired at ${_hhmm(fired)}',
                      C.green,
                      icon: LucideIcons.alarmClockCheck,
                    ),
                  ),
                  const SizedBox(height: S.x3),
                ],
                if (at != null) ...[
                  // Rebuilt when the armed instant passes (see [_AlarmTick]):
                  // the wake-time promise in the note below must drop with
                  // it, not wait for the next unrelated rebuild. A pinned
                  // [now] keeps the frozen clock for tests and goldens.
                  _AlarmTick.wrap(at, now, (n) => Surface(
                    // The armed alarm card is the "now" of tonight. With a
                    // Smart Wake window on the armed alarm, the window is the
                    // whole point of that night, so it sits in this card
                    // rather than only as a tag inside the alarm list.
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _dayAndTime(c, at),
                          style: F.n48.copyWith(color: p.ink),
                        ),
                        Text(
                          armedLabel != null
                              ? '${_whichDay(c, at, n)} · $armedLabel'
                              : _whichDay(c, at, n),
                          style: F.cap.copyWith(color: p.ink2),
                        ),
                        const SizedBox(height: S.x3),
                        Pill(
                          _localizedStateLabel(c, state),
                          _stateColor(state),
                          icon: _stateIcon(state),
                        ),
                        if (wakeAtMatches &&
                            wake.source == WakeSource.autoPlanned &&
                            autoWakePlan != null) ...[
                          const SizedBox(height: S.x3),
                          _AutoWakePlannedNote(
                            plan: autoWakePlan!,
                            windowStart: wake.smartWindowStart,
                            windowEnd: wake.smartWindowEnd,
                            smartWindowMinutes: wake.smartWindowMinutes,
                            // Only an arm still ahead of us AND confirmed by
                            // the band may repeat the wake-time promise.
                            confirmed: state == AlarmArmState.confirmed &&
                                at.isAfter(n),
                          ),
                        ] else if (wakeAtMatches &&
                            wake.source == WakeSource.autoEmergency) ...[
                          const SizedBox(height: S.x3),
                          _AutoWakeNoteLine(
                            state == AlarmArmState.confirmed && at.isAfter(n)
                                ? (l?.autoWakeEmergencyNote ??
                                    'Auto Wake · Emergency fallback armed — updates after sleep onset.')
                                : (l?.autoWakeEmergencyPending ??
                                    'Auto Wake · Emergency fallback selected — armed once the band confirms it.'),
                          ),
                        ] else if (armedSmartWakeWindowForAlarms(
                                epoch: at.millisecondsSinceEpoch ~/ 1000,
                                alarms: alarms) case final smart?) ...[
                          const SizedBox(height: S.x3),
                          _SmartWakeWindowNote(
                            windowEnd: smart.windowEnd,
                            minutes: smart.minutes,
                            // Only an arm still ahead of us AND confirmed by
                            // the band may repeat the wake-time promise. An
                            // elapsed epoch already fired or was missed; an
                            // unconfirmed one may never fire at all.
                            confirmed: state == AlarmArmState.confirmed &&
                                at.isAfter(n),
                          ),
                        ],
                      ],
                    ),
                  )),
                  if (stale) ...[
                    const SizedBox(height: S.x3),
                    StatusCard(
                      l?.alarmStaleTitle ?? 'The band still has an old alarm',
                      l?.alarmStaleBody ??
                          'It is not in your list any more. It can still buzz unless the band gets your change before then.',
                      icon: LucideIcons.triangleAlert,
                    ),
                  ] else if (_stateDetail(c, state) case final detail?) ...[
                    const SizedBox(height: S.x3),
                    StatusCard(
                      _stateHeadline(c, state),
                      detail,
                      icon: _stateIcon(state),
                    ),
                  ],
                  const SizedBox(height: S.x4),
                ],
                if (wake.collision case final collision?) ...[
                  StatusCard(
                    l?.autoWakeCollisionTitle ?? 'Two wake alarms this morning',
                    (armedConfirmed &&
                            at.millisecondsSinceEpoch ~/ 1000 ==
                                collision.winnerAt.millisecondsSinceEpoch ~/ 1000)
                        ? (l?.autoWakeCollisionBody(
                              _hhmm(collision.fixedAt),
                              _hhmm(collision.autoAt),
                              _hhmm(collision.winnerAt),
                            ) ??
                            'Fixed at ${_hhmm(collision.fixedAt)}, Auto Wake at '
                                '${_hhmm(collision.autoAt)}. The band holds the '
                                'earlier one: ${_hhmm(collision.winnerAt)}.')
                        : (l?.autoWakeCollisionBodyPending(
                              _hhmm(collision.fixedAt),
                              _hhmm(collision.autoAt),
                              _hhmm(collision.winnerAt),
                            ) ??
                            'Fixed at ${_hhmm(collision.fixedAt)}, Auto Wake at '
                                '${_hhmm(collision.autoAt)}. The earlier one '
                                'will be used: ${_hhmm(collision.winnerAt)}.'),
                    icon: LucideIcons.alarmClock,
                  ),
                  const SizedBox(height: S.x4),
                ],
                if (!connected) ...[
                  StatusCard(
                    l?.alarmNotConnectedTitle ?? 'The band is not connected',
                    l?.alarmNotConnectedOfflineBody ??
                        'Changes save now and sync when the band reconnects. Testing the buzz needs a live connection.',
                    icon: LucideIcons.bluetoothOff,
                  ),
                  const SizedBox(height: S.x4),
                ],
                Section(
                  l?.alarmListGroup ?? 'Alarms',
                  alarms.isEmpty
                      ? Surface(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(
                                l?.alarmEmptyBody ??
                                    'Add a recurring schedule for chosen days, or a one-time alarm.',
                                style: F.body.copyWith(color: p.ink2),
                              ),
                              const SizedBox(height: S.x4),
                              BigButton(
                                l?.alarmAdd ?? 'Add alarm',
                                icon: LucideIcons.plus,
                                color: C.domSleep,
                                onTap: () => _openEditor(c, null, currentNow),
                              ),
                            ],
                          ),
                        )
                      : Surface(
                          pad: const EdgeInsets.symmetric(horizontal: S.x4),
                          child: Column(children: [
                            for (var i = 0; i < alarms.length; i++) ...[
                              _AlarmRow(
                                alarm: alarms[i],
                                now: currentNow,
                                onEdit: () =>
                                    _openEditor(c, alarms[i], currentNow),
                                onToggle: () => _run(
                                  c,
                                  onToggleAlarm == null
                                      ? null
                                      : () => onToggleAlarm!(
                                            alarms[i].id,
                                            !alarms[i].enabled,
                                          ),
                                  null,
                                ),
                                onDelete: onDeleteAlarm == null
                                    ? null
                                    : () => _run(
                                          c,
                                          () => onDeleteAlarm!(alarms[i].id),
                                          null,
                                        ),
                              ),
                              if (i < alarms.length - 1)
                                Divider(color: p.line, height: 1),
                            ],
                          ]),
                        ),
                  action: alarms.isEmpty ? null : (l?.alarmAdd ?? 'Add alarm'),
                  onAction: alarms.isEmpty
                      ? null
                      : () => _openEditor(c, null, currentNow),
                ),
                if (showSameDayNote) ...[
                  const SizedBox(height: S.x2),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: S.x1),
                    child: Text(
                      l?.alarmSameDayNote ??
                          'The band holds one alarm at a time. Back-to-back alarms need the phone connected between them to arm the next one.',
                      style: F.cap.copyWith(color: p.ink3),
                    ),
                  ),
                ],
                if (anyEnabled) ...[
                  const SizedBox(height: S.x4),
                  Surface(
                    pad: const EdgeInsets.symmetric(horizontal: S.x4),
                    child: SetRow(
                      LucideIcons.bellRing,
                      C.orange,
                      l?.alarmBackToSleepTitle ??
                          'Buzz again if my heart rate drops back to sleep level',
                      sub: l?.alarmBackToSleepSub ??
                          'Needs the app running and the band connected.',
                      toggle: backToSleep,
                      chevron: false,
                      onTap: () => _run(c, onToggleBackToSleep, null),
                    ),
                  ),
                ],
                if (connected && at != null) ...[
                  const SizedBox(height: S.x4),
                  BigButton(
                    l?.alarmTestTheBuzz ?? 'Test the buzz',
                    icon: LucideIcons.vibrate,
                    color: C.blue,
                    soft: true,
                    onTap: () => _run(
                      c,
                      onTest,
                      l?.alarmBuzzingTheBand ?? 'Buzz sent to the band',
                    ),
                  ),
                ],
                if (at != null || anyEnabled) ...[
                  const SizedBox(height: S.x3),
                  BigButton(
                    l?.alarmTurnOffAll ?? 'Turn off all alarms',
                    icon: LucideIcons.bellOff,
                    color: C.red,
                    soft: true,
                    onTap: () async {
                      // One stray tap under "Test the buzz" would otherwise
                      // cost a wake-up, and there is no undo.
                      final ok = await confirmRemove(c,
                          title: l?.alarmTurnOffAllTitle ??
                              'Turn off all alarms?',
                          body: l?.alarmTurnOffAllBody ??
                              'None of them will go off until you switch them back on. A band that is not connected can still buzz until it gets the change.',
                          remove: l?.alarmTurnOffAllConfirm ?? 'Turn off all',
                          keep: l?.alarmTurnOffAllKeep ?? 'Keep them',
                          icon: LucideIcons.bellOff);
                      if (!ok || !c.mounted) return;
                      await _run(
                        c,
                        onDisableAll,
                        l?.alarmAllTurnedOff ?? 'All alarms turned off',
                      );
                    },
                  ),
                ],
                const SizedBox(height: S.x4),
                _AutoWakeCard(
                  config: autoConfig,
                  enabled: autoOn,
                  sleepNeed: autoWakeSleepNeed,
                  onTap: () =>
                      _openAutoWakeEditor(c, autoConfig, currentNow),
                ),
              ],
            ),
          ),
        ]),
      ),
    );
  }

  Future<void> _openEditor(
    BuildContext c,
    AlarmItem? existing,
    DateTime currentNow,
  ) async {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final result = await showModalBottomSheet<_AlarmEditorResult>(
      context: c,
      backgroundColor: p.bg,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      sheetAnimationStyle: sheetMotion(c),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
      ),
      builder: (_) => _AlarmEditorSheet(
        existing: existing,
        nowProvider: now != null ? () => now! : clock.now,
      ),
    );
    if (result == null || !c.mounted) return;
    if (result.delete && existing != null) {
      await _run(
        c,
        onDeleteAlarm == null ? null : () => onDeleteAlarm!(existing.id),
        null,
      );
      return;
    }
    final alarm = result.alarm;
    if (alarm == null) return;
    await _run(
      c,
      onSaveAlarm == null ? null : () => onSaveAlarm!(alarm),
      // An alarm that stays off sends nothing.
      alarm.enabled ? l?.alarmSentToBand ?? 'Alarm sent to the band' : null,
    );
  }

  Future<void> _openAutoWakeEditor(
    BuildContext c,
    AutoWakeConfig existing,
    DateTime currentNow,
  ) async {
    final p = P.of(c);
    final result = await showModalBottomSheet<AutoWakeConfig>(
      context: c,
      backgroundColor: p.bg,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      sheetAnimationStyle: sheetMotion(c),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
      ),
      builder: (_) => _AutoWakeEditorSheet(existing: existing),
    );
    if (result == null || !c.mounted) return;
    await _run(
      c,
      onSaveAutoWake == null ? null : () => onSaveAutoWake!(result),
      null,
    );
  }

  /// "8 h" / "8 h 15 min" — localized unit words, no invented precision.
  static String autoWakeLengthText(AppLocalizations? l, int minutes) {
    final h = minutes ~/ 60;
    final m = minutes % 60;
    if (m == 0) return l?.autoWakeHoursOnly(h) ?? '$h h';
    return l?.autoWakeHoursMinutes(h, m) ?? '$h h $m min';
  }

  /// Run a band/schedule write and report what happened.
  static Future<void> _run(
      BuildContext c, Future<void> Function()? action, String? ok) async {
    if (action == null) return;
    try {
      await action();
      if (c.mounted && ok != null) _say(c, ok);
    } catch (e) {
      if (c.mounted) _say(c, '$e'.replaceFirst('Exception: ', ''));
    }
  }

  static void _say(BuildContext c, String msg, {SnackBarAction? action}) {
    final messenger = ScaffoldMessenger.of(c);
    if (ModalRoute.of(c)?.isCurrent ?? true) messenger.clearSnackBars();
    messenger.showSnackBar(SnackBar(content: Text(msg), action: action));
  }

  static String _hhmm(DateTime d) => _hhmmOf(d.hour, d.minute);

  static String _hhmmOf(int hour, int minute) => formatClock(hour, minute);

  /// "Tue 07:30" — the weekday plus the time, both from the ARMED instant.
  static String _dayAndTime(BuildContext c, DateTime at) =>
      '${weekdayShortName(at.weekday, AppLocalizations.of(c))} ${_hhmm(at)}';

  static String _whichDay(BuildContext c, DateTime d, DateTime now) {
    final l = AppLocalizations.of(c);
    final days = calendarDaysBetween(now, d);
    if (days < 0 || !d.isAfter(now)) {
      return l?.alarmInThePast ??
          'In the past — it has already fired or been missed';
    }
    if (days == 0) return l?.alarmLaterToday ?? 'Later today';
    if (days == 1) return l?.alarmTomorrow ?? 'Tomorrow';
    return l?.alarmInDays(days) ?? 'In $days days';
  }

  /// Human-readable summary of an alarm's schedule: "Every day", "Weekdays",
  /// "Weekends", "Mon, Wed, Fri", or "One-time · Wed, Dec 24".
  static String _scheduleSummary(
    BuildContext c,
    AlarmItem alarm,
    DateTime now,
  ) {
    final l = AppLocalizations.of(c);
    if (alarm.isRecurring) {
      return _daysSummary(c, alarm.weekdays, qualifyCustom: true);
    }
    final oneTime = l?.alarmTypeOneTime ?? 'One-time';
    final day = parseLocalDateLabel(alarm.onceDate);
    if (day == null) return oneTime;
    final at = alarm.onceDateTime();
    if (!alarm.enabled && at != null && !at.isAfter(now)) return oneTime;
    final diff = calendarDaysBetween(now, day);
    if (diff == 0) return '$oneTime · ${l?.alarmToday ?? 'Today'}';
    if (diff == 1) return '$oneTime · ${l?.alarmTomorrow ?? 'Tomorrow'}';
    if (diff > 1) return '$oneTime · ${_shortDate(c, day)}';
    return oneTime;
  }

  static String _daysSummary(BuildContext c, List<int> days,
      {bool qualifyCustom = false}) {
    final l = AppLocalizations.of(c);
    final set = days.toSet();
    if (set.length == 7) return l?.wellnessEveryDay ?? 'Every day';
    if (set.length == 5 && !set.contains(6) && !set.contains(7)) {
      return l?.wellnessWeekdays ?? 'Weekdays';
    }
    if (set.length == 2 && set.contains(6) && set.contains(7)) {
      return l?.wellnessWeekends ?? 'Weekends';
    }
    final sorted = set.toList()..sort();
    final joined = [for (final d in sorted) weekdayShortName(d, l)].join(', ');
    if (!qualifyCustom) return joined;
    return '${l?.alarmTypeRecurring ?? 'Recurring'} · $joined';
  }

  static String _shortDate(BuildContext c, DateTime d) =>
      DateFormat.MMMEd(Localizations.localeOf(c).toString()).format(d);

  // Kept context-free and @visibleForTesting: the arm-state contract this
  // guards ("only `confirmed` may claim it") is tested without a widget tree.
  @visibleForTesting
  static String stateLabel(AlarmArmState s) => switch (s) {
        AlarmArmState.confirmed => 'Confirmed',
        AlarmArmState.pending => 'Waiting',
        AlarmArmState.unknown => 'Not confirmed',
        AlarmArmState.none => 'Not set',
      };

  static String _localizedStateLabel(BuildContext c, AlarmArmState s) {
    final l = AppLocalizations.of(c);
    return switch (s) {
      AlarmArmState.confirmed => l?.alarmStateConfirmed ?? 'Confirmed',
      AlarmArmState.pending => l?.alarmStateWaiting ?? 'Waiting',
      AlarmArmState.unknown => l?.alarmStateNotConfirmed ?? 'Not confirmed',
      AlarmArmState.none => l?.alarmStateNotSet ?? 'Not set',
    };
  }

  static Color _stateColor(AlarmArmState s) => switch (s) {
        AlarmArmState.confirmed => C.green,
        AlarmArmState.pending => C.blue,
        AlarmArmState.unknown => C.orange,
        AlarmArmState.none => C.blue,
      };

  static IconData _stateIcon(AlarmArmState s) => switch (s) {
        AlarmArmState.confirmed => LucideIcons.badgeCheck,
        AlarmArmState.pending => LucideIcons.loader,
        AlarmArmState.unknown => LucideIcons.circleHelp,
        AlarmArmState.none => LucideIcons.alarmClock,
      };

  static String _stateHeadline(BuildContext c, AlarmArmState s) {
    final l = AppLocalizations.of(c);
    return switch (s) {
      AlarmArmState.confirmed =>
        l?.alarmHeadlineConfirmed ?? 'The band has this alarm',
      AlarmArmState.pending =>
        l?.alarmHeadlinePending ?? 'Sent — waiting for the band to confirm',
      AlarmArmState.unknown =>
        l?.alarmHeadlineUnknown ?? 'We cannot tell whether this will fire',
      AlarmArmState.none => l?.alarmHeadlineNone ?? 'No alarm is set',
    };
  }

  static String? _stateDetail(BuildContext c, AlarmArmState s) {
    final l = AppLocalizations.of(c);
    return switch (s) {
      // The "Confirmed" pill already says it; a card would repeat it.
      AlarmArmState.confirmed => null,
      AlarmArmState.pending => l?.alarmDetailPending ??
          'The write reached the band. Its confirmation usually arrives within '
              'a few seconds.',
      AlarmArmState.unknown => l?.alarmDetailUnknown ??
          'This is the time the app last sent, but the band never confirmed it. Set it again while connected if you need to be sure.',
      AlarmArmState.none => null,
    };
  }
}

/// A one-line Auto Wake status note inside the armed-alarm hero card.
class _AutoWakeNoteLine extends StatelessWidget {
  final String text;

  const _AutoWakeNoteLine(this.text);

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: S.x1 / 2),
          child: Icon(LucideIcons.moon, size: 14, color: p.on(C.purple)),
        ),
        const SizedBox(width: S.x2),
        Expanded(
          child: Text(text, style: F.cap.copyWith(color: p.ink2)),
        ),
      ],
    );
  }
}

/// The Auto Wake planned-deadline note: asleep since onset, the light-sleep
/// window when smart wake is on, and the wake promise only while the band
/// actually confirmed the arm and the deadline is still ahead.
class _AutoWakePlannedNote extends StatelessWidget {
  final AutoWakeActivePlan plan;
  final DateTime? windowStart;
  final DateTime? windowEnd;
  final int smartWindowMinutes;
  final bool confirmed;

  const _AutoWakePlannedNote({
    required this.plan,
    required this.windowStart,
    required this.windowEnd,
    required this.smartWindowMinutes,
    required this.confirmed,
  });

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final onsetText = AlarmScreenView._hhmm(plan.onset);
    final deadlineText = AlarmScreenView._hhmm(plan.deadline);
    final pieces = <String>[
      l?.autoWakePlannedAsleep(onsetText) ??
          'Auto Wake · Asleep since $onsetText',
    ];
    if (smartWindowMinutes > 0 && windowStart != null && windowEnd != null) {
      final startText = AlarmScreenView._hhmm(windowStart!);
      final endText = AlarmScreenView._hhmm(windowEnd!);
      final range = l?.alarmSmartWakeRange(startText, endText) ??
          '$startText – $endText';
      pieces.add(
          l?.autoWakePlannedWindow(range) ?? 'Light-sleep window $range');
    }
    if (confirmed) {
      pieces.add(l?.autoWakeGuaranteedBy(deadlineText) ??
          'Guaranteed by $deadlineText');
    }
    return _AutoWakeNoteLine(pieces.join(' · '));
  }
}

/// Entry card below the fixed alarms list. Tapping opens the setup editor.
class _AutoWakeCard extends StatelessWidget {
  final AutoWakeConfig config;
  final bool enabled;
  final AutoWakeSleepNeed? sleepNeed;
  final VoidCallback onTap;

  const _AutoWakeCard({
    required this.config,
    required this.enabled,
    required this.sleepNeed,
    required this.onTap,
  });

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final String sub;
    if (!enabled || !config.isComplete) {
      sub = l?.autoWakeOffSub ??
          'Off · Wake based on your sleep need instead of a fixed time';
    } else {
      final days = AlarmScreenView._daysSummary(
          c, alarmDaysFromMask(config.weekdaysMask));
      final maxSleep = AlarmScreenView.autoWakeLengthText(
          l, config.maxSleepMinutes!);
      final emergency = AlarmScreenView._hhmmOf(
          config.emergencyHour!, config.emergencyMinute!);
      final summary = l?.autoWakeSummary(days, maxSleep, emergency) ??
          '$days · Max sleep $maxSleep · Fallback $emergency';
      final need = sleepNeed;
      final needLine = need == null
          ? ''
          : '\n${need.isEstimate ? (l?.autoWakeSleepNeedEstimate(AlarmScreenView.autoWakeLengthText(l, need.minutes)) ?? 'Sleep need: ${AlarmScreenView.autoWakeLengthText(l, need.minutes)} estimate') : (l?.autoWakeSleepNeed(AlarmScreenView.autoWakeLengthText(l, need.minutes)) ?? 'Sleep need: ${AlarmScreenView.autoWakeLengthText(l, need.minutes)}')}';
      sub = '$summary$needLine';
    }
    return Surface(
      pad: const EdgeInsets.symmetric(horizontal: S.x4),
      child: SetRow(
        LucideIcons.moon,
        C.purple,
        l?.autoWakeTitle ?? 'Auto Wake',
        sub: sub,
        onTap: onTap,
      ),
    );
  }
}

/// Opt-in editor for the single Auto Wake rule. Every field must be chosen
/// explicitly before Save is enabled (strict opt-in, no hidden defaults).
class _AutoWakeEditorSheet extends StatefulWidget {
  final AutoWakeConfig existing;

  const _AutoWakeEditorSheet({required this.existing});

  @override
  State<_AutoWakeEditorSheet> createState() => _AutoWakeEditorSheetState();
}

class _AutoWakeEditorSheetState extends State<_AutoWakeEditorSheet> {
  late Set<int> _days;
  int? _emergencyHour;
  int? _emergencyMinute;
  int? _maxSleep;
  int? _smartWindow;
  late bool _enabled;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    final hasAnyRule = e.weekdaysMask != 0 ||
        e.emergencyHour != null ||
        e.emergencyMinute != null ||
        e.maxSleepMinutes != null ||
        e.smartWindowMinutes != null;
    _enabled = hasAnyRule ? e.enabled : true;
    _days = alarmDaysFromMask(e.weekdaysMask).toSet();
    _emergencyHour = e.emergencyHour;
    _emergencyMinute = e.emergencyMinute;
    _maxSleep = e.maxSleepMinutes;
    _smartWindow = e.smartWindowMinutes;
  }

  bool get _canSave =>
      _days.isNotEmpty &&
      _emergencyHour != null &&
      _emergencyMinute != null &&
      _maxSleep != null &&
      _maxSleep! >= kAutoWakeMinSleepNeedMin &&
      _smartWindow != null;

  void _save() {
    if (!_canSave) return;
    Navigator.of(context).pop(AutoWakeConfig(
      enabled: _enabled,
      weekdaysMask: alarmMaskFromDays(_days),
      emergencyHour: _emergencyHour,
      emergencyMinute: _emergencyMinute,
      maxSleepMinutes: _maxSleep,
      smartWindowMinutes: _smartWindow,
    ));
  }

  Future<void> _pickEmergencyTime() async {
    final picked = await showModalBottomSheet<DateTime>(
      context: context,
      backgroundColor: P.of(context).bg,
      showDragHandle: true,
      useSafeArea: true,
      sheetAnimationStyle: sheetMotion(context),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
      ),
      builder: (_) => _AutoWakeTimePickerSheet(
        initialHour: _emergencyHour ?? 10,
        initialMinute: _emergencyMinute ?? 0,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _emergencyHour = picked.hour;
      _emergencyMinute = picked.minute;
    });
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final insets = MediaQuery.viewInsetsOf(c);

    final maxSleepOptions = <int>{
      for (var m = kAutoWakeMaxSleepMinMinutes;
          m <= kAutoWakeMaxSleepMaxMinutes;
          m += kAutoWakeMaxSleepStepMinutes)
        m,
      ?_maxSleep,
    }.toList()
      ..sort();

    Widget pill({
      required String text,
      required bool selected,
      required VoidCallback onTap,
    }) {
      return Semantics(
        selected: selected,
        child: Pressable(
          semanticLabel: text,
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: S.x2 + 2,
              vertical: S.x1 + 2,
            ),
            decoration: BoxDecoration(
              color: selected ? p.wash(C.domSleep) : p.card2,
              borderRadius: R.rPill,
            ),
            child: Text(
              text,
              style: F.cap.copyWith(
                color: selected ? p.on(C.domSleep) : p.ink2,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ),
        ),
      );
    }

    final isWeekdays =
        _days.length == 5 && !_days.contains(6) && !_days.contains(7);
    final isWeekends =
        _days.length == 2 && _days.contains(6) && _days.contains(7);
    final isEveryDay = _days.length == 7;
    final repeatSummary = _days.isEmpty
        ? (l?.autoWakeChooseDays ?? 'Choose days')
        : AlarmScreenView._daysSummary(c, _days.toList());
    final emergencySummary = _emergencyHour == null || _emergencyMinute == null
        ? (l?.autoWakeChooseTime ?? 'Choose time')
        : AlarmScreenView._hhmmOf(_emergencyHour!, _emergencyMinute!);

    return Padding(
      padding: EdgeInsets.only(bottom: insets.bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x5),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Pressable(
                    semanticLabel: l?.actionCancel ?? 'Cancel',
                    onTap: () => Navigator.of(c).pop(),
                    child: Text(
                      l?.actionCancel ?? 'Cancel',
                      style: F.body.copyWith(color: p.ink2),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      l?.autoWakeTitle ?? 'Auto Wake',
                      textAlign: TextAlign.center,
                      style: F.head.copyWith(color: p.ink),
                    ),
                  ),
                  Pressable(
                    semanticLabel: l?.actionSave ?? 'Save',
                    onTap: _canSave ? _save : null,
                    child: Text(
                      l?.actionSave ?? 'Save',
                      style: F.body.copyWith(
                        color: _canSave ? p.on(C.domSleep) : p.ink3,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: S.x2),
              Surface(
                pad: const EdgeInsets.symmetric(horizontal: S.x4),
                child: SetRow(
                  LucideIcons.moon,
                  C.purple,
                  l?.autoWakeTitle ?? 'Auto Wake',
                  sub: _enabled
                      ? (l?.stateOn ?? 'On')
                      : (l?.stateOff ?? 'Off'),
                  toggle: _enabled,
                  chevron: false,
                  onTap: () => setState(() => _enabled = !_enabled),
                ),
              ),
              const SizedBox(height: S.x3),
              Surface(
                pad: const EdgeInsets.symmetric(horizontal: S.x4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: S.x3),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                l?.alarmRepeatRow ?? 'Repeat',
                                style: F.body.copyWith(color: p.ink),
                              ),
                              const SizedBox(width: S.x2),
                              Expanded(
                                child: Text(
                                  repeatSummary,
                                  textAlign: TextAlign.end,
                                  style: F.cap.copyWith(
                                    color: _days.isEmpty
                                        ? p.ink3
                                        : p.on(C.domSleep),
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: S.x3),
                          Row(
                            children: [
                              for (var d = 1; d <= 7; d++)
                                Expanded(
                                  child: Center(
                                    child: Semantics(
                                      selected: _days.contains(d),
                                      child: Pressable(
                                        semanticLabel: weekdayShortName(d, l),
                                        onTap: () => setState(() {
                                          _days.contains(d)
                                              ? _days.remove(d)
                                              : _days.add(d);
                                        }),
                                        child: Container(
                                          width: 36,
                                          height: 36,
                                          alignment: Alignment.center,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: _days.contains(d)
                                                ? p.fill(C.domSleep)
                                                : p.card2,
                                          ),
                                          child: Text(
                                            MaterialLocalizations.of(c)
                                                .narrowWeekdays[d % 7],
                                            style: F.cap.copyWith(
                                              color: _days.contains(d)
                                                  ? p.inkOnFill
                                                  : p.ink2,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: S.x3),
                          Wrap(
                            spacing: S.x1 + 2,
                            runSpacing: S.x2,
                            children: [
                              pill(
                                text: l?.wellnessWeekdays ?? 'Weekdays',
                                selected: isWeekdays,
                                onTap: () => setState(
                                    () => _days = {1, 2, 3, 4, 5}),
                              ),
                              pill(
                                text: l?.wellnessWeekends ?? 'Weekends',
                                selected: isWeekends,
                                onTap: () => setState(() => _days = {6, 7}),
                              ),
                              pill(
                                text: l?.wellnessEveryDay ?? 'Every day',
                                selected: isEveryDay,
                                onTap: () => setState(
                                    () => _days = {1, 2, 3, 4, 5, 6, 7}),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    Divider(color: p.line, height: 1),
                    Pressable(
                      semanticLabel:
                          l?.autoWakeEmergencyLabel ?? 'Emergency fallback',
                      onTap: _pickEmergencyTime,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: S.x3),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    l?.autoWakeEmergencyLabel ??
                                        'Emergency fallback',
                                    style: F.body.copyWith(color: p.ink),
                                  ),
                                ),
                                const SizedBox(width: S.x2),
                                Text(
                                  emergencySummary,
                                  style: F.body.copyWith(
                                    color: _emergencyHour == null
                                        ? p.ink3
                                        : p.on(C.domSleep),
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(width: S.x1),
                                Icon(LucideIcons.chevronRight,
                                    size: 16, color: p.ink3),
                              ],
                            ),
                            const SizedBox(height: S.x1),
                            Text(
                              l?.autoWakeEmergencyHint ??
                                  'Stays armed until sleep onset is detected and the computed wake time replaces it.',
                              style: F.cap.copyWith(color: p.ink3),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Divider(color: p.line, height: 1),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: S.x3),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l?.autoWakeMaxSleepLabel ?? 'Max sleep',
                            style: F.body.copyWith(color: p.ink),
                          ),
                          const SizedBox(height: S.x2),
                          Wrap(
                            spacing: S.x1 + 2,
                            runSpacing: S.x2,
                            children: [
                              for (final m in maxSleepOptions)
                                pill(
                                  text: AlarmScreenView.autoWakeLengthText(
                                      l, m),
                                  selected: _maxSleep == m,
                                  onTap: () => setState(() => _maxSleep = m),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    Divider(color: p.line, height: 1),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: S.x3),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Icon(LucideIcons.moon,
                                  size: 16, color: p.on(C.purple)),
                              const SizedBox(width: S.x2),
                              Expanded(
                                child: Text(
                                  l?.alarmSmartWakeTitle ?? 'Smart Wake',
                                  style: F.body.copyWith(
                                      color: p.ink,
                                      fontWeight: FontWeight.w600),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: S.x2),
                          ChoiceTiles<int>(
                            color: C.purple,
                            selected: _smartWindow,
                            options: [
                              (0, l?.stateOff ?? 'Off'),
                              (15, l?.focusTimerMinutes(15) ?? '15 min'),
                              (30, l?.focusTimerMinutes(30) ?? '30 min'),
                              (45, l?.focusTimerMinutes(45) ?? '45 min'),
                              (60, l?.focusTimerMinutes(60) ?? '60 min'),
                            ],
                            onPick: (m) => setState(() => _smartWindow = m),
                          ),
                          const SizedBox(height: S.x2),
                          Text(
                            _smartWindow == null
                                ? (l?.autoWakeSmartWindowRequired ??
                                    'Choose a smart wake window (off is fine).')
                                : _smartWindow! > 0
                                    ? (l?.alarmSmartWakeSheetHint ??
                                        'Buzzes early during light sleep — still fires at the wake time either way.')
                                    : (l?.alarmSmartWakeSheetOffHint ??
                                        'Off — the alarm wakes you at the set time.'),
                            style: F.cap.copyWith(color: p.ink3),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: S.x3),
              Text(
                l?.autoWakeSafetyNote ??
                    'Once the band is connected and confirms it, your emergency fallback stays armed until sleep onset is detected, then the computed wake time replaces it. An early buzz never moves or cancels it.',
                style: F.cap.copyWith(color: p.ink3),
              ),
              if (!_canSave) ...[
                const SizedBox(height: S.x2),
                Text(
                  l?.autoWakeCompleteHint ??
                      'Choose days, a fallback time, max sleep, and a smart wake window to turn Auto Wake on.',
                  style: F.cap.copyWith(color: p.on(C.red)),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _AutoWakeTimePickerSheet extends StatefulWidget {
  final int initialHour;
  final int initialMinute;

  const _AutoWakeTimePickerSheet({
    required this.initialHour,
    required this.initialMinute,
  });

  @override
  State<_AutoWakeTimePickerSheet> createState() =>
      _AutoWakeTimePickerSheetState();
}

class _AutoWakeTimePickerSheetState extends State<_AutoWakeTimePickerSheet> {
  late DateTime _picked;

  @override
  void initState() {
    super.initState();
    _picked = DateTime(2000, 1, 15, widget.initialHour, widget.initialMinute);
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l?.autoWakeEmergencyLabel ?? 'Emergency fallback',
              textAlign: TextAlign.center,
              style: F.head.copyWith(color: p.ink),
            ),
            const SizedBox(height: S.x2),
            SizedBox(
              height: 190,
              child: CupertinoTheme(
                data: CupertinoThemeData(
                  brightness: Theme.of(c).brightness,
                  textTheme: CupertinoTextThemeData(
                    dateTimePickerTextStyle: F.n24.copyWith(
                      color: p.ink,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                child: CupertinoDatePicker(
                  mode: CupertinoDatePickerMode.time,
                  use24hFormat: use24HourClock,
                  initialDateTime: _picked,
                  onDateTimeChanged: (dt) => _picked = dt,
                ),
              ),
            ),
            const SizedBox(height: S.x2),
            BigButton(
              l?.actionSave ?? 'Save',
              color: C.domSleep,
              onTap: () => Navigator.of(c).pop(_picked),
            ),
          ],
        ),
      ),
    );
  }
}

/// One line inside the armed-alarm card: the Smart Wake window that applies
/// to THIS arming, written as the interval it really is (wake time minus
/// [minutes] .. [windowEnd]) — not just a badge. The promise that the alarm
/// still fires at the window end is part of the same note, because the window
/// is the one thing on this screen that may buzz earlier than the time shown.
class _SmartWakeWindowNote extends StatelessWidget {
  final DateTime windowEnd;
  final int minutes;

  /// The band confirmed the armed alarm. Only then may the note repeat the
  /// promise that the alarm still fires at the wake time; an unconfirmed or
  /// pending arm cannot support it (the same rule the state card follows).
  final bool confirmed;

  const _SmartWakeWindowNote({
    required this.windowEnd,
    required this.minutes,
    required this.confirmed,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    // The interval comes from the same helper the detector's window check
    // reads (`inSmartWakeWindow`), not from a Duration built here: the token
    // guard bans `Duration(` in lib/ui2 (animation timing has to pass through
    // Motion), and the window must not be computed two different ways.
    final span = smartWakeWindowRange(windowEnd, minutes);
    final startText = AlarmScreenView._hhmm(span.start);
    final endText = AlarmScreenView._hhmm(span.end);
    final l10n = l;
    final range = l10n?.alarmSmartWakeRange(startText, endText) ??
        '$startText – $endText';
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: S.x1 / 2),
          child: Icon(LucideIcons.moon, size: 14, color: p.on(C.purple)),
        ),
        const SizedBox(width: S.x2),
        Expanded(
          child: Text(
            confirmed
                ? (l10n?.alarmSmartWakeWindowNote(range) ??
                    'Smart Wake · $range · may buzz early in light sleep and still fires at the wake time.')
                : (l10n?.alarmSmartWakeRangeOnly(range) ??
                    'Smart Wake · $range'),
            style: F.cap.copyWith(color: p.ink2),
          ),
        ),
      ],
    );
  }
}

class _AlarmRow extends StatelessWidget {
  final AlarmItem alarm;
  final DateTime now;
  final VoidCallback onEdit;
  final VoidCallback onToggle;
  final Future<void> Function()? onDelete;

  const _AlarmRow({
    required this.alarm,
    required this.now,
    required this.onEdit,
    required this.onToggle,
    this.onDelete,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final timeText = AlarmScreenView._hhmmOf(alarm.hour, alarm.minute);
    final schedule = AlarmScreenView._scheduleSummary(c, alarm, now);
    final label = alarm.label.trim();
    final sub = label.isEmpty ? schedule : '$label · $schedule';
    final stateWord = alarm.enabled
        ? (l?.stateOn ?? 'On')
        : (l?.stateOff ?? 'Off');
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: S.x3 + 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Pressable(
              semanticLabel: '$timeText. $sub',
              onTap: onEdit,
              // Fill the Expanded width so Pressable's internal Center align
              // never floats narrower rows toward the middle of the card.
              child: SizedBox(
                width: double.infinity,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      timeText,
                      style: F.n34.copyWith(
                        color: alarm.enabled ? p.ink : p.ink3,
                      ),
                    ),
                    const SizedBox(height: S.x1),
                    Text.rich(
                      TextSpan(
                        children: [
                          if (label.isNotEmpty) ...[
                            TextSpan(
                              text: label,
                              style: F.cap.copyWith(
                                color: alarm.enabled ? p.ink : p.ink3,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            TextSpan(
                              text: ' · ',
                              style: F.cap.copyWith(color: p.ink3),
                            ),
                          ],
                          TextSpan(
                            text: schedule,
                            style: F.cap.copyWith(
                              color: alarm.enabled ? p.ink2 : p.ink3,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (alarm.smartWindowMinutes > 0) ...[
                      const SizedBox(height: S.x1),
                      Text(
                        l?.alarmSmartWakeTag(alarm.smartWindowMinutes) ??
                            'Smart wake · ${alarm.smartWindowMinutes} min',
                        style: F.over.copyWith(
                          color: alarm.enabled ? p.on(C.purple) : p.ink3,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: S.x3),
          Pressable(
            semanticLabel: '$timeText · $stateWord',
            onTap: onToggle,
            child: OnOffSwitch(on: alarm.enabled),
          ),
        ],
      ),
    );
    if (onDelete == null) return row;
    return Dismissible(
      key: ValueKey('alarm_row_${alarm.id}'),
      direction: DismissDirection.endToStart,
      // Await the async delete inside confirmDismiss and return false so the
      // refreshed alarms list unmounts the row cleanly on success — and on
      // failure or offline save the row never triggers Flutter's "dismissed
      // Dismissible still in tree" assertion.
      confirmDismiss: (_) async {
        final ok = await confirmRemove(
          c,
          title: l?.alarmOnceRemoveTitle ?? 'Remove this alarm?',
          body: l?.alarmOnceRemoveBody ?? 'It will not go off.',
        );
        if (!ok || !c.mounted) return false;
        await onDelete!();
        return false;
      },
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.symmetric(horizontal: S.x4),
        decoration: BoxDecoration(
          color: p.wash(C.red),
          borderRadius: R.rMd,
        ),
        child: Icon(LucideIcons.trash2, size: 18, color: p.on(C.red)),
      ),
      child: row,
    );
  }
}

class _AlarmEditorResult {
  final AlarmItem? alarm;
  final bool delete;
  const _AlarmEditorResult.save(this.alarm) : delete = false;
  const _AlarmEditorResult.delete()
      : alarm = null,
        delete = true;
}

class _AlarmEditorSheet extends StatefulWidget {
  final AlarmItem? existing;
  final DateTime Function() nowProvider;

  const _AlarmEditorSheet({
    required this.existing,
    required this.nowProvider,
  });

  @override
  State<_AlarmEditorSheet> createState() => _AlarmEditorSheetState();
}

class _AlarmEditorSheetState extends State<_AlarmEditorSheet> {
  late int _hour;
  late int _minute;
  late Set<int> _days;
  late DateTime _onceDate;
  bool _datePickedExplicitly = false;

  /// Picked in this sheet, unlike [_datePickedExplicitly], which a stored
  /// date also sets.
  bool _dateChanged = false;
  late int _smartWindow;
  late final TextEditingController _labelCtrl;
  String? _error;

  bool get _isRecurring => _days.isNotEmpty;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    final now = widget.nowProvider();
    _hour = e?.hour ?? defaultAlarmHour;
    _minute = e?.minute ?? defaultAlarmMinute;
    if (e == null) {
      // Default new alarms to recurring weekdays — one tap on Save for the
      // most common setup, or tap One-time / day circles to customize.
      _days = {1, 2, 3, 4, 5};
      _onceDate = parseLocalDateLabel(nextOnceDateForTime(_hour, _minute, now))!;
    } else if (e.isRecurring) {
      _days = e.weekdays.toSet();
      _onceDate = parseLocalDateLabel(nextOnceDateForTime(_hour, _minute, now))!;
    } else {
      _days = {};
      final parsed = parseLocalDateLabel(e.onceDate);
      final at = e.onceDateTime();
      if (parsed != null && at != null && at.isAfter(now)) {
        _onceDate = parsed;
        _datePickedExplicitly = true;
      } else {
        _onceDate =
            parseLocalDateLabel(nextOnceDateForTime(_hour, _minute, now))!;
      }
    }
    _smartWindow = e?.smartWindowMinutes ?? 0;
    _labelCtrl = TextEditingController(text: e?.label ?? '');
  }

  @override
  void dispose() {
    _labelCtrl.dispose();
    super.dispose();
  }

  void _onWheelTimeChanged(DateTime dt) {
    final now = widget.nowProvider();
    _hour = dt.hour;
    _minute = dt.minute;
    final date = _datePickedExplicitly
        ? _onceDate
        : parseLocalDateLabel(nextOnceDateForTime(_hour, _minute, now))!;
    // Only the date row and the error line are drawn from this.
    if (date == _onceDate && _error == null) return;
    setState(() {
      _onceDate = date;
      _error = null;
    });
  }

  Future<void> _pickDate() async {
    final p = P.of(context);
    final now = widget.nowProvider();
    final today = DateTime(now.year, now.month, now.day);
    final lastDate = DateTime(today.year, today.month, today.day + 365);
    final initial = _onceDate.isBefore(today)
        ? today
        : (_onceDate.isAfter(lastDate) ? lastDate : _onceDate);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: today,
      lastDate: lastDate,
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: Theme.of(ctx).colorScheme.copyWith(
                primary: p.fill(C.domSleep),
                onPrimary: p.inkOnFill,
                surface: p.card,
                onSurface: p.ink,
              ),
          datePickerTheme: Theme.of(ctx).datePickerTheme.copyWith(
                dayBackgroundColor: WidgetStateProperty.resolveWith<Color?>(
                    (states) => states.contains(WidgetState.selected)
                        ? p.fill(C.domSleep)
                        : null),
                todayForegroundColor: WidgetStateColor.resolveWith((states) =>
                    states.contains(WidgetState.selected)
                        ? p.inkOnFill
                        : p.on(C.domSleep)),
                todayBorder: BorderSide(color: p.on(C.domSleep)),
                confirmButtonStyle:
                    TextButton.styleFrom(foregroundColor: p.on(C.domSleep)),
              ),
        ),
        child: child!,
      ),
    );
    if (picked == null || !mounted) return;
    final day = DateTime(picked.year, picked.month, picked.day);
    setState(() {
      if (day != _onceDate) _dateChanged = true;
      _onceDate = day;
      _datePickedExplicitly = true;
      _error = null;
    });
  }

  void _save() {
    final l = AppLocalizations.of(context);
    final e = widget.existing;
    final mask = _isRecurring ? alarmMaskFromDays(_days) : kAlarmOneTime;
    // A new time or day on an alarm that is off switches it on. A rename or
    // another smart window leaves it off.
    final enabled = e == null ||
        e.enabled ||
        e.hour != _hour ||
        e.minute != _minute ||
        e.weekdaysMask != mask ||
        (_dateChanged &&
            !_isRecurring &&
            dayLabelOf(_onceDate) != e.onceDate);
    final now = widget.nowProvider();
    if (enabled && !_isRecurring) {
      final at = DateTime(
        _onceDate.year,
        _onceDate.month,
        _onceDate.day,
        _hour,
        _minute,
      );
      if (!at.isAfter(now)) {
        setState(() {
          _error = l?.alarmOncePast ?? 'Pick a time that is still ahead';
        });
        return;
      }
    }
    final saved = AlarmItem(
      id: widget.existing?.id ?? '',
      hour: _hour,
      minute: _minute,
      weekdaysMask: mask,
      onceDate: _isRecurring ? null : dayLabelOf(_onceDate),
      label: _labelCtrl.text.trim(),
      enabled: enabled,
      smartWindowMinutes: _isRecurring ? _smartWindow : 0,
    );
    Navigator.of(context).pop(_AlarmEditorResult.save(saved));
  }

  Future<void> _delete() async {
    final l = AppLocalizations.of(context);
    final ok = await confirmRemove(
      context,
      title: l?.alarmOnceRemoveTitle ?? 'Remove this alarm?',
      body: l?.alarmOnceRemoveBody ?? 'It will not go off.',
    );
    if (!ok || !mounted) return;
    Navigator.of(context).pop(const _AlarmEditorResult.delete());
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final insets = MediaQuery.viewInsetsOf(c);
    final isEdit = widget.existing != null;
    final onceLabel = () {
      final diff = calendarDaysBetween(widget.nowProvider(), _onceDate);
      final formatted = AlarmScreenView._shortDate(c, _onceDate);
      if (diff == 0) return '${l?.alarmToday ?? 'Today'} · $formatted';
      if (diff == 1) return '${l?.alarmTomorrow ?? 'Tomorrow'} · $formatted';
      return formatted;
    }();
    final isRecurring = _isRecurring;
    final isWeekdays =
        _days.length == 5 && !_days.contains(6) && !_days.contains(7);
    final isWeekends =
        _days.length == 2 && _days.contains(6) && _days.contains(7);
    final isEveryDay = _days.length == 7;
    final repeatSummary = isRecurring
        ? AlarmScreenView._daysSummary(c, _days.toList())
        : (l?.alarmTypeOneTime ?? 'One-time');

    Widget presetPill({
      required String text,
      required bool selected,
      required VoidCallback onTap,
    }) {
      return Semantics(
        selected: selected,
        child: Pressable(
          semanticLabel: text,
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: S.x2 + 2,
              vertical: S.x1 + 2,
            ),
            decoration: BoxDecoration(
              color: selected ? p.wash(C.domSleep) : p.card2,
              borderRadius: R.rPill,
            ),
            child: Text(
              text,
              style: F.cap.copyWith(
                color: selected ? p.on(C.domSleep) : p.ink2,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.only(bottom: insets.bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x5),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
            // Apple Clock header bar: Cancel · Title · Save.
            Row(
              children: [
                Pressable(
                  semanticLabel: l?.actionCancel ?? 'Cancel',
                  onTap: () => Navigator.of(c).pop(),
                  child: Text(
                    l?.actionCancel ?? 'Cancel',
                    style: F.body.copyWith(color: p.ink2),
                  ),
                ),
                Expanded(
                  child: Text(
                    isEdit
                        ? (l?.alarmEditTitle ?? 'Edit alarm')
                        : (l?.alarmNewTitle ?? 'New alarm'),
                    textAlign: TextAlign.center,
                    style: F.head.copyWith(color: p.ink),
                  ),
                ),
                Pressable(
                  semanticLabel: l?.actionSave ?? 'Save',
                  onTap: _save,
                  child: Text(
                    l?.actionSave ?? 'Save',
                    style: F.body.copyWith(
                      color: p.on(C.domSleep),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: S.x2),
            // Borderless Apple-style wheel directly on the sheet background
            // with full vertical room so top/bottom numbers fade naturally.
            SizedBox(
              height: 188,
              child: CupertinoTheme(
                data: CupertinoThemeData(
                  brightness: Theme.of(c).brightness,
                  textTheme: CupertinoTextThemeData(
                    dateTimePickerTextStyle: F.n24.copyWith(
                      color: p.ink,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                child: CupertinoDatePicker(
                  mode: CupertinoDatePickerMode.time,
                  use24hFormat: use24HourClock,
                  // Fixed non-DST date for the time-only wheel so a DST
                  // spring-forward day in `_onceDate` never normalizes 02:30 to
                  // 03:30 on display while `_hour` remains 2.
                  initialDateTime: DateTime(2000, 1, 15, _hour, _minute),
                  onDateTimeChanged: _onWheelTimeChanged,
                ),
              ),
            ),
            const SizedBox(height: S.x3),
            // One single grouped inset card (Apple Clock style):
            // Repeat/days · Date (when one-time) · Label · Smart wake window.
            Surface(
              pad: const EdgeInsets.symmetric(horizontal: S.x4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: S.x3),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              l?.alarmRepeatRow ?? 'Repeat',
                              style: F.body.copyWith(color: p.ink),
                            ),
                            const SizedBox(width: S.x2),
                            Expanded(
                              child: Text(
                                repeatSummary,
                                textAlign: TextAlign.end,
                                style: F.cap.copyWith(
                                  color: p.on(C.domSleep),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: S.x3),
                        // 7 circular weekday buttons on ONE even horizontal
                        // row (Apple Sleep Schedule style — never wraps).
                        Row(
                          children: [
                            for (var d = 1; d <= 7; d++)
                              Expanded(
                                child: Center(
                                  child: Semantics(
                                    selected: isRecurring && _days.contains(d),
                                    child: Pressable(
                                      semanticLabel: weekdayShortName(d, l),
                                      onTap: () => setState(() {
                                        _days.contains(d)
                                            ? _days.remove(d)
                                            : _days.add(d);
                                        _error = null;
                                      }),
                                      child: Container(
                                        width: 36,
                                        height: 36,
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color:
                                              isRecurring && _days.contains(d)
                                                  ? p.fill(C.domSleep)
                                                  : p.card2,
                                        ),
                                        child: Text(
                                          MaterialLocalizations.of(c)
                                              .narrowWeekdays[d % 7],
                                          style: F.cap.copyWith(
                                            color: isRecurring &&
                                                    _days.contains(d)
                                                ? p.inkOnFill
                                                : p.ink2,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: S.x3),
                        Wrap(
                          spacing: S.x1 + 2,
                          runSpacing: S.x2,
                          children: [
                            presetPill(
                              text: l?.alarmTypeOneTime ?? 'One-time',
                              selected: !isRecurring,
                              onTap: () => setState(() {
                                _days.clear();
                                _error = null;
                              }),
                            ),
                            presetPill(
                              text: l?.wellnessWeekdays ?? 'Weekdays',
                              selected: isWeekdays,
                              onTap: () => setState(() {
                                _days = {1, 2, 3, 4, 5};
                                _error = null;
                              }),
                            ),
                            presetPill(
                              text: l?.wellnessWeekends ?? 'Weekends',
                              selected: isWeekends,
                              onTap: () => setState(() {
                                _days = {6, 7};
                                _error = null;
                              }),
                            ),
                            presetPill(
                              text: l?.wellnessEveryDay ?? 'Every day',
                              selected: isEveryDay,
                              onTap: () => setState(() {
                                _days = {1, 2, 3, 4, 5, 6, 7};
                                _error = null;
                              }),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (!isRecurring) ...[
                    Divider(color: p.line, height: 1),
                    Pressable(
                      semanticLabel: l?.alarmDateRowTitle ?? 'Date',
                      onTap: _pickDate,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: S.x3),
                        child: Row(
                          children: [
                            Text(
                              l?.alarmDateRowTitle ?? 'Date',
                              style: F.body.copyWith(color: p.ink),
                            ),
                            const SizedBox(width: S.x2),
                            Expanded(
                              child: Text(
                                onceLabel,
                                textAlign: TextAlign.end,
                                style: F.body.copyWith(color: p.on(C.domSleep)),
                              ),
                            ),
                            const SizedBox(width: S.x1),
                            Icon(LucideIcons.chevronRight,
                                size: 16, color: p.ink3),
                          ],
                        ),
                      ),
                    ),
                  ],
                  Divider(color: p.line, height: 1),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: S.x3),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l?.alarmLabelField ?? 'Label (optional)',
                          style: F.body.copyWith(color: p.ink),
                        ),
                        const SizedBox(height: S.x2),
                        Container(
                          constraints: const BoxConstraints(minHeight: S.tap),
                          alignment: Alignment.centerLeft,
                          padding: const EdgeInsets.symmetric(
                            horizontal: S.x3,
                            vertical: S.x2,
                          ),
                          decoration: BoxDecoration(
                            color: p.card2,
                            borderRadius: R.rMd,
                          ),
                          child: Semantics(
                            label: l?.alarmLabelField ?? 'Label (optional)',
                            textField: true,
                            child: TextField(
                              controller: _labelCtrl,
                              textCapitalization: TextCapitalization.sentences,
                              textInputAction: TextInputAction.done,
                              maxLength: 40,
                              buildCounter: (_,
                                      {required currentLength,
                                      required isFocused,
                                      required maxLength}) =>
                                  null,
                              onTapOutside: (_) => FocusScope.of(c).unfocus(),
                              style: F.body.copyWith(color: p.ink),
                              cursorColor: p.on(C.domSleep),
                              decoration: InputDecoration(
                                isDense: true,
                                hintText: l?.alarmLabelHint ??
                                    'e.g. Work, Gym, Early flight',
                                hintStyle: F.body.copyWith(color: p.ink3),
                                border: InputBorder.none,
                                contentPadding: EdgeInsets.zero,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (isRecurring) ...[
                    Divider(color: p.line, height: 1),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: S.x3),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Icon(LucideIcons.moon,
                                  size: 16, color: p.on(C.purple)),
                              const SizedBox(width: S.x2),
                              Expanded(
                                child: Text(
                                  l?.alarmSmartWakeTitle ?? 'Smart Wake',
                                  style: F.body.copyWith(
                                      color: p.ink,
                                      fontWeight: FontWeight.w600),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: S.x2),
                          ChoiceTiles<int>(
                            color: C.purple,
                            selected: _smartWindow,
                            options: [
                              (0, l?.stateOff ?? 'Off'),
                              (15, l?.focusTimerMinutes(15) ?? '15 min'),
                              (30, l?.focusTimerMinutes(30) ?? '30 min'),
                              (45, l?.focusTimerMinutes(45) ?? '45 min'),
                              (60, l?.focusTimerMinutes(60) ?? '60 min'),
                            ],
                            onPick: (m) => setState(() => _smartWindow = m),
                          ),
                          const SizedBox(height: S.x2),
                          Text(
                            _smartWindow > 0
                                ? (l?.alarmSmartWakeSheetHint ??
                                    'Buzzes early during light sleep — still fires at the wake time either way.')
                                : (l?.alarmSmartWakeSheetOffHint ??
                                    'Off — the alarm wakes you at the set time.'),
                            style: F.cap.copyWith(color: p.ink3),
                          ),
                        ],
                      ),
                    ),
                  ] else ...[
                    Divider(color: p.line, height: 1),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: S.x3),
                      child: Text(
                        l?.alarmSmartWakeOnceOnly ??
                            'Smart Wake is for recurring alarms. One-time alarms wake at the set time.',
                        style: F.cap.copyWith(color: p.ink3),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: S.x3),
              Text(
                _error!,
                style: F.cap.copyWith(color: p.on(C.red)),
              ),
            ],
            if (isEdit) ...[
              const SizedBox(height: S.x4),
              BigButton(
                l?.napsDeleteLabel ?? 'Delete',
                icon: LucideIcons.trash2,
                color: C.red,
                soft: true,
                onTap: _delete,
              ),
            ],
          ],
        ),
      ),
      ),
    );
  }
}
