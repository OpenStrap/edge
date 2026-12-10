// The wearer's own heart-rate -> energy line, kept as two running sums.
//
// Analytics (`HrEnergyFit`) turns a GPS walk or run into (heart rate above
// rest, energy) pairs and fits a through-origin slope. This file is only the
// storage and the "which sessions" rule: one small JSON value in the cursor
// table, folded one finished session at a time, never rebuilt from history.

import 'dart:convert';

import 'package:openstrap_analytics/onehz.dart' as ana;

import '../data/db.dart';

const String _kKey = 'hr_energy_fit_v1';

/// Outdoor on-foot sessions whose pace GPS measures. Treadmills have no
/// route; rucking changes the cost with the pack; cross-country is not a
/// steady pace. Hills are handled by the fit itself (a climbing route is
/// skipped whole).
const Set<String> kHrEnergyFitTypes = {
  'running',
  'trail_running',
  'walking',
  'hiking',
  'dog_walking',
};

/// Sessions folded so far are remembered by id so a re-score or an edit never
/// counts one twice. Bounded: the oldest ids drop first.
const int _kMaxIds = 2000;

class HrEnergyLine {
  /// The stored sums, or null before any session has been folded.
  static Future<ana.HrEnergyFitStats?> load() async {
    final raw = await LocalDb.getCursor(_kKey);
    if (raw == null) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return ana.HrEnergyFitStats.fromJson(j['stats'] as Map<String, dynamic>?);
    } catch (_) {
      return null;
    }
  }

  /// Fold one finished session's route and heart rate into the sums.
  /// Returns true when it added pairs. Safe to call on every re-score: an id
  /// already folded is skipped.
  static Future<bool> foldSession({
    required String id,
    required String? type,
    required List<Map<String, dynamic>> route,
    required List<Map<String, dynamic>> hrRows,
    required double? restingHr,
  }) async {
    if (type == null || !kHrEnergyFitTypes.contains(type.toLowerCase())) {
      return false;
    }
    if (restingHr == null || route.length < 2 || hrRows.isEmpty) return false;
    Map<String, dynamic> state = {};
    final raw = await LocalDb.getCursor(_kKey);
    if (raw != null) {
      try {
        state = jsonDecode(raw) as Map<String, dynamic>;
      } catch (_) {}
    }
    final ids = <String>[...?(state['ids'] as List?)?.cast<String>()];
    if (ids.contains(id)) return false;
    final pairs = ana.HrEnergyFit.sessionPairs(
      fixTsSec: [for (final r in route) (r['ts_ms'] as num).toInt() ~/ 1000],
      lat: [for (final r in route) (r['lat'] as num).toDouble()],
      lng: [for (final r in route) (r['lng'] as num).toDouble()],
      alt: [for (final r in route) (r['alt'] as num?)?.toDouble()],
      accuracyM: [for (final r in route) (r['accuracy'] as num?)?.toDouble()],
      hrTsSec: [for (final r in hrRows) (r['rec_ts'] as num).toInt()],
      hrBpm: [for (final r in hrRows) (r['hr'] as num).toInt()],
      restingHr: restingHr,
    );
    // Remember the id even when the session gave nothing (a hilly route, a bad
    // fix): it will not give more on the next re-score.
    ids.add(id);
    if (ids.length > _kMaxIds) ids.removeRange(0, ids.length - _kMaxIds);
    final stats = ana.HrEnergyFitStats.fromJson(
            state['stats'] as Map<String, dynamic>?)
        .plus(pairs);
    await LocalDb.setCursor(
        _kKey, jsonEncode({'stats': stats.toJson(), 'ids': ids}));
    return pairs.isNotEmpty;
  }
}
