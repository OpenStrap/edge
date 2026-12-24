import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';

HomeData homeRingDay({
  num? strain = 9,
  num recovery = 82,
  num sleepMin = 442,
  num? sleepNeedMin,
  SleepStageMin? stages = const SleepStageMin(
    deep: 70,
    rem: 95,
    light: 277,
    awake: 30,
  ),
  String dayId = '2026-10-09',
  bool scored = true,
}) => HomeData(
  dayId: dayId,
  readiness: scored
      ? Metric(value: recovery, confidence: .8, tier: MetricTier.high)
      : Metric.empty,
  strain: Metric(value: strain, confidence: .6, tier: MetricTier.estimate),
  sleepMin: Metric(
    value: sleepMin,
    unit: 'min',
    confidence: .8,
    tier: MetricTier.estimate,
  ),
  sleepNeedMin: sleepNeedMin == null
      ? Metric.empty
      : Metric(value: sleepNeedMin, confidence: .8, tier: MetricTier.estimate),
  sleepStages: stages,
);

/// Home's load model, as the rings see it: every ring is read, or being read
/// again because the wearer pulled to refresh.
class HomeRingSource extends ChangeNotifier implements SectionSource {
  HomeData? _d;
  LoadCause cause = LoadCause.pullToRefresh;
  String _dayId;
  HomeRingSource({String dayId = '2026-10-09'}) : _dayId = dayId;
  HomeRingSource.target() : this(dayId: '2026-10-04');
  void publish(HomeData? d, {String? dayId, String? identity}) {
    _dayId = identity ?? dayId ?? d?.dayId ?? _dayId;
    _d = d;
    notifyListeners();
  }

  @override
  SectionState<Object?>? section(Object key) {
    if (key is! HomeRingKind) return null;
    final about = About.day(key.name, _dayId);
    return switch (_d) {
      final d? => SectionValue(about, cause, d),
      null => SectionUnread(about, cause),
    };
  }
}

Future<void> mountRingSurface(
  WidgetTester t,
  Widget child, {
  double width = 390,
  double height = 800,
  double pixelRatio = 3,
  double textScale = 1,
  bool reduced = false,
  bool scroll = true,
  Brightness theme = Brightness.dark,
  Key boundaryKey = const Key('home-pixels'),
  AppState? app,
}) async {
  t.view.physicalSize = Size(width * pixelRatio, height * pixelRatio);
  t.view.devicePixelRatio = pixelRatio;
  addTearDown(t.view.reset);
  Widget body = RepaintBoundary(key: boundaryKey, child: child);
  if (scroll) body = SingleChildScrollView(child: body);
  body = Scaffold(body: body);
  if (app != null) {
    body = ChangeNotifierProvider<AppState>.value(value: app, child: body);
  }
  await t.pumpWidget(
    MaterialApp(
      theme: buildTheme(theme),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: MediaQuery(
        data: MediaQueryData(
          size: Size(width, height),
          disableAnimations: reduced,
          textScaler: TextScaler.linear(textScale),
        ),
        child: body,
      ),
    ),
  );
}

Future<void> showHomeRings(
  WidgetTester t,
  HomeData d, {
  bool reduced = false,
  bool noScores = false,
  double textScale = 1,
  HomeRingSource? source,
  double height = 800,
  double pixelRatio = 3,
  Brightness theme = Brightness.dark,
  bool settle = false,
  bool scroll = true,
  Key boundaryKey = const Key('home-pixels'),
}) async {
  await mountRingSurface(
    t,
    source == null
        ? RingTrio(d: d, noScores: noScores)
        : ShownScope(
            source: source,
            builder: (_) => RingTrio(d: d),
          ),
    height: height,
    pixelRatio: pixelRatio,
    theme: theme,
    reduced: reduced,
    textScale: textScale,
    scroll: scroll,
    boundaryKey: boundaryKey,
  );
  if (settle) await t.pumpAndSettle();
}

/// The sweep each ring draws, in tree order: recovery, strain, sleep.
List<double> homeRingSweeps(WidgetTester t) => [
  for (final e in find.byType(CustomPaint).evaluate())
    switch ((e.widget as CustomPaint).painter) {
      final Ring p => p.v * p.t.clamp(0.0, 1.0),
      final StageRing p =>
        p.arcs.fold<double>(0, (s, a) => s + a.fraction) * p.t.clamp(0.0, 1.0),
      _ => null,
    },
].whereType<double>().toList();

