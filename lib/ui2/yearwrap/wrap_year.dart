// wrap_year.dart: the year as facts. Each one is null when there is too little
// behind it, and nothing here is estimated or filled in.

import 'dart:math' as math;

import '../../data/day_label.dart';
import '../../data/year_wrap_rows.dart';
import '../activity/catalogue.dart';

/// The year on offer, and whether it is still running.
typedef YearWindow = ({int year, bool open});

/// 26 to 31 December: the year so far. January: the year just finished.
/// Null in between (Profile keeps the finished one).
YearWindow? yearWindowOf(DateTime now) => now.month == 12 && now.day >= 26
    ? (year: now.year, open: true)
    : now.month == 1
        ? (year: now.year - 1, open: false)
        : null;

/// The year Profile opens on any day.
YearWindow yearInProfile(DateTime now) =>
    yearWindowOf(now) ?? (year: now.year - 1, open: false);

/// What a workout counts as in the story.
enum Kind { run, ride, swim, walk, dog, lift, other }

const _kinds = {
  'running': Kind.run,
  'trail_running': Kind.run,
  'treadmill': Kind.run,
  'cross_country': Kind.run,
  'cycling': Kind.ride,
  'indoor_bike': Kind.ride,
  'mountain_biking': Kind.ride,
  'swimming': Kind.swim,
  'walking': Kind.walk,
  'nordic_walking': Kind.walk,
  'hiking': Kind.walk,
  'dog_walking': Kind.dog,
};

/// Logged as activities, but nobody calls them a sport.
const _notSports = {
  'housework', 'gardening', 'dog_walking', 'childcare', 'diy', 'shopping', //
  'stairs', 'general_workout', 'physiotherapy', 'sauna', 'cold_plunge',
  'custom_activity', 'breathwork', 'meditation', 'mobility', 'stretching',
};

/// 'Football' and 'Soccer' are one.
String _keyOf(String type) {
  final k = type.toLowerCase().replaceAll(' ', '_');
  return k == 'soccer' ? 'football' : k;
}

class Workout {
  final String id, type;
  final DateTime start;
  final int? minutes;
  final double meters;
  Workout(this.id, this.type, this.start, this.minutes, this.meters);

  String get key => _keyOf(type);
  Activity? get activity => activityByName(type);
  Kind get kind =>
      _kinds[key] ??
      (activity?.track == Track.sets ? Kind.lift : Kind.other);
  bool get sport => activity != null && !_notSports.contains(key);
}

typedef DayValue = ({DateTime day, double v});
typedef Lift = ({ExerciseDef exercise, double kg, DateTime day, double firstKg, DateTime firstDay});
typedef Night = ({DateTime day, double minutes, int? from, int? to});
typedef Food = ({String label, int times, List<int> months});

DateTime dayOf(String d) => DateTime(int.parse(d.substring(0, 4)),
    int.parse(d.substring(5, 7)), int.parse(d.substring(8, 10)));

double _median(Iterable<double> v) {
  final s = v.toList()..sort();
  return s.isEmpty ? 0 : s[s.length ~/ 2];
}

T? _most<T>(Iterable<T> v, num Function(T) by) {
  T? best;
  for (final x in v) {
    if (best == null || by(x) > by(best)) best = x;
  }
  return best;
}

class WrapYear {
  final YearWindow window;

  /// The last day counted: yesterday while the year runs, since today is still
  /// filling up.
  final DateTime last;

  /// The day the story is told.
  final DateTime today;
  final bool hasEarlier;
  final List<Workout> workouts;

  /// Workouts of the new year, once there is one.
  final List<Workout> after;
  final Map<String, Map<String, double>> _in, _after;
  final List<Map<String, Object?>> _sets, _naps, _foods, _breathing;

  WrapYear._(this.window, this.last, this.today, this.hasEarlier, this.workouts,
      this.after, this._in, this._after, this._sets, this._naps, this._foods, this._breathing);

