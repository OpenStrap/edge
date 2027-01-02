// Daily log prompt: the "is this day already written?" check.

import 'package:flutter/material.dart';

import '../data/day_label.dart';
import '../data/db.dart';
import '../l10n/app_localizations.dart';
import '../notify/notification_center.dart';
import '../notify/notification_prefs.dart';
import '../state/app_lock.dart';
import '../state/prefs.dart';
import 'screens/journal_compose.dart';
import 'ui2.dart';

/// Whether [day] (a local YYYY-MM-DD label) already has a reflection: a rating
/// in `journal_metric` (water and caffeine alone do not count) or a journal
/// note/tag.
Future<bool> dayLogged(String day) async =>
    NotificationCenter.checkInDone(await LocalDb.journalMetricsForDay(day)) ||
    await LocalDb.journalHasEntry(day);

/// Whether the opt-in "How was yesterday?" prompt should show now: enabled,
/// not already shown today, and yesterday still has no entry. Comparing
/// [lastShownOn] to [today] (not "is it morning") keeps this correct if the
/// app stays open across midnight.
bool dailyLogPromptDue({
  required bool enabled,
  required String today,
  required String lastShownOn,
  required bool yesterdayLogged,
}) => enabled && lastShownOn != today && !yesterdayLogged;

/// Local label of the day before [now]; calendar math, not `Duration(days:)`.
String yesterdayLabel(DateTime now) =>
    dayLabelOf(DateTime(now.year, now.month, now.day - 1));

bool _promptInFlight = false;

/// Offers to log yesterday, at most once a day, on the first foreground. Every
/// cheap guard runs before the async [dayLogged] read, and the route is
/// re-checked after it: a sheet or screen pushed meanwhile (a notification's
/// route on a cold launch, say) means someone is already looking at something.
/// The stamp is written BEFORE showing, as What's New does, so a dismissal by
/// unmount cannot re-arm it. [isLocked] is a test seam for the app lock.
Future<void> maybeShowDailyLogPrompt(
  BuildContext context, {
  DateTime Function() now = DateTime.now,
  bool Function()? isLocked,
}) async {
  bool locked() => (isLocked ?? () => AppLock.instance.locked)();
  bool away() {
    // Null (no report yet) counts as foreground.
    final s = WidgetsBinding.instance.lifecycleState;
    return s == AppLifecycleState.hidden ||
        s == AppLifecycleState.paused ||
        s == AppLifecycleState.detached ||
        locked();
  }

  if (_promptInFlight || !context.mounted || away()) return;
  if (ModalRoute.of(context)?.isCurrent == false) return;
  final today = dayLabelOf(now());
  final lastShownOn = Prefs.getString(Prefs.dailyLogPromptShownOn, '');
  if (lastShownOn == today) return;
  _promptInFlight = true;
  try {
    final enabled = (await NotificationPrefs.load()).dailyLogPromptEnabled;
    final yesterday = yesterdayLabel(now());
    final logged = enabled && await dayLogged(yesterday);
    if (!context.mounted || away()) return;
    if (ModalRoute.of(context)?.isCurrent == false) return;
    if (!dailyLogPromptDue(
      enabled: enabled,
      today: today,
      lastShownOn: lastShownOn,
      yesterdayLogged: logged,
    )) {
      return;
    }
    Prefs.setString(Prefs.dailyLogPromptShownOn, today);
    // The stamp now stops a repeat, so the guard need not outlive the sheet.
    _promptInFlight = false;
    final go = await showModalBottomSheet<bool>(
      context: context,
      sheetAnimationStyle: sheetMotion(context),
      backgroundColor: P.of(context).card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
      ),
      builder: (_) => const _DailyLogSheet(),
    );
    if (go == true && context.mounted) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => JournalCompose(date: yesterday),
        ),
      );
    }
  } catch (_) {
    // A failed read is not worth a sheet; nothing was stamped, so a later
    // foreground tries again.
  } finally {
    _promptInFlight = false;
  }
}

class _DailyLogSheet extends StatelessWidget {
  const _DailyLogSheet();

  @override
  Widget build(BuildContext s) {
    final p = P.of(s);
    final l = AppLocalizations.of(s);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(S.x5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l?.dailyLogPromptTitle ?? 'How was yesterday?',
              style: F.head.copyWith(color: p.ink),
            ),
            const SizedBox(height: S.x2),
            Text(
              l?.dailyLogPromptBody ??
                  'Mood, caffeine, water \u2014 a minute while you still remember it.',
              style: F.body.copyWith(color: p.ink2, height: 1.4),
            ),
            const SizedBox(height: S.x4),
            BigButton(
              l?.dailyLogPromptLog ?? 'Log yesterday',
              color: C.domMind,
              onTap: () => Navigator.of(s).pop(true),
            ),
            const SizedBox(height: S.x2),
            BigButton(
              l?.dailyLogPromptNotToday ?? 'Not today',
              color: C.domMind,
              soft: true,
              onTap: () => Navigator.of(s).pop(false),
            ),
          ],
        ),
      ),
    );
  }
}
