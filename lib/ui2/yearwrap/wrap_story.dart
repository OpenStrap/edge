// wrap_story.dart: which story someone gets, which scenes are in it, and what
// they say. A scene without enough behind it is left out, never filled in.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../state/units_controller.dart';
import '../../state/vitals_only.dart';
import '../activity/catalogue.dart';
import 'wrap_pen.dart';
import 'wrap_pictures.dart';
import 'wrap_things.dart';
import 'wrap_year.dart';

enum StoryKind { fresh, onOff, sports, distance, lifter, walker, sleeper, active }

enum Wipe { across, down, up }

/// One moment on the share card: a few big words, a few small ones, and the
/// scene's drawing in its finished state.
class Moment {
  final String big, small;
  final Picture Function(List<Color> ramp) picture;
  const Moment(this.big, this.small, this.picture);
}

/// A number in a headline that counts up to where it stands.
class CountUp {
  final double value;
  final String Function(double) write;
  const CountUp(this.value, this.write);
}

class WrapScene {
  /// Lines are split where the text says so.
  final String headline;

  /// Set when the name takes a headline line of its own under [headline];
  /// [alone] is the headline when there is no room for it, or no name.
  final String? name;
  final String alone;
  final String body;
  final Color ground;
  final Picture picture;

  /// The words stand under the picture instead of over it.
  final bool under;

  /// The picture may start at the very top, behind the bars.
  final bool bleed;
  final Wipe wipe;
  final double seconds;
  final CountUp? count;
  final Moment? moment;

  /// The last screen: its lines stand on their own, and [spoken] adds the
  /// number that is only drawn.
  final List<String> lines;
  final String spoken;

  const WrapScene({
    required this.headline,
    required this.picture,
    required this.ground,
    this.name,
    this.alone = '',
    this.body = '',
    this.under = false,
    this.bleed = false,
    this.wipe = Wipe.across,
    this.seconds = 3,
    this.count,
    this.moment,
    this.lines = const [],
    this.spoken = '',
  });

  Color get ink => W.on(ground);
}

/// The lines that go with each ground.
List<Color> rampOn(Color ground) => switch (ground) {
      W.orange || W.green => Ramps.warm,
      W.yellow => Ramps.fire,
      W.sky => Ramps.hotSky,
      W.pink => Ramps.berry,
      W.blue => Ramps.ice,
      _ => Ramps.all,
    };

/// The one number of the last screen and the card.
class Ending {
  final String number;

  /// "kilometres run", on two lines.
  final String label;
  final Finish finish;
  final Color ground;
  final List<Color> cols;
  final List<double> ws;
  final List<SportMark> marks;
  const Ending(this.number, this.label, this.finish, this.ground, this.cols,
      this.ws, [this.marks = const []]);
}

class WrapStory {
  final StoryKind kind;
  final int year;
  final List<WrapScene> scenes;
  final Ending ending;

  /// What the card says next to the number: "kilometres run in 2026".
  final String cardLabel;

  /// "Since 3 November", for people who joined late in the year.
  final String since;
  const WrapStory(this.kind, this.year, this.scenes, this.ending,
      this.cardLabel, this.since);

  List<Moment> get moments => [
        for (final s in scenes)
          ?s.moment,
      ];
}

/// The first word of what was typed; an Arabic "Abd" is half a name.
String wrapFirstName(String? typed) {
  final w = (typed ?? '').trim().split(RegExp(r'\s+'));
  return w.first == 'عبد' && w.length > 1 ? '${w[0]} ${w[1]}' : w.first;
}

/// The first story that fits, or null when there is too little for any.
StoryKind? storyKindOf(WrapYear y) {
  if (y.length < 2 || y.days.length < 2) return null;
  if (y.isNew) return StoryKind.fresh;
  if (y.returns.length >= 2 &&
      (y.breaks >= 3 || y.days.length < y.length * .4)) {
    return StoryKind.onOff;
  }
  final n = y.workouts.length;
  if (y.sports.length >= 8 && y.sports.first.n <= n * .35) return StoryKind.sports;
  final top = y.topKind;
  if ((top == Kind.run || top == Kind.ride || top == Kind.swim) &&
      y.counts[top]! >= 30 &&
      y.metersOf(top!) >= (top == Kind.swim ? 20000 : 100000)) {
    return StoryKind.distance;
  }
  if (top == Kind.lift && y.liftSessions >= 30 && y.lifted >= 10000) {
    return StoryKind.lifter;
  }
  if (y.steps.length >= 200 &&
      (top == Kind.walk || top == Kind.dog || n < 20)) {
    return StoryKind.walker;
  }
  if (y.daysAsleep >= 10) return StoryKind.sleeper;
  if (y.steps.length >= 60) return StoryKind.walker;
  if (n >= 10) return StoryKind.active;
  return null;
}

const _tokens = {
  'football': Token.football, 'soccer': Token.football, //
  'dancing': Token.record, 'tennis': Token.tennis, 'cycling': Token.wheel,
  'swimming': Token.swim, 'weight_training': Token.plate,
  'basketball': Token.basket, 'yoga': Token.mat, 'bowling': Token.bowl,
  'running': Token.track, 'boxing': Token.boxing, 'hiking': Token.hike,
  'golf': Token.golf,
};
const _plain = [W.sea, W.orange, W.yellow, W.berry, W.green, W.navy, W.white];

SportMark markOf(Activity a) => SportMark(_tokens[a.typeKey], a.icon,
    _plain[a.typeKey.codeUnits.fold(0, (x, c) => x + c) % _plain.length]);

/// Builds the words and scenes of one year in the reader's language and units.
class WrapWriter {
  final WrapYear y;
  final AppLocalizations l;
  final UnitsController? units;

