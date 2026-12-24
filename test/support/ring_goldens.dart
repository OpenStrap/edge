import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'loading_tabs_repo.dart';
import 'ring_frame_grid.dart';
import 'ring_harness.dart';

class RingGolden {
  const RingGolden(
    this.file,
    this.setup, {
    this.duration = 1400,
    this.origins = const [0, 250],
    this.columns = 10,
  });
  final String file;
  final Future<RingCapture> Function(WidgetTester) setup;
  final int? duration;
  final List<int> origins;
  final int columns;

  Future<ui.Image> image(WidgetTester t, RingCapture capture) async =>
      duration == null
      ? (await t.runAsync(() => capture.boundary.toImage(pixelRatio: 1)))!
      : ringFrameImage(
          t,
          boundary: () => capture.boundary,
          duration: duration!,
          origins: origins,
          columns: columns,
          moments: capture.moments,
          label: capture.label,
          crop: capture.crop == null
              ? null
              : () => capture.crop!(capture.boundary),
          onFrame: capture.frame,
        );
}

class RingCapture {
  RingCapture(
    this.t,
    this.key, {
    this.frame,
    this.crop,
    this.after,
    this.moments,
    this.label,
  });
  final WidgetTester t;
  final String key;
  final Future<void> Function(int)? frame;
  final Rect Function(RenderRepaintBoundary)? crop;
  final Future<void> Function()? after;
  final List<int>? moments;
  final String Function(int)? label;
  RenderRepaintBoundary get boundary => t.renderObject(find.byKey(Key(key)));
}

final ringGoldens = [
  RingGolden('painters', (t) => _paint(t, _painters()), duration: null),
  RingGolden('overflow', (t) => _paint(t, _overflow()), duration: null),
  RingGolden('home-and-target-rest', _homeRest, duration: 0, columns: 4),
  RingGolden('callers-rest', _callerRest, duration: 0, columns: 4),
  for (final scale in [1.0, 1.5])
    RingGolden(
      'home-load-in-$scale',
      (t) => _homeRead(t, homeRingDay(), scale: scale, wait: 50),
      duration: 1300,
      origins: [0, 150, 400],
    ),
  for (final kind in ['grow', 'shrink', 'retarget', 'overflow-shrink'])
    RingGolden(
      'home-update-$kind',
      (t) => _homeUpdate(t, kind),
      duration: 1200,
      origins: [0, 200, 250],
    ),
  for (final day in [false, true])
    RingGolden(
      day ? 'home-day-change' : 'home-refresh',
      (t) => _homeHeld(t, day),
      duration: 1900,
      origins: [0, 600, 850],
    ),
  RingGolden(
    'sleep-stage-beats',
    (t) => _homeRead(
      t,
      homeRingDay(
        sleepMin: 400,
        stages: const SleepStageMin(deep: 80, rem: 100, light: 220, awake: 30),
      ),
    ),
    duration: 1500,
    origins: [0, 250, 360, 470, 580],
  ),
  RingGolden(
    'strain-target-draw',
    (t) => _homeRead(t, targetRingDay(6), target: true),
    duration: 1000,
    origins: [0, 250, 370, 600],
  ),
  RingGolden(
    'strain-target-retarget',
    (t) => _homeChange(
      t,
      targetRingDay(11),
      targetRingDay(13, target: {'value': 14, 'low': 12, 'high': 16}),
      target: true,
      retarget: (
        100,
        targetRingDay(10, target: {'value': 9, 'low': 8, 'high': 12}),
      ),
    ),
    duration: 1000,
    origins: [0, 100, 200],
  ),
  for (final staged in [false, true])
    RingGolden(
      'crossing-full-$staged',
      (t) => _homeCrossing(t, staged),
      duration: 1200,
      origins: [0, 16, 250],
    ),
  for (final at in [100, 400])
    RingGolden(
      'home-reduced-at-$at',
      (t) => _homeRead(t, homeRingDay(), reducedAt: at),
      duration: 1100,
      origins: [0, at, 250],
    ),
  for (final flow in ['load-in', 'update', 'refresh'])
    for (final place in RingPlace.values)
      RingGolden(
        '${place.name}-$flow',
        (t) => _callerMotion(t, place, flow),
        duration: 1900,
        origins: [
          0,
          flow == 'load-in' ? 50 : 600,
          flow == 'load-in' ? 300 : 850,
        ],
      ),
  for (final place in [RingPlace.homeSteps, RingPlace.recovery])
    RingGolden(
      '${place.name}-day-change',
      (t) => _callerMotion(t, place, 'day-change'),
      duration: 1800,
      origins: [0, 600, 850],
    ),
  RingGolden(
    'recovery-cached-day-change',
    (t) => _callerChange(
      t,
      RingPlace.recovery,
      ReadinessDetail(
        day: '2026-10-08',
        data: ReadinessData(day: '2026-10-08', readiness: callerMetric(82)),
      ),
      ReadinessDetail(
        day: '2026-10-09',
        data: ReadinessData(day: '2026-10-09', readiness: callerMetric(24)),
      ),
    ),
    duration: 1000,
    origins: [0],
  ),
  RingGolden(
    'steps-goal-change',
    (t) => _callerChange(
      t,
      RingPlace.detailSteps,
      MetricDetail('steps', data: stepsRingData(6400)),
      MetricDetail('steps', data: stepsRingData(6400, goal: 10000)),
    ),
    duration: 1100,
    origins: [0, 250],
  ),
  RingGolden(
    'home-sync',
    _sync,
    duration: 2600,
    origins: [0, 600, 800, 1000, 1200, 1400],
  ),
];

