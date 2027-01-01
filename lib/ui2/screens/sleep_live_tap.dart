import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/clock_format.dart';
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
  /// True: [_note] talks about the pending start, so it goes when the start
  /// does. False: it talks about a night already saved, so it goes when the
  /// next start comes. Null: it stands either way.
  bool? _noteNeedsStart;
  /// Home is never disposed, so "Saved" has to end by itself.
  Timer? _savedNoteTimer;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // A start the process died after saving is stale, not a new bedtime.
    context.read<AppState>().dropCommittedSleepLive();
  }

  @override
  void dispose() {
    _savedNoteTimer?.cancel();
    super.dispose();
  }

  Future<void> _start(AppState app, AppLocalizations? l) async {
    final ok = await app.startSleepLive();
    if (!mounted) return;
    _savedNoteTimer?.cancel();
    _noteNeedsStart = null;
    setState(() => _note = ok
        ? null
        : l?.sleepLiveStartFailed ??
            'Couldn’t save your bedtime. Try again.');
  }

  Future<void> _wake(AppState app, AppLocalizations? l) async {
    _savedNoteTimer?.cancel();
    setState(() => (_busy = true, _note = null, _noteNeedsStart = null));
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
          _noteNeedsStart = false;
          if (mounted && !r.reanalysisFailed) {
            _savedNoteTimer = Timer(LiveSleepPolicy.savedNoteFor,
                () => setState(() => _note = null));
          }
          note = r.reanalysisFailed
              ? l?.sleepDetailReanalyseFailed ??
                  'Your change is saved, but this night wasn’t updated. Open Analytics and tap Re-analyze everything.'
              : r.nap
              ? l?.sleepLiveSavedNap ??
                  'Saved as a nap. The night stays as it was.'
              : r.scored
                  ? l?.sleepLiveSavedScored ?? 'Saved. This night is already scored.'
                  : l?.sleepLiveSaved ??
                      'Saved. If your band has this night stored, it scores after the next sync.';
          widget.onSaved();
        case LiveSleepVerdict.napOverlap:
          _noteNeedsStart = true;
          note = l?.napsOverlap ??
              'That overlaps a nap already on this day. '
                  'Remove that one first, rather than counting the same hour twice.';
        case LiveSleepVerdict.nightOverlap:
          _noteNeedsStart = true;
          note = l?.napsOverlapsSleep ??
              'That overlaps your main sleep, which already counts that time. '
                  'Log only the part after you got up, or correct the night instead.';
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
      _noteNeedsStart = null;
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
    // Dropped, not hidden: it must not come back with the next change.
    if (_noteNeedsStart != null && _noteNeedsStart != (start != null)) {
      _note = null;
    }
    final note = _note;
    if (start == null && widget.onlyInBed && note == null) {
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
              onTap: _busy ? null : () => _cancel(app, l),
              child: Center(
                child: Text(l?.sleepLiveCancel ?? 'Cancel',
                    style: F.body.copyWith(color: p.on(C.domSleep))),
              ),
            ),
          ],
          if (note != null)
            Semantics(
              container: true,
              liveRegion: true,
              child: Padding(
                padding: const EdgeInsets.only(top: S.x2),
                child: Text(note, style: F.cap.copyWith(color: p.ink3)),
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