  /// Minutes past midnight as the phone writes a time.
  final String Function(int minutes) time;
  final String name;
  WrapWriter(this.y, this.l,
      {required this.units, required this.time, String? name})
      : name = wrapFirstName(name);

  bool get _mi => units?.isImperial ?? false;
  String get _unit => _mi ? 'mi' : 'km';

  String _n(num v, [int digits = 0]) =>
      (NumberFormat.decimalPattern(l.localeName)
            ..minimumFractionDigits = digits
            ..maximumFractionDigits = digits)
          .format(v)
          // The headline face has no narrow space.
          .replaceAll('\u202F', '\u00A0');
  double _far(double meters) => meters / (_mi ? 1609.344 : 1000);
  String _dist(double meters) {
    final v = _far(meters);
    return '${_n(v, v >= 100 || (v - v.round()).abs() < .05 ? 0 : 1)} $_unit';
  }

  String _load(double kg) {
    final v = _mi ? kg / .45359237 : kg;
    return '${_n(v, (v - v.round()).abs() < .05 ? 0 : 1)} ${_mi ? 'lb' : 'kg'}';
  }

  /// Tonnes, or US tons of 2,000 lb.
  double _tons(double kg) => _mi ? kg / 907.18474 : kg / 1000;
  String _dur(num minutes) {
    final m = minutes.round();
    return m < 60 ? l.wrapMin('$m') : l.wrapHm('${m ~/ 60}', '${m % 60}'.padLeft(2, '0'));
  }

