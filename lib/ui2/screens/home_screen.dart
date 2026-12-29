import 'package:flutter/foundation.dart'
    show DiagnosticPropertiesBuilder, DoubleProperty, ValueListenable;
import '../skeleton/load_memory.dart';
import '../skeleton/reading_actions.dart';
import 'home_load.dart';
export 'home_load.dart' show HomeLoad, HomeSection;
import '../../l10n/date_text.dart';
// HOME — decision-oriented. "What matters today?"
//
// Three rings that decide the day — what the night gave back, what the day has
// cost, what the night was made of — three signals worth a glance under them,
// and the small set of things the app can honestly say are worth doing. The
// hard part is not the circles: readiness exists on 71 % of days and needs
// four prior nights before it exists at all, so what a ring does with nothing
// in it is the design. See [RingTrio]. No insight feed and no general
// health-observation card: those are OBSERVATION, and observation lives on
// Health. A home screen that also observes is a dashboard, and a dashboard is
// what this rebuild is replacing.
//
// ONE NAMED EXCEPTION, and it is deliberately not a crack in that rule: the
// illness watch ([_bodyWatch]). It is not a feed and it cannot grow into one —
// exactly one detector may render here, it renders only when its own state is
// amber or red, and it is silent on every ordinary day. The reason it earns
// Home is timing rather than importance: the watch is at its most useful when
// it first goes amber, and amber has no notification, so before this the
// earliest signal the app produces could only be found by opening Health and
// scrolling. A signal that arrives too late to act on is not worth computing.
// If a second observation ever wants this slot, the answer is no — build the
// feed on Health where the others already live.
//
// This file also carries the plumbing every screen in this folder shares —
// navigation, the repo handle, and the three ways a value arrives from the
// data layer. They live here rather than in a fourth file because there are
// only three of them and they are read together.

import 'dart:async';
import 'dart:io' show File;
import 'dart:ui' as ui show TextDirection;

import 'package:clock/clock.dart' as pc;
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import '../streak/streak_loader.dart';
import '../streak/streak_logic.dart';
import '../streak/streak_sheet.dart';
import '../streak/streak_tile.dart';
import '../streak/streak_unlock.dart';

import '../../ai/briefing.dart'
    show Briefing, BriefingPeriod, BriefingStore, currentBriefingPeriod, resolveBriefingToShow;
import '../../compute/findings.dart'
    show
        isRecentFindingDate,
        kReadinessEasyBelow,
        kReadinessGoodFrom,
        kReadinessRestBelow;
import '../../data/day_label.dart'
    show calendarDaysBetween, dayLabelOf, localDayStartSec, todayLabel;
import '../../compute/onehz_pipeline.dart'
    show readinessInputShortfallNote, readinessUnstableBaselineNote;
import '../../ble/band_status_l10n.dart' show localizedBandStatus;
import '../../ble/ble_state.dart' show BandCondition, BandStatus;
import '../../data/db.dart' show DbRebuild, LocalDb;
import '../../data/journal_fields.dart' show formatMinuteOfDay;
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/presentation_text.dart';
import '../../l10n/display_text.dart';
import '../../l10n/decimal_text.dart';
import '../../state/locale_controller.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:openstrap_analytics/onehz.dart'
    show quietHrrMinDays, readinessCompositeMinBaseline;
import '../../models/metric.dart';
import '../../models/payloads.dart' show todayHeadlineOf;
import '../../notify/notification_prefs.dart' show NotificationPrefs;
import '../../compute/inputs/pebble_inputs.dart' show kPebbleFamily;
import '../../state/app_state.dart';
import '../../state/clock_format.dart' show formatClockOf;
import '../../state/units_controller.dart';
import '../../state/vitals_only.dart';
import '../../sync/background_sync.dart' show syncPairedSensors;
import '../../sync/sync_progress.dart';
import '../../theme/theme_switcher.dart' show themedRoute;
import '../activity/day_strain.dart' show DayStrainDetail;
import '../activity/share.dart' show shareOrigin;
import '../profile/alarm.dart'
    show AlarmArmState, alarmArmOf, alarmDoor, alarmGlanceCard;
import '../profile/devices.dart' show RePair, formatDayTime;
import '../profile/profile.dart';
import '../profile/wearable_numbers.dart'
    show WearableCellsCard, WearableReading, kHomeWearableRows;
import '../ui2.dart';
import '../skeleton/async_section.dart';
import '../guides/help_entry.dart';
import 'ai_briefing.dart' show AiBriefingScreen;
import 'coach.dart';
import 'detected_activities.dart';
import 'day_timeline.dart' show DayTimelineScreen;
import 'health_screen.dart' show skinTempText;
import 'metric_detail.dart';
import 'readiness_detail.dart';
import 'sleep_detail.dart';

// ═══════════════════ shared plumbing ═══════════════════

/// Page padding. The bottom inset clears the shell's floating nav.
const pad = EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x16 + S.x8);

/// Push a detail screen. Every drill-down in ui2 goes through here.
///
/// This was a raw `PageRouteBuilder` with its own fade+slide, which silently
/// killed the iOS edge-swipe-back on all ~20 screens it pushes — a
/// PageRouteBuilder has no interactive back-gesture machinery. The app's own
/// transitions are registered in the theme instead (see buildTheme), so a plain
/// route keeps the platform's own one, WITH swipe-back on iOS. [themedRoute] also keeps the pushed screen
/// re-colouring on an appearance change and names the route for Crashlytics.
void go(BuildContext c, Widget w) => Navigator.of(c)
    .push(themedRoute((_) => w, name: w.runtimeType.toString()));

/// The repo, or null when there is no AppState above us — which is the case in
/// every golden. A screen with no repo renders its absent states, which is
/// exactly what we want a golden to capture.
LocalRepository? repoOf(BuildContext c) {
  try {
    return c.read<AppState>().repo;
  } catch (_) {
    return null;
  }
}

/// The user's unit system, or null in a golden. A screen that cannot reach it
/// renders what the store holds, which is metric.
UnitsController? unitsOf(BuildContext c) {
  try {
    return c.watch<UnitsController>();
  } catch (_) {
    return null;
  }
}

/// "72.4 kg" → `('72.4', 'kg')`. [UnitsController] owns every conversion and
/// hands back one string; this only puts the two halves in the two slots a
/// row has. Never convert in a screen.
(String, String) splitUnit(String s) {
  final i = s.lastIndexOf(' ');
  return i < 0 ? (s, '') : (s.substring(0, i), s.substring(i + 1));
}

/// The sync trigger, or null when there is no AppState above us. Every
/// "Sync the band" CTA in this folder goes through here — a call to action
/// with no action behind it is worse than no call to action. With no band
/// paired it syncs the paired wearables instead ([syncPairedSensors]).
VoidCallback? syncOf(BuildContext c) {
  final sync = syncTaskOf(c);
  return sync == null ? null : () => unawaited(sync());
}

/// [syncOf], with the Sync's future, for a caller that tracks when it ends.
Future<void> Function()? syncTaskOf(BuildContext c) {
  try {
    final app = c.read<AppState>();
    return app.isPaired ? app.syncNow : syncPairedSensors;
  } catch (_) {
    return null;
  }
}

/// The card Home shows instead of "Sync the band" when no band is paired, or
/// null when one is (or there is no AppState above us). Onboarding's "Skip for
/// now" opens the app with nothing paired; a sync then returns at once, the
/// tap grace held "Connecting to your band" up for 20 s over nothing, and
/// nothing on Home pointed at pairing.
Widget? noBandCard(BuildContext c, AppLocalizations? l) {
  try {
    // Any source, not only the band: a wearable-only install measures.
    if (c.read<AppState>().hasSource) return null;
  } catch (_) {
    return null;
  }
  return StatusCard(
    l?.devicesNoBandPaired ?? 'No band is paired',
    l?.homeNoBandBody ??
        'All-day heart rate and sleep need a band, ring or watch.',
    fix: l?.devicesPairABand ?? 'Pair a band',
    icon: LucideIcons.watch,
    onFix: () => goto(c, const RePair()),
  );
}

/// Whether the database had to be rebuilt to start this launch, or null in a
/// golden. Same shape as [repoOf] and [syncOf].
DbRebuild? dbRebuildOf(BuildContext c) {
  try {
    return c.read<AppState>().dbRebuild;
  } catch (_) {
    return null;
  }
}

/// The armed alarm and its state, or null when there is no AppState above us
/// (every golden). Read-only: Home never arms or re-arms anything.
(DateTime?, AlarmArmState)? alarmArmOfContext(BuildContext c) {
  try {
    return c.select<AppState, (DateTime?, AlarmArmState)>(alarmArmOf);
  } catch (_) {
    return null;
  }
}

/// The active wearable's adapter id, or null with none or no AppState above
/// us (every golden).
String? _activeWearableAdapter(BuildContext c) {
  try {
    return c.select<AppState, String?>((a) => a.wearableAdapter);
  } catch (_) {
    return null;
  }
}

/// "Heart rate is slow to settle": up for ten minutes after a workout whose
/// heart rate stayed near its peak. Nothing here diagnoses; it says to sit
/// down and gives the one-tap way to call for help.
class _RecoveryStallCard extends StatelessWidget {
  const _RecoveryStallCard();

  @override
  Widget build(BuildContext c) {
    bool on;
    try {
      on = c.select<AppState, bool>((a) => a.recoveryStallActive);
    } catch (_) {
      on = false;
    }
    if (!on) return const SizedBox.shrink();
    final l = AppLocalizations.of(c);
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x3),
      child: StatusCard(
        l?.homeRecoveryStallTitle ?? 'Your heart rate had not settled after the workout',
        l?.homeRecoveryStallBody ??
            'Sit down for a few minutes. If you feel chest pain or '
                'dizziness, call for help.',
        fix: l?.homeRecoveryStallCall ?? 'Call emergency services',
        icon: LucideIcons.heartPulse,
        onFix: () => _call(c),
      ),
    );
  }
}

Future<void> _call(BuildContext c) async {
  final ok = await launchUrl(Uri(scheme: 'tel', path: '112'),
  )
      .catchError((_) => false);
  if (!ok && c.mounted) {
    ScaffoldMessenger.maybeOf(c)?.showSnackBar(
      SnackBar(
        content: Text(AppLocalizations.of(c)?.homeRecoveryStallCallFailed ??
            'Could not open the dialer. Use another phone to call emergency services.',
        ),
      ),
    );
  }
}

/// Whether a live workout is open, or false in a golden. `select`, not
/// `watch`: AppState ticks at ~1 Hz while a session is live, and this screen
/// only cares about the bool flipping. The bare-day card branches on it — see
/// [workoutHoldCard].
bool workoutLiveOf(BuildContext c) {
  try {
    return c.select<AppState, bool>((a) => a.activeWorkout != null);
  } catch (_) {
    return false;
  }
}

/// Whether the band is actively sending data right now, or false in a
/// golden. Same shape and same reasoning as [workoutLiveOf] — `select`
/// because this only cares about the bool flipping, not AppState's ~1 Hz
/// heartbeat.
bool syncingNowOf(BuildContext c) {
  try {
    return c.select<AppState, bool>((a) => a.syncingNow);
  } catch (_) {
    return false;
  }
}

/// Whether a derive job is running or about to (the backlog just landed and
/// today's numbers are being worked out), or false in a golden.
/// How far the data we hold actually reaches — the band's OWN clock on the
/// newest record BANKED, not when the BLE frame arrived and not when the app
/// last talked to the strap. Null in a golden and before any record exists.
///
/// `select`, like its neighbours: this rebuilds when the data edge moves, not
/// on AppState's ~1 Hz heartbeat.
DateTime? lastDataAtOf(BuildContext c) {
  try {
    return c.select<AppState, DateTime?>((a) => a.lastRecordAt);
  } catch (_) {
    return null;
  }
}

/// Records banked but their time untrusted (a never-set strap RTC) — distinct
/// from no data at all. Drives the "clock not set" variant of the sync line.
bool bandRecordTimeUnknownOf(BuildContext c) {
  try {
    return c.select<AppState, bool>((a) => a.bandRecordTimeUnknown);
  } catch (_) {
    return false;
  }
}

/// "Synced through 11:06" — the one line that answers "how far are we?".
///
/// It reads the BAND's clock, so it says how far the DATA reaches. That is a
/// different number from "last contact" and only this one is the question a
/// sync status has to answer: a connection that transfers nothing is not
/// progress, and a status built on contact time would report it as progress.
///
/// [todayId] is the `YYYY-MM-DD` the screen is ALREADY showing, not
/// `DateTime.now()`. A clock read during `build` decides "is this today?" once
/// and then goes stale — sitting on Home across midnight with no new record,
/// last night's 23:50 would keep rendering as a bare "23:50" and read as
/// tonight. Keying off the rendered day cannot contradict the date line
/// directly above it, whatever the hour. Null (no day on screen yet) ⇒ always
/// dated, which is the honest answer when we do not know what "today" is.
///
/// Bare clock time for the day on screen, the full "Fri 4 Sep, 07:12"
/// otherwise — a lone "07:12" against a strap not worn since Friday is the
/// most misleading thing this line could say.
String syncedThroughLabel(DateTime? at, String? todayId,
    [AppLocalizations? l, bool timeUnknown = false,
]) {
  if (at == null) {
    return timeUnknown
        ? (l?.homeSyncedTimeUnknown ?? 'Band data, clock not set')
        : (l?.homeSyncedNever ?? 'No band data yet');
  }
  final when = syncWhenLabel(at, todayId, l);
  return l?.homeSyncedThrough(when) ?? 'Synced through $when';
}

/// A record time as the sync lines print it: the bare clock on the day the
/// screen is showing, the full "Fri 4 Sep, 07:12" otherwise (see
/// [syncedThroughLabel] for why the day comes from [todayId], not the clock).
String syncWhenLabel(DateTime at, String? todayId, [AppLocalizations? l]) {
  final today = todayId == null ? null : DateTime.tryParse(todayId);
  final isToday = today != null &&
      at.year == today.year &&
      at.month == today.month &&
      at.day == today.day;
  return isToday ? formatClockOf(at) : formatDayTime(at, l);
}

/// The running sync's progress through what the band said it holds, or null
/// when that cannot be told honestly (see [downloadProgress]). `select` on the
/// three raw numbers, so this rebuilds when a chunk lands, not on the ~1 Hz
/// heartbeat. Null in a golden.
DownloadProgress? downloadProgressOf(BuildContext c) {
  try {
    final w = c.select<AppState, ({int? oldest, int? newest, int? frontier})>(
        (a) => a.downloadWindow);
    return downloadProgress(
      rangeOldest: w.oldest,
      rangeNewest: w.newest,
      frontier: w.frontier,
    );
  } catch (_) {
    return null;
  }
}

/// The running derive pass's day count, as a listenable the card follows on
/// its own (see [DeriveCoordinator.dayProgress]). Null in a golden. The
/// `select` returns the same object for the life of the app, so it never
/// rebuilds anything by itself.
ValueListenable<({int done, int total})?>? deriveDayProgressOf(BuildContext c) {
  try {
    return c.select<AppState, ValueListenable<({int done, int total})?>>(
        (a) => a.deriveDayProgress);
  } catch (_) {
    return null;
  }
}

/// The bar under the "Syncing" card: how far the phone has got through the
/// window the band said it holds. Null when the band has not said.
StatusProgress? syncStatusProgress(
    DownloadProgress? dl, String? todayId, AppLocalizations? l) {
  if (dl == null) return null;
  final until = syncWhenLabel(dl.bandNewest, todayId, l);
  final through = dl.through;
  if (through == null) {
    return StatusProgress(
      dl.fraction,
      l?.homeSyncingBandHolds(until) ?? 'Band holds data until $until',
    );
  }
  final got = syncWhenLabel(through, todayId, l);
  return StatusProgress(
    dl.fraction,
    l?.homeSyncingThrough(got, until) ??
        'Data through $got · band holds until $until',
  );
}

/// The bar under the "Crunching" card: days the pass has worked through of
/// the days it planned, then a moving bar while it finishes the cross-day work
/// (baselines, trends) that comes after the last day. A day that failed is
/// still processed — the pass moves on, and the day's own failure is what Home
/// shows for it — so it counts, and the label says "processed", not "done".
/// Null before the pass has a count.
StatusProgress? deriveStatusProgress(
    ({int done, int total})? dp, AppLocalizations? l) {
  if (dp == null || dp.total <= 0) return null;
  if (dp.done >= dp.total) {
    return StatusProgress(
        null, l?.homeAnalyzingFinishing ?? 'Updating your trends');
  }
  return StatusProgress(
    dp.done / dp.total,
    l?.homeAnalyzingDays(dp.done, dp.total) ??
        'Days processed: ${dp.done} of ${dp.total}',
  );
}

/// The band's battery, straight off the same [DeviceState] devices.dart
/// already reads (`app.device.batteryPct`/`.charging`) — never a second poll.
/// Null when unpaired or the strap hasn't reported a level yet, which this
/// deliberately renders as nothing rather than a placeholder.
(double, bool)? deviceBatteryOf(BuildContext c) {
  try {
    return c.select<AppState, (double, bool)?>((a) {
      final pct = a.device.batteryPct;
      final charging = a.device.charging;
      // Both or neither — a known level with an unknown charging state must
      // not fall back to `false`, which would draw a plain (or worse, red)
      // icon over a charging state we simply haven't heard yet.
      return (pct == null || charging == null) ? null : (pct, charging);
    });
  } catch (_) {
    return null;
  }
}

/// Draining, not charging, under 15% ([NotificationPrefs.batteryPctDefault],
/// the single threshold the low-battery notification used before it had
/// levels). A fixed color hint, deliberately not tied to the user's alert
/// levels: those warn early on purpose (30% by default), and a red battery
/// on Home at 30% would read as an emergency it is not.
bool lowBattery(double pct, bool charging) =>
    // Strict `<`, matching device_alerts.dart's own `fireLow` comparison —
    // the color hint should agree with the alert at the boundary, not just
    // near it.
    !charging && pct < NotificationPrefs.batteryPctDefault;

/// "78%" with a battery glyph, next to the sync line — the one place that
/// already used a battery icon as an unrelated recovery-ring metaphor, but
/// this is the actual reading. Mirrors devices.dart's `SourceRow` battery
/// chip (same icon swap, same 13px size) rather than inventing a new look.
Widget? batteryLine(BuildContext c) {
  final battery = deviceBatteryOf(c);
  if (battery == null) return null;
  final (pct, charging) = battery;
  final p = P.of(c);
  final color = lowBattery(pct, charging) ? p.on(C.red) : p.ink3;
  return Semantics(
    label: '${AppLocalizations.of(c)?.devicesBattery ?? 'Battery'} '
        '${pct.round()}%',
    excludeSemantics: true,
    child: Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(
        charging
            ? LucideIcons.batteryCharging
            : lowBattery(pct, charging)
                ? LucideIcons.batteryLow
                : LucideIcons.battery,
        size: 13,
        color: color,
      ),
      const SizedBox(width: 3),
      Text('${pct.round()}%', style: F.cap.copyWith(color: color)),
    ]),
  );
}

/// The status line as Home renders it, so the loading / failed / bare paths
/// show it too. It answers "how far are we?", and the moment that question is
/// loudest is the one where there is no day to show.
Widget syncedThroughLine(BuildContext c, String? todayId,
    [AppLocalizations? l,
]) {
  return Text(
    syncedThroughLabel(
        lastDataAtOf(c), todayId, l, bandRecordTimeUnknownOf(c)),
    style: F.cap.copyWith(color: P.of(c).ink3),
  );
}

bool derivingOf(BuildContext c) {
  try {
    return c.select<AppState, bool>((a) => a.deriving || a.derivePending);
  } catch (_) {
    return false;
  }
}

/// Read a metric envelope. `_scalarMetric` writes the literal string `'—'` for
/// an absent value, so this must never be replaced by `map['value'] as num`.
Metric metricOf(Object? raw) => Metric.parse(raw);

/// WHICH SENSOR counted the steps, in the two words a card has room for — or
/// null when nothing counted (and on days derived before the ladder existed,
/// whose envelopes name no sensor).
///
/// Read off `inputs_used`, which names the sensor rather than the table the
/// count was stored in. The strap's 100 Hz pedometer and its on-chip counter
/// are BOTH "Strap" here: they are genuinely different measurements, but that
/// difference is a density-3 fact and it is spelled out on Nerd stats. What
/// this must never blur is strap versus phone — a card that lets the phone's
/// count read as the wrist's, or the other way round, defeats the whole point
/// of resolving the day per window.
String? stepSensorLabel(Metric m, [AppLocalizations? l]) {
  final used = m.inputsUsed;
  final strap = used.contains('band_pedometer_100hz') ||
      used.contains('band_step_counter');
  final phone = used.contains('phone_pedometer');
  if (used.contains('wearable_pedometer')) {
    return l?.homeStepSensorDevice ?? 'Device';
  }
  if (strap && phone) return l?.homeStepSensorStrapPhone ?? 'Strap + phone';
  if (strap) return l?.homeStepSensorStrap ?? 'Strap';
  if (phone) return l?.homeStepSensorPhone ?? 'Phone';
  return null;
}

/// The inner object of an envelope whose `value` is a MAP, not a number —
/// every cross-day metric is one of these (`regularity.value.sri`,
/// `sleep_coach.need.value.need_sec`). `Metric.parse` reads those as absent,
/// because a map is not a num, so the object has to come out by hand.
Map<String, dynamic>? envValue(Object? raw) {
  if (raw is! Map) return null;
  final v = raw['value'];
  return v is Map ? v.cast<String, dynamic>() : null;
}

/// The night the overnight block in a `getToday()` result actually came from,
/// when that is NOT today's — otherwise null.
///
/// `getToday` holds the last scored night over until today's settles, which is
/// every morning before the first sync and the whole of any gap after one.
/// Readiness, sleep, resting HR, HRV and skin temperature then all describe
/// that night while steps and active energy describe today.
///
/// WHAT THIS IS STILL FOR, now that no screen prints its numbers as today's
/// (see [overnightMetric]): naming WHICH NIGHT, and opening it. A screen that
/// is explicitly about a dated night — Sleep, with a day stepper over it —
/// wants this, because the night it should open is the last one that scored,
/// not a calendar day with no sleep in it. Every screen resolves that night
/// HERE so Home, Readiness, Sleep and Health cannot each answer "which night?"
/// differently.
String? heldOverNightOf(Map<String, dynamic> today) {
  final st = today['status'];
  if (st is! Map) return null;
  return st['showing_prior_overnight'] == true
      ? st['overnight_day']?.toString()
      : null;
}

