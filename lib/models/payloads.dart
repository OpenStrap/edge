// Per-screen response models. Each wraps a raw decoded payload and exposes
// typed Metric getters. EVERYTHING is defensive: the backend is being finalized
// in parallel, so any field can be missing → Metric.empty (renders "—").

import 'metric.dart';

/// A metric envelope, or a bare scalar, off a row.
Metric metricOf(Map<String, dynamic> row, String key) => Metric.parse(row[key]);

/// ── /today ──────────────────────────────────────────────────────────────────
/// Backend nests metrics under `daily` and `sleep` sub-objects (each already a
/// metric envelope). We read straight from those — no top-level flags needed.
class TodayData {
  final Map<String, dynamic> _daily;
  final Map<String, dynamic> _sleep;
  final Map<String, dynamic>? _coach;
  final Map<String, dynamic>? _hrv;
  final Map<String, dynamic>? _spo2;
  final Map<String, dynamic>? _status;

  TodayData._(
    this._daily,
    this._sleep,
    this._coach,
    this._hrv,
    this._spo2,
    this._status,
  );

  factory TodayData.fromJson(Object? json) {
    final row = json is Map ? json.cast<String, dynamic>() : const {};
    Map<String, dynamic>? sub(String k) =>
        (row[k] is Map) ? (row[k] as Map).cast<String, dynamic>() : null;
    final daily = sub('daily') ?? const <String, dynamic>{};
    final sleep = sub('sleep') ?? const <String, dynamic>{};
    return TodayData._(
      daily,
      sleep,
      sub('coach'),
      sub('hrv'),
      sub('spo2'),
      sub('status'),
    );
  }

  TodayStatus? get status => _status == null ? null : TodayStatus(_status);

  /// Nocturnal HRV (RMSSD, ms) — measured from beat-to-beat intervals. Null until
  /// a night's worth of RR has been captured.
  ({double rmssd, double confidence, double? baseline})? get hrv {
    final h = _hrv;
    if (h == null || h['rmssd'] == null) return null;
    return (
      rmssd: (h['rmssd'] as num).toDouble(),
      confidence: (h['confidence'] as num?)?.toDouble() ?? 0,
      baseline: (h['baseline'] as num?)?.toDouble(),
    );
  }

  /// Always null for now: `odi_per_hour` is hard-null in onehz_pipeline.dart
  /// with the reason attached. see [Spo2Data].
  Spo2Data? get spo2 =>
      (_spo2 == null || _spo2['odi_per_hour'] == null) ? null : Spo2Data(_spo2);

  /// The deterministic coach output (plan + strain target), or null.
  CoachData? get coach => _coach == null ? null : CoachData(_coach);

  // Composite Readiness (HRV ∩ sleep ∩ dip ∩ arousal) — the Today/widget headline.
  Metric get readiness => metricOf(_daily, 'readiness');

  /// The rounded readiness score to HEADLINE for today — present only once
  /// today's overnight has actually settled (`overnight_state == 'ready'`).
  ///
  /// While the overnight is still building, `getToday` surfaces the LAST settled
  /// night's readiness (`showing_prior_overnight`) so the rest of the screen has
  /// something to show. Rendering that stale value as the big readiness ring made
  /// it flash the prior night's score for the split second before today's real
  /// score landed and the ring snapped to it. Withhold the number until today's
  /// value is settled so the hero shows its honest empty/loading state instead of
  /// a bogus figure. Null when readiness is absent OR not yet settled for today.
  int? get settledReadinessScore {
    // getToday always stamps `status`; when it says the overnight has NOT
    // settled (building / missing) any readiness present is a held-over prior
    // night, so withhold it. Absent status (synthetic payloads) → show.
    final h = todayHeadlineOf(
        {'daily': _daily, 'sleep': _sleep, 'status': ?_status});
    return h['recovery_state'] == 'final'
        ? (h['recovery'] as num?)?.round()
        : null;
  }

  /// Today's own number while its night is `provisional` (wake confirmed, the
  /// band still draining past it), else null. Surfaces that can grey a value
  /// show it greyed; the rest show nothing until it is final.
  int? get provisionalReadinessScore {
    final h = todayHeadlineOf(
        {'daily': _daily, 'sleep': _sleep, 'status': ?_status});
    return h['recovery_state'] == 'provisional'
        ? (h['recovery'] as num?)?.round()
        : null;
  }

  Metric get strain => metricOf(_daily, 'strain');
  Metric get restingHr => metricOf(_daily, 'resting_hr');

  // Sleep summary for the ring: asleep-vs-need (there is NO 0–100 sleep score).
  Metric get sleepDuration => metricOf(_sleep, 'duration_min');
  Metric get sleepNeed => metricOf(_sleep, 'need_min');
  Metric get sleepEfficiency => metricOf(_sleep, 'efficiency');

  bool get isEmpty => _daily.isEmpty && _sleep.isEmpty;
}