  static String _cap(String s) =>
      s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);
  String _month(int m) =>
      localizedDate(DateTime(2026, m), l.localeName, pattern: 'LLLL');
  late final List<String> _months = [
    for (var m = 1; m <= 12; m++)
      _cap(localizedDate(DateTime(2026, m), l.localeName, pattern: 'LLL')),
  ];
  /// "8 August" the way each language writes it.
  String _day(DateTime d) {
    final s = localizedDate(d, l.localeName, pattern: _dayPattern);
    return l.localeName.startsWith('fr') && d.day == 1
        ? s.replaceFirst('1', '1er')
        : s;
  }

  String get _dayPattern => switch (l.localeName.split('_').first) {
        'zh' => 'M月d日',
        'de' => 'd. MMMM',
        'es' || 'pt' => "d 'de' MMMM",
        _ => 'd MMMM',
      };

  /// The same with its weekday; it starts a sentence unless [inside] one.
  String _dated(DateTime d, {bool inside = false}) {
    final week = localizedDate(d, l.localeName, pattern: 'EEEE');
    final s = switch (l.localeName.split('_').first) {
      'zh' => '${_day(d)}$week',
      'de' || 'es' || 'pt' || 'ru' => '$week, ${_day(d)}',
      _ => '$week ${_day(d)}',
    };
    return inside ? s : _cap(s);
  }

  /// A comma and the name, for the end of a sentence.
  late final String _commaName = name.isEmpty || name.characters.length > 18
      ? ''
      : l.localeName.startsWith('zh')
          ? '，$name'
          : l.localeName.startsWith('th')
              ? ' $name'
              : ', $name';

  /// The months as line weights, from what this story is about.
  List<double> _ws = List.filled(12, .6);

  CountUp _count(double v, [int digits = 0]) => CountUp(v, (x) => _n(x, digits));

  // ── the story ──────────────────────────────────────────────────────────────

  WrapStory? write() {
    final kind = storyKindOf(y);
    if (kind == null) return null;
    _ws = _weights(kind);
    final ending = _ending(kind);
    if (ending == null) return null;
    final span = kind == StoryKind.fresh ? _span() : '';
    final own = switch (kind) {
      StoryKind.fresh => y.length >= 28
          ? [_newCount(), _grown(), _stepsDay(), _asleep(), _beat()]
          : y.length >= 7
              ? [_newCount(), _stepsDay(), _asleep()]
              : [_stepsDay() ?? _newCount()],
      StoryKind.distance => [_topMonth(), _total(), ..._longestDistance(), _pulse()],
      StoryKind.lifter => [_tonnes(), _weekday(), _bestLift(), _rest(), _food()],
      StoryKind.walker => [_steps(), _walkedMonth(), _stepsDay(), _dog(), _naps()],
      StoryKind.sleeper => [_asleep(), _bedtime(), _bestMorning(), _breathing()],
      StoryKind.sports => [_different(), _mostly(), _once(), _busiest()],
      StoryKind.onOff => [_cameBack(), _longest(), _hours(), _longestNight()],
      StoryKind.active => [_mostly(), _weekday(), _longest(), _hours()],
    }.whereType<_Draft>().toList();
    if (kind != StoryKind.fresh) {
      final has = {for (final d in own) d.id};
      for (final d in [
        _stepsDay(), _food(), _longest(), _dog(), _naps(), _longestNight(), //
        _pulse(), _breathing(), _bestMorning(), _hours(),
      ]) {
        if (own.length >= 4) break;
        if (d != null && has.add(d.id)) own.add(d);
      }
    }
    if (own.isEmpty) return null;
    final drafts = [
      _opening(kind, span),
      ...own.take(6),
      if (kind != StoryKind.fresh) _next(kind),
    ];
    final scenes = <WrapScene>[];
    for (final (i, d) in drafts.indexed) {
      // Two screens in a row never share a ground, the last one included.
      final before = scenes.lastOrNull?.ground;
      final after = i == drafts.length - 1 ? ending.ground : null;
      bool free(Color c) => c != before && c != after;
      final ground = free(d.ground)
          ? d.ground
          : const [W.sky, W.yellow, W.pink, W.green, W.orange, W.white, W.blue]
              .firstWhere((c) => free(c) && c != drafts.elementAtOrNull(i + 1)?.ground);
      scenes.add(d.on(ground));
    }
    final label = ending.label.replaceAll('-\n', '').replaceAll('\n', ' ');
    scenes.add(WrapScene(
      headline: ending.label,
      spoken: '${ending.number} $label',
      under: true,
      wipe: kind == StoryKind.sleeper ? Wipe.up : Wipe.across,
      ground: ending.ground,
      lines: _endLines(kind, [for (final s in scenes) ?s.moment]),
      picture: finish(
          kind: ending.finish,
          num: ending.number,
          cols: ending.cols,
          ws: ending.ws,
          marks: ending.marks),
    ));
    return WrapStory(
        kind,
        y.year,
        scenes,
        ending,
        kind == StoryKind.fresh || kind == StoryKind.active
            ? label
            : l.wrapYearHead(
                kind == StoryKind.sports
                    ? l.wrapSportsShort(y.sports.length)
                        .replaceFirst('${y.sports.length}', '')
                        .trim()
                    : label,
                '${y.year}'),
        kind == StoryKind.fresh ? l.wrapSince(_day(y.first!)) : '');
  }

  List<double> _weights(StoryKind k) => switch (k) {
        // A few weeks have no months yet, so these simply grow.
        StoryKind.fresh => [for (var i = 0; i < 12; i++) .3 + .055 * i],
        StoryKind.distance => monthWeights(y.metersByMonth(y.topKind!)),
        StoryKind.lifter => monthWeights(y.liftedByMonth),
        StoryKind.walker => monthWeights(y.stepsByMonth, .1),
        StoryKind.sleeper => monthWeights([
            // Nights differ little from month to month; the floor comes off so
            // the lines show it.
            for (final v in y.sleepByMonth)
              v == 0 ? 0 : math.max(1, v - .8 * y.sleepByMonth.reduce(math.max)),
          ], .35),
        StoryKind.onOff => monthWeights(y.daysByMonth, .34),
        StoryKind.sports || StoryKind.active => monthWeights(y.workoutsByMonth),
      };

  String _span() {
    final n = y.length;
    if (n >= 28) {
      final m = math.max(1, (n / 30.4).round());
      return l.wrapMonths(m, '$m');
    }
    if (n >= 7) {
      final w = (n / 7).round();
      return l.wrapWeeks(w, '$w');
    }
    return l.wrapDays(n, '$n');
  }

  String get _kind => _name(y.topKind ?? Kind.other);
  static String _name(Kind k) => k == Kind.lift ? 'other' : k.name;

  Ending? _ending(StoryKind k) {
    Ending end(String n, String label, Finish f, Color g, List<Color> c,
            [List<SportMark> marks = const []]) =>
        Ending(n, label, f, g, c, _ws, marks);
    switch (k) {
      case StoryKind.fresh:
        final n = y.topKind == null ? 0 : y.counts[y.topKind]!;
        final hours = y.asleep ~/ 60;
        if (n >= 3 && y.length >= 7) {
          return end('$n', l.wrapCountIn(_kind, n, _span()), Finish.plain, W.sky, Ramps.hotSky);
        }
        if (hours >= 5) {
          return end('$hours', l.wrapHoursAsleep, Finish.plain, W.sky, Ramps.hotSky);
        }
        final best = y.bestSteps(minDays: 2, over: 1);
        return best == null
            ? null
            : end('${best.v.round()}', l.wrapStepsDay('').trim(), Finish.plain, W.sky, Ramps.hotSky);
      case StoryKind.distance:
        return end('${_far(y.metersOf(y.topKind!)).floor()}',
            l.wrapEndDistance(y.topKind!.name, _unit), Finish.run, W.orange, Ramps.warm);
      case StoryKind.lifter:
        return end('${_tons(y.lifted).floor()}', l.wrapLiftedEnd(_unit), Finish.lift,
            W.green, Ramps.warm);
      case StoryKind.walker:
        final dogs = y.counts[Kind.dog]!;
        return dogs >= 20
            ? end('$dogs', l.wrapDogEnd(dogs), Finish.lead, W.yellow, Ramps.fire)
            : end('${(y.averageSteps / 100).round() * 100}', l.wrapStepsADay,
                Finish.plain, W.yellow, Ramps.fire);
      case StoryKind.sleeper:
        return end('${y.daysAsleep}', l.wrapDaysAsleepEnd(y.daysAsleep), Finish.sleep,
            W.blue, Ramps.ice);
      case StoryKind.sports:
        return end('${y.sports.length}', l.wrapSportsEnd(y.sports.length), Finish.sports,
            W.pink, Ramps.dance, [for (final s in y.sports) markOf(s.activity)]);
      case StoryKind.onOff:
        return end('${y.returns.length}', l.wrapComebacksEnd(y.returns.length),
            Finish.plain, W.green, Ramps.warm);
      case StoryKind.active:
        final n = y.workouts.length;
        return end('$n', l.wrapCountIn('other', n, '${y.year}'), Finish.run, W.orange, Ramps.warm);
    }
  }

  List<String> _endLines(StoryKind k, List<Moment> moments) => [
        k == StoryKind.fresh
            ? (y.length < 7 && y.sleep.isNotEmpty
                ? l.wrapFirstNights(y.sleep.length, '${y.sleep.length}')
                : l.wrapSince(_day(y.first!)))
            : y.open
                ? l.wrapToGo('${y.year}', y.daysLeft)
                : l.wrapAllOf('${y.year}'),
        for (final m in moments.take(2))
          '${m.big} ${m.small}'.replaceAll('\n', ' ').trim(),
      ];

  // ── openings ───────────────────────────────────────────────────────────────

  _Draft _opening(StoryKind k, String span) {
    final year = '${y.year}', next = '${y.year + 1}', done = !y.open;
    _Draft named(Color g, String line, String alone, String body,
            Picture Function(List<Color>) pic,
            {Wipe wipe = Wipe.across}) =>
        _Draft('open', g, line, pic,
            name: name, alone: alone, body: body, wipe: wipe);
    final n = y.workouts.length;
    final count = l.wrapCount('other', n, _n(n));
    switch (k) {
      case StoryKind.fresh:
        return named(
            W.sky,
            l.wrapHi,
            _cap(l.wrapHiAlone(span)),
            y.length < 7
                ? l.wrapJoinedNow(_day(y.first!))
                : l.wrapJoined(_day(y.first!)),
            (_) => arches(cols: Ramps.all, ws: _ws));
      case StoryKind.distance:
        final v = y.metersByMonth(y.topKind!).take(y.last.month).toList();
        final quiet = v.reduce(math.min);
        final every = v.every((m) => m > 0);
        final runs = y.counts[y.topKind]!;
        return _Draft(
            'open',
            W.orange,
            every ? l.wrapEveryMonth(y.topKind!.name) : l.wrapCount(_kind, runs, _n(runs)),
            (c) => runIn(cols: c, ws: _ws, done: done),
            body: every && v.length > 2 && quiet >= 1000
                ? l.wrapQuietest(_month(v.indexOf(quiet) + 1), _dist(quiet), _commaName)
                : done
                    ? l.wrapYearDone(year, _commaName)
                    : l.wrapYearWent);
      case StoryKind.lifter:
        final weeks = y.length / 7;
        return named(
            W.green,
            done ? l.wrapThats(year) : '$count,',
            done ? l.wrapThatsAlone(year) : count,
            done ? l.wrapBarDown : l.wrapAWeek(_n(n / weeks, n / weeks < 2 ? 1 : 0)),
            (c) => loadedBar(cols: c, v: y.liftedByMonth, down: done),
            wipe: Wipe.down);
      case StoryKind.walker:
        final avg = (y.averageSteps / 100).round() * 100;
        return _Draft('open', W.yellow, l.wrapAverageSteps(_n(avg)),
            (_) => soles(cols: ramp(const [W.white, W.orange]), ws: _ws, done: done),
            body: l.wrapAverageBody(year, _commaName), under: true, bleed: true);
      case StoryKind.sleeper:
        final up = done && y.newYearDay != null;
        return _Draft('open', W.blue, up ? l.wrapMorning : l.wrapANight(_dur(y.averageNight)),
            (c) => bed(cols: c, ws: _ws, say: up ? next : year, up: up),
            body: up ? l.wrapItsYear(next, _commaName) : l.wrapANightBody(_commaName),
            wipe: Wipe.up);
      case StoryKind.sports:
        return named(W.pink, '$count,', count, l.wrapSwitching,
            (_) => shuffle(marks: [for (final s in y.sports) markOf(s.activity)]));
      case StoryKind.onOff || StoryKind.active:
        final fresh = done && y.newYearDay != null;
        final some = n >= 5;
        return named(
            W.green,
            fresh
                ? l.wrapNewYear
                : some
                    ? '$count,'
                    : l.wrapThats(year),
            fresh
                ? l.wrapNewYearAlone
                : some
                    ? count
                    : l.wrapThatsAlone(year),
            fresh && some ? l.wrapInYear(count, year) : l.wrapYearWent,
            (_) => winding(cols: Ramps.mint, ws: _ws, done: done));
    }
  }

  // ── what is next ───────────────────────────────────────────────────────────

  _Draft _next(StoryKind k) {
    final next = '${y.year + 1}';
    if (y.open) return _reach(k) ?? _left(k);
    _Draft go(String head, String body, Picture Function(List<Color>) pic,
            [Color g = W.white]) =>
        _Draft('next', g, head, pic, body: body, under: true);
    Picture on(Next kind, List<Color> c, [String say = '']) =>
        thirteenth(cols: c, ws: _ws, kind: kind, say: say);
    switch (k) {
      case StoryKind.distance when y.longestOf(y.topKind!) != null:
        return go(l.wrapToBeat(_dist(y.longestOf(y.topKind!)!.meters)),
            l.wrapToBeatBody(next), (c) => on(Next.go, c));
      case StoryKind.lifter when y.bestLift != null:
        return go(l.wrapToBeat(_load(y.bestLift!.kg)), l.wrapToBeatBody(next),
            (_) => emptyBar(), W.sky);
      case StoryKind.walker when y.counts[Kind.dog]! >= 20:
        return go(l.wrapHello(next), l.wrapDogOut, (c) => on(Next.lead, c), W.blue);
      case StoryKind.sports:
        final n = '${y.sports.length + 1}';
        return go(l.wrapNextUp(n), l.wrapNextUpBody(next), (c) => on(Next.number, c, n));
      case StoryKind.sleeper when y.newYearDay != null && y.sleptAfter.nights > 0:
        final s = y.sleptAfter, h = s.minutes ~/ 60;
        return go(l.wrapAsleepAlready(h, _n(h)),
            l.wrapDaysOld(next, y.newYearDay!, '${y.newYearDay}'),
            (c) => bed(cols: c, ws: _ws, empty: math.min(7, s.nights)), W.orange);
      case _ when y.newYearDay != null && y.after.isNotEmpty:
        final n = y.after.length;
        return go(l.wrapAlready(l.wrapCount('other', n, _n(n))),
            l.wrapDaysOld(next, y.newYearDay!, '${y.newYearDay}'),
            (c) => on(Next.start, c), W.pink);
      default:
        return go(l.wrapHello(next), '', (c) => on(Next.go, c));
    }
  }

  /// A round number no further off than the ordinary days that are left.
  _Draft? _reach(StoryKind k) {
    final days = y.daysLeft + 1;
    final (double at, double usual, double step) = switch (k) {
      StoryKind.distance => (
          _far(y.metersOf(y.topKind!)),
          _far(y.metersOf(y.topKind!) / y.counts[y.topKind]!),
          y.topKind == Kind.swim ? 10 : 100,
        ),
      StoryKind.lifter => (_tons(y.lifted), _tons(y.usualLift), 10),
      StoryKind.walker => (y.totalSteps, y.averageSteps.toDouble(), 100000),
      _ => (0, 0, 0),
    };
    if (step == 0) return null;
    final target = (at / step).floor() * step + step, gap = target - at;
    // A gap that rounds to nothing is not worth a screen.
    if (gap > usual * math.min(3, days) || gap < step / 1000) return null;
    final part = clamp(1 - gap / (usual * 4), .3, .92);
    final body = l.wrapYouHave(y.daysLeft);
    switch (k) {
      case StoryKind.distance:
        return _Draft('next', W.white,
            l.wrapReach('${_n(gap, 1)} $_unit', _n(target)),
            (c) => almost(cols: c, part: part), body: body);
      case StoryKind.lifter:
        return _Draft('next', W.sky,
            l.wrapReach(l.wrapTonnes(_n(gap, 1), _unit), _n(target)),
            (c) => press(cols: c, ws: _ws, gap: true), body: body);
      default:
        final near = (gap / 100).ceil() * 100;
        return _Draft('next', W.blue,
            l.wrapReach(l.wrapSteps(_n(near)).replaceAll('\n', ' '), _n(target)),
            (c) => y.counts[Kind.dog]! >= 20
                ? leadOnHook(cols: c, ws: _ws)
                : almost(cols: c, part: part),
            body: body);
    }
  }

  _Draft _left(StoryKind k) {
    if (k == StoryKind.sports) {
      final n = '${y.sports.length + 1}';
      return _Draft('next', W.white, l.wrapStillTime(n),
          (_) => tokens(marks: [for (final s in y.sports) markOf(s.activity)], next: n),
          body: l.wrapYouHave(y.daysLeft));
    }
    if (k == StoryKind.sleeper && y.bedtime != null) {
      final n = math.max(1, y.daysLeft);
      return _Draft('next', W.orange, l.wrapNightsLeft(n, '$n'),
          (c) => bed(cols: c, ws: _ws, empty: n),
          body: l.wrapSeeYou(time(_five(y.bedtime!.at))), wipe: Wipe.up);
    }
    return _Draft('next', W.pink, l.wrapDaysLeft(y.daysLeft),
        (c) => hammock(cols: c, ws: _ws), body: l.wrapTakeItEasy);
  }

  static int _five(int minutes) => (minutes / 5).round() * 5 % 1440;

  // ── scenes ─────────────────────────────────────────────────────────────────

  _Draft? _topMonth() {
    final k = y.topKind!, v = y.metersByMonth(k);
    final order = [for (var i = 0; i < 12; i++) if (v[i] > 0) i]
      ..sort((a, b) => v[b].compareTo(v[a]));
    if (order.length < 6 || v[order[0]] < v[order[1]] * 1.05) return null;
    final top = _dist(v[order[0]]), laps = y.metersOf(k) ~/ 400;
    return _Draft('month', W.yellow, l.wrapBiggest(_cap(_month(order[0] + 1))),
        (c) => race(v: v, cols: c, labels: _months, winner: top),
        body: l.wrapClose(top, _month(order[1] + 1), _dist(v[order[1]])),
        moment: Moment(top, _cap(_month(order[0] + 1)),
            (c) => track(cols: c, ws: _ws, laps: laps, number: _n)));
  }

  _Draft _total() {
    final m = y.metersOf(y.topKind!), v = _far(m), digits = v < 1000 ? 1 : 0;
    // Rounded down like the last number, so the two never disagree.
    final shown = digits == 0 ? v.floorToDouble() : (v * 10).floor() / 10;
    return _Draft('total', W.sky, '${_n(shown, digits)} $_unit',
        (c) => track(cols: c, ws: _ws, laps: m ~/ 400, number: _n),
        body: l.wrapLaps(_n(m ~/ 400)),
        count: _count(shown, digits));
  }

  /// The longest one, and the night after it when that was the year's longest.
  List<_Draft?> _longestDistance() {
    final k = y.topKind!, w = y.longestOf(k);
    if (w == null) return const [];
    final far = _dist(w.meters), night = y.longestNight();
    final slept = night != null &&
            DateUtils.isSameDay(WrapYear.eveningOf(night), w.start)
        ? _dur(night.minutes)
        : null;
    final route = _routes[w.id];
    return [
      _Draft('longest', W.green, l.wrapInOneGo(far),
          (c) => route == null
              ? runIn(cols: c, ws: _ws)
              : routeLine(points: route, cols: c),
          body: l.wrapLongest(_dated(w.start), k.name),
          under: route != null,
          moment: Moment(
              far,
              slept == null
                  ? l.wrapOneGoShort
                  : '${l.wrapOneGoShort},\n${l.wrapThenSleptShort(slept)}',
              (c) => slept != null || route == null
                  ? bed(cols: Ramps.ice, ws: _ws, say: far)
                  : routeLine(points: route, cols: c))),
      if (slept != null)
        _Draft('night', W.blue, l.wrapThenSlept(slept),
            (c) => bed(cols: c, ws: _ws, say: far),
            body: l.wrapSameNight, wipe: Wipe.down),
    ];
  }

  /// Routes by workout, thinned to a few points from 0 to 1.
  final Map<String, List<Offset>> _routes = {};
  void addRoute(String id, List<Offset> points) => _routes[id] = points;

  _Draft? _pulse() {
    final v = y.restingHeart;
    if (v == null) return null;
    final a = v.lastIndexWhere((x) => x != null), b = v.indexWhere((x) => x != null);
    return _Draft('pulse', W.pink, l.wrapBeats('${v[a]}'),
        (c) => pulse(rhr: v, labels: _months, cols: c),
        body: l.wrapHeart(_cap(_month(a + 1)), '${v[a]}', _cap(_month(b + 1)), '${v[b]}'));
  }

  _Draft _tonnes() {
    final t = _tons(y.lifted), shown = (t * 10).floor() / 10;
    final herd = math.max(1, y.lifted ~/ 6000);
    return _Draft('tonnes', W.yellow, l.wrapTonnes(_n(shown, 1), _unit),
        (c) => press(cols: c, ws: _ws),
        body: l.wrapElephants(herd, _n(herd)),
        wipe: Wipe.down,
        count: _count(shown, 1));
  }

  _Draft? _weekday() {
    final v = y.weekdays;
    if (v == null) return null;
    final top = v.reduce(math.max), i = v.indexOf(top);
    // 1 June 2026 was a Monday.
    String day(int i, String pattern) => _cap(
        localizedDate(DateTime(2026, 6, 1 + i), l.localeName, pattern: pattern));
    Picture pic(List<Color> c) =>
        weekStacks(v: v, cols: c, labels: [for (var d = 0; d < 7; d++) day(d, 'EEE')]);
    return _Draft('weekday', W.orange, l.wrapYourDay(day(i, 'EEEE')), pic,
        body: l.wrapLanded(_n(top), _n(y.workouts.length)),
        moment: Moment(day(i, 'EEEE'), l.wrapCount('other', top, _n(top)), pic));
  }

  _Draft? _bestLift() {
    final b = y.bestLift;
    if (b == null) return null;
    BarRow row(DateTime d, double kg) =>
        (when: _cap(_month(d.month)), load: _load(kg), side: platesFor(kg, imperial: _mi));
    final lift = b.exercise.labelFor(l.localeName);
    return _Draft('lift', W.blue, l.wrapLiftedX(_load(b.kg)),
        (_) => plates(rows: [row(b.firstDay, b.firstKg), row(b.day, b.kg)]),
        body: l.wrapLiftBody(lift, _day(b.day), _cap(_month(b.firstDay.month)),
            _load(b.firstKg).replaceAll(' ', '\u00a0')),
        wipe: Wipe.down,
        moment: Moment(_load(b.kg), lift, (_) => plates(rows: [row(b.day, b.kg)])));
  }

  _Draft? _rest() {
    final r = y.resting;
    if (r == null) return null;
    Picture pic(List<Color> c) => restRing(cols: c, part: r.rest / r.total, ws: _ws);
    return _Draft('rest', W.pink, l.wrapResting(r.rest, _n(r.rest)), pic,
        body: l.wrapRestingBody(_n(r.total)),
        count: _count(r.rest.toDouble()),
        moment: Moment(l.wrapHoursShort(_n(r.rest)), l.wrapRestShort, pic));
  }

  _Draft? _food() {
    final f = y.food;
    if (f == null) return null;
    Picture pic(List<Color> _) => wordWall(name: f.label, v: f.months, cols: Ramps.food);
    return _Draft('food', W.white, l.wrapTimes(f.label, f.times, _n(f.times)), pic,
        body: l.wrapFoodBody,
        moment: Moment(f.label, l.wrapTimes('', f.times, _n(f.times)).trim(), pic),
        );
  }

  _Draft? _steps() {
    final days = (y.totalSteps / 86400).round();
    return days < 1
        ? null
        : _Draft('steps', W.sky, l.wrapSteps(_n(y.totalSteps)),
            (c) => prints(cols: c, n: days),
            body: l.wrapWalkingDays(days, _n(days)),
            count: _count(y.totalSteps),
            moment: Moment(_n(y.totalSteps), l.wrapSteps('').trim(),
                (c) => prints(cols: c, n: days)));
  }

  _Draft? _walkedMonth() {
    final v = y.stepsByMonth, s = [...v]..sort();
    if (v.where((x) => x > 0).length < 6 || s[11] < s[10] * 1.02) return null;
    final m = v.indexOf(s[11]) + 1;
    return _Draft('month', W.pink, l.wrapWalkedMost(_month(m)),
        (c) => race(v: v, cols: c, labels: _months, winner: '', look: Lane.steps),
        body: l.wrapStepsPlain(_n(s[11])));
  }

  _Draft? _stepsDay() {
    final fresh = y.isNew;
    final b = y.bestSteps(minDays: fresh ? 2 : 60, over: fresh ? 1 : 1.8);
    if (b == null) return null;
    Picture pic(List<Color> c) => stairs(cols: c, ws: _ws);
    return _Draft('stepsDay', W.green, l.wrapStepsDay(_n(b.v)), pic,
        body: '${_dated(b.day)}${_stop()}',
        under: true,
        moment: Moment(_n(b.v), l.wrapStepsDaySmall, pic));
  }

  String _stop() => switch (l.localeName) { 'hi' => '।', 'th' => '', 'zh' => '。', _ => '.' };

  _Draft? _dog() {
    final n = y.counts[Kind.dog]!;
    if (n < 20) return null;
    Picture pic(List<Color> c) => paws(n: n, cols: c);
    return _Draft('dog', W.orange, l.wrapCount('dog', n, _n(n)), pic,
        body: l.wrapDogReady('${n + 1}'));
  }

  _Draft? _naps() {
    final n = y.naps;
    if (n == null) return null;
    return _Draft('naps', W.white, l.wrapNaps(n.n, _n(n.n)), (_) => chair(cols: Ramps.all),
        body: l.wrapLongestNap(_dur(n.longest)),
        moment: Moment(l.wrapNaps(n.n, _n(n.n)), '', (_) => chair(cols: Ramps.all)),
        );
  }

  _Draft? _asleep() {
    final n = y.daysAsleep, fresh = y.isNew;
    if (n < 1) {
      final first = y.firstNight;
      return first == null || !fresh ? null : _firstNight(first);
    }
    Picture pic(List<Color> c) => fresh
        ? moons(n: n, cols: c)
        : sleepPile(v: y.sleepByMonth, cols: c);
    return _Draft('asleep', fresh ? W.blue : W.sky, l.wrapDaysAsleep(n, _n(n)),
        fresh ? pic : (_) => pic(Ramps.sea),
        body: fresh ? l.wrapAsleepNew : l.wrapAsleepYear('${y.year}'),
        wipe: Wipe.up,
        under: !fresh,
        count: _count(n.toDouble()),
        // The sleeper's own number says this already.
        moment: fresh
            ? Moment(
                l.wrapDaysAsleep(n, _n(n)).split('\n').firstWhere((q) => q.contains(_n(n))), l.wrapAsleepShort, pic)
            : null);
  }

  _Draft? _firstNight(Night n) {
    if (n.from == null || n.to == null) return null;
    Picture pic(List<Color> c) => nightClock(from: n.from!, to: n.to!, cols: c);
    return _Draft('firstNight', W.blue, l.wrapYouSlept(_dur(n.minutes)), pic,
        body: '${_cap(l.wrapFirstNight)}${_stop()}',
        wipe: Wipe.up,
        moment: Moment(_dur(n.minutes), l.wrapFirstNight, pic));
  }

  _Draft? _bedtime() {
    final b = y.bedtime;
    if (b == null) return null;
    Picture pic(List<Color> c) => clockHands(at: b.months, cols: c);
    final at = time(_five(b.at));
    return _Draft('bedtime', W.yellow, l.wrapAsleepAt(at), pic,
        body: l.wrapGiveTake('${b.spread}'),
        moment: Moment(at, l.wrapGiveTakeShort('${b.spread}'), pic));
  }

  _Draft? _bestMorning() {
    final b = y.bestMorning;
    if (b == null || VitalsOnlyMode.instance.hides('readiness')) return null;
    return _Draft('morning', W.pink, l.wrapBestMorning(_day(b.day)),
        (_) => sunrise(cols: ramp(const [W.red, W.orange, W.yellow]), ws: _ws, say: '${b.score}'),
        body: [
          l.wrapWokeWith('${b.score}'),
          if (b.easy != null) l.wrapEasyDay(_n(b.easy!)),
        ].join(' '),
        wipe: Wipe.up,
        // The score itself stays off the card.
        moment: Moment(_day(b.day), l.wrapBestMorningShort,
            (_) => sunrise(cols: ramp(const [W.red, W.orange, W.yellow]), ws: _ws)));
  }

  _Draft? _breathing() {
    final n = y.breathingMinutes;
    if (n < 60) return null;
    Picture pic(List<Color> c) => breath(cols: c, ws: _ws);
    return _Draft('breath', W.green, l.wrapBreathing(n, _n(n)), pic,
        body: l.wrapBreathingBody,
        seconds: 4.2,
        moment: Moment(l.wrapMin(_n(n)), l.wrapBreathingShort, pic));
  }

  _Draft _different() {
    final marks = [for (final s in y.sports) markOf(s.activity)];
    return _Draft('different', W.green, l.wrapDifferent(marks.length),
        (_) => tokens(marks: marks), under: true);
  }

  _Draft? _mostly() {
    final v = y.sports;
    if (v.length < 2 || v[0].n == v[1].n) return null;
    String named(Activity a) => a.localizedName(l);
    final top = v.take(8).toList();
    return _Draft('mostly', W.yellow, l.wrapMostly(named(v[0].activity)),
        // Two rows would make one game look like many.
        (_) => top.length < 3 ? tokens(marks: [for (final s in top) markOf(s.activity)]) : race(
            v: [for (final s in top) s.n],
            cols: ramp(const [W.orange, W.red, W.wine, W.ink], top.length),
            labels: [for (final s in top) named(s.activity)],
            winner: _n(top[0].n),
            look: Lane.coins,
            label: 92),
        body: l.wrapMostlyBody(_n(v[0].n), named(v[1].activity), _n(v[1].n)),
        moment: Moment(l.wrapTimes('', v[0].n, _n(v[0].n)).trim(), named(v[0].activity),
            (c) => rollIn(mark: markOf(v[0].activity), cols: c)));
  }

  _Draft? _once() {
    final w = y.once;
    if (w == null) return null;
    final a = w.activity!, name = a.localizedName(l);
    Picture pic(List<Color> c) => w.key == 'bowling'
        ? bowlingOnce(cols: c)
        : rollIn(mark: markOf(a), cols: c);
    return _Draft('once', W.sky, l.wrapOnce(name), pic,
        body: '${_dated(w.start)}${_stop()}',
        moment: Moment(name, l.wrapOnceShort, pic));
  }

  _Draft? _busiest() {
    final b = y.busiest;
    if (b == null) return null;
    final some = b.sports.take(4).toList(), n = b.sports.length;
    final names = [for (final a in some) a.localizedName(l)];
    Picture pic(List<Color> _) =>
        relay(items: [for (final (i, a) in some.indexed) (markOf(a), names[i])]);
    return _Draft('busiest', W.orange, l.wrapSportsDay(n, '$n'), pic,
        body: '${_dated(b.day)}. ${names.join(', ')}${_stop()}',
        moment: Moment(l.wrapSportsShort(n), l.wrapOneDayShort,
            (_) => tokens(marks: [for (final a in some) markOf(a)])));
  }

  _Draft? _cameBack() {
    final r = y.returns;
    if (r.length < 2) return null;
    final long = r.reduce((a, b) => b.days > a.days ? b : a);
    return _Draft('back', W.orange, l.wrapCameBack(r.length, '${r.length}'),
        (c) => comebacks(cols: c, runs: [
              for (final x in r.length > 5 ? r.sublist(r.length - 5) : r)
                (x.days, _cap(_month(x.from.month))),
            ]),
        body: l.wrapKeptGoing(_month(long.from.month), long.days));
  }

  _Draft? _longest() {
    final w = y.longest;
    if (w == null) return null;
    final a = w.activity, name = a?.localizedName(l) ?? w.type;
    Picture pic(List<Color> c) => w.kind == Kind.ride
        ? bike(cols: Ramps.hotSky)
        : rollIn(
            mark: a == null
                ? const SportMark(Token.plate, Icons.circle, W.ink)
                : markOf(a),
            cols: c);
    return _Draft('longest', W.sky, l.wrapOneWorkout(_dur(w.minutes!)), pic,
        body: l.wrapLongest('$name, ${_dated(w.start, inside: true)}', 'other'),
        moment: Moment(_dur(w.minutes!), l.wrapLongestShort, pic));
  }

  _Draft? _hours() {
    final h = y.hours;
    if (h == null) return null;
    final at = time((h.evening ? 18 : 10) * 60);
    final n = _n(h.n), m = _n(h.hours.length);
    Picture pic(List<Color> c) => hourStacks(
        hours: h.hours,
        cols: c,
        lit: h.evening ? (x) => x >= 18 : (x) => x >= 4 && x < 10);
    return _Draft('hours', W.yellow, h.evening ? l.wrapNotMorning : l.wrapMorningPerson, pic,
        body: h.evening ? l.wrapAfter(n, m, at) : l.wrapBefore(n, m, at),
        moment: Moment(l.wrapOutOf(n, m),
            h.evening ? l.wrapAfterShort(at) : l.wrapBeforeShort(at), pic));
  }

  _Draft? _longestNight() {
    final n = y.longestNight();
    if (n == null || n.from == null || n.to == null) return null;
    Picture pic(List<Color> c) => nightClock(from: n.from!, to: n.to!, cols: c);
    return _Draft('night', W.blue, l.wrapYouSlept(_dur(n.minutes)), pic,
        body: l.wrapNightOf(_day(WrapYear.eveningOf(n))),
        wipe: Wipe.up,
        moment: Moment(_dur(n.minutes), l.wrapOneNightShort, pic));
  }

  // ── new people ─────────────────────────────────────────────────────────────

  _Draft? _newCount() {
    final k = y.topKind;
    if (k == null || y.counts[k]! < 3) return null;
    final n = y.counts[k]!;
    Picture pic(List<Color> c) => k == Kind.walk || k == Kind.dog || k == Kind.run
        ? prints(cols: c, n: n)
        : rollIn(mark: _mark(k), cols: c);
    return _Draft('count', W.orange, l.wrapCount(_kind, n, _n(n)), pic,
        body: l.wrapOnlySpan(_span()));
  }

  SportMark _mark(Kind k) {
    final a = y.of(k).last.activity;
    return a == null ? const SportMark(Token.plate, Icons.circle, W.ink) : markOf(a);
  }

  _Draft? _grown() {
    final g = y.grown;
    if (g == null) return null;
    final a = g.a.minutes!, b = g.b.minutes!;
    return _Draft('grown', W.yellow, l.wrapFirstLatest('$a', '$b'),
        (c) => grown(part: a / b, first: _day(g.a.start), latest: _day(g.b.start), cols: c),
        body: l.wrapFirstLatestBody,
        under: true,
        moment: Moment(l.wrapMin('$b'), l.wrapLatest,
            (c) => grown(part: a / b, first: l.wrapFirst, latest: l.wrapLatest, cols: c)));
  }

  _Draft? _beat() {
    final b = y.monthBeat;
    if (b == null) return null;
    return _Draft('beat', W.pink,
        l.wrapBeat(_cap(_month(b.month)), _month(b.month - 1)),
        (c) => duel(a: b.was, b: b.now, la: _n(b.was), lb: _n(b.now), cols: c),
        body: l.wrapBeatBody(_n(b.now), _n(b.was)));
  }
}