/// Why today has no overnight figures, or null when it has its own.
///
/// Two absences that are not interchangeable, both read straight off
/// `status.overnight_state`:
///
///   * `building` — today's records HAVE reached the app and the night has not
///     finished being worked out. It resolves on its own and there is nothing
///     to ask anyone to do.
///   * anything else — nothing from last night has arrived. Syncing is the
///     thing that changes it.
///
/// Prose, not a `key:arg` token, so `whyFromNote` passes it through as the
/// sentence it already is.
String? staleOvernightNote(Map<String, dynamic> today, [AppLocalizations? l]) {
  if (heldOverNightOf(today) == null) return null;
  final st = today['status'];
  return (st is Map ? st['overnight_state']?.toString() : null) == 'building'
      ? l?.homeOvernightBuilding ?? 'Last night is still being worked out.'
      : l?.homeOvernightNothingYet ??
          'Nothing from last night has reached the app yet.';
}

/// An overnight envelope, REFUSED when the night behind it is not today's.
///
/// This reverses a decision that was made deliberately and was wrong on a
/// phone. `getToday` serves the last scored night whenever today's has not
/// settled, and the old argument for printing it was that the number is real
/// and the most recent one there is, so naming its night is enough. It is not:
/// a figure in the today slot is read as today's before anything under it is,
/// so a morning the strap was never worn showed last week's sleep as this
/// morning's, and the caption saying otherwise sat below three rings nobody
/// reads past. A stale number is a worse answer than an honest gap.
///
/// So the numbers stop here and the reason travels in their place. The night
/// itself is not lost — [heldOverNightOf] still names it, and the screens that
/// are ABOUT a dated night still open it.
Metric overnightMetric(Map<String, dynamic> today, Object? raw,
    [AppLocalizations? l,
]) {
  final why = staleOvernightNote(today, l);
  return why == null ? metricOf(raw) : Metric(note: why);
}

/// TODAY'S OWN NIGHT while its drain is still arriving (#638), or an empty
/// metric when `getToday` did not send one.
///
/// `getToday` withholds today's overnight block until it settles (#448), which
/// is what keeps a partial night's readiness off this screen. Sleep is a
/// different question: the Sleep tab has always shown that same stored row, so
/// Home was the only surface that said nothing for an hour after waking — or
/// twelve, when the band stopped recording at wake. The repository serves that
/// night's sleep summary on its own key while it is provisional, and nothing on
/// the recovery side reads it, so readiness, HRV and resting HR stay withheld
/// exactly as #578 left them.
Metric provisionalSleepOf(Map<String, dynamic> today) {
  final b = today['sleep_provisional'];
  if (b is! Map || b['provisional'] != true) return Metric.empty;
  return Metric.parse(b['duration_min']);
}

/// A scalar lifted out of an object-valued envelope, wearing that envelope's
/// honesty (tier, confidence, note) so `StatusCard.forMetric` still works on
/// it.
Metric envMetric(Object? raw, num? scalar, {String? unit}) {
  final m = raw is Map ? raw.cast<String, dynamic>() : const <String, dynamic>{};
  final env = Metric.parse({...m, 'value': scalar});
  return scalar == null && env.note == null
      ? Metric(unit: unit, note: m['note']?.toString())
      : Metric(
          value: scalar,
          unit: unit ?? env.unit,
          confidence: env.confidence,
          tier: env.tier,
          inputsUsed: env.inputsUsed,
          note: env.note,
        );
}

/// One stored chart point: `t` is the epoch SECONDS `getChart` stamps on it
/// (local noon of the day the value was derived on), `v` the value.
typedef ChartPoint = ({int t, double v});

/// A `[{t, v}]` point list from `getChart`, timestamps INTACT.
///
/// [seriesOf] drops `t`, and everything downstream then labelled its x axis off
/// the ARRAY INDEX — `'Today'`, `'N days ago'`, weekday letters. `metric_series`
/// stores one row per DERIVED day, not one per calendar day, so after a sync gap
/// the newest stored point is days old and was still being called "Today".
/// Anything that draws a dated axis reads this.
List<ChartPoint> pointsOf(Object? chart) {
  final pts = chart is Map ? chart['points'] : null;
  if (pts is! List) return const [];
  return [
    for (final e in pts)
      if (e is Map && e['v'] is num && e['t'] is num)
        (t: (e['t'] as num).round(), v: (e['v'] as num).toDouble()),
  ];
}

/// The bare values of a point list, for statistics — a mean, a last reading,
/// an [AxisSpec]. NEVER for a painter: a compacted list is the bug, because it
/// lets 22 stored days masquerade as 30 continuous ones.
List<double> valuesOf(List<ChartPoint> pts) => [for (final p in pts) p.v];

/// [pts] laid out DENSE: one slot per calendar day, [days] slots long, ending
/// today. A day `metric_series` has no row for is `null`, which the painter
/// draws as a break rather than joining across.
///
/// This is the shape every chart in this app takes. `metric_series` gets a row
/// only on a day that derives, so the stored list is already compacted: after a
/// four-day sync gap the newest point sat at the right-hand edge under the
/// label "Today", and the line ran straight through the missing week as though
/// it had been measured.
List<double?> denseDays(List<ChartPoint> pts, int days, {DateTime? asOf}) {
  final out = List<double?>.filled(days, null);
  for (final p in pts) {
    final behind = asOf == null
        ? daysBehind(p.t)
        : calendarDaysBetween(
            DateTime.fromMillisecondsSinceEpoch(p.t * 1000), asOf,
          );
    if (behind == null || behind < 0 || behind >= days) continue;
    out[days - 1 - behind] = p.v;
  }
  return out;
}

/// A `[{t, v}]` point list from `getChart` as a plain series.
///
/// Values only — the caller cannot tell WHEN any of them was recorded. Use
/// [pointsOf] for anything that labels, spans or dates the series; this is for
/// sparklines, which claim nothing about time.
List<double> seriesOf(Object? chart) => valuesOf(pointsOf(chart));

/// An x-axis label for a stored point: "Today" when the point really is
/// today's, otherwise "N days ago" counted from the point's OWN date.
///
/// The same vocabulary the axes already spoke. What changed is where N comes
/// from: it used to be the point's position in the array, and `metric_series`
/// holds one row per DERIVED day, so a thirty-point series can span two months
/// and both its edges were labelled as though it spanned thirty days.
String axisDay(int? epochSec, {String? todayWord, String? unitWord}) {
  final behind = daysBehind(epochSec);
  if (behind == null) return '';
  if (todayWord != null || unitWord != null) {
    if (behind <= 0) return todayWord ?? 'Today';
    final w = unitWord ?? 'days';
    final unit = behind == 1 && w.endsWith('s') ? w.substring(0, w.length - 1) : w;
    return '$behind $unit ago';
  }
  final l = lookupAppLocalizations(Locale(LocaleController.displayLanguageCode),
  );
  return behind <= 0 ? l.readinessDetailToday : l.readinessDetailDaysAgo(behind);
}

/// Whole calendar days between a stored point and today, or null when there is
/// no point. Anything above zero means the number drawn is not today's, and a
/// card that presents it as today's has to say so.
int? daysBehind(int? epochSec) {
  if (epochSec == null) return null;
  return calendarDaysBetween(
      DateTime.fromMillisecondsSinceEpoch(epochSec * 1000), pc.clock.now(),
  );
}

/// The withheld-rollup reason inside a `getInsights()` result, or null when the
/// result is real (or simply empty).
Map<String, dynamic>? staleReasonOf(Map<String, dynamic> insights) =>
    insights['stale'] is Map
        ? (insights['stale'] as Map).cast<String, dynamic>()
        : null;

/// The cross-day rollup was WITHHELD: `getInsights` returned the reason it
/// refused instead of the numbers (`LocalRepositoryImpl.crossDayStaleReason`).
///
/// Every screen that reads the rollup renders this rather than quietly showing
/// nothing — "you have no drivers yet" and "we have drivers we will not stand
/// behind" are different states, and the cold-start copy is a wrong answer to
/// the second one.
/// The database could not be opened on this launch and was rebuilt.
///
/// This is the loudest thing this screen can say, and it should be: the old
/// file is parked on disk and only what `salvaged` lists came back. A rebuild
/// the user never hears about is indistinguishable from their data quietly
/// vanishing — which is the one thing a local-first app must never do.
///
/// The counts are stated per table rather than summed. "1,204 rows recovered"
/// reads as reassurance; "nutrition 0" is the sentence that actually tells
/// someone their food log is gone.
///
/// [details] (Your data) keeps the raw table names, the path and the cause for
/// a support report. Home names only what was entered by hand, in plain words.
StatusCard? dbRebuiltCard(DbRebuild? r,
    [AppLocalizations? l, VoidCallback? onShare, bool details = false]) {
  if (r == null) return null;
  final names = <String, String>{
    'journal': l?.dataExportSetJournal ?? 'Journal',
    'food_entry': l?.homeDbRebuiltFood ?? 'Food log',
    'med_dose': l?.dataExportSetMedication ?? 'Medication',
    'lab_result': l?.dataExportSetLabs ?? 'Lab results',
    'strength_set': l?.dataExportSetStrength ?? 'Strength sets',
    'cycle_log': l?.dataExportSetCycle ?? 'Cycle log',
    'sessions': l?.dataExportSetWorkouts ?? 'Workouts',
    'day_result': l?.homeDbRebuiltDays ?? 'Days of results',
  };
  final shown = r.salvaged.entries
      .where((e) => details || names.containsKey(e.key))
      .toList();
  final saved = shown.where((e) => e.value > 0).toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final lost = shown.where((e) => e.value == 0).toList();
  String name(String table) => details ? table : names[table]!;
  final savedList =
      saved.map((e) => '${name(e.key)} ${thousands(e.value)}').join(' · ');
  final lostList = lost.map((e) => name(e.key)).join(' · ');
  // From every table, not just the named ones: band data alone coming back is
  // not "nothing".
  final nothing = !r.salvaged.values.any((v) => v > 0);
  final body = [
    if (nothing)
      l?.homeDbRebuiltNothingRecovered ?? 'Nothing could be read back.'
    else if (saved.isNotEmpty)
      l?.homeDbRebuiltRecovered(savedList) ?? 'Recovered: $savedList.',
    if (lost.isNotEmpty)
      l?.homeDbRebuiltEmpty(lostList) ?? 'Empty: $lostList.',
  ].join(' ');
  final kept = details
      ? '${l?.homeDbRebuiltKept(r.quarantinePath) ?? 'The original file is kept at ${r.quarantinePath} — nothing was deleted.'}'
          '\n\n${r.cause}'
      : l?.homeDbRebuiltKeptHere ??
          'The original file is kept on this phone. Nothing was deleted.';
  return StatusCard(
    l?.homeDbRebuiltTitle ?? 'Your database was rebuilt',
    [
      if (body.isNotEmpty) body,
      kept,
      if (onShare != null)
        l?.homeDbRebuiltShareNote ??
            'Sharing it sends all your health data, unencrypted.',
    ].join('\n\n'),
    fix: onShare == null ? '' : (l?.homeDbRebuiltShare ?? 'Share the old file'),
    onFix: onShare,
    icon: LucideIcons.databaseBackup,
  );
}

/// Hands the quarantined database to the share sheet. It is the user's whole
/// health record, so it only leaves on this tap.
Future<void> shareRebuiltDb(BuildContext c, DbRebuild r) async {
  final messenger = ScaffoldMessenger.of(c);
  final failed = AppLocalizations.of(c)?.activityShareOpenFailed ??
      'Could not open the share sheet.';
  final origin = shareOrigin(c);
  try {
    // Recent writes can still live in the -wal, which was moved with it.
    final wal = '${r.quarantinePath}-wal';
    await Share.shareXFiles(
      [XFile(r.quarantinePath), if (File(wal).existsSync()) XFile(wal)],
      sharePositionOrigin: origin,
    );
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(failed)));
    debugPrint('share failed: $e');
  }
}

/// The bare day during a live workout — missing COMPUTE, not data. A live
/// session holds derivation (`DeriveScheduler.setWorkoutActive`), so nothing
/// lands in `day_result` until it ends: the band keeps recording, the sync
/// keeps landing records, and "Sync the band" is a false answer — the sync
/// completes and changes nothing on this screen. The true remedy is finishing
/// the session, and its bar is pinned right below this card, so the card
/// points there rather than duplicating the door.
StatusCard workoutHoldCard([AppLocalizations? l]) => StatusCard(
      l?.homeWorkoutHoldTitle ?? 'A workout is still running',
      l?.homeWorkoutHoldBody ??
          'Today fills in when you finish the workout.',
      icon: LucideIcons.timer,
    );

StatusCard? staleInsightsCard(
    Map<String, dynamic>? reason, VoidCallback? onSync, [AppLocalizations? l,
]) {
  final s = reason;
  if (s == null) return null;
  final built = s['built_for_day']?.toString();
  return StatusCard(
    l?.homeInsightsRebuildingTitle ?? 'Updating your trends',
    switch (s['kind']) {
      'algo_version' => l?.homeInsightsRebuildingAlgoVersion ??
          'Updating after the latest app update.',
      'stale' => built == null || built.isEmpty
          ? (l?.homeInsightsStaleOverWeek ??
              'Your trends were last updated over a week ago.')
          : (l?.homeInsightsStaleOnDay(prettyDay(built, l)) ??
              'Your trends were last updated on ${prettyDay(built, l)}.'),
      _ => l?.homeInsightsNoVersionStamp ?? 'Your trends are being updated. This takes a minute after a sync.',
    },
    fix: onSync == null ? '' : (l?.homeSyncBand ?? 'Sync your device'),
    icon: LucideIcons.refreshCw,
    onFix: onSync,
  );
}

// ── formatting ──

String? _fmtLang;
NumberFormat? _numFmt;
AppLocalizations? _loc;

/// Both are keyed on the language code, so a language switch still takes effect.
AppLocalizations _locFor(String code) {
  if (_fmtLang != code) {
    _fmtLang = code;
    _numFmt = null;
    _loc = null;
  }
  return _loc ??= lookupAppLocalizations(Locale(code));
}

String hm(num? minutes) {
  if (minutes == null) return '';
  final m = minutes.round();
  final l = _locFor(LocaleController.displayLanguageCode);
  return m < 60
      ? l.supplementMinutesValue('$m')
      : l.supplementHoursMinutesValue(
          '${m ~/ 60}',
          (m % 60).toString().padLeft(2, '0'),
        );
}

/// Binds a run so it cannot wrap internally, in any script. A duration like
/// "2 Std. 34 Min." is one reading; left breakable, a range value such as a
/// sleep stage ("1 Std. 34 Min.-2 Std. 54 Min.") dropped a lone "Min." onto its
/// own line. A word joiner (U+2060) between every character forbids a break at
/// each boundary — including the spaceless ones in CJK units like "分钟", which
/// an ASCII-space guard could not reach (#757). Zero-width, so the text renders
/// unchanged; the dash joining two durations is left un-glued and stays the one
/// place a range may wrap.
String nbsp(String s) => s.runes.map(String.fromCharCode).join('\u2060');

/// "8h" for a whole number of hours, else [hm]: the caption's compact forms.
String _compactHm(num? minutes, AppLocalizations? l) {
  if (minutes == null) return '';
  final value = minutes.round();
  return value % 60 == 0
      ? l?.supplementHoursValue('${value ~/ 60}') ?? '${value ~/ 60}h'
      : hm(value);
}

String thousands(num? v) {
  if (v == null) return '';
  final code = LocaleController.displayLanguageCode;
  _locFor(code);
  return (_numFmt ??= NumberFormat.decimalPattern(code)).format(v.round());
}

/// A metric value at the precision its unit actually carries.
///
/// ONE rule, so the same reading is not `71.6` on the detail screen and `72`
/// on the card that links to it. A tenth of a bpm on a nocturnal minimum — or
/// of a millisecond on beat timing recovered from 1 Hz records — is precision
/// the measurement does not have, and a number printing more digits than it
/// knows reads as a more careful measurement than it is. Unitless scores keep
/// a decimal only while they are small enough for one to mean something.
String metricValue(String unit, num? value) {
  if (value == null) return '';
  final v = value.toDouble();
  switch (unit) {
    case 'min':
      return hm(v);
    case 'steps':
    case 'kcal':
      return thousands(v);
    case 'bpm':
    case 'ms':
    case '%':
      return v.round().toString();
    case 'br/min':
    case '°':
      return displayFixed(v, 1);
  }
  if (v.abs() >= 100) return v.round().toString();
  if (v.abs() >= 10) return displayFixed(v, v == v.roundToDouble() ? 0 : 1);
  return displayFixed(v, 1);
}

/// The unit to print BESIDE [metricValue]'s output, which is empty when the
/// format already carries it: `metricValue('min', 443)` is "7h 23m", and a
/// `min` label next to that reads "7h 23m min".
String unitBeside(String unit) => unit == 'min'
    ? ''
    : localizedText(
        lookupAppLocalizations(Locale(LocaleController.displayLanguageCode)),
        unit,
      );

/// Minute-of-day → "10:40 PM".
///
/// ONE clock format in the app. This used to render 24-hour while Wellness
/// rendered the same field 12-hour, so a target bedtime read `22:40` on Home
/// and `10:40 PM` two screens away. Both now go through the journal layer's
/// [formatMinuteOfDay], which follows the user's 12/24-hour choice
/// (`state/clock_format.dart`).
String clock(num? minOfDay) =>
    minOfDay == null ? '' : formatMinuteOfDay(minOfDay.round());

/// Epoch seconds → "11:08 PM" / "23:08" in the device zone.
/// When a carried wear figure was last computed (#450), as seen from the day
/// on screen ([shownDay], a local label): a clock alone when it fell on that
/// day, otherwise the date too. A past day's carried wear can date from a
/// later day's sync, and "08:00" under that past day would name the wrong one.
String asOfText(num ts, String shownDay, [AppLocalizations? l]) {
  final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(ts.round() * 1000),
  );
  return day == shownDay
      ? clockOfTs(ts)
      : '${prettyDay(day, l)} ${clockOfTs(ts)}';
}

String clockOfTs(num? ts) {
  if (ts == null) return '';
  return formatClockOf(DateTime.fromMillisecondsSinceEpoch(ts.round() * 1000));
}

const _monthsShort = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

/// Abbreviated month for "Thu 4 Sep" date chips.
String monthShortName(int month, AppLocalizations? l) {
  if (l == null) return _monthsShort[month - 1];
  return [
    l.homeMonthJanuaryShort, l.homeMonthFebruaryShort, l.homeMonthMarchShort,
    l.homeMonthAprilShort, l.homeMonthMayShort, l.homeMonthJuneShort,
    l.homeMonthJulyShort, l.homeMonthAugustShort, l.homeMonthSeptemberShort,
    l.homeMonthOctoberShort, l.homeMonthNovemberShort, l.homeMonthDecemberShort,
  ][month - 1];
}

const _weekdaysShort = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

/// Abbreviated weekday for `DateTime.weekday` (1 = Monday), e.g. "Thu 4 Sep"
/// date chips. Reuses the `wellness*` short-day keys — they're already
/// translated everywhere and mean the same three letters here.
String weekdayShortName(int weekday, AppLocalizations? l) {
  if (l == null) return _weekdaysShort[weekday - 1];
  return [
    l.wellnessMon, l.wellnessTue, l.wellnessWed,
    l.wellnessThu, l.wellnessFri, l.wellnessSat, l.wellnessSun,
  ][weekday - 1];
}

/// 'YYYY-MM-DD' → "Saturday, 20 May".
String prettyDay(String? dayId, [AppLocalizations? l]) {
  final d = dayId == null ? null : DateTime.tryParse(dayId);
  if (d == null) return '';
  return localizedDate(
    d,
    l?.localeName ?? LocaleController.displayLanguageCode,
    weekday: true,
  );
}

/// The readiness band. `readiness_glassbox` carries no label of its own, so the
/// banding is ours and lives in one place — this one.
///
/// [tier] is that same banding in a form the native surfaces can read.
/// `WidgetService.push` publishes it as `readiness_tier` (and [label] as
/// `readiness_band`) so the widget, the Watch and Siri paint it in their own
/// palettes instead of each keeping a private copy of the cut-offs. They did,
/// and a 65 rendered green on the phone, orange on the widget and yellow on
/// the wrist. -1 = not scored.
///
/// THE CUT-OFFS ARE THE SCORE'S OWN QUANTILES, NOT ROUND NUMBERS (issue #250).
/// `readinessComposite` is `100 / (1 + exp(-z̄))` with no scale parameter, and
/// z̄ is a weight-renormalised mean of per-input robust z's — each ~N(0,1)
/// against that person's OWN baseline. So the score is a percentile of self
/// whose CENTRE IS 50 BY CONSTRUCTION: a night exactly at personal median
/// scores 50, and the old 40/60/80 bands filed that median night under "Take it
/// easy". Roughly a quarter of all nights fell under "Rest today" and 1.7 %
/// could ever reach "Good to go" — it needed every input ~1.4 SD above median
/// at once. A warning that fires on the typical night is not a warning.
///
/// z̄'s own SD is NOT 1: averaging the disclosed weights (.40/.30/.20/.10,
/// renormalised over present inputs) gives σ ≈ 0.55-0.60 if the inputs were
/// independent, ~0.70 at the positive correlation HRV/RHR/RR actually have.
/// σ ≈ 0.65 is the middle of that, and the cut-offs below are its quantiles:
///
///   score = 100 / (1 + exp(-0.65 · Φ⁻¹(p)))
///     p=.05 → 26   p=.20 → 37   p=.75 → 61
///
/// (`kReadinessRestBelow` / `kReadinessEasyBelow` / `kReadinessGoodFrom` in
/// findings.dart, shared with the push and the log), which lands 5 % of nights
/// on "Rest today", 15 % on "Take it easy", 55 % on "Steady" and 25 % on
/// "Good to go". The median night is now the neutral band,
/// which is the whole point. Under the old cut-offs the same distribution read
/// 27 / 47 / 25 / 2.
///
/// σ is the one soft number here — it is a property of how correlated a given
/// person's four inputs are, and it moves with how many of them are present.
/// Re-derive it from a real `metric_series` readiness distribution when there
/// is one long enough to measure; do not nudge the cut-offs by feel.
({String label, Color color, int tier}) readinessBand(num? v,
    [AppLocalizations? l,
]) {
  if (v == null) {
    return (label: l?.homeReadinessNotScored ?? 'Not scored', color: C.n400, tier: -1,
    );
  }
  if (v >= kReadinessGoodFrom) {
    return (label: l?.homeReadinessGoodToGo ?? 'Good to go', color: C.green, tier: 3,
    );
  }
  if (v >= kReadinessEasyBelow) {
    return (label: l?.homeReadinessSteady ?? 'Steady', color: C.green, tier: 2);
  }
  if (v >= kReadinessRestBelow) {
    return (label: l?.homeReadinessTakeItEasy ?? 'Take it easy', color: C.orange, tier: 1,
    );
  }
  return (label: l?.homeReadinessRestToday ?? 'Rest today', color: C.red, tier: 0,
  );
}