class TodayStatus {
  final Map<String, dynamic> _s;
  TodayStatus(this._s);

  String? get todayDay => _s['today_day']?.toString();
  String? get activityDay => _s['activity_day']?.toString();
  String get overnightState => (_s['overnight_state'] ?? 'missing').toString();
  String? get overnightDay => _s['overnight_day']?.toString();
  bool get showingPriorOvernight => _s['showing_prior_overnight'] == true;

  bool get overnightBuilding => overnightState == 'building';
}

/// ── coach (from /today.coach) — deterministic plan and strain target ─────────
class CoachData {
  final Map<String, dynamic> _c;
  CoachData(this._c);

  String get summary => (_c['summary'] ?? '').toString();

  /// Recommended strain target {value, low, high, rationale}, or null.
  ({double value, double low, double high, String rationale})?
  get strainTarget {
    final t = _c['strain_target'];
    if (t is! Map) return null;
    return (
      value: _d(t['value']),
      low: _d(t['low']),
      high: _d(t['high']),
      rationale: (t['rationale'] ?? '').toString(),
    );
  }

  List<CoachSuggestion> get plan => ((_c['plan'] as List?) ?? const [])
      .whereType<Map>()
      .map((e) => CoachSuggestion(e.cast<String, dynamic>()))
      .toList();

  static double _d(Object? v) =>
      v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
}

class CoachSuggestion {
  final Map<String, dynamic> _s;
  CoachSuggestion(this._s);
  String get title => (_s['title'] ?? '').toString();
}

/// ── SpO2 from the band: not derived yet. ────────────────────────────────────
///
/// `odi_per_hour` is hard-null in the pipeline, so the `spo2` getter above
/// returns null for every day. imported WHOOP blood oxygen does not come
/// through here; it is the `spo2` metric_series key.
///
/// gen4: `spo2RedRaw` and `spo2IrRaw` are one signal. `ir − red` is a fixed
/// integer within a session while both drift together, so a red/IR ratio
/// measures the drift, not oxygenation.
///
/// gen5: the v18 byte at inner[74] has no pinned encoding (zero in ~99% of
/// records, nonzero only in band-declared sleep, no validity flag), so it is
/// not read.
class Spo2Data {
  final Map<String, dynamic> _s;
  Spo2Data(this._s);

  double? get odiPerHour => (_s['odi_per_hour'] as num?)?.toDouble();
  int get dipCount => (_s['dip_count'] as num?)?.toInt() ?? 0;
  double? get meanDipPct => (_s['mean_dip_pct'] as num?)?.toDouble();
  double? get burdenPct => (_s['burden_pct'] as num?)?.toDouble();
  double? get signalCoverage => (_s['signal_coverage'] as num?)?.toDouble();
  double? get trustedCoverage => (_s['trusted_coverage'] as num?)?.toDouble();
  double? get confidence => (_s['confidence'] as num?)?.toDouble();
}

/// TODAY'S HEADLINE — recovery, strain and sleep exactly as Home shows them,
/// read off one `getToday()` result. Home, the widgets/Watch, the briefing and
/// the Coach's `get_today` tool all go through this, so no two of them can
/// report a different recovery for the same morning.
///
/// `recovery_state`:
///   * `final` — today's night is complete; `recovery` is the number.
///   * `provisional` — wake detected, the band is still draining past it;
///     `recovery` is today's own number, shown greyed ("Finishing up").
///   * `night_in_progress` — no confirmed wake yet; no number at all.
///   * `none` — no night of today's has reached the app.
/// `recovery_update` is `{from, to, at}` when the final number changed after it
/// was first shown (re-analysis, late sync).
Map<String, dynamic> todayHeadlineOf(Map<String, dynamic> today) {
  final daily = today['daily'] is Map ? today['daily'] as Map : const {};
  final sleep = today['sleep'] is Map ? today['sleep'] as Map : const {};
  final st = today['status'] is Map ? today['status'] as Map : null;
  num? v(Object? env) {
    final m = Metric.parse(env);
    return m.isEmpty ? null : m.value;
  }

  // A payload without `overnight_state` is synthetic (getToday always stamps
  // it) and reads as final, as it always has.
  final ns = st?['overnight_state'];
  final state = ns == null || ns == 'ready'
      ? 'final'
      : switch (st?['recovery_state']) {
          'provisional' => 'provisional',
          'night_in_progress' => 'night_in_progress',
          _ => 'none',
        };
  final ownNight = st == null || st['showing_prior_overnight'] != true;
  final upd = daily['readiness_update'];
  return {
    'day': st?['today_day'],
    'recovery_state': state,
    'recovery': switch (state) {
      'final' => ownNight ? v(daily['readiness']) : null,
      'provisional' => v(daily['readiness_provisional']),
      _ => null,
    },
    'strain': v(daily['strain']),
    'sleep_min': ownNight ? v(sleep['duration_min']) : null,
    if (state == 'final' && upd is Map) 'recovery_update': upd,
  };
}
