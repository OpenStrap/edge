// streak_strings.dart: the words and number formats the streak screens share.
//
// Pure presentation. Every string goes through AppLocalizations with an
// English fallback, so a widget built with no localizations (a bare test
// harness, a share card in the overlay) still reads.

import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart';

import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import 'award_tier.dart';

/// The tier's display name: one word, translated per locale.
String awardTierName(AppLocalizations? l, AwardTier t) => switch (t) {
  AwardTier.spark => l?.streakTierSpark ?? 'Spark',
  AwardTier.fire => l?.streakTierFire ?? 'Fire',
  AwardTier.thunder => l?.streakTierThunder ?? 'Thunder',
  AwardTier.comet => l?.streakTierComet ?? 'Comet',
  AwardTier.phoenix => l?.streakTierPhoenix ?? 'Phoenix',
};

String _days(int n) => n == 1 ? '$n day' : '$n days';

/// "{tier} in {n} days": the next-tier line and the shelf caption.
String streakNextInText(AppLocalizations? l, AwardTier t, int left) =>
    l?.streakNextIn(awardTierName(l, t), left) ??
    '${awardTierName(l, t)} in ${_days(left)}';

/// "{n} of {need}": the right end of the next-tier line.
String streakNextOfText(AppLocalizations? l, int n, int need) =>
    l?.streakNextOf(n, need) ?? '$n of $need';

/// "{need} days": caption under a locked tier that is not the next one.
String streakLockedDaysText(AppLocalizations? l, int need) =>
    l?.streakLockedDays(need) ?? '$need days';

/// "{n} day streak" as one phrase, for a screen reader.
String streakDaysText(AppLocalizations? l, int n) =>
    l?.streakDays(n) ?? '$n day streak';

/// Screen reader label of a locked tier. [days] is the current streak.
String streakLockedA11y(
  AppLocalizations? l,
  AwardTier t,
  int days, {
  required bool next,
}) {
  final name = awardTierName(l, t);
  final need = t.days;
  if (!next) {
    return l?.streakLockedFarA11y(name, need) ??
        '$name, locked. Earned at $need days.';
  }
  final left = need - days;
  return l?.streakLockedNextA11y(name, days, need, left) ??
      '$name, locked. $days of $need days. ${_days(left)} to go.';
}

/// Screen reader label of an earned tier badge with the streak.
String streakTierA11y(AppLocalizations? l, AwardTier t, int days) =>
    l?.streakA11y(awardTierName(l, t), days) ??
    '${awardTierName(l, t)} tier, $days day streak';

/// Locale code the date helpers want.
String streakLocaleOf(BuildContext c) =>
    AppLocalizations.of(c)?.localeName ??
    Localizations.localeOf(c).languageCode;

/// Abbreviated month name ("Jan") in the app's locale. Goes through
/// [localizedDate], which loads the date symbols on first use.
String streakMonthName(String code, DateTime d) =>
    localizedDate(d, code, pattern: 'MMM');

/// "22 Jun - 19 Dec 2026". The year is printed once, at the end, when both
/// dates fall in the same year; otherwise each date carries its own.
String streakDateRange(BuildContext c, DateTime a, DateTime b) {
  final end = displayDate(c, b); // also loads the date symbols
  if (a.year != b.year) return '${displayDate(c, a)} \u2013 $end';
  final code = streakLocaleOf(c);
  final locale = DateFormat.localeExists(code) ? code : 'en';
  return '${DateFormat.MMMd(locale).format(a)} \u2013 $end';
}

/// A numeral style held to the owner's letter-spacing floor of -0.02em. The
/// shipped F.n* numerals track tighter than that at the larger steps.
TextStyle streakNumStyle(TextStyle s) => s.copyWith(
  letterSpacing: math.max(s.letterSpacing ?? 0, -0.02 * s.fontSize!),
);
