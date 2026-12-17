// The band alarm.
//
// This screen exists because the alarm is the one thing in the app that keeps
// working when the app does not. It is armed on the STRAP's own real-time
// clock, so it survives the app being killed, the phone rebooting, and the
// phone being out of range entirely. The rebuild shipped with no alarm UI at
// all while `AppState` still restored `alarm_epoch` on launch and still ran the
// confirmation state machine — which means an alarm armed on an older build
// went on firing every morning with nothing anywhere to see it or stop it.
//
// The honesty problem is confirmation. Writing SET_ALARM to the band is not
// evidence that the band latched it; the strap says so separately, by emitting
// event 56, and it might never arrive. And after a relaunch there is no live
// confirmation at all — only the epoch we wrote down. Three different states,
// and the screen says which one it is rather than drawing a confident green
// tick over all three.
//
// A single next-occurrence time picker used to live here. It is gone: the
// weekly schedule below is now the ONLY thing that arms the band (AppState
// computes the next enabled occurrence on every connect/sync), so a second,
// independent "set one alarm" affordance would just be a second source of
// truth that the schedule engine silently overwrites on the next sync.

import 'dart:async';

import 'package:clock/clock.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../data/day_label.dart' show calendarDaysBetween;
import '../../l10n/app_localizations.dart';
import '../../l10n/display_text.dart';
import '../../state/alarm_schedule.dart';
import '../../state/app_state.dart';
import '../../state/clock_format.dart' show formatClock;
import '../screens/home_screen.dart' show go, weekdayShortName;
import '../screens/metric_detail.dart' show detailLinkRow;
import '../skeleton/shown.dart' show Fast;
import '../ui2.dart';
import 'profile.dart' show SetRow, settingsGroup;

/// What we actually know about the armed alarm.
enum AlarmArmState {
  /// Nothing armed.
  none,

  /// Written to the band; its confirmation event may still be in flight.
  pending,

  /// The band emitted ALARM_SET — it latched.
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
        {DateTime? now}) =>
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
      return detailLinkRow(c, LucideIcons.alarmClock,
          l?.alarmNavTitle ?? 'Alarm', sub, () => go(c, const AlarmScreen()));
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

  // Scheduled here rather than in build, so a Home rebuild on new data does
  // not throw away and re-create the timer every time.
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

class AlarmScreen extends StatelessWidget {
  const AlarmScreen({super.key});

