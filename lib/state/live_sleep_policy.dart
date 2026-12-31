import '../compute/nap_edits.dart' show manualNapWindowIsValid;
import '../data/day_label.dart';

/// What a "going to bed" / "I'm awake" pair of taps means. Pure: no clock, no
/// storage, so the edge cases are testable.
enum LiveSleepVerdict {
  /// A real stretch: write it as the day's window.
  ok,

  /// Woke less than [LiveSleepPolicy.minSeconds] after the start tap: a mis-tap.
  /// Nothing is written; the UI offers to cancel.
  tooShort,

  /// Longer than [LiveSleepPolicy.maxSeconds]: most likely the start was never
  /// closed. Nothing is written; the UI hands over to the two time pickers.
  tooLong,

  /// The day already has a night this stretch does not touch and it is too long
  /// to be a nap (the second half of a split night). A day holds one window, so
  /// saving would replace it. Nothing is written; the UI asks first.
  dayHasNight,

  /// Another nap the user logged or confirmed covers part of it. Nothing is
  /// written and the start stays pending.
  napOverlap,

  /// The same for a nap over the night stored for that time.
  nightOverlap,
}

class LiveSleepResult {
  const LiveSleepResult(this.verdict, this.onsetSec, this.wakeSec, this.dayId,
      {this.reanalysisFailed = false,
      this.scored = false,
      this.nap = false,
      this.savedOnsetSec,
      this.savedWakeSec});
  final LiveSleepVerdict verdict;
  final int onsetSec;
  final int wakeSec;

  /// LOCAL day the night belongs to: the day it ENDS on, so a night that
  /// starts before midnight lands on the morning's day.
  final String dayId;

  /// The row was stored but the re-derive that applies it failed.
  final bool reanalysisFailed;

  /// The re-derive already produced a scored night, so "scores after the next
  /// sync" would be wrong.
  final bool scored;

  /// The window already on [dayId], set only with
  /// [LiveSleepVerdict.dayHasNight].
  final int? savedOnsetSec;
  final int? savedWakeSec;

  LiveSleepResult withDayHasNight(int onset, int wake) => LiveSleepResult(
      LiveSleepVerdict.dayHasNight, onsetSec, wakeSec, dayId,
      savedOnsetSec: onset, savedWakeSec: wake);

  /// Stored as a nap beside the day's night, not as the night itself.
  final bool nap;

  LiveSleepResult withReanalysisFailed() =>
      LiveSleepResult(verdict, onsetSec, wakeSec, dayId,
          reanalysisFailed: true, nap: nap);

  LiveSleepResult asNap() =>
      LiveSleepResult(verdict, onsetSec, wakeSec, dayId, nap: true);

  /// Something else already covers part of it, so nothing was written.
  LiveSleepResult refused(LiveSleepVerdict why) =>
      LiveSleepResult(why, onsetSec, wakeSec, dayId);

  LiveSleepResult withScored() => LiveSleepResult(
      verdict, onsetSec, wakeSec, dayId,
      reanalysisFailed: reanalysisFailed, scored: true);
}

class LiveSleepPolicy {
  /// How long "Saved" stays under the wake button. Home is never disposed, so
  /// without an end it would still be there days later.
  static const savedNoteFor = Duration(minutes: 1);

  LiveSleepPolicy._();

  static const minSeconds = 10 * 60;
  static const maxSeconds = 16 * 3600;

  /// Whether the stretch is a nap. A day holds one night, so a short sleep
  /// written as the night would replace the real one. [nightEndSec] is when
  /// that day's night ended, null when it has none yet; then only a stretch
  /// inside the daytime counts, so a short night is still a night.
  static bool isNap(int startSec, int endSec, {int? nightEndSec}) {
    if (!manualNapWindowIsValid(startSec, endSec)) return false;
    if (nightEndSec != null) return nightEndSec <= startSec;
    final s = DateTime.fromMillisecondsSinceEpoch(startSec * 1000);
    final e = DateTime.fromMillisecondsSinceEpoch(endSec * 1000);
    return s.hour >= 10 && s.hour < 20 && dayLabelOf(s) == dayLabelOf(e);
  }

  /// [startSec] and [nowSec] are absolute epoch seconds. The day label comes
  /// from the device-local calendar at the wake instant, so a DST change
  /// inside the night moves nothing (duration is epoch arithmetic).
  static LiveSleepResult resolve(int startSec, int nowSec) {
    final span = nowSec - startSec;
    final verdict = span < minSeconds
        ? LiveSleepVerdict.tooShort
        : span > maxSeconds
            ? LiveSleepVerdict.tooLong
            : LiveSleepVerdict.ok;
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(nowSec * 1000));
    return LiveSleepResult(verdict, startSec, nowSec, day);
  }
}
