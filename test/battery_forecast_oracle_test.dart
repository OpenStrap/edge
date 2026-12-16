// Independent oracle for the battery forecaster (#1178 step-back), written from
// edge.research/band-battery/oracle/spec.md only. It has its own reference model
// of "the run" (below) and shares no helper with the production code or its
// tests.
//
// Layout: one test per spec statement, S1..S15 (names start with the number).
//  * S1, S2, S3, S13, S14 (and the run-membership statements S4–S9 through the
//    reference run) are checked on EVERY seeded random history.
//  * The rest are targeted and metamorphic constructions.
//  * Checks that need an API today's declarations cannot express are skipped with
//    "compile-blocked" (see test/support/battery_oracle_adapter.dart); they are
//    written against the intended row shape [R] and activate when the adapter
//    learns the field.
//  * Checks tagged [A1] rest on assumption A1: "when the reference run is clean
//    and long enough, the forecast uses the whole run". The spec says the run is
//    what the forecast MAY use, so [A1] is a lower bound the spec does not state
//    outright. See the hand-back ambiguity list.
//
// On failure each test prints the seed, the smallest failing history (rows are
// shrunk by deletion), the expected result and the actual result.
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/battery_forecast.dart';

import 'support/battery_oracle_adapter.dart';

const int kNow = 1800000000;
const int kDay48 = 48 * 3600;
const int kGap = 7200; // batteryUsageMaxGap, seconds
const int kReadingAge = 1800; // maxReadingAge, seconds
const List<int> kSeeds = [101, 202, 303, 404, 505];
const int kPerSeed = 300;

DateTime dt(int s) => DateTime.fromMillisecondsSinceEpoch(s * 1000, isUtc: true);

Out go(List<R> h,
        {int now = kNow,
        BatteryForecaster f = const BatteryForecaster(),
        String? band = kBand}) =>
    runForecast(h,
        now: dt(now), wakeAt: dt(now + 8 * 3600), band: band, forecaster: f);

// ───────────────────────── reference model ─────────────────────────

double tol(R a, R b) => (a.step! - b.step!).abs() < 1e-9 ? 1.0 : 2.0;

double _median(List<double> v) {
  final s = [...v]..sort();
  if (s.length == 1) return s[0];
  // Two values (b with one newer neighbour): the spec does not say which. The
  // lone-spike statement (S10) only holds with the lower one, so use it: it is
  // also the most permissive reading, which keeps every upper bound sound.
  if (s.length == 2) return s[0];
  return s[1];
}

/// The newest-first run the spec lets the forecast use.
class Walk {
  final List<R> run = []; // one reading per ts, newest first
  String stop = 'end'; // charging|band|firmware|gap|dedupe|resolution|rise|end
  String? forced; // charging|future|unknown_band: result must abstain
  int get span => run.length < 2 ? 0 : run.first.ts - run.last.ts;
}

/// [strict] true: a Statement-9 violation ends the run. false: the violating
/// row is skipped and the walk continues (the most permissive reading, used for
/// upper bounds).
Walk walk(List<R> input, int now, {required bool strict, String? band = kBand}) {
  final w = Walk();
  if (band == null || band.isEmpty) {
    w.forced = 'unknown_band';
    return w;
  }
  final rows = input.where((r) => r.ts >= now - kDay48).toList();
  if (rows.any((r) => r.ts > now && r.band == band && r.pct >= 0 && r.pct <= 100)) {
    w.forced = 'future';
    return w;
  }
  rows.sort((a, b) => b.ts.compareTo(a.ts));
  var i = 0;
  var first = true;
  while (i < rows.length) {
    var j = i;
    while (j < rows.length && rows[j].ts == rows[i].ts) {
      j++;
    }
    final g = rows.sublist(i, j);
    i = j;
    if (g.any((r) => r.band != band)) {
      w.stop = g.every((r) => r.band != band) ? 'band' : 'dedupe';
      break;
    }
    if (g.any((r) => r.step == null)) {
      w.stop = 'resolution';
      break;
    }
    var disagree = false;
    for (final a in g) {
      if (a.fw != g[0].fw || a.charging != g[0].charging) disagree = true;
      for (final b in g) {
        if ((a.pct - b.pct).abs() > tol(a, b) + 1e-9) disagree = true;
      }
    }
    if (disagree) {
      w.stop = 'dedupe';
      break;
    }
    final keep = g.reduce((a, b) => b.step! < a.step! ? b : a);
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
      if (prev.fw != keep.fw) {
        w.stop = 'firmware';
        break;
      }
      if (prev.ts - keep.ts > kGap) {
        w.stop = 'gap';
        break;
      }
      var viol = false;
      for (var bi = 0; bi < w.run.length && !viol; bi++) {
        final b = w.run[bi];
        final nb = <double>[b.pct];
        if (bi >= 1) nb.add(w.run[bi - 1].pct);
        if (bi >= 2) nb.add(w.run[bi - 2].pct);
        final l = _median(nb);
        if (keep.pct < l - tol(keep, b) - 1e-9) viol = true;
      }
      if (viol) {
        if (strict) {
          w.stop = 'rise';
          break;
        }
        continue;
      }
    }
    w.run.add(keep);
  }
  return w;
}

String tagOfStop(String stop) => switch (stop) {
      'charging' => 'S4',
      'band' || 'firmware' => 'S5',
      'gap' => 'S6',
      'resolution' => 'S11',
      'rise' => 'S9',
      _ => 'S7', // 'end'/'dedupe': readings double counted or same-ts mishandled
    };

int? tenthsIdx(List<R> run) {
  for (var i = 0; i < run.length; i++) {
    if (run[i].tenths) return i;
  }
  return null;
}

// ───────────────────────── universal checks ─────────────────────────

class V {
  V(this.tag, this.msg);
  final String tag;
  final String msg;
}

