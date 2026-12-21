/// How far a band sync has come, from numbers the app already holds — never
/// an estimate.
///
/// A sync drains the band's history in time order, oldest first. The band
/// says what it holds at the start of the session (GET_DATA_RANGE:
/// `rangeOldest` .. `rangeNewest`, on its own clock), and every committed
/// chunk moves the record frontier (`rec_ts_hw`, the same clock) forward. So
/// "how far through what the band holds" is a plain ratio on one time axis.
///
/// It is a fraction of the band's TIME window, not of bytes or records: an
/// hour off the wrist is an hour of axis with few records in it. That is the
/// honest unit for the line under the bar ("data through 04:12, band holds
/// until 07:30"), which is what someone waking up wants to know.
library;

import 'sync_policy.dart' show plausibleRecordInstant;

class DownloadProgress {
  const DownloadProgress({
    required this.fraction,
    required this.through,
    required this.bandNewest,
  });

  /// 0–1: how much of the band's banked window the phone already holds.
  final double fraction;

  /// The newest record the phone holds, or null when it holds none yet (or
  /// only records from a strap whose clock was never set).
  final DateTime? through;

  /// The newest record the band reported holding.
  final DateTime bandNewest;

  @override
  bool operator ==(Object other) =>
      other is DownloadProgress &&
      other.fraction == fraction &&
      other.through == through &&
      other.bandNewest == bandNewest;

  @override
  int get hashCode => Object.hash(fraction, through, bandNewest);
}

/// The progress of the current sync, or null when it cannot be told honestly.
///
/// Null, and so no bar, when there is no window for the drain under way
/// (none asked for yet, or the reply was rejected — see
/// [AppState.downloadWindow]), when the window is empty or backwards, or when
/// either end is not a plausible record time: a corrupt early `rangeOldest`
/// would stretch the denominator and show the bar nearly full before most
/// records have landed. Never a guessed fraction.
///
/// [frontier] below [rangeOldest] (records the band no longer holds were
/// already banked, or the band trimmed past a gap) counts as 0; at or past
/// [rangeNewest] as 1.
DownloadProgress? downloadProgress({
  required int? rangeOldest,
  required int? rangeNewest,
  required int? frontier,
}) {
  if (rangeOldest == null || rangeNewest == null) return null;
  if (rangeNewest <= rangeOldest) return null;
  final bandNewest = plausibleRecordInstant(rangeNewest);
  if (bandNewest == null || plausibleRecordInstant(rangeOldest) == null) {
    return null;
  }
  final at = frontier ?? rangeOldest;
  final fraction =
      ((at - rangeOldest) / (rangeNewest - rangeOldest)).clamp(0.0, 1.0);
  return DownloadProgress(
    fraction: fraction.toDouble(),
    through: plausibleRecordInstant(frontier),
    bandNewest: bandNewest,
  );
}