Matcher nearHomeRingSweeps(List<double> v) => pairwiseCompare(
  v,
  (double a, double b) => (a - b).abs() < 1e-9,
  'within 1e-9',
);

enum RingPlace { homeSteps, detailSteps, recovery }

Metric ringMetric(num value, {double confidence = .8}) =>
    Metric(value: value, confidence: confidence, tier: MetricTier.high);

Metric callerMetric(num value) => ringMetric(value, confidence: .9);
HomeData callerHomeData(num? steps) => HomeData(
  dayId: todayLabel(),
  steps: steps == null ? Metric.empty : callerMetric(steps),
  stepGoal: 8000,
  strain: callerMetric(9),
  readiness: callerMetric(82),
);
MetricData stepsRingData(num? steps, {int goal = 8000}) => MetricData(
  daysAvailable: 10,
  stepGoal: goal,
  series: steps == null
      ? const []
      : [
          (
            t: DateTime.now().millisecondsSinceEpoch ~/ 1000,
            v: steps.toDouble(),
          ),
        ],
);
Widget ringCallerScreen(RingPlace place, num? value) => switch (place) {
  RingPlace.homeSteps => HomeScreen(
    data: callerHomeData(value),
    hour: 12,
    workoutLive: false,
  ),
  RingPlace.detailSteps => MetricDetail('steps', data: stepsRingData(value)),
  RingPlace.recovery => ReadinessDetail(
    data: ReadinessData(
      day: todayLabel(),
      readiness: value == null ? Metric.empty : callerMetric(value),
    ),
  ),
};

Future<void> mountRingCaller(
  WidgetTester t,
  Widget screen, {
  bool reduced = false,
  double height = 2400,
  AppState? app,
}) => mountRingSurface(
  t,
  screen,
  height: height,
  pixelRatio: 1,
  scroll: false,
  reduced: reduced,
  app: app,
  boundaryKey: const Key('other-ring-pixels'),
);

double ringCallerSize(RingPlace place) => switch (place) {
  RingPlace.homeSteps => 20,
  RingPlace.detailSteps => 56,
  RingPlace.recovery => 150,
};
Element ringCallerElement(RingPlace place) {
  final candidates = find
      .byType(CustomPaint)
      .evaluate()
      .where(
        (e) =>
            (e.widget as CustomPaint).painter is Ring &&
            ((e.renderObject! as RenderBox).size.width - ringCallerSize(place))
                    .abs() <
                .001,
      )
      .toList();
  expect(
    candidates,
    hasLength(1),
    reason:
        'the shipped ${place.name} ring must be mounted at ${ringCallerSize(place)} points',
  );
  return candidates.single;
}

Ring callerRing(RingPlace place) =>
    (ringCallerElement(place).widget as CustomPaint).painter! as Ring;
double callerSweep(RingPlace place) {
  final p = callerRing(place);
  return p.v * p.t.clamp(0.0, 1.0);
}

typedef CallerRaster = RingRaster;
Future<CallerRaster> paintCallerRing(
  WidgetTester t,
  RingPlace place, {
  Color? backdrop,
}) async {
  final element = ringCallerElement(place),
      size = (ringCallerElement(place).renderObject! as RenderBox).size;
  return paintRing(
    t,
    callerRing(place),
    size,
    background: backdrop ?? P.of(element).card,
  );
}

Color callerPixel(CallerRaster r, Offset p) => r.at(p);

Color callerLapPixel(CallerRaster r, double lap, double stroke) =>
    r.lap(lap, stroke);

class RingCallerRepo extends LocalRepository {
  num? steps = 6400;
  num recovery = 82;
  bool vitals = false, stateLine = false, fail = false;
  Completer<void>? gate;
  int reads = 0;
  Future<void> _read() async {
    reads++;
    if (fail) throw StateError('Stored reading unavailable');
    await gate?.future;
  }

  Map<String, dynamic> _metric(num value) => {
    'value': value,
    'confidence': .9,
    'tier': 'HIGH',
  };
  @override
  Future<Map<String, dynamic>> getToday() async {
    await _read();
    return {
      'status': {
        'today_day': todayLabel(),
        'overnight_day': todayLabel(),
        'overnight_state': stateLine ? 'building' : 'ready',
        if (stateLine) 'recovery_state': 'provisional',
      },
      'daily': {
        'steps': steps == null ? null : _metric(steps!),
        'strain': _metric(9),
        'readiness': _metric(recovery),
        if (stateLine) 'readiness_provisional': _metric(recovery),
        if (vitals) 'resting_hr': _metric(54),
      },
      if (vitals) 'hrv': {'rmssd': 60},
      'step_goal': 8000,
    };
  }