/// Glass-box driver keys are the pipeline's own short names.
const driverLabels = {
  'hrv': 'HRV',
  'rhr': 'Resting heart rate',
  'resp': 'Breathing rate',
  'temp': 'Skin temperature',
};

/// A pipeline key the map does not cover is HUMANISED, never printed raw. The
/// glass-box emits whatever inputs the composite used, so a new one used to
/// surface on Home as `resp_rate_slope`.
String driverLabel(Object? key, [AppLocalizations? l]) {
  final k = key?.toString() ?? '';
  final known = switch (k) {
    'hrv' => l?.homeDriverHrv ?? driverLabels['hrv'],
    'rhr' => l?.homeDriverRhr ?? driverLabels['rhr'],
    'resp' => l?.homeDriverResp ?? driverLabels['resp'],
    'temp' => l?.homeDriverTemp ?? driverLabels['temp'],
    _ => null,
  };
  if (known != null) return known;
  if (k.isEmpty) return '';
  final words = k.replaceAll('_', ' ').trim();
  return words.isEmpty
      ? ''
      : '${words[0].toUpperCase()}${words.substring(1)}';
}

/// The three rings, and what each one does when its metric is not there.
///
/// A ring is a shape that always renders, and this data frequently is not
/// there: readiness exists on 71 % of days and needs four prior nights before
/// it exists at all. So the absent states ARE the design here rather than an
/// error branch bolted onto three pretty circles. Each ring has four:
///
///   * MEASURED — an arc, the number, and what the number is out of.
///   * CALIBRATING — a muted arc at nights-banked over nights-needed, with the
///     count under it. Visibly progress towards a real ring; an arc at zero
///     would read as a bad score, which is the lie this exists to avoid. It is
///     drawn only for a `need_baseline` note, the one absence that IS progress.
///   * MEASURED, UNSCALED — sleep with no computed need behind it. The number
///     is real and the fraction is not known, so the track draws empty and the
///     line under it says there is no target yet. Filling it against the
///     hardcoded 480 would be inventing the user's sleep need.
///   * ABSENT — the track alone, the absence in words where the number goes,
///     and the PIPELINE'S OWN reason on a row under the trio which is also the
///     door into the screen that can say more. Three [StatusCard]s is not a
///     home screen; a ring with nothing in it and no reason is worse than one.
///
/// Every ring opens something: recovery → [ReadinessDetail], strain →
/// [DayStrainDetail], sleep → [SleepDetail].
class RingTrio extends StatelessWidget {
  final HomeData d;

  /// Push the ring's own screen. Null in a gallery, where there is no navigator
  /// worth pushing onto.
  final void Function(HomeRingKind)? onOpen;

  /// No-scores mode (Settings › Vitals only): Resting HR and HRV gauges in
  /// place of the Recovery and Strain scores. Sleep stays.
  final bool noScores;

  /// Sync, for the "nothing from last night" row. Null opens the ring instead.
  final VoidCallback? onSync;

  const RingTrio(
      {super.key,
      required this.d,
      this.onOpen,
      this.noScores = false,
      this.onSync});

  static List<HomeRingKind> _kinds(bool noScores) => noScores
      ? const [HomeRingKind.restingHr, HomeRingKind.hrv, HomeRingKind.sleep]
      : const [HomeRingKind.recovery, HomeRingKind.strain, HomeRingKind.sleep];

  /// Whether ANY of the three has something to draw. When none do, the screen
  /// owes the user one written absence, not three empty circles.
  static bool has(HomeData d, {bool noScores = false}) =>
      _kinds(noScores,
  )
          .any((k) => _ringOf(k, d, null, noScores: noScores).why == null);

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    _RingState ring(HomeRingKind k) {
      // Each ring draws from its own section, so a finished ring never waits
      // for a slower neighbour.
      final rd = Shown.data<HomeData>(c, k) ?? d;
      final value = _ringOf(k, rd, l, noScores: noScores);
      if (!rd.failedRings.contains(k)) return value;
      return _RingState(k, value.label, value.icon, value.color,
          value: '?', why: l?.wellnessLoadFailedTitle ?? 'This could not be read',
      );
    }
    final rings = [for (final k in _kinds(noScores)) ring(k)];
    String? day(HomeRingKind k) => (Shown.data<HomeData>(c, k) ?? d).dayId;
    final info = d;
    final gaps = [for (final k in _kinds(noScores)) _ringOf(k, info, l, noScores: noScores)]
        .where((r) => r.why != null && !info.pendingRings.contains(r.kind) && !info.failedRings.contains(r.kind)).toList();
    // One row per reason: rings missing for the same thing say it once.
    final byWhy = <String, List<_RingState>>{};
    for (final r in gaps) {
      (byWhy[r.why!] ??= []).add(r);
    }
    final nothingYet = l?.homeOvernightNothingYet ??
        'Nothing from last night has reached the app yet.';
    // THERE IS NO "THESE TWO ARE FROM SATURDAY" LINE ANY MORE, and there is
    // nothing left for one to explain. Recovery and sleep used to be served
    // from the last scored night whenever today's had not settled, and this
    // card carried one sentence naming that night. Read on a phone, the
    // sentence lost: a number inside a ring is today's, and a caption under
    // three rings does not undo it. The loader refuses the older night now
    // ([overnightMetric]), so a ring with no night behind it is a gap row with
    // the reason in it, in the same place every other absence on this screen
    // goes.

    // THE CARD'S BOTTOM SLOT: up to two info rows in one style, and nothing at
    // all (no reserved band) when there is nothing to say. The most useful two
    // win, in this order: why a ring is low, what changed the recovery number,
    // then an absent ring's reason.
    final rows = Shown.waiting(c, HomeSection.core) ? <Widget>[] : <Widget>[
      // #638: the sleep ring is showing today's own night while its drain is
      // still arriving. The number is greyed, and this says so in words — the
      // same words the recovery ring uses for the same wait (#578). FIRST,
      // because it explains a figure rather than commenting on one, and the
      // slot holds two rows.
      if (info.sleepProvisional)
        _HomeNoteRow(
            id: 'provisional:sleep',
            showChevron: onOpen != null,
            title: l?.homeRingSleep ?? 'Sleep',
            // The SAME word the recovery ring is showing for this night. At
            // 03:00 that is "Sleeping…" (the user is still asleep), not
            // "Finishing up" — one night, one sentence (#739).
            // Vitals only has no recovery ring to agree with, and the vitals
            // beside this say "Syncing" for the same wait.
            text: noScores
                ? _nightWord(info, l, noScores: true)
                : (recoveryStateWord(info.recoveryState, l) ??
                    l?.homeRecoveryFinishingUp ??
                    'Finishing up'),
            onTap: _open(c, HomeRingKind.sleep),
        ),
      // No-scores mode shows no score's "why", and no recovery update.
      for (final k in pressingRings(info, noScores: noScores))
        if (!noScores || k == HomeRingKind.sleep)
          _HomeWhyPanel(
              kind: k, data: info, noScores: noScores, onTap: _open(c, k)),
      if (!noScores)
        if (recoveryUpdatedLine(info.readinessUpdate, l) case final note?)
          _HomeUpdateNote(line: note, onTap: _open(c, HomeRingKind.recovery)),
      for (final MapEntry(key: why, value: same) in byWhy.entries)
        _HomeNoteRow(
            id: 'gap:${same.first.kind.name}',
            showChevron: onOpen != null,
            title: same.map((r) => r.label).join(' · '),
            text: presentationText(l, why),
            onTap: (why == nothingYet ? onSync : null) ??
                _open(c, same.first.kind),
        ),
    ];
    final slot = [
      for (final (i, row) in rows.take(2).indexed) ...[
        SizedBox(height: i == 0 ? S.x3 : S.x2),
        row,
      ],
    ];

    return Surface(
      elevation: 2,
      child: Column(children: [
        // Rows replace columns by locale, text scale and width only, never by
        // the day's data: an empty card and a loaded one are the same layout.
        if (bigText(c))
          // Past ~1.3x a 100 pt column cannot hold the word "Recovery" on one
          // line and there is nowhere for it to wrap to. The ring keeps its
          // size and the type gets the width instead.
          for (var i = 0; i < rings.length; i++) ...[
            if (i > 0) const SizedBox(height: S.x2),
            _RingRow(rings[i],
                day: day(rings[i].kind), onTap: _open(c, rings[i].kind)),
          ]
        else
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < rings.length; i++) ...[
                if (i > 0) const SizedBox(width: S.x3),
                Expanded(
                    child: _RingColumn(rings[i],
                        day: day(rings[i].kind),
                        onTap: _open(c, rings[i].kind)),
                  ),
              ],
            ],
          ),
        Column(children: slot),
      ],
      ),
    );
  }

  VoidCallback? _open(BuildContext c, HomeRingKind k) {
    final f = onOpen;
    return Shown.waiting(c, k) ||
            d.failedRings.contains(k) || f == null
        ? null : () => f(k);
  }
}

class _HomeWhyPanel extends StatelessWidget {
  final HomeRingKind kind;
  final HomeData data;
  final VoidCallback? onTap;

  /// Vitals only: sleep is read against your average, not a need.
  final bool noScores;
  const _HomeWhyPanel(
      {required this.kind,
      required this.data,
      this.onTap,
      this.noScores = false,
  });

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final state = _ringOf(kind, data, l, noScores: noScores);
    final title = switch (kind) {
      HomeRingKind.recovery => l?.homeWhyRecoveryTitle ?? 'Recovery is low',
      HomeRingKind.sleep => noScores
          ? (l?.homeWhySleepShortTitle ?? 'Shorter than your average')
          : (l?.homeWhySleepTitle ?? 'Sleep is short of need'),
      HomeRingKind.strain => l?.homeWhyStrainTitle ?? 'Strain is above target',
      // Never pressing (see pressingRings): nothing to explain.
      HomeRingKind.restingHr || HomeRingKind.hrv => '',
    };
    final body = switch (kind) {
      HomeRingKind.recovery => _recoveryWhy(data, l),
      HomeRingKind.sleep =>
        noScores ? _sleepShortWhy(data, l) : _sleepWhy(data, l),
      HomeRingKind.strain => _strainWhy(data, l),
      HomeRingKind.restingHr || HomeRingKind.hrv => '',
    };
    // One tappable node (Pressable merges the texts): the title names the
    // ring, the body gives the reason, each announced once.
    return _HomeWhyRow(
        id: kind.name,
        title: title,
        body: body,
        color: state.color,
        icon: state.icon,
        onTap: onTap,
    );
  }
}

class _HomeWhyRow extends StatelessWidget {
  final String id, title, body;
  final Color color;
  final IconData icon;
  final VoidCallback? onTap;
  const _HomeWhyRow(
      {required this.id,
      required this.title,
      required this.body,
      required this.color,
      required this.icon,
      this.onTap,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return _HomeInsetRow(
        key: ValueKey('home-why:$id'),
        onTap: onTap,
        child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
          Container(
              key: ValueKey('home-why-icon:$id'),
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                  color: p.on(color).withValues(alpha: .14),
                  shape: BoxShape.circle,
            ),
              child: Icon(icon, size: 17, color: p.on(color)),
          ),
          const SizedBox(width: S.x2),
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                Text(title,
                    key: ValueKey('home-why-title:$id'),
                    maxLines: bigText(c) ? null : 2,
                    overflow: TextOverflow.ellipsis,
                    style: F.body
                        .copyWith(fontWeight: FontWeight.w600, color: p.ink,
                  ),
                ),
                const SizedBox(height: 2),
                Text(body,
                    key: ValueKey('home-why-body:$id'),
                    maxLines: bigText(c) ? null : 2,
                    overflow: TextOverflow.ellipsis,
                    style: F.cap.copyWith(color: p.ink2),
                ),
              ],
            ),
          ),
          const SizedBox(width: S.x1),
          Icon(LucideIcons.chevronRight, size: 17, color: p.ink3),
        ],
      ),
    );
  }
}

/// The recovery ring is the composite score. The only driver list on hand,
/// `readiness_glassbox.drivers`, belongs to a different (percentile) score and
/// can come from a rollup up to seven days old, so blaming it for THIS ring on
/// THIS night would be a guess. Nothing in the composite names its own drivers,
/// so the reason is the plain score.
String _recoveryWhy(HomeData d, AppLocalizations? l) {
  final v = (d.readiness.value ?? 0).round();
  return l?.homeWhyRecoveryPlain(v) ?? 'Recovery $v of 100';
}

String _strainWhy(HomeData d, AppLocalizations? l) {
  String n(num v) => v == v.round() ? '${v.round()}' : displayFixed(v, 1);
  final t = d.strainTarget;
  final low = t?['low'], high = t?['high'];
  final range =
      low is num && high is num ? '${n(low)}–${n(high)}' : n(high as num);
  final s = displayFixed(d.strain.value ?? 0, 1);
  return l?.homeWhyStrainBody(s, range) ??
      'Strain $s, above today’s target of $range.';
}

String _sleepWhy(HomeData d, AppLocalizations? l) {
  final asleep = d.sleepMin.value, need = d.sleepNeedMin.value;
  if (asleep == null || need == null) {
    return l?.homeWhySleepBody ?? 'Your scored sleep was below your need.';
  }
  final gap = (need - asleep).clamp(0, need);
  return l?.homeWhySleepDetail(hm(asleep), hm(gap), hm(need)) ??
      '${hm(asleep)} asleep, ${hm(gap)} under your ${hm(need)} need.';
}

/// Vitals only's sleep row: the night against your average time asleep.
String _sleepShortWhy(HomeData d, AppLocalizations? l) {
  final asleep = d.sleepMin.value, avg = d.sleepAvgMin;
  if (asleep == null || avg == null) return '';
  final gap = (avg - asleep).clamp(0, avg);
  return l?.homeWhySleepShortBody(hm(asleep), hm(gap), hm(avg)) ??
      '${hm(asleep)} asleep, ${hm(gap)} under your ${hm(avg)} average.';
}

/// An absent ring's reason in the pressing rows' style: a neutral icon, [title]
/// over [text], and a chevron when it opens something.
class _HomeNoteRow extends StatelessWidget {
  final String id, text;
  final String? title;
  final VoidCallback? onTap;
  final bool showChevron;
  const _HomeNoteRow(
      {required this.id, required this.text, this.title, this.onTap, this.showChevron = false,
  });
  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return _HomeInsetRow(
        key: ValueKey('home-note:$id'),
        onTap: onTap,
        child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
          Container(
              key: ValueKey('home-note-icon:$id'),
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                  color: p.ink3.withValues(alpha: .16),
                  shape: BoxShape.circle,
            ),
              child: Icon(LucideIcons.info, size: 17, color: p.ink2),
          ),
          const SizedBox(width: S.x2),
          Expanded(
              child: title == null
                  ? Text(text,
                      style: F.body
                          .copyWith(color: p.ink, fontWeight: FontWeight.w600,
                    ),
                      maxLines: bigText(c) ? null : 3,
                      overflow: TextOverflow.ellipsis,
                  )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                          Text(title!,
                              style: F.body.copyWith(
                                  color: p.ink, fontWeight: FontWeight.w600,
                        ),
                      ),
                          const SizedBox(height: 2),
                          Text(text,
                              style: F.cap.copyWith(color: p.ink2),
                              maxLines: bigText(c) ? null : 2,
                              overflow: TextOverflow.ellipsis,
                      ),
                        ],
                  ),
          ),
          if (onTap != null || showChevron)
            Icon(LucideIcons.chevronRight, size: 17, color: p.ink3),
        ],
      ),
    );
  }
}

/// The recovery update note as a neutral row in the pressing style.
class _HomeUpdateNote extends StatelessWidget {
  final String line;
  final VoidCallback? onTap;
  const _HomeUpdateNote({required this.line, this.onTap});
  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return _HomeInsetRow(
        key: const ValueKey('home-update-note'),
        onTap: onTap,
        child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
          Container(
              key: const ValueKey('home-update-note-icon'),
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                  color: p.ink3.withValues(alpha: .16),
                  shape: BoxShape.circle,
            ),
              child: Icon(LucideIcons.refreshCw, size: 17, color: p.ink2),
          ),
          const SizedBox(width: S.x2),
          Expanded(
              child: Text(line,
                  style:
                      F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600),
                  maxLines: bigText(c) ? null : 2,
                  overflow: TextOverflow.ellipsis,
            ),
          ),
          Icon(LucideIcons.chevronRight, size: 17, color: p.ink3),
        ],
      ),
    );
  }
}

class _HomeInsetRow extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  const _HomeInsetRow({super.key, required this.child, this.onTap});
  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final panel = Container(
        padding: const EdgeInsets.fromLTRB(12, 12, 10, 12),
        decoration: BoxDecoration(color: p.card2, borderRadius: R.rMd),
        child: child,
    );
    return onTap == null ? panel : Pressable(onTap: onTap, child: panel);
  }
}

String _fixed1OrEmpty(Object? v) => v is num ? displayFixed(v, 1) : '';

/// "Strain target met", with the range it was when the plan has one.
@visibleForTesting
String strainMetTitle(AppLocalizations? l, Map<String, dynamic> target) {
  final low = _fixed1OrEmpty(target['low']), high = _fixed1OrEmpty(target['high']);
  return low.isEmpty || high.isEmpty
      ? (l?.homeStrainTargetMet ?? 'Strain target met')
      : (l?.homeStrainTargetMetRange(low, high) ??
          'Strain target met ($low–$high)');
}

/// The day's strain target as fractions of the 0–21 ring, or null when there
/// is none to draw (no plan). The zone needs both of its ends.
({double at, double? low, double? high})? _strainAim(Map<String, dynamic>? t) {
  final at = t?['value'];
  if (at is! num || !at.isFinite) return null;
  double? lap(Object? v) =>
      v is num && v.isFinite ? (v / 21).clamp(0.0, 1.0) : null;
  final low = lap(t!['low']), high = lap(t['high']);
  final zone = low != null && high != null && low < high;
  return (at: lap(at)!, low: zone ? low : null, high: zone ? high : null);
}

/// "Updated 8:12 · 2 → 28" off a `todayHeadlineOf` `recovery_update`, or null.
String? recoveryUpdatedLine(Object? update, AppLocalizations? l) {
  if (update case {
    'from': final int from,
    'to': final int to,
    'at': final int at,
  }) {
    final time = formatClockOf(DateTime.fromMillisecondsSinceEpoch(at));
    return l?.homeRecoveryUpdated(time, from, to) ??
        'Updated $time · $from → $to';
  }
  return null;
}

/// The word for the two states a night passes through before it is final:
/// still asleep, then finishing up. Null once the state is final, so each
/// caller falls through to whatever it says itself.
///
/// ONE mapping for both rings on the card: the sleep note and the recovery ring
/// describe the SAME night, so they must not say two different things about it
/// at 03:00 (#739). `night_in_progress` also covers the issue's 08:40 case,
/// because a wake the edge has not run 30 min past is not a confirmed wake.
String? recoveryStateWord(Object? state, AppLocalizations? l) =>
    switch (state) {
      'night_in_progress' => l?.homeRecoverySleeping ?? 'Sleeping…',
      'provisional' => l?.homeRecoveryFinishingUp ?? 'Finishing up',
      _ => null,
    };

/// The word a provisional vital wears: the night's own state, the same one
/// the sleep note and recovery ring use (#739), "Finishing up" if unknown.
///
/// Vitals only ([noScores]): a vital only stays grey while its wake is
/// unconfirmed, and `night_in_progress` means the DATA has not caught up, not
/// that the user is asleep (they are often up, phone in hand), so it says
/// "Syncing". Scores mode keeps the recovery ring's own word, so one card
/// does not say two things about one night.
String _nightWord(HomeData d, AppLocalizations? l, {bool noScores = false}) =>
    noScores && d.recoveryState == 'night_in_progress'
        ? (l?.devicesSyncing ?? 'Syncing')
        : (recoveryStateWord(d.recoveryState, l) ??
            l?.homeRecoveryFinishingUp ??
            'Finishing up');

/// The short line every screen showing today's recovery puts beside it when
/// it is not simply final: still asleep, finishing up, or changed since shown.
/// Read off one `todayHeadlineOf` result so Home, Readiness and Health agree.
String? recoveryStateLine(Map<String, dynamic> head, AppLocalizations? l) =>
    recoveryStateWord(head['recovery_state'], l) ??
    recoveryUpdatedLine(head['recovery_update'], l);

/// Which ring. The three the app can stand behind on a home screen: what the
/// night gave back, what the day has cost, and what the night was made of.
enum HomeRingKind { recovery, strain, sleep, restingHr, hrv }

/// The (at most two) rings the Home card should explain, most pressing first:
/// recovery under 37, sleep under 85% of need, strain above the top of today's
/// target range. A value that is absent, provisional or still being scored is
/// never pressing (never fabricate).
///
/// [noScores] (Vitals only) reads sleep against your average time asleep in
/// place of the need, on the same cut-offs, and never ranks the scores.
List<HomeRingKind> pressingRings(HomeData d, {bool noScores = false}) {
  final ranked = <(HomeRingKind, int)>[];
  final recovery = d.readiness.value;
  if (!noScores &&
      recovery != null &&
      d.recoveryState != 'provisional' &&
      d.recoveryState != 'night_in_progress') {
    if (recovery < 26) {
      ranked.add((HomeRingKind.recovery, 3));
    } else if (recovery <= 36) {
      ranked.add((HomeRingKind.recovery, 2));
    }
  }
  final sleep = d.sleepMin.value;
  final need = noScores ? d.sleepAvgMin : d.sleepNeedMin.value;
  // A figure that can still move is not something to press on: the provisional
  // recovery is skipped for the same reason (#578, #638).
  if (!d.sleepProvisional &&
      sleep != null &&
      need != null &&
      need > 0 &&
      sleep / need < .85) {
    ranked.add((HomeRingKind.sleep, sleep / need < .70 ? 3 : 2));
  }
  final strain = d.strain.value;
  final high = d.strainTarget?['high'];
  if (!noScores && strain != null && high is num && strain > high) {
    ranked.add((HomeRingKind.strain, 1));
  }
  const order = {
    HomeRingKind.recovery: 0,
    HomeRingKind.sleep: 1,
    HomeRingKind.strain: 2,
  };
  ranked.sort((a, b) => b.$2.compareTo(a.$2) != 0
      ? b.$2.compareTo(a.$2)
      : order[a.$1]!.compareTo(order[b.$1]!),
  );
  return [for (final item in ranked.take(2)) item.$1];
}

/// One ring's resolved state — the only place a metric becomes a shape.
class _RingState {
  final HomeRingKind kind;
  final String label, value, sub;

