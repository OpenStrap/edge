// Seeded property tests and named examples for BatteryForecaster and
// battery_usage.dart row adapters. Follows the seeded Random pattern in
// test/layout_shift/shift_laws_test.dart and test/battery_forecast_select_test.dart.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/battery_forecast.dart';
import 'package:openstrap_edge/notify/battery_usage.dart';

import 'support/battery_test_support.dart';

const int _kNow = 1800000000;
const int _kDay48 = 48 * 3600;
const int _kGap = 7200;
const int _kFresh = 1800;
const String _kBand = 'BANDA17';
const List<int> _kSeeds = [101, 202, 303, 404, 505];
const Object _keep = Object();

DateTime _dt(int sec) =>
    DateTime.fromMillisecondsSinceEpoch(sec * 1000, isUtc: true);

double _quant(double pct, double step) =>
    (step < 1 ? (pct * 10).round() / 10 : pct.roundToDouble()).clamp(
      0.0,
      100.0,
    );

BatterySample _s(
  int ts,
  double pct, {
  bool? charging = false,
  double? step = 1.0,
  String? band = _kBand,
  String? fw,
}) => BatterySample(
  tsSec: ts,
  pct: pct,
  charging: charging,
  resolutionPct: step,
  physicalBandId: band,
  firmwareVersion: fw,
);

BatterySample _copy(
  BatterySample x, {
  int? ts,
  double? pct,
  Object? charging = _keep,
  Object? step = _keep,
  Object? band = _keep,
  Object? fw = _keep,
}) => BatterySample(
  tsSec: ts ?? x.tsSec,
  pct: pct ?? x.pct,
  charging: identical(charging, _keep) ? x.charging : charging as bool?,
  resolutionPct: identical(step, _keep) ? x.resolutionPct : step as double?,
  physicalBandId: identical(band, _keep) ? x.physicalBandId : band as String?,
  firmwareVersion: identical(fw, _keep) ? x.firmwareVersion : fw as String?,
);

BatteryForecast _run(
  List<BatterySample> samples, {
  int now = _kNow,
  BatteryForecaster f = const BatteryForecaster(),
  String? band = _kBand,
}) => f.forecast(
  samples: samples,
  now: _dt(now),
  wakeAt: _dt(now + 8 * 3600),
  physicalBandId: band,
);

String? _diff(BatteryForecast a, BatteryForecast b) {
  if ((a.isUsable, a.note, a.samplesUsed, a.spanUsed) !=
      (b.isUsable, b.note, b.samplesUsed, b.spanUsed)) {
    return 'header (${a.isUsable},${a.note},${a.samplesUsed},${a.spanUsed}) vs '
        '(${b.isUsable},${b.note},${b.samplesUsed},${b.spanUsed})';
  }
  bool close(double? x, double? y, double e) =>
      (x == null && y == null) ||
      (x != null && y != null && (x - y).abs() <= e);
  if (!close(a.drainPctPerHour, b.drainPctPerHour, 1e-7))
    return 'drain ${a.drainPctPerHour} vs ${b.drainPctPerHour}';
  if (!close(a.currentPct, b.currentPct, 1e-9))
    return 'current ${a.currentPct} vs ${b.currentPct}';
  if (!close(a.predictedPctAtWake, b.predictedPctAtWake, 1e-6))
    return 'wake ${a.predictedPctAtWake} vs ${b.predictedPctAtWake}';
  final ea = a.predictedEmptyAt, eb = b.predictedEmptyAt;
  if ((ea == null) != (eb == null) ||
      (ea != null &&
          eb != null &&
          ea.difference(eb).inMilliseconds.abs() > 1)) {
    return 'emptyAt $ea vs $eb';
  }
  return null;
}

double _tol(double a, double b) => (a - b).abs() < 1e-9 ? 1.0 : 2.0;

double _tailRef(List<BatterySample> run, int i) {
  final v = [run[i].pct, if (i >= 1) run[i - 1].pct, if (i >= 2) run[i - 2].pct]
    ..sort();
  return v.length == 2 ? v[0] : v[v.length ~/ 2];
}

class _RefRun {
  final List<BatterySample> run = [];
  String stop = 'end';
  String? forced;
  int get span => run.length < 2 ? 0 : run.first.tsSec - run.last.tsSec;
}

