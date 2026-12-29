import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/live_sleep_policy.dart';
import '../ui2.dart';
import 'home_screen.dart' show clockOfTs;

/// "Going to bed" / "I'm awake", on the Sleep tab and on Home. The wake tap stores the same
/// manual window the time pickers do; nothing here scores anything.
class SleepLiveTap extends StatefulWidget {
  const SleepLiveTap(
      {super.key,
      required this.onSaved,
      required this.onTooLong,
      this.idle,
      this.onlyInBed = false});

  /// Drawn above the button while not in bed: the target for tonight.
  final Widget? idle;

  /// Home's form: a card while in bed, nothing otherwise.
  final bool onlyInBed;

  /// The window was written; the screen should reload.
  final VoidCallback onSaved;

  /// The stretch is longer than a night should be: hand over to the two time
  /// pickers, seeded with it.
  final void Function(LiveSleepResult r) onTooLong;

  @override
  State<SleepLiveTap> createState() => _SleepLiveTapState();
}

class _SleepLiveTapState extends State<SleepLiveTap> {
  String? _note;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // A start the process died after saving is stale, not a new bedtime.
    context.read<AppState>().dropCommittedSleepLive();
  }

  Future<void> _start(AppState app, AppLocalizations? l) async {
    final ok = await app.startSleepLive();
    if (!mounted) return;
    setState(() => _note = ok
        ? null
        : l?.sleepLiveStartFailed ??
            'Couldn’t save your bedtime. Try again.');
  }

  Future<void> _wake(AppState app, AppLocalizations? l) async {
    setState(() => (_busy = true, _note = null));
    String? note;
    try {
      final r = await app.endSleepLive();
      if (r == null) return;
      switch (r.verdict) {
        case LiveSleepVerdict.ok:
          note = r.reanalysisFailed
              ? l?.sleepDetailReanalyseFailed ??
                  'The night wasn’t re-analysed; another run was busy or it failed. Your times are saved: open Your data and tap Re-analyze everything.'
              : r.nap
              ? l?.sleepLiveSavedNap ??
                  'Saved as a nap. The night stays as it was.'
              : r.scored
                  ? l?.sleepLiveSavedScored ?? 'Saved. This night is already scored.'
                  : l?.sleepLiveSaved ??
                      'Saved. If your band has this night stored, it scores after the next sync.';
          widget.onSaved();
        case LiveSleepVerdict.napOverlap:
          note = l?.napsOverlap ??
              'That overlaps a nap already on this day. '
                  'Remove that one first, rather than counting the same hour twice.';
        case LiveSleepVerdict.nightOverlap:
          note = l?.napsOverlapsSleep ??
              'That overlaps your main sleep, which already counts that time. '
                  'Log only the part after you got up, or correct the night instead.';
        case LiveSleepVerdict.tooShort:
          note = l?.sleepLiveTooShort ??
              'That was under 10 minutes, so nothing was saved. Cancel it, or keep going.';
        case LiveSleepVerdict.tooLong:
          note = l?.sleepLiveTooLong ??
              'That was longer than a night. Set the times you were actually in bed.';
          widget.onTooLong(r);
      }
    } catch (_) {
      note = l?.sleepLiveEndFailed ?? 'Couldn’t save this night. Try again.';
    } finally {
      if (mounted) setState(() => (_busy = false, _note = note));
    }
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final start = c.select<AppState, int?>((a) => a.sleepLiveStart);
    final app = c.read<AppState>();
    final p = P.of(c);
    if (start == null && widget.onlyInBed && _note == null) {
      return const SizedBox.shrink();
    }
    final body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (start == null) ...[
            if (!widget.onlyInBed) ...[
              ?widget.idle,
              BigButton(
                l?.sleepLiveStart ?? 'Going to bed',
                icon: LucideIcons.bedDouble,
                color: C.domSleep,
                soft: !isEvening(DateTime.now()),
                onTap: _busy ? null : () => _start(app, l),
              ),
            ],
          ] else ...[
            Text(l?.sleepLiveInBedSince ?? 'In bed since',
                style: F.cap.copyWith(color: p.ink3)),
            Text(clockOfTs(start), style: F.n34.copyWith(color: p.ink)),
            const SizedBox(height: S.x3),
            BigButton(
              l?.sleepLiveEnd ?? 'I’m awake',
              icon: LucideIcons.sunrise,
              color: C.domSleep,
              busy: _busy,
              onTap: _busy ? null : () => _wake(app, l),
            ),
            Pressable(
              onTap: _busy ? null : app.cancelSleepLive,
              child: Center(
                child: Text(l?.sleepLiveCancel ?? 'Cancel',
                    style: F.body.copyWith(color: p.on(C.domSleep))),
              ),
            ),
          ],
          if (_note != null)
            Semantics(
              container: true,
              liveRegion: true,
              child: Padding(
                padding: const EdgeInsets.only(top: S.x2),
                child: Text(_note!, style: F.cap.copyWith(color: p.ink3)),
              ),
            ),
        ]);
    return widget.onlyInBed
        ? Padding(
            padding: const EdgeInsets.only(bottom: S.x3),
            child: Surface(child: body))
        : body;
  }
}

/// When tonight matters more than last night: the Sleep tab leads with it and
/// the bed button is filled. The button itself works at any hour.
bool isEvening(DateTime now) => now.hour >= 19 || now.hour < 4;