  /// Shorter wordings of [sub], widest first, that keep its meaning (the
  /// default-target qualifier). The caption tries
  /// [sub], then each of these, and takes the first that fits.
  final List<String> alts;
  final IconData icon;
  final Color color;

  /// What to sweep, 0…1 — null when there is nothing honest to sweep.
  final double? frac;

  /// The arc is calibration progress, not the metric, and is drawn muted.
  final bool calibrating;

  /// Nights banked / nights needed, set only while [calibrating] — the
  /// dashed ring divides itself into exactly [need] beads and fills [have]
  /// of them, rather than approximating that count from [frac].
  final int? have, need;

  /// The absence's reason, as the pipeline gave it. Non-null only when the
  /// ring is [absent].
  final String? why;

  /// The sleep ring's arcs when a night is scored: stage arcs, or one solid
  /// arc. Null for every other ring and state.
  final List<SleepArc>? arcs;

  /// The strain ring's target as fractions of the lap ([_strainAim]). Null for
  /// every other ring, and on a day with no plan.
  final ({double at, double? low, double? high})? aim;

  const _RingState(
    this.kind,
    this.label,
    this.icon,
    this.color, {
    required this.value,
    this.sub = '',
    this.alts = const [],
    this.frac,
    this.calibrating = false,
    this.have,
    this.need,
    this.why,
    this.provisional = false,
    this.arcs,
    this.z,
    this.twoSided = true,
    this.reading = false,
    this.range,
    this.aim,
  });

  /// The usual range's limits as drawn on the gauge, e.g. ('51', '57').
  final (String, String)? range;

  /// [value] is a real reading even though the ring is calibrating (a
  /// no-scores ring before its baseline is ready): drawn as a number, like
  /// every other measured value, not as a word.
  final bool reading;

  /// Where today sits against the usual range (see [usualZ]): set only for a
  /// measured no-scores gauge, which [_Dial] then draws as [BaselineGauge].
  final double? z;

  /// The gauge turns red on both sides (HRV), or only above (resting HR).
  final bool twoSided;

  /// A number that may still move (the night is still draining), drawn grey.
  final bool provisional;

  /// A number the ring is actually reporting. Calibration is progress, not a
  /// reading, so it is not one.
  bool get measured => why == null && !calibrating;

  Color arc(P p) => calibrating || provisional ? p.ink3 : p.mark(color);
  Color ink(P p) => measured && !provisional ? p.on(color) : p.ink3;

  RingTarget? target(P p) => switch (aim) {
        final a? => RingTarget.of(p, a.at, low: a.low, high: a.high),
        null => null,
      };

  String get spoken => [
        label,
        measured ? value : value.toLowerCase(),
        if (sub.isNotEmpty) sub,
        ?why,
      ].join('. ');
}

/// [noScores] (Vitals only) measures the sleep ring against your average time
/// asleep instead of a need.
_RingState _ringOf(HomeRingKind k, HomeData d, AppLocalizations? l,
    {bool noScores = false,
}) {
  switch (k) {
    case HomeRingKind.recovery:
      final v = d.readiness.value;
      final band = readinessBand(v, l);
      if (d.recoveryState == 'night_in_progress') {
        return _RingState(k, l?.homeRingRecovery ?? 'Recovery',
            LucideIcons.batteryCharging, C.green,
            value: l?.homeRecoverySleeping ?? 'Sleeping…',
            why: l?.homeRecoveryAfterWake ??
                'Recovery is scored after you wake.',
        );
      }
      if (d.recoveryState == 'provisional' && v != null) {
        return _RingState(k, l?.homeRingRecovery ?? 'Recovery',
            LucideIcons.batteryCharging, band.color,
            value: '${v.round()}',
            sub: l?.homeRecoveryFinishingUp ?? 'Finishing up',
            // Recovery is a bounded 0-100 score: out of range is bad data,
            // not overflow, so it never spirals.
            frac: (v / 100).clamp(0.0, 1.0),
            provisional: true,
        );
      }
      return v == null
          ? _gap(k, l?.homeRingRecovery ?? 'Recovery', LucideIcons.batteryCharging,
              C.green, d.readiness, l?.homeReadinessNotScored ?? 'Not scored', l,
              // The same shortfall sentence the Readiness detail screen's
              // banner shows, off the SAME stored diagnostic — _gap's own
              // whyFromNote(m.note) doesn't recognise the need_inputs:
              // convention this composite uses (only need_baseline:), so
              // without this it fell through to the generic "nothing
              // recorded says why" even with a real, known reason on hand.
              // metricName: 'recovery' — this ring is labelled "Recovery",
              // not "Readiness", and the sentence should say what the ring
              // itself says. The second translator covers the z-cap absence
              // shape readinessInputShortfallNote alone doesn't (PR #510).
              fallbackWhy: readinessInputShortfallNote(d.absentDiag,
                      metricName: 'recovery',
                  ) ??
                  readinessUnstableBaselineNote(
                      d.absentDiag?['note']?.toString(),
                      metricName: 'recovery',
                  ) ??
                  '',
            )
          : _RingState(k, l?.homeRingRecovery ?? 'Recovery',
              LucideIcons.batteryCharging, band.color,
              value: '${v.round()}', sub: band.label, frac: (v / 100).clamp(0.0, 1.0),
            );
    case HomeRingKind.strain:
      final v = d.strain.value;
      // 0–21 is the scale's own ceiling, not a target invented here.
      return v == null
          ? _gap(k, l?.homeRingStrain ?? 'Strain', LucideIcons.zap, C.purple,
              d.strain, l?.homeRingNoStrain ?? 'No strain', l, unit: 'days',
              // The plan row names the target before there is a reading.
              aim: _strainAim(d.strainTarget),
            )
          : _RingState(k, l?.homeRingStrain ?? 'Strain', LucideIcons.zap, C.purple,
              value: displayFixed(v, 1), sub: l?.homeStrainOf21 ?? 'of 21',
              // Bounded 0-21 scale: out of range is bad data, not overflow.
              frac: (v / 21).clamp(0.0, 1.0),
              aim: _strainAim(d.strainTarget),
              );
    case HomeRingKind.sleep:
      final label = l?.homeRingSleep ?? 'Sleep';
      final v = d.sleepMin.value;
      if (v == null) {
        return _gap(k, label, LucideIcons.moon, C.blue, d.sleepMin,
            l?.homeRingNoSleep ?? 'No sleep', l,
            fallbackWhy: l?.homeSleepGapFallback ??
                'No night long enough to score was recorded.',
        );
      }
      if (noScores) return _sleepVsAverage(k, label, v, d, l);
      final m = sleepRingModel(
        durationMin: v,
        stages: d.sleepStages,
        needMin: d.sleepNeedMin.value,
      );
      final target = hm(m.targetMin);
      return _RingState(k, label, LucideIcons.moon, C.blue,
          value: hm(m.asleepMin),
          // The target is the learned need, or the 8 h default — and the
          // default says so. It is never passed off as this user's need.
          sub: m.targetIsDefault
              ? (l?.homeSleepPctOfDefault(m.pct, target) ??
                  '${m.pct}% of $target (default)')
              : (l?.homeSleepPctOf(m.pct, target) ?? '${m.pct}% of $target'),
          alts: m.targetIsDefault
              ? [
                  l?.homeSleepPctDefaultCompact(
                          m.pct, _compactHm(m.targetMin, l),
                    ) ??
                      '${m.pct}% of ${_compactHm(m.targetMin, l)} · default target',
                  l?.homeSleepPctDefaultTight(
                          m.pct, _compactHm(m.targetMin, l),
                    ) ??
                      '${m.pct}% of default ${_compactHm(m.targetMin, l)}',
                ]
              : [
                  l?.homeSleepPctCompact(m.pct, _compactHm(m.targetMin, l)) ??
                      '${m.pct}% of ${_compactHm(m.targetMin, l)}',
                ],
          frac: m.sweep,
          arcs: m.arcs,
          // Today's own night while the drain is still arriving: a real figure
          // that can still move, drawn greyed like the provisional recovery.
          provisional: d.sleepProvisional,
      );
    case HomeRingKind.restingHr:
      return _gaugeRing(k, l?.homeRingRestingHr ?? 'Resting HR',
          LucideIcons.heart, C.red, d.rhr, d.baselines?['resting_hr'], 'bpm', l,
          twoSided: false,
          readFailed: d.baselinesFailed,
          provisional:
              d.rhrProvisional ? _nightWord(d, l, noScores: noScores) : null,
      );
    case HomeRingKind.hrv:
      return _gaugeRing(k, l?.healthRowHrv ?? 'HRV', LucideIcons.activity,
          C.green, d.hrv, d.baselines?['hrv'], 'ms', l,
          readFailed: d.baselinesFailed,
          provisional:
              d.hrvProvisional ? _nightWord(d, l, noScores: noScores) : null,
      );
  }
}

/// Vitals only's sleep ring: the night against your average time asleep (a
/// full lap is an average night), never a need. Under [kUsualMinDays] nights
/// there is no average yet: the duration shows on the dashed calibrating ring,
/// as the resting HR and HRV rings beside it do.
_RingState _sleepVsAverage(HomeRingKind k, String label, num asleep, HomeData d,
    AppLocalizations? l,
) {
  final avg = d.sleepAvgMin;
  if (d.sleepAvgFailed) {
    // The nights could not be read: the reading is real, the count is not 0.
    return _RingState(k, label, LucideIcons.moon, C.blue,
        value: hm(asleep),
        sub: l?.homeComparisonUnavailable ?? 'Comparison unavailable',
        reading: true,
        provisional: d.sleepProvisional,
    );
  }
  if (avg == null || avg <= 0) {
    final have = d.sleepAvgNights.clamp(0, kUsualMinDays);
    final nights = l?.homeCalibratingNights(have, kUsualMinDays) ??
        '$have of $kUsualMinDays nights';
    return _RingState(k, label, LucideIcons.moon, C.blue,
        value: hm(asleep),
        sub: '${l?.homeCalibrating ?? 'Learning your usual'} · $nights',
        alts: [nights],
        reading: true,
        frac: have / kUsualMinDays,
        calibrating: true,
        have: have,
        need: kUsualMinDays,
        provisional: d.sleepProvisional,
    );
  }
  final m = sleepRingVsAverage(
      durationMin: asleep, stages: d.sleepStages, averageMin: avg,
  );
  return _RingState(k, label, LucideIcons.moon, C.blue,
      value: hm(m.asleepMin),
      sub: l?.homeSleepPctOfAverage(m.pct, hm(m.targetMin)) ??
          '${m.pct}% of your ${hm(m.targetMin)} average',
      alts: [
        l?.homeSleepPctOfAverageCompact(m.pct, _compactHm(m.targetMin, l)) ??
            '${m.pct}% of ${_compactHm(m.targetMin, l)} avg',
      ],
      frac: m.sweep,
      arcs: m.arcs,
      provisional: d.sleepProvisional,
  );
}

/// A no-scores ring: today against your own usual range. No value is the usual
/// gap; no full baseline yet is the calibrating ring; otherwise a gauge.
_RingState _gaugeRing(HomeRingKind k, String label, IconData icon, Color color,
    Metric m, Object? block, String unit, AppLocalizations? l,
    {bool twoSided = true, bool readFailed = false, String? provisional,
}) {
  final v = m.value;
  if (v == null && readFailed && k == HomeRingKind.hrv) {
    // HRV is read off the same failed bundle: unknown, not absent.
    return _RingState(k, label, icon, color,
        value: '—',
        sub: l?.homeComparisonUnavailable ?? 'Comparison unavailable',
    );
  }
  if (v == null) {
    return _gap(k, label, icon, color, m,
        l?.healthNoMetric(nounInSentence(l, label)) ?? 'No $label', l,
    );
  }
  final z = usualZ(v, block);
  if (z == null && readFailed) {
    return _RingState(k, label, icon, color,
        value: '${v.round()} $unit',
        sub: provisional ??
            l?.homeComparisonUnavailable ??
            'Comparison unavailable',
        reading: true,
        provisional: provisional != null,
    );
  }
  if (z == null) {
    // The reading is real; only the comparison is still being learned. So the
    // number shows, and the dashed ring and caption say how far along it is.
    final have = baselineNights(block).clamp(0, kUsualMinDays);
    final nights = l?.homeCalibratingNights(have, kUsualMinDays) ??
        '$have of $kUsualMinDays nights';
    return _RingState(k, label, icon, color,
        value: '${v.round()} $unit',
        sub: provisional ??
            '${l?.homeCalibrating ?? 'Learning your usual'} · $nights',
        alts: provisional == null ? [nights] : const [],
        reading: true,
        frac: have / kUsualMinDays,
        calibrating: true,
        have: have,
        need: kUsualMinDays,
        provisional: provisional != null,
    );
  }
  // The same band Health's usual-range charts draw, so the numbers agree.
  final band = UsualRange.fromBaseline(block);
  return _RingState(k, label, icon, color,
      range: band == null
          ? null
          : ('${band.lo.round()}', '${band.hi.round()}'),
      value: '${v.round()} $unit',
      // Still settling: the night's own word, not a verdict on a number
      // that can still move.
      sub: provisional ??
          usualWord(
              l, z < -1 ? Side.below : (z > 1 ? Side.above : Side.inside)),
      z: z,
      twoSided: twoSided,
      provisional: provisional != null,
  );
}

/// The absent half: calibrating when the note says the gate is a baseline
/// still filling, otherwise the absence and its reason.
_RingState _gap(HomeRingKind k, String label, IconData icon, Color color,
    Metric m, String word, AppLocalizations? l,
    {String unit = 'nights', String fallbackWhy = '',
    ({double at, double? low, double? high})? aim,
}) {
  final counts = baselineCountsFromNote(m.note);
  if (counts != null) {
    return _RingState(k, label, icon, color,
        value: l?.homeCalibrating ?? 'Learning your usual',
        sub: unit == 'days'
            ? (l?.homeCalibratingDays(counts.have, counts.need) ??
                '${counts.have} of ${counts.need} days')
            : (l?.homeCalibratingNights(counts.have, counts.need) ??
                '${counts.have} of ${counts.need} nights'),
        frac: (counts.have / counts.need).clamp(0.0, 1.0),
        calibrating: true,
        have: counts.have,
        need: counts.need,
    );
  }
  return _RingState(k, label, icon, color,
      value: word,
      // THE PIPELINE'S REASON FIRST. A sentence written here by someone who
      // never saw the day is the fallback, and where there is neither the ring
      // says it does not know rather than guessing a cause.
      why: whyFromNote(m.note, unit: unit) ??
          (fallbackWhy.isNotEmpty
              ? fallbackWhy
              : (l?.homeGapNoReason ?? 'No reason recorded.')),
      // Not on the calibrating ring above: its dashes count days, not strain.
      aim: aim,
  );
}

/// The scored night split by stage, in the hypnogram's own colours — or null
/// when the night is one solid arc (stage totals absent) or not a night.
List<RingArc>? _stageArcs(_RingState r, P p) {
  final arcs = r.arcs;
  if (arcs == null || arcs.every((a) => a.kind == SleepArcKind.solid)) {
    return null;
  }
  final cols = Hypnogram.cols(p);
  return [
    for (final a in arcs)
      RingArc(
          // A provisional night is a figure that can still move, so its stage
          // arcs wear the same muted ink as the solid provisional arc and as
          // the recovery ring in the same state. The FRACTIONS are the night's
          // own and stay put: only the colour says "not settled yet".
          r.provisional
              ? p.ink3
              : cols[switch (a.kind) {
                  SleepArcKind.deep => SleepStage.deep,
                  SleepArcKind.rem => SleepStage.rem,
                  SleepArcKind.light => SleepStage.light,
                  _ => SleepStage.awake,
                }]!,
          a.fraction,
      ),
  ];
}

/// The dial itself. An empty [frac] draws the track and nothing else — which is
/// exactly what [Ring] already does with a zero sweep.
class _Dial extends StatefulWidget {
  final _RingState r;
  final double stroke;

  /// The day [r] was read for.
  final String? day;

  /// The section is being read again and [r] is the blank ring.
  final bool waiting;

  const _Dial(this.r,
      {super.key, required this.stroke, this.day, this.waiting = false});

  @override
  State<_Dial> createState() => _DialState();
}

class _DialState extends State<_Dial> {
  /// The sweep of the last reading that showed. Kept while a refresh waits, so
  /// the ring does not empty and fill again when the same value comes back.
  double _to = 0;

  /// Where a new tween starts: empty, or the value reduced motion landed on.
  double _from = 0;

  /// What [_to] is a reading of: its day, and whether there is one at all.
  (String?, bool) _of = (null, false);

  /// The arc moves from what it drew to what is true: from empty the first
  /// time the ring shows a day's value (Home opening, a placeholder resolving,
  /// a step to another day), and from the old value, not from zero, when a
  /// sync changes it. A value that goes away takes its arc with it at once. A
  /// rebuild with the same value does not move; reduced motion lands at once.
  /// The sweep is animated, not `t`: `t` scales up from zero and stops at 1,
  /// so it can draw a ring in but not take one down to a lower value.
  @override
  Widget build(BuildContext c) {
    final r = widget.r;
    // The placeholder outlasts the read. An arc that moved under it would be
    // most of the way there by the time the ring shows.
    final hidden = widget.waiting || PendingContent.covers(c);
    if (!hidden) {
      // Calibrating dashes count nights, not a reading.
      final read = r.calibrating ? null : r.frac;
      final of = (widget.day, read != null);
      // Another day, or no reading on one side: nothing to move from.
      if (of != _of) _from = 0;
      _of = of;
      _to = read ?? 0;
    }
    // No tween here: a zero duration does not stop one that is running.
    if (!Motion.enabled(c)) {
      _from = _to;
      return _paint(c, hidden ? 0 : _to);
    }
    return TweenAnimationBuilder<double>(
      key: ValueKey(_of),
      tween: Tween(begin: _from, end: _to),
      duration: Motion.reveal,
      curve: Curves.easeOutCubic,
      builder: (c, swept, _) => _paint(c, hidden ? 0 : swept),
    );
  }

  Widget _paint(BuildContext c, double swept) {
    final p = P.of(c);
    final r = widget.r, stroke = widget.stroke;
    final stages = r.z == null && !r.calibrating ? _stageArcs(r, p) : null;
    // The stage arcs keep their split while the night's sweep moves. At rest
    // [swept] is exactly the sweep, so they are the night's own fractions.
    final to = r.frac ?? 0, k = to > 0 ? swept / to : 1.0;
    return CustomPaint(
        size: Size.infinite,
        // Calibrating draws as discrete dashes filling in night by night;
        // a finished (or absent-but-not-calibrating) ring draws the
        // continuous arc, solid only once it is an actual measurement.
        painter: r.z != null
            ? BaselineGauge(r.z!,
                twoSided: r.twoSided,
                // The sleep ring's own shading, at its main (Light) arc's
                // lightness, so the three rings read as one set.
                // A reading still settling is drawn grey, as the provisional
                // sleep ring's arcs are.
                good: r.provisional
                    ? p.ink3
                    : Hypnogram.shadeAs(p, C.green, SleepStage.light),
                mid: r.provisional
                    ? p.ink3
                    : Hypnogram.shadeAs(p, C.orange, SleepStage.light),
                bad: r.provisional
                    ? p.ink3
                    : Hypnogram.shadeAs(p, C.red, SleepStage.light),
                dot: p.card,
                stroke: stroke,
                range: r.range,
                labelStyle: F.over.copyWith(color: p.ink3),
                )
            : r.calibrating
            // One dash per night the baseline needs, not a fixed count —
            // "6 of 14" draws as 14 divisions with 6 filled.
            ? DashedRing(r.frac ?? 0, r.arc(p), p.track,
                stroke: stroke, segments: r.need ?? 24,
                )
            : stages != null
            ? StageRing(
                [for (final a in stages) RingArc(a.color, a.fraction * k)],
                p.track,
                stroke: stroke, background: p.card,
                )
            : Ring(swept, r.arc(p), p.track,
                stroke: stroke,
                solid: r.measured,
                background: p.card,
                target: r.target(p),
                ),
      );
  }
}

/// The default: three across, the number under the ring rather than inside it.
/// Inside is where a duration overflows its own circle at the first
/// accessibility step, and nothing about "7h 45m" gets shorter.
class _RingColumn extends StatelessWidget {
  final _RingState r;
  final String? day;
  final VoidCallback? onTap;
  const _RingColumn(this.r, {this.day, this.onTap});

  @override
  Widget build(BuildContext c) => Pressable(
        onTap: onTap,
        semanticLabel: Shown.waiting(c, r.kind) ? r.label : r.spoken,
        child: Column(children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 96),
            child: AspectRatio(
              aspectRatio: 1,
              child: Stack(alignment: Alignment.center, children: [
                Positioned.fill(child: Slow(section: r.kind,
                  memoryId: 'home-ring-${r.kind.name}', child: _Dial(Shown.waiting(c, r.kind)
                    ? _ringOf(r.kind, const HomeData(), AppLocalizations.of(c)) : r,
                    key: ValueKey(r.kind), stroke: 7, day: day,
                    waiting: Shown.waiting(c, r.kind)),
                )),
                Icon(r.icon, size: 20, color: r.ink(P.of(c))),
              ]),
            ),
          ),
          const SizedBox(height: S.x3),
          _RingText(r, align: TextAlign.center),
        ],
    ),
      );
}

/// The accessibility layout: ring left, type in the width it needs.
class _RingRow extends StatelessWidget {
  final _RingState r;
  final String? day;
  final VoidCallback? onTap;
  const _RingRow(this.r, {this.day, this.onTap});

  @override
  Widget build(BuildContext c) => Pressable(
        onTap: onTap,
        semanticLabel: Shown.waiting(c, r.kind) ? r.label : r.spoken,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: S.x2),
          child: Row(children: [
            SizedBox(
              width: 56,
              height: 56,
              child: Stack(alignment: Alignment.center, children: [
                Positioned.fill(child: Slow(section: r.kind,
                  memoryId: 'home-ring-${r.kind.name}', child: _Dial(Shown.waiting(c, r.kind)
                    ? _ringOf(r.kind, const HomeData(), AppLocalizations.of(c)) : r,
                    key: ValueKey(r.kind), stroke: 5, day: day,
                    waiting: Shown.waiting(c, r.kind)),
                )),
                Icon(r.icon, size: 15, color: r.ink(P.of(c))),
              ]),
            ),
            const SizedBox(width: S.x3),
            Expanded(child: _RingText(r, align: TextAlign.start)),
          ],
      ),
        ),
      );
}

/// The caption's render settings, resolved once from the context so the text
/// that is MEASURED and the Text that is BUILT can not disagree: the same
/// DefaultTextStyle merge, bold-text setting, locale, scaler and width basis.
class _CaptionSpec {
  final TextStyle style;
  final TextAlign align;
  final int? maxLines;
  final TextScaler scaler;
  final Locale? locale;
  final ui.TextDirection dir;
  final TextWidthBasis basis;
  final TextHeightBehavior? heightBehavior;