String? diffOut(Out a, Out b) {
  if (a.usable != b.usable) return 'usable ${a.usable} vs ${b.usable}';
  if (a.note != b.note) return 'note ${a.note} vs ${b.note}';
  if (a.samplesUsed != b.samplesUsed) {
    return 'samplesUsed ${a.samplesUsed} vs ${b.samplesUsed}';
  }
  if (a.spanUsed != b.spanUsed) return 'spanUsed ${a.spanUsed} vs ${b.spanUsed}';
  bool close(double? x, double? y, double e) =>
      (x == null && y == null) || (x != null && y != null && (x - y).abs() <= e);
  if (!close(a.drain, b.drain, 1e-7)) return 'drain ${a.drain} vs ${b.drain}';
  if (!close(a.current, b.current, 1e-9)) return 'current ${a.current} vs ${b.current}';
  if (!close(a.atWake, b.atWake, 1e-6)) return 'atWake ${a.atWake} vs ${b.atWake}';
  final ea = a.emptyAt, eb = b.emptyAt;
  if ((ea == null) != (eb == null) ||
      (ea != null && eb != null && (ea.difference(eb)).inMilliseconds.abs() > 1)) {
    return 'emptyAt $ea vs $eb';
  }
  return null;
}

List<V> checkOne(List<R> h, {BatteryForecaster f = const BatteryForecaster()}) {
  final vs = <V>[];
  final Out o;
  try {
    o = go(h, f: f);
  } on Inexpressible {
    return vs;
  } catch (e) {
    return [V('S1', 'forecast threw $e')];
  }
  final strict = walk(h, kNow, strict: true);
  final loose = walk(h, kNow, strict: false);
  final run = loose.run;

  // S1
  if (!o.usable && !o.abstained) {
    vs.add(V('S1', 'partial result: expected all four of drain/current/atWake/emptyAt '
        'non-null (usable) or all null with a note (abstention); got $o'));
  }
  // S15 (second half): willNotSurvive is false for every abstention
  if (o.abstained) {
    try {
      if (willNotSurvive(o, forecaster: f)) {
        vs.add(V('S15', 'willNotSurvive true for an abstention: $o'));
      }
    } catch (e) {
      vs.add(V('S15', 'willNotSurvive threw on an abstention: $e'));
    }
  }
  // forced abstentions
  if (strict.forced == 'charging' && !(o.abstained && o.note == ForecastNote.charging)) {
    vs.add(V('S4', 'newest valid row is charging: expected abstention with note '
        '"charging"; got $o'));
  }
  if (strict.forced == 'future' && o.usable) {
    vs.add(V('S6', 'a row is in the future (ts > now): expected abstention; got $o'));
  }
  if (!o.usable) {
    // S14: repeat and transform inputs even for abstentions
    vs.addAll(_s14(h, o, f));
    return vs;
  }

  // S2
  if (!(o.drain! > 0 && o.drain! <= f.maxPlausibleDrainPctPerHour)) {
    vs.add(V('S2', 'drain ${o.drain} not in (0, ${f.maxPlausibleDrainPctPerHour}]; $o'));
  }
  // S13
  if (o.samplesUsed < f.minSamples) {
    vs.add(V('S13', 'usable with samplesUsed ${o.samplesUsed} < minSamples ${f.minSamples}'));
  }
  if (o.spanUsed < f.minSpan) {
    vs.add(V('S13', 'usable with spanUsed ${o.spanUsed} < minSpan ${f.minSpan}'));
  }
  // run membership (S4–S7, S9, S11): the rows that fed the fit lie inside the run
  if (o.samplesUsed > run.length) {
    vs.add(V(tagOfStop(loose.stop),
        'used ${o.samplesUsed} readings but the reference run holds only ${run.length} '
        '(run ended by "${loose.stop}"); $o'));
  } else if (o.spanUsed.inSeconds > loose.span) {
    vs.add(V(tagOfStop(loose.stop),
        'spanUsed ${o.spanUsed.inSeconds}s exceeds the reference run span ${loose.span}s '
        '(run ended by "${loose.stop}"); $o'));
  } else if (strict.stop != 'rise' && o.samplesUsed > strict.run.length) {
    vs.add(V(tagOfStop(strict.stop),
        'used ${o.samplesUsed} readings, reference run has ${strict.run.length}'));
  }
  // S8: reading age
  if (run.isNotEmpty && kNow - run.first.ts > kReadingAge) {
    vs.add(V('S8', 'newest row in the run is ${kNow - run.first.ts}s old '
        '(> maxReadingAge ${kReadingAge}s) yet the result is usable; $o'));
  }
  // S3: anchor (only meaningful when the rows used lie inside the run; otherwise
  // the run-membership violation above already reports the defect)
  if (run.isNotEmpty && o.samplesUsed <= run.length) {
    final t = tenthsIdx(run);
    final cands = (t != null && o.samplesUsed > t)
        ? [run[t]]
        : run.where((r) => (r.pct - o.current!).abs() < 1e-9).toList();
    final good = <R>[];
    for (final a in cands) {
      if ((a.pct - o.current!).abs() > 1e-9) continue;
      final hoursToWake = (kNow + 8 * 3600 - a.ts) / 3600.0;
      final wantWake = o.current! - o.drain! * hoursToWake;
      final wantEmpty = a.ts + o.current! / o.drain! * 3600.0;
      final wakeOk = (o.atWake! - wantWake).abs() <= o.drain! / 3600.0 + 1e-6;
      final emptyOk = (o.emptyAt!.millisecondsSinceEpoch / 1000.0 - wantEmpty).abs() <= 1.0;
      if (wakeOk && emptyOk) good.add(a);
    }
    if (good.isEmpty) {
      vs.add(V('S3', t != null && o.samplesUsed > t
          ? 'the run holds a tenths reading: anchor must be the newest tenths reading '
              '(t=${run[t].ts - kNow}s pct=${run[t].pct}); current=${o.current}, '
              'wake/empty are not consistent with it; $o'
          : 'current/predictedPctAtWake/predictedEmptyAt are not consistent with any '
              'row of the run as anchor; $o'));
    } else if (good.every((a) => kNow - a.ts > kGap)) {
      vs.add(V('S8', 'anchor is ${kNow - good.first.ts}s old (> batteryUsageMaxGap '
          '${kGap}s) yet the result is usable; $o'));
    }
  } else if (strict.forced == null) {
    vs.add(V('S7', 'usable although the reference run is empty; $o'));
  }
  vs.addAll(_s14(h, o, f));
  return vs;
}