  factory WrapYear(YearWrapRows r,
      {required YearWindow window, required DateTime now}) {
    final today = DateTime(now.year, now.month, now.day);
    final last = window.open
        ? DateTime(today.year, today.month, today.day - 1)
        : DateTime(window.year, 12, 31);
    final to = dayLabelOf(last), until = todayLabel(now);
    bool inside(String d) => d.compareTo(to) <= 0;
    bool later(String d) =>
        !window.open && d.startsWith('${window.year + 1}') && d.compareTo(until) <= 0;
    DateTime at(Object? s) =>
        DateTime.fromMillisecondsSinceEpoch((s as num).toInt() * 1000);
    final all = [
      for (final s in r.sessions)
        if (!(activityByName(s['type'] as String)?.private ?? false))
          Workout(
              s['id'] as String,
              s['type'] as String,
              at(s['start_ts']),
              (s['duration_min'] as num?)?.toInt() ??
                  (s['end_ts'] == null
                      ? null
                      : at(s['end_ts']).difference(at(s['start_ts'])).inMinutes),
              (s['meters'] as num?)?.toDouble() ?? 0),
    ];
    Map<String, Map<String, double>> cut(bool Function(String) keep) => {
          for (final e in r.series.entries)
            e.key: {
              for (final d in e.value.entries)
                if (keep(d.key)) d.key: d.value,
            },
        };
    return WrapYear._(
        window,
        last,
        today,
        r.hasEarlier,
        [for (final w in all) if (inside(dayLabelOf(w.start))) w],
        [for (final w in all) if (later(dayLabelOf(w.start))) w],
        cut(inside),
        cut(later),
        r.sets,
        [for (final n in r.naps) if (inside(dayLabelOf(at(n['start_ts'])))) n],
        [for (final f in r.foods) if (inside(f['date'] as String)) f],
        [for (final b in r.breathing) if (inside(dayLabelOf(at(b['started_at'])))) b]);
  }

  int get year => window.year;
  bool get open => window.open;

  /// Whole days left in the year after today.
  int get daysLeft => open ? 31 - today.day : 0;

  /// How old the new year is in days, or null once it is no longer new.
  int? get newYearDay =>
      !open && today.year == year + 1 && today.month == 1 && today.day <= 14
          ? today.day
          : null;

  Map<String, double> _s(String key) => _in[key] ?? const {};
  late final Map<String, double> steps = {
    for (final e in _s('steps').entries) if (e.value > 0) e.key: e.value,
  };
  late final Map<String, double> sleep = {
    for (final e in _s('tst_min').entries) if (e.value > 0) e.key: e.value,
  };

  // ── days with anything in them ─────────────────────────────────────────────

  late final List<DateTime> days = (<String>{
    ...steps.keys,
    ...sleep.keys,
    ..._s('rhr').keys,
    for (final w in workouts) dayLabelOf(w.start),
  }.toList()..sort())
      .map(dayOf)
      .toList();

  DateTime? get first => days.isEmpty ? null : days.first;

  /// Days since the first one, today's included.
  int get length =>
      first == null ? 0 : calendarDaysBetween(first!, last) + 1;

  /// First data ever, and it came late in the year.
  bool get isNew =>
      !hasEarlier && first != null && first!.month >= 9;

  /// Each stretch that started after 21 days or more of nothing: its first and
  /// last day.
  late final List<({DateTime from, DateTime to})> _stretches = () {
    final out = <({DateTime from, DateTime to})>[];
    for (final d in days) {
      if (out.isNotEmpty && calendarDaysBetween(out.last.to, d) <= 21) {
        out.last = (from: out.last.from, to: d);
      } else {
        out.add((from: d, to: d));
      }
    }
    return out;
  }();

  int get breaks => math.max(0, _stretches.length - 1);

  /// Every time they started again and stayed for three days or more.
  late final List<({DateTime from, int days})> returns = [
    for (final s in _stretches.skip(1))
      if (calendarDaysBetween(s.from, s.to) >= 2)
        (from: s.from, days: calendarDaysBetween(s.from, s.to) + 1),
  ];

  /// Days with data in each month, the shape of a year that was not full.
  late final List<int> daysByMonth = _byMonth(days, (d) => d, (_) => 1).map((v) => v.round()).toList();

  static List<double> _byMonth<T>(
      Iterable<T> v, DateTime Function(T) day, num Function(T) by) {
    final out = List.filled(12, 0.0);
    for (final x in v) {
      out[day(x).month - 1] += by(x);
    }
    return out;
  }

  // ── workouts ───────────────────────────────────────────────────────────────

  Iterable<Workout> of(Kind k) => workouts.where((w) => w.kind == k);

  late final Map<Kind, int> counts = {
    for (final k in Kind.values) k: of(k).length,
  };

  /// The kind there is most of; null without workouts.
  late final Kind? topKind = workouts.isEmpty
      ? null
      : _most(Kind.values, (k) => counts[k]!);

