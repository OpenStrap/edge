import 'dart:convert';

import '../compute/nap_edits.dart' show kMaxNapSec;

enum ActivityKind { nap, workout }

enum ActivityReviewStatus { pending, confirmed, discarded, superseded }

/// Durable proposal, separate from the sleep and workout records it may create.
class ActivitySuggestion {
  const ActivitySuggestion({
    required this.id,
    required this.kind,
    required this.startTs,
    required this.endTs,
    required this.revision,
    this.status = ActivityReviewStatus.pending,
    this.details = const {},
  });

  final String id;
  final ActivityKind kind;
  final int startTs, endTs, revision;
  final ActivityReviewStatus status;
  final Map<String, dynamic> details;
  int get durationMin => ((endTs - startTs) / 60).round();

  /// Sleep outside the night that is too long to be a nap.
  bool get isSecondSleep =>
      kind == ActivityKind.nap && endTs - startTs > kMaxNapSec;
  String? get sport => details['sport'] as String?;

  factory ActivitySuggestion.fromRow(Map<String, dynamic> row) =>
      ActivitySuggestion(
        id: row['id'] as String,
        kind: ActivityKind.values.byName(row['kind'] as String),
        startTs: (row['start_ts'] as num).toInt(),
        endTs: (row['end_ts'] as num).toInt(),
        revision: (row['revision'] as num).toInt(),
        status: ActivityReviewStatus.values.byName(row['status'] as String),
        details: Map<String, dynamic>.from(
          jsonDecode(row['details_json'] as String) as Map,
        ),
      );
}

/// The longest stop between two detected workouts that can be merged into one:
/// a ride split by a cafe stop, a run split by a long red light. Further apart
/// than this they read as two sessions. The review list offers the merge on
/// the same bound the store enforces.
const int kMergeMaxGapSec = 3 * 3600;

/// Whether a merge saved over [startTs, endTs) still keeps part of its first
/// and last detections: it must start inside or before [earlier] (the first)
/// and end inside or after [later] (the last); any bouts between are inside it.
/// The editor may trim either end within its bout, but a window that drops an
/// end bout entirely would leave that one pending under the saved workout.
bool mergeWindowKeepsBoth(
  ActivitySuggestion earlier,
  ActivitySuggestion later,
  int startTs,
  int endTs,
) => startTs < earlier.endTs && endTs > later.startTs;

/// Why a merge was refused, for a localized message. Null on an
/// [ActivityReviewException] means the English [ActivityReviewException.message]
/// is all there is.
enum ActivityReviewError {
  mergeNotWorkouts,
  mergeOverlapping,
  mergeTooFar,
  mergeWindowMissesOne,
  mergeOverlapsPendingWorkout,
  mergeSavedOtherType,
}

class ActivityReviewException implements Exception {
  const ActivityReviewException(this.message, {this.code});
  final String message;
  final ActivityReviewError? code;
  @override
  String toString() => message;
}