List<V> _s14(List<R> h, Out o, BatteryForecaster f) {
  final vs = <V>[];
  final rnd = Random(h.length * 7919 + h.fold<int>(0, (a, r) => (a + r.ts) % 100003));
  Out? again;
  try {
    again = go(h, f: f);
  } catch (_) {}
  var d = again == null ? 'threw' : diffOut(o, again);
  if (d != null) vs.add(V('S14', 'same input, second call differs: $d'));

  final shuffled = [...h]..shuffle(rnd);
  d = diffOut(o, go(shuffled, f: f));
  if (d != null) vs.add(V('S14', 'shuffled input order changes the output: $d'));

  final dup = [...h];
  for (var k = 0; k < min(3, h.length); k++) {
    dup.add(h[rnd.nextInt(h.length)]);
  }
  dup.shuffle(rnd);
  d = diffOut(o, go(dup, f: f));
  if (d != null) vs.add(V('S14', 'exact duplicate rows change the output: $d'));

  final old = [
    ...h,
    for (var k = 0; k < 4; k++)
      R(kNow - kDay48 - 1 - rnd.nextInt(40000), 20.0 + rnd.nextInt(80),
          step: rnd.nextBool() ? 1.0 : 0.1),
  ];
  d = diffOut(o, go(old, f: f));
  if (d != null) vs.add(V('S14', 'rows older than 48 h change the output: $d'));
  return vs;
}

// ───────────────────────── generators ─────────────────────────

double quant(double pct, double step) {
  final q = step < 1 ? (pct * 10).round() / 10 : pct.roundToDouble();
  return q.clamp(0.0, 100.0);
}

List<R> genHistory(Random rnd) {
  final n = rnd.nextInt(41);
  final mode = rnd.nextInt(4);
  const ages = [0, 30, 120, 300, 900, 1500, 1799, 1800, 1801, 2400, 5000];
  var ts = kNow - (rnd.nextInt(5) == 0 ? ages[rnd.nextInt(ages.length)] : rnd.nextInt(900));
  const rates = [0.0, 0.3, 0.8, 1.5, 3.0, 6.0, 12.0, 30.0];
  final rate = rates[rnd.nextInt(rates.length)];
  var pct = 20 + rnd.nextDouble() * 70;
  const gaps = [60, 120, 300, 300, 600, 600, 900, 1800, 3600, 7199, 7200, 7201, 9000];
  final rows = <R>[];
  double stepOf(int i) => switch (mode) {
        0 => 1.0,
        1 => 0.1,
        2 => rnd.nextBool() ? 1.0 : 0.1,
        _ => ((i ~/ 6).isEven ? 0.1 : 1.0),
      };
  for (var i = 0; i < n; i++) {
    final step = stepOf(i);
    final charging = rnd.nextInt(30) == 0;
    var shown = pct;
    if (rnd.nextInt(25) == 0) shown += 8; // lone spike
    final row = R(ts, quant(shown, step), charging: charging, step: step);
    if (ts != kNow - kDay48) rows.add(row);
    if (rnd.nextInt(14) == 0) {
      switch (rnd.nextInt(3)) {
        case 0:
          rows.add(row); // exact duplicate
        case 1:
          final os = step < 1 ? 1.0 : 0.1;
          rows.add(R(ts, quant(row.pct + (rnd.nextDouble() - 0.5) * 1.5, os),
              charging: charging, step: os));
        default:
          rows.add(rnd.nextBool()
              ? R(ts, quant(row.pct + 5, step), charging: charging, step: step)
              : R(ts, row.pct, charging: !charging, step: step));
      }
    }
    final dtSec = gaps[rnd.nextInt(gaps.length)];
    pct += rate * dtSec / 3600 + (rnd.nextDouble() - 0.5) * 0.3;
    if (rnd.nextInt(40) == 0) pct -= 3 + rnd.nextInt(5); // a charge older->newer
    pct = pct.clamp(0.0, 100.0);
    ts -= dtSec;
  }
  if (rnd.nextInt(30) == 0) {
    rows.add(R(kNow + 1 + rnd.nextInt(600), 30.0 + rnd.nextInt(60)));
  }
  if (rnd.nextInt(8) == 0) {
    for (var k = 0; k < 3; k++) {
      rows.add(R(kNow - kDay48 - 1 - rnd.nextInt(30000), 20.0 + rnd.nextInt(70)));
    }
  }
  return rows;
}

/// A clean discharge, newest first: [n] rows [spacing] s apart, [rate] %/h.
List<R> base({
  int n = 36,
  int spacing = 600,
  int newestAge = 120,
  double rate = 2.0,
  double newestPct = 55,
  double Function(int i)? stepOf,
}) {
  final rows = <R>[];
  for (var i = 0; i < n; i++) {
    final s = stepOf?.call(i) ?? 1.0;
    rows.add(R(kNow - newestAge - i * spacing,
        quant(newestPct + rate * i * spacing / 3600, s),
        step: s));
  }
  return rows;
}

// ───────────────────────── shrinking and reporting ─────────────────────────

