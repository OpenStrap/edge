/// Counts-only view of the gen5 on-chip step counter over one offload.
///
/// Lets a sync log alone answer "did the strap's counter arrive, and did it
/// move" for a report that carries no database. It keeps no absolute value:
/// the counter is a running step total, and a log attached to a report should
/// not carry a person's total.
class StepCounterProbe {
  int _records = 0;
  int _zero = 0;
  int _changes = 0;
  int _advance = 0;
  int? _prev;

  void observe(int counter) {
    _records++;
    if (counter == 0) _zero++;
    final prev = _prev;
    if (prev != null && counter != prev) {
      _changes++;
      // A u16 that wraps: the forward distance is the steps counted. A jump
      // that would be more than half the range is the counter going backwards
      // (a reset), which is not steps.
      final forward = (counter - prev) & 0xFFFF;
      if (forward < 0x8000) _advance += forward;
    }
    _prev = counter;
  }

  /// One log line's worth of counts since the last call, then starts over, or
  /// null when no record carried the counter (gen4, or nothing arrived).
  String? takeSummary() {
    if (_records == 0) return null;
    final line = 'records=$_records zero=$_zero changes=$_changes '
        'advance=$_advance';
    _records = _zero = _changes = _advance = 0;
    _prev = null;
    return line;
  }
}
