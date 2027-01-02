// Presentation-only vocabulary. Never pass user-entered text or storage keys.
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart' show NumberFormat;
import '../notify/data_access_alert.dart';
import 'app_localizations.dart';
import 'athlete_type_text.dart';
import 'sweep_text.dart';

String uiText(BuildContext context, String text) =>
    localizedText(AppLocalizations.of(context), text);

/// iOS deletes AccessorySetupKit pairings, bond included and for every app,
/// when OpenStrap is uninstalled, and there is no hook to stop it (#538).
/// Appended to pairing and unpair/reset copy so nobody learns it afterwards.
String withIosUninstallWarning(BuildContext context, String body) =>
    defaultTargetPlatform == TargetPlatform.iOS
        ? '$body\n\n${AppLocalizations.of(context)?.iosUninstallUnpairsWarning ?? "On iOS, deleting OpenStrap also unpairs every band and sensor paired here from the phone, so other apps, including the maker's own, lose them too."}'
        : body;

String journalTagText(BuildContext context, String tag) =>
    localizedJournalTag(AppLocalizations.of(context), tag);

/// Preset journal tags are stable storage keys. Translate them only at the
/// presentation boundary so saved data, AI extraction and correlations keep
/// using the canonical English vocabulary.
String localizedJournalTag(AppLocalizations? l, String tag) {
  if (l == null) return tag;
  return switch (tag) {
    'caffeine' => l.journalTagCaffeine,
    'alcohol' => l.journalTagAlcohol,
    'late meal' => l.journalTagLateMeal,
    'stress' => l.journalTagStress,
    'poor sleep' => l.journalTagPoorSleep,
    'travel' => l.journalTagTravel,
    'screens late' => l.journalTagScreensLate,
    'meds' => l.journalTagMeds,
    'sick' => l.journalTagSick,
    'sauna' => l.journalTagSauna,
    'cold plunge' => l.journalTagColdPlunge,
    'social' => l.journalTagSocial,
    'workout' => l.journalTagWorkout,
    'rest day' => l.journalTagRestDay,
    _ => tag,
  };
}

/// OS notification copy. Producers build titles and bodies as English (they run
/// with no BuildContext, sometimes headless), so the lock screen showed English
/// whatever the app language was. The bodies carry interpolated numbers, which
/// an exact-match lookup can never hit, so those are parsed back here.
String localizedNotificationText(AppLocalizations? l, String text) {
  if (l == null || l.localeName == 'en') return text;
  final slept =
      RegExp(r'^Recovery (\d+), slept (\d+)h (\d+)m\.$').firstMatch(text);
  if (slept != null) {
    return l.notifRecoveryReadySleptBody(int.parse(slept[1]!),
        int.parse(slept[2]!), int.parse(slept[3]!));
  }
  final recovery = RegExp(r'^Recovery (\d+)\.$').firstMatch(text);
  if (recovery != null) {
    return l.notifRecoveryReadyBody(int.parse(recovery[1]!));
  }
  final steps = RegExp(r'^You hit about (\d+) steps — at or above your (\d+) goal\.$')
      .firstMatch(text);
  if (steps != null) {
    return l.notifStepGoalBody(int.parse(steps[1]!), int.parse(steps[2]!));
  }
  final battery =
      RegExp(r'^Your band is at (\d+)%\. Charge it soon\.$').firstMatch(text);
  if (battery != null) {
    return l.notifLowBatteryBody(int.parse(battery[1]!));
  }
  if (text == kDataAccessTitle) return l.notifDataAccessTitle;
  if (text == kDataAccessWeekBody) return l.notifDataAccessWeekBody;
  if (text == kDataAccessDayBody) return l.notifDataAccessDayBody;
  final wearable =
      RegExp(r'^(.+) is at (\d+)%\. Charge it soon\.$').firstMatch(text);
  if (wearable != null) {
    return l.notifWearableLowBatteryBody(
        wearable[1]!, int.parse(wearable[2]!));
  }
  // BatteryForecaster.describe. The clock is already formatted for display
  // (12/24-hour, the locale's AM/PM), so it passes through as text; the rate
  // is re-formatted so de/fr/es/ru get their own decimal separator.
  final rateFormat = NumberFormat('0.0', l.localeName);
  String rate(String s) => rateFormat.format(double.parse(s));
  final drainBefore = RegExp(
    r"^At (\d+(?:\.\d+)?)%/h it runs out around (.+) — before you wake\. Charge it now to keep tonight's sleep\.$",
  ).firstMatch(text);
  if (drainBefore != null) {
    return l.notifBatteryForecastBeforeWakeBody(
        rate(drainBefore[1]!), drainBefore[2]!);
  }
  final drainReserve = RegExp(
    r"^At (\d+(?:\.\d+)?)%/h it runs out around (.+), just after your usual wake time — about (\d+)% left when you get up\. Charge it now to keep tonight's sleep\.$",
  ).firstMatch(text);
  if (drainReserve != null) {
    return l.notifBatteryForecastReserveBody(rate(drainReserve[1]!),
        drainReserve[2]!, int.parse(drainReserve[3]!));
  }
  final drainAfter = RegExp(
    r'^At (\d+(?:\.\d+)?)%/h it runs out around (.+), after your usual wake time\.$',
  ).firstMatch(text);
  if (drainAfter != null) {
    return l.notifBatteryForecastAfterWakeBody(
        rate(drainAfter[1]!), drainAfter[2]!);
  }
  final windDown = RegExp(r'^Your bedtime is around (.+)\. Start slowing down\.$')
      .firstMatch(text);
  if (windDown != null) {
    return l.notifWindDownBody(windDown[1]!);
  }
  final idle = RegExp(
    r'^Nothing above resting effort has been recorded for (\d+) minutes\. If the session is over, finish it from the Workout tab\.$',
  ).firstMatch(text);
  if (idle != null) {
    return l.notifWorkoutIdleBody(int.parse(idle[1]!));
  }
  final hrAlert = RegExp(
    r'^Your heart rate is at or above your (\d+) bpm target\.$',
  ).firstMatch(text);
  if (hrAlert != null) {
    return l.notifHrAlertBody(int.parse(hrAlert[1]!));
  }
  // NotificationCenter.weeklyLookbackFinding: a flag list, or an RHR drift.
  final flagged =
      RegExp(r'^This week flagged: (.+)\. Details live on Health\.$')
          .firstMatch(text);
  if (flagged != null) {
    String part(String p) {
      final m = RegExp(r'^(.+) ×(\d+)$').firstMatch(p);
      if (m == null) return p;
      final n = int.parse(m[2]!);
      return switch (m[1]) {
        'possible illness signs' => '${l.findingPossibleIllnessTitle} ×$n',
        'resting heart rate raised' => l.notifLookbackIllness(n),
        'unusual physiology' => l.notifLookbackAnomaly(n),
        'elevated skin temperature' => l.notifLookbackTemp(n),
        _ => p,
      };
    }
    return l.notifLookbackFlaggedBody(
        flagged[1]!.split(', ').map(part).join(', '));
  }
  final drift = RegExp(
    r'^Resting heart rate ran about (\d+) bpm (higher|lower) late in the week than early\.$',
  ).firstMatch(text);
  if (drift != null) {
    final bpm = int.parse(drift[1]!);
    return drift[2] == 'higher'
        ? l.notifLookbackRhrHigherBody(bpm)
        : l.notifLookbackRhrLowerBody(bpm);
  }
  final stale = RegExp(
    r'^No new data for about (\d+) hours\. Open OpenStrap to reconnect — background sync may have stalled\.$',
  ).firstMatch(text);
  if (stale != null) {
    return l.notifSyncStaleBody(int.parse(stale[1]!));
  }
  // ExceptionNotice.title when a night has several findings.
  final things = RegExp(r'^(\d+) things to look at$').firstMatch(text);
  if (things != null) {
    return l.notifFindingsCountTitle(int.parse(things[1]!));
  }
  if (text == 'Habit') return l.notifHabitTitle;
  if (localizedAthleteTypeChange(l, text) case final changed?) return changed;
  // The evening sweep notification's body is the finding line itself.
  final sweep = sweepText(l, text);
  if (sweep != text) return sweep;
  final bullets = _findingBullets(l, text);
  if (bullets != null) return bullets;
  return localizedText(l, text);
}