List<R> shrink(List<R> h, bool Function(List<R>) fails) {
  bool safe(List<R> c) {
    try {
      return fails(c);
    } catch (_) {
      return false;
    }
  }

  var cur = [...h];
  var chunk = max(1, cur.length ~/ 2);
  while (true) {
    var changed = false;
    var s = 0;
    while (s < cur.length) {
      final cand = [...cur.sublist(0, s), ...cur.sublist(min(s + chunk, cur.length))];
      if (safe(cand)) {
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

String fmt(List<R> h) {
  final s = [...h]..sort((a, b) => b.ts.compareTo(a.ts));
  if (s.isEmpty) return '  (no rows)';
  return s
      .map((r) => '  t=${r.ts - kNow}s pct=${r.pct} step=${r.step} chg=${r.charging}'
          '${r.band != kBand ? ' band=${r.band}' : ''}${r.fw != null ? ' fw=${r.fw}' : ''}')
      .join('\n');
}

String refSummary(List<R> h) {
  final s = walk(h, kNow, strict: true);
  final l = walk(h, kNow, strict: false);
  return 'reference run: strict n=${s.run.length} span=${s.span}s stop=${s.stop}; '
      'permissive n=${l.run.length} span=${l.span}s stop=${l.stop}; forced=${s.forced}';
}

String report(String tag, String label, List<R> h, List<V> Function(List<R>) check) {
  final small = shrink(h, (c) => check(c).any((v) => v.tag == tag));
  final vs = check(small).where((v) => v.tag == tag).toList();
  return '$label\n'
      'smallest failing history (${small.length} rows; now=$kNow, wake=now+8h; '
      't relative to now):\n${fmt(small)}\n'
      'expected / violated: ${vs.isEmpty ? '(shrunk away)' : vs.first.msg}\n'
      '${refSummary(small)}\n'
      'actual: ${(() {
    try {
      return go(small).toString();
    } catch (e) {
      return 'threw $e';
    }
  })()}';
}

/// Runs the universal histories once; per-statement tests filter by tag.
final Map<int, List<List<R>>> _universe = {
  for (final s in kSeeds)
    s: (() {
      final r = Random(s);
      return [for (var i = 0; i < kPerSeed; i++) genHistory(r)];
    })()
};

void universal(String tag) {
  final failures = <String>[];
  var usable = 0, total = 0;
  _universe.forEach((seed, hs) {
    for (var i = 0; i < hs.length; i++) {
      total++;
      final vs = checkOne(hs[i]);
      try {
        if (go(hs[i]).usable) usable++;
      } catch (_) {}
      if (vs.any((v) => v.tag == tag) && failures.length < 3) {
        failures.add(report(tag, 'seed=$seed history#$i', hs[i], checkOne));
      }
    }
  });
  // ignore: avoid_print
  print('$tag universal: seeds=$kSeeds, $total histories, $usable usable');
  if (failures.isNotEmpty) fail('$tag violated:\n${failures.join('\n---\n')}');
}

/// Property on a constructed history; returns a failure message or null.
typedef Prop = String? Function(List<R> h);

void expectProp(String tag, String label, List<R> h, Prop p) {
  String? run(List<R> c) {
    try {
      return p(c);
    } on Inexpressible {
      return null;
    }
  }

  final m = run(h);
  if (m == null) return;
  final small = shrink(h, (c) => run(c) != null);
  fail('$tag $label\n$m\nsmallest failing history (${small.length} rows; now=$kNow; '
      't relative to now):\n${fmt(small)}\nfailure on the shrunk history: ${run(small)}\n'
      '${refSummary(small)}\nactual: ${(() {
    try {
      return go(small).toString();
    } catch (e) {
      return 'threw $e';
    }
  })()}');
}

/// Universal-check restricted to one tag as a property.
Prop viaCheck(String tag, {BatteryForecaster f = const BatteryForecaster()}) => (h) {
      final vs = checkOne(h, f: f).where((v) => v.tag == tag).toList();
      return vs.isEmpty ? null : vs.first.msg;
    };

/// [A1] a clean reference run, long enough and fresh, is used whole.
String? a1(List<R> h, {BatteryForecaster f = const BatteryForecaster()}) {
  final s = walk(h, kNow, strict: true);
  final l = walk(h, kNow, strict: false);
  if (s.forced != null || s.run.length != l.run.length) return null;
  final run = s.run;
  if (run.length < f.minSamples || s.span < f.minSpan.inSeconds) return null;
  if (kNow - run.first.ts > kReadingAge) return null;
  final t = tenthsIdx(run);
  final anchor = t == null ? run.first : run[t];
  if (kNow - anchor.ts > kGap) return null;
  final o = go(h, f: f);
  if (!o.usable) {
    return '[A1] clean run of ${run.length} readings over ${s.span}s '
        '(stop=${s.stop}); expected a usable forecast, got $o';
  }
  final homogeneous = run.every((r) => r.tenths == run.first.tenths);
  if (homogeneous && o.samplesUsed != run.length) {
    return '[A1] run holds ${run.length} readings (stop=${s.stop}) but the forecast '
        'used ${o.samplesUsed}; $o';
  }
  return null;
}

// ───────────────────────── the tests ─────────────────────────

