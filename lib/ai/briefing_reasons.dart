// The "why" lines of the morning briefing, built WITHOUT a model.
//
// The model used to get only today's headline numbers, so all it could do was
// restate them. It must not be asked to find causes either: nothing here
// measures what drove a score (Home already says recovery has no named
// drivers). So the app does the finding, deterministically, against the
// user's own history, and hands over only what it found. The model explains
// from those lines or says nothing about why; it never sees an unlisted
// candidate, so it cannot invent one.
//
// Every line is an ASSOCIATION ("came with"), never a cause. Absent input, a
// short history or an ordinary value produces no line: null, never a default.

import 'nightly_sweep.dart';

/// Reserved key in the briefing inputs snapshot (a list of lines).
const String kReasonsKey = 'reasons';

/// How far outside the user's own middle a reading must sit to be listed.
const double kReasonZ = 1.5;

/// More than this reads as a lecture; strongest first.
const int kMaxReasons = 3;

/// Today's value of a metric and its own history before it (oldest to newest,
/// cut at the algo break). Null when either is unknown.
typedef ReasonSeries = ({double value, List<double> history});

class BriefingReason {
  final String kind;
  final String text;
  final double strength;
  const BriefingReason(this.kind, this.text, this.strength);
}

String _n(double v, int dp) {
  final s = v.toStringAsFixed(dp);
  return dp > 0 && s.endsWith('.${'0' * dp}') ? v.toStringAsFixed(0) : s;
}

/// z for [s] when it has enough history to have a "usual", else null.
({double z, double usual})? _judge(ReasonSeries? s) {
  if (s == null || !s.value.isFinite) return null;
  final h = [for (final x in s.history) if (x.isFinite) x];
  if (h.length < kSweepMinHistory) return null;
  // A history where half the days are identical has no spread to measure
  // against (robustZ would fall back to mean/SD): no "usual", so no reason.
  final m = sweepMedian(h);
  if (sweepMedian([for (final x in h) (x - m).abs()]) <= 0) return null;
  final z = robustZ(s.value, h);
  return z == null ? null : (z: z, usual: m);
}

/// The reasons that came with this morning's reading, strongest first.
///
/// [strainYesterday] is yesterday's finished strain with its history.
/// [alcoholUnitsYesterday] is the journal value for yesterday, passed ONLY
/// when the user opted in to sending journal-derived reasons (null otherwise).
List<BriefingReason> briefingReasons({
  ReasonSeries? strainYesterday,
  ReasonSeries? sleepMin,
  ReasonSeries? hrv,
  ReasonSeries? restingHr,
  double? alcoholUnitsYesterday,
}) {
  final out = <BriefingReason>[];
  void add(String kind, ReasonSeries? s, {required bool high, required String Function(double v, double usual) text}) {
    final j = _judge(s);
    if (j == null) return;
    if (high ? j.z < kReasonZ : j.z > -kReasonZ) return;
    out.add(BriefingReason(kind, text(s!.value, j.usual), j.z.abs()));
  }

  add('prior_day_strain_high', strainYesterday,
      high: true,
      text: (v, u) =>
          'strain yesterday: ${_n(v, 1)}, above your usual ${_n(u, 1)}');
  add('sleep_short', sleepMin,
      high: false,
      text: (v, u) =>
          'time asleep: ${_n(v, 0)} min, below your usual ${_n(u, 0)} min');
  add('hrv_below_usual', hrv,
      high: false,
      text: (v, u) => 'HRV: ${_n(v, 0)} ms, below your usual ${_n(u, 0)} ms');
  add('rhr_above_usual', restingHr,
      high: true,
      text: (v, u) =>
          'resting heart rate: ${_n(v, 0)} bpm, above your usual ${_n(u, 0)} bpm');
  final a = alcoholUnitsYesterday;
  if (a != null && a.isFinite && a > 0) {
    // No history test: a logged drink is a fact, not a statistic. Ranked with
    // a fixed strength just above the z bar so it sorts among the others.
    out.add(BriefingReason(
        'alcohol_logged', 'alcohol logged yesterday: ${_n(a, 1)} units', 2.0));
  }
  out.sort((x, y) => y.strength.compareTo(x.strength));
  return out.take(kMaxReasons).toList();
}
