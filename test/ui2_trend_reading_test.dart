// The shared trend reading on the screens that use it: the verdict header,
// the usual-range band and its abstention, press-and-hold on a card, recovery
// bars in their ring colour, and the overnight chart's cursor linked to the
// stage chart.

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/semantics.dart' show SemanticsNode;
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

import 'support/bundled_fonts.dart';

int _noon(int daysAgo) {
  final n = DateTime.now();
  return DateTime(n.year, n.month, n.day - daysAgo, 12).millisecondsSinceEpoch ~/
      1000;
}

Future<void> _host(WidgetTester t, Widget w,
    {double height = 900, bool screen = false}) async {
  t.view.physicalSize = Size(390 * 3, height * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    home: screen ? w : Scaffold(body: SingleChildScrollView(child: w)),
  ));
  await t.pumpAndSettle();
}

void main() {
  test('a difference that rounds to nothing carries no sign', () {
    expect(signed(-0.3, '0'), '0');
    expect(signed(0.04, '0.0'), '0.0');
    expect(signed(-3, '3'), '−3');
    expect(signed(0.5, '0.5'), '+0.5');
    expect(signed(10, '10'), '+10');
  });

  group('TrendCard with a usual range', () {
    Widget card() => TrendCard(
          'Resting heart rate',
          '58',
          'bpm',
          '',
          'as of today',
          const [55, 54, 56, 55, 58],
          C.red,
          band: const UsualRange(53, 57),
          latest: 58,
          higherBetter: false,
          format: (v) => v.round().toString(),
          dayOf: (i) => 'Day $i',
        );

    testWidgets('says the word, the arrow and the difference from usual',
        (t) async {
      final handle = t.ensureSemantics();
      await _host(t, card());
      expect(find.text('Above usual'), findsOneWidget);
      expect(find.text('· +3 bpm from your usual 55 bpm'), findsOneWidget);
      final label = t.getSemantics(find.byType(TrendCard)).label;
      expect(label, contains('Above usual, +3 bpm from your usual 55 bpm'));
      handle.dispose();
    });

    testWidgets('press and hold reads the day under the finger, and lets go',
        (t) async {
      await _host(t, card());
      final plot = find.byType(Scrubber);
      final g = await t.startGesture(t.getBottomRight(plot) - const Offset(2, 2));
      await t.pump(const Duration(milliseconds: 600));
      expect(find.text('Day 4 · 58 bpm'), findsOneWidget);
      await g.up();
      await t.pump();
      expect(find.text('as of today'), findsOneWidget);
    });

    testWidgets('a tap is still the door, not a reading', (t) async {
      var opened = 0;
      await _host(
          t,
          TrendCard('HRV', '48', 'ms', '', '', const [50, 48], C.green,
              band: const UsualRange(45, 55),
              latest: 48,
              dayOf: (i) => 'Day $i',
              onTap: () => opened++));
      await t.tap(find.byType(Scrubber));
      await t.pumpAndSettle();
      expect(opened, 1);
      expect(find.textContaining('Day '), findsNothing);
    });
  });

  testWidgets('a chart frame draws and speaks the usual range', (t) async {
    final handle = t.ensureSemantics();
    const axis = AxisSpec(min: 40, max: 70, format: axisInt);
    await _host(
      t,
      const ChartFrame(
        title: 'Resting heart rate',
        unit: 'bpm',
        yAxis: axis,
        band: UsualRange(52, 58),
        series: [55, 56],
        child: SizedBox.expand(),
      ),
    );
    expect(find.byType(BandLayer), findsOneWidget);
    expect(t.getSemantics(find.byType(ChartFrame)).label,
        contains('Usual range 52–58'));
    handle.dispose();
  });

  group('Recovery history', () {
    ReadinessData data(List<double?> s) => ReadinessData(
          readiness: const Metric(
              value: 20, unit: '', confidence: .8, tier: MetricTier.estimate),
          series: s,
        );

    testWidgets('each bar takes its ring colour, and holding reads the day',
        (t) async {
      final s = <double?>[for (var i = 0; i < 20; i++) 50, 80, 20];
      await _host(t, ReadinessDetail(data: data(s)), height: 2400, screen: true);
      final bars = t
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((w) => w.painter)
          .whereType<Bars>()
          .single;
      final p = P.of(t.element(find.byType(ReadinessDetail)));
      expect(bars.colorOf!(20), p.on(C.red));
      expect(bars.colorOf!(80), p.on(C.green));
      expect(bars.colorOf!(30), p.on(C.orange));
      // Enough history: the Steady band is drawn, no abstain note.
      expect(find.byType(BandLayer), findsOneWidget);
      // Steady is green too, so the green key names it; the band has a
      // visible key of its own, not only a spoken one.
      expect(find.text('Good to go / Steady'), findsOneWidget);
      expect(find.text('Usual range 37–61'), findsOneWidget);

      final strip = find.byWidgetPredicate(
          (w) => w is Scrubber && w.label == 'Recovery');
      await t.tapAt(t.getBottomRight(strip) - const Offset(1, 1));
      await t.pumpAndSettle();
      // The panel under the chart replaced the pop-in line: the touched day
      // (the last bar is today) and its score and band.
      final panel = find.byKey(const ValueKey('chart-panel'));
      expect(find.descendant(of: panel, matching: find.text('SELECTED · Today')),
          findsOneWidget);
      expect(
          find.descendant(of: panel, matching: find.text('20 · Rest today')),
          findsOneWidget);
    });

    testWidgets('the reading is spoken once: by the panel at rest, by the '
        'slider while a day is selected', (t) async {
      final handle = t.ensureSemantics();
      final s = <double?>[for (var i = 0; i < 20; i++) 50, 80, 20];
      await _host(t, ReadinessDetail(data: data(s)), height: 2400, screen: true);
      int times(String what) {
        var n = 0;
        void walk(SemanticsNode x) {
          final d = x.getSemanticsData();
          for (final y in [d.label, d.value]) {
            n += what.allMatches(y).length;
          }
          x.visitChildren((c) {
            walk(c);
            return true;
          });
        }

        walk(t.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!);
        return n;
      }

      final latest = find.semantics.byLabel(RegExp(r'^LATEST'));
      expect(latest.evaluate().single.label,
          'LATEST · Today, Recovery 20 · Rest today');
      expect(times('20 · Rest today'), 1, reason: 'at rest: the panel only');
      final strip = find.byWidgetPredicate(
          (w) => w is Scrubber && w.label == 'Recovery');
      await t.tapAt(t.getBottomRight(strip) - const Offset(1, 1));
      await t.pumpAndSettle();
      expect(latest, findsNothing);
      expect(find.semantics.byLabel(RegExp(r'^SELECTED')), findsNothing);
      expect(times('20 · Rest today'), 1, reason: 'selected: the slider only');
      handle.dispose();
    });

    testWidgets('under two weeks there is no band, and one line says why',
        (t) async {
      await _host(t, ReadinessDetail(data: data(const [50, 55, 20])),
          height: 2400, screen: true);
      expect(find.byType(BandLayer), findsNothing);
      expect(find.text('Your usual range appears after 15 days. 3 so far.'),
          findsOneWidget);
    });
  });

  group('MetricDetail verdict', () {
    MetricData hrv({Map<String, dynamic>? baselines}) => MetricData(
          daysAvailable: 30,
          series: [
            for (var i = 20; i >= 1; i--) (t: _noon(i), v: 55.0),
            (t: _noon(0), v: 48.0),
          ],
          baselines: baselines,
        );

    Future<void> pump(WidgetTester t, MetricData d) async {
      t.view.physicalSize = const Size(390 * 3, 1600 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(body: MetricDetail('hrv', data: d)),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('HRV is judged against the pipeline baseline', (t) async {
      await pump(
          t,
          hrv(baselines: const {
            'hrv': {'baseline': 54, 'spread': 2, 'n_valid': 20},
          }));
      expect(find.text('Below usual'), findsOneWidget);
      expect(find.text('· −6 ms from your usual 54 ms'), findsOneWidget);
      await t.tap(find.text('30 days'));
      await t.pumpAndSettle();
      expect(find.byType(BandLayer), findsOneWidget);
    });

    testWidgets('Typical is the median, also for an even number of days',
        (t) async {
      await pump(
          t,
          MetricData(daysAvailable: 2, series: [
            (t: _noon(1), v: 52.0),
            (t: _noon(0), v: 60.0),
          ]));
      final typical =
          find.ancestor(of: find.text('Typical'), matching: find.byType(Column));
      expect(find.descendant(of: typical.first, matching: find.text('56')),
          findsOneWidget);
    });

    testWidgets('no pipeline baseline is no band, never one made up from the '
        'chart', (t) async {
      await pump(t, hrv());
      expect(find.text('Below usual'), findsNothing);
      await t.tap(find.text('30 days'));
      await t.pumpAndSettle();
      expect(find.byType(BandLayer), findsNothing);
    });
  });

  testWidgets('the overnight chart scrubs the same instant as the stages',
      (t) async {
    final onset = DateTime(2026, 5, 19, 23, 7).millisecondsSinceEpoch ~/ 1000;
    t.view.physicalSize = const Size(390 * 3, 5200 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: SleepDetail(
        data: SleepData(
          day: '2026-05-20',
          night: {
            'duration_min': 443,
            'in_bed_min': 486,
            'onset_ts': onset,
            'wake_ts': onset + 486 * 60,
            'hypnogram': [
              {'t': onset, 'stage': 'light'},
              {'t': onset + 3600, 'stage': 'deep'},
              {'t': onset + 486 * 60, 'stage': 'awake'},
            ],
          },
          timeline: {
            'hr': [
              for (var i = 0; i < 60; i++)
                {'t': onset + i * 480, 'v': 52 + (i % 11) - 5},
            ],
          },
        ),
      ),
    ));
    await t.pumpAndSettle();
    // The night's own numbers are on the card.
    expect(find.textContaining('Heart rate 47–57'), findsOneWidget);
    final stack = find.byWidgetPredicate(
        (w) => w is Scrubber && w.label == 'Through the night');
    expect(stack, findsOneWidget);
    await t.tapAt(t.getCenter(stack));
    await t.pumpAndSettle();
    final night = t
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((w) => w.painter)
        .whereType<NightStack>()
        .single;
    expect(night.selectedX, closeTo(.5, .02));
    // The hypnogram follows: its scrubber now has a value.
    final hyp = find.byWidgetPredicate(
        (w) => w is Scrubber && w.label == 'Hypnogram');
    expect(t.widget<Scrubber>(hyp).value, closeTo(.5, .02));
  });

  // Health › Trends, measured in the bundled type: the page's 16 pt margin
  // around the card's own 16 pt. The value, a Spacer and the change were three
  // flex peers of one row, so the value got a third of it and "8h 32m" read
  // "8h 3…" with the change's room empty beside it. Last in the file: the
  // loaded fonts stay loaded for the rest of the run.
  group('TrendCard prints its whole value', () {
    setUpAll(loadFonts);

    Future<void> pump(WidgetTester t, String value, String delta, double scale,
        {double width = 390, bool? good = true}) async {
      t.view.physicalSize = Size(width * 3, 900 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        builder: (c, child) => MediaQuery(
          data: MediaQuery.of(c)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: TrendCard('Time asleep', value, '', delta,
                'vs your 8h 10m need', const [460, 480, 512], C.blue,
                up: true, good: good),
          ),
        ),
      ));
      await t.pumpAndSettle();
    }

    void expectWhole(WidgetTester t, String value) {
      expect(t.takeException(), isNull, reason: 'no overflow');
      expect(
          t.renderObject<RenderParagraph>(find.text(value)).didExceedMaxLines,
          isFalse,
          reason: 'the value is cut');
    }

    void expectBelow(WidgetTester t, String delta, String value) => expect(
        t.getRect(find.text(delta)).top,
        greaterThanOrEqualTo(t.getRect(find.text(value)).bottom),
        reason: 'the change should be on its own line');

    for (final scale in [1.0, 1.3]) {
      for (final (value, delta) in [('8h 32m', '22m'), ('10h 59m', '1h 05m')]) {
        testWidgets('"$value" and "$delta" share a line at ${scale}x',
            (t) async {
          await pump(t, value, delta, scale);
          expectWhole(t, value);
          final v = t.getRect(find.text(value));
          final d = t.getRect(find.text(delta));
          expect(d.center.dy, inInclusiveRange(v.top, v.bottom),
              reason: 'the change left the line');
          expect(d.right, closeTo(390 - 2 * S.x4, 1),
              reason: 'the change is not at the end');
        });
      }

      testWidgets('a long change moves below and wraps at ${scale}x',
          (t) async {
        const long = 'more than your usual by 1h 05m, the most in 30 days';
        await pump(t, '8h 32m', long, scale);
        expectWhole(t, '8h 32m');
        expectBelow(t, long, '8h 32m');
      });
    }

    // German prints the longest time.
    testWidgets('the widest value keeps its line at 1.3x', (t) async {
      await pump(t, '10 Std. 59 Min.', '2 Std. 05 Min.', 1.3);
      expectWhole(t, '10 Std. 59 Min.');
      expectBelow(t, '2 Std. 05 Min.', '10 Std. 59 Min.');
    });

    testWidgets('wider than a 360 pt card, it is cut at the edge', (t) async {
      const value = '10 Std. 59 Min.';
      await pump(t, value, '2 Std. 05 Min.', 1.3, width: 360);
      expect(t.takeException(), isNull, reason: 'no overflow');
      expect(
          t.renderObject<RenderParagraph>(find.text(value)).didExceedMaxLines,
          isTrue,
          reason: 'the value should be cut, on one line');
      expect(t.getRect(find.text(value)).right, closeTo(360 - 2 * S.x4, 1),
          reason: 'the value is cut short of the card edge');
    });

    // Sleep prints no unit. The gap before the unit goes with it, so a value
    // that fits the card is whole, not cut 4 pt short.
    testWidgets('with no unit, a value that fits the card is whole',
        (t) async {
      const value = '10 Std. 59 Min.';
      await pump(t, value, '22m', 1.3);
      final need = t
          .renderObject<RenderParagraph>(find.text(value))
          .getMaxIntrinsicWidth(double.infinity);
      // The page's and the card's margins, and 2 pt to spare.
      await pump(t, value, '22m', 1.3, width: need + 4 * S.x4 + 2);
      expectWhole(t, value);
    });

    // With nothing to compare against there is no change, and no empty line
    // for it under a value as wide as the card.
    testWidgets('no change leaves no blank line', (t) async {
      Future<double> gap(String value) async {
        await pump(t, value, '', 1.3, width: 360, good: null);
        return t.getRect(find.text('vs your 8h 10m need')).top -
            t.getRect(find.text(value)).bottom;
      }

      expect(await gap('10 Std. 59 Min.'), closeTo(await gap('8h'), .5));
    });

    testWidgets('at 3.1x the large-text path still restacks', (t) async {
      await pump(t, '8h 32m', '22m', 3.1);
      expect(t.takeException(), isNull, reason: 'no overflow');
      // That path wraps the value rather than cut it.
      expect(t.widget<Text>(find.text('8h 32m')).maxLines, isNull);
      expectBelow(t, '22m', '8h 32m');
    });
  });
}
