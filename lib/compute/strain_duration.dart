import 'package:openstrap_analytics/onehz.dart' as ana;

/// Retain the two signed balances and one-minute rates, never predicted HR
/// samples. Living debt must survive until AFTER future minutes are added.
Map<String, dynamic>? strainBasis({
  required List<double> observed,
  ana.NetTrimp? scored,
  required double? restingHr,
  required double? maxHr,
  required double? quietHrr,
  required ana.Sex sex,
  required List<double> lower,
  required int asOf,
  required bool settled,
}) {
  if (lower.length != 5 || lower.any((v) => !v.isFinite)) return null;
  ana.NetTrimp? price(List<double> hr) => ana.netTrimpAboveQuiet(
    hr, restingHr: restingHr, maxHr: maxHr, quietHrr: quietHrr, sex: sex,
  );
  final start = scored ?? price(observed);
  if (start == null) return null;
  final rates = <Map<String, num>>[];
  for (var i = 1; i <= 3; i++) {
    final low = lower[i].ceil();
    final high = lower[i + 1].ceil() - 1;
    if (low <= 0 || high < low) continue;
    final bpm = ((low + high) / 2).round();
    final step = price([bpm.toDouble()]);
    if (step == null) continue;
    rates.add({'zone': i + 1, 'bpm': bpm, 'exercise': step.exercise,
      'living': step.living});
  }
  if (rates.isEmpty) return null;
  return {'as_of': asOf, 'settled': settled, 'exercise': start.exercise,
    'living': start.living, 'rates': rates};
}

typedef StrainOption = ({int zone, int bpm, int? minutes, bool canRise});

/// Only consume a snapshot matching the final coordinator's HR load.
/// A saved session can floor the headline above the HR-only score.
class StrainBasis {
  final int asOf;
  final bool settled;
  final double current;
  final double _exercise;
  final double _living;
  final List<({int zone, int bpm, double exercise, double living})> _rates;

  StrainBasis._(this.asOf, this.settled, this.current, this._exercise,
      this._living, this._rates);

  static StrainBasis? read(Object? raw, num? load, num? headline) {
    if (raw is! Map || load == null || !load.isFinite || headline == null ||
        !headline.isFinite || headline < 0 || headline > 21) {
      return null;
    }
    final e = raw['exercise'], l = raw['living'], stamp = raw['as_of'];
    final rows = raw['rates'];
    if (e is! num || l is! num || !e.isFinite || !l.isFinite || e < 0 ||
        stamp is! int || stamp <= 0 || stamp > 8640000000000 ||
        rows is! List || rows.length > 3) {
      return null;
    }
    final net = ana.NetTrimp(e.toDouble(), l.toDouble(), 1).net;
    if ((net - load).abs() > 1e-6 ||
        ana.strainFromNetTrimp(net) > headline + 1e-6) {
      return null;
    }
    final rates = <({int zone, int bpm, double exercise, double living})>[];
    for (final row in rows.whereType<Map>()) {
      final z = row['zone'], bpm = row['bpm'];
      final x = row['exercise'], y = row['living'];
      if (z is! int || z < 2 || z > 4 || bpm is! int || bpm <= 0 ||
          x is! num || y is! num || !x.isFinite || !y.isFinite || x < 0) {
        continue;
      }
      rates.add((zone: z, bpm: bpm, exercise: x.toDouble(), living: y.toDouble()));
    }
    if (rates.isEmpty) return null;
    return StrainBasis._(stamp, raw['settled'] == true, headline.toDouble(),
        e.toDouble(), l.toDouble(), rates);
  }

  List<StrainOption> options(double target, int horizon) {
    if (!target.isFinite || target < 0 || target > 21 ||
        horizon < 0 || horizon > 1500) {
      return const [];
    }
    return _rates.map((rate) {
      final rises = rate.exercise > 0 || rate.living > 0;
      int? minutes = current >= target ? 0 : null;
      var e = _exercise, l = _living;
      // Repeat the production additions in order, even at rounding boundaries.
      for (var i = 1; rises && minutes == null && i <= horizon; i++) {
        e += rate.exercise;
        l += rate.living;
        final net = ana.NetTrimp(e, l, i).net;
        if (ana.strainFromNetTrimp(net) >= target) minutes = i;
      }
      return (zone: rate.zone, bpm: rate.bpm, minutes: minutes, canRise: rises);
    }).toList();
  }
}