Future<void> _show(
  WidgetTester t,
  HomeData data, {
  bool target = false,
  bool reduced = false,
  double scale = 1,
  HomeRingSource? source,
}) => showHomeRings(
  t,
  data,
  source: source,
  reduced: reduced,
  textScale: scale,
  height: target ? 1600 : 800,
  theme: target ? Brightness.light : Brightness.dark,
  boundaryKey: Key(target ? 'target-pixels' : 'home-pixels'),
);

RingCapture _homeCapture(
  WidgetTester t, {
  bool target = false,
  Future<void> Function(int)? frame,
}) => RingCapture(t, target ? 'target-pixels' : 'home-pixels', frame: frame);

Future<RingCapture> _homeRead(
  WidgetTester t,
  HomeData day, {
  bool target = false,
  double scale = 1,
  int wait = 300,
  int? reducedAt,
}) async {
  final source = HomeRingSource(dayId: target ? '2026-10-04' : '2026-10-09');
  addTearDown(source.dispose);
  await _show(t, day, target: target, scale: scale, source: source);
  await t.pump(Duration(milliseconds: wait));
  source.publish(day);
  await t.pump();
  return _homeCapture(
    t,
    target: target,
    frame: (ms) async {
      if (ms == reducedAt) {
        await _show(t, day, target: target, source: source, reduced: true);
      }
    },
  );
}

Future<RingCapture> _homeChange(
  WidgetTester t,
  HomeData old,
  HomeData next, {
  bool target = false,
  (int, HomeData)? retarget,
}) async {
  await _show(t, old, target: target);
  await t.pumpAndSettle();
  await _show(t, next, target: target);
  return _homeCapture(
    t,
    target: target,
    frame: (ms) async {
      if (retarget != null && ms == retarget.$1) {
        await _show(t, retarget.$2, target: target);
      }
    },
  );
}

Future<RingCapture> _homeUpdate(WidgetTester t, String kind) {
  final overflow = kind == 'overflow-shrink';
  final old = overflow
      ? homeRingDay(
          sleepMin: 540,
          sleepNeedMin: 360,
          stages: const SleepStageMin(
            deep: 120,
            rem: 180,
            light: 240,
            awake: 60,
          ),
        )
      : homeRingDay();
  final next = overflow
      ? homeRingDay(
          sleepMin: 288,
          sleepNeedMin: 360,
          stages: const SleepStageMin(deep: 64, rem: 96, light: 128, awake: 32),
        )
      : homeRingDay(
          strain: kind == 'shrink' ? 3 : 14,
          recovery: 24,
          sleepMin: kind == 'shrink' ? 300 : 480,
        );
  return _homeChange(
    t,
    old,
    next,
    retarget: kind == 'retarget'
        ? (200, homeRingDay(strain: 18, recovery: 72, sleepMin: 400))
        : null,
  );
}