  @override
  Future<Map<String, dynamic>> getChart(
    String metric, {
    int? from,
    int? to,
    Set<String> signals = const {},
  }) async {
    await _read();
    return {
      'points': metric == 'steps' && steps == null
          ? []
          : [
              {
                't': DateTime.now().millisecondsSinceEpoch ~/ 1000,
                'v': metric == 'steps' ? steps : recovery,
              },
            ],
    };
  }

  @override
  Future<Map<String, dynamic>> getDayOverview(String day) async {
    await _read();
    return {'readiness': _metric(recovery)};
  }

  @override
  Future<Map<String, dynamic>> getDayStrain(String day) async {
    await _read();
    return {
      'strain': _metric(9),
      'steps': steps == null ? null : _metric(steps!),
    };
  }

  @override
  Future<Map<String, dynamic>> getDaySleepV2(String day) async => {};
  @override
  Future<Map<String, dynamic>> getDayLungs(String day) async => {};
  @override
  Future<Map<String, dynamic>> getProfile() async => {'step_goal': 8000};
  @override
  Future<Map<String, dynamic>> getInsights() async => {};
  @override
  Future<Map<String, dynamic>> getDayHeart(String day) async => vitals
      ? {
          'baselines': {
            'resting_hr': {'baseline': 54, 'spread': 2, 'n_valid': 20},
            'hrv': {'baseline': 60, 'spread': 6, 'n_valid': 20},
          },
        }
      : {};
  @override
  Future<List<String>> availableDays() async => [
    todayLabel(),
    ringCallerYesterday(),
  ];
  @override
  Future<int> pendingActivityCount() async => 0;
  @override
  Future<Map<String, dynamic>> getJournalInsights({
    String range = '90d',
  }) async => {};
}

AppState ringCallerApp(RingCallerRepo repo) {
  final app = AppState.forTesting();
  app.repo = repo;
  return app;
}

HomeLoad homeCallerModel(WidgetTester t) => t
    .widgetList<ShownScope>(find.byType(ShownScope))
    .map((w) => w.source)
    .whereType<HomeLoad>()
    .single;

String ringCallerYesterday() {
  final n = DateTime.now();
  return dayLabelOf(DateTime(n.year, n.month, n.day - 1));
}

Widget liveRingCaller(RingPlace p) => switch (p) {
  RingPlace.homeSteps => const HomeScreen(hour: 12, workoutLive: false),
  RingPlace.detailSteps => const MetricDetail('steps'),
  RingPlace.recovery => const ReadinessDetail(),
};
Future<void> reloadRingCaller(
  WidgetTester t,
  RingPlace place,
  LoadCause cause,
) async {
  if (place == RingPlace.homeSteps) {
    await homeCallerModel(t).refresh(cause);
    return;
  }
  final dynamic state = t.state(
    place == RingPlace.recovery
        ? find.byType(ReadinessDetail)
        : find.byType(MetricDetail),
  );
  await state.load(cause);
}

Rect ringCallerCrop(WidgetTester t, RingPlace place, RenderObject boundary) {
  if (place == RingPlace.homeSteps) {
    final box = t.renderObject<RenderBox>(
      find.byWidgetPredicate((w) => w is SignalCard && w.label == 'Steps'),
    );
    return box.localToGlobal(Offset.zero, ancestor: boundary) & box.size;
  }
  final exists = find
      .byType(CustomPaint)
      .evaluate()
      .any(
        (e) =>
            (e.widget as CustomPaint).painter is Ring &&
            ((e.renderObject! as RenderBox).size.width - ringCallerSize(place))
                    .abs() <
                .001,
      );
  // An absent detail reading can replace the dial with its empty-state panel.
  if (!exists) {
    final status = find.byType(StatusCard);
    if (status.evaluate().isNotEmpty) {
      final box = t.renderObject<RenderBox>(status.first);
      final origin = box.localToGlobal(Offset.zero, ancestor: boundary);
      return Rect.fromLTWH(0, origin.dy - 4, 390, box.size.height + 8);
    }
    return const Rect.fromLTWH(0, 100, 390, 260);
  }
  final box = ringCallerElement(place).renderObject! as RenderBox;
  final p = box.localToGlobal(Offset.zero, ancestor: boundary);
  return Rect.fromLTWH(
    0,
    // Recovery's navigation subtitle names the current calendar date.
    // The golden covers its ring and reading, independently of that date.
    (p.dy - (place == RingPlace.recovery ? 4 : 60)).clamp(0.0, double.infinity),
    390,
    (box.size.height + (place == RingPlace.recovery ? 64 : 100)).clamp(
      160.0,
      double.infinity,
    ),
  );
}