/// The plates on each side of a 20 kg (45 lb) bar, heaviest first.
List<double> platesFor(double kg, {bool imperial = false}) {
  var left = imperial ? (kg / .45359237 - 45) / 2 : (kg - 20) / 2;
  final out = <double>[];
  for (final p in imperial
      ? const [45.0, 35.0, 25.0, 10.0, 5.0, 2.5]
      : const [25.0, 20.0, 15.0, 10.0, 5.0, 2.5, 1.25]) {
    while (left >= p - .05 && out.length < 6) {
      out.add(p);
      left -= p;
    }
  }
  return out;
}

/// A scene before it has its ground, which depends on its neighbours.
class _Draft {
  final String id, headline, alone, body;
  final String? name;
  final Color ground;
  final Picture Function(List<Color> ramp) picture;
  final bool under, bleed;
  final Wipe wipe;
  final double seconds;
  final CountUp? count;
  final Moment? moment;
  const _Draft(this.id, this.ground, this.headline, this.picture,
      {this.name,
      this.alone = '',
      this.body = '',
      this.under = false,
      this.bleed = false,
      this.wipe = Wipe.across,
      this.seconds = 3,
      this.count,
      this.moment});

  WrapScene on(Color g) => WrapScene(
      headline: headline,
      name: name,
      alone: alone,
      body: body,
      ground: g,
      picture: picture(rampOn(g)),
      under: under,
      bleed: bleed,
      wipe: wipe,
      seconds: seconds,
      count: count,
      moment: moment);
}