  const _CaptionSpec._(this.style, this.align, this.maxLines, this.scaler,
      this.locale, this.dir, this.basis, this.heightBehavior,
  );

  factory _CaptionSpec.of(BuildContext c, Color color, TextAlign align,
      int? maxLines,
  ) {
    final d = DefaultTextStyle.of(c);
    var st = d.style.merge(F.cap.copyWith(color: color));
    if (MediaQuery.boldTextOf(c)) {
      st = st.merge(const TextStyle(fontWeight: FontWeight.bold));
    }
    return _CaptionSpec._(
        st,
        align,
        maxLines,
        MediaQuery.textScalerOf(c),
        Localizations.maybeLocaleOf(c),
        Directionality.of(c),
        d.textWidthBasis,
        d.textHeightBehavior,
    );
  }

  bool fits(String text, double width) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textAlign: align,
      textDirection: dir,
      textScaler: scaler,
      locale: locale,
      maxLines: maxLines,
      textWidthBasis: basis,
      textHeightBehavior: heightBehavior,
    )..layout(maxWidth: width);
    final ok = !tp.didExceedMaxLines;
    tp.dispose();
    return ok;
  }

  Widget build(String text, {bool bounded = true}) => Figure(text,
      style: style,
      textAlign: align,
      maxLines: bounded ? maxLines : null,
      overflow: TextOverflow.clip,
  );
}

class _RingText extends StatelessWidget {
  final _RingState r;
  final TextAlign align;
  const _RingText(this.r, {required this.align});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final cross = align == TextAlign.center
        ? CrossAxisAlignment.center
        : CrossAxisAlignment.start;
    return Column(crossAxisAlignment: cross, children: [
      // A long name in a narrow column shrinks rather than breaking mid-word.
      FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(r.label.toUpperCase(),
            maxLines: 1, style: F.over.copyWith(color: p.ink3)),
      ),
        Slow(section: r.kind, child: Column(crossAxisAlignment: cross, children: [
        const SizedBox(height: S.x1),
        // Absent reads as words, never as a dash and never as a zero, so it
        // takes the sentence weight rather than the numeral one.
        Figure(
          presentationText(AppLocalizations.of(c), r.value),
          style: r.measured || r.reading
              ? F.n24.copyWith(color: r.provisional ? p.ink3 : p.ink)
              : F.body.copyWith(color: p.ink2),
          textAlign: align,
        ),
        // No reserved caption lines: an empty caption takes no space, so the
        // card has no blank band under the rings.
        if (r.sub.isNotEmpty) const SizedBox(height: 2),
        if (r.sub.isNotEmpty)
          LayoutBuilder(builder: (c, box) {
                  final l = AppLocalizations.of(c);
                  // The three-line bound is the centred column's; the big-text
                  // row has the width it needs and wraps without a limit.
                  final spec = _CaptionSpec.of(c, p.ink3, align,
                      align == TextAlign.center ? 3 : null,
                    );
                  final forms = [
                    presentationText(l, r.sub),
                    for (final a in r.alts) presentationText(l, a),
                  ];
                  // Measure every wording, widest first. The columns are only
                  // used when the worst-case tight wording fits them
                  // (the tightest wording is expected to fit three lines).
                  for (final f in forms) {
                    if (spec.maxLines == null || spec.fits(f, box.maxWidth)) {
                      return spec.build(f);
                    }
                  }
                  // Past even the tightest wording (320 pt at 1.3x in es, de,
                  // ru): show it whole on extra lines — never cut a qualifier.
                  return spec.build(forms.last, bounded: false);
          },
                ),
        ],
          ),
        ),
      ],
    );
  }
}


// ═══════════════════ the screen ═══════════════════

/// The night's stage totals off a `getDaySleepV2` map, or null when it carries
/// none of them. Individual stages stay null when the pipeline had no figure —
/// the ring splits only when Deep, REM and Light are all there.
SleepStageMin? sleepStagesOf(Map<String, dynamic> night) {
  int? m(String k) => (night[k] as num?)?.round();
  final s = SleepStageMin(
      deep: m('deep_min'),
      rem: m('rem_min'),
      light: m('light_min'),
      awake: m('awake_min'),
  );
  return s.deep == null && s.rem == null && s.light == null && s.awake == null
      ? null
      : s;
}

class HomeData {
  final Set<HomeRingKind> pendingRings, failedRings;
  final bool planPending;
  final String? name;
  final String? dayId;
  final Metric readiness;
  final Metric sleepMin, rhr, steps, calories, caloriesTotal;

  /// Overnight HRV (RMSSD, ms). Read for the no-scores rings; gated like
  /// [rhr], so a held-over night is withheld, not shown as today's.
  final Metric hrv;

  /// The day's personal `baselines` block (resting_hr / hrv / resp), the same
  /// one Health's usual ranges read. Null when it could not be read.
  final Map<String, dynamic>? baselines;

  /// The reads the Vitals only rings compare against FAILED (not: came back
  /// empty). Then a ring keeps its reading and says the comparison is
  /// unavailable, rather than claiming it is still learning your usual.
  final bool baselinesFailed;
  final bool sleepAvgFailed;

  /// The no-scores glance's vitals. [resp] is the night's breaths per minute
  /// (gated like [rhr]). [spo2] is a measured % from the `spo2` series — a
  /// device or an import that reads it — and NEVER the WHOOP dip index.
  /// [skinTemp] is the raw `skin_temp` envelope, worded by `skinTempText`.
  final Metric resp, spo2;
  final Map<String, dynamic>? skinTemp;

  /// The day's 0–21 strain, read from the same `getToday` bundle the Workout
  /// tab reads. Nothing on this screen computes it.
  final Metric strain;

  final int stepGoal;
  final Metric sleepNeedMin;

  /// Vitals only measures the night against this in place of the need: the
  /// mean time asleep over the [kSleepAverageWindow] nights before it. Null
  /// under [kUsualMinDays] of them, with [sleepAvgNights] saying how many.
  final double? sleepAvgMin;
  final int sleepAvgNights;
  final Metric bedtime;
  final Map<String, dynamic>? strainTarget;

  /// Non-null when the cross-day rollup was withheld rather than absent — see
  /// [staleInsightsCard]. Drivers, sleep need and bedtime are all empty in that
  /// case, and the screen owes the user the reason.
  final Map<String, dynamic>? insightsStale;

  /// The last night that scored, when that is NOT today's — so the screen can
  /// say WHERE THE DATA STOPS on a day it has nothing of its own.
  ///
  /// It is no longer where readiness, sleep or resting heart rate come from:
  /// [overnightMetric] refuses those at the loader, and this is what is left
  /// of the held-over night once its numbers are gone. Its one job on this
  /// screen is the sentence in the nothing-today card — "the last night this
  /// app scored was Saturday" is a fact about coverage, not a reading dressed
  /// as one.
  final String? heldOverNight;

  /// Today's night is actively being worked out: the band's records have
  /// reached the app, the night is not settled yet (`status.overnight_state
  /// == 'building'`). Distinguishes "still arriving" from "nothing arrived"
  /// (`missing` — the band was not worn or not synced) for a held-over
  /// night: only the settling case may hold a dated verdict back.
  final bool overnightBuilding;

  /// The illness watch's own state — 'green' / 'amber' / 'red', or null before
  /// it has the 7 nights of baseline it needs. Home renders it only when it is
  /// amber or red; see the exception noted at the top of this file.
  final String? illnessState;

  /// The night the watch is ABOUT, and how far that night sat from this user's
  /// own baseline. `z` belongs to the latest night alone and can be negative
  /// while the run is still up, so the copy says which direction rather than
  /// implying the run reversed.
  final String? illnessDay;
  final double? illnessZ;

  /// `LocalDb.readinessAbsentDiag` off today's bundle — null unless
  /// [readiness] is absent. See `readiness_detail.dart`'s own copy of this
  /// field for why: this card's "not scored" explanation has to be built
  /// from the SAME diagnostic that screen's does, or the two can disagree.
  final Map<String, dynamic>? absentDiag;

  /// `todayHeadlineOf`'s recovery_state for today (null for a past day):
  /// night_in_progress → no number, provisional → greyed number, final.
  final String? recoveryState;

  /// `{from, to, at}` when today's final recovery changed after it was shown.
  final Map<String, dynamic>? readinessUpdate;

  /// The scored night's stage totals (`getDaySleepV2`): the sleep ring splits
  /// into Deep / REM / Light / Awake arcs when all of the first three are
  /// there. Null for a night that did not score, and never borrowed from
  /// another night.
  final SleepStageMin? sleepStages;

  /// Whether [sleepMin] is TODAY'S OWN night still arriving: the band has a
  /// scored night for today, the drain has not yet run past its wake, and the
  /// figure can still move (#638). The number is drawn greyed and the card says
  /// so; recovery is still withheld entirely until the night settles.
  final bool sleepProvisional;

  /// Whether [rhr] / [hrv] are today's own night still settling, served the
  /// way [sleepProvisional] is: measured, drawn greyed, and read by nothing
  /// but Today. Only ever true when the settled value is absent.
  final bool rhrProvisional;
  final bool hrvProvisional;

  /// Respiratory rate / skin temperature are today's own night, not yet
  /// confirmed: drawn muted (Vitals only).
  final bool respProvisional;
  final bool skinTempProvisional;

  const HomeData({
    this.planPending = false,
    this.pendingRings = const {},
    this.failedRings = const {},
    this.name,
    this.dayId,
    this.readiness = Metric.empty,
    this.sleepMin = Metric.empty,
    this.rhr = Metric.empty,
    this.steps = Metric.empty,
    this.calories = Metric.empty,
    this.caloriesTotal = Metric.empty,
    this.strain = Metric.empty,
    this.stepGoal = kDefaultStepGoal,
    this.sleepNeedMin = Metric.empty,
    this.sleepAvgMin,
    this.sleepAvgNights = 0,
    this.sleepAvgFailed = false,
    this.bedtime = Metric.empty,
    this.strainTarget,
    this.heldOverNight,
    this.overnightBuilding = false,
    this.illnessState,
    this.illnessDay,
    this.illnessZ,
    this.insightsStale,
    this.absentDiag,
    this.recoveryState,
    this.readinessUpdate,
    this.sleepStages,
    this.sleepProvisional = false,
    this.rhrProvisional = false,
    this.hrvProvisional = false,
    this.respProvisional = false,
    this.skinTempProvisional = false,
    this.hrv = Metric.empty,
    this.baselines,
    this.baselinesFailed = false,
    this.resp = Metric.empty,
    this.spo2 = Metric.empty,
    this.skinTemp,
  });

  /// The three illness fields, replaced together. Test-facing sugar, and they
  /// travel as a set on purpose — they are read as one envelope, and setting
  /// one without the others describes a state the pipeline cannot produce.
  HomeData copyOrIllness(String? state, String? day, double? z,
          {String? recoveryState,
          String? heldOverNight,
          bool? overnightBuilding}) =>
      HomeData(
        name: name,
        dayId: dayId,
        readiness: readiness,
        sleepMin: sleepMin,
        rhr: rhr,
        steps: steps,
        calories: calories,
        caloriesTotal: caloriesTotal,
        strain: strain,
        stepGoal: stepGoal,
        sleepNeedMin: sleepNeedMin,
        sleepAvgMin: sleepAvgMin,
        sleepAvgNights: sleepAvgNights,
        sleepAvgFailed: sleepAvgFailed,
        bedtime: bedtime,
        strainTarget: strainTarget,
        sleepStages: sleepStages,
        sleepProvisional: sleepProvisional,
        rhrProvisional: rhrProvisional,
        hrvProvisional: hrvProvisional,
        respProvisional: respProvisional,
        skinTempProvisional: skinTempProvisional,
        heldOverNight: heldOverNight ?? this.heldOverNight,
        overnightBuilding: overnightBuilding ?? this.overnightBuilding,
        illnessState: state,
        illnessDay: day,
        illnessZ: z,
        insightsStale: insightsStale,
        absentDiag: absentDiag,
        recoveryState: recoveryState ?? this.recoveryState,
        readinessUpdate: readinessUpdate,
        hrv: hrv,
        baselines: baselines,
        baselinesFailed: baselinesFailed,
        resp: resp,
        spo2: spo2,
        skinTemp: skinTemp,
      );

  /// A day OTHER than today, for the Home day switcher.
  ///
  /// Deliberately thin next to [load]: everything [load] does beyond the six
  /// headline numbers below (frozen-morning-headline pin, the illness watch,
  /// sleep coach need/bedtime, the stale-rollup notice) is
  /// about the ambiguity of an in-progress "today" — a past day already
  /// settled, so there is nothing there to resolve. Reuses the same
  /// date-parameterized getters the strain/sleep detail screens already read
  /// ([LocalRepository.getDayStrain]/[getDaySleepV2]) plus the one figure
  /// neither carries ([getDayOverview]'s readiness/resting_hr).
  static Future<HomeData> loadForDay(LocalRepository repo, String date,
      [AppLocalizations? l, void Function(HomeData)? onCore,
  ]) async {
    final pendingRings = HomeRingKind.values.toSet();
    final failedRings = <HomeRingKind>{};
    final profile = await repo.getProfile();
    Map<String, dynamic> overview = {}, strain = {}, sleep = {}, lungs = {};
    Map<String, dynamic>? heart;
    Map<String, dynamic>? absentDiag;
    Metric spo2 = Metric.empty;
    ({double? min, int nights, bool failed}) avg = (min: null, nights: 0, failed: false,
    );
    HomeData assemble() {
    final rmssd = (heart?['hrv'] as Map?)?['rmssd'] as num?;

    final readiness = metricOf(overview['readiness']);
    // Same lookup [load] does for today, for the same reason: the ring's
    // shortfall explanation needs the stored diagnostic, and a day the
    // switcher stepped onto can be absent too, not just today (PR #510).
    // The need comes with the night: today's is the live estimate, a past
    // night's is the one stored for that day, and absent when none was (see
    // getDaySleepV2). Absent stays absent: the ring shows the labelled
    // default, and never measures an old night against today's need.
    final need = metricOf(sleep['need_min']);
    return HomeData(
      pendingRings: Set.unmodifiable(pendingRings),
      failedRings: Set.unmodifiable(failedRings),
      name: profile['name']?.toString(),
      dayId: date,
      readiness: readiness,
      absentDiag: absentDiag,
      rhr: metricOf(overview['resting_hr']),
      strain: metricOf(strain['strain']),
      steps: metricOf(strain['steps']),
      calories: metricOf(strain['calories']),
      caloriesTotal: metricOf(strain['calories_total']),
      sleepMin: metricOf(sleep['duration_min']),
      // Left unset, the ring told a user who has a need that there was "No
      // target yet" on every day but today.
      sleepNeedMin: need,
      sleepAvgMin: avg.min,
      sleepAvgNights: avg.nights,
      sleepAvgFailed: avg.failed,
      sleepStages: sleepStagesOf(sleep),
      stepGoal: (profile['step_goal'] as num?)?.toInt() ?? kDefaultStepGoal,
      hrv: rmssd == null ? Metric.empty : Metric(value: rmssd, unit: 'ms'),
      baselines: (heart?['baselines'] as Map?)?.cast<String, dynamic>(),
      baselinesFailed: heart == null,
      resp: metricOf(lungs['resp']),
      // Only the Vitals only tile shows it; a mode flip reloads Home.
      spo2: spo2,
      skinTemp: (heart?['skin_temp'] as Map?)?.cast<String, dynamic>(),
    );
    }
    return repo.sharingDayReads(() async {
      void publish() => onCore?.call(assemble());
      Future<void> readRing(
          Set<HomeRingKind> kinds, Future<void> Function() read,
      ) async {
        try {
          await read();
        } catch (_) {
          failedRings.addAll(kinds);
          rethrow;
        } finally {
          pendingRings.removeAll(kinds);
          publish();
        }
      }
      await Future.wait([
        readRing({HomeRingKind.recovery, HomeRingKind.restingHr}, () async {
          overview = await repo.getDayOverview(date);
        }),
        readRing({HomeRingKind.strain}, () async {
          strain = await repo.getDayStrain(date);
        }),
        readRing({HomeRingKind.sleep}, () async {
          sleep = await repo.getDaySleepV2(date);
        }),
        readRing({HomeRingKind.hrv}, () async {
          heart = await _heartOf(repo, date);
        }),
        () async { lungs = await _softRead(() => repo.getDayLungs(date)); publish(); }(),
      ]);
      if (metricOf(overview['readiness']).isEmpty) {
        absentDiag = await LocalDb.readinessAbsentDiag(date);
      }
      avg = await _sleepAverageOf(repo, date);
      if (VitalsOnlyMode.instance.on) spo2 = await _spo2On(repo, date);
      return assemble();
    });
  }

  static Future<HomeData> load(LocalRepository repo, [AppLocalizations? l, void Function(HomeData)? onCore,
  ]) async {
    // getToday and the night's stage read decode the same stored day bundle:
    // read both in one scope, so the UI isolate decodes it once per reload.
    final (today, stages, heart, night) =
        await repo.sharingDayReads(() async {
      final t = await repo.getToday();
      final sl = t['sleep'];
      final settled = overnightMetric(
          t, sl is Map ? sl['duration_min'] : null, l,
      );
      final status = t['status'] as Map?;
      final day = status?['today_day']?.toString();
      final night = settled.value != null
          ? (status?['overnight_day']?.toString() ?? day)
          // Today's own night, still arriving (#638): its stages are read from
          // TODAY, never from the prior night the label names.
          : (provisionalSleepOf(t).value != null ? day : null);
      SleepStageMin? st;
      if (night != null) {
        try {
          st = sleepStagesOf(await repo.getDaySleepV2(night));
        } catch (_) {}
      }
      // Same scope: the baselines read is today's bundle again.
      return (t, st, await _heartOf(repo, day ?? todayLabel()), night);
    });
    Map<String, dynamic> cd = {}, profile = {};
    var planPending = true;
    final todayDay = (today['status'] as Map?)?['today_day']?.toString() ?? todayLabel();
    ({double? min, int nights, bool failed}) avg = (min: null, nights: 0, failed: false,
    );
    final rmssd = (today['hrv'] as Map?)?['rmssd'] as num?;
    Map<String, dynamic>? absentDiag;
    final spo2 = VitalsOnlyMode.instance.on ? await _spo2On(repo, todayDay) : Metric.empty;
    HomeData assemble() {
    final daily = today['daily'];
    final sleep = today['sleep'];
    Object? d(String k) => daily is Map ? daily[k] : null;
    Object? s(String k) => sleep is Map ? sleep[k] : null;

    final coach = cd['sleep_coach'];
    final needEnv = coach is Map ? coach['need'] : null;
    final bedEnv = coach is Map ? coach['bedtime'] : null;
    final needSec = (envValue(needEnv)?['need_sec'] as num?);

    final strain = today['coach'];

    final heldOver = heldOverNightOf(today);

    // A settled night first; otherwise today's own night, IF the pipeline says
    // it is still arriving (#638). A held-over night is refused by
    // [overnightMetric] either way, so nothing but today's night can fill this
    // ring — see [provisionalSleepOf].
    final settledSleep = overnightMetric(today, s('duration_min'), l);
    final provisionalSleep = provisionalSleepOf(today);
    final sleepFromProvisional =
        settledSleep.value == null && provisionalSleep.value != null;
    final sleepMin = sleepFromProvisional ? provisionalSleep : settledSleep;
    // Same envelope Health reads. The watch runs on NOCTURNAL RESTING HEART
    // RATE ALONE — it has never been given a temperature series — so nothing
    // here may imply a second signal.
    final illness = today['illness'];

    // The three that come off the OVERNIGHT block. Gated, so a night that is
    // not today's cannot arrive wearing today's clothes — see
    // [overnightMetric]. Steps, active energy and strain are today's own and
    // are read straight.
    // ONE headline source (todayHeadlineOf): the state Coach and the widgets
    // read too. A provisional night shows its own number, greyed.
    final head = todayHeadlineOf(today);
    final recoveryState = head['recovery_state'] as String?;
    // Vitals only: a confirmed wake (the edge, or an empty drain, 30 min past
    // it) closes the window, and these are measurements of that window, not a
    // score against a moving baseline. So they draw full from there; only a
    // night whose wake is not confirmed yet stays grey. Scores mode keeps the
    // readiness-paced greying.
    final vitalsMode = VitalsOnlyMode.instance.on;
    final greyWhileSettling =
        !vitalsMode || recoveryState == 'night_in_progress';
    final sleepProvisional = sleepFromProvisional && greyWhileSettling;
    final readiness = recoveryState == 'provisional'
        ? metricOf(d('readiness_provisional'))
        : overnightMetric(today, d('readiness'), l);
    // Resting HR and HRV while the night settles: today's own measured values,
    // only where the settled one is absent (a held-over night's is refused by
    // [overnightMetric], so it can never sit under today's provisional one).
    final settledRhr = overnightMetric(today, d('resting_hr'), l);
    // Only with Vitals only on: off, Today withholds both until the night
    // settles (#578), exactly as before.
    final vitalsOn = vitalsMode;
    final provisionalRhr =
        vitalsOn ? metricOf(d('resting_hr_provisional')) : metricOf(null);
    final rhrFromProvisional =
        settledRhr.value == null && provisionalRhr.value != null;
    final rhrProvisional = rhrFromProvisional && greyWhileSettling;
    final settledHrv = overnightMetric(
        // With no value, today['hrv'] carries only the reason it was refused.
        today, rmssd == null ? today['hrv'] : {'value': rmssd, 'unit': 'ms'}, l,
      );
    final hrvProv = today['hrv_provisional'];
    final provisionalRmssd = vitalsOn && hrvProv is Map && hrvProv['provisional'] == true
        ? hrvProv['rmssd'] as num?
        : null;
    final hrvFromProvisional =
        settledHrv.value == null && provisionalRmssd != null;
    final hrvProvisional = hrvFromProvisional && greyWhileSettling;
    // Respiratory rate and skin temperature, the same way: Vitals only shows
    // them as tiles, so only there.
    final settledResp = overnightMetric(today, today['resp'], l);
    final provResp = today['resp_provisional'];
    final respFromProvisional = vitalsOn &&
        settledResp.value == null &&
        provResp is Map &&
        provResp['provisional'] == true;
    final settledSkin = staleOvernightNote(today, l) != null
        ? null
        : (today['skin_temp'] as Map?)?.cast<String, dynamic>();
    final provSkin = today['skin_temp_provisional'];
    // The key is the marker: the block's own `provisional` means something
    // else (a settle band not measured yet) and is worded by skinTempText.
    final provSkinBlock =
        provSkin is Map ? provSkin.cast<String, dynamic>() : null;
    final skinFromProvisional = vitalsOn &&
        settledSkin?['value'] == null &&
        settledSkin?['dev_c'] == null &&
        provSkinBlock != null;

    return HomeData(
        planPending: planPending,
        name: profile['name']?.toString(),
      dayId: (today['status'] as Map?)?['today_day']?.toString(),
      heldOverNight: heldOver,
      overnightBuilding:
          ((today['status'] as Map?)?['overnight_state']?.toString()) == 'building',
      illnessState: illness is Map ? illness['state']?.toString() : null,
      illnessDay: illness is Map ? illness['date']?.toString() : null,
      illnessZ: illness is Map ? (illness['z'] as num?)?.toDouble() : null,
      readiness: readiness,
      absentDiag: absentDiag,
      recoveryState: recoveryState,
      readinessUpdate: (head['recovery_update'] as Map?)?.cast<String, dynamic>(),
      strain: metricOf(d('strain')),
      sleepMin: sleepMin,
      sleepStages: stages,
      sleepProvisional: sleepProvisional,
      rhr: rhrFromProvisional ? provisionalRhr : settledRhr,
      rhrProvisional: rhrProvisional,
      hrv: hrvFromProvisional
          ? Metric(value: provisionalRmssd, unit: 'ms')
          : settledHrv,
      hrvProvisional: hrvProvisional,
      baselines: (heart?['baselines'] as Map?)?.cast<String, dynamic>(),
      baselinesFailed: heart == null,
      // The whole block, so an absent rate keeps the pipeline's own reason.
      resp: respFromProvisional ? metricOf(provResp) : settledResp,
      respProvisional: respFromProvisional && greyWhileSettling,
      spo2: spo2,
      // Withheld with the rest of the night when it is not today's.
      skinTemp: skinFromProvisional ? provSkinBlock : settledSkin,
      skinTempProvisional: skinFromProvisional && greyWhileSettling,
      steps: metricOf(d('steps')),
      calories: metricOf(d('calories')),
      caloriesTotal: metricOf(d('calories_total')),
      stepGoal: (today['step_goal'] as num?)?.toInt() ?? kDefaultStepGoal,
      // sleep_coach.need is the COMPUTED need. `sleep.need_min` is a hardcoded
      // 480 and must never be shown as "your sleep need".
      sleepNeedMin: envMetric(needEnv, needSec == null ? null : needSec / 60,
          unit: 'min',
        ),
      sleepAvgMin: avg.min,
      sleepAvgNights: avg.nights,
      sleepAvgFailed: avg.failed,
      bedtime: envMetric(
          bedEnv, envValue(bedEnv)?['bedtime_min_of_day'] as num?,
        ),
      strainTarget: strain is Map && strain['strain_target'] is Map
          ? (strain['strain_target'] as Map).cast<String, dynamic>()
          : null,
      insightsStale: staleReasonOf(cd),
    );
    }
    onCore?.call(assemble());
    cd = await repo.getInsights();
    profile = await repo.getProfile();
    avg = await _sleepAverageOf(repo, night ?? todayDay);
    if (assemble().readiness.isEmpty) {
      absentDiag = await LocalDb.readinessAbsentDiag(todayDay);
    }
    planPending = false;
    return assemble();
  }
}

