// A one-time "what's new" sheet, shown once after the app updates to a version
// that has notes. It is NOT shown on a fresh install — a brand-new user has no
// "what changed" — and never twice for the same version. Maintainers curate
// [kWhatsNew] per release; a version with no entry shows nothing (the seen
// marker still advances silently, so the sheet never nags).
//
// Requested by users who did not notice the app had updated and are not in the
// project Discord.

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../l10n/app_localizations.dart';
import '../state/prefs.dart';
import 'ui2.dart';

/// User-facing highlights per app version, keyed by `PackageInfo.version` (no
/// build suffix, e.g. '0.13.0'). Keep each list to three or four lines people
/// actually read, phrased as plain outcomes. Release notes stay in one
/// language on purpose — they change every release and are not worth a
/// translation round-trip.
///
/// MAINTAINERS: add the current release here when it ships. No entry = no sheet.
const Map<String, List<String>> kWhatsNew = {
  '0.15.0': [
    'Your year in OpenStrap: a short story from your own data, with a card to share.',
    'Strength workouts show many exercises in 3D and time your holds. On WHOOP straps, rep counting for curls and triceps is experimental, turn it on in Settings.',
    'Several alarms, an activity streak, a quit tracker and your athlete type.',
    'Log food, water, medication or a past workout from Home.',
  ],
  '0.14.0': [
    'One-time alarms, plus reminders for medication and habits.',
    'Optional app lock with Face ID, fingerprint or your passcode.',
    'Compare two days, or any two metrics, on Trends.',
    'Spoken workout cues, and Polar Loop support (experimental).',
  ],
  '0.13.0': [
    'Temperatures can read in °F — Settings → Units.',
    'Sleep-regularity no longer miscounts the hour around a daylight-saving change.',
    'Reliability fixes across sync and the day view.',
  ],
};

/// Which version's notes to show, or null for none. Pure, so the gate is
/// testable without a platform channel. [seen] is the last version the user
/// acknowledged (empty on a fresh install, and on an install that upgraded
/// into the release that added this), [current] the running version,
/// [haveNotes] whether [kWhatsNew] has an entry for [current], [existingInstall]
/// whether onboarding was already done before this launch. An empty [seen] on
/// an existing install is the upgrade into this feature, so it still shows.
String? whatsNewToShow({
  required String seen,
  required String current,
  required bool haveNotes,
  required bool existingInstall,
}) {
  if (seen == current) return null; // already acknowledged this version
  if (seen.isEmpty && !existingInstall) return null; // fresh install: no backlog
  if (!haveNotes) return null; // nothing written for this version
  return current;
}

/// Compare the running version to the last acknowledged one and, when this is
/// an update we have notes for, show the sheet. Records the running version as
/// seen either way, so the sheet is one-time and a notes-less bump is silent.
Future<void> maybeShowWhatsNew(BuildContext context,
    {required bool existingInstall}) async {
  final String current;
  try {
    current = (await PackageInfo.fromPlatform()).version;
  } catch (_) {
    return; // can't tell the version → don't guess, don't record
  }
  // Shell gone while the version resolved: leave the marker alone so the sheet
  // can still show next launch.
  if (!context.mounted) return;
  // A nightly (0.15.0-20270101.g7f96f37) has no notes. Recording it would show
  // the release's notes again to someone who goes back to that release.
  if (current.contains('-')) return;
  final seen = Prefs.getString(Prefs.whatsNewSeenVersion, '');
  final show = whatsNewToShow(
    seen: seen,
    current: current,
    haveNotes: kWhatsNew.containsKey(current),
    existingInstall: existingInstall,
  );
  // Record BEFORE showing: if the sheet is dismissed by an unmount (a deep-link
  // navigation arriving in the same frame, say) it must not re-arm next launch.
  Prefs.setString(Prefs.whatsNewSeenVersion, current);
  if (show == null) return;
  final notes = kWhatsNew[show] ?? const <String>[];
  if (notes.isEmpty) return;
  await showModalBottomSheet<void>(
    context: context,
    sheetAnimationStyle: sheetMotion(context),
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: P.of(context).card,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
    ),
    builder: (s) => _WhatsNewSheet(version: show, notes: notes),
  );
}

class _WhatsNewSheet extends StatelessWidget {
  const _WhatsNewSheet({required this.version, required this.notes});
  final String version;
  final List<String> notes;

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
            Text(l?.whatsNewTitle ?? "What's new",
                style: F.head.copyWith(color: p.ink)),
            const SizedBox(height: S.x1),
            Text('v$version', style: F.cap.copyWith(color: p.ink3)),
            const SizedBox(height: S.x4),
            // Scroll the notes, keep Done reachable: a long list, a short
            // display, or a large text scale must never push the button off the
            // bottom of the sheet.
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final n in notes)
                      Padding(
                        padding: const EdgeInsets.only(bottom: S.x3),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 7, right: S.x3),
                              child: Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: p.on(C.domMind),
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                            Expanded(
                              child: Text(n,
                                  style: F.body
                                      .copyWith(color: p.ink2, height: 1.4)),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: S.x4),
            BigButton(
              l?.actionDone ?? 'Done',
              color: C.domMind,
              onTap: () => Navigator.of(s).pop(),
            ),
          ],
        ),
      ),
    );
  }
}