/// Independent reference walk of the newest uninterrupted discharge run.
_RefRun _walk(List<BatterySample> input, int now, {String? band = _kBand}) {
  final w = _RefRun();
  if (band == null || band.trim().isEmpty) {
    w.forced = 'unknown_band';
    return w;
  }
  final rows = [
    for (final s in input)
      if (s.tsSec >= now - _kDay48 &&
          s.pct.isFinite &&
          s.pct >= 0 &&
          s.pct <= 100)
        s,
  ]..sort((a, b) => b.tsSec.compareTo(a.tsSec));
  if (rows.any((s) => s.tsSec > now && s.physicalBandId == band)) {
    w.forced = 'future';
    return w;
  }
  var i = 0;
  var first = true;
  while (i < rows.length) {
    var j = i;
    while (j < rows.length && rows[j].tsSec == rows[i].tsSec) {
      j++;
    }
    final g = rows.sublist(i, j);
    i = j;
    if (g.first.tsSec > now) continue;
    if (g.any((s) => s.physicalBandId != band)) {
      w.stop = 'band';
      break;
    }
    if (g.any(
      (s) =>
          s.resolutionPct == null ||
          !s.resolutionPct!.isFinite ||
          s.resolutionPct! <= 0,
    )) {
      w.stop = 'resolution';
      break;
    }
    var conflict = false;
    for (final a in g) {
      if (a.firmwareVersion != g[0].firmwareVersion ||
          (a.charging == true) != (g[0].charging == true)) {
        conflict = true;
      }
      for (final b in g) {
        if ((a.pct - b.pct).abs() >
            _tol(a.resolutionPct!, b.resolutionPct!) + 1e-9)
          conflict = true;
      }
    }
    if (conflict) {
      w.stop = 'conflict';
      break;
    }
    final keep = g.reduce((a, b) {
      final step = a.resolutionPct!.compareTo(b.resolutionPct!);
      return step != 0 ? (step < 0 ? a : b) : (a.pct <= b.pct ? a : b);
    });
    if (keep.charging == true) {
      if (first) {
        w.forced = 'charging';
      } else {
        w.stop = 'charging';
      }
      break;
    }
    first = false;
    if (w.run.isNotEmpty) {
      final prev = w.run.last;
      if (prev.firmwareVersion != keep.firmwareVersion) {
        w.stop = 'firmware';
        break;
      }
      if (prev.tsSec - keep.tsSec > _kGap) {
        w.stop = 'gap';
        break;
      }
      var rose = false;
      for (var bi = 0; bi < w.run.length && !rose; bi++) {
        if (keep.pct <
            _tailRef(w.run, bi) -
                _tol(keep.resolutionPct!, w.run[bi].resolutionPct!) -
                1e-9) {
          rose = true;
        }
      }
      if (rose) {
        w.stop = 'rise';
        break;
      }
    }
    w.run.add(keep);
  }
  return w;
}

int? _fineIdx(List<BatterySample> run) {
  for (var i = 0; i < run.length; i++) {
    if (run[i].resolutionPct! < 1.0) return i;
  }
  return null;
}

List<BatterySample> _cleanRun({
  int n = 30,
  int spacing = 600,
  int newestAge = 120,
  double rate = 2.0,
  double newestPct = 55.0,
  double Function(int i)? stepOf,
  String? fw,
}) {
  final out = <BatterySample>[];
  for (var i = 0; i < n; i++) {
    final step = stepOf?.call(i) ?? 1.0;
    out.add(
      _s(
        _kNow - newestAge - i * spacing,
        _quant(newestPct + rate * i * spacing / 3600, step),
        step: step,
        fw: fw,
      ),
    );
  }
  return out;
}

List<BatterySample> _genHistory(Random rng) {
  final n = rng.nextInt(41), mode = rng.nextInt(4);
  const ages = [0, 30, 120, 300, 900, 1500, 1799, 1800, 1801, 2400, 5000];
  var ts =
      _kNow -
      (rng.nextInt(5) == 0 ? ages[rng.nextInt(ages.length)] : rng.nextInt(900));
  const rates = [0.0, 0.3, 0.8, 1.5, 3.0, 6.0, 12.0, 30.0];
  final rate = rates[rng.nextInt(rates.length)];
  var pct = 20 + rng.nextDouble() * 70;
  const gaps = [60, 120, 300, 600, 900, 1800, 3600, 7199, 7200, 7201, 9000];
  final rows = <BatterySample>[];
  double stepOf(int i) => switch (mode) {
    0 => 1.0,
    1 => 0.1,
    2 => rng.nextBool() ? 1.0 : 0.1,
    _ => (i ~/ 6).isEven ? 0.1 : 1.0,
  };
  for (var i = 0; i < n; i++) {
    final step = stepOf(i), roll = rng.nextInt(30);
    final bool? chg = roll == 0 ? true : (roll < 10 ? null : false);
    final row = _s(
      ts,
      _quant(rng.nextInt(25) == 0 ? pct + 8 : pct, step),
      charging: chg,
      step: step,
    );
    if (ts != _kNow - _kDay48) rows.add(row);
    if (rng.nextInt(14) == 0) {
      final os = step < 1 ? 1.0 : 0.1;
      rows.add(switch (rng.nextInt(4)) {
        0 => row,
        1 => _s(
          ts,
          _quant(row.pct + (rng.nextDouble() - 0.5) * 1.5, os),
          charging: chg == true ? true : (rng.nextBool() ? null : false),
          step: os,
        ),
        2 => _s(ts, _quant(row.pct + 5, step), charging: chg, step: step),
        _ => _s(ts, row.pct, charging: !(chg == true), step: step),
      });
    }
    final dtSec = gaps[rng.nextInt(gaps.length)];
    pct = (pct + rate * dtSec / 3600 + (rng.nextDouble() - 0.5) * 0.3).clamp(
      0.0,
      100.0,
    );
    if (rng.nextInt(40) == 0)
      pct = (pct - 3 - rng.nextInt(5)).clamp(0.0, 100.0);
    ts -= dtSec;
  }
  if (rng.nextInt(30) == 0)
    rows.add(_s(_kNow + 1 + rng.nextInt(600), 30.0 + rng.nextInt(60)));
  if (rng.nextInt(8) == 0) {
    for (var k = 0; k < 3; k++) {
      rows.add(
        _s(
          _kNow - _kDay48 - 1 - rng.nextInt(30000),
          20.0 + rng.nextInt(70),
          step: rng.nextBool() ? 1.0 : 0.1,
        ),
      );
    }
  }
  return rows;
}