  double metersOf(Kind k) => of(k).fold(0, (a, w) => a + w.meters);
  List<double> metersByMonth(Kind k) =>
      _byMonth(of(k), (w) => w.start, (w) => w.meters);
  Workout? longestOf(Kind k) {
    final w = _most(of(k), (w) => w.meters);
    return w == null || w.meters < (k == Kind.swim ? 1000 : 5000) ? null : w;
  }

  late final List<double> workoutsByMonth =
      _byMonth(workouts, (w) => w.start, (_) => 1);

  /// Sports with how often, most first.
  late final List<({String key, Activity activity, int n})> sports = () {
    final n = <String, int>{};
    for (final w in workouts) {
      if (w.sport) {
        n[w.key] = (n[w.key] ?? 0) + 1;
      }
    }
    return [
      for (final e in n.entries)
        (key: e.key, activity: activityByName(e.key)!, n: e.value),
    ]..sort((a, b) => b.n.compareTo(a.n));
  }();

  /// The latest sport done a single time.
  late final Workout? once = () {
    final keys = {for (final s in sports) if (s.n == 1) s.key};
    final done = workouts.where((w) => w.sport && keys.contains(w.key)).toList();
    return done.where((w) => w.key == 'bowling').firstOrNull ?? done.lastOrNull;
  }();

  /// The day with the most different sports, three or more, in the order done.
  late final ({DateTime day, List<Activity> sports})? busiest = () {
    final by = <String, Map<String, Workout>>{};
    for (final w in workouts) {
      if (w.sport) (by[dayLabelOf(w.start)] ??= {}).putIfAbsent(w.key, () => w);
    }
    final d = _most(by.entries, (e) => e.value.length);
    return d == null || d.value.length < 3
        ? null
        : (day: dayOf(d.key), sports: [for (final w in d.value.values) w.activity!]);
  }();

  late final Workout? longest = workouts.length < 5
      ? null
      : switch (_most(workouts, (w) => w.minutes ?? 0)) {
          final w? when (w.minutes ?? 0) >= 45 && (w.minutes ?? 0) <= 24 * 60 => w,
          _ => null,
        };

  /// Workouts for each weekday from Monday, when one stands out.
  late final List<int>? weekdays = () {
    if (workouts.length < 40) return null;
    final v = List.filled(7, 0);
    for (final w in workouts) {
      v[w.start.weekday - 1]++;
    }
    final s = [...v]..sort();
    return s[6] >= s[5] * 1.15 ? v : null;
  }();

  /// The hours workouts began, when most of them fall in the evening or before
  /// ten.
  late final ({bool evening, int n, List<int> hours})? hours = () {
    if (workouts.length < 15) return null;
    final h = [for (final w in workouts) w.start.hour];
    final late = h.where((x) => x >= 18).length;
    final early = h.where((x) => x >= 4 && x < 10).length;
    if (late >= h.length * .6) return (evening: true, n: late, hours: h);
    if (early >= h.length * .6) return (evening: false, n: early, hours: h);
    return null;
  }();

  /// The first and the latest workout of the most common kind, when the latest
  /// is clearly longer.
  late final ({Workout a, Workout b, Kind kind})? grown = () {
    final k = topKind;
    if (k == null) return null;
    final v = of(k).where((w) => (w.minutes ?? 0) > 0).toList();
    if (v.length < 2 || k == Kind.other || k == Kind.lift) return null;
    final a = v.first, b = v.last;
    return b.minutes! >= a.minutes! * 1.25 && b.minutes! >= a.minutes! + 5
        ? (a: a, b: b, kind: k)
        : null;
  }();

  // ── lifting ────────────────────────────────────────────────────────────────

  late final Map<String, Workout> _byId = {for (final w in workouts) w.id: w};
  late final _mySets = [
    for (final s in _sets)
      if (_byId[s['session_id']] case final w?) (w: w, s: s),
  ];
  static double _kg(Map<String, Object?> s) =>
      ((s['reps'] as num?)?.toDouble() ?? 0) *
      math.max(0, (s['load_kg'] as num?)?.toDouble() ?? 0);

  late final int liftSessions = {
    for (final x in _mySets) if (_kg(x.s) > 0) x.w.id,
  }.length;
  late final List<double> liftedByMonth =
      _byMonth(_mySets, (x) => x.w.start, (x) => _kg(x.s));
  late final double lifted = liftedByMonth.fold(0, (a, b) => a + b);