Future<RingCapture> _homeHeld(WidgetTester t, bool dayChange) async {
  final source = HomeRingSource()..publish(homeRingDay());
  addTearDown(source.dispose);
  await _show(t, homeRingDay(), source: source);
  await t.pumpAndSettle();
  final day = dayChange ? '2026-10-10' : '2026-10-09';
  source.publish(null, dayId: day);
  await t.pump();
  return _homeCapture(
    t,
    frame: (ms) async {
      if (ms == 600) {
        source.publish(
          homeRingDay(dayId: day, strain: 12, recovery: 24, sleepMin: 420),
        );
        await t.pump();
      }
    },
  );
}

Future<RingCapture> _homeCrossing(WidgetTester t, bool staged) {
  final stages = staged
      ? const SleepStageMin(deep: 90, rem: 180, light: 450, awake: 80)
      : null;
  return _homeChange(
    t,
    homeRingDay(sleepMin: 470, stages: stages),
    homeRingDay(sleepMin: 720, stages: stages),
  );
}

RingCapture _callerCapture(
  WidgetTester t,
  RingPlace place, {
  Future<void> Function(int)? frame,
}) => RingCapture(
  t,
  'other-ring-pixels',
  crop: (boundary) => ringCallerCrop(t, place, boundary),
  frame: frame,
);

Future<RingCapture> _callerMotion(
  WidgetTester t,
  RingPlace place,
  String flow,
) async {
  final repo = RingCallerRepo();
  if (flow == 'load-in') repo.gate = Completer<void>();
  final app = ringCallerApp(repo);
  addTearDown(app.dispose);
  await mountRingCaller(t, liveRingCaller(place), app: app);
  Future<void>? read;
  if (flow != 'load-in') {
    await t.pumpAndSettle();
    repo.steps = flow == 'day-change' ? 4800 : 11200;
    repo.recovery = 24;
    if (flow != 'update') repo.gate = Completer<void>();
    if (flow == 'day-change') {
      if (place == RingPlace.homeSteps) {
        homeCallerModel(t).showDay(ringCallerYesterday());
      } else {
        final dynamic state = t.state(find.byType(ReadinessDetail));
        state.showDay(ringCallerYesterday());
      }
    } else {
      read = reloadRingCaller(
        t,
        place,
        flow == 'refresh' ? LoadCause.pullToRefresh : LoadCause.background,
      );
    }
    await t.pump();
    if (flow == 'update') await read;
  }
  final arrival = flow == 'load-in' ? 50 : 600;
  return _callerCapture(
    t,
    place,
    frame: (ms) async {
      if (flow != 'update' && ms == arrival) {
        repo.gate!.complete();
        await t.pump();
        if (read != null) await read;
        await t.pump();
      }
    },
  );
}

Future<RingCapture> _callerChange(
  WidgetTester t,
  RingPlace place,
  Widget old,
  Widget next,
) async {
  await mountRingCaller(t, old);
  await t.pumpAndSettle();
  await mountRingCaller(t, next);
  return _callerCapture(t, place);
}

Future<RingCapture> _sync(WidgetTester t) async {
  final repo = LoadingTabsRepo();
  final app = await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
  await t.pumpAndSettle();
  final model = homeCallerModel(t);
  final first = Completer<void>(), second = Completer<void>();
  final sync = model.whileSyncing(() => first.future);
  Future<void>? overlap;
  final gate = repo.hold('today');
  Completer<Map<String, dynamic>>? lastRead;
  app.bumpInsights();
  await t.pump();
  return RingCapture(
    t,
    'loading-tab-capture',
    crop: (boundary) {
      final box = t.renderObject<RenderBox>(find.byType(RingTrio));
      return box.localToGlobal(Offset.zero, ancestor: boundary) & box.size;
    },
    frame: (ms) async {
      if (ms == 600) {
        gate.complete(repo.today(86));
        await t.pump();
        await t.pump();
      }
      if (ms == 800) overlap = model.whileSyncing(() => second.future);
      if (ms == 1000) {
        lastRead = repo.hold('today');
        app.bumpInsights();
        await t.pump();
        first.complete();
        await sync;
        await t.pump();
      }
      if (ms == 1200) {
        second.complete();
        await overlap;
        await t.pump();
      }
      if (ms == 1400) {
        lastRead!.complete(repo.today(52));
        await t.pump();
        await t.pump();
      }
    },
    after: () async {
      if (!first.isCompleted) first.complete();
      if (!second.isCompleted) second.complete();
      await sync;
      await overlap;
    },
  );
}