/// A read Today can live without: `{}` when it throws (an older repository
/// implementation, a day that cannot be decoded). Takes a callback because the
/// base class's stub throws synchronously.
Future<Map<String, dynamic>> _softRead(
    Future<Map<String, dynamic>> Function() read,
) async {
  try {
    return await read();
  } catch (_) {
    return const {};
  }
}

/// [day]'s measured SpO₂ %, off the `spo2` series (a device or an import that
/// reads it), or empty. Never the WHOOP dip block, which is not a %.
Future<Metric> _spo2On(LocalRepository repo, String day) async {
  final from = localDayStartSec(day);
  if (from == null) return Metric.empty;
  try {
    final pts = pointsOf(
        await repo.getChart('spo2', from: from, to: from + 36 * 3600),
    );
    for (final pt in pts.reversed) {
      if (dayLabelOf(DateTime.fromMillisecondsSinceEpoch(pt.t * 1000)) == day) {
        return Metric(value: pt.v, unit: '%');
      }
    }
  } catch (_) {}
  return Metric.empty;
}

/// The average time asleep the Vitals only sleep ring reads against, over the
/// nights before [day]. A failed read is no average, not a guess.
Future<({double? min, int nights, bool failed})> _sleepAverageOf(
    LocalRepository repo, String day,
) async {
  try {
    final n = await repo.sleepNightsBefore(day, kSleepAverageWindow);
    return (
      min: sleepAverageMin(n, minNights: kUsualMinDays),
      nights: n.length,
      failed: false,
    );
  } catch (_) {
    return (min: null, nights: 0, failed: true);
  }
}

/// The day's heart bundle, or null when it cannot be read. The no-scores rings
/// can live without it (they say the comparison is unavailable), and it is not
/// worth taking Today down for — the same reasoning as Health's `_soft`.
Future<Map<String, dynamic>?> _heartOf(LocalRepository repo, String day) async {
  try {
    return await repo.getDayHeart(day);
  } catch (_) {
    return null;
  }
}

class HomeScreen extends StatefulWidget {
  /// Injected only by goldens; production always loads.
  final HomeData? data;

  /// Hour of day, injected only by goldens. The greeting reads the clock, so a
  /// golden baked in the evening fails the next morning on nothing but the
  /// word "evening" — a test that breaks by being run at a different time is
  /// noise that trains you to regenerate without looking.
  final int? hour;

  /// Whether a workout is live, injected only by tests/goldens — production
  /// reads it off AppState via [workoutLiveOf].
  final bool? workoutLive;

  /// The wall clock, injected only by tests. The illness watch ages by the
  /// calendar, so a test of "a day later" needs to move it.
  final DateTime? now;

