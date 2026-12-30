// A made-up year for the wrap's tests, one for each kind of person. Not anyone's
// data.
import 'dart:math' as math;

import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/year_wrap_rows.dart';

class FakeYear {
  final int year;
  bool hasEarlier = true;
  final Map<String, Map<String, double>> series = {
    for (final k in ['steps', 'tst_min', 'rhr', 'active_min', 'sleep_onset_sec', 'midsleep_sec', 'readiness']) k: {},
  };
  final sessions = <Map<String, Object?>>[], sets = <Map<String, Object?>>[];
  final naps = <Map<String, Object?>>[], foods = <Map<String, Object?>>[];
  final breathing = <Map<String, Object?>>[];
  FakeYear([this.year = 2026]);

  static int ts(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;

  /// Every day from [a] to [b], both included.
  static Iterable<DateTime> days(DateTime a, DateTime b) sync* {
    for (var d = a; !d.isAfter(b); d = DateTime(d.year, d.month, d.day + 1)) {
      yield d;
    }
  }

  void body(DateTime a, DateTime b, {double steps = 9000, double sleep = 430}) {
    for (final (i, d) in days(a, b).indexed) {
      final k = dayLabelOf(d);
      series['steps']![k] = steps * (1 + .3 * math.sin(i * .7)) + d.month * 40;
      series['tst_min']![k] = sleep + 40 * math.sin(i * 1.3) - d.month;
      series['rhr']![k] = 62 - d.month * .6;
      series['active_min']![k] = 15.0 + d.month;
      series['sleep_onset_sec']![k] = -4.8 * 3600 + 600 * math.sin(i * 1.1);
      series['midsleep_sec']![k] = series['sleep_onset_sec']![k]! + series['tst_min']![k]! * 33;
      series['readiness']![k] = 70 + 20 * math.sin(i * .9);
    }
  }

  String workout(String type, DateTime at, {int minutes = 45, double? meters}) {
    final id = 's${sessions.length}';
    sessions.add({
      'id': id,
      'type': type,
      'start_ts': ts(at),
      'end_ts': ts(at) + minutes * 60,
      'duration_min': minutes,
      'meters': meters,
    });
    return id;
  }

  void set(String session, String exercise, int reps, double kg, {int? rest = 150}) => sets.add({
        'session_id': session,
        'exercise_key': exercise,
        'reps': reps,
        'load_kg': kg,
        'rest_sec': rest,
      });

  YearWrapRows get rows {
    sessions.sort((a, b) => (a['start_ts'] as int).compareTo(b['start_ts'] as int));
    return (
      hasEarlier: hasEarlier,
      series: series,
      sessions: sessions,
      sets: sets,
      naps: naps,
      foods: foods,
      breathing: breathing,
    );
  }
}

DateTime _d(int m, int d, [int h = 0]) => DateTime(2026, m, d, h);

/// Everyone the wrap knows, by name. [january] adds the first days of 2027.
Map<String, FakeYear> fakePeople({bool january = false}) {
  final end = january ? DateTime(2027, 1, 3) : _d(12, 28);
  FakeYear full({double steps = 9000}) => FakeYear()..body(_d(1, 1), end, steps: steps);
  Iterable<DateTime> every(int n, [int from = 0]) sync* {
    for (final (i, d) in FakeYear.days(_d(1, 1), end).indexed) {
      if (i % n == from) yield d;
    }
  }

  final runner = full();
  for (final (i, d) in every(3).indexed) {
    runner.workout('running', DateTime(d.year, d.month, d.day, 7), meters: 6500.0 + (i * 37 % 40) * 90 + (d.month == 3 ? 2600 : 0));
  }
  runner.workout('running', _d(10, 4, 8), minutes: 121, meters: 21400);
  runner.series['tst_min']!['2026-10-05'] = 576;

  final lifter = full();
  for (final (i, d) in FakeYear.days(_d(1, 1), end).indexed) {
    if (d.weekday != 1 && d.weekday != 3 && d.weekday != 5 || (d.weekday != 1 && i % 5 == 0)) continue;
    final s = lifter.workout('weight_training', DateTime(d.year, d.month, d.day, 18), minutes: 62);
    final kg = 100 + (d.year > 2026 ? 0 : d.month) * 3.5;
    for (var j = 0; j < 5; j++) {
      lifter
        ..set(s, 'back_squat', 5, j == 4 ? (kg / 2.5).floor() * 2.5 : 80)
        ..set(s, 'bench_press', 8, 60);
    }
  }
  for (final d in every(2)) {
    lifter.foods.add({'label': 'Eggs', 'date': dayLabelOf(d), 'n': 1});
  }

  final walker = full(steps: 10700);
  for (final d in every(2)) {
    walker.workout('dog_walking', DateTime(d.year, d.month, d.day, 8), minutes: 35);
  }
  walker.series['steps']!['2026-08-08'] = 24310;
  for (final d in every(14)) {
    final at = FakeYear.ts(DateTime(d.year, d.month, d.day, 14));
    walker.naps.add({'start_ts': at, 'end_ts': at + 2400 + d.month * 300});
  }

  final steps = full(steps: 7400);

  final sleeper = FakeYear()..body(_d(1, 1), end, sleep: 432);
  sleeper.series['steps']!.clear();
  for (final d in every(9)) {
    sleeper.breathing.add({'started_at': FakeYear.ts(d) + 80000, 'seconds': 620});
  }

  final all = full();
  const types = ['dancing', 'football', 'yoga', 'cycling', 'running', 'swimming', 'boxing', 'tennis', 'climbing', 'padel', 'golf', 'hiking', 'basketball'];
  for (final (i, d) in every(2).indexed) {
    final t = i % 4 == 0 ? 0 : (i * 7) % types.length;
    all.workout(types[t], DateTime(d.year, d.month, d.day, 17 + i % 3));
  }
  all.workout('bowling', _d(3, 14, 19));
  for (final (i, t) in ['swimming', 'football', 'dancing'].indexed) {
    all.workout(t, _d(5, 23, 9 + i * 4));
  }

  final patchy = FakeYear();
  for (final (a, b) in [(_d(1, 1), _d(2, 6)), (_d(4, 10), _d(4, 13)), (_d(6, 14), _d(7, 31)), (_d(10, 20), end)]) {
    patchy.body(a, b);
  }
  for (final (i, d) in [..._some(_d(1, 3), 7, 4), ..._some(_d(6, 15), 14, 3), ..._some(_d(10, 22), 8, 5)].indexed) {
    patchy.workout(i.isEven ? 'cycling' : 'running', DateTime(d.year, d.month, d.day, i % 4 == 3 ? 9 : 18 + i % 3), minutes: 40);
  }
  patchy.workout('cycling', _d(7, 25, 10), minutes: 125);

  FakeYear fresh(DateTime from) => FakeYear()
    ..hasEarlier = false
    ..body(from, end, steps: 8000);
  final new1 = fresh(_d(11, 3));
  for (final (i, d) in _some(_d(11, 5), 34, 1).indexed) {
    new1.workout('walking', DateTime(d.year, d.month, d.day, 9), minutes: i == 0 ? 12 : 41);
  }
  new1.series['active_min']!.updateAll((k, v) => k.startsWith('2026-12') ? 24 : 14);
  final new2 = fresh(_d(12, 15));
  for (final d in _some(_d(12, 16), 9, 1)) {
    new2.workout('walking', DateTime(d.year, d.month, d.day, 9), minutes: 30);
  }
  final new3 = fresh(_d(12, 26));

  final active = FakeYear();
  for (final d in _some(_d(2, 1), 24, 9)) {
    active.workout('padel', DateTime(d.year, d.month, d.day, 19), minutes: 90);
  }
  active.workout('football', _d(9, 9, 18));

  return {
    'runner': runner,
    'lifter': lifter,
    'walker': walker,
    'steps': steps,
    'sleeper': sleeper,
    'all': all,
    'patchy': patchy,
    'new': new1,
    'new2': new2,
    'new3': new3,
    'active': active,
  };
}

Iterable<DateTime> _some(DateTime from, int n, int step) =>
    [for (var i = 0; i < n; i++) DateTime(from.year, from.month, from.day + i * step)];