Future<RingCapture> _homeRest(WidgetTester t) async {
  final cases = [
    for (final theme in Brightness.values)
      for (final kind in [
        'under',
        'inside',
        'over',
        'no-plan',
        'no-strain',
        'settled',
        'absent',
        'reduced',
      ])
        (theme, kind),
  ];
  return RingCapture(
    t,
    'home-pixels',
    moments: List.generate(cases.length, (i) => i),
    label: (i) => '${cases[i].$1.name}: ${cases[i].$2}',
    frame: (i) async {
      final (theme, kind) = cases[i];
      final data = switch (kind) {
        'under' => targetRingDay(6),
        'inside' => targetRingDay(11),
        'over' => targetRingDay(18),
        'no-plan' => targetRingDay(11, target: null),
        'no-strain' => targetRingDay(null),
        'absent' => HomeData(dayId: '2026-10-09'),
        _ => homeRingDay(sleepMin: 720),
      };
      await showHomeRings(t, data, theme: theme, reduced: kind == 'reduced');
      await t.pumpAndSettle();
    },
  );
}

Future<RingCapture> _callerRest(WidgetTester t) async {
  final cases = [
    for (final place in RingPlace.values)
      for (final kind in [
        'pending',
        'absent',
        'low',
        'high',
        'near-full',
        'excess',
      ])
        (place, kind),
  ];
  RingCallerRepo? pending;
  var place = RingPlace.homeSteps;
  return RingCapture(
    t,
    'other-ring-pixels',
    moments: List.generate(cases.length, (i) => i),
    label: (i) => '${cases[i].$1.name}: ${cases[i].$2}',
    crop: (boundary) => ringCallerCrop(t, place, boundary),
    frame: (i) async {
      pending?.gate?.complete();
      pending = null;
      final current = cases[i];
      place = current.$1;
      final kind = current.$2;
      await t.pumpWidget(const SizedBox());
      if (kind == 'pending') {
        final repo = RingCallerRepo()..gate = Completer<void>();
        pending = repo;
        final app = ringCallerApp(repo);
        addTearDown(app.dispose);
        await mountRingCaller(t, liveRingCaller(place), app: app);
        await t.pump(const Duration(milliseconds: 550));
      } else {
        final value = switch (kind) {
          'absent' => null,
          'low' => 24.0,
          'high' => 72.0,
          'near-full' => 99.0,
          _ => 150.0,
        };
        await mountRingCaller(
          t,
          ringCallerScreen(
            place,
            place == RingPlace.recovery
                ? value
                : value == null
                ? null
                : value * 80,
          ),
        );
        await t.pumpAndSettle();
      }
    },
    after: () async {
      pending?.gate?.complete();
    },
  );
}

const _blue = Color(0xFF0000FF), _red = Color(0xFFFF0000);
const _green = Color(0xFF00FF00), _grey = Color(0xFF808080);
const _track = Color(0xFF333333), _card = Colors.black;

Future<RingCapture> _paint(WidgetTester t, List<Widget> cells) async {
  await mountRingSurface(
    t,
    ColoredBox(
      color: _card,
      child: Align(
        alignment: Alignment.topLeft,
        child: Wrap(children: cells),
      ),
    ),
    width: 864,
    height: ((cells.length + 3) ~/ 4) * 236.0,
    pixelRatio: 1,
    scroll: false,
    boundaryKey: const Key('sheet'),
  );
  return RingCapture(t, 'sheet');
}

