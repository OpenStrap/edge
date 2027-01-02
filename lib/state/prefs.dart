// Prefs — a tiny synchronous façade over SharedPreferences for UI selection
// state (selected tab, per-metric range toggles, etc.). Local-first, no auth.
//
// Screens need to RESTORE a saved selection in initState() without an async gap
// (which would flash the default first). So we keep a cached SharedPreferences
// instance, loaded once at startup via [ensureLoaded] (awaited in main before
// runApp). Reads are then synchronous; writes persist in the background.
//
// If a screen is somehow built before [ensureLoaded] completes, reads fall back
// to the provided default — never throws, never blocks.

import 'package:shared_preferences/shared_preferences.dart';

class Prefs {
  Prefs._();

  static SharedPreferences? _sp;

  /// Load + cache the SharedPreferences instance. Call once before runApp.
  /// Idempotent and best-effort — failures leave reads on their defaults.
  static Future<void> ensureLoaded() async {
    try {
      _sp ??= await SharedPreferences.getInstance();
    } catch (_) {/* reads fall back to defaults */}
  }

  /// Refresh the synchronous cache after a backup restores settings.
  static Future<void> reload() async {
    _sp = await SharedPreferences.getInstance();
    await _sp!.reload();
  }

  /// Whether storage is actually available, i.e. whether a `getX` default is
  /// "the key is unset" or "we cannot see what you chose".
  ///
  /// For a tab index those are the same answer. For a CONSENT they are not:
  /// an on-by-default switch read through unavailable storage would send on
  /// behalf of somebody who turned it off. Anything gating an outbound call
  /// checks this first — see `offLookupAllowed`.
  static bool get loaded => _sp != null;

  // ── synchronous read (fall back to default until loaded) ────────────────────
  static int getInt(String key, int fallback) => _sp?.getInt(key) ?? fallback;
  static String getString(String key, String fallback) =>
      _sp?.getString(key) ?? fallback;
  static bool getBool(String key, bool fallback) =>
      _sp?.getBool(key) ?? fallback;

  /// Null when the key was never set.
  static bool? getBoolOrNull(String key) => _sp?.getBool(key);

  // ── fire-and-forget write (kept in sync with the cache for immediate reads) ──
  static void setInt(String key, int value) {
    _sp?.setInt(key, value);
  }

  static void setString(String key, String value) {
    _sp?.setString(key, value);
  }

  static void setBool(String key, bool value) {
    _sp?.setBool(key, value);
  }