String _fmt(List<BatterySample> h) {
  final s = [...h]..sort((a, b) => b.tsSec.compareTo(a.tsSec));
  return s.isEmpty
      ? '  (empty)'
      : s
            .map(
              (r) =>
                  '  t=${r.tsSec - _kNow}s pct=${r.pct} step=${r.resolutionPct} '
                  'chg=${r.charging} band=${r.physicalBandId} fw=${r.firmwareVersion}',
            )
            .join('\n');
}

List<BatterySample> _shrink(
  List<BatterySample> h,
  bool Function(List<BatterySample>) fails,
) {
  var cur = [...h], chunk = max(1, cur.length ~/ 2);
  while (true) {
    var changed = false, s = 0;
    while (s < cur.length) {
      final cand = [
        ...cur.sublist(0, s),
        ...cur.sublist(min(s + chunk, cur.length)),
      ];
      if (fails(cand)) {
        cur = cand;
        changed = true;
      } else {
        s += chunk;
      }
    }
    if (chunk == 1 && !changed) break;
    if (chunk > 1) chunk = max(1, chunk ~/ 2);
  }
  return cur;
}

String? _checkInvariants(
  List<BatterySample> h, {
  BatteryForecaster f = const BatteryForecaster(),
}) {
  final o = _run(h, f: f);
  final ref = _walk(h, _kNow);
  final run = ref.run;
  final complete =
      o.drainPctPerHour != null &&
      o.currentPct != null &&
      o.predictedPctAtWake != null &&
      o.predictedEmptyAt != null;
  final abstained =
      o.drainPctPerHour == null &&
      o.currentPct == null &&
      o.predictedPctAtWake == null &&
      o.predictedEmptyAt == null &&
      o.note != null;
  if (!complete && !abstained) return 'partial forecast: $o';
  if (abstained && f.willNotSurvive(o))
    return 'willNotSurvive true on abstention: ${o.note}';
  if (ref.forced == 'charging' &&
      !(abstained && o.note == ForecastNote.charging)) {
    return 'newest charging must abstain with charging; got ${o.note}';
  }
  if (ref.forced == 'future' && o.isUsable) return 'future row must abstain';
  if (o.isUsable) {
    if (!(o.drainPctPerHour! > 0 &&
        o.drainPctPerHour! <= f.maxPlausibleDrainPctPerHour)) {
      return 'drain out of range: ${o.drainPctPerHour}';
    }
    if (o.samplesUsed < f.minSamples || o.spanUsed < f.minSpan) {
      return 'below minimum coverage: n=${o.samplesUsed} span=${o.spanUsed}';
    }
    if (o.samplesUsed > run.length || o.spanUsed.inSeconds > ref.span) {
      return 'used beyond run (${ref.stop}): n=${o.samplesUsed}/${run.length} span=${o.spanUsed.inSeconds}/${ref.span}';
    }
    if (run.isEmpty || _kNow - run.first.tsSec > _kFresh) {
      return 'usable despite stale head: age=${run.isEmpty ? -1 : _kNow - run.first.tsSec}';
    }
    final fi = _fineIdx(run);
    final anchor = fi != null ? run[fi] : run.first;
    if ((anchor.pct - o.currentPct!).abs() > 1e-9) {
      return 'wrong anchor pct: got ${o.currentPct}, expected ${anchor.pct}';
    }
    if (_kNow - anchor.tsSec > _kGap)
      return 'usable despite stale anchor: age=${_kNow - anchor.tsSec}';
    final hoursToWake = (_kNow + 8 * 3600 - anchor.tsSec) / 3600.0;
    final wantWake = o.currentPct! - o.drainPctPerHour! * hoursToWake;
    final wantEmpty =
        anchor.tsSec + o.currentPct! / o.drainPctPerHour! * 3600.0;
    if ((o.predictedPctAtWake! - wantWake).abs() >
            o.drainPctPerHour! / 3600.0 + 1e-6 ||
        (o.predictedEmptyAt!.millisecondsSinceEpoch / 1000.0 - wantEmpty)
                .abs() >
            1.0) {
      return 'wake/empty inconsistent with anchor $anchor';
    }
  }
  final rnd = Random(
    h.length * 7919 + h.fold<int>(0, (a, r) => (a + r.tsSec) % 100003),
  );
  final shuffled = [...h]..shuffle(rnd);
  final dup = [
    ...h,
    for (var k = 0; k < min(3, h.length); k++) h[rnd.nextInt(h.length)],
  ]..shuffle(rnd);
  final withOld = [
    ...h,
    for (var k = 0; k < 3; k++)
      _s(
        _kNow - _kDay48 - 1 - rnd.nextInt(40000),
        20.0 + rnd.nextInt(70),
        step: rnd.nextBool() ? 1.0 : 0.1,
      ),
  ];
  for (final (label, alt) in [
    ('repeat', h),
    ('shuffle', shuffled),
    ('dup', dup),
    ('>48h', withOld),
  ]) {
    final d = _diff(o, _run(alt, f: f));
    if (d != null) return '$label invariance failed: $d';
  }
  return null;
}