/// ExceptionNotice.body when a day has several findings: one
/// "• title — detail" line each. The joined list never matches a whole
/// string, so each finding is translated on its own. A title can itself hold
/// " — " ("Irregular heart rhythm — screen"), so the split is the first one
/// whose title half has a translation. Null when [text] is not such a list.
String? _findingBullets(AppLocalizations l, String text) {
  if (!text.startsWith('• ')) return null;
  const sep = ' — ';
  final lines = text.split('\n');
  if (!lines.every((s) => s.startsWith('• ') && s.contains(sep))) return null;
  String line(String s) {
    final rest = s.substring(2);
    for (var i = rest.indexOf(sep); i >= 0; i = rest.indexOf(sep, i + 1)) {
      final title = rest.substring(0, i);
      final localized = localizedText(l, title);
      if (localized != title) {
        return '• $localized$sep${localizedText(l, rest.substring(i + sep.length))}';
      }
    }
    return s;
  }

  return lines.map(line).join('\n');
}

String localizedText(AppLocalizations? l, String text) {
  if (l == null || l.localeName == 'en') return text;
  final counted = RegExp(r'^(.+) There were (\d+), and it needs (\d+)\.$',
          dotAll: true)
      .firstMatch(text);
  if (counted != null) {
    return l.supplementReasonCount(
        localizedText(l, counted[1]!), counted[2]!, counted[3]!);
  }
  final lowScore = RegExp(
    r"^Recovery scored (\d+), its lowest band\. Taken together, that night's signals sat well below your usual\.$",
  ).firstMatch(text);
  if (lowScore != null) {
    return l.findingLowReadinessScoredDetail(int.parse(lowScore[1]!));
  }
  final hrr = RegExp(r'^(\d+) bpm in 60 s$').firstMatch(text);
  if (hrr != null) return l.activitySummaryHrrValue(hrr[1]!);
  final rating = RegExp(r'^(\d+) of 10$').firstMatch(text);
  if (rating != null) return l.activitySummaryRatingValue(rating[1]!);
  final bridge = RegExp(
    r'^Could not reach the bridge at (.+)\. Check the address and that you are on the same Wi-Fi\.$',
  ).firstMatch(text);
  if (bridge != null) return l.connectedAppsHueNoAnswerAt(bridge[1]!);
  final intervals = RegExp(
    r'^intervals\.icu (?:error (\d+)|(?:wellness push|upload|sign-in) failed \((\d+)\))\.$',
  ).firstMatch(text);
  if (intervals != null) {
    return l.connectedAppsIntervalsError(intervals[1] ?? intervals[2]!);
  }
  // The detail is the server's own words, kept as sent.
  final refused = RegExp(
    r'^(The bridge refused to link|Hue bridge error|Sign-in failed): (.+)$',
    dotAll: true,
  ).firstMatch(text);
  if (refused != null) {
    final detail = refused[2]!;
    return switch (refused[1]!) {
      'The bridge refused to link' => l.connectedAppsHueLinkRefused(detail),
      'Hue bridge error' => l.connectedAppsHueBridgeError(detail),
      _ => l.connectedAppsSignInFailed(detail),
    };
  }
  return switch (text) {
    "intervals.icu rejected that athlete id or API key." =>
      l.connectedAppsIntervalsKeyRejected,
    "intervals.icu did not answer. Try again in a moment." =>
      l.connectedAppsIntervalsNoAnswer,
    "intervals.icu no longer accepts the sign-in. Reconnect in Settings." =>
      l.connectedAppsIntervalsSignInEnded,
    "Sign-in was cancelled." =>
      l.connectedAppsSignInCancelled,
    "Sign-in timed out. Try again." =>
      l.connectedAppsSignInTimedOut,
    "Could not open the browser." =>
      l.connectedAppsNoBrowser,
    "Press the round link button on the bridge, then try again." =>
      l.connectedAppsHuePressAgain,
    "Could not reach the Hue bridge. Are you on the same Wi-Fi?" =>
      l.connectedAppsHueUnreachable,
    "Hue link expired. Link the bridge again." =>
      l.connectedAppsHueLinkExpired,
    "All lights" =>
      l.connectedAppsHueAllLights,
    "Pace" => l.activitySummaryRoutePace,
    "Elevation" => l.activitySummaryElevationTitle,
    "Volume" => l.strengthProgressVolume,
    "Sets" => l.activityLiveSetsListHeader,
    "Laps" => l.activitySummaryLapsTitle,
    "Breathing" => l.sleepDetailBreathing,
    "seconds" => l.activitySummaryUnitSeconds,
    "This workout has no heart rate or route left on the phone to send." =>
      l.activityExportNothingToSend,
    "Location was off, or this activity was not recorded with GPS." =>
      l.activitySummaryNoRouteBody,
    "Could not save the file. Try again." => l.activityExportFailed,
    "Send to intervals.icu" => l.activityIntervalsSendRow,
    "Sending to intervals.icu..." => l.activityIntervalsSending,
    "Sent to intervals.icu." => l.activityIntervalsSent,
    "Could not send to intervals.icu. Check your connection and try again." =>
      l.activityIntervalsSendFailed,
    "Sign in with OpenRouter" => l.coachSignInOpenRouter,
    "Could not save the pack weight." => l.activityPackWeightSaveFailed,
    "Could not save the distance." => l.activityDistanceSaveFailed,
    "Share a report for your doctor" => l.healthShareDoctorReport,
    "AI coach" => l.profileAiCoach,
    "Send the last 7 days now" => l.connectedAppsSendLast7,
    "Disconnect" => l.connectedAppsDisconnect,
    "Connect intervals.icu" => l.connectedAppsConnectIntervals,
    "Sends HRV, resting heart rate, sleep, SpO2, respiration and steps each day" =>
      l.connectedAppsIntervalsSendsVitals,
    "Sends recovery, HRV, resting heart rate, sleep, SpO2, respiration and steps each day" =>
      l.connectedAppsIntervalsSendsScores,
    "Send sleep, vitals, SpO2, respiration and steps (last 7 days at once), upload workouts" =>
      l.connectedAppsIntervalsPitchVitals,
    "Send recovery and sleep, upload workouts" =>
      l.connectedAppsIntervalsPitchScores,
    "On intervals.icu open Settings, then Developer Settings, and copy your athlete ID and API key." => l.connectedAppsIntervalsKeyHelp,
    "Athlete ID" => l.connectedAppsAthleteId,
    "API key" => l.connectedAppsApiKey,
    "Connect" => l.connectedAppsConnect,
    "Press the button on your Hue bridge" => l.connectedAppsHuePress,
    "The round button on top. Waiting up to 30 seconds." => l.connectedAppsHuePressBody,
    "Which lights follow your sleep?" => l.connectedAppsHueWhichLights,
    "Forget this bridge" => l.connectedAppsHueForget,
    "No bridge found" => l.connectedAppsNoBridge,
    "Bridge IP address" => l.connectedAppsBridgeIp,
    "Apple Intelligence on this iPhone" => l.coachAppleTitle,
    "Needs iOS 26 and Apple Intelligence turned on. No key needed." => l.coachAppleSub,
    "Checking Apple Intelligence…" => l.coachAppleChecking,
    "The coach, briefings and journal now use Apple’s small on-device model. It answers from your last two weeks and can’t log things for you; switch it off to use a bigger model instead." => l.coachAppleOnNote,
    "Ready." => l.coachAppleReady,
    "Turn on Apple Intelligence in Settings to use the on-device model." => l.coachAppleNotEnabled,
    "Apple’s on-device model is still downloading. Try again later." => l.coachAppleNotReady,
    "This iPhone can’t run Apple’s on-device model." => l.coachAppleNotEligible,
    "Needs an iPhone with Apple Intelligence on iOS 26 or later." => l.coachAppleUnsupported,
    "Apple’s on-device model couldn’t answer. Try again." => l.coachAppleFailed,
    "That was too long for Apple’s on-device model. Start a new chat or ask a shorter question." => l.coachAppleTooLong,
    "Apple’s on-device model declined to answer that. Try wording it differently." => l.coachAppleDeclined,
    "Apple’s on-device model took too long to answer. Try again, or ask a shorter question." => l.coachAppleTimeout,
    "Apple’s on-device model can’t read an ECG waveform. To analyse this reading, switch Apple Intelligence off in the coach’s AI settings and use another model." => l.coachAppleNoEcg,
    "Resting heart rate has been raised" => l.findingIllnessTitle,
    "Recent nights put your resting heart rate above your usual, from one very high night or a few slightly raised ones. One signal: a pattern, not a cause." =>
      l.findingIllnessDetail,
    "Possible illness signs" => l.findingPossibleIllnessTitle,
    "Your skin temperature rose above your usual, and recent nights put your resting heart rate or breathing rate above your usual too. That can be an early sign of illness, but heat, alcohol or a hard day can do the same. Skin temperature here is relative, not a fever reading. Not a diagnosis — if you feel unwell, a thermometer tells you more." =>
      l.findingPossibleIllnessDetail,
    "Low recovery" => l.findingLowReadinessTitle,
    "Recovery was in its lowest band. Taken together, that night's signals sat well below your usual." =>
      l.findingLowReadinessDetail,
    "Warm-up" => l.activityZonesNameWarmUp,
    "Easy" => l.activityZonesNameEasy,
    "Aerobic" => l.activityZonesNameAerobic,
    "Threshold" => l.activityZonesNameThreshold,
    "Max effort" => l.activityZonesNameMaxEffort,
    "Saved, but the band hasn't taken it yet — it's sent again on the next sync" =>
      l.alarmSavedNotOnBand,
    "Using ChatGPT plan" =>
      l.coachChatgptUsingPlanShort,
    "Signed in, but ChatGPT plan usage was not allowed. Continue with ChatGPT again and allow it to use your plan here." =>
      l.coachChatgptSharingNotAllowed,
    "Signed out of ChatGPT." =>
      l.coachChatgptSignedOut,
    "Signed out here, but ChatGPT did not confirm it. You can also disconnect OpenStrap in ChatGPT settings." =>
      l.coachChatgptSignOutUnconfirmed,
    "You’re using your ChatGPT plan" =>
      l.coachChatgptWelcomeTitle,
    "Eligible usage in this app uses your ChatGPT plan. Manage usage in your ChatGPT settings." =>
      l.coachChatgptWelcomeBody,
    "Got it" =>
      l.coachChatgptGotIt,
    "Use your ChatGPT plan" =>
      l.coachChatgptUseTitle,
    "Using your ChatGPT plan" =>
      l.coachChatgptUsingTitle,
    "Plan usage not allowed" =>
      l.coachChatgptNotAllowedTitle,
    "Complete eligible AI requests in this app with usage included in your ChatGPT plan or credits balance. OpenStrap never charges for this." =>
      l.coachChatgptBlurb,
    "Cancel sign-in" =>
      l.coachChatgptCancelSignIn,
    "Continue with ChatGPT" =>
      l.coachChatgptContinue,
    "Manage usage" =>
      l.coachChatgptManageUsage,
    "Sign out of ChatGPT" =>
      l.coachChatgptSignOut,
    "Your questions and the rows the coach reads are sent to OpenAI under your ChatGPT account, where your ChatGPT data controls, including model training, may apply. Check them in ChatGPT settings." =>
      l.coachChatgptDataNote,
    "Before you sign in" =>
      l.coachChatgptTermsTitle,
    "Signing in uses your own ChatGPT account and plan. Your use of it here is covered by OpenAI’s Terms of Use and Usage Policies, so please read them before you continue." =>
      l.coachChatgptTermsBody,
    "OpenAI Terms of Use" =>
      l.coachChatgptTermsLink,
    "OpenAI Usage Policies" =>
      l.coachChatgptPoliciesLink,
    "I’ve read them, continue" =>
      l.coachChatgptTermsAccept,
    "Cancel" => l.actionCancel,

    "among your best" => l.percentileBandBest,
    "better than usual" => l.percentileBandBetter,
    "typical for you" => l.percentileBandTypical,
    "among your worst" => l.percentileBandWorst,
    "among your highest" => l.percentileBandHighest,
    "higher than usual" => l.percentileBandHigher,
    "lower than usual" => l.percentileBandLower,
    "among your lowest" => l.percentileBandLowest,
    "rel" => l.presentationRel,
    "Resting HR" => l.homeRingRestingHr,
    "Last caffeine, clock time" => l.wellnessFieldLastCaffeine,
    "no data in this range" => l.metricDetailNoDataInRange,
    "an import" => l.investigateAnImport,
    "This suggestion is no longer available." => l.activityReviewUnavailable,
    "This suggestion changed as more data arrived. Review its updated times and try again." =>
      l.activityReviewChanged,
    "The end time is in the future." => l.activityReviewEndInFuture,
    "That overlaps sleep already in your history." =>
      l.activityReviewOverlapsSleep,
    "A nap must last between 5 minutes and 3 hours." =>
      l.activityReviewNapLength,
    "That overlaps sleep or a workout already in your history." =>
      l.activityReviewNapOverlaps,
    "That overlaps your main sleep, which already counts that time." =>
      l.napsOverlapsSleep,
    "units" => l.presentationUnits,
    "mg" => l.presentationMg,
    "ml" => l.presentationMl,
    "lb" => l.presentationLb,
    "in" => l.presentationIn,
    "Weight" => l.journalComposeWeightLabel,
    "Custom weight" => l.strengthCustomWeight,
    "Enter a value" => l.strengthEnterValue,
    "Invalid number" => l.strengthInvalidNumber,
    "Must be 0–500 kg" => l.strengthLoadRangeKg,
    "Must be 0–1100 lb" => l.strengthLoadRangeLb,
    "Must be 1–200 reps" => l.strengthRepsRange,
    "Edit set" => l.strengthEditSet,
    "Delete set" => l.strengthDeleteSet,
    "Delete this set?" => l.strengthDeleteSetConfirm,
    "Bodyweight" => l.strengthBodyweight,
    "Delete" => l.strengthDelete,
    "Failed to save changes" => l.strengthSaveFailed,
    "Screens before bed" => l.presentationScreensBeforeBed,
    "Soreness" => l.presentationSoreness,
    "Alcohol" => l.presentationAlcohol,
    "Caffeine" => l.presentationCaffeine,
    "A TLW64 or NO1 F1 fitness band. Pairs and banks its raw data; nothing is derived from it yet." =>
      l.presentationATLW64OrNO1F1FitnessBandPairsAnd,
    "An SMA-Q2-OSS smartwatch. Pairs and banks its raw data; nothing is derived from it yet." =>
      l.presentationAnSMAQ2OSSSmartwatchPairsAndBanksIts,
    "An unbranded Watch9 board. Pairs and banks its raw data; nothing is derived from it yet." =>
      l.presentationAnUnbrandedWatch9BoardPairsAndBanksItsRaw,
    "An unbranded XWatch board. Pairs and banks its raw data; nothing is derived from it yet." =>
      l.presentationAnUnbrandedXWatchBoardPairsAndBanksItsRaw,
    "An unbranded ID115 board. Pairs and banks its raw data; nothing is derived from it yet." =>
      l.presentationAnUnbrandedID115BoardPairsAndBanksItsRaw,
    "An unbranded Makibes HR3 board. Pairs and banks its raw data; nothing is derived from it yet." =>
      l.presentationAnUnbrandedMakibesHR3BoardPairsAndBanksIts,
    "An unbranded DaFit/MOYOUNG-style watch. Pairs and banks its own data; nothing derives from it yet." =>
      l.presentationAnUnbrandedDaFitMOYOUNGStyleWatchPairsAndBanks,
    "Pairs and banks its raw data in the background, but does not derive anything from it yet." =>
      l.presentationPairsAndBanksItsRawDataInTheBackground,
    "A generic HPlus-family HR band. Pairs and banks its history; nothing is decoded into a number yet." =>
      l.presentationAGenericHPlusFamilyHRBandPairsAndBanks,
    "A generic ring or band sold under many storefront names. Pairs and connects; reports nothing yet." =>
      l.presentationAGenericRingOrBandSoldUnderManyStorefront,
    "Pairs and banks its raw data — nothing is decoded yet." =>
      l.presentationPairsAndBanksItsRawDataNothingIsDecoded,
    "A budget activity band. Pairs and banks its raw data, but nothing is derived from it yet." =>
      l.presentationABudgetActivityBandPairsAndBanksItsRaw,
    "The original Fossil/Skagen hybrid smartwatch, not the newer Hybrid HR. Pairs and connects; nothing derives from it yet." =>
      l.presentationTheOriginalFossilSkagenHybridSmartwatchNotTheNewer,
    "Pebble 2 or Pebble 2 SE only. Pairs only for now — nothing is read or stored yet." =>
      l.presentationPebble2OrPebble2SEOnlyPairsOnly,
    "Reads the ring directly — no account, no key exchange." =>
      l.presentationReadsTheRingDirectlyNoAccountNoKeyExchange,
    "µV" => l.presentationV,
    "s" => l.presentationS,
    "Weight (lb)" => l.presentationWeightLb,
    "Weight (kg)" => l.journalComposeWeightKgLabel,
    "Height (in)" => l.presentationHeightIn,
    "Height (cm)" => l.presentationHeightCm,
    "Energy" => l.logFoodEnergyLabel,
    "Sleep quality" => l.presentationSleepQuality,
    "Mood" => l.presentationMood,
    "Calories are estimates based on your weight and on the activity, your heart rate, or both." =>
      l.presentationMETValueYourWeightRefinedByHeartRateOr,
    "no readiness inputs present — \"—\" (never imputed)." =>
      l.presentationNoReadinessInputsPresentNeverImputed,
    "Baevsky Stress Index → 0–100; resting autonomic tension (PRV)." =>
      l.presentationBaevskyStressIndex0100RestingAutonomicTensionPRV,
    "no sleep was scored for this day — resting HR is only ever measured over a sleep window, never over waking hours." =>
      l.presentationNoSleepWasScoredForThisDayRestingHR,
    "no sleep was scored for this day — resting HR is only ever measured over a sleep window, never over waking hours" =>
      l.presentationNoSleepWasScoredForThisDayRestingHR,
    "Colmi ring" => l.presentationColmiRing,
    "Fossil/Skagen Hybrid Smartwatch" =>
      l.presentationFossilSkagenHybridSmartwatch,
    "HPlus HR band" => l.presentationHPlusHRBand,
    "Smart ring/band (Lefun protocol)" =>
      l.presentationSmartRingBandLefunProtocol,
    "WearFit band" => l.presentationWearFitBand,
    "DaFit / MOYOUNG watch" => l.presentationDaFitMOYOUNGWatch,
    "Smart ring (R11M/R10M)" => l.presentationSmartRingR11MR10M,
    "COROS watch" => l.presentationCOROSWatch,
    "Coros watch" => l.presentationCorosWatch,
    "Polar sensor" => l.presentationPolarSensor,
    "Garmin watch" => l.presentationGarminWatch,
    "Bluetooth heart rate sensor" => l.presentationBluetoothHeartRateSensor,
    "This is a change from your usual, not a temperature. Last night's reading is on Vitals." =>
      l.skinTempChangeNotTemperature,
    "A dose is due." => l.supplementADoseIsDue1543e3,
    "A local model can take a while to load before its first reply. Default is 5 minutes (300s). Cloud providers always use 2 minutes." =>
      l.supplementALocalModelCanTake62d4a8,
    "A low-confidence overlay: a wrist sensor cannot see slow-wave activity, so deep sleep here is heart-rate flatness inside NREM." =>
      l.supplementALowConfidenceOverlayA9fbabe,
    "A minute of notes tonight helps OpenStrap spot patterns in your vitals." =>
      l.notifJournalVitalsBody,
    "A minute of notes tonight teaches OpenStrap what actually moves your recovery." =>
      l.supplementAMinuteOfNotesTonightac2cf6,
    "A possible nap is ready to review." =>
      l.supplementAPossibleNapIsReady84b3cf,
    "A possible second sleep is ready to review." =>
      l.activitySecondSleepNotificationBody,
    "A possible workout is ready to review." =>
      l.supplementAPossibleWorkoutIsReady2861bb,
    "A step goal of 500–100,000 is a real one. Nothing was saved." =>
      l.supplementAStepGoalOf500f44746,
    "A weighted mix of a few inputs, each compared with your own history. Each input's weight, and whether it had enough history last night, is listed on the Recovery screen. A missing input is left out and the rest re-weighted, never counted as zero." =>
      l.supplementAWeightedCompositeOfA8941a5,
    "AASM sleep-accounting definitions" =>
      l.supplementAASMSleepAccountingDefinitions79c9d9,
    "AN-2554 pedometer · phone pedometer (HealthKit / Health Connect)" =>
      l.supplementAN2554PedometerPhonePedometer79c0a4,
    "About your bedtime — log your day" =>
      l.supplementAboutYourBedtimeLogYourb7f0e2,
    "Active energy" => l.homeActiveEnergy,
    "Add a medication" => l.supplementAddAMedicationef7260,
    "Alarm" => l.settingsAlarmRowTitle,
    "Alarm not confirmed" => l.settingsAlarmLatchFailedRowTitle,
    "Already syncing." => l.supplementAlreadySyncing7ed158,
    "Avg HR" => l.logWorkoutAvgHr,
    "Awake min" => l.supplementAwakeMin81d9ac,
    "Baevsky stress index over a resting window: a histogram measure of how tightly beat intervals cluster. There is deliberately no fallback when the resting window is missing." =>
      l.supplementBaevskyStressIndexOverA037465,
    "Band battery and charging" => l.supplementBandBatteryAndCharging0d7f7d,
    "Banister TRIMP family · log-compressed" =>
      l.supplementBanisterTRIMPFamilyLogCompressed553d36,
    "Bedtime" => l.supplementBedtimee3cb8b,
    "Blood oxygen" => l.supplementBloodOxygen8cd845,
    "Breathing rate recovered from respiratory sinus arrhythmia — the periodic modulation breathing imposes on beat timing. The spectral peak is found in overlapping five-minute stretches of clean beats (Lomb–Scargle on native beat times) and the night's rate is their median, reported only when most stretches agree. At a sleeping heart rate near or below 48 bpm the beats are too slow to resolve normal breathing, and the rate is withheld." =>
      l.investigateMethodRespRate,
    "Breathing variability" => l.supplementBreathingVariability99a552,
    "Calibrating" => l.homeCalibrating,
    "Calories" => l.workoutCaloriesStatLabel,
    "Cardiovascular load over the day, compressed onto a 0–21 scale." =>
      l.supplementCardiovascularLoadOverTheDayd6c4f3,
    "Charge your strap before bed" =>
      l.supplementChargeYourStrapBeforeBedcb17aa,
    "Charging" => l.supplementCharging5f99fe,
    "Coefficient of variation of per-window respiratory rate across the night." =>
      l.supplementCoefficientOfVariationOfPerc71989,
    "Cole–Kripke wake spine + HRV overlay" =>
      l.supplementColeKripkeWakeSpineHRVcd5f37,
    "Counted, never modelled. A step count comes from a gait-capable counter: the band's 100 Hz pedometer while it streams, or your phone's. Each stretch of the day is counted by whichever of the two was actually recording it, and a stretch both covered is counted once, so a session never takes the day from the sensor that carried the rest of it. There is no 1 Hz estimate — walking cadence sits above what one sample a second can resolve, so a day with no counter behind it reports no steps rather than a guess. A paired wearable's own daily count is the day's steps when it counted more than these, used whole and never added to them." =>
      l.supplementCountedNeverModelledAStepc66896,
    "Creatinine" => l.supplementCreatinined3029a,
    "Your daily recovery score" =>
      l.supplementDailyRecoveryReadinessFromYourf995c0,
    "Daytime sleep" => l.healthDaytimeSleep,
    "Deep min" => l.supplementDeepMin28f1fc,
    "Deep sleep" => l.sleepDetailStageDeep,
    "Device alerts" => l.supplementDeviceAlerts608f4f,
    "Did you nap?" => l.supplementDidYouNapccbced,
    "Did you sleep again?" => l.activitySecondSleepNotificationTitle,
    "Did you work out?" => l.supplementDidYouWorkOut9601b8,
    "Distance" => l.workoutDistanceStatLabel,
    "ENMO over a personal dynamic-range floor" =>
      l.supplementENMOOverAPersonalDynamice858c1,
    "Edit daily step goal" => l.supplementEditDailyStepGoal3f9637,
    "Elapsed time" => l.activitySummaryElapsedTime,
    "Elevated resting HR + suppressed HRV over recent nights." =>
      l.supplementElevatedRestingHRSuppressedHRVfaf9cb,
    "Empty response from provider." =>
      l.supplementEmptyResponseFromProvider2db057,
    "End the active workout." => l.supplementEndTheActiveWorkout37ce3f,
    "End workout" => l.supplementEndWorkout3e8d62,
    "Fasting glucose" => l.supplementFastingGlucose5433f3,
    "Fasting insulin" => l.supplementFastingInsulincf8459,
    "Ferritin" => l.supplementFerritin3c7c47,
    "Folate" => l.supplementFolatec66dfd,
    "Free T4" => l.supplementFreeT4f89836,
    "Goal" => l.supplementGoal9fe00a,
    "Good" => l.supplementGood61dedc,
    "HDL cholesterol" => l.supplementHDLCholesterold579f5,
    "HEALTH OBSERVATION" => l.supplementHEALTHOBSERVATION4f314b,
    "HR recovery" => l.supplementHRRecovery1b0d16,
    "HRV" => l.workoutHrvLabel,
    "HRV stability" => l.supplementHRVStabilitydfdddc,
    "White blood cells" => l.healthMarkerWbc,
    "Lymphocytes" => l.healthMarkerLymphocytes,
    "Alkaline phosphatase" => l.healthMarkerAlp,
    "Albumin" => l.healthMarkerAlbumin,
    "Haematocrit" => l.supplementHaematocrit2a11fb,
    "Haemoglobin" => l.supplementHaemoglobinc80789,
    "Hard minutes" => l.supplementHardMinutes9feee8,
    "Health alerts" => l.supplementHealthAlerts1de231,
    "Heart rate" => l.signalHrSparse,
    "Heart-rate recovery" => l.supplementHeartRateRecoveryfdc20e,
    "Heart-rate-to-energy regression over the waking span, anchored on your weight, age and sex. An estimate, and sensitive to all three." =>
      l.supplementHeartRateToEnergyRegression1e01ee,
    "High" => l.supplementHighb1a595,
    "How far sleeping heart rate falls below the waking average." =>
      l.supplementHowFarSleepingHeartRatee471ae,
    "How was today?" => l.supplementHowWasToday812df3,
    "Hrv rmssd" => l.supplementHrvRmssdf7982b,
    "Illness, unusual physiology and temperature signals" =>
      l.supplementIllnessUnusualPhysiologyAndTemperatureda080b,
    "Imported from WHOOP" => l.supplementImportedFromWHOOPbb12b5,
    "Irregular heart rhythm — screen" =>
      l.supplementIrregularHeartRhythmScreene259c5,
    "Keytel 2005 · Harris–Benedict / Mifflin BMR floor" =>
      l.supplementKeytel2005HarrisBenedictMifflind13096,
    "LDL cholesterol" => l.supplementLDLCholesterol097ebc,
    "LF / HF" => l.investigateLfHf,
    "Last night is still being worked out." =>
      l.supplementLastNightIsStillBeinga75a55,
    "Log a workout" => l.supplementLogAWorkout6929de,
    "Log food" => l.nutritionLogFood,
    "Log how the day went" => l.supplementLogHowTheDayWent0af477,
    "Log journal" => l.supplementLogJournal7b63e0,
    "Log period" => l.supplementLogPeriod9fe2f6,
    "Low" => l.supplementLowa12494,
    "Low battery" => l.supplementLowBatteryc5b099,
    "Low readiness today" => l.supplementLowReadinessTodayfcb16c,
    "Magnesium" => l.supplementMagnesiume6a692,
    "Mark a dose" => l.supplementMarkADoseebc759,
    "Max HR" => l.workoutMaxHrStatLabel,
    "Medication" => l.supplementMedication36da83,
    "Minutes of sleep detected OUTSIDE the main night: the same wrist z-angle window detector the night uses, confirmed by a heart-rate dip. Naps are counted separately and never folded into time asleep." =>
      l.supplementMinutesOfSleepDetectedOUTSIDE0e1868,
    "Minutes whose acceleration sits above a movement floor. That floor is pooled from your own recent days once there are enough of them, and a population one before that. This is activity VOLUME, not locomotion: steps are counted by a pedometer and are never derived from it." =>
      l.supplementMinutesWhoseAccelerationSitsAbovee173ee,
    "Minutes with a band record present. The band logs to flash only while it is on a wrist, so record presence IS wear." =>
      l.supplementMinutesWithABandRecord3ca74f,
    "Moderate" => l.supplementModerateea8b09,
    "Mood, energy, stress — a minute of it." =>
      l.supplementMoodEnergyStressAMinute54d5f9,
    "Morning briefing" => l.supplementMorningBriefing0da62b,
    "Morning cortisol" => l.supplementMorningCortisolc31c55,
    "Step counter" || "Motion coprocessor" => l.devicesKindStepCounter,
    "Movement minutes" => l.supplementMovementMinutes4670da,
    "Within one night: the standard deviation of the night's beat intervals after artifact correction (SDNN) as a percentage of their mean. The chart shows how that per-night figure moves across nights; it is not a night-to-night coefficient of variation." =>
      l.investigateMethodHrvStability,
    "Nightly sweep" => l.supplementNightlySweepe95625,
    "No alarm set for tonight" => l.supplementNoAlarmSetForTonight1dd33d,
    "No motion was recorded alongside the heart rate." =>
      l.supplementNoMotionWasRecordedAlongside2b680c,
    "No night long enough to score was recorded." =>
      l.supplementNoNightLongEnoughTo022959,
    "No readiness" => l.supplementNoReadiness723eb1,
    "No sleep" => l.homeRingNoSleep,
    "No strain" => l.homeRingNoStrain,
    "No target yet" => l.supplementNoTargetYeta4b21a,
    "No waking heart rate was recorded for this day." =>
      l.supplementNoWakingHeartRateWase66108,
    "Overnight HR dip" => l.supplementNocturnalHRDipf94b8c,
    "Nocturnal dipping literature; personal baseline" =>
      l.supplementNocturnalDippingLiteraturePersonalBaseline63f775,
    "Nocturnal heart-rate minimum; personal baseline, not population" =>
      l.supplementNocturnalHeartRateMinimumPersonal5237e7,
    "Not enough history yet to know what normal looks like for you." =>
      l.supplementNotEnoughHistoryYetTo635525,
    "Not enough nights of resting heart rate behind the reserve yet." =>
      l.supplementNotEnoughNightsOfRestingce7af6,
    "Not scored" => l.homeReadinessNotScored,
    "Nothing from last night has reached the app yet." =>
      l.supplementNothingFromLastNightHas71866a,
    "We don't know why this is missing." =>
      l.supplementNothingRecordedSaysWhyThis97026a,
    "Nothing stood out tonight." => l.supplementNothingStoodOutTonight468e67,
    "Off" => l.supplementOffe3de5a,
    "Paired sensor" => l.supplementPairedSensor0ff7bd,
    "Unrecognised sensor" => l.devicesUnrecognisedSensor,
    "Plews 2013 (lnRMSSD) · Hopkins smallest-worthwhile-change gate" =>
      l.supplementPlews2013LnRMSSDHopkinsSmallestdd73bd,
    "Plotting…" => l.supplementPlotting351c45,
    "Poses" => l.supplementPosesbcddeb,
    "Possible illness onset" => l.supplementPossibleIllnessOnset9dccbc,
    "Provider returned a non-JSON response. Check the API base URL — it must point at an OpenAI-compatible /chat/completions endpoint." =>
      l.supplementProviderReturnedANonJSON31ec8d,
    "The provider sent a reply this app can’t read. Use a standard OpenAI-compatible /chat/completions endpoint; streaming-only ones don’t work." =>
      l.supplementProviderReturnedAnUnsupportedResponse711ef9,
    "Querying your data…" => l.supplementQueryingYourData547061,
    "REM sleep" => l.supplementREMSleepd0c12b,
    "The mean of RMSSD across every 5-minute window of the detected sleep session that holds at least 20 clean successive differences. Beats outside 300–2000 ms, and beats more than 20% from their local median, are dropped first. On a night whose beat timing looks noisy, only windows that pass the jitter check on their own, or that sit on a steady breathing line, count; a window, or a night, whose beats add up to more time than passed is left out. Older nights whose raw beats are gone keep the value an earlier version of this method gave them. Pulse-derived, so this is PRV: real and trendable, but not ECG HRV." =>
      l.investigateMethodHrvRmssd,
    "Readiness" => l.readinessDetailTitle,
    "Thinking…" => l.coachStatusThinking,
    "Reading today…" => l.coachStatusReadingToday,
    "Checking the weather…" => l.coachStatusWeather,
    "Reading your calendar…" => l.coachStatusCalendar,
    "The API key was cleared because the endpoint changed." =>
      l.coachKeyClearedEndpoint,
    "stage" => l.coachFiguresStageUnit,
    "Reading your food log…" => l.supplementReadingYourFoodLog4efdaa,
    "Reading your medications…" => l.supplementReadingYourMedications855987,
    "Recommended bedtime" => l.supplementRecommendedBedtime4cba4c,
    "Record-presence, not heart-rate validity" =>
      l.supplementRecordPresenceNotHeartRate83be2e,
    "Recovery" => l.homeRingRecovery,
    "Relative only — uncalibrated ADC" =>
      l.supplementRelativeOnlyUncalibratedADC306a93,
    "Rem min" => l.supplementRemMin0d0cd5,
    "Reps" => l.supplementReps702045,
    "Request timeout (seconds)" => l.supplementRequestTimeoutSeconds1c1975,
    "Respiratory rate" => l.healthRowRespRate,
    "Resting heart rate" => l.workoutRestingHeartRateLabel,
    "Resting hr" => l.supplementRestingHrdfb52f,
    "Rounds" => l.activitySetupRoundsLabel,
    "Save step goal" => l.supplementSaveStepGoalf99049,
    "Set step goal" => l.supplementSetStepGoalb12cf1,
    "Skin temperature" => l.signalSkinTempRaw,
    "Skin temperature elevated" => l.supplementSkinTemperatureElevated8165c1,
    "Sleep debt min" => l.supplementSleepDebtMin0cdfc7,
    "Sleep efficiency" => l.supplementSleepEfficiency9c3cbc,
    "Sleep efficiency pct" => l.supplementSleepEfficiencyPctc39ed5,
    "Sleep min" => l.supplementSleepMin16cd5b,
    "Smart wake off" => l.supplementSmartWakeOff20d2dc,
    "Smart wake on — the band still buzzes at the wake time either way" =>
      l.supplementSmartWakeOnTheBand381ebf,
    "Smart wake window" => l.supplementSmartWakeWindowb1483d,
    "Something stood out today" => l.supplementSomethingStoodOutToday463b39,
    "Staged from beat-timing variability and movement. A wrist sensor separates REM from light sleep only approximately." =>
      l.supplementStagedFromBeatTimingVariabilityb83d0c,
    "Start workout" => l.supplementStartWorkoutd0f3f2,
    "Step goal reached" => l.supplementStepGoalReached03be1a,
    "Steps" => l.settingsStepsRowTitle,
    "Heart rate alert" => l.settingsHrAlertRowTitle,
    "Still working out?" => l.supplementStillWorkingOut5f72c7,
    "Strain" => l.homeRingStrain,
    "Stress" => l.healthRowStress,
    "Sustained rise above your usual — a possible illness signal." =>
      l.supplementSustainedRiseVsYourBaseline67c853,
    "Syncing…" => l.supplementSyncing221ca6,
    "Talk it through" => l.supplementTalkItThrough88a9d2,
    "Tap for last night's sleep, recovery and what it means for today." =>
      l.supplementTapForLastNightS6fe212,
    "Tap for last night's sleep and overnight vitals against your usual." =>
      l.notifMorningBriefVitalsBody,
    "Tap to log a glass." => l.supplementTapToLogAGlass879bad,
    "Tell it about your day — it proposes tags and a note, you decide what to keep." =>
      l.supplementTellItAboutYourDay129cfd,
    "Tell it about your day…" => l.supplementTellItAboutYourDayef23a5,
    "That night has no sleep efficiency behind it." =>
      l.supplementThatNightHasNoSleepa8ce2d,
    "That night has no total sleep time behind it." =>
      l.supplementThatNightHasNoTotalb1cf0a,
    "That night has no wake time behind it." =>
      l.supplementThatNightHasNoWake1fabdf,
    "The band did not confirm this alarm — check the strap." =>
      l.supplementTheBandDidNotConfirmb7159e,
    "The band has not yet held a high enough heart rate through a hard effort to measure a ceiling from." =>
      l.supplementTheBandHasNotYet9773f2,
    "The drop in heart rate over the 60 seconds after a bout ends, averaged across the day's bouts." =>
      l.supplementTheDropInHeartRate80433d,
    "Your highest heart rate so far is well below what your age predicts, so the zones stay on the age estimate until the band sees a harder effort." =>
      l.supplementTheHighestHeartRateHeldc1c878,
    "The lowest sustained sleeping heart rate of the night, taken over a rolling window of the overnight series. Not a spot reading, and not a daytime minimum." =>
      l.supplementTheLowestSustainedSleepingHeart72e5dd,
    "The night's mean raw sensor reading, expressed as distance from your own recent nights. There is no conversion to degrees anywhere in the path." =>
      l.supplementTheNightSMeanRaw25e383,
    "The night's mean raw sensor reading, expressed as distance from your own recent nights. The charted trend is that uncalibrated ADC distance, with no conversion to degrees. (A WHOOP 5 reads in real degrees; its nightly deviation is shown on Vitals in your temperature unit instead.)" =>
      l.supplementSkinTempMethodTrend,
    "The ratio of low- to high-frequency power in beat-interval variability, from a Lomb–Scargle periodogram (the series is unevenly sampled, so an FFT would be wrong)." =>
      l.supplementTheRatioOfLowTo817781,
    "There is no resting heart rate from a scored night to measure against." =>
      l.supplementThereIsNoRestingHeart36a9ca,
    "There is no scored night to read this from." =>
      l.supplementThereIsNoScoredNight5d353d,
    "Not available for these recordings, because we don't know which strap made them." =>
      l.supplementTheseRecordingsAreNotStamped66b52f,
    "Not available for this device yet." =>
      l.supplementNoCalibrationForThisDevice,
    "This day came from an import that only covers the night, so there is nothing recorded for the waking day." =>
      l.supplementThisDayCameFromAn2dc4b2,
    "This phone" => l.settingsGroupThisPhone,
    "Time" => l.workoutTimeStatLabel,
    "Time asleep" => l.sleepDetailTimeAsleep,
    "Time asleep as a fraction of time in bed." =>
      l.supplementTimeAsleepAsAFraction516f7f,
    "Time to move" => l.supplementTimeToMove7afe98,
    "Focus timer" => l.focusTimerTitle,
    "Time is up." => l.focusTimerDone,
    "No activity recorded today yet." =>
      l.supplementTodayHasNotProducedAnyf103a0,
    "No skin temperature was recorded for this night." =>
      l.whySkinTempNotRecorded,
    "The resting heart rate is outside the range this can use." =>
      l.whyRestingHrOutOfRange,
    "This day's estimated energy was above what a day can plausibly burn, so no figure is shown." =>
      l.whyEnergyAboveCeiling,
    "Beat timing was too noisy to measure HRV for this night." =>
      l.whyHrvTooNoisy,
    "Too few clean beat-to-beat intervals to work this out." =>
      l.supplementTooFewCleanBeatTo5c2edf,
    "Too few half-hour stretches of clean breathing through the night to compare against each other." =>
      l.supplementTooFewHalfHourStretchesbe11a5,
    "Too few heart-rate samples were recorded to work this out." =>
      l.supplementTooFewHeartRateSamples412047,
    "Too few recorded sessions to describe a pattern rather than noise." =>
      l.supplementTooFewRecordedSessionsTofa71f6,
    "Total cholesterol" => l.supplementTotalCholesterol175f97,
    "Total sleep time from the wrist z-angle sleep window, staged by a combined actigraphy and heart-rate model." =>
      l.supplementTotalSleepTimeFromThee13b95,
    "Total testosterone" => l.supplementTotalTestosterone9e1b98,
    "Total volume" => l.activitySummaryTotalVolume,
    "Training impulse: time in each heart-rate zone, weighted by the physiological cost of that zone." =>
      l.supplementTrainingImpulseTimeInEachcd2945,
    "Training load" => l.workoutTrainingLoad,
    "Heart effort" => l.metricHeartEffortTitle,
    "Transferrin saturation" => l.supplementTransferrinSaturation31bc19,
    "Triglycerides" => l.supplementTriglycerides95ae7f,
    "Unexpected response from provider." =>
      l.supplementUnexpectedResponseFromProvider8b5e12,
    "Unknown sensor" => l.supplementUnknownSensor98a1f7,
    "Unusual for you" => l.supplementUnusualForYou770b0d,
    "Unusual overnight physiology" =>
      l.supplementUnusualOvernightPhysiology69c322,
    "Unusual together" => l.supplementUnusualTogether4ca5cd,
    "VO2max (est.)" => l.supplementVO2maxEst25e886,
    "Core temp (est.)" => l.activityStatCoreTemp,
    "Critical speed" => l.activityStatCriticalSpeed,
    "View data" => l.supplementViewData9a8de9,
    "Vitamin B12" => l.supplementVitaminB12be7c1e,
    "Vitamin D (25-OH)" => l.supplementVitaminD25OHacb2ca,
    "Volume of the loaded sets" => l.activitySummaryVolumeLoadedSets,
    "WHOOP's own nightly value, read from the blood oxygen column of an imported export and stored as-is." =>
      l.supplementWHOOPSOwnNightlyValue5e1394,
    "Wake time" => l.alarmWakeTimeRowTitle,
    "Water" => l.nutritionWaterLabel,
    "Wear time" => l.healthRowWearTime,
    "Webster / Cole–Kripke rescoring + HRV staging" =>
      l.supplementWebsterColeKripkeRescoringHRV378025,
    "Wind down" => l.supplementWindDown1d651a,
    "Time to start slowing down for the night." => l.notifWindDownVitalsBody,
    "Wind-down, movement nudges, goals and weekly recaps" =>
      l.supplementWindDownMovementNudgesGoalsc032fa,
    "Withheld" => l.supplementWithheld96ac7e,
    "Within-user dispersion" => l.supplementWithinUserDispersion6ba4c5,
    "Working…" => l.supplementWorking13b7bf,
    "You have no wake alarm armed for tonight." =>
      l.supplementYouHaveNoWakeAlarmaf3d5a,
    "This chart needs a maximum heart rate the band has measured. Your zones use the one you entered." =>
      l.activityZonesNeedsMeasuredMax,
    "This chart only works with the zones we calculate. Clear your own zones to use it." =>
      l.supplementYouHaveSetYourZones535d10,
    "Get up and move for a few minutes." => l.supplementGetUpAndMove,
    "Your age is not on file, and this is worked out from it." =>
      l.supplementYourAgeIsNotOn9fe209,
    "Your band" => l.dayStepsYourBand,
    "Your band hasn't synced in a while" =>
      l.supplementYourBandHasnTSynced0a4dfd,
    "Your athlete type changed" => l.atypeChangedTitle,
    "Your beat-to-beat pattern looked irregular. This is a screen, not a diagnosis — see a clinician if you have symptoms." =>
      l.supplementYourBeatToBeatPatternfed8f0,
    "Your height is not on file, and this is worked out from it." =>
      l.supplementYourHeightIsNotOn733908,
    "Your morning briefing is ready" =>
      l.supplementYourMorningBriefingIsReadydd0ae8,
    "Your overnight signals are off your usual." =>
      l.supplementYourNightlySignalsDeviateFromc8d20a,
    "Your rating" => l.supplementYourRating83cd62,
    "Your recovery is ready" => l.supplementYourRecoveryIsReadya1734c,
    "Your recovery markers are below your usual range — ease off." =>
      l.supplementYourRecoveryMarkersAreBelow2fc2f7,
    "Your resting heart rate has fallen noticeably below its recent usual." =>
      l.supplementYourRestingHRHasFallenca6165,
    "Your resting heart rate has risen noticeably above its recent usual." =>
      l.supplementYourRestingHRHasRisen59f637,
    "Your resting heart-rate trend shifted" =>
      l.supplementYourRestingHeartRateTrend8eccb6,
    "Your sex is not on file, and the formula behind this needs it." =>
      l.supplementYourSexIsNotOn676db8,
    "Your strap alarm just fired." => l.supplementYourStrapAlarmJustFiredd366d3,
    "Your week in review" => l.supplementYourWeekInReviewabd176,
    "Your weight is not on file, and this is worked out from it." =>
      l.supplementYourWeightIsNotOn4ae5a6,
    "You’ve been in a typing posture for over 90 minutes without walking." =>
      l.supplementYouVeBeenInA933b2c,
    "alcohol units" => l.supplementAlcoholUnitsea84fd,
    "an improvement" => l.supplementAnImprovement00aad0,
    "bpm" => l.activityLiveBpmUnit,
    "br/min" => l.supplementBrMin0041f9,
    "breakfast" => l.supplementBreakfast9e3a82,
    "caffeine mg" => l.supplementCaffeineMgf15138,
    "cm" => l.supplementCme283e1,
    "days" => l.cycleUnitDays,
    "dinner" => l.supplementDinner78cbc7,
    "doses" => l.wellnessDosesUnit,
    "down" => l.supplementDown77346d,
    "energy" => l.supplementEnergy173d91,
    "every day" => l.supplementEveryDaya3fd74,
    "figure" => l.supplementFiguref85bdc,
    "g" => l.supplementG54fd17,
    "iOS shows the pairing sheet only before the app has used Bluetooth. Close OpenStrap completely, then reopen it to see the sheet." =>
      l.supplementIOSCanOnlyShowThe2139b2,
    "kcal" => l.supplementKcal72037b,
    "kg" => l.supplementKg138984,
    "km" => l.supplementKm08ec69,
    "lunch" => l.supplementLunch094530,
    "m" => l.supplementM6b0d31,
    "min" => l.supplementMinb6c935,
    "missed" => l.supplementMissed09f750,
    "mood" => l.supplementMood89b9fb,
    "ms" => l.cycleUnitMs,
    "nights" => l.beatsUnitNights,
    "no trend yet, not enough days recorded" =>
      l.supplementNoTrendYetNotEnoughc23fe5,
    "not_taken" => l.supplementNotTaken3d2bc8,
    "nothing" => l.supplementNothing0feca7,
    "recovery" => l.supplementReadinesseb830b,
    "resting heart rate" => l.supplementRestingHeartRatec5adc7,
    "score" => l.supplementScore75ebcb,
    "screens min" => l.supplementScreensMinab5656,
    "skipped" => l.wellnessStateSkipped,
    "sleep efficiency" => l.supplementSleepEfficiency548fe0,
    "sleep quality" => l.supplementSleepQualitya146dc,
    "snack" => l.supplementSnack1ba61a,
    "soreness" => l.supplementSoreness91da9e,
    "steady" => l.supplementSteady0c69e7,
    "steps" => l.activityLiveStepsUnit,
    "strain" => l.supplementStrain26d10f,
    "stress" => l.supplementStress165bd3,
    "taken" => l.wellnessStateTaken,
    "time asleep" => l.supplementTimeAsleep78b642,
    "today" => l.dayStepsToday,
    "trending down" => l.supplementTrendingDownfc2716,
    "trending up" => l.supplementTrendingUp34094b,
    "up" => l.supplementUp7c0a25,
    "van Hees 2015 window detection + nocturnal HR dip" =>
      l.supplementVanHees2015WindowDetectionbef776,
    "van Hees 2015 · Webster / Cole–Kripke rescoring" =>
      l.supplementVanHees2015WebsterCole3d69f8,
    "water ml" => l.supplementWaterMl7902c6,
    "weight kg" => l.supplementWeightKge50726,
    "workout" => l.supplementWorkoutc87292,
    "worse than usual" => l.supplementWorseThanUsual06f439,
    "Wrist band" || "wrist optical" => l.devicesKindWristBand,
    _ => text,
  };
}
