# Design: Opt-in Auto Wake Window for OpenStrap Edge

- **Tracking issue:** `OpenStrap/edge#1544`
- **Research input:** a prior microphone/audio vs. wearable evaluation ruled out
  microphone/audio (`0.553` phase AUC, `36.6 min` streaming onset MAE, `97.6%`
  Android 14+ background mic blocks) and confirmed that **wearable 1 Hz HR +
  accelerometer (`decoded_onehz`)** achieves `0.945` onset AUC and resolves the
  17–259 min onset lag seen in live HR-only detection.
- **Status:** Agreed (2027-01-02), scope reduced after maintainer feedback on
  `OpenStrap/edge#1544`: ship **one mode first — max sleep for free days**,
  with no floor and no one-off "Latest tonight" cap. The workday/latest-time
  mode follows once this proves itself.

---

## 1. Goal & Product Principles

Auto Wake is a **strictly opt-in** alarm mode that derives the morning wake window from **detected sleep onset + personal sleep need** instead of a fixed wake time, while keeping Edge's core guarantee: **the strap itself always holds a real fallback `SET_ALARM`**.

1. **Strictly opt-in, no hidden defaults.** Off by default. Enabling Auto Wake requires the user to explicitly pick active weekdays, an emergency fallback time, max sleep, and a smart-wake window choice. Until those are chosen, Save/Enable stays disabled.
2. **Guaranteed fallback first.** Before sleep onset is known, the strap holds the user-set emergency fallback. After accepted onset detection, the strap is re-armed to the computed deadline (`SET_ALARM`). Inside `[windowStart, deadline)`, Edge's existing `_checkSmartWake` may send an early extra buzz (`engine.runAlarm()`) and **never** disarms, shortens, or moves the strap's fallback. If BLE dies, the phone reboots, or data is thin, the strap still fires.
3. **Honest metrics, zero fabrication (`AGENTS.md` §3.3).**
   - Sleep need comes from Edge's existing `sleep_need_min`. If no personal need has been learned yet, Auto Wake uses an explicit `480 min` (`8 h`) fallback flagged `sleepNeedIsEstimate: true` and visibly labelled as an estimate in the UI.
   - No hardcoded resting-HR default (`DEFAULT_REST_BPM = 60` is dropped). Onset detection uses personal trailing RHR when available, or within-night relative HR + immobility; when data is thin/gappy/ambiguous it **abstains** (`null`) and leaves the emergency fallback untouched.
4. **Collision transparency.** If a fixed alarm (`alarms` table) and an Auto Wake rule fall on the same morning (same noon-to-noon night window), the **earlier** target wins and the Alarm screen explains why. Nothing is silently overridden.
5. **Local-first, zero new network calls.** No `PRIVACY.md` impact, no `RECORD_AUDIO` permission, no live 1 Hz BLE stream held overnight, no `kAlgoVersion` bump (`day_result` / `metric_series` are untouched).
6. **Reuse, don't duplicate (`AGENTS.md` §3.8).** Reuses `decoded_onehz`, `lib/state/smart_wake.dart` (`likelyLightSleep`, `ConfounderProfile`), `BandPromptPolicy` / `HighFreqWakeWindow`, `AlarmConfirmation` / `AlarmArmState`, and `day_label.dart`.

---

## 2. Phase 1: One Mode — Max Sleep for Free Days