void main() {
  // why: single pass over 1,500 seeded random histories checks completeness,
  // drain bounds, anchor projection, run-membership, freshness, coverage
  // minimums, determinism, permutation/duplicate/48h invariance, and safe abstention.
  test(
    'property: universal forecast invariants hold over seeded random histories',
    () {
      var usable = 0;
      for (final seed in _kSeeds) {
        final rng = Random(seed);
        for (var i = 0; i < 300; i++) {
          final h = _genHistory(rng);
          final err = _checkInvariants(h);
          if (err != null) {
            final small = _shrink(h, (c) => _checkInvariants(c) != null);
            fail(
              'seed=$seed case=$i: $err\nshrunk (${small.length} rows):\n${_fmt(small)}',
            );
          }
          if (_run(h).isUsable) usable++;
        }
      }
      expect(
        usable,
        greaterThan(100),
        reason: 'generator must produce usable histories',
      );
    },
  );

  // why: shifting `now` forward within freshness must never alter anchor-based predictions.
  test(
    'property: predictions are invariant to shifting now within freshness',
    () {
      var checked = 0;
      for (final seed in _kSeeds) {
        final rng = Random(seed);
        for (var i = 0; i < 40; i++) {
          final h = _cleanRun(
            newestAge: 60,
            rate: 0.5 + rng.nextDouble() * 4,
            newestPct: 40 + rng.nextInt(50).toDouble(),
            stepOf: (_) => rng.nextBool() ? 1.0 : 0.1,
          );
          final a = _run(h);
          if (!a.isUsable) continue;
          checked++;
          final shift = 60 * (1 + rng.nextInt(5));
          final b = const BatteryForecaster().forecast(
            samples: h,
            now: _dt(_kNow + shift),
            wakeAt: _dt(_kNow + 8 * 3600),
            physicalBandId: _kBand,
          );
          expect(
            _diff(a, b),
            isNull,
            reason: 'seed=$seed case=$i shift=${shift}s\n${_fmt(h)}',
          );
        }
      }
      expect(checked, greaterThan(100));
    },
  );

  // why: charging, band, firmware, and null-resolution boundaries end the run,
  // while null and false charging are equivalent everywhere.
  // catches: charges ignored or bands/firmware mixed, or discarding tail
  //          recovery.
  test('property: context breaks end runs and null charging equals false', () {
    for (final seed in _kSeeds) {
      final rng = Random(seed);
      for (var i = 0; i < 30; i++) {
        final k = 14 + rng.nextInt(12);
        final h = _cleanRun(
          n: 30,
          rate: 0.8 + rng.nextDouble() * 3.5,
          fw: '50.1.3',
        );
        final base = _run(h);
        final mixed = [
          for (final r in h) rng.nextBool() ? _copy(r, charging: null) : r,
        ];
        expect(
          _diff(base, _run(mixed)),
          isNull,
          reason:
              'seed=$seed case=$i null vs false charging diverged\n${_fmt(mixed)}',
        );
        final headChg = _run([_copy(h[0], charging: true), ...h.sublist(1)]);
        expect(
          (headChg.isUsable, headChg.note),
          (false, ForecastNote.charging),
          reason: 'seed=$seed case=$i',
        );
        final badBand = _run(h, band: rng.nextBool() ? '' : '   ');
        expect(
          (badBand.isUsable, badBand.note),
          (false, 'unknown_band'),
          reason: 'seed=$seed case=$i',
        );
        final kind = i % 5;
        final broken = [
          for (var j = 0; j < h.length; j++)
            j < k
                ? h[j]
                : switch (kind) {
                    0 => j == k ? _copy(h[j], charging: true) : h[j],
                    1 => _copy(h[j], band: 'BANDB29'),
                    2 => _copy(h[j], band: null),
                    3 => _copy(h[j], fw: rng.nextBool() ? '50.2.4' : null),
                    _ => _copy(h[j], step: null),
                  },
        ];
        final o = _run(broken);
        expect(
          (o.isUsable, o.samplesUsed),
          (true, k),
          reason: 'seed=$seed case=$i kind=$kind k=$k\n${_fmt(broken)}',
        );
      }
    }
  });

  // why: exact gap (7200/7201s), freshness (1800/1801s), fine-anchor age (7200/7201s),
  // future timestamp, and minSamples/minSpan boundaries must not drift off by one.
  // catches: treating 48h lookback as current, off-by-one boundaries, or
  //          spanning a 24h gap.
  test('gap, freshness, anchor-age, future, and coverage boundaries', () {
    for (final gap in [7199, 7200, 7201, 7260]) {
      final h = _cleanRun(n: 26, rate: 2.0);
      const k = 14;
      final shifted = [
        for (var i = 0; i < h.length; i++)
          i < k ? h[i] : _copy(h[i], ts: h[i].tsSec - (gap - 600)),
      ];
      final o = _run(shifted);
      expect(
        (o.isUsable, o.samplesUsed),
        (true, gap <= _kGap ? h.length : k),
        reason: 'gap=$gap',
      );
    }
    for (final age in [1799, 1800, 1801, 2400]) {
      expect(
        _run(_cleanRun(n: 20, rate: 2.0, newestAge: age)).isUsable,
        age <= _kFresh,
        reason: 'age=$age',
      );
    }
    // Rows 600 s apart; newestAge = fineAge % 600 puts the newest fine row
    // exactly fineAge old (7200 s is usable, 7201 s is not).
    for (final fineAge in [7199, 7200, 7201, 9000]) {
      final h = _cleanRun(
        n: 50,
        spacing: 600,
        newestAge: fineAge % 600,
        rate: 2.0,
      );
      final c = [
        for (final r in h)
          _kNow - r.tsSec >= fineAge
              ? _copy(r, pct: _quant(r.pct, 0.1), step: 0.1)
              : r,
      ];
      expect(
        (c.any((r) => _kNow - r.tsSec == fineAge), _run(c).isUsable),
        (true, fineAge <= _kGap),
        reason: 'fineAge=$fineAge',
      );
    }
    final clean = _cleanRun(n: 20, rate: 2.0, newestAge: 120);
    expect(_run([...clean, _s(_kNow + 1, 54)]).isUsable, isFalse);
    expect(_run([_s(_kNow, 54), ...clean]).isUsable, isTrue);

    const custom = BatteryForecaster(
      minSamples: 5,
      minSpan: Duration(hours: 1),
    );
    expect(
      _run([
        for (var i = 0; i < 4; i++) _s(_kNow - 60 - i * 3600, 60.0 + i * 2),
      ], f: custom).isUsable,
      isFalse,
    );
    expect(
      _run([
        for (var i = 0; i < 5; i++)
          _s(_kNow - 60 - (i == 4 ? 3599 : i * 900), 60.0 + i),
      ], f: custom).isUsable,
      isFalse,
    );
    expect(
      _run([
        for (var i = 0; i < 5; i++) _s(_kNow - 60 - i * 900, 60.0 + i),
      ], f: custom).isUsable,
      isTrue,
    );

    final now = _dt(_kNow);
    expect(batteryFreshnessTimeout(const [], now), isNull);
    expect(
      batteryFreshnessTimeout([batteryRow(_kNow, 60)], now),
      const Duration(seconds: 1801),
    );
    expect(
      batteryFreshnessTimeout([batteryRow(_kNow - 1800, 60)], now),
      const Duration(seconds: 1),
    );
    expect(
      batteryFreshnessTimeout([batteryRow(_kNow - 1801, 60)], now),
      isNull,
    );
  });

  // why: agreeing same-timestamp pairs count once and prefer the finer gauge
  // (including null vs false charging); disagreeing pairs stop the run.
  // catches: counting duplicated observations as independent estimator
  //          samples.
  test(
    'property: same-timestamp coalescing keeps finer step and stops on conflict',
    () {
      for (final seed in _kSeeds) {
        final rng = Random(seed);
        for (var i = 0; i < 20; i++) {
          final rate = 1.5 + rng.nextDouble() * 2;
          final k = 14 + rng.nextInt(8);
          // Coarse head + coarse row 1 with fine rows older: adding a fine twin at
          // row 1 must anchor to the fine twin (not the coarse twin).
          final mixedBase = _cleanRun(
            n: 24,
            rate: rate,
            fw: '50.1.3',
            stepOf: (j) => j < 2 ? 1.0 : 0.1,
          );
          final fineTwin = _s(
            mixedBase[1].tsSec,
            mixedBase[1].pct + 0.4,
            step: 0.1,
            charging: null,
            fw: '50.1.3',
          );
          final coalesced = _run([...mixedBase, fineTwin]);
          expect(
            coalesced.isUsable,
            isTrue,
            reason: 'seed=$seed case=$i\n${_fmt([...mixedBase, fineTwin])}',
          );
          expect(
            coalesced.currentPct,
            closeTo(fineTwin.pct, 1e-9),
            reason: 'seed=$seed case=$i finer step must win',
          );

          final h = _cleanRun(n: 24, rate: rate, fw: '50.1.3');
          expect(
            _run([...h, _copy(h[k], charging: null)]).samplesUsed,
            h.length,
            reason: 'seed=$seed case=$i null/false pair must coalesce',
          );
          final conflictRow = switch (i % 3) {
            0 => _copy(h[k], pct: h[k].pct + 5),
            1 => _copy(h[k], charging: true),
            _ => _copy(h[k], fw: '50.2.4'),
          };
          final cut = _run([...h, conflictRow]);
          expect(
            (cut.isUsable, cut.samplesUsed),
            (true, k),
            reason:
                'seed=$seed case=$i conflict at $k must exclude k and older',
          );
        }
      }
    },
  );

  // why: cumulative rises above tolerance (including unflagged hidden charges)
  // terminate the run, while a single raised spike does not.
  test(
    'property: cumulative rises and hidden charges end runs, lone spikes survive',
    () {
      for (final (rise, ok) in [(0.9, true), (1.2, false)]) {
        final h = [
          _s(_kNow - 60, 70.0 + rise, step: 0.1),
          for (var i = 0; i < 6; i++)
            _s(_kNow - 120 - i * 1800, 70.0 + i, step: 0.1),
        ];
        expect(_run(h).isUsable, ok, reason: 'same-step rise=$rise');
      }
      for (final seed in _kSeeds) {
        final rng = Random(seed);
        for (var i = 0; i < 20; i++) {
          final h = _cleanRun(n: 24, rate: 1.5 + rng.nextDouble() * 2.5);
          final idx = i == 0 ? 1 : 1 + rng.nextInt(h.length - 2);
          final amt = [1.0, 2.0, 5.0, 15.0][rng.nextInt(4)];
          final spiked = [...h]
            ..[idx] = _copy(h[idx], pct: min(100.0, h[idx].pct + amt));
          final o1 = _run(h), o2 = _run(spiked);
          expect(
            o2.isUsable,
            isTrue,
            reason: 'seed=$seed case=$i idx=$idx amt=$amt\n${_fmt(spiked)}',
          );
          expect(
            o2.spanUsed,
            greaterThanOrEqualTo(o1.spanUsed),
            reason: 'seed=$seed case=$i idx=$idx',
          );
        }
      }
      for (final seed in _kSeeds) {
        final rng = Random(seed);
        for (var c = 0; c < 10; c++) {
          final rho = [0.5, 0.8, 1.5][rng.nextInt(3)],
              stepMin = [1, 3, 5][rng.nextInt(3)];
          final mode = rng.nextInt(3), p0 = 25.0 + rng.nextInt(35);
          double stepFor(int k) => switch (mode) {
            0 => 1.0,
            1 => 0.1,
            _ => k.isEven ? 0.1 : 1.0,
          };
          final t0 = _kNow - 4 * 3600;
          final rows = [
            for (var j = 24; j >= 0; j--)
              _s(t0 - j * 600, _quant(p0 + j * 2.0 * 600 / 3600, 1.0)),
          ];
          final dur = min(((99 - p0) / rho).floor(), 40);
          var prev = p0;
          for (var k = 1; k * stepMin <= dur; k++) {
            final st = stepFor(k);
            prev = max(prev, _quant(p0 + rho * k * stepMin, st));
            rows.add(_s(t0 + k * stepMin * 60, prev, step: st));
          }
          for (final m in [15, dur, dur + 15]) {
            final now = t0 + m * 60;
            expect(
              _run(
                rows.where((r) => r.tsSec <= now).toList(),
                now: now,
              ).isUsable,
              isFalse,
              reason:
                  'seed=$seed c=$c rho=$rho int=${stepMin}m mode=$mode m=$m',
            );
          }
        }
      }
    },
  );

  // why: gauge comes strictly from resolution_pct, coarse readings never bias
  // a fine fit, and source/generation labels on DB rows change nothing.
  // catches: source-based or generation-based gauge inference.
  test(
    'property: resolution labels and coarse perturbations preserve fine fit',
    () {
      var applied = 0;
      for (final seed in _kSeeds) {
        final rng = Random(seed);
        for (var i = 0; i < 20; i++) {
          final h = _cleanRun(
            n: 30,
            rate: 1.0 + rng.nextDouble() * 3,
            stepOf: (k) => k % 3 == 0 ? 0.1 : 1.0,
          );
          final o1 = _run(h);
          if (!o1.isUsable) continue;
          final moved = [
            for (final r in h)
              r.resolutionPct! < 1
                  ? r
                  : _copy(
                      r,
                      pct: (r.pct + [-1.0, 0.0, 1.0, 1.5][rng.nextInt(4)])
                          .clamp(0.0, 100.0),
                    ),
          ];
          if (_walk(moved, _kNow).run.length != _walk(h, _kNow).run.length)
            continue;
          applied++;
          final o2 = _run(moved);
          expect(o2.isUsable, isTrue, reason: 'seed=$seed case=$i');
          expect(
            (o2.drainPctPerHour! - o1.drainPctPerHour!).abs(),
            lessThan(1e-9),
            reason: 'seed=$seed case=$i',
          );
          expect(
            (o2.currentPct! - o1.currentPct!).abs(),
            lessThan(1e-9),
            reason: 'seed=$seed case=$i',
          );
        }
      }
      expect(applied, greaterThan(20));
      final labeled = [
        for (var k = 0; k < 20; k++)
          _s(
            _kNow - 60 - k * 600,
            (60.0 + k) + (k < 3 ? 0.4 : 0.0),
            step: k < 3 ? 1.0 : 0.1,
          ),
      ];
      expect(_run(labeled).currentPct, 63.0);

      final rows = [
        for (var h = 0; h < 5; h++)
          batteryRow(
            _kNow - 60 - h * 3600,
            72.0 + h * 2,
            step: 0.1,
            source: 'accepted_event',
          ),
        batteryRow(_kNow, 73.5, step: 1.0, source: 'accepted_poll'),
      ];
      final a = forecastBatteryUsage(
        rows: rows,
        physicalBandId: _kBand,
        now: _dt(_kNow),
      );
      final b = forecastBatteryUsage(
        rows: [
          for (final r in rows)
            {...r, 'source': 'accepted_event', 'generation': 'gen5'},
        ],
        physicalBandId: _kBand,
        now: _dt(_kNow),
      );
      expect(
        (a.drainPctPerHour, a.currentPct, b.drainPctPerHour, b.currentPct),
        (2.0, 72.0, 2.0, 72.0),
      );
    },
  );

  // why: firmwareBatteryUsage includes only observation-time proven rows for the
  // band, splits on firmware changes, and joins renewed same-version witnesses.
  test(
    'property: firmwareBatteryUsage enforces witness proof and joins same version',
    () {
      final rng = Random(42);
      for (var i = 0; i < 20; i++) {
        final rows = [
          for (var h = 14; h >= 0; h--)
            batteryRow(
              _kNow - h * 3600,
              60.0 + h * (h >= 10 ? 2.0 : 1.5),
              step: 0.1,
              source: 'accepted_event',
              domain: (h >= 5 && h < 10) && i.isEven
                  ? null
                  : (rng.nextBool() ? 'strap_utc' : 'phone_utc'),
              fw: h >= 10 ? '50.1.3' : (h >= 5 ? '50.99.7' : '50.2.4'),
              obsAt: h >= 10
                  ? _kNow - h * 3600 - 1 - rng.nextInt(100)
                  : (h >= 5
                        ? (i.isEven
                              ? _kNow - h * 3600 - 1
                              : _kNow - h * 3600 + 60)
                        : _kNow - 4 * 3600 + 1),
            ),
        ]..shuffle(rng);
        final windows = firmwareBatteryUsage(
          rows: rows,
          physicalBandId: _kBand,
        );
        expect(
          windows.map((w) => (w.firmware, w.forecast.samplesUsed)).toList(),
          [('50.2.4', 4), ('50.1.3', 5)],
          reason: 'seed=42 case=$i',
        );
      }
    },
  );

  group('named examples', () {
    // why: independent arithmetic check (8 pp over 4 h = 2.0 pp/h, empty in 36 h)
    // and 500-row dense run without hidden truncation inside forecastBatteryUsage.
    // catches: always abstaining, zero fallback, or a second estimator with
    //          wrong units.
    test('continuous discharge arithmetic and dense 500-row run', () {
      final base = [
        for (var h = 0; h < 5; h++) batteryRow(_kNow - h * 3600, 72.0 + h * 2),
      ];
      final f = forecastBatteryUsage(
        rows: base,
        physicalBandId: _kBand,
        now: _dt(_kNow),
      );
      expect(
        (f.drainPctPerHour, f.currentPct, f.samplesUsed, f.predictedEmptyAt),
        (2.0, 72.0, 5, _dt(_kNow).add(const Duration(hours: 36))),
      );
      final dense = forecastBatteryUsage(
        rows: [
          for (var m = 0; m < 500; m++)
            batteryRow(_kNow - m * 60, 72.0 + m / 32, source: null),
        ],
        physicalBandId: _kBand,
        now: _dt(_kNow),
      );
      expect(
        (dense.isUsable, dense.samplesUsed, dense.spanUsed, dense.currentPct),
        (true, 500, const Duration(minutes: 499), 72.0),
      );
    });

    // why: live links interleave null-charging phone_utc polls with false-charging
    // strap_utc events; a single +0.1% uptick must not end a 6 h event run; and a
    // fresh whole poll keeps a fine anchor younger than 2 h usable.
    test(
      'live cadence interleaving, +0.1% uptick, and fresh poll over fine anchor',
      () {
        double pctAt(int ts) =>
            double.parse((60 + (_kNow - ts) / 3600 * 2).toStringAsFixed(1));
        final live = [
          for (var t = _kNow - 6 * 3600; t <= _kNow - 30; t += 300)
            batteryRow(
              t,
              pctAt(t),
              step: 0.1,
              charging: null,
              fw: null,
              domain: 'phone_utc',
              source: 'accepted_poll',
            ),
          for (var t = _kNow - 6 * 3600 + 90; t <= _kNow - 60; t += 180)
            batteryRow(
              t,
              pctAt(t),
              step: 0.1,
              charging: 0,
              fw: null,
              domain: 'strap_utc',
              source: 'accepted_event',
            ),
        ];
        final liveOut = forecastBatteryUsage(
          rows: live,
          physicalBandId: _kBand,
          now: _dt(_kNow),
        );
        expect(liveOut.isUsable, isTrue);
        expect(liveOut.drainPctPerHour, closeTo(2.0, 0.03));

        final events = [
          for (var i = 0; i < 120; i++)
            batteryRow(
              _kNow - 60 - i * 180,
              double.parse((50 + i * 0.1).toStringAsFixed(1)),
              step: 0.1,
              charging: 0,
              fw: null,
              domain: 'strap_utc',
              source: 'accepted_event',
            ),
        ];
        events[10]['battery_pct'] = (events[11]['battery_pct'] as double) + 0.1;
        expect(
          forecastBatteryUsage(
            rows: events,
            physicalBandId: _kBand,
            now: _dt(_kNow),
          ).isUsable,
          isTrue,
        );

        final shifted = [
          for (final r in live) {...r, 'ts': (r['ts'] as int) - 31 * 60},
          batteryRow(
            _kNow,
            61.0,
            step: 1.0,
            charging: null,
            fw: null,
            domain: 'phone_utc',
            source: 'accepted_poll',
          ),
        ];
        final freshPoll = forecastBatteryUsage(
          rows: shifted,
          physicalBandId: _kBand,
          now: _dt(_kNow),
        );
        expect(
          (freshPoll.isUsable, freshPoll.currentPct),
          (true, pctAt(_kNow - 60)),
        );
      },
    );

    // why: measured event-gap fixture preserves fine-event fit and anchor against
    // interleaved whole-percent polls.
    test('measured synthetic mixed gauges preserve event fit and anchor', () {
      final exported =
          jsonDecode(
                File(
                  'test/support/battery_mixed_gauge_rows.json',
                ).readAsStringSync(),
              )
              as List;
      final rows = [
        for (final raw in exported)
          {
            ...Map<String, dynamic>.from(raw as Map),
            'physical_band_id': _kBand,
            'firmware_version': '50.1.3',
            'firmware_observed_at': (raw['ts'] as int) - 1,
            'timestamp_domain': raw['source'] == 'band_event'
                ? 'strap_utc'
                : 'phone_utc',
            'source': raw['source'] == 'band_event'
                ? 'accepted_event'
                : 'accepted_poll',
            'resolution_pct': raw['source'] == 'band_event' ? 0.1 : 1.0,
            'charging': raw['source'] == 'band_event' ? raw['charging'] : null,
          },
      ];
      final now = _dt(rows.last['ts'] as int);
      final actual = forecastBatteryUsage(
        rows: rows,
        physicalBandId: _kBand,
        now: now,
      );
      final control = const BatteryForecaster().forecast(
        physicalBandId: _kBand,
        now: now,
        wakeAt: now,
        samples: [
          for (final r in rows)
            if (r['source'] == 'accepted_event')
              _s(
                r['ts'] as int,
                (r['battery_pct'] as num).toDouble(),
                step: 0.1,
              ),
        ],
      );
      expect(
        (
          control.isUsable,
          actual.isUsable,
          actual.currentPct,
          actual.drainPctPerHour,
          actual.predictedEmptyAt,
        ),
        (true, true, 60.0, control.drainPctPerHour, control.predictedEmptyAt),
      );
    });
  });
}
