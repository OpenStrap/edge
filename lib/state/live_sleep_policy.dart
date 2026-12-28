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

  /// The day already has a night this stretch does not touch (a nap, a false
  /// start, the second half of a split night). A day holds one window, so
  /// saving would replace it. Nothing is written; the UI asks first.
  dayHasNight,
}

class LiveSleepResult {
  const LiveSleepResult(this.verdict, this.onsetSec, this.wakeSec, this.dayId,
      {this.reanalysisFailed = false,
      this.scored = false,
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

  LiveSleepResult withReanalysisFailed() =>
      LiveSleepResult(verdict, onsetSec, wakeSec, dayId,
          reanalysisFailed: true);

  LiveSleepResult withScored() => LiveSleepResult(
      verdict, onsetSec, wakeSec, dayId,
      reanalysisFailed: reanalysisFailed, scored: true);
}

class LiveSleepPolicy {
  LiveSleepPolicy._();

  static const minSeconds = 10 * 60;
  static const maxSeconds = 16 * 3600;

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