const defaultRingTarget = {'value': 12.0, 'low': 10.0, 'high': 14.0};

HomeData targetRingDay(
  double? strain, {
  Map<String, dynamic>? target = defaultRingTarget,
  String? note,
  String dayId = '2026-10-04',
}) => HomeData(
  dayId: dayId,
  readiness: ringMetric(68),
  strain: strain == null ? Metric(note: note) : ringMetric(strain),
  sleepMin: ringMetric(412),
  sleepNeedMin: ringMetric(486),
  strainTarget: target,
);

Future<void> showTargetRings(
  WidgetTester t,
  HomeData d, {
  double textScale = 1,
  Brightness theme = Brightness.light,
  bool noScores = false,
  bool settle = true,
  bool reduced = false,
  HomeRingSource? source,
}) => showHomeRings(
  t,
  d,
  textScale: textScale,
  theme: theme,
  noScores: noScores,
  settle: settle,
  reduced: reduced,
  source: source,
  height: 1600,
  boundaryKey: const Key('target-pixels'),
);

/// Records every canvas call, in order.
class RingRecordingCanvas implements Canvas {
  final calls = <Invocation>[];
  @override
  dynamic noSuchMethod(Invocation i) => calls.add(i);
}

/// One ring as drawn: its painter's calls at its laid-out size.
class DrawnRing {
  final List<Invocation> calls;
  final Size size;
  DrawnRing(this.calls, this.size);

  Offset get centre => size.center(Offset.zero);

  Iterable<Invocation> named(Symbol m) => calls.where((c) => c.memberName == m);

  // A Paint keeps its colour as 32-bit floats, so compare 8-bit channels.
  static bool _is(Paint p, Color c) => p.color.toARGB32() == c.toARGB32();