  @override
  Widget build(BuildContext c) {
    final app = c.watch<AppState>();
    final (armedAt, state) = alarmArmOf(app);
    // setScheduleDay saves the row even when the band never got it (offline,
    // write failed, strap rejected the arm); surface that as a failure so the
    // screen doesn't say "sent" while the band still holds the old time.
    final notOnBand = uiText(c,
        "Saved, but the band hasn't taken it yet — it's sent again on the next sync");
    Future<void> onBand(Future<bool> write) async {
      if (!await write) throw Exception(notOnBand);
    }
    return AlarmScreenView(
      armedAt: armedAt,
      state: state,
      firedAt: app.alarmFiredAt,
      connected: app.isConnected,
      schedule: app.alarmSchedule,
      onToggleDay: (weekday, enabled) =>
          onBand(app.setScheduleDay(weekday: weekday, enabled: enabled)),
      onSetDayTime: (weekday, hour, minute) => onBand(
          app.setScheduleDay(weekday: weekday, hour: hour, minute: minute)),
      onApplyTimeToAllDays: (hour, minute) =>
          onBand(app.setWakeTimeAllDays(hour: hour, minute: minute)),
      onSetSmartWindow: (weekday, minutes) => onBand(
          app.setScheduleDay(weekday: weekday, smartWindowMinutes: minutes)),
      onceAlarms: app.onceAlarms,
      onAddOnce: (at) => onBand(app.addOnceAlarm(at)),
      onRemoveOnce: (at) => onBand(app.removeOnceAlarm(at)),
      onTest: app.testAlarmBuzz,
      onCancel: app.disableAlarm,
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

  /// Injectable clock. "Tomorrow" vs "Later today" is relative, so a golden of
  /// this screen is otherwise a function of when the suite happens to run.
  final DateTime? now;

  /// Always exactly 7 entries in weekday order — see
  /// `fillDefaultAlarmSchedule` in state/alarm_schedule.dart, which is what
  /// [AppState.alarmSchedule] guarantees.
  final List<AlarmScheduleEntry> schedule;

  /// All four talk to the band or its schedule and all throw when it is not
  /// connected or the band did not take the write — the screen reports the
  /// failure rather than pretending it worked.
  final Future<void> Function(int weekday, bool enabled)? onToggleDay;
  final Future<void> Function(int weekday, int hour, int minute)?
      onSetDayTime;

  /// Copy one wake time to every weekday at once — offered right after a day's
  /// time is set, so "same time every day" is one tap, not seven.
  final Future<void> Function(int hour, int minute)? onApplyTimeToAllDays;
  final Future<void> Function(int weekday, int minutes)? onSetSmartWindow;

  /// One-off alarms on a chosen day, listed under the weekly schedule. Each
  /// fires once and is gone; they never repeat and never carry a smart window.
  final List<DateTime> onceAlarms;
  final Future<void> Function(DateTime at)? onAddOnce;
  final Future<void> Function(DateTime at)? onRemoveOnce;
  final Future<void> Function()? onTest, onCancel;

  /// Re-buzz if the heart rate settles back to sleep after the alarm fired.
  final bool backToSleep;
  final Future<void> Function()? onToggleBackToSleep;

  const AlarmScreenView({
    super.key,
    this.armedAt,
    this.state = AlarmArmState.none,
    this.connected = false,
    this.firedAt,
    this.now,
    this.schedule = const [],
    this.onToggleDay,
    this.onSetDayTime,
    this.onApplyTimeToAllDays,
    this.onSetSmartWindow,
    this.onceAlarms = const [],
    this.onAddOnce,
    this.onRemoveOnce,
    this.onTest,
    this.backToSleep = false,
    this.onToggleBackToSleep,
    this.onCancel,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final at = armedAt;
    final fired = firedAt;
    final anyDayEnabled = schedule.any((d) => d.enabled);
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(l?.alarmNavTitle ?? 'Alarm',
                sub: l?.alarmNavSub ?? 'Wakes you on the band, not the phone'),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                if (fired != null &&
                    calendarDaysBetween(fired, now ?? DateTime.now()) == 0) ...[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Pill(
                        l?.alarmFiredAt(_hhmm(fired)) ??
                            'Fired at ${_hhmm(fired)}', C.green,
                        icon: LucideIcons.alarmClockCheck),
                  ),
                  const SizedBox(height: S.x3),
                ],
                if (at != null) ...[
                  Surface(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(_dayAndTime(c, at),
                              style: F.n48.copyWith(color: p.ink)),
                          Text(_whichDay(c, at, now ?? DateTime.now()),
                              style: F.cap.copyWith(color: p.ink2)),
                          const SizedBox(height: S.x3),
                          Pill(_localizedStateLabel(c, state), _stateColor(state),
                              icon: _stateIcon(state)),
                        ]),
                  ),
                  if (_stateDetail(c, state) case final detail?) ...[
                    const SizedBox(height: S.x3),
                    StatusCard(_stateHeadline(c, state), detail,
                        icon: _stateIcon(state)),
                  ],
                  const SizedBox(height: S.x4),
                ],
                if (!connected)
                  StatusCard(
                    l?.alarmNotConnectedTitle ?? 'The band is not connected',
                    l?.alarmNotConnectedBody ??
                        'Changing, testing or cancelling the alarm needs a live connection. An alarm that is already set still works; it lives on the band.',
                    icon: LucideIcons.bluetoothOff,
                  )
                else ...[
                  settingsGroup(c, l?.alarmScheduleGroup ?? 'Weekly schedule', [
                    for (final day in schedule) ...[
                      SetRow(
                          LucideIcons.calendarDays,
                          C.orange,
                          _weekdayLabel(c, day.weekday),
                          value: day.enabled
                              ? (l?.stateOn ?? 'On')
                              : (l?.stateOff ?? 'Off'),
                          chevron: false,
                          onTap: () => _run(
                              c,
                              onToggleDay == null
                                  ? null
                                  : () => onToggleDay!(
                                      day.weekday, !day.enabled),
                              null)),
                      if (day.enabled) ...[
                        SetRow(LucideIcons.clock, C.blue,
                            l?.alarmWakeTimeRowTitle ?? 'Wake time',
                            value: _hhmmOf(day.hour, day.minute),
                            chevron: false,
                            onTap: () => _pickDayTime(c, day)),
                        SetRow(LucideIcons.moon, C.purple,
                            uiText(c, 'Smart wake window'),
                            value: day.smartWindowMinutes == 0
                                ? (l?.stateOff ?? 'Off')
                                : (l?.supplementSmartWindowMinutes(
                                        day.smartWindowMinutes) ??
                                    '${day.smartWindowMinutes} min before wake time'),
                            chevron: false,
                            onTap: () => _pickSmartWindow(c, day)),
                      ],
                    ],
                  ]),
                  const SizedBox(height: S.x3),
                  settingsGroup(c, l?.alarmOnceGroup ?? 'One-time alarms', [
                    for (final once in onceAlarms)
                      SetRow(LucideIcons.alarmClock, C.orange,
                          _onceLabel(c, once),
                          value: _hhmm(once),
                          chevron: false,
                          onTap: () => _removeOnce(c, once)),
                    SetRow(LucideIcons.plus, C.blue,
                        l?.alarmOnceAdd ?? 'Add a one-time alarm',
                        chevron: false, onTap: () => _addOnce(c)),
                  ]),
                  if (anyDayEnabled) ...[
                    const SizedBox(height: S.x3),
                    SetRow(LucideIcons.bellRing, C.orange,
                        l?.alarmBackToSleepTitle ?? 'Buzz again if my heart rate drops back to sleep level',
                        sub: l?.alarmBackToSleepSub ??
                            'Needs the app running and the band connected.',
                        value: backToSleep
                            ? (l?.stateOn ?? 'On')
                            : (l?.stateOff ?? 'Off'),
                        chevron: false,
                        onTap: () => _run(c, onToggleBackToSleep, null)),
                  ],
                  const SizedBox(height: S.x3),
                  if (at != null) ...[
                    BigButton(l?.alarmTestTheBuzz ?? 'Test the buzz',
                        icon: LucideIcons.vibrate,
                        color: C.blue,
                        soft: true,
                        onTap: () => _run(
                            c, onTest, l?.alarmBuzzingTheBand ?? 'Buzz sent to the band')),
                    const SizedBox(height: S.x3),
                  ],
                  if (at != null || anyDayEnabled)
                    BigButton(l?.alarmCancelTheAlarm ?? 'Cancel the alarm',
                        icon: LucideIcons.bellOff,
                        color: C.red,
                        soft: true,
                        onTap: () => _run(
                            c, onCancel, l?.alarmCancelled ?? 'Alarm cancelled')),
                ],
              ],
            ),
          ),
        ]),
      ),
    );
  }

  /// "Tue, Dec 17" in the app's language, for a one-time alarm's row.
  static String _onceLabel(BuildContext c, DateTime at) =>
      DateFormat.MMMEd(Localizations.localeOf(c).toString()).format(at);

  Future<void> _addOnce(BuildContext c) async {
    final add = onAddOnce;
    if (add == null) return;
    final today = now ?? DateTime.now();
    final day = await showDatePicker(
      context: c,
      initialDate: DateTime(today.year, today.month, today.day + 1),
      firstDate: DateTime(today.year, today.month, today.day),
      lastDate: DateTime(today.year, today.month, today.day + 365),
    );
    if (day == null || !c.mounted) return;
    final time = await showTimePicker(
      context: c,
      initialTime: const TimeOfDay(hour: 7, minute: 0),
    );
    if (time == null || !c.mounted) return;
    final l = AppLocalizations.of(c);
    final at = DateTime(day.year, day.month, day.day, time.hour, time.minute);
    if (!at.isAfter(today)) {
      // Today with a time that has gone by: an expected pick, said in the
      // user's language rather than left to the thrown English message.
      _say(c, l?.alarmOncePast ?? 'Pick a time that is still ahead');
      return;
    }
    try {
      await add(at);
    } catch (e) {
      if (c.mounted) _say(c, '$e'.replaceFirst('Exception: ', ''));
      return;
    }
    if (c.mounted) _say(c, l?.alarmSentToBand ?? 'Alarm sent to the band');
  }

  Future<void> _removeOnce(BuildContext c, DateTime at) async {
    final remove = onRemoveOnce;
    if (remove == null) return;
    final l = AppLocalizations.of(c);
    final ok = await confirmRemove(
      c,
      title: l?.alarmOnceRemoveTitle ?? 'Remove this alarm?',
      body: l?.alarmOnceRemoveBody ?? 'It will not go off.',
    );
    if (!ok || !c.mounted) return;
    await _run(c, () => remove(at), null);
  }

  Future<void> _pickDayTime(BuildContext c, AlarmScheduleEntry day) async {
    final picked = await showTimePicker(
      context: c,
      initialTime: TimeOfDay(hour: day.hour, minute: day.minute),
    );
    if (picked == null || !c.mounted) return;
    final l = AppLocalizations.of(c);
    try {
      await onSetDayTime!(day.weekday, picked.hour, picked.minute);
    } catch (e) {
      if (c.mounted) _say(c, '$e'.replaceFirst('Exception: ', ''));
      return;
    }
    if (!c.mounted) return;
    // The day's time landed: offer to copy it to every other day, so the
    // common "one wake time all week" case is one tap, not seven. A pure
    // convenience on top of a completed write — not an action the user must
    // notice to get what they just asked for.
    _say(c, l?.alarmSentToBand ?? 'Alarm sent to the band',
        action: onApplyTimeToAllDays == null
            ? null
            : SnackBarAction(
                label: l?.alarmAllDays ?? 'All days',
                onPressed: () => _run(
                    c,
                    () => onApplyTimeToAllDays!(picked.hour, picked.minute),
                    l?.alarmCopiedToAllDays ?? 'Wake time copied to every day')));
  }

  /// Off, or how many minutes before [day]'s wake time the band may buzz
  /// early once light sleep is detected. Capped at 45 min — the standard
  /// window size other wearables with this feature use — and [day]'s
  /// hour:minute NEVER changes: it stays the hard fallback, armed on the
  /// band exactly as before.
  Future<void> _pickSmartWindow(BuildContext c, AlarmScheduleEntry day) async {
    final picked = await showDialog<int>(
      context: c,
      builder: (ctx) => SimpleDialog(
        title: Text(uiText(ctx, 'Smart wake window')),
        children: [0, 15, 30, 45]
            .map(
              (m) => SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, m),
                child: Text(
                  m == 0
                      ? uiText(ctx, 'Off')
                      : AppLocalizations.of(
                              ctx,
                            )?.supplementSmartWindowMinutes(m) ??
                            '$m min before wake time',
                ),
              ),
            )
            .toList(),
      ),
    );
    if (picked == null || !c.mounted) return;
    await _run(
      c,
      () => onSetSmartWindow!(day.weekday, picked),
      picked == 0
          ? uiText(c, 'Smart wake off')
          : uiText(
              c,
              'Smart wake on — the band still buzzes at the wake time either way',
            ),
    );
  }

  /// Run a band/schedule write and report what happened. Every one of these
  /// throws when the band is not connected, and silence would read as success.
  /// A null [ok] reports only a failure (the day toggle's row already shows
  /// the change).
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

  /// Replaces what this screen said before, shown or still queued, instead of
  /// stacking behind it: repeat taps would otherwise queue one 4-second
  /// snackbar each and keep an old result on screen long after it stopped
  /// being true. Only while this screen is on top — a result that lands after
  /// the user moved on must not wipe another screen's message.
  static void _say(BuildContext c, String msg, {SnackBarAction? action}) {
    final messenger = ScaffoldMessenger.of(c);
    if (ModalRoute.of(c)?.isCurrent ?? true) messenger.clearSnackBars();
    messenger.showSnackBar(SnackBar(content: Text(msg), action: action));
  }

  static String _hhmm(DateTime d) => _hhmmOf(d.hour, d.minute);

  static String _hhmmOf(int hour, int minute) => formatClock(hour, minute);

  /// "Tue 07:30" — the weekday plus the time, both from the ARMED instant
  /// (not merely from the schedule row), so this never claims a day the band
  /// hasn't actually latched yet.
  static String _dayAndTime(BuildContext c, DateTime at) =>
      '${weekdayShortName(at.weekday, AppLocalizations.of(c))} ${_hhmm(at)}';

  /// Short weekday label for a schedule row. [weekday] is the 0=Mon..6=Sun
  /// convention `AlarmScheduleEntry` uses; `weekdayShortName` wants
  /// `DateTime.weekday` (1=Mon..7=Sun), hence the `+ 1`.
  static String _weekdayLabel(BuildContext c, int weekday) =>
      weekdayShortName(weekday + 1, AppLocalizations.of(c));

  static String _whichDay(BuildContext c, DateTime d, DateTime now) {
    final l = AppLocalizations.of(c);
    final days = calendarDaysBetween(now, d);
    // same calendar day but already passed is spent too, not "later today"
    if (days < 0 || !d.isAfter(now)) {
      return l?.alarmInThePast ??
          'In the past — it has already fired or been missed';
    }
    if (days == 0) return l?.alarmLaterToday ?? 'Later today';
    if (days == 1) return l?.alarmTomorrow ?? 'Tomorrow';
    return l?.alarmInDays(days) ?? 'In $days days';
  }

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
      AlarmArmState.confirmed => l?.alarmDetailConfirmed ??
          'The band reported that it latched the alarm.',
      AlarmArmState.pending => l?.alarmDetailPending ??
          'The write reached the band. Its confirmation usually arrives within '
              'a few seconds.',
      AlarmArmState.unknown => l?.alarmDetailUnknown ??
          'This is the time the app last sent, but the band never confirmed it. Set it again while connected if you need to be sure.',
      AlarmArmState.none => null,
    };
  }
}