  const HomeScreen(
      {super.key, this.data, this.hour, this.workoutLive, this.now,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

/// What Home's switcher stores for [day]: null when it is today, so "today"
/// keeps following the clock. Home lives in the shell's IndexedStack and is
/// never disposed — a literal today's date stored by "Back to today" turned
/// into yesterday at midnight, and the tab silently became a past-day view
/// (no plan, no alarm, pull-to-refresh no longer synced).
String? homeSwitcherDay(String day, {DateTime? now}) =>
    day == todayLabel(now) ? null : day;

/// How long the app has to be away before Home gives up the day it was on.
/// A quick switch to another app and back keeps the place; a longer absence
/// means the past day is no longer what the user came back for.
const kHomeKeepDayAway = Duration(minutes: 30);

/// Whether Home drops a past day for today on the way back from the
/// background: after [kHomeKeepDayAway], or when the calendar day changed
/// while away (a day stepped back onto on Friday evening is not what Saturday
/// morning opens on). [dayAtHide] null means the leave was never seen, so
/// the absence is unknown and today wins.
bool homeReturnsToToday({
  required String? dayAtHide,
  required String dayNow,
  required Duration away,
}) =>
    dayAtHide == null || dayAtHide != dayNow || away >= kHomeKeepDayAway;

/// How long the app was away, from both clocks Home keeps: the longer one.
/// The [monotonic] stopwatch stops while the phone sleeps, so a locked
/// phone reads short on it; the [wall] clock can be set back while away.
Duration homeAwayFor({required Duration wall, required Duration monotonic}) =>
    wall > monotonic ? wall : monotonic;

/// The wall clock Home reads for an absence; tests move it.
@visibleForTesting
DateTime Function() debugHomeWallClock = DateTime.now;

class _HomeScreenState extends State<HomeScreen>
    with RevisionReload {
  /// The activity streak card's data. Read beside the model, and not at all
  /// when the screen was handed its data (goldens, gallery).
  StreakData? _streak;

  /// A new tier was reached while another route covered this screen; ask again
  /// when it is uncovered.
  bool _unlockDeferred = false;

  void _loadStreak() {
    loadStreak(repoOf(context)).then((d) {
      if (!mounted || d == null) return;
      setState(() => _streak = d);
      _unlockDeferred = maybeShowStreakUnlock(context, d);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Reading TickerMode here is what runs this again when a route above pops.
    final visible = TickerMode.valuesOf(context).enabled;
    if (_unlockDeferred && visible) {
      _unlockDeferred = false;
      // A fresh read: what the held-back check saw may be stale by now.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadStreak();
      });
    }
  }

  // Home's reads. Event handlers call it; the display reads its sections.
  late final _model = HomeLoad(
    repo: () => repoOf(context),
    l10n: () => AppLocalizations.of(context),
    now: () => widget.now,
    settings: () => [
      _units()?.system.name ?? 'metric',
      Localizations.maybeLocaleOf(context)?.toLanguageTag() ?? '',
    ],
    handed: widget.data,
  );

  /// The day requested by the switcher, or null for "today" — the same
  /// null-means-today convention [_load] and [HomeData.load] already used
  /// before there was a switcher.
  ///
  /// NEVER today's own label: [_goDay] stores today as null. A dated "today"
  /// does not move at midnight, so a tap on "Back to today" on Friday evening
  /// opened Saturday morning on Friday's rings with "Back to today" under
  /// them.
  String? get _day => _model.day;

  UnitsController? _units() {
    try {
      return context.read<UnitsController>();
    } catch (_) {
      return null;
    }
  }

  /// Brings Home back to today when the app returns from the background.
  /// See [_onReturnFromBackground].
  AppLifecycleListener? _lifecycle;

  /// Today's label, the wall time and a running stopwatch, all taken as the
  /// app went to the background (see [homeAwayFor]). The label catches
  /// midnight.
  String? _dayAtHide;
  DateTime? _hiddenAt;
  final Stopwatch _away = Stopwatch();

  /// `availableDays()` — newest first — for [DayNav]. Refetched with every
  /// load: cheap, and a switcher stepping onto a day that just finished
  /// deriving must see it show up without a relaunch.
  List<String> get _days => _model.days;

  /// Set the moment "Sync the band" is tapped, cleared once real progress has
  /// a signal of its own (`syncingNow`) or after [_tapGrace] with nothing —
  /// the bridge over the gap between the tap and the first record landing,
  /// where neither `busy` (skipped entirely on the common fast-reclaim path)
  /// nor `syncingNow` has moved yet and the button would otherwise look inert.
  bool _syncTapped = false;
  Timer? _syncTapTimer;

  /// The last tapped Sync ended without reaching the band.
  bool _syncMissed = false;
  static const _tapGrace = Duration(seconds: 20);

  // Home's Sync buttons go through the model, so a revision the Sync fires
  // is read as requested.
  VoidCallback? _syncOf(BuildContext c) {
    final sync = syncTaskOf(c);
    return sync == null ? null : () => unawaited(_tapSync(sync));
  }

  Future<void> _tapSync(Future<void> Function() sync) async {
    setState(() {
      _syncTapped = true;
      _syncMissed = false;
    });
    _syncTapTimer?.cancel();
    _syncTapTimer = Timer(_tapGrace, () {
      if (mounted) setState(() => _syncTapped = false);
    });
    try {
      await _model.whileSyncing(sync);
    } catch (_) {
      // The band card says why; a revision re-reads what did land.
    }
    if (!mounted) return;
    _syncTapTimer?.cancel();
    // It joined a connection that is still coming up: keep saying so until
    // records land, or the grace runs out.
    if (_bandPending(context)) {
      _syncTapTimer = Timer(_tapGrace, _settleTap);
    } else {
      _settleTap();
    }
  }

  void _settleTap() {
    if (!mounted) return;
    final missed = _bandFault(context) != null;
    setState(() {
      _syncTapped = false;
      _syncMissed = missed;
    });
  }

  bool _bandPending(BuildContext c) {
    try {
      final app = c.read<AppState>();
      return app.isPaired &&
          const {BandCondition.connecting, BandCondition.scanning}
              .contains(app.engine.bandStatus.condition);
    } catch (_) {
      return false;
    }
  }

  /// Why the paired band is not linked, or null when it is (or is on its way,
  /// or none is paired).
  BandStatus? _bandFault(BuildContext c) {
    try {
      final app = c.read<AppState>();
      if (!app.isPaired) return null;
      final s = app.engine.bandStatus;
      return switch (s.condition) {
        BandCondition.connected ||
        BandCondition.connecting ||
        BandCondition.scanning =>
          null,
        _ => s,
      };
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    VitalsOnlyMode.instance.removeListener(_onNoScores);
    _syncTapTimer?.cancel();
    _lifecycle?.dispose();
    _model.dispose();
    super.dispose();
  }

  /// Settings › Vitals only flipped: swap the rings now, then re-read. The
  /// loader picks the provisional resting HR / HRV by mode, so a rebuild alone
  /// would leave the other mode's choice on screen.
  void _onNoScores() {
    if (!mounted) return;
    setState(() {});
    if (widget.data == null) _model.refresh(LoadCause.background);
  }

  void _onHide() {
    _dayAtHide = todayLabel(widget.now ?? debugHomeWallClock());
    _hiddenAt = debugHomeWallClock();
    _away
      ..reset()
      ..start();
  }

  /// COMING BACK LATER MEANS TODAY. Home is kept alive in the tab stack, so a
  /// day stepped back onto used to survive the app going to the background —
  /// overnight, too — and the next morning opened on that old day while every
  /// detail screen behind it opened on today. A quick trip to another app and
  /// back keeps the day (see [homeReturnsToToday]). `onRestart` fires only on
  /// the way back from hidden (backgrounded), not for Control Center or a
  /// permission sheet, which leave the app merely inactive.
  ///
  /// It also reloads when the switcher was already on today: a day that rolled
  /// over while the app was backgrounded moves no database revision, so
  /// nothing else would re-read it.
  ///
  /// A past day on screen is dropped before the read, not after it: kept, its
  /// rings would sit under today's header while the read runs, and stay there
  /// for good if the read failed, since the error card only shows with no day.
  void _onReturnFromBackground() {
    if (!mounted) return;
    final hiddenAt = _hiddenAt;
    final wall = hiddenAt == null
        ? Duration.zero
        : debugHomeWallClock().difference(hiddenAt);
    final away = homeAwayFor(wall: wall, monotonic: _away.elapsed);
    _away.stop();
    _hiddenAt = null;
    final back = homeReturnsToToday(
        dayAtHide: _dayAtHide,
        dayNow: todayLabel(widget.now ?? debugHomeWallClock()),
        away: away,
    );
    _dayAtHide = null;
    // The streak card rolls over at midnight with no database change to say so
    // ("Done today" from yesterday must not outlive the day).
    if (widget.data == null) _loadStreak();
    // A past day kept after a short absence needs no read here: if its data
    // changes, the database revision reloads it like any other day.
    if (_day != null && !back) return;
    _model.showDay(null, LoadCause.lifecycle);
  }

  @override
  void initState() {
    super.initState();
    VitalsOnlyMode.instance.addListener(_onNoScores);
    if (widget.data != null) return;
    _loadStreak();
    _lifecycle = AppLifecycleListener(
        onHide: _onHide, onRestart: _onReturnFromBackground,
    );
    WidgetsBinding.instance.addPostFrameCallback(
        (_) => _model.refresh(LoadCause.initial));
  }

  /// Handed its data (golden, gallery) — the screen just renders what it has.
  @override
  bool get revisionReloads => widget.data == null;

  /// Home used to load once post-frame and never listen, so the "Sync the
  /// band" button it renders could not change what the screen showed: the
  /// offload landed, the derive ran, and Home kept saying "Nothing derived
  /// yet" until the app was relaunched.
  @override
  void reload() {
    _model.refresh(LoadCause.background);
    if (widget.data == null) _loadStreak();
  }

  @override
  void debugFillProperties(DiagnosticPropertiesBuilder properties) {
    super.debugFillProperties(properties);
    properties.add(DoubleProperty('estimatedReadMs', LoadMemory.local.estimate('home:duration'),
      ),
    );
  }
  /// Another day. The switcher never strands you off the record — [DayNav]
  /// already restricts the arrows to [_days] — so this just re-loads for it.
  void _goDay(String day) => _model.showDay(day);

  /// The "nothing derived yet" card, upgraded with the one thing it used to
  /// withhold: whether anything is actually happening right now. Tapping Sync
  /// used to leave this card looking identical whether the band was mid-drain
  /// or the tap had silently gone nowhere — "I am not sure if it is actually
  /// syncing or not, no progress, no cue" was exactly that gap. `syncingNow` is
  /// the one signal that is honest across BOTH session paths (a fresh connect
  /// sets `busy`; the common fast-reclaim-from-background path never does), so
  /// it is what ends "connecting", not `busy`. `deriving`/`derivePending` catch
  /// the LAST mile — the backlog landed, `syncingNow` has gone quiet again, but
  /// this screen is still bare because the heavy derive it depends on hasn't
  /// finished. Without that phase the card would flash back to a bare "Nothing
  /// derived yet" for the minute or so a full sleep-stage + spectra pass takes.
  /// The syncing / analyzing / connecting phase card — valid whether or not
  /// [HomeData] itself has loaded yet, which is why it does not take one.
  /// Shared by the fully-bare first-run path (`d == null`) and the
  /// derived-but-empty bare-day path, so a first-run tap of "Sync the band"
  /// gets the same connecting/syncing feedback as every other one. Returns
  /// null when none of the three phases apply, so the caller falls through
  /// to its own "nothing yet" copy.
  Widget? _phaseStatusCard(BuildContext c, AppLocalizations? l) {
    final syncing = syncingNowOf(c);
    final deriving = derivingOf(c);
    // The tap latch is otherwise cleared only by its 20s grace timer — if
    // real progress lands before that timer fires, clear it here too so the
    // UI does not bounce back to "Connecting" once syncing/deriving goes
    // quiet again.
    if ((syncing || deriving) && _syncTapped) {
      _syncTapped = false;
      _syncTapTimer?.cancel();
    }
    final spinner = SizedBox(
      width: 16,
      height: 16,
      child: CircularProgressIndicator(strokeWidth: 2, color: P.of(c).ink3),
    );

    if (syncing) {
      // Its own context: the download window moves with every banked batch,
      // and only this card should rebuild for it.
      return Builder(
        builder: (c) => StatusCard(
          l?.homeSyncingTitle ?? 'Syncing with your band',
          l?.homeSyncingBody ??
              'This can take a few minutes if there is a lot to catch up on.',
          leading: spinner,
          progress: syncStatusProgress(
              downloadProgressOf(c), todayLabel(widget.now), l),
        ),
      );
    }
    if (deriving) {
      Widget card(({int done, int total})? days) => StatusCard(
            l?.homeAnalyzingTitle ?? 'Crunching last night\'s numbers',
            VitalsOnlyMode.instance.on
                ? (l?.homeAnalyzingBodyVitals ??
                    'The data is in — sleep, resting HR and HRV are next.')
                : (l?.homeAnalyzingBody ??
                    'The data is in — sleep, recovery and strain are next.'),
            leading: spinner,
            progress: deriveStatusProgress(days, l),
          );
      final days = deriveDayProgressOf(c);
      if (days == null) return card(null);
      return ValueListenableBuilder<({int done, int total})?>(
        valueListenable: days,
        builder: (_, v, _) => card(v),
      );
    }
    if (_syncTapped) {
      var band = false;
      try {
        band = c.read<AppState>().isPaired;
      } catch (_) {}
      return StatusCard(
        band
            ? (l?.homeConnectingTitle ?? 'Connecting to your band')
            : (l?.devicesSyncing ?? 'Syncing'),
        l?.homeConnectingBody ?? 'Hang on — this usually takes a few seconds.',
        leading: spinner,
      );
    }
    final fault = _syncMissed ? _bandFault(c) : null;
    if (fault != null) {
      final s = localizedBandStatus(c, fault);
      return StatusCard(
        s.title,
        s.fix == null ? s.reason : '${s.reason}\n\n${s.fix}.',
        fix: l?.homeSyncBand ?? 'Sync your device',
        icon: LucideIcons.bluetoothOff,
        onFix: _syncOf(c),
      );
    }
    return null;
  }

  Widget _bareStatusCard(BuildContext c, HomeData d, AppLocalizations? l,
      {required bool pastDay,
  }) {
    // A PAST day with nothing on it is a settled fact, not a sync problem —
    // "Sync the band" and the derive-phase cards below are both about THIS
    // install's live pipeline catching up, which has nothing to do with a day
    // the switcher stepped back onto.
    if (pastDay) {
      return StatusCard(
        l?.homeNoDataThisDayTitle ?? 'No data for this day',
        l?.homeNoDataThisDayBody ?? 'Nothing was recorded on this day.',
        fix: '',
        icon: LucideIcons.calendarOff,
      );
    }
    final phase = _phaseStatusCard(c, l);
    if (phase != null) return phase;
    if (noBandCard(c, l) case final noBand?) return noBand;

    final sync = _syncOf(c);
    return StatusCard(
      d.heldOverNight == null
          ? (l?.homeNothingDerivedTitle ?? 'No nights scored yet')
          : (l?.homeNothingTodayTitle ?? 'Nothing recorded for today'),
      d.heldOverNight == null
          ? (l?.homeNothingDerivedBody ?? 'Wear your device tonight and open the app in the morning.')
          : (l?.homeNothingTodayBody(prettyDay(d.heldOverNight, l)) ??
              'Last scored night: ${prettyDay(d.heldOverNight, l)}.'),
      fix: sync == null ? '' : (l?.homeSyncBand ?? 'Sync your device'),
      icon: LucideIcons.watch,
      onFix: sync,
    );
  }

  /// Morning / afternoon / evening / night. One split at 18:00 greeted 00:30
  /// and 15:40 alike with "Good morning" beside a sun.
  ({String word, IconData icon, Color color}) _greeting(int h, AppLocalizations? l,
  ) {
    if (h < 5) {
      return (word: l?.homeGreetingStillUp ?? 'Still up', icon: LucideIcons.moon, color: C.indigo,
      );
    }
    if (h < 12) {
      return (word: l?.homeGreetingMorning ?? 'Good morning', icon: LucideIcons.sun, color: C.yellow,
      );
    }
    if (h < 18) {
      return (word: l?.homeGreetingAfternoon ?? 'Good afternoon', icon: LucideIcons.sun, color: C.orange,
      );
    }
    return (word: l?.homeGreetingEvening ?? 'Good evening', icon: LucideIcons.moon, color: C.indigo,
    );
  }

  @override
  Widget build(BuildContext c) => ShownScope(source: _model, builder: _build);

  Widget _build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    // Nothing about this day is drawn yet; the display decides how that looks.
    final mask = _model.loading && !Shown.has(c, HomeSection.core);
    final failed = _model.failed;
    final errorShape = HomeData(failedRings: HomeRingKind.values.toSet());
    final d = widget.data ?? Shown.data<HomeData>(c, HomeSection.core) ??
        (failed ? errorShape : _model.loading ? const HomeData() : null);
    final g = _greeting(widget.hour ?? DateTime.now().hour, l);

    if (d == null) {
      return _refreshable(ListView(padding: pad, children: [
        const SizedBox(height: S.x8),
        // No day on screen ⇒ no `todayId`, so this renders the dated form.
        // Shown here TOO: a first run, a failed read and a sync in flight are
        // exactly when "how far are we?" is worth answering, and the header
        // this line normally sits under does not exist on this path.
        Align(alignment: Alignment.centerLeft, child: syncedThroughLine(c, null, l),
            ),
        // The battery reading lives on AppState.device, independent of
        // HomeData — a load failure or first run must not hide it too.
        if (batteryLine(c) case final battery?) ...[
          const SizedBox(height: 2),
          Align(alignment: Alignment.centerLeft, child: battery),
        ],
        const SizedBox(height: S.x3),
        // Stepping to a neighbouring day keeps the stepper on screen.
        ...dayNavRow(_day, _days, _goDay),
        const _RecoveryStallCard(),
        const DetectedActivitiesCard(),
        const TelemetryNotice(),
        Builder(builder: (c) {
            final phase = _phaseStatusCard(c, l);
            if (phase != null) return phase;
            if (noBandCard(c, l) case final noBand?) return noBand;
            final sync = _syncOf(c);
            return StatusCard(
              l?.homeNothingDerivedTitle ?? 'No nights scored yet',
              l?.homeNothingDerivedBody ?? 'Wear your device tonight and open the app in the morning.',
              fix: sync == null ? '' : (l?.homeSyncBand ?? 'Sync your device'),
              icon: LucideIcons.watch,
              onFix: sync,
            );
          },
              ),
        _readActions(c),
        if (!_model.loading && widget.data == null) ...[
          const SizedBox(height: S.x3),
          firstWeekCard(c, days: _days.length, strainScored: false),
        ],
        // The alarm lives on AppState too, so a load failure must not hide it.
        if (_day == null || _day == todayLabel())
          if (alarmArmOfContext(c) case final (DateTime?, AlarmArmState) a) ...[
            const SizedBox(height: S.x3),
            alarmDoor(c, a.$1, a.$2),
          ],
        // The Today guide starts on the strain ring, which a past day does not draw.
        if (_day == null || _day == todayLabel())
          const HelpEntry(topic: GuideTopic.today),
      ],
        ),
      );
    }

    // Nothing measured at all. It used to be reachable ONLY by a load throwing
    // — a real first-run user got four stacked absence cards instead of the one
    // card written for this state.
    //
    // It is now also where a day of NO WEAR lands, because the overnight block
    // no longer borrows an older night to fill the rings with. Those are two
    // different days and the copy below splits them on the one fact that tells
    // them apart: whether this install has ever scored a night. "No band
    // recordings processed yet" said to someone with three months of history is
    // the first-run answer to a gap, and it is wrong.
    final bare =
        !mask && d.failedRings.isEmpty && d.readiness.isEmpty &&
        d.sleepMin.isEmpty &&
        d.strain.isEmpty &&
        d.rhr.isEmpty &&
        d.steps.value == null &&
        d.calories.isEmpty;

    // Whether the switcher is showing today or a day stepped back onto —
    // gates the plan/live-workout copy below, which is about what to DO
    // today and reads as a stale instruction on a day already in the past.
    final isToday = _day == null || _day == todayLabel();

    // Until recovery can score for the first time: what arrives when.
    // Also while the readiness note still counts nights: missed nights push
    // the first score past the day-15 the count alone would show.
    final recoveryNightsLeft = needMoreNightsFromNote(d.readiness.note);
    final firstWeeks = isToday &&
        widget.data == null &&
        d.readiness.isEmpty &&
        (_days.length <= readinessCompositeMinBaseline ||
            recoveryNightsLeft != null);

    final stale = staleInsightsCard(d.insightsStale, _syncOf(c), l);
    // Above the greeting, not below it: if the app had to rebuild the database
    // to start, that outranks anything else this screen has to say today.
    final rebuild = dbRebuildOf(c);
    final rebuilt = dbRebuiltCard(rebuild, l,
        rebuild == null ? null : () => unawaited(shareRebuiltDb(c, rebuild)));

    return _refreshable(ListView(padding: pad, children: [
      if (rebuilt != null) ...[const SizedBox(height: S.x3), rebuilt],

      // ── the one observation Home is allowed to make ──
      //
      // OUTSIDE the derived / not-derived split, and above the rings, for two
      // separate reasons. It outranks them: when this fires it is what matters
      // today, which is the question this screen answers, and under them it
      // would read as a footnote to three numbers. And it does not depend on
      // them — the watch comes off the CROSSDAY rollup, so it can carry a real
      // state on a morning whose own bundle has not derived yet, which is
      // exactly the morning you would most want to be told.
      if (_bodyWatch(c, d, todayLabel(widget.now)) case final watch?)
        Slow(section: HomeSection.core, child: Column(children: watch)),
      // ── greeting ──
      Padding(
        padding: const EdgeInsets.only(top: S.x3, bottom: S.x5),
        child: Row(children: [
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Flexible(
                  child: Text(
                    d.name == null || d.name!.isEmpty
                        ? g.word
                        : '${g.word}, ${d.name}',
                    style: F.t2.copyWith(color: p.ink),
                  ),
                ),
                const SizedBox(width: S.x2),
                Icon(g.icon, size: 17, color: p.on(g.color)),
              ],
                      ),
              const SizedBox(height: 2),
              // A past day is already dated by the switcher.
              if (isToday)
                Text(prettyDay(_day ?? (mask ? todayLabel(widget.now) : d.dayId), l),
                    style: F.cap.copyWith(color: p.ink3)),
              // How far the band's data reaches, always — the question "am I
              // looking at today, or at last night?" used to be answerable
              // only by opening Profile > Devices.
              // Builders: only these two lines follow sync batches and
              // battery ticks, not the whole Home build.
              Builder(builder: (c) => syncedThroughLine(c, _day ?? (mask ? todayLabel(widget.now) : d.dayId), l,
                        ),
                      ),
              // Its own line, not squeezed into the sync line's row: at
              // accessibility text sizes that row has no slack left, and
              // `Expanded` would only shrink the sync text into extra wrapped
              // lines to make room rather than ever actually overflow.
              Builder(builder: (c) {
                final battery = batteryLine(c);
                return battery == null
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(top: 2), child: battery,
                                );
              },
                      ),
            ],
                  ),
          ),
          const SizedBox(width: S.x3),
          // The coach moved to its own chip under the plan, and Profile is the
          // same avatar every tab carries.
          const ProfileAvatar(accent: C.domHome),
        ],
            ),
      ),

      if (bare) ...[
        const _RecoveryStallCard(),
        const DetectedActivitiesCard(),
      ],
      ...dayNavRow(_day ?? (mask ? todayLabel() : d.dayId), _days, _goDay),
      _readActions(c),
      // A failed read with nothing kept for this day: say so, and that the
      // data is safe. The retry is the action just above.
      if (failed && widget.data == null && !Shown.has(c, HomeSection.core))
        StatusCard(
          _day == null
              ? (l?.homeLoadFailedTitle ?? 'Today could not be read')
              : (l?.homeDayLoadFailedTitle(prettyDay(_day, l)) ??
                  '${prettyDay(_day, l)} could not be read'),
          l?.homeLoadFailedBody ??
              'Nothing was deleted.',
          icon: LucideIcons.databaseZap,
        ),
      // A sync or a derive in flight on an ordinary morning. It used to show
      // only on a bare day, so yesterday's rings sat on screen during a sync
      // with nothing but a grey "Synced through" line to say anything moved.
      if (!bare && isToday)
        if (_phaseStatusCard(c, l) case final phase?) ...[
          phase,
          const SizedBox(height: S.x3),
        ],
      // The active wearable's day, cell by cell. Nothing on a WHOOP-only
      // install, nor when the screen is handed its data.
      // The kept shape stands in only beneath a placeholder: drawn unmasked,
      // its cells would claim "Not available" for a day not yet read.
      if ((Shown.data<WearableReading>(c, HomeSection.wearable) ??
          (Shown.placeholder(c, HomeSection.wearable)
              ? _model.wearableShape
              : null)) case final reading?)
        Slow(
          section: HomeSection.wearable,
          child: WearableCellsCard.forReading(reading, kHomeWearableRows),
        ),
      // A second device whose read failed must not just vanish. A whole
      // failed day already has its own card above.
      if (!failed &&
          _activeWearableAdapter(c) != null &&
          Shown.failed(c, HomeSection.wearable) &&
          Shown.data<WearableReading>(c, HomeSection.wearable) == null)
        StatusCard(
          l?.homeWearableLoadFailedTitle ?? 'Device readings could not be read',
          l?.homeLoadFailedBody ??
              'Nothing was deleted.',
          fix: l?.homeTryAgain ?? 'Try again',
          icon: LucideIcons.databaseZap,
          onFix: () => _model.refresh(LoadCause.retry),
        ),

      const TelemetryNotice(),

      if (bare) ...[
        // A live workout holds derivation, so a bare day with a session open
        // is the hold at work, not a sync problem — see [workoutHoldCard].
        // Only for TODAY: a live workout right now says nothing about why a
        // PAST day the switcher stepped onto has nothing on it.
        isToday && (widget.workoutLive ?? workoutLiveOf(c))
            ? workoutHoldCard(l)
            : _bareStatusCard(c, d, l, pastDay: !isToday),
        // The first morning is exactly when "when do I get numbers?" is
        // loudest.
        if (firstWeeks) ...[
          const SizedBox(height: S.x3),
          Slow(section: HomeSection.core, child: firstWeekCard(c,
              days: _days.length,
              nightSeen: !d.sleepMin.isEmpty ||
                  d.heldOverNight != null ||
                  _days.length > 1,
              strainScored: false,
              usualNights: baselineNights(d.baselines?['resting_hr']),
              recoveryNightsLeft: recoveryNightsLeft,
                ),
              ),
        ],
      ] else ...[
        // ── the three rings ──
        //
        // Recovery, strain and sleep, each a door into its own screen. They
        // render as long as ONE of them has something to draw — a trio of
        // empty circles says less than the one written absence below, and the
        // empty state is a DOOR, not a dead end. The pipeline records why
        // readiness came back absent on every day it does — which input was
        // missing, how many of your own nights are behind each one — and that
        // diagnostic used to go nowhere but a Firebase breadcrumb. It belongs
        // one tap away, on the Readiness screen: a wall of per-input
        // diagnostics on Home makes the app read as broken.
        if (mask || d.failedRings.isNotEmpty || RingTrio.has(d, noScores: VitalsOnlyMode.instance.on))
          RingTrio(
            key: const ValueKey('home-rings'),
            d: d,
            noScores: VitalsOnlyMode.instance.on,
            onSync: isToday && noBandCard(c, l) == null ? _syncOf(c) : null,
            onOpen: (k) => go(
                c,
                switch (k) {
                  // A past day's rings open that day's screens: the number
                  // tapped and the number shown must be the same day's.
                  HomeRingKind.recovery =>
                    ReadinessDetail(day: isToday ? null : _day,
                  ),
                  HomeRingKind.strain =>
                    DayStrainDetail(day: isToday ? null : _day,
                  ),
                  // The night the ring was drawn from, not last night. Today
                  // stays null even after the switcher steps back onto it:
                  // today's ring is the held-over night, and only the default
                  // pick resolves to that one.
                  HomeRingKind.sleep => SleepDetail(day: isToday ? null : _day),
                  HomeRingKind.restingHr => isToday || _day == null
                      ? const MetricDetail('resting_hr')
                      : metricDayScreen('resting_hr', _day!),
                  HomeRingKind.hrv => isToday || _day == null
                      ? const MetricDetail('hrv')
                      : metricDayScreen('hrv', _day!),
                }),
          )
        else if (VitalsOnlyMode.instance.on)
          // No resting HR, HRV or sleep to draw. The card below is about the
          // recovery score, which Vitals only does not show: say the vitals
          // are missing, with resting HR's own reason.
          StatusCard(
            l?.homeVitalsNotReadTitle ?? 'No overnight vitals yet',
            presentationText(
                l, _ringOf(HomeRingKind.restingHr, d, l).why ?? '',
                ),
            icon: LucideIcons.heart,
          )
        else
          Builder(builder: (c) {
            final need = needMessageFromNote(d.readiness.note);
            // readinessInputShortfallNote/readinessUnstableBaselineNote off
            // d.absentDiag are the SAME functions and the SAME stored
            // diagnostic readiness_detail.dart's banner uses — not a second,
            // independently-worded explanation — so this card and the detail
            // screen can never say two different things about the same
            // absence.
            final shortfall = need == null
                ? readinessInputShortfallNote(d.absentDiag) ??
                    readinessUnstableBaselineNote(
                        d.absentDiag?['note']?.toString(),
                            )
                : null;
            return StatusCard(
              isToday
                  ? (l?.homeReadinessNotScoredTitle ??
                      'Recovery is not scored today')
                  : (l?.readinessDetailNotScoredTitle ??
                      'Recovery is not scored'),
              need != null
                  ? (l?.homeReadinessNeedBody(need) ??
                      '$need to know what normal looks like for you.')
                  // Was "Needs a night of beat-to-beat data, plus your own
                  // history to compare it to" — a cause, stated for every
                  // absence the note convention did not cover. The door below
                  // is what actually answers it.
                  : shortfall ??
                      whyFromNote(d.readiness.note) ??
                      (l?.homeReadinessNoReason ?? 'No reason recorded.'),
              fix: l?.homeSeeWhatWasMissing ?? 'See what was missing',
              icon: LucideIcons.batteryCharging,
              onFix: () =>
                  go(c, ReadinessDetail(day: isToday ? null : _day)),
            );
          },
              ),

        const SizedBox(height: S.x3),
      ],
      if (!bare) ...[
        const _RecoveryStallCard(),
        const DetectedActivitiesCard(),
        const CommunityNudge(),
      ],
      if (!bare) ...[

        // ── the rollup was withheld, not absent ──
        if (stale != null) ...[const SizedBox(height: S.x3), Slow(section: HomeSection.core, child: stale)],

        // ── at a glance ──
        // First, in the first weeks too: resting HR, steps and the night's
        // sleep are real from night one, so they lead and the "what arrives
        // when" card follows them.
        Section(l?.homeAtAGlance ?? 'At a glance',
            _glance(c, d, isToday: isToday, pending: mask),
            key: const ValueKey('home-glance'),
            ),
        if (firstWeeks) ...[
          const SizedBox(height: S.x3),
          Slow(section: HomeSection.core, child: firstWeekCard(c,
              days: _days.length,
              nightSeen: !d.sleepMin.isEmpty ||
                  d.heldOverNight != null ||
                  _days.length > 1,
              strainScored: !d.strain.isEmpty,
              recoveryNightsLeft: recoveryNightsLeft,
                ),
              ),
        ],

        // ── today's plan: only what the app can actually stand behind ──
        // Skipped on a past day — "3,000 steps left" or "aim for 11.4
        // strain" about a day already over is an instruction, not a fact.
        // No-scores mode: a strain target is a score, so no plan at all.
        if (isToday && !VitalsOnlyMode.instance.on)
          Section(l?.homeTodaysPlan ?? "Today's plan", Slow(section: HomeSection.plan,
                  label: l?.homeTodaysPlan ?? "Today's plan",
                  child: Builder(builder: (c) {
                    final plan = Shown.data<HomeData>(c, HomeSection.plan) ?? d;
                    return failed && plan.planPending
                        ? const Text('?')
                        : _plan(c, p, plan);
                  }),
                ),
                key: const ValueKey('home-plan'),
              )
        // The briefing has no score in it (it is written without them in
        // Vitals only), so its door stays when the plan goes.
        else if (isToday) ...[
          const SizedBox(height: S.x5),
          Slow(section: HomeSection.core, child: _briefingDoor(c, d)),
        ],

        // ── the way into the whole day ──
        //
        // A DOOR, NOT A CARD, and that is what keeps it on the right side of
        // the law at the top of this file. It shows no number, previews no
        // shape and makes no observation — it names a place and goes there.
        // Home decides; the day view is where you go to look, and until this
        // row existed the only ways in were two screens deep.
        const SizedBox(height: S.x5),
        detailLinkRow(c, LucideIcons.chartGantt,
            l?.homeBreakdownTitle ?? 'Breakdown of your day',
            l?.homeBreakdownSubtitle ?? 'Hour by hour',
            () => go(c, DayTimelineScreen(day: _day)),
            ),
      ],


      // ── the next alarm: a door, same as the one above ──
      // Only on a bare day: otherwise it is a tile in "At a glance", and the
      // same alarm twice on one screen is one too many.
      if (isToday && bare)
        if (alarmArmOfContext(c) case final (DateTime?, AlarmArmState) a) ...[
          const SizedBox(height: S.x3),
          alarmDoor(c, a.$1, a.$2),
        ],
      // The coach, set up or not, on every ordinary or bare today.
      if (isToday) ...[
        const SizedBox(height: S.x4),
        coachChip(c)],
      // The Today guide starts on the strain ring, which a bare past day does not draw.
      if (isToday) const HelpEntry(topic: GuideTopic.today),
    ],
      ),
    );
  }

  /// The illness watch, on Home, at amber as well as red.
  ///
  /// Returns null on every ordinary day — green, or no state at all because the
  /// CUSUM has not got its 7 nights yet. Absence here is silence, not a card
  /// explaining that nothing is wrong: "you are not getting sick" is not an
  /// observation worth a slot, and a watch that renders daily stops being read.
  ///
  /// The tap goes to the resting-heart-rate chart rather than Health's copy of
  /// this card, because the chart is the EVIDENCE — the watch reads that one
  /// series, so the honest answer to "why are you telling me this" is to show
  /// it. Health keeps its own fuller card; this is not a duplicate route to the
  /// same words, it is a shorter road to the number underneath them.
  ///
  /// [today] is the WALL-CLOCK day at build time, not the loaded payload's: a
  /// payload loaded yesterday and rebuilt today with no new sync has aged a
  /// day all the same.
  static List<Widget>? _bodyWatch(BuildContext c, HomeData d, String today) {
    final state = d.illnessState;
    if (state == null || state == 'green') return null;
    // The watch publishes the newest SETTLED night, which after days off the
    // wrist is days old, and the red title carries no date. Same freshness
    // rule as the push: older verdicts live in Observations, not on Home.
    final day = d.illnessDay;
    if (day == null || !isRecentFindingDate(day, today: today)) return null;
    // The night just ended is not settled yet: still arriving
    // (night_in_progress — the ring says "Sleeping…") or being finalised
    // (provisional). The only verdict there is would be an OLDER night's,
    // shown above that ring as if it were last night. The same while a
    // held-over night is actively BUILDING (the band's records arrived, the
    // night is still being worked out). A held-over night with nothing
    // arriving (overnight_state 'missing': the band was not worn or not
    // synced) is not settling — the dated verdict stays, it says which night
    // it is about. Once settled the verdict is still there; it does not
    // expire with this hold.
    if (d.recoveryState == 'night_in_progress' ||
        d.recoveryState == 'provisional' ||
        (d.heldOverNight != null && d.overnightBuilding)) {
      return null;
    }
    final l = AppLocalizations.of(c);

    final sameNight = day == today;
    final z = d.illnessZ;

    return [
      Observation(
        state == 'red'
            ? (l?.homeIllnessRedTitle ?? 'Recent nights add up to a raised resting heart rate')
            : sameNight
                ? (l?.homeIllnessAmberSameNight ?? 'Last night sat outside your normal range')
                : (l?.homeIllnessAmberOtherNight(prettyDay(d.illnessDay, l)) ??
                    'The night ending ${prettyDay(d.illnessDay, l)} sat outside your normal range'),
        z == null
            ? (l?.homeIllnessBodyNoZ ??
                'Your resting heart rate has been above your usual over recent nights. A pattern, not a cause.')
            : (z >= 0
                ? (l?.homeIllnessBodyAbove ??
                    'Recent nights put your resting heart rate above your usual. That night was above it too. A pattern, not a cause.')
                : (l?.homeIllnessBodyBelow ??
                    'Recent nights together put your resting heart rate above your usual, though that night alone was below it. A pattern, not a cause.')),
        advice: l?.homeIllnessAdvice ?? 'Worth noting if it continues past a couple of days.',
        onTap: () => go(c, const MetricDetail('resting_hr')),
      ),
      const SizedBox(height: S.x3),
    ];
  }

  /// Pull to sync. Pull used to re-read the phone's database and nothing
  /// else, while every other wearable app treats it as "sync now". It now
  /// asks the band for its backlog (today only, and only with a band), shows
  /// the same connecting / syncing / analysing card the Sync button does, and
  /// re-reads when the sync returns. A past day just re-reads.
  Widget _readActions(BuildContext c) => ReadingActions(
    failed: _model.failed,
    showBack: _day != null && _day != todayLabel(),
    accent: C.domHome,
    backLabel: AppLocalizations.of(c)?.homeBackToToday ?? 'Back to today',
    onBack: () => _goDay(todayLabel()),
    onRetry: () => _model.refresh(LoadCause.retry),
  );

  Widget _refreshable(Widget list) => LoadingStatus(pending: _model.loading,
      failed: _model.failed, query: _day ?? todayLabel(widget.now),
      userInitiated: _model.cause.requested,
    label: AppLocalizations.of(context)?.tabToday ?? 'Today',
      child: RefreshIndicator(onRefresh: _pullToSync, child: list));

  Future<void> _pullToSync() async {
    AppState? app;
    try {
      app = context.read<AppState>();
    } catch (_) {
      // No AppState above us (goldens): nothing to sync.
    }
    final isToday = _day == null || _day == todayLabel();
    if (app != null && app.hasSource && isToday && widget.data == null) {
      // ponytail: the spinner lets go after 90 s; a long backlog keeps going
      // in the background and the syncing card stays up until it ends.
      try {
        final sync = app.isPaired ? app.syncNow : syncPairedSensors;
        await _tapSync(sync).timeout(const Duration(seconds: 90));
      } catch (_) {
        // A timeout still re-reads what did land.
      }
    }
    await _model.refresh(LoadCause.pullToRefresh);
    if (mounted && widget.data == null) _loadStreak();
  }

  Widget _glance(BuildContext c, HomeData d, {required bool isToday, bool pending = false,
  }) {
    final l = AppLocalizations.of(c);
    // Each ring's tiles draw from that ring's own section.
    final resting = Shown.data<HomeData>(c, HomeRingKind.restingHr) ?? d;
    final activity = Shown.data<HomeData>(c, HomeRingKind.strain) ?? d;
    final cards = <Widget>[];
    final absent = <StatusCard>[];

    void add(Metric m, Widget Function() card, StatusCard? Function() gap, {bool waiting = false,
    }) {
      if (m.isEmpty && !waiting) {
        final s = gap();
        if (s != null) absent.add(s);
      } else {
        cards.add(card());
      }
    }

    // Resting heart rate comes off the SAME overnight block readiness does,
    // and it used to carry a date on its own line for the mornings that block
    // was held over from an older night. It cannot be an older night any more
    // — the loader refuses those — so every tile in this row is today's and
    // none of them needs a date.
    //
    // On a past day every tile is THAT day's, and the trend screen opens on
    // today's window — tapping "11,204" landed on today's count. A past day's
    // tile opens the screen for the day it is showing instead.
    Widget detail(String key) =>
        isToday || _day == null ? MetricDetail(key) : metricDayScreen(key, _day!);

    // No-scores mode: resting HR is a ring right above this, so its tile would
    // be the same number twice on one screen (AGENTS.md §4.10).
    final noScores = VitalsOnlyMode.instance.on;

    // Sleep is a RING now, duration and all — the card here was the same
    // number twice on one screen, and the ring is the one that says what the
    // duration was measured against.
    if (!noScores) {
      add(
        resting.rhr,
        () => SignalCard(LucideIcons.heart, C.red, l?.homeHeartRate ?? 'Heart rate',
          d.failedRings.contains(HomeRingKind.restingHr)
              ? '?'
              : '${resting.rhr.value?.round() ?? ''}',
            unit: 'bpm',
            sub: d.failedRings.contains(HomeRingKind.restingHr)
              ? ''
              : resting.rhrProvisional
                ? _nightWord(d, l)
                : (l?.homeRestingSub ?? 'Resting'),
            muted: resting.rhrProvisional,
            section: HomeRingKind.restingHr, onTap: d.failedRings.contains(HomeRingKind.restingHr)
              ? null
              : () => go(c, detail('resting_hr')),
        ),
        // "no sleep was recorded" was stated as fact, unconditionally — and it
        // was rendered directly beside a Sleep card showing that night's
        // duration. Sleep duration and nocturnal RHR are gated separately: a
        // night staged from the accelerometer with no clean resting window
        // produces exactly that pair.
        // The else-branch used to name the gate — "no stretch of beats clean
        // enough" — which is one of several reasons a scored night yields no
        // resting rate, picked by a human writing copy. Only the branch the
        // screen can actually see is stated; the other defers to the note, or to
        // saying it does not know.
        () => StatusCard.forMetric(l?.homeNoRestingHr ?? 'No resting heart rate',
          resting.rhr,
            why: d.sleepMin.isEmpty
                ? (l?.homeNoRestingHrWhy ??
                    'Resting heart rate is read from sleep, and no sleep was recorded.')
                : '',
        ),
        waiting:
            pending ||
            d.pendingRings.contains(HomeRingKind.restingHr) ||
            d.failedRings.contains(HomeRingKind.restingHr),
      );
    }
    // Steps keeps its tile whether or not a counter reported. Zero steps is a
    // real reading — an unmoved counter — and it renders as 0, not as absence.
    // When nothing counted at all the tile stays and says so in two words,
    // rather than the whole card being replaced by a paragraph about wrist
    // motion: the answer to "how many steps" is short either way.
    cards.add(SignalCard(
      LucideIcons.footprints,
      C.green,
      l?.homeSteps ?? 'Steps',
      d.failedRings.contains(HomeRingKind.strain)
            ? '?'
            : activity.steps.value == null ? (l?.homeStepsNone ?? 'No count') : thousands(activity.steps.value),
      // The sensor rides the line that is already there rather than adding a
      // row: the day is resolved per window now, so "8,412" can be the strap's
      // count, the phone's, or both, and the card has to say which. The split
      // behind a mixed day is on Nerd stats, one tap down.
      sub: d.failedRings.contains(HomeRingKind.strain)
            ? ''
            : activity.steps.value == null
          ? (l?.homeStepsNotRecorded ?? 'Not recorded')
          : [
              if (activity.stepGoal > 0)
                l?.homeStepsPercentGoal(
                        ((activity.steps.value! / activity.stepGoal) * 100).clamp(0, 999).round(),
                      ) ??
                    '${((activity.steps.value! / activity.stepGoal) * 100).clamp(0, 999).round()}% of goal',
              ?stepSensorLabel(activity.steps, l),
            ].join(' · '),
        section: HomeRingKind.strain, onTap: d.failedRings.contains(HomeRingKind.strain)
            ? null
            : () => go(c, detail('steps')),
      trailing: d.failedRings.contains(HomeRingKind.strain) ||
                activity.steps.value == null ||
                activity.stepGoal <= 0
          ? null
          : SizedBox(
              width: 20,
              height: 20,
              child: CustomPaint(
                painter: Ring(
                    activity.steps.value! / activity.stepGoal, C.green,
                    P.of(c).track,
                    stroke: 3, solid: true,
                  ),
              ),
            ),
    ),
    );
    add(
      activity.calories,
      () => SignalCard(LucideIcons.flame, C.orange, l?.homeActiveEnergy ?? 'Active energy',
          d.failedRings.contains(HomeRingKind.strain)
              ? '?'
              : thousands(activity.calories.value),
          unit: 'kcal',
          sub: d.failedRings.contains(HomeRingKind.strain)
              ? ''
              : activity.caloriesTotal.value == null
              ? (l?.homeCaloriesEstimated ?? 'Estimated')
              : [
                  l?.homeCaloriesTotal(thousands(activity.caloriesTotal.value)) ??
                      '${thousands(activity.caloriesTotal.value)} total',
                  l?.homeCaloriesEstimated ?? 'Estimated',
                ].join(' · '),
          section: HomeRingKind.strain,
          onTap: d.failedRings.contains(HomeRingKind.strain)
              ? null
              : () => go(c, detail('calories')),
      ),
      // No `why:`. It said "Needs your weight and age" — and the measured run
      // printed that to a profile carrying both, because energy had gone absent
      // for an entirely different reason that the card never asked for.
      () => StatusCard.forMetric(l?.homeNoEnergyEstimate ?? 'No energy estimate',
        activity.calories,
      ),
      waiting: pending ||
          d.pendingRings.contains(HomeRingKind.strain) ||
          d.failedRings.contains(HomeRingKind.strain),
    );
    // The activity streak: today only, and only once any workout exists.
    final streak = _streak;
    if (isToday && streak != null && streak.hasAnySession) {
      cards.add(StreakHomeCard(streak, onTap: () => openStreak(c, streak)));
    }
    if (noScores) {
      final rrLabel = l?.healthRowRespRate ?? 'Respiratory rate';
      add(
        d.resp,
        () => SignalCard(LucideIcons.wind, C.teal, rrLabel,
            d.resp.value == null ? '' : displayFixed(d.resp.value!, 1),
            unit: 'br/min',
            sub: d.respProvisional
                ? _nightWord(d, l, noScores: noScores)
                : (l?.healthSubAsleep ?? 'Asleep'),
            muted: d.respProvisional,
          section: HomeSection.core, onTap: () => go(c, detail('resp_rate')),
        ),
        () => StatusCard.forMetric(
            l?.healthNoMetric(nounInSentence(l, rrLabel)) ??
                'No respiratory rate',
            d.resp,
        ),
        waiting: pending,
      );
      // Only a device that measures it gives a %: no reading, no tile, and
      // not listed as missing — a WHOOP was never going to have one.
      if (d.spo2.value case final v?) {
        cards.add(SignalCard(LucideIcons.droplet, C.blue,
            l?.wearableRowSpo2 ?? 'Blood oxygen', '${v.round()}',
            unit: '%',
            section: HomeSection.core, onTap: () => go(c, detail('spo2')),
          ),
        );
      }
      final skinLabel = l?.healthRowSkinTemp ?? 'Skin temperature';
      final skin = skinTempText(d.skinTemp, units: unitsOf(c), l: l);
      if (skin == null) {
        if (StatusCard.forMetric(
                l?.healthNoMetric(nounInSentence(l, skinLabel)) ??
                    'No skin temperature',
                metricOf(d.skinTemp),
            )
            case final gap?) {
          absent.add(gap);
        }
      } else {
        cards.add(SignalCard(LucideIcons.thermometer, C.orange, skinLabel,
            skin.value,
            unit: skin.unit,
            sub: d.skinTempProvisional
                ? _nightWord(d, l, noScores: noScores)
                : skin.sub,
            muted: d.skinTempProvisional,
            section: HomeSection.core, onTap: () => go(c, detail('skin_temp')),
          ),
        );
      }
    }
    // The next alarm is not a reading of the day, so only today carries it —
    // "Tomorrow 07:30" under a day already over would be about a different day.
    if (isToday) {
      if (alarmArmOfContext(c) case final (DateTime?, AlarmArmState) a) {
        cards.add(alarmGlanceCard(c, a.$1, a.$2));
      }
    }

    return Column(children: [
      for (var i = 0; i < cards.length; i += 2) ...[
        if (i > 0) const SizedBox(height: S.x3),
        if (i + 1 >= cards.length)
          cards[i]
        else
          // A shrinking subtitle can still occupy two lines after its text
          // fits on one. Match the cards using their laid-out heights.
          // IntrinsicHeight is here for relayout, not sizing: each cell is laid
          // out tight, so without an intrinsic query a card that grows later
          // (the steps dial arriving) overflows its old row height.
          IntrinsicHeight(
            child: Table(
              columnWidths: const {1: FixedColumnWidth(S.x3)},
              defaultVerticalAlignment:
                  TableCellVerticalAlignment.intrinsicHeight,
              children: [
                TableRow(children: [
                  cards[i],
                  const SizedBox.shrink(),
                  cards[i + 1],
                ]),
              ],
            ),
          ),
        ],
        // One card for everything missing, not one card each: a partial
        // night used to stack two or three absence cards and read as broken.
        if (absent.length == 1) ...[const SizedBox(height: S.x3), Slow(section: HomeSection.core, child: absent.single)]
        else if (absent.length > 1) ...[
          const SizedBox(height: S.x3),
          Slow(section: HomeSection.core, child: StatusCard(
            // The glance also renders for a day the switcher stepped back
            // onto, where "today's" names the wrong day.
            isToday
                ? (l?.homeSomeDataMissingTitle ??
                    'Some of today\'s data is missing')
                : (l?.homeSomeDayDataMissingTitle ??
                    'Some of this day\'s data is missing'),
            [
              // Translated part by part: the joined block matches no string.
              for (final s in absent)
                [s.what, s.why, s.fix]
                    .where((t) => t.isNotEmpty)
                    .map((t) => presentationText(AppLocalizations.of(c), t))
                    .map((t) => RegExp(r'[.!?。।]$').hasMatch(t) ? t : '$t.')
                    .join(' '),
            ].join('\n'),
            icon: LucideIcons.circleDashed,
          ),
          ),

        ],
      ],
    );
  }


  Widget _plan(BuildContext c, P p, HomeData d) {
    final l = AppLocalizations.of(c);
    final rows = <Widget>[];

    final stepsLeft = d.steps.value == null || d.stepGoal <= 0
        ? null
        : (d.stepGoal - d.steps.value!).round();
    if (stepsLeft != null && stepsLeft > 0) {
      rows.add(_row(
          p,
          LucideIcons.footprints,
          C.green,
          l?.homeStepsLeft(thousands(stepsLeft)) ?? '${thousands(stepsLeft)} steps left',
          l?.homeMovement ?? 'Movement',
          l?.homeGoalSteps(thousands(d.stepGoal)) ?? 'Goal ${thousands(d.stepGoal)}',
          false,
        ),
      );
    } else if (stepsLeft != null) {
      rows.add(_row(p, LucideIcons.footprints, C.green,
          l?.homeStepGoalMet ?? 'Step goal met',
          l?.homeMovement ?? 'Movement', l?.actionDone ?? 'Done', true,
        ),
      );
    }

    final target = d.strainTarget;
    if (target != null && target['value'] is num) {
      final aim = target['value'] as num;
      // The strain ring is on this screen now, so a row still saying "aim for
      // 11.4" beside a ring reading 14.2 is a plan the day already overtook.
      // Same shape the step goal above it has always had.
      final met = (d.strain.value ?? -1) >= aim;
      rows.add(_row(
          p,
          LucideIcons.zap,
          C.purple,
          met
              ? strainMetTitle(l, target)
              : (l?.homeAimForStrain(displayFixed(aim, 1)) ??
                  'Aim for ${displayFixed(aim, 1)} strain'),
          // Built on a wearable's estimated TRIMP: say so.
          [
            l?.homeTraining ?? 'Training',
            if (target['estimated'] == true) l?.wearableEstimated ?? 'Estimated',
          ].join(' · '),
          met
              ? (l?.actionDone ?? 'Done')
              : '${_fixed1OrEmpty(target['low'])}–'
                  '${_fixed1OrEmpty(target['high'])}',
          met,
        ),
      );
    }

    final need = d.sleepNeedMin.value;
    if (need != null) {
      rows.add(_row(
          p,
          LucideIcons.bedDouble,
          C.blue,
          l?.homeSleepNeedRow(hm(need)) ?? '${hm(need)} of sleep',
          l?.homeTonight ?? 'Tonight',
          d.bedtime.value == null
              ? (l?.homeNeed ?? 'Need')
              : (l?.homeBedTime(clock(d.bedtime.value)) ?? 'Bed ${clock(d.bedtime.value)}'),
          false,
        ),
      );
    }

    final planBody = rows.isEmpty
        ? StatusCard.forMetric(l?.homeNoPlanTitle ?? 'No plan for today yet', d.sleepNeedMin,
                // "none are established yet" is the COLD-START reason, and it
                // is a wrong answer when the baselines exist and are being
                // withheld.
                why: d.insightsStale != null
                    ? (l?.homeNoPlanWhyStale ?? 'Your trends are being updated. This takes a minute after a sync.')
                    : (l?.homeNoPlanWhyNone ?? 'Not enough data for step, strain or sleep targets yet.'),
              ) ??
            const SizedBox.shrink()
        : Surface(
            pad: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x2),
            child: Column(children: [
              for (var i = 0; i < rows.length; i++) ...[
                if (i > 0) Divider(color: p.line, height: 1),
                rows[i],
              ],
            ],
            ),
          );

    return Column(children: [
      planBody,
      const SizedBox(height: S.x3),
      _briefingDoor(c, d),
    ],
    );
  }

  /// The only quick way into [AiBriefingScreen] used to be the notification
  /// that fires when a briefing is ready — dismiss or miss it, and the
  /// screen was two non-obvious taps deep behind Coach's overflow menu
  /// instead (see EDGE-14). Shown unconditionally, not gated on AI/BYOK
  /// being configured: the screen itself already has a graceful
  /// "no model set up" state with its own way to fix that, so gating here
  /// would just duplicate that door rather than simplify anything.
  /// Re-run on every call rather than cached by the caller: Home is kept
  /// alive by the shell's `IndexedStack` (see revision.dart), so a build can
  /// sit for hours without rerunning. Resolving once at build time and
  /// capturing the result in the row's `onTap` closure would let a stale
  /// morning/evening decision — or a briefing written in the background
  /// after that build — survive across the 17:00 boundary until Home
  /// happens to rebuild for an unrelated reason.
  ({BriefingPeriod period, Briefing? briefing}) _resolveBriefingNow(HomeData d,
  ) {
    final period = currentBriefingPeriod(DateTime.now());
    final own = BriefingStore.read(period, day: d.dayId);
    final morning = period == BriefingPeriod.morning
        ? own
        : BriefingStore.read(BriefingPeriod.morning, day: d.dayId);
    return resolveBriefingToShow(period, own, morning);
  }

  Widget _briefingDoor(BuildContext c, HomeData d) {
    final l = AppLocalizations.of(c);
    final cached = _resolveBriefingNow(d).briefing;
    return detailLinkRow(
      c,
      LucideIcons.sparkles,
      l?.homeBriefingTitle ?? 'Briefing',
      cached?.oneLiner == 'Nothing stood out tonight.'
          ? uiText(c, cached!.oneLiner)
          : cached?.oneLiner ?? (l?.homeBriefingSubtitleEmpty ?? 'Tap to write today\'s summary'),
      () async {
        // Resolved fresh at tap time via _resolveBriefingNow, not read from
        // the value above — see that method's doc for why.
        //
        // Writing a briefing (BriefingStore.write, in briefing_engine.dart)
        // does not bump AppState.insightsRevision, so RevisionReload's
        // automatic reload never fires for it — awaiting the route and
        // reloading on return is the only way this row picks up a briefing
        // written during the visit instead of showing stale/empty text until
        // some UNRELATED revision bump happens to refresh Home.
        final screen = AiBriefingScreen(period: _resolveBriefingNow(d).period);
        await Navigator.of(c).push(
            themedRoute<void>((_) => screen, name: screen.runtimeType.toString()),
        );
        if (mounted) reload();
      },
    );
  }

  Widget _row(P p, IconData i, Color col, String title, String kind,
          String meta, bool done,
  ) =>
      Builder(builder: (c) {
        // At large text the right-hand column would squeeze the title to a few
        // characters, so it goes under the title instead.
        final big = bigText(c);
        final side = Text(meta,
            textAlign: big ? TextAlign.start : TextAlign.right,
            style: F.cap.copyWith(
                color: done ? p.on(C.green) : p.ink3,
                fontWeight: done ? FontWeight.w600 : FontWeight.w400));
        return Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x3),
        child: Row(children: [
          Container(
            width: 34,
            height: 34,
            decoration:
                BoxDecoration(color: p.wash(col), borderRadius: R.rSm),
            child: Icon(i, size: 16, color: p.on(col)),
          ),
          const SizedBox(width: S.x3),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(kind, style: F.over.copyWith(color: p.ink3)),
                  const SizedBox(height: 2),
                  Text(title, style: F.body.copyWith(color: p.ink)),
                  if (big) ...[const SizedBox(height: 2), side],
                ],
          ),
          ),
          if (!big) ...[const SizedBox(width: S.x2), side],
        ]),
        );
      });
}