  /// The kilograms of an ordinary session.
  late final double usualLift = () {
    final by = <String, double>{};
    for (final x in _mySets) {
      by[x.w.id] = (by[x.w.id] ?? 0) + _kg(x.s);
    }
    return _median(by.values.where((v) => v > 0));
  }();

  /// The heaviest barbell lift done in eight sessions or more, with the best of
  /// its first month. The picture is a bar with that load on it, so other
  /// equipment does not count.
  late final Lift? bestLift = () {
    final by = <String, List<({Workout w, double kg})>>{};
    for (final x in _mySets) {
      final kg = (x.s['load_kg'] as num?)?.toDouble() ?? 0;
      if (kg > 0 && ((x.s['reps'] as num?) ?? 0) > 0) {
        (by[x.s['exercise_key'] as String] ??= []).add((w: x.w, kg: kg));
      }
    }
    Lift? best;
    for (final e in by.entries) {
      final def = exerciseByKey(e.key);
      if (def == null || !def.equipment.contains('Barbell')) continue;
      if ({for (final x in e.value) x.w.id}.length < 8) continue;
      final top = _most(e.value, (x) => x.kg)!;
      final month = e.value.first.w.start.month;
      final was = _most(e.value.where((x) => x.w.start.month == month), (x) => x.kg)!;
      if (top.kg <= was.kg || top.w.start.month == month) continue;
      if (best == null || top.kg > best.kg) {
        best = (
          exercise: def,
          kg: top.kg,
          day: top.w.start,
          firstKg: was.kg,
          firstDay: was.w.start,
        );
      }
    }
    return best;
  }();

  /// Hours between sets and hours trained, over the sessions with sets.
  late final ({int rest, int total})? resting = () {
    if (_mySets.isEmpty) return null;
    final known = _mySets.where((x) => x.s['rest_sec'] != null);
    if (known.length < _mySets.length * .7) return null;
    final rest = known.fold(0, (a, x) => a + (x.s['rest_sec'] as num).toInt());
    final ids = {for (final x in _mySets) x.w.id};
    final total = ids.fold(0, (a, id) => a + (_byId[id]!.minutes ?? 0));
    final h = (rest / 3600).round(), t = (total / 60).round();
    return h >= 5 && h < t ? (rest: h, total: t) : null;
  }();

  // ── steps ──────────────────────────────────────────────────────────────────

  late final double totalSteps = steps.values.fold(0, (a, b) => a + b);
  late final int averageSteps =
      steps.isEmpty ? 0 : (totalSteps / steps.length).round();
  late final List<double> stepsByMonth =
      _byMonth(steps.entries, (e) => dayOf(e.key), (e) => e.value);

  DayValue? bestSteps({int minDays = 60, double over = 1.8}) {
    final e = _most(steps.entries, (e) => e.value);
    return e == null || steps.length < minDays || e.value < _median(steps.values) * over
        ? null
        : (day: dayOf(e.key), v: e.value);
  }

  // ── sleep ──────────────────────────────────────────────────────────────────

  late final double asleep = sleep.values.fold(0, (a, b) => a + b);
  int get daysAsleep => asleep ~/ 1440;
  late final double averageNight = sleep.isEmpty ? 0 : asleep / sleep.length;
  late final List<double> sleepByMonth =
      _byMonth(sleep.entries, (e) => dayOf(e.key), (e) => e.value);

  /// Minutes past midnight, from a clock kept in seconds either side of 04:00.
  static int _clock(double sec) => ((sec / 60).round() + 240) % 1440;

  Night _night(String day) {
    final on = _s('sleep_onset_sec')[day], mid = _s('midsleep_sec')[day];
    final from = on == null ? null : _clock(on);
    // Each wraps by itself, so a night can have its middle a day behind.
    final half = on == null || mid == null ? null : (mid - on) % 86400;
    return (
      day: dayOf(day),
      minutes: sleep[day]!,
      from: from,
      to: from == null || half == null || half > 43200 ? null : from + (half / 30).round(),
    );
  }

  Night? longestNight({int minNights = 21}) => sleep.length < minNights
      ? null
      : _night(_most(sleep.entries, (e) => e.value)!.key);
  Night? get firstNight =>
      sleep.isEmpty ? null : _night((sleep.keys.toList()..sort()).first);