  /// The same write, with SharedPreferences' own acknowledgement handed back —
  /// false when there is no storage, or when the platform refused it.
  ///
  /// For a tab index nobody can be hurt by a write that quietly failed. For a
  /// CONSENT they can: SharedPreferences updates its cache OPTIMISTICALLY and
  /// never rolls it back, so a failed revocation reads as off for the rest of
  /// the session and is back ON at the next launch, with nobody told. The one
  /// caller that must know is `setOffLookupAllowed`.
  /// A THROW is the same answer as a false: the write did not land. Letting it
  /// propagate is worse than useless here — it skips the caller's "we could not
  /// save that" warning and takes out the flow that was asking (the scanner
  /// exits before the camera opens), so the one path that exists to TELL the
  /// person never runs. Failure is reported, never raised.
  static Future<bool> setBoolAcked(String key, bool value) async {
    try {
      return await _sp?.setBool(key, value) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Acknowledged presentation-cache write; refusal never means persisted.
  static Future<bool> setStringAcked(String key, String value) async {
    try {
      return await _sp?.setString(key, value) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// [setBoolAcked] for an int: false when there is no storage or the platform
  /// refused the write, never a throw.
  static Future<bool> setIntAcked(String key, int value) async {
    try {
      return await _sp?.setInt(key, value) ?? false;
    } catch (_) {
      return false;
    }
  }

  // ── selection keys (one namespace; keep them disjoint) ──────────────────────
  /// The five-tab bar's index (Home, Health, Nutrition, Workout, Wellness).
  /// Read once to migrate, never written.
  static const String shellTab = 'ui.shell_tab';

  /// The four-tab bar's index (Today, Sleep, Activity, Health).
  static const String shellTabV2 = 'ui.shell_tab.v2';
  static const String workoutsRange = 'ui.workouts_range';

  /// Automatic local backup: the chosen cadence, and when one last ran.
  static const String backupCadence = 'backup.cadence';
  static const String backupLastRunMs = 'backup.last_run_ms';
  static const String backupFolder = 'backup.folder';
  static const String backupLastError = 'backup.last_error';

  /// Developer mode. Off unless somebody deliberately turned it on — it is a
  /// tool for us, not a feature, so it has no switch in the normal settings
  /// list and nothing reads it except the surfaces it reveals.
  static const String devMode = 'dev.mode';

  /// Minutes past midnight before which habits/journal/check-in still count as
  /// the previous day. 0 (default) = calendar day.
  static const String logDayRolloverMin = 'log_day_rollover_min';
  /// Presets offered in settings, minutes past midnight.
  static const logDayChoices = [0, 120, 180, 240, 300];
  /// Upper bound for a restored or hand-edited value; settings stop at 300.
  static int logDayRolloverMax = 360; // tests widen it to pin the log day
  static int get logDayRollover =>
      Prefs.getInt(logDayRolloverMin, 0).clamp(0, logDayRolloverMax);

  /// Highest activity-streak tier whose unlock sheet has been shown: -1 none,
  /// 0..4 a tier index. Absent means the feature has never run on this install,
  /// which `maybeShowStreakUnlock` seeds silently from history so nobody gets a
  /// celebration for a streak they already had.
  static const String streakTierShown = 'streak.tier_shown';

  /// "Log clear naps automatically" (#625). Absent = off. Holds WHEN it was
  /// turned on, in epoch seconds, so only naps that end after that are logged
  /// without asking: switching it on never rewrites days already past.
  static const String napAutoLogSinceSec = 'activity.nap_auto_log_since_sec';

  /// One-shot: a second framed band's ASK provisioning is requested and should
  /// run at the next start-up, before anything touches flutter_blue_plus (the
  /// only moment the ASK picker can show — see AppState._provisionAdditionalAccessory).
  /// Cleared in a `finally` regardless of outcome.
  static const String kAskAddPendingKey = 'ble.ask_add_pending';

  /// The live-workout HR-zone-crossing haptic: buzz when HR crosses into or
  /// out of [zoneAlertTargetZone]. Off by default — an existing user did not
  /// ask their band to start buzzing mid-run.
  static const String zoneAlertEnabled = 'workout.zone_alert_enabled';

  /// The zone (1..5) the crossing alert watches. Zone 3 by default: a
  /// reasonable "stay in this effort band" target with no session history to
  /// personalise it from.
  static const String zoneAlertTargetZone = 'workout.zone_alert_target_zone';

  /// Notify when live HR is at or above this target (bpm) outside a workout.
  /// One key on purpose: absent or 0 means off, so the switch and the number
  /// can never be saved out of step. No default target; the user picks it.
  static const String hrAlertTarget = 'hr_alert.target';

  /// Epoch ms of the last presented alert, so a restart mid-excursion does not
  /// repeat it. Device-local state, not a setting.
  static const String hrAlertLastFired = 'hr_alert.last_fired_ms';

  /// Pause a run, walk, hike or ride by itself at a standstill and resume once
  /// moving again, from GPS speed. Off by default; read at the tick, so it
  /// takes effect mid-session.
  static const String autoPause = 'workout.auto_pause';

  /// Buzz the band when the heart rate stays raised well after the usual
  /// bedtime. Off by default; the row sits in Settings under the alarm.
  static const String bedtimeGuardEnabled = 'sleep.bedtime_guard_enabled';

  /// After the band alarm fires, buzz again if the heart rate settles back to
  /// a sleeping level. Off by default; the row sits on the alarm screen.
  static const String backToSleepEnabled = 'alarm.back_to_sleep_enabled';

  /// Buzz the band when a ghost race changes hands. On by default; the toggle
  /// sits on the setup screen right under the ghost row.
  static const String ghostBuzz = 'workout.ghost_buzz';
  /// Buzz the band at every work/rest change of an interval session. On by
  /// default: picking an interval workout is asking for cues, and the toggle
  /// sits on that setup screen.
  static const String intervalBuzz = 'workout.interval_buzz';

  /// The last interval plan, "work,rest,rounds" in seconds and rounds, so the
  /// next session opens where the last one left off.
  static const String intervalLast = 'workout.interval_last';

  /// The last weight carried on a ruck, in kg, so the next one opens on it.
  static const String loadCarriedLast = 'workout.load_carried_last';

  /// Saved strength routines, a JSON list of exercise-key lists.
  static const String routines = 'workout.routines';

  /// Rest between strength sets, a JSON map of exercise key to seconds.
  static const String restByExercise = 'workout.rest_by_exercise';

  /// User-starred favorite activities, a JSON list of [Activity.typeKey]s in
  /// display order. Shown first in Activity quick tiles and the picker.
  static const String favoriteActivities = 'workout.favorite_activities';

  /// How a non-WHOOP wearable's numbers are drawn: one number per metric
  /// (default) or ours beside the device's own. A UX choice, not a fact.
  static const String wearableSideBySide = 'ui.wearable_side_by_side';

  /// Whether values we estimate where the wearable gives nothing are shown.
  /// On by default; each carries an "Estimated" label either way.
  static const String wearableShowEstimates = 'ui.wearable_show_estimates';

  /// Settings › Vitals only: true hides the scores on every surface and shows
  /// measured vitals in their place (see `VitalsOnlyMode`). Absent = off, so
  /// nobody's app changes shape without asking.
  static const String vitalsOnly = 'ui.vitals_only';

  /// The person's own note for the AI coach (AI settings): context and how
  /// they want answers, sent in the chat's system prompt. Absent or empty =
  /// no note section. Capped by `kCoachNotesMaxChars` in coach_prompt.dart.
  static const String coachNotes = 'coach_notes';

  /// Last-known WHOOP Heart Rate Broadcast (0x180D) toggle state, scoped per strap.
  static String hrBroadcastFor(String deviceId) =>
      'band.hr_broadcast.$deviceId';

  /// The app version whose "what's new" sheet the user has already seen. Empty
  /// on a fresh install (so a brand-new user is never shown a changelog) and
  /// before this shipped. Advanced on every launch so the sheet is one-time.
  static const String whatsNewSeenVersion = 'ui.whats_new_seen_version';

  /// Local day label (YYYY-MM-DD) on which the "How was yesterday?" prompt was
  /// last shown, so it appears at most once a day. Empty until first shown.
  static const String dailyLogPromptShownOn = 'ui.daily_log_prompt_shown_on';
  /// The finished year whose wrap was watched, so its card leaves Home.
  static const String yearWrapWatched = 'ui.year_wrap_watched';
}