/// What happens in the first weeks, with the counts the pipeline actually
/// gates on: sleep after the first night, strain once [quietHrrMinDays] earlier
/// days give it a resting level, recovery once [readinessCompositeMinBaseline]
/// earlier nights give it a normal range. Read from the analytics constants so
/// the card cannot drift from the gate.
Widget firstWeekCard(BuildContext c,
    {required int days,
    required bool strainScored,
    int? recoveryNightsLeft,
    // Nights actually folded into the resting HR baseline: what the usual
    // range needs, not the days recorded. Null falls back to the day count.
    int? usualNights,
    // Whether a night has actually been scored; a day with only daytime data
    // is not one. Null falls back to the day count.
    bool? nightSeen,
}) {
  final slept = nightSeen ?? days > 0;
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  final strainDay = quietHrrMinDays + 1;
  final recoveryNight = readinessCompositeMinBaseline + 1;
  Widget step(bool done, String text) => Semantics(
        // The tick is drawn, so it is also said.
        label: done ? (l?.homeFirstWeekDone(text) ?? 'Done: $text') : text,
        excludeSemantics: true,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: S.x2),
          child: Row(children: [
            Icon(done ? LucideIcons.circleCheck : LucideIcons.circle,
                size: 18, color: done ? p.on(C.green) : p.ink3,
          ),
            const SizedBox(width: S.x3),
            Expanded(
                child: Text(text, style: F.body.copyWith(color: p.ink)),
          ),
          ],
      ),
        ),
      );
  return Surface(
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(l?.homeFirstWeekTitle ?? 'Your first weeks',
          style: F.head.copyWith(color: p.ink),
        ),
      const SizedBox(height: S.x2),
      step(slept, l?.homeFirstWeekWear ?? 'Wear your device tonight'),
      step(slept,
          l?.homeFirstWeekSleep ?? 'Sleep: the morning after your first night',
        ),
      // Settings › Vitals only: the milestones are the readings and the
      // usual range they are read against, never a score's start.
      if (VitalsOnlyMode.instance.on) ...[
        // A Pebble 2 SE has no HR sensor, and nothing tells it from a
        // Pebble 2 before a night has synced: a Pebble is not promised one.
        step(slept,
            _activeWearableAdapter(c) == kPebbleFamily
                ? (l?.homeFirstWeekVitalsHrSensor ??
                    'Resting HR, if your watch has a heart-rate sensor: the morning after your first night')
                : (l?.homeFirstWeekVitals ??
                    'Resting HR, and HRV if your band records it: the morning after your first night'),
          ),
        // The range folds only nights before the one shown, so the first night with 14 earlier ones is 15.
        step(usualNights != null ? usualNights >= kUsualMinDays : days > kUsualMinDays,
            l?.homeFirstWeekUsualRange(kUsualMinDays + 1) ??
                'Your usual range: from night ${kUsualMinDays + 1}',
          ),
      ] else ...[
      step(strainScored,
          l?.homeFirstWeekStrain(strainDay) ?? 'Strain: from day $strainDay',
          ),
      // The live countdown when the pipeline says how many nights are left;
      // the static "from night N" only before it has said anything.
      step(
          false,
          recoveryNightsLeft != null
              ? (l?.homeRecoveryStartsIn(recoveryNightsLeft) ??
                  'Recovery starts in $recoveryNightsLeft nights')
              : (l?.homeFirstWeekRecovery(recoveryNight) ??
                  'Recovery: from night $recoveryNight, once it knows your normal'),
          ),
      ],
      const SizedBox(height: S.x1),
      Text(l?.homeFirstWeekSoFar(days) ?? '$days days recorded so far',
          style: F.cap.copyWith(color: p.ink3),
        ),
    ],
    ),
  );
}

/// The coach's one door on Today. It used to be an icon that appeared only
/// once a model was configured, so a new user never learned there was a
/// coach. Not set up, the chip says what it is for and opens the setup.
Widget coachChip(BuildContext c) {
  final p = P.of(c);
  final l = AppLocalizations.of(c);
  final ready = coachReady(c);
  final text = ready
      ? (l?.homeAskCoach ?? 'Ask the coach')
      : (l?.homeCoachSetUpChip ?? 'Set up the coach');
  return Align(
    alignment: Alignment.centerLeft,
    child: Pressable(
      semanticLabel: text,
      onTap: () => go(c, ready ? const CoachScreen() : const CoachSetup()),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x3),
        decoration:
            BoxDecoration(color: p.wash(kCoachAccent), borderRadius: R.rPill,
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(LucideIcons.sparkles, size: 16, color: p.on(kCoachAccent)),
          const SizedBox(width: S.x2),
          Flexible(
            child: Text(text,
                style: F.cap.copyWith(
                    color: p.on(kCoachAccent), fontWeight: FontWeight.w600,
                ),
              ),
          ),
        ],
        ),
      ),
    ),
  );
}
