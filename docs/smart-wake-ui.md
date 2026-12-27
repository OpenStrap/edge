# Smart Wake — surface design notes

Status: 25 December 2026 · branch `feat/smart-wake-ui` (base `main` f1bfd8dd)

What this covers: where the Smart Wake function (v2) appears, what it promises and what
it deliberately does not promise.

## Why

The v2 logic (`lib/state/smart_wake.dart`, PR #630) has been fully wired on `main` since
14 November 2026, but its only control was an English-titled block ("Smart wake window")
at the very bottom of the alarm editor — and it disappeared entirely on one-time alarms.
The key sentences (band fallback, conditions) appeared nowhere in the UI.

## Guardrails (from the gate decision, unchanged)

1. **The band alarm stays sacred.** Nothing in the UI may promise that the alarm fires
   only at the wake time. "Buzzes early during light sleep — still fires at the wake time
   either way" sits right where the window is chosen; the promise on the armed alarm
   appears only when the band confirmed that arm. (Making that confirmation trustworthy —
   it names the epoch it belongs to — lives in the companion PR: "fix(alarm): bind the
   stored arm confirmation to its epoch".)
2. **Honest:** no "wakes you refreshed", only "buzzes earlier in light sleep".
3. **Journal confounders are never named** (no "alcohol detected").
4. **No new detector logic** in this change: detector, window check and fallback are
   untouched.

## Where it shows

| Where | What is new |
|---|---|
| Alarm editor (sheet) | Block titled **"Smart Wake"** (localized in RU/ZH & co. from the `alarmSmartWakeTag` name, e.g. "Умный будильник") with a moon icon; choices **Off · 15 · 30 · 45 · 60 min**; the hint under the chips follows the selection (on: "Buzzes early during light sleep — still fires at the wake time either way." / off: "Off — the alarm wakes you at the set time.") |
| Alarm editor, one-time alarm | instead of silence, one line: "Smart Wake is for recurring alarms. One-time alarms wake at the set time." |
| Alarm screen, armed alarm | **inside the status card** (under the state pill) a moon note with the **interval** — "Smart Wake · 06:00 – 06:30 · may buzz early in light sleep and still fires at the wake time." Only shown when the armed alarm carries a window > 0, and the promise only when the alarm is confirmed **and** still ahead; it drops by itself via `_AlarmTick` once the wake time passes with the screen open. Otherwise the interval only (an elapsed epoch has already fired or been missed). |
| Alarm list | tag "Smart Wake · N min" unchanged (existing) |

## 60 minutes

The choices grow by **60 min**. The existing logic carries it without changes:

- `AlarmItem.fromRow` clamps to `0..120` already.
- `armedSmartWakeWindow` / `inSmartWakeWindow` accept any minute value.
- `HighFreqWakeWindow.planFromRows` computes `preSyncAt = targetWake − (window + 45 min)`
  → 105 min lead for a 60-min window (applies when the `scheduled_alarm` branch is
  selected; an active habitual plan takes priority). Covered in
  `test/high_freq_wake_window_presync_test.dart`.

Deliberate consequence (product decision): with 60 min the band may buzz up to an hour
before the wake time when the detector sees light sleep. The fixed band alarm stays armed
and still fires at the wake time — the early buzz is an extra offer, not a replacement.
Anyone who does not want that picks a shorter window or Off.

## Not included

- **One-time alarms with Smart Wake** (own product decision; detection requires
  `isRecurring`).
- A dedicated Smart Wake screen / status pill in the Sleep tab (follow-up).
- Changes to the detector or thresholds.

## Tests

- `test/ui2_alarm_test.dart`: the 60-min chip is offered and saved; the one-time editor
  shows the explanation instead of the chips; the alarm screen shows the interval
  `06:00 – 06:30` with the promise; no interval without a window; the promise drops when
  the wake time passes on an open screen; German pass over title / hint / one-time line;
  switching a 60-min recurring alarm to one-time zeroes the window.
- `test/high_freq_wake_window_presync_test.dart`: 60-min window → `preSyncAt` 05:15,
  `effectiveLease` 105 min, the lease stays live until the wake time.
- `test/smart_wake_l10n_test.dart` (new): every locale has the Smart Wake keys with the
  same placeholders; the interval formats in every language; no locale falls back to the
  English sentence (DE/EN keep the name "Smart Wake").
- `test/alarm_schedule_test.dart`: `AlarmItem.fromRow` returns 60 min unchanged and
  clamps 180 to 120.
- `test/l10n_no_english_copies_test.dart`: the placeholder-only `alarmSmartWakeRange` and
  the German `alarmSmartWakeRangeOnly` are listed as identical-on-purpose.