The first release models **only** `maxSleep` ("sleep my sleep need, up to max
10 h"), as requested by the maintainer on `OpenStrap/edge#1544`. The
workday/latest-time mode is deliberately deferred until this mode works well.

1. **Max sleep duration (free-day mode):**
   - User picks active weekdays + **Max sleep** (e.g. `10 h`) +
     **Emergency fallback time** (e.g. `10:00`, explicitly labelled *"Stays
     armed until sleep onset is detected and the computed wake time replaces
     it"*) + Smart Wake window. A disconnect does not restore the fallback
     after a trusted onset has already re-armed the computed deadline.
   - Before onset (or if onset is **untrusted** due to a BLE gap / missing
     awake evidence): strap holds `emergencyAt` untouched.
   - After a **trusted** onset: cap is `onset + maxSleep`; the computed
     deadline can be earlier or later than `emergencyAt` (it is the free-day
     sleep target, with `emergencyAt` as the pre-onset/disconnect fallback).
   - No floor ("not before") and no one-off "Latest tonight" cap in phase 1.

**Synergy with fixed alarms:** A user with fixed Mon–Fri `07:30` alarms in
`alarms` and one Auto Wake rule in `maxSleep` mode (`10 h`, emergency `10:00`,
every day) gets both behaviours:
- On **workdays**, late bedtimes are capped by the fixed `07:30` alarm (earlier
  wins), while early bedtimes let Auto Wake wake earlier once sleep need is
  met.
- On **free days** (no fixed alarm), Auto Wake lets the user sleep their sleep
  need up to `maxSleep`, with `10:00` as the hardware safety net.

---

## 3. Keep vs. Drop (Rethink from NOOP)

| Capability | Decision | Rationale |
|---|---|---|
| Opt-in weekdays, `maxSleep` cap, emergency fallback | **Keep** | Core value & safety model |
| Smart wake window (`15/30/45/60 min`) + capped-window floor (`30 min` / `5 min` min) | **Keep** | Avoids 5-min squeeze when cap cuts into sleep need; matches Edge's Smart Wake chips |
| `KEEP_PLAN_AFTER = 90 min` false-onset discard | **Keep** | Getting up `< 90 min` after tentative onset restores emergency fallback; brief night waking after `>= 90 min` keeps plan |
| Workday `latestTime` mode | **Defer** | Maintainer asked for one mode first; add once max-sleep mode works well |
| Optional wake **floor** | **Defer** | Maintainer asked to leave it out of the first mode |
| One-off **"Latest tonight"** cap | **Defer** | Maintainer asked to leave it out of the first mode |
| Single Auto Wake rule in MVP | **Keep (MVP)** | Smallest upstream diff, zero SQLite migration; multi-rule can extend JSON schema later if requested |
| Microphone / audio features | **Drop** | Issue #1: `0.553` phase AUC, `36.6 min` streaming MAE, `97.6%` Android 14+ background mic block, privacy friction |
| All-night 1 Hz live BLE HR stream | **Drop** | Replaced by Edge's 15-min history backfill (`decoded_onehz` HR + accel) — `0.945` onset AUC & minimal battery cost |
| Hardcoded `DEFAULT_REST_BPM = 60` | **Drop** | Violates `AGENTS.md` §3.3 (never fabricate) |
| Auto-learned "usual onset" moving the emergency fallback | **Drop** | Violates explicit, predictable safety fallback |
| Phone audio alarm / snooze / custom back-to-sleep / nap alarm | **Drop** | Edge is a strap-alarm app and already has `stay_awake.dart` (`alarm.back_to_sleep_enabled`) |

---

## 4. Data Model & Storage (Additive, Zero Schema Bump)

### 4.1 Configuration — travels in backups (`SharedPreferences`)

Stored under one versioned JSON key `'alarm.auto_wake_config'` (registered as `'string'` in `kPrefTypes` in `lib/data/backup_extras.dart`). Existing SQLite `alarms` table (`schemaVersion`), merge logic, Siri integration, and legacy mirrors remain untouched.

```dart
class AutoWakeConfig {
  final int version;                // 1
  final bool enabled;               // default: false (strictly opt-in)
  final int weekdaysMask;           // bit 0=Mon..6=Sun (same mask as AlarmItem)
  final int? emergencyHour;         // 0..23; required before enabled=true
  final int? emergencyMinute;       // 0..59; required before enabled=true
  final int? maxSleepMinutes;       // 480..720 (8h..12h) in UI, >= 360 valid
  final int? smartWindowMinutes;    // 0 / 15 / 30 / 45 / 60; required before enabled=true
}
```

Validation gate: `config.isComplete` is `true` iff `weekdaysMask != 0 && emergencyHour != null && emergencyMinute != null && smartWindowMinutes != null && maxSleepMinutes != null && maxSleepMinutes! >= 360`. Incomplete configs cannot be enabled or armed. The deferred workday mode can add a `capMode` field in a later config version without a SQLite migration.

### 4.2 Ephemeral Night State — local-only (`kPrefsNotBackedUp`)

Mirrors `alarm_epoch`, `alarm_remote_id`, and `smart_wake_fired_epoch` in `lib/data/backup_extras.dart`:

| Key (`kPrefsNotBackedUp`) | Purpose | Invalidation |
|---|---|---|
| `auto_wake.active_plan` | JSON of tonight's computed `AutoWakeActivePlan`: `nightDayLabel` (local wake morning `'YYYY-MM-DD'`), `onsetTsSec`, `trusted`, `windowStartEpoch`, `deadlineEpoch`, `emergencyEpoch`, `sleepNeedMin`, `sleepNeedIsEstimate`, `armedRemoteId`, `rearmedToDeadline` | Cleared when `nightDayLabel` passes (a plan whose deadline or fallback is still ahead stays valid past local noon until then), band is forgotten/replaced (`armedRemoteId != paired.remoteId`), config changes/disables, false-onset discard triggers, or alarm fires |
| `auto_wake.spent_night` | Local calendar date (`'YYYY-MM-DD'`) of the wake whose alarm already fired — the same identity the resolver keys Auto Wake mornings by | Prevents Auto Wake from arming a second alarm (e.g. the fallback after the planned deadline, or after an earlier fixed alarm) on the same morning; an afternoon alarm spends only its own day, never the next morning's Auto Wake |

---

## 5. Plan Math & Onset Detection (Pure Dart: `lib/state/auto_wake.dart`)

Zero Flutter, BLE, or SQLite imports — 100% deterministic and unit-testable.

### 5.1 Wake Window Computation (`computeAutoWakePlan`)

Given accepted `onset` (`DateTime` local), `trusted` (`bool`), `sleepNeedMin`
(from Edge's `sleep_need_min`, else `480` with `isEstimate: true`),
`emergencyAt` (local calendar instant on the wake morning), `maxSleepMinutes`,
and `smartWindowMinutes` (`W`):

1. `earliest = onset + sleepNeedMin`
2. `rawDeadline = earliest + W`
3. **Untrusted onset:** `deadline = emergencyAt`, `windowStart = emergencyAt`, and the
   caller never locks/re-arms the plan — the strap keeps the emergency fallback.
4. **Trusted onset hard cap:** `cap = onset + maxSleepMinutes`
5. `deadline = min(rawDeadline, cap)`
6. **Preserve light-sleep window when capped:**
   - If `W > 0`:
     - `cappedWin = min(W, 30)` (`kAutoWakeCappedWindowMinutes = 30`)
     - `windowStart = min(earliest, deadline - cappedWin)`
     - `windowStart = min(windowStart, deadline - 5)` (`kAutoWakeMinWindowMinutes = 5`, clamped `<= deadline`)
   - If `W == 0`: `windowStart = deadline`.
7. **Safety sanity guard:** If `deadline <= now + 5 min`, do **not** send a past/imminent `SET_ALARM`; leave the currently armed fallback intact.

All wall-clock anchors (`emergencyAt`, `eveningStart`) use local
`DateTime(y, m, d, h, min)` calendar arithmetic (DST-safe, never `+ 86400 s`),
and night keys use `dayLabelOf()` from `lib/data/day_label.dart`.

### 5.2 Retrospective Onset Detection from `decoded_onehz`

To avoid pulling ~28,800 raw 1 Hz rows onto the UI isolate (`AGENTS.md` §3.10 / §4.4) and without SQLite math extensions (`SQRT` is unused in `db.dart`), `LocalDb` runs one lightweight 1-minute SQL aggregate (~480 rows for 8 h):

```sql
SELECT
  (rec_ts / 60) * 60 AS min_ts,
  COUNT(*) AS n,
  AVG(hr) AS hr_mean,
  AVG(ABS(ax*ax + ay*ay + az*az - 1.0)) AS accel_dev,
  (AVG(ax*ax) - AVG(ax)*AVG(ax))
    + (AVG(ay*ay) - AVG(ay)*AVG(ay))
    + (AVG(az*az) - AVG(az)*AVG(az)) AS accel_var
FROM decoded_onehz
WHERE device_id = ? AND rec_ts >= ? AND rec_ts <= ?
  AND hr IS NOT NULL AND hr > 30 AND hr < 200
  AND ax IS NOT NULL AND ay IS NOT NULL AND az IS NOT NULL
GROUP BY (rec_ts / 60)
ORDER BY min_ts ASC
```

The `device_id` filter keeps the aggregate on the primary band (`''`): an
imported second device (e.g. an overlapping Polar Loop recording) must never
contribute samples or accel variance to the armed strap's minute buckets.

Pure detector `detectSleepOnset(List<AutoWakeMinuteBucket> buckets, {double? personalRhr, required DateTime eveningStart, required DateTime now})`:

1. **Night range gate:** Only scan buckets from `eveningStart` (`20:00` local on the evening before the wake morning) onward — afternoon naps are excluded.
2. **Valid minute:** `n >= 30` valid 1 Hz samples.
3. **Asleep window (20 consecutive minutes starting at `t`):**
   - `>= 16` valid minutes in `[t, t + 20m)`, no internal gap `> 5 min`.
   - **Immobility:** `>= 85%` of valid minutes have `accel_dev < 0.05` (≈ `ENMO < 0.025 g`) AND `accel_var < 0.004`, with `max accel_dev < 0.14`.
   - **Calm low HR:**
     - When `personalRhr != null` (median of `LocalDb.trailingSeriesValues('rhr', 14)`, `>= 3` nights): window median `hr_mean <= personalRhr + 8 bpm` AND 90th percentile `<= personalRhr + 16 bpm`.
     - When `personalRhr == null` (new user): require `>= 15` valid pre-sleep awake minutes in `[eveningStart, t)` and `windowMedianHr <= awakeMedianHr - 4.0 bpm` (never invent `60 bpm`).
4. **Trust flag (`trusted`):** `true` iff `>= 10` valid minutes in `[t - 60m, t)` showed clear wakefulness (`accel_dev >= 0.08` OR `accel_var >= 0.015` OR `(personalRhr != null && hr_mean >= personalRhr + 12)`) with no data gap `> 10 min` immediately before `t`.
5. **False-onset / got-back-up guard:** Scan `[t + 20m, min(now, t + 90m)]`. If `>= 10` minutes in any 15-min span show sustained wakefulness (`accel_dev >= 0.10` AND `(personalRhr == null || hr_mean >= personalRhr + 15)`), reject `t` and keep scanning (if already re-armed to a plan, revert strap to `emergencyAt` and clear `active_plan`). After `90 min` of sleep (`KEEP_PLAN_AFTER`), brief night wakings keep the plan; a late backfill that completes the first-90-minute validation span is still evaluated.
6. **Abstain on ambiguity:** Missing/thin data or no qualifying window ⇒ return `null` ⇒ strap stays on `emergencyAt`.

---

## 6. Single Active Wake Context Resolver & State Machine

### 6.1 One Source of Truth (`resolveActiveWakeContext`)

Every wake consumer calls **one pure resolver** so Alarm UI, Home glance card, strap arming (`AppState` & `background_sync.dart`), `_checkSmartWake`, and `HighFreqWakeWindow` can **never** disagree:

```dart
enum WakeSource { none, fixed, autoEmergency, autoPlanned }

class ActiveWakeContext {
  final WakeSource source;
  final DateTime? targetArmAt;       // exact instant armed on the strap (SET_ALARM)
  final DateTime? smartWindowStart;  // null when smart wake is off or pre-onset emergency
  final DateTime? smartWindowEnd;    // equals targetArmAt when smart window is active
  final int smartWindowMinutes;      // 0 for autoEmergency or fixed with smart=0
  final AutoWakeActivePlan? autoPlan;// non-null when source == autoPlanned
  final WakeCollision? collision;    // non-null when fixed & auto share the same morning
  final bool needsOnsetWatch;        // true during evening/night while waiting for onset
}
```

**Collision rule:**
- Compare `nextFixed = nextAlarmHit(alarms, now)` against Auto Wake's candidate for the upcoming morning (`plan.deadline` if an armable trusted plan exists, else `emergencyAt`).
- When both fall in the same noon-to-noon night window, the **earlier `targetArmAt` wins** and `collision` surfaces both times + winner to the UI.
- If onset is later detected and `plan.deadline` becomes earlier than the fixed alarm, the resolver switches to `autoPlanned`, re-arms the strap to `plan.deadline`, and updates the collision note.

### 6.2 Overnight Data Collection & Battery Discipline

- **Before onset (`needsOnsetWatch == true`, from `20:00` local until onset locks or `emergencyAt`):**
  - Reuses Edge's **15-minute historical offload cadence** (`900 s` interval, `2 h` renewable lease via `BandPromptPolicy` — identical to `kIosBackgroundPromptIntervalSeconds` / `kIosBackgroundPromptLease`, strictly below WHOOP gen5's `28,800 s` ceiling).
  - Each completed historical backfill (foreground or headless) runs the SQL minute-bucket query + `detectSleepOnset`.
  - If BLE was disconnected all evening and reconnects at 04:00, the first offload drains flash into `decoded_onehz`, reconstructs the true onset in one pass, and re-arms the strap.
- **After onset locks (`source == autoPlanned`):**
  - Onset-watch prompt turns off.
  - Existing `HighFreqWakeWindow` takes over at `windowStart - 45 min` (`preSyncLead`) with 61 s prompts for `_checkSmartWake` (`likelyLightSleep` v2 with journal `ConfounderProfile` + 10th-percentile 3 h HR baseline + late-window protection).

---

## 7. UI / UX in Edge's Design System (`lib/ui2/profile/alarm.dart`)

Uses existing tokens only (`P.of(c)`, `C.*`, `F.*`, `S.*`, `R.*`, `Surface`, `Section`, `SetRow`, `Pill`, `StatusCard`, `BigButton`, `Motion`). All copy lives in `lib/l10n/app_*.arb`.

1. **Entry point (off by default):** Compact `Surface` card below Alarms with `SetRow` (*"Auto Wake"* — *"Off · Wake based on your sleep need instead of a fixed time"*). When enabled, summarises active days, max sleep, emergency fallback and the sleep-need readout (`"Sleep need: 7 h 45 min"` or `"8 h 00 min estimate"`).
2. **Setup / Editor Bottom Sheet (matching `_AlarmEditorSheet`):**
   - Weekday chips (Mon–Sun) — required.
   - **Emergency fallback time** picker — required (starts unset `"Choose time"`).
   - **Max sleep** picker (`8 h 00` – `12 h 00`, 15-min steps) — required.
   - **Smart Wake window** (`Off / 15 / 30 / 45 / 60 min` chips) — required choice.
   - Plain-language safety note explaining the untouched strap fallback.
3. **Honest Hero Card States (aligned with `AlarmArmState`):**
   - **`autoEmergency`:** Emergency time + `AlarmArmState` pill + *"Auto Wake · Emergency fallback armed — updates after sleep onset."* only while `AlarmArmState.confirmed && at.isAfter(now)`; otherwise the pending wording (*"Emergency fallback selected — armed once the band confirms it."*) is shown.
   - **`autoPlanned`:** Computed deadline + `AlarmArmState` pill + *"Auto Wake · Asleep since HH:MM · Light-sleep window HH:MM–HH:MM · Guaranteed by HH:MM"* (promise gated on `AlarmArmState.confirmed && at.isAfter(now)`).
   - **Collision:** `StatusCard` stating which alarm is earlier; the *"band holds the earlier one"* wording is gated on a confirmed arm matching the winner, otherwise it says *"The earlier one will be used"*.

---

## 8. Safety & Invariants Matrix

| Edge Case | Guaranteed Behaviour |
|---|---|
| BLE disconnects / app killed / phone reboots | Strap RTC fires armed emergency fallback (or re-armed deadline); `active_plan` stays bound to `armedRemoteId` |
| Band replaced / forgotten | `active_plan` cleared immediately; never leaks to another band |
| Backup restore onto new phone | `alarm.auto_wake_config` restores; `active_plan` & `spent_night` are in `kPrefsNotBackedUp` |
| Thin/missing data or unclear onset | `detectSleepOnset` abstains (`null`) → emergency fallback untouched |
| Late reconnect mid-sleep (no prior awake window) | `trusted == false` → plan never locked; strap keeps `emergencyAt` |
| User gets back up `< 90 min` after tentative onset | Onset discarded → plan cleared and strap re-armed back to `emergencyAt` / earlier fixed alarm |
| `_checkSmartWake` early buzz / throw | `engine.runAlarm()` only; never touches `SET_ALARM` / `DISABLE_ALARM`; `smart_wake_fired_epoch` prevents double buzz |
| Any alarm fires (fixed, emergency or planned) | Its local calendar date is marked spent and the active plan cleared; no second Auto Wake alarm that same morning, and an afternoon alarm never spends the next morning |
| DST spring-forward / fall-back | Local calendar `DateTime(y, m, d, h, min)` for wall-clock anchors; elapsed duration only for `onset + sleepNeed` / `onset + maxSleep` |
| Re-arm BLE write fails | `rearmedToDeadline` remains `false`; UI stays honest (`AlarmArmState.unknown` / previous arm) and retries on next sync |

---

## 9. Test Plan & Upstream MVP Split

1. **Core policy:** `lib/state/auto_wake.dart` + `test/auto_wake_plan_test.dart` + `test/auto_wake_onset_test.dart` (max-sleep plan math, capped window, emergency fallback, arm safety guard, DST-safe anchors, onset HR+accel detection, abstention, false-onset discard).
2. **Storage/resolver/background:** `LocalDb.onehzMinuteBucketsBetween`, `backup_extras.dart` registration, `lib/state/auto_wake_runtime.dart`, `resolveActiveWakeContext` across `AppState`, `background_sync.dart`, `HighFreqWakeWindow`, `BandPromptPolicy`, plus runtime/headless tests.
3. **UI/l10n:** Opt-in Auto Wake editor in `lib/ui2/profile/alarm.dart` + `lib/l10n/app_*.arb` + widget & l10n tests.
4. **Docs/verification:** `docs/FEATURES.md` + real-device verification (Pixel 9 Pro + WHOOP 4.0 built on Zorin PC) before or alongside the upstream PR.