void main() {
  const f = BatteryForecaster();

  test('S1 usable or abstention, never partial [universal]', () => universal('S1'));
  test('S2 drain in (0, maxPlausible] [universal]', () => universal('S2'));
  test('S3 anchor row, tenths anchor, wake/empty from the anchor [universal]',
      () => universal('S3'));

  test('S3 predictions never use `now` (shifting now by 1-5 min changes nothing)', () {
    for (final seed in kSeeds) {
      final r = Random(seed);
      for (var i = 0; i < 40; i++) {
        final rate = 0.5 + r.nextDouble() * 4;
        final h = base(newestAge: 60, rate: rate, newestPct: 40 + r.nextInt(50).toDouble(),
            stepOf: (k) => r.nextBool() ? 1.0 : 0.1);
        final a = go(h);
        if (!a.usable) continue;
        final later = kNow + 60 * (1 + r.nextInt(5));
        final b = runForecast(h,
            now: dt(later), wakeAt: dt(kNow + 8 * 3600), forecaster: f);
        final d = diffOut(a, b);
        if (d != null) {
          fail('seed=$seed case#$i: moving now +${later - kNow}s changed the '
              'forecast ($d)\nhistory:\n${fmt(h)}\nat now: $a\nat later: $b');
        }
      }
    }
  });

  test('S4 charging: newest charging row abstains with note "charging"', () {
    for (final seed in kSeeds) {
      final r = Random(seed);
      for (var i = 0; i < 20; i++) {
        final h = base(rate: 0.5 + r.nextDouble() * 4, stepOf: (k) => r.nextBool() ? 1.0 : 0.1);
        h[0] = h[0].copyWith(charging: true);
        expectProp('S4', 'seed=$seed case#$i newest charging', h, viaCheck('S4'));
        final o = go(h);
        expect(o.abstained && o.note == ForecastNote.charging, isTrue,
            reason: 'seed=$seed case#$i: expected abstention "charging", got $o');
      }
    }
  });

  test('S4 charging row in the middle ends the run (rows used are newer)', () {
    for (final seed in kSeeds) {
      final r = Random(seed);
      for (final k in [4, 8, 14, 20, 30]) {
        final h = base(rate: 0.5 + r.nextDouble() * 4);
        h[k] = h[k].copyWith(charging: true);
        expectProp('S4', 'seed=$seed k=$k', h, (c) {
          final vs = checkOne(c).where((v) => v.tag == 'S4').toList();
          return vs.isEmpty ? null : vs.first.msg;
        });
        final o = go(h);
        if (o.usable) {
          expect(o.samplesUsed <= k, isTrue,
              reason: 'seed=$seed k=$k: rows older than/including the charging row '
                  'were used; $o\n${fmt(h)}');
        }
      }
    }
  });

  test('S4 [A1] a run ended by a charging row is used up to that row', () {
    for (final k in [14, 20, 30]) {
      final h = base(rate: 2.0);
      h[k] = h[k].copyWith(charging: true);
      expectProp('S4', 'k=$k', h, (c) => a1(c));
    }
  });

  test('S4 charging null == false (turning one into the other changes nothing)', () {
    final h = base(rate: 2.0);
    final a = go(h);
    final nulled = [for (final r in h) r.copyWith(charging: null)];
    expect(diffOut(a, go(nulled)), isNull,
        reason: 'all-false vs all-null charging differ');
    final mixed = [for (var i = 0; i < h.length; i++) i.isEven ? h[i] : h[i].copyWith(charging: null)];
    expect(diffOut(a, go(mixed)), isNull, reason: 'false vs null mix differs');
  }, skip: capCharging3State ? false : 'compile-blocked: BatterySample.charging is a non-null bool');

  test('S5 invalid or empty physicalBandId gives unknown_band', () {
    final h = base();
    final o = go(h, band: '');
    expect(o.abstained && o.note == 'unknown_band', isTrue, reason: 'got $o');
  }, skip: capBandAndFirmware && capUnknownBandNote
      ? false
      : 'compile-blocked: no band id on rows or on forecast(), no unknown_band note');

  test('S5 other-band / null-band row and any firmware change end the run', () {
    for (final k in [14, 20, 30]) {
      for (final variant in ['other', 'nullband', 'fw', 'fwnull']) {
        final h = base(rate: 2.0);
        for (var i = k; i < h.length; i++) {
          switch (variant) {
            case 'fw':
              h[i] = h[i].copyWith(fw: 'v2');
            case 'fwnull':
              h[i] = h[i].copyWith(fw: null);
          }
        }
        if (variant == 'fw' || variant == 'fwnull') {
          for (var i = 0; i < k; i++) {
            h[i] = h[i].copyWith(fw: variant == 'fw' ? 'v1' : 'v1');
          }
        }
        if (variant == 'other') h[k] = h[k].copyWith(band: 'band-B');
        if (variant == 'nullband') h[k] = h[k].copyWith(band: null);
        expectProp('S5', 'k=$k variant=$variant', h, viaCheck('S5'));
      }
    }
  }, skip: capBandAndFirmware ? false : 'compile-blocked: rows carry no band or firmware');

  test('S6 gaps at and around batteryUsageMaxGap [universal + targeted]', () {
    universal('S6');
  });

  test('S6 gap of 7199/7200 s keeps the run, 7201/7260 s ends it', () {
    for (final gap in [7199, 7200, 7201, 7260]) {
      for (final k in [14, 20, 28]) {
        final h = base(rate: 2.0);
        // widen the spacing between rows k-1 and k to `gap`, shifting older rows back
        final shift = gap - 600;
        for (var i = k; i < h.length; i++) {
          h[i] = h[i].copyWith(ts: h[i].ts - shift);
        }
        expectProp('S6', 'gap=$gap k=$k', h, viaCheck('S6'));
        if (gap <= kGap) {
          expectProp('S6', 'gap=$gap k=$k [A1: a gap of exactly <= 2 h does not end the run]',
              h, (c) => a1(c));
        } else {
          final o = go(h);
          if (o.usable) {
            expect(o.samplesUsed <= k, isTrue,
                reason: 'gap=$gap k=$k: used rows across a gap > 2 h; $o\n${fmt(h)}');
          }
        }
      }
    }
  });

  test('S6 a row in the future (ts > now) gives an abstention; ts == now does not', () {
    final h = base(rate: 2.0, newestAge: 120);
    for (final ahead in [1, 30, 600]) {
      final c = [...h, R(kNow + ahead, 54)];
      final o = go(c);
      expect(o.abstained, isTrue, reason: 'future row +${ahead}s: expected abstention; $o');
    }
    final atNow = [R(kNow, 54), ...h];
    expect(go(atNow).note, isNot(contains('future')));
    expectProp('S6', 'row at now', atNow, (c) => a1(c));
  });

  test('S6 no two adjacent rows used are more than 2 h apart [universal]', () {
    universal('S6');
  });

  test('S7 same-ts rows: coalescing and disagreement [universal]', () => universal('S7'));

  test('S7 agreeing same-ts pair counts as one reading (no double counting)', () {
    for (final seed in kSeeds) {
      final r = Random(seed);
      for (var i = 0; i < 20; i++) {
        final h = base(rate: 1 + r.nextDouble() * 3);
        final k = 1 + r.nextInt(h.length - 2);
        final other = h[k].step == 1.0 ? 0.1 : 1.0;
        final extra = r.nextBool()
            ? h[k] // exact
            : R(h[k].ts, quant(h[k].pct + (r.nextDouble() - 0.5), other), step: other);
        final c = [...h, extra];
        expectProp('S7', 'seed=$seed case#$i', c, (x) {
          final o = go(x);
          final distinctTs = x.map((r) => r.ts).toSet().length;
          if (o.usable && o.samplesUsed > distinctTs) {
            return 'samplesUsed ${o.samplesUsed} > $distinctTs distinct timestamps '
                '(same-ts rows must count once)';
          }
          return null;
        });
      }
    }
  });

  test('S7 same-ts rows that disagree exclude that ts and every older row', () {
    for (final seed in kSeeds) {
      final r = Random(seed);
      for (var i = 0; i < 20; i++) {
        final h = base(rate: 1 + r.nextDouble() * 3);
        final k = 8 + r.nextInt(20);
        final bad = r.nextBool()
            ? R(h[k].ts, h[k].pct + 5, step: h[k].step) // pct differs by > tol
            : R(h[k].ts, h[k].pct, charging: true, step: h[k].step); // charging differs
        final c = [...h, bad];
        expectProp('S7', 'seed=$seed case#$i k=$k', c, viaCheck('S7'));
        final o = go(c);
        if (o.usable) {
          expect(o.samplesUsed <= k, isTrue,
              reason: 'seed=$seed k=$k: disagreeing ts and older rows used; $o\n${fmt(c)}');
        }
      }
    }
  });

  test('S7 finer step is kept for an agreeing pair (decision)', () {
    // 36 whole rows; row 1 also stored as a tenths reading 0.4 away. Anchor rule
    // (S3) means the tenths reading, not the coarse one, is the anchor if used.
    final h = base(rate: 2.0);
    final fine = R(h[1].ts, h[1].pct + 0.4, step: 0.1);
    final o = go([...h, fine]);
    if (o.usable) {
      expect((o.current! - fine.pct).abs() < 1e-9, isTrue,
          reason: 'finer same-ts reading must be kept as the anchor; $o\n${fmt([...h, fine])}');
    }
  });

  test('S7 firmware / charging-null disagreement at one ts', () {
    final h = base(rate: 2.0);
    final k = 20;
    final c = [...h, h[k].copyWith(fw: 'v2')];
    expectProp('S7', 'same ts, different firmware', c, viaCheck('S7'));
  }, skip: capBandAndFirmware ? false : 'compile-blocked: rows carry no firmware');

  test('S8 stale newest row: usable only if now - newest <= 30 min [universal]',
      () => universal('S8'));

  test('S8 newest row age 1799/1800 s allowed [A1], 1801 s and older abstain', () {
    for (final age in [1799, 1800, 1801, 2400]) {
      final h = base(rate: 2.0, newestAge: age);
      final o = go(h);
      if (age > kReadingAge) {
        expect(o.abstained, isTrue, reason: 'newest row $age s old, expected abstention; $o');
      } else {
        expectProp('S8', 'age=$age', h, (c) => a1(c));
      }
    }
  });

  test('S8 stale anchor: newest tenths reading older than 2 h abstains', () {
    for (final tenthsAge in [7201, 7800, 9000]) {
      // whole readings every 10 min, but tenths only on rows older than tenthsAge
      final h = base(n: 60, rate: 2.0, stepOf: null);
      final c = [
        for (final r in h)
          kNow - r.ts >= tenthsAge ? R(r.ts, quant(r.pct, 0.1), step: 0.1) : r
      ];
      final o = go(c);
      expect(o.usable, isFalse,
          reason: 'anchor (newest tenths row) is >2 h old: expected abstention; $o\n${fmt(c)}');
      expectProp('S8', 'tenthsAge=$tenthsAge', c, viaCheck('S8'));
    }
  });

  test('S9 cumulative rise bound holds on every used pair [universal]', () => universal('S9'));

  test('S9 metamorphic: a net rise > tol after the run start poisons older rows', () {
    // oldest -> newest: 4 h discharge, then a rise in readings of any step size and
    // count >= 3, then slow discharge. Every forecast after net rise > 2.5 either
    // abstains or uses only rows from the rise's low point on.
    final kinds = <String, ({int count, int spacing, double inc, double step})>{
      'tenths +0.6 x10': (count: 10, spacing: 180, inc: 0.6, step: 0.1),
      'whole +1 x8': (count: 8, spacing: 300, inc: 1.0, step: 1.0),
      'whole +3 x3': (count: 3, spacing: 300, inc: 3.0, step: 1.0),
      'tenths +0.9 x7': (count: 7, spacing: 240, inc: 0.9, step: 0.1),
      'whole +1 x40 (1 min)': (count: 40, spacing: 60, inc: 1.0, step: 1.0),
    };
    kinds.forEach((name, k) {
      final t0 = kNow - 14 * 3600;
      final rows = <R>[];
      var t = t0;
      var pct = 90.0;
      for (var i = 0; i < 24; i++) {
        rows.add(R(t, quant(pct, 1.0)));
        pct -= 2.0 * 600 / 3600;
        t += 600;
      }
      final low = rows.last; // r0, the low point where the rise begins
      for (var i = 0; i < k.count; i++) {
        t += k.spacing;
        pct = low.pct + (i + 1) * k.inc;
        rows.add(R(t, quant(pct, k.step), step: k.step));
      }
      final riseEnd = rows.length;
      for (var i = 0; i < 12; i++) {
        t += 600;
        pct -= 0.3;
        rows.add(R(t, quant(pct, 1.0)));
      }
      for (var cut = 1; cut <= rows.length - 24; cut++) {
        final h = rows.sublist(0, 24 + cut);
        final newest = h.last;
        if (newest.pct - low.pct < 2.5 && h.length <= riseEnd) continue;
        final now = newest.ts + 60;
        final Out o;
        try {
          o = go(h, now: now);
        } on Inexpressible {
          continue;
        }
        if (o.usable) {
          final after = h.where((r) => r.ts >= low.ts).length;
          expect(o.samplesUsed <= after, isTrue,
              reason: 'S9 [$name] cut=$cut: net rise ${newest.pct - low.pct} > tol after '
                  'the run start, yet $o used ${o.samplesUsed} readings (only $after '
                  'are at/after the low point)\nhistory (newest first, t relative to '
                  'now=${now - kNow}):\n${fmt(h)}');
        }
      }
    });
  });

  test('S10 a lone spike (any one row raised, neighbours untouched) does not end the run', () {
    for (final seed in kSeeds) {
      final r = Random(seed);
      for (var i = 0; i < 25; i++) {
        final n = 24 + r.nextInt(20);
        final b = base(n: n, rate: 1.5 + r.nextDouble() * 2.5);
        final idx = 1 + r.nextInt(n - 2);
        final amt = [1.0, 2.0, 5.0, 12.0, 30.0][r.nextInt(5)];
        expectProp('S10', 'seed=$seed case#$i idx=$idx amt=$amt', b, (c) {
          if (c.length < 8) return null;
          final s = [...c]..sort((a, b) => b.ts.compareTo(a.ts));
          final j = min(idx, s.length - 2);
          final o1 = go(s);
          if (!o1.usable) return null;
          final sp = [...s];
          final np = min(100.0, sp[j].pct + amt);
          if (np == sp[j].pct) return null;
          sp[j] = sp[j].copyWith(pct: np);
          final o2 = go(sp);
          final w = walk(sp, kNow, strict: true);
          if (w.run.length < s.length) {
            return 'reference run ended at the spike (strict n=${w.run.length} of '
                '${s.length}); spike at newest-first index $j raised by $amt';
          }
          if (o2.abstained && (o2.note ?? '').startsWith('need_')) {
            return 'spike at newest-first index $j (+$amt) ended the run: base $o1, '
                'spiked $o2';
          }
          if (o2.usable && o2.spanUsed < o1.spanUsed) {
            return 'spike at newest-first index $j (+$amt) shortened the run: base '
                '${o1.samplesUsed} readings/${o1.spanUsed.inSeconds}s, spiked '
                '${o2.samplesUsed}/${o2.spanUsed.inSeconds}s';
          }
          return null;
        });
      }
    }
  });

  test('S11 the gauge comes only from the stored resolution (labels, not pct digits)', () {
    for (final seed in kSeeds) {
      final r = Random(seed);
      for (var i = 0; i < 15; i++) {
        // tenths-LABELLED rows with whole-number pcts, newer coarse-LABELLED rows
        // with fractional pcts: the anchor is the newest tenths-labelled row.
        final h = base(rate: 1.5 + r.nextDouble() * 2.5);
        final c = [
          for (var k = 0; k < h.length; k++)
            k < 3
                ? R(h[k].ts, h[k].pct + 0.4, step: 1.0)
                : R(h[k].ts, h[k].pct, step: 0.1)
        ];
        expectProp('S11', 'seed=$seed case#$i', c, (x) {
          final vs = checkOne(x).where((v) => v.tag == 'S3' || v.tag == 'S11').toList();
          return vs.isEmpty ? null : 'gauge appears inferred from pct digits: ${vs.first.msg}';
        });
      }
    }
  });

  test('S11 rewriting source strings / generation hints changes nothing', () {},
      skip: capSourceString ? false : 'compile-blocked: BatterySample has no source or generation field');

  test('S11 a null resolution ends the run (decision)', () {
    for (final k in [14, 20, 30]) {
      final h = base(rate: 2.0);
      h[k] = h[k].copyWith(step: null);
      expectProp('S11', 'k=$k', h, viaCheck('S11'));
      final o = go(h);
      if (o.usable) expect(o.samplesUsed <= k, isTrue, reason: 'used null-resolution row; $o');
    }
  }, skip: capNullResolution ? false : 'compile-blocked: resolutionPct is a non-null double (defaults to 1.0)');

  test('S12 mixed gauges: moving coarse readings leaves drain and current unchanged', () {
    var applied = 0;
    for (final seed in kSeeds) {
      final r = Random(seed);
      for (var i = 0; i < 25; i++) {
        final b = base(rate: 1.0 + r.nextDouble() * 3,
            stepOf: (k) => k % 3 == 0 ? 0.1 : 1.0);
        final moves = [for (final _ in b) [-1.0, 0.0, 1.0, 2.0][r.nextInt(4)]];
        expectProp('S12', 'seed=$seed case#$i', b, (c) {
          final s = [...c]..sort((a, b) => b.ts.compareTo(a.ts));
          final o1 = go(s);
          if (!o1.usable) return null;
          final moved = [
            for (var k = 0; k < s.length; k++)
              s[k].tenths ? s[k] : s[k].copyWith(pct: (s[k].pct + moves[k % moves.length]).clamp(0.0, 100.0))
          ];
          final w0 = walk(s, kNow, strict: true), w1 = walk(moved, kNow, strict: true);
          if (w1.run.length != w0.run.length || w1.forced != null) return null; // outside the bounds of S7/S9
          if (tenthsIdx(w1.run) == null) return null;
          applied++;
          final o2 = go(moved);
          if (!o2.usable) return 'coarse readings moved within bounds made the forecast abstain: $o2';
          if ((o1.drain! - o2.drain!).abs() > 1e-9 || (o1.current! - o2.current!).abs() > 1e-9) {
            return 'drain/current changed when only coarse readings moved: before $o1, after $o2\n'
                'moved coarse offsets: ${moves.take(s.length).toList()}';
          }
          return null;
        });
      }
    }
    // ignore: avoid_print
    print('S12 applied to $applied perturbed histories');
    expect(applied > 0, isTrue, reason: 'no S12 case was applicable (vacuous)');
  });

  test('S13 usable implies samplesUsed >= minSamples and spanUsed >= minSpan [universal]',
      () => universal('S13'));

  test('S13 boundaries with a custom forecaster (minSamples 5, minSpan 1 h)', () {
    const g = BatteryForecaster(minSamples: 5, minSpan: Duration(hours: 1));
    // 4 readings over 3 h: too few; 5 readings over 59m59s: too short; 5 over 1 h: allowed
    final cases = <(String, List<R>, bool)>[
      ('4 readings, 3 h', [for (var i = 0; i < 4; i++) R(kNow - 60 - i * 3600, 60.0 + i * 2)], false),
      ('5 readings, 3599 s', [
        for (var i = 0; i < 5; i++) R(kNow - 60 - (i == 4 ? 3599 : i * 900), 60.0 + (i == 4 ? 1 : 0.25 * i)),
      ], false),
      ('5 readings, 3600 s', [for (var i = 0; i < 5; i++) R(kNow - 60 - i * 900, 60.0 + i)], true),
    ];
    for (final (name, h, allowed) in cases) {
      final o = go(h, f: g);
      if (!allowed) {
        expect(o.usable, isFalse, reason: '$name: expected abstention; $o\n${fmt(h)}');
      } else {
        expect(o.usable, isTrue, reason: '[A1] $name: boundary must be allowed; $o\n${fmt(h)}');
        expect(o.samplesUsed >= 5 && o.spanUsed >= const Duration(hours: 1), isTrue, reason: '$o');
      }
    }
    // default forecaster: exactly minSamples readings spanning exactly minSpan
    final d = [for (var i = 0; i < f.minSamples; i++) R(kNow - 60 - i * (f.minSpan.inSeconds ~/ (f.minSamples - 1)), 60.0 + i)];
    final span = d.first.ts - d.last.ts;
    final o = go(d);
    if (span >= f.minSpan.inSeconds) {
      expect(o.usable, isTrue, reason: '[A1] exactly minSamples over exactly minSpan; $o\n${fmt(d)}');
    }
    final short = [for (var i = 0; i < f.minSamples; i++) R(kNow - 60 - i * ((f.minSpan.inSeconds - 3) ~/ (f.minSamples - 1)), 60.0 + i)];
    expect(go(short).usable, isFalse, reason: 'span below minSpan must abstain');
  });

  test('S14 order, exact duplicates, rows older than 48 h, repeat calls [universal]',
      () => universal('S14'));

  test('S14 48 h cutoff: rows older than now - maxSampleAge are ignored', () {
    for (final seed in kSeeds) {
      final r = Random(seed);
      for (var i = 0; i < 10; i++) {
        final h = base(n: 120, spacing: 1800, rate: 0.6 + r.nextDouble());
        expectProp('S14', 'seed=$seed case#$i', h, (c) {
          final inWindow = c.where((x) => x.ts > kNow - kDay48).toList(); // boundary row excluded
          final all = go(c), win = go(inWindow);
          final d = diffOut(all, win);
          if (d != null) return 'dropping rows older than 48 h changes the output: $d';
          if (all.usable && all.spanUsed.inSeconds > kDay48) return 'run spans > 48 h: $all';
          return null;
        });
      }
    }
  });

  test('S15 hidden charge: monotone rise >= 0.5 %/min, no charging flag => abstain', () {
    var forecasts = 0;
    for (final seed in kSeeds) {
      final r = Random(seed);
      for (var c = 0; c < 12; c++) {
        final rho = [0.5, 0.8, 1.5][r.nextInt(3)];
        final s = [1, 2, 3, 5][r.nextInt(4)]; // sampling interval, minutes
        final mode = r.nextInt(3);
        final p0 = 20.0 + r.nextInt(40);
        double stepFor(int k) => switch (mode) { 0 => 1.0, 1 => 0.1, _ => (k.isEven ? 0.1 : 1.0) };
        final t0 = kNow - 4 * 3600;
        final rows = <R>[
          for (var j = 36; j >= 0; j--) R(t0 - j * 600, quant(p0 + j * 2.0 * 600 / 3600, 1.0)),
        ];
        final dur = min(((99 - p0) / rho).floor(), 80);
        if (dur < 15) continue;
        var prev = p0;
        for (var k = 1; k * s <= dur; k++) {
          final st = stepFor(k);
          final v = max(prev, quant(p0 + rho * k * s, st));
          prev = v;
          rows.add(R(t0 + k * s * 60, v, step: st));
        }
        for (var m = 10; m <= dur + 20; m++) {
          final now = t0 + m * 60;
          final h = rows.where((x) => x.ts <= now).toList();
          final o = go(h, now: now);
          forecasts++;
          if (!o.abstained) {
            fail('S15 seed=$seed case#$c rho=$rho s=${s}min mode=$mode p0=$p0: a forecast at '
                'now=t0+${m}min is not an abstention: $o\nhistory (t relative to now):\n'
                '${[
              for (final x in h.reversed.take(14)) '  t=${x.ts - now}s pct=${x.pct} step=${x.step}'
            ].join('\n')}\n  ... (${h.length} rows, discharge before t0=${t0 - now}s)');
          }
        }
      }
    }
    // ignore: avoid_print
    print('S15 checked $forecasts forecasts across seeds $kSeeds');
    expect(forecasts > 0, isTrue);
  });

  test('S15 willNotSurvive is false for every abstention [universal]', () => universal('S15'));
}