  /// The evening a night began: its day is the one it ended on.
  static DateTime eveningOf(Night n) => n.from != null && n.from! < 720
      ? n.day
      : DateTime(n.day.year, n.day.month, n.day.day - 1);

  /// The usual time of falling asleep in minutes past midnight, give or take
  /// how much, and each month's own; when they keep one.
  late final ({int at, int spread, List<int?> months})? bedtime = () {
    final v = _s('sleep_onset_sec');
    if (v.length < 120) return null;
    final m = _median(v.values);
    final spread = (_median(v.values.map((x) => (x - m).abs())) / 60).round();
    if (spread < 1 || spread >= 25) return null;
    final by = List.generate(12, (_) => <double>[]);
    for (final e in v.entries) {
      by[dayOf(e.key).month - 1].add(e.value);
    }
    return (
      at: _clock(m),
      spread: spread,
      months: [for (final b in by) b.isEmpty ? null : _clock(_median(b)) % 720],
    );
  }();

  /// The morning with the highest recovery, and the steps of the day before
  /// when that was an easy one.
  late final ({DateTime day, int score, int? easy})? bestMorning = () {
    final v = _s('readiness');
    final e = _most(v.entries, (e) => e.value);
    if (e == null || v.length < 60) return null;
    final before = steps[dayLabelBefore(e.key, 1)];
    return (
      day: dayOf(e.key),
      score: e.value.round(),
      easy: before != null && before < _median(steps.values) * .7
          ? before.round()
          : null,
    );
  }();

  late final ({int n, int longest})? naps = () {
    final m = [
      for (final n in _naps)
        ((n['end_ts'] as num) - (n['start_ts'] as num)) ~/ 60,
    ].where((x) => x > 0);
    return m.length < 10 ? null : (n: m.length, longest: m.reduce(math.max));
  }();

  late final int breathingMinutes =
      _breathing.fold(0, (a, b) => a + (b['seconds'] as num).toInt()) ~/ 60;

  // ── heart, activity, food ──────────────────────────────────────────────────

  /// Resting beats a minute for each month with fifteen nights, when the last
  /// is three or more below the first.
  late final List<int?>? restingHeart = () {
    final by = List.generate(12, (_) => <double>[]);
    for (final e in _s('rhr').entries) {
      by[dayOf(e.key).month - 1].add(e.value);
    }
    final v = [
      for (final b in by) b.length < 15 ? null : _median(b).round(),
    ];
    final known = v.whereType<int>().toList();
    return known.length >= 6 && known.first - known.last >= 3 ? v : null;
  }();

  /// The last two months' active minutes, when both are nearly whole and the
  /// newer one won.
  late final ({int month, int was, int now})? monthBeat = () {
    final v = _s('active_min');
    int days(int m) => v.keys.where((d) => dayOf(d).month == m).length;
    final m = last.month;
    if (m < 2 || days(m) < 20 || days(m - 1) < 20) return null;
    final by = _byMonth(v.entries, (e) => dayOf(e.key), (e) => e.value);
    final was = by[m - 2].round(), now = by[m - 1].round();
    return was > 0 && now > was * 1.05 ? (month: m, was: was, now: now) : null;
  }();

  /// Never said back to anyone, however often it was logged.
  static final _drink = RegExp(
      r'\b(beer|wine|vodka|whiske?y|gin|rum|bier|wein|vino|cerveza|cerveja|birra|vin|bière)\b',
      caseSensitive: false);

  late final Food? food = () {
    if ({for (final f in _foods) f['date']}.length < 60) return null;
    final by = <String, List<int>>{}, names = <String, String>{};
    for (final f in _foods) {
      final label = (f['label'] as String).trim(), k = label.toLowerCase();
      if (label.isEmpty || label.length > 18 || _drink.hasMatch(label)) continue;
      names[k] ??= label;
      (by[k] ??= List.filled(12, 0))[dayOf(f['date'] as String).month - 1] +=
          (f['n'] as num).toInt();
    }
    int total(List<int> v) => v.fold(0, (a, b) => a + b);
    final e = _most(by.entries, (e) => total(e.value));
    return e == null || total(e.value) < 50
        ? null
        : (label: names[e.key]!, times: total(e.value), months: e.value);
  }();

  /// Minutes slept in the new year, and in how many nights.
  late final ({int nights, double minutes}) sleptAfter = () {
    final v = (_after['tst_min'] ?? const <String, double>{}).values;
    return (nights: v.length, minutes: v.fold(0.0, (a, b) => a + b));
  }();
}