Widget _cell(
  String label,
  CustomPainter painter, {
  double side = 200,
  Color background = _card,
}) => SizedBox(
  width: 216,
  height: 236,
  child: ColoredBox(
    color: background,
    child: Column(
      children: [
        SizedBox(
          height: 30,
          child: Center(
            child: Text(
              label,
              style: const TextStyle(
                inherit: false,
                decoration: TextDecoration.none,
                fontFamily: 'Manrope',
                color: Colors.white,
                fontSize: 11,
              ),
            ),
          ),
        ),
        SizedBox.square(
          dimension: 200,
          child: Center(
            child: SizedBox.square(
              dimension: side,
              child: CustomPaint(painter: painter),
            ),
          ),
        ),
      ],
    ),
  ),
);

Ring _solid(
  double value, {
  double stroke = 20,
  Color color = _blue,
  double t = 1,
}) => Ring(
  value,
  color,
  _track,
  stroke: stroke,
  solid: true,
  t: t,
  background: _card,
);
StageRing _staged(
  List<RingArc> arcs, {
  double t = 1,
  double opacity = 1,
  Color track = _track,
  Color background = _card,
}) => StageRing(
  arcs,
  track,
  stroke: 20,
  t: t,
  opacity: opacity,
  background: background,
);

const _stageArcs = [
  [RingArc(_blue, .3), RingArc(_red, .2), RingArc(_green, .1)],
  [RingArc(_blue, .5), RingArc(_red, .5)],
  [RingArc(_blue, .8), RingArc(_red, .4)],
  [
    RingArc(_blue, .2),
    RingArc(_red, .3),
    RingArc(_green, .85),
    RingArc(_grey, .15),
  ],
  [
    RingArc(_blue, .55),
    RingArc(_red, .66),
    RingArc(_green, .77),
    RingArc(_grey, .22),
  ],
];

List<Widget> _painters() => [
  for (final value in [
    .0,
    .3,
    .66,
    .8,
    .9,
    .97,
    .99,
    1.0,
    1.0001,
    1.01,
    1.3,
    1.5,
    2.0,
    3.0,
    5.0,
    10.0,
  ])
    _cell('solid $value', _solid(value)),
  for (final value in [.66, 1.0])
    for (final background in <Color?>[const Color(0xFFFF00FF), null])
      _cell(
        'gradient $value / ${background == null ? 'alpha' : 'card'}',
        Ring(
          value,
          const Color(0xFF00AA00),
          Colors.transparent,
          stroke: 20,
          background: background,
        ),
        background: const Color(0xFFFF00FF),
      ),
  for (final arcs in _stageArcs)
    _cell('stages ${arcs.map((a) => a.fraction).join(' / ')}', _staged(arcs)),
  _cell('half drawn measured', _solid(.8, t: .5)),
  _cell('half drawn stages', _staged(_stageArcs.first, t: .5)),
  _cell(
    'half dimmed stages',
    _staged(
      const [RingArc(_blue, .3), RingArc(_red, .3)],
      track: const Color(0xFF20C040),
      opacity: .5,
      background: const Color(0xFF102030),
    ),
    background: const Color(0xFF102030),
  ),
  _cell(
    'translucent stage joins',
    _staged([
      RingArc(_blue.withValues(alpha: .5), .3),
      RingArc(_red.withValues(alpha: .5), .3),
    ], track: Colors.transparent),
  ),
];

List<Widget> _overflow() => [
  for (final (side, stroke) in [
    (20.0, 3.0),
    (56.0, 5.0),
    (96.0, 7.0),
    (100.0, 10.0),
    (200.0, 20.0),
  ])
    for (final value in [.8, .9, .97, .99, 1.0, 1.0001, 1.01, 1.5])
      _cell('$side pt / $value', _solid(value, stroke: stroke), side: side),
  _cell('measured white / 150%', _solid(1.5, color: Colors.white)),
  _cell('stage shares / 150%', _staged(_stageArcs[3])),
  _cell('stage shares / 220%', _staged(_stageArcs[4])),
];