  Iterable<Invocation> lines(Color c) =>
      named(#drawLine).where((i) => _is(i.positionalArguments[2] as Paint, c));

  Iterable<Invocation> arcs(Color c) =>
      named(#drawArc).where((i) => _is(i.positionalArguments[4] as Paint, c));
}

/// Every ring on the card, in tree order: recovery, strain, sleep. With
/// [scoreRingsOnly], only the [Ring]s: the dashed calibrating rings of Vitals
/// only draw their own beads.
List<DrawnRing> drawnHomeRings(WidgetTester t, {bool scoreRingsOnly = false}) =>
    [
      for (final e in find.byType(CustomPaint).evaluate())
        if ((e.widget as CustomPaint).painter case final CustomPainter p
            when p is Ring ||
                (!scoreRingsOnly && (p is StageRing || p is DashedRing)))
          () {
            final canvas = RingRecordingCanvas();
            final size = (e.renderObject! as RenderBox).size;
            p.paint(canvas, size);
            return DrawnRing(canvas.calls, size);
          }(),
    ];

P targetPalette(WidgetTester t) => P.of(t.element(find.byType(RingTrio)));

/// Where [f] of a lap sits, as an angle from 12 o'clock, clockwise.
double ringAngle(double f) => -math.pi / 2 + 2 * math.pi * f;

double normalizedRingAngle(double a) =>
    (a % (2 * math.pi) + 2 * math.pi) % (2 * math.pi);

Element strainRingElement() => find
    .byType(CustomPaint)
    .evaluate()
    .where((e) => (e.widget as CustomPaint).painter is Ring)
    .elementAt(1);

Ring strainRingPainter() =>
    (strainRingElement().widget as CustomPaint).painter! as Ring;

Future<List<Color>> strainRingPixels(
  WidgetTester t,
  List<double> laps, {
  double radialOffset = 0,
}) {
  final boundary = t.renderObject<RenderRepaintBoundary>(
    find.byKey(const Key('target-pixels')),
  );
  final box = strainRingElement().renderObject! as RenderBox;
  final radius = box.size.shortestSide / 2 - strainRingPainter().stroke / 2;
  return ringBoundaryPixels(t, boundary, [
    for (final f in laps)
      box.localToGlobal(
        box.size.center(Offset.zero) +
            Offset(math.cos(ringAngle(f)), math.sin(ringAngle(f))) *
                (radius + radialOffset),
        ancestor: boundary,
      ),
  ]);
}

Invocation targetTick(WidgetTester t) {
  final lines = drawnHomeRings(t)[1].lines(targetPalette(t).ink).toList();
  expect(lines, hasLength(1), reason: 'a visible target tick is required');
  return lines.single;
}

double targetTickLap(WidgetTester t) {
  final args = targetTick(t).positionalArguments;
  return normalizedRingAngle(
        ((args[1] as Offset) - (args[0] as Offset)).direction + math.pi / 2,
      ) /
      (2 * math.pi);
}

Offset ringLapPoint(Size size, double stroke, double lap) =>
    size.center(Offset.zero) +
    Offset(math.sin(2 * math.pi * lap), -math.cos(2 * math.pi * lap)) *
        (size.shortestSide / 2 - stroke / 2);

class RingRaster {
  final List<int> bytes;
  final int width;
  final double ratio;
  final Size size;
  final Offset origin;
  RingRaster(
    this.bytes,
    this.width,
    this.ratio,
    this.size, {
    this.origin = Offset.zero,
  });
  Color at(Offset p) {
    final i =
        (((p.dy + origin.dy) * ratio).floor() * width +
            ((p.dx + origin.dx) * ratio).floor()) *
        4;
    return Color.fromARGB(bytes[i + 3], bytes[i], bytes[i + 1], bytes[i + 2]);
  }

  Color lap(double lap, double stroke) => at(ringLapPoint(size, stroke, lap));
}

Future<RingRaster> rasterRing(
  CustomPainter painter,
  Size size, {
  double ratio = 4,
  Color? background,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..scale(ratio);
  if (background != null) {
    canvas.drawRect(Offset.zero & size, Paint()..color = background);
  }
  painter.paint(canvas, size);
  final picture = recorder.endRecording();
  final image = await picture.toImage(
    (size.width * ratio).ceil(),
    (size.height * ratio).ceil(),
  );
  final result = await _ringImage(image, ratio, size);
  picture.dispose();
  return result;
}

Future<RingRaster> _ringImage(ui.Image image, double ratio, Size size) async {
  final bytes = (await image.toByteData(
    format: ui.ImageByteFormat.rawRgba,
  ))!.buffer.asUint8List();
  final result = RingRaster(bytes, image.width, ratio, size);
  image.dispose();
  return result;
}

Future<RingRaster> rasterRingBoundary(
  WidgetTester t,
  RenderRepaintBoundary boundary, {
  double ratio = 4,
}) async => (await t.runAsync(() async {
  final image = await boundary.toImage(pixelRatio: ratio);
  return _ringImage(image, ratio, boundary.size);
}))!;

Future<List<Color>> ringBoundaryPixels(
  WidgetTester t,
  RenderRepaintBoundary boundary,
  List<Offset> points, {
  double ratio = 4,
}) async {
  final image = await rasterRingBoundary(t, boundary, ratio: ratio);
  return [for (final p in points) image.at(p)];
}

List<int> ringChannels(Color color) => [
  for (final shift in [24, 16, 8, 0]) color.toARGB32() >> shift & 255,
];
void expectRingColor(
  Color actual,
  Color expected,
  String reason, {
  int tolerance = 1,
}) => expect(
  ringChannels(actual),
  pairwiseCompare(
    ringChannels(expected),
    (int a, int b) => (a - b).abs() <= tolerance,
    'within one channel',
  ),
  reason: reason,
);

Future<ByteData> rasterRingBytes(CustomPainter p, int px) async =>
    Uint8List.fromList(
      (await rasterRing(p, Size.square(px.toDouble()), ratio: 1)).bytes,
    ).buffer.asByteData();

Future<RingRaster> paintRing(
  WidgetTester t,
  CustomPainter painter,
  Size size, {
  Color background = Colors.black,
}) async => (await t.runAsync(
  () => rasterRing(painter, size, background: background),
))!;
