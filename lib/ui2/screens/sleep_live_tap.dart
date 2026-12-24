import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/clock_format.dart';
import '../../state/live_sleep_policy.dart';
import '../ui2.dart';

/// "Going to bed" / "I'm awake" on the Sleep tab. The wake tap stores the same
/// manual window the time pickers do; nothing here scores anything.
class SleepLiveTap extends StatefulWidget {
  const SleepLiveTap({super.key, required this.onSaved, required this.onTooLong});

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
  /// [_note] talks about the pending start, so it goes when the start does.
  bool _noteNeedsStart = false;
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
    _noteNeedsStart = false;
    setState(() => _note = ok
        ? null
        : l?.sleepLiveStartFailed ??
            'Couldn’t save your bedtime. Try again.');
  }

  Future<void> _wake(AppState app, AppLocalizations? l) async {
    setState(() => (_busy = true, _note = null, _noteNeedsStart = false));
    String? note;
    try {
      var r = await app.endSleepLive();
      // Asked again if the saved night changed while the question was open.
      while (r != null && r.verdict == LiveSleepVerdict.dayHasNight) {
        if (!mounted || !await _confirmReplace(l, r)) return;
        // The wake time is the tap, not the moment the question was answered.
        r = await app.endSleepLive(
            DateTime.fromMillisecondsSinceEpoch(r.wakeSec * 1000),
            (r.savedOnsetSec!, r.savedWakeSec!));
      }
      if (r == null) return;
      switch (r.verdict) {
        case LiveSleepVerdict.ok:
          note = r.reanalysisFailed
              ? l?.sleepDetailReanalyseFailed ??
                  'Your change is saved, but this night wasn’t updated. Open Analytics and tap Re-analyze everything.'
              : r.scored
                  ? l?.sleepLiveSavedScored ?? 'Saved. This night is already scored.'
                  : l?.sleepLiveSaved ??
                      'Saved. If your band has this night stored, it scores after the next sync.';
          widget.onSaved();
        case LiveSleepVerdict.tooShort:
          _noteNeedsStart = true;
          note = l?.sleepLiveTooShort ??
              'That was under 10 minutes, so nothing was saved. Cancel it, or keep going.';
        case LiveSleepVerdict.tooLong:
          _noteNeedsStart = true;
          note = l?.sleepLiveTooLong ??
              'That was longer than a night. Set the times you were actually in bed.';
          widget.onTooLong(r);
        case LiveSleepVerdict.dayHasNight:
          break; // answered above
      }
    } catch (_) {
      note = l?.sleepLiveEndFailed ?? 'Couldn’t save this night. Try again.';
    } finally {
      if (mounted) setState(() => (_busy = false, _note = note));
    }
  }

  /// The day's window would be overwritten, and a typed one can't be brought
  /// back. Declining keeps the pending start.
  Future<bool> _confirmReplace(AppLocalizations? l, LiveSleepResult r) {
    String clock(int sec) =>
        formatClockOf(DateTime.fromMillisecondsSinceEpoch(sec * 1000));
    final saved = '${clock(r.savedOnsetSec!)} – ${clock(r.savedWakeSec!)}';
    final tapped = '${clock(r.onsetSec)} – ${clock(r.wakeSec)}';
    return confirmRemove(context,
        title: l?.sleepLiveReplaceTitle ?? 'Replace this day’s sleep?',
        body: l?.sleepLiveReplaceBody(saved, tapped) ??
            'This day already has sleep at $saved. Saving $tapped replaces it. To add a nap, use Naps.',
        remove: l?.sleepLiveReplaceConfirm ?? 'Replace',
        icon: LucideIcons.moon);
  }

  /// Cancel sits beside "I'm awake" and is tapped half asleep; the stored
  /// start cannot be brought back.
  Future<void> _cancel(AppState app, AppLocalizations? l) async {
    final ok = await confirmRemove(context,
        title: l?.sleepLiveDiscardTitle ?? 'Discard this bedtime?',
        body: l?.sleepLiveDiscardBody ?? 'Tonight’s start time will not be kept.',
        remove: l?.sleepLiveDiscardConfirm ?? 'Discard');
    if (!ok || !mounted) return;
    app.cancelSleepLive();
    setState(() => _note = null);
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final start = c.select<AppState, int?>((a) => a.sleepLiveStart);
    final app = c.read<AppState>();
    final p = P.of(c);
    final since = start == null
        ? null
        : formatClockOf(DateTime.fromMillisecondsSinceEpoch(start * 1000));
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (start == null)
        TextButton.icon(
          onPressed: _busy ? null : () => _start(app, l),
          icon: const Icon(LucideIcons.moon),
          label: Text(l?.sleepLiveStart ?? 'Going to bed'),
        )
      else ...[
        Text(l?.sleepLiveSince(since!) ?? 'In bed since $since',
            style: F.cap.copyWith(color: p.ink3)),
        Wrap(spacing: S.x2, children: [
          TextButton.icon(
            onPressed: _busy ? null : () => _wake(app, l),
            icon: const Icon(LucideIcons.sunrise),
            label: Text(l?.sleepLiveEnd ?? 'I’m awake'),
          ),
          TextButton(
            onPressed: _busy ? null : () => _cancel(app, l),
            child: Text(l?.sleepLiveCancel ?? 'Cancel'),
          ),
        ]),
      ],
      if (_busy)
        Text(l?.sleepDetailReanalysing ?? 'Re-analysing the night…',
            style: F.cap.copyWith(color: p.ink3)),
      if (_note != null && !(_noteNeedsStart && start == null))
        Semantics(
          container: true,
          liveRegion: true,
          child: Text(_note!, style: F.cap.copyWith(color: p.ink3)),
        ),
    ]);
  }
}
