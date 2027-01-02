# Features

Everything below is computed and stored on your phone.

## Devices

- **WHOOP 4.0, 5.0 and MG:** full support. Every metric below is computed from these.
- **Any standard Bluetooth heart-rate strap:** pairs for workout tracking (heart rate
  and beat timing, stored and shown). Feeding it into recovery and strain is planned.
- **Oura Ring:** experimental. Pairs and syncs the ring's history to the phone; that
  history is stored but doesn't feed any score yet.
- **Polar Loop:** experimental, off by default. Syncs 24/7 heart rate, steps and the
  band's own sleep over Polar's file protocol. It talks to one phone at a time and
  needs a factory reset to go back to the Polar app.
- **Being built:** Garmin, Pebble, Colmi, Ultrahuman, Mi Band and more. The pairing
  screen marks these **Experimental**. They can pair and store what they send, but none
  of it becomes a number in the app until the decoding is confirmed on a real device.

## Health

Heart rate, HRV, sleep staging, recovery/readiness, strain, overnight and daytime stress, an HRV spot-check,
a VO2max estimate, and real-time breathing coherence.

Strain is scored against your own quiet waking heart rate, not a population constant,
so a workout counts the same for a fit person with a low resting HR as for anyone else.
It needs three days of your data before it shows a number. Nightly HRV is RMSSD from one
estimator, and a night where the beat detector over-counts is refused rather than scored.

Air and your nights: with the weather integration on, compares resting heart rate and HRV on
the nights after bad-air days with the nights after clean ones, over the last 92 days.

## Activity

Auto-detected workouts, live workout tracking with GPS routes, heart-rate zones you can
edit, and GPX export. Interval workouts come with quick plans (Tabata and friends), remember
the last plan you ran, and buzz your band at every work and rest change.
A finished outdoor workout gets a one-line note when it was hot,
high up or the air quality was poor, since each can raise heart rate for the same effort. It only explains the numbers, it
never changes them (the heat and air parts need the weather integration, on by default).

Strength progress: every exercise you log sets for gets its own history, with the heaviest
set, the best 1RM estimate, volume per session and most bodyweight reps. For pull-ups, dips and
muscle-ups the estimate counts your body weight and shows the weight you could add. Open it from
**Activity** > **History**, or from an exercise on a finished session. The list under History
opens with this week's sets per muscle group beside last week's: a set counts 1 for the main
muscle and ½ for the ones that help.

Holds: planks, L-sits, levers and the like are logged in seconds. Time one with **Start** and
**Stop**, which logs the set, or type the seconds. Each keeps its longest hold as a record.

Rest between sets: pick it for each exercise, from 15 seconds to 10 minutes. It is remembered for
next time, and the countdown keeps going while the workout is minimised.

Exercise drawings: about half of the exercises show the movement as a two-pose drawing, in the
exercise picker and on the exercise's own page. The rest keep their pictogram.

Routines: save a finished strength workout as a routine, name it, and pick it on the setup
screen next time. Its name, exercises and their order can be changed later, or it can be deleted.

Ghost run: pick an earlier run with a stored route and race it live. A ghost marker moves along
the old route by the old clock, the screen shows the gap in metres and seconds with a mini map,
the band can buzz when the lead changes, and the summary shows where you gained or lost time.

## Guides

Eight live guides in the app show where to find things, such as your heart-rate zones, the
alarm or how to delete a workout. A guide dims the rest of the screen and outlines the
control to tap, on your own data. Start one from **Profile** > **Help**. See
[wiki/Guides.md](wiki/Guides.md).

## Your data, elsewhere

- Writes to **Apple Health** (HealthKit) and **Google Health Connect**: sleep stages,
  resting HR, HRV, respiratory rate, active energy and workouts. Only things the device
  measures, never derived scores, which have no native type. Exports are idempotent, so
  re-deriving a day never duplicates samples.
- Export the entire local SQLite database to a file whenever you like.
- Scheduled local backups, which run when you open the app and one is due. On Android
  you can point them at a folder of your choice.

## Everything else

- Trends and history
- A journal with on-device correlation insights ("what actually moves your numbers")
- Lab results in the unit your lab prints, markers of your own, and CSV import
- Cycle tracking
- A deterministic coach and a bring-your-own-key AI assistant (see
  [guides/AI_COACH.md](../guides/AI_COACH.md))
- A shareable weekly recap
- Home-screen widgets, iOS Live Activities, and Siri shortcuts, including
  [Sync Data](../guides/IOS_SHORTCUTS.md) for on-demand or scheduled sync
- A smart alarm that buzzes the device on a weekly repeating schedule, with a wake
  window that catches you in light sleep
- Opt-in **Auto Wake** (free days): after detecting sleep onset from your band's 1 Hz
  heart rate and movement, moves the band's alarm to your sleep need up to a chosen max
  sleep, with an emergency fallback time that stays armed until a trusted onset is
  detected. Off by default; no wake floor or one-off override yet
- Languages: English, German, Spanish, French, Italian, Hindi, Portuguese (Brazil), Russian, Thai and Chinese

## Known limits

- iOS background sync is best-effort. Apple doesn't give third-party apps a real
  background service, so the OS decides when sync tasks run. Android has no such limit.
- Metrics are approximations based on published research. They are not medical-grade,
  not validated against a lab, and not a diagnosis.
- Not on the App Store or Play Store yet. iOS is a public TestFlight beta; Android is an
  APK from GitHub Releases.
- WHOOP 5.0 and MG support is newer than 4.0's and has had less daily wear. Open an
  issue when something looks wrong.
- Don't switch back and forth between this app and the device maker's app. A firmware
  update pushed from there could change the records this app depends on.
