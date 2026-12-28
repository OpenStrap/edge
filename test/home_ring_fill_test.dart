// Home's three rings draw themselves in: they open empty and fill to their
// value over Motion.reveal. They do it once. A rebuild with the same values
// leaves them still, and a value that changes moves from the old sweep to the
// new one, not from zero, also when a refresh hides the ring while it reads.
// Another day's value fills from empty, and a value that goes away takes its
// arc with it. With reduced motion they are at their value at once.
//
// "Swept" is what the painter draws: its value times its draw-in progress, so
// these tests hold whether the dial animates the value or the progress.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/shown.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

HomeData _day({
  num strain = 9,
  String dayId = '2026-10-09',
  bool scored = true,
}) => HomeData(
  dayId: dayId,
  readiness: scored
      ? const Metric(value: 82, confidence: .8, tier: MetricTier.high)
      : Metric.empty,
  strain: Metric(value: strain, confidence: .6, tier: MetricTier.estimate),
  sleepMin: const Metric(
    value: 442,
    unit: 'min',
    confidence: .8,
    tier: MetricTier.estimate,
  ),
  sleepStages: const SleepStageMin(deep: 70, rem: 95, light: 277, awake: 30),
);

/// Home's load model, as the rings see it: every ring is read, or being read
/// again because the wearer pulled to refresh.
class _Source extends ChangeNotifier implements SectionSource {
  HomeData? _d;
  void publish(HomeData? d) {
    _d = d;
    notifyListeners();
  }

  @override
  SectionState<Object?>? section(Object key) {
    if (key is! HomeRingKind) return null;
    final about = About.day(key.name, '2026-10-09');
    return switch (_d) {
      final d? => SectionValue(about, LoadCause.pullToRefresh, d),
      null => SectionUnread(about, LoadCause.pullToRefresh),
    };
  }
}

Future<void> _show(
  WidgetTester t,
  HomeData d, {
  bool reduced = false,
  bool noScores = false,
  _Source? source,
}) async {
  t.view.physicalSize = const Size(390 * 3, 800 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(390, 800),
          disableAnimations: reduced,
        ),
        child: Scaffold(
          body: SingleChildScrollView(
            child: source == null
                ? RingTrio(d: d, noScores: noScores)
                : ShownScope(
                    source: source,
                    builder: (_) => RingTrio(d: d),
                  ),
          ),
        ),
      ),
    ),
  );
}

/// The sweep each ring draws, in tree order: recovery, strain, sleep.
List<double> _swept(WidgetTester t) => [
  for (final e in find.byType(CustomPaint).evaluate())
    switch ((e.widget as CustomPaint).painter) {
      final Ring p => p.v * p.t.clamp(0.0, 1.0),
      final StageRing p =>
        p.arcs.fold<double>(0, (s, a) => s + a.fraction) * p.t.clamp(0.0, 1.0),
      _ => null,
    },
].whereType<double>().toList();

Matcher _at(List<double> v) => pairwiseCompare(
  v,
  (double a, double b) => (a - b).abs() < 1e-9,
  'within 1e-9',
);

const _full = [.82, 9 / 21, 442 / 480];

void main() {
  testWidgets('the rings open empty and fill to their value over '
      'Motion.reveal', (t) async {
    await _show(t, _day());
    expect(_swept(t), _at([0, 0, 0]));

    await t.pump(Motion.reveal ~/ 2);
    final mid = _swept(t);
    for (var i = 0; i < 3; i++) {
      expect(
        mid[i],
        allOf(greaterThan(0), lessThan(_full[i])),
        reason: 'ring $i half way through the fill',
      );
    }

    await t.pump(Motion.reveal ~/ 2);
    expect(_swept(t), _at(_full));
  });

  testWidgets('a rebuild with the same values does not fill again', (t) async {
    await _show(t, _day());
    await t.pumpAndSettle();
    // A sync rebuilds Home with an equal but new HomeData.
    await _show(t, _day());
    expect(_swept(t), _at(_full));
    await t.pump(Motion.reveal ~/ 2);
    expect(_swept(t), _at(_full));
  });

  for (final (from, to) in const [(9, 12), (12, 6)]) {
    testWidgets('strain $from -> $to moves from the old sweep, not from zero', (
      t,
    ) async {
      await _show(t, _day(strain: from));
      await t.pumpAndSettle();
      await _show(t, _day(strain: to));
      expect(_swept(t)[1], closeTo(from / 21, 1e-9));
      // The other two rings did not change, so they do not move.
      expect([_swept(t)[0], _swept(t)[2]], _at([_full[0], _full[2]]));

      await t.pump(Motion.reveal ~/ 2);
      final mid = _swept(t)[1];
      expect(
        mid,
        from < to
            ? allOf(greaterThan(from / 21), lessThan(to / 21))
            : allOf(lessThan(from / 21), greaterThan(to / 21)),
      );

      await t.pump(Motion.reveal ~/ 2);
      expect(_swept(t)[1], closeTo(to / 21, 1e-9));
    });
  }

  for (final strain in const [9, 6]) {
    testWidgets('another day fills from empty, not from the day before it '
        '(strain 9 -> $strain)', (t) async {
      await _show(t, _day());
      await t.pumpAndSettle();
      expect(_swept(t), _at(_full));

      await _show(t, _day(dayId: '2026-10-08', strain: strain));
      expect(_swept(t), _at([0, 0, 0]));
      await t.pump(Motion.reveal);
      expect(_swept(t), _at([_full[0], strain / 21, _full[2]]));
    });
  }

  testWidgets('a reading that goes away takes its arc with it at once, and '
      'fills from empty when it comes back', (t) async {
    await _show(t, _day());
    await t.pumpAndSettle();

    await _show(t, _day(scored: false));
    expect(_swept(t), _at([0, _full[1], _full[2]]));
    await t.pump(Motion.reveal ~/ 2);
    expect(_swept(t), _at([0, _full[1], _full[2]]));

    // Back before a drain would have ended: still from empty.
    await _show(t, _day());
    expect(_swept(t), _at([0, _full[1], _full[2]]));
    await t.pump(Motion.reveal);
    expect(_swept(t), _at(_full));
  });

  testWidgets('the fill waits for the placeholder to go, so all of it shows',
      (t) async {
    final source = _Source();
    addTearDown(source.dispose);
    await _show(t, _day(), source: source);
    await t.pump(const Duration(seconds: 1));

    // The value lands. The placeholder covers the ring while it fades out.
    source.publish(_day());
    await t.pump();
    expect(_swept(t), _at([0, 0, 0]));
    await t.pump(Motion.loadingFade);
    expect(_swept(t), _at([0, 0, 0]), reason: 'nothing filled out of sight');

    await t.pump(Motion.reveal ~/ 2);
    for (final (i, v) in _swept(t).indexed) {
      expect(v, allOf(greaterThan(0), lessThan(_full[i])));
    }
    await t.pump(Motion.reveal ~/ 2);
    expect(_swept(t), _at(_full));
  });

  for (final to in const [9, 12]) {
    testWidgets('a refresh that reads strain 9 -> $to does not empty the '
        'rings and fill them again', (t) async {
      final source = _Source()..publish(_day());
      addTearDown(source.dispose);
      await _show(t, _day(), source: source);
      await t.pumpAndSettle();
      expect(_swept(t), _at(_full));

      // The read is slower than the fill, so a ring that drained would be empty.
      source.publish(null);
      await t.pump();
      expect(_swept(t), _at([0, 0, 0]), reason: 'blank under the placeholder');
      await t.pump(const Duration(seconds: 1));

      source.publish(_day(strain: to));
      await t.pump();
      await t.pump(Motion.loadingFade);
      expect(_swept(t), _at(_full), reason: 'as the placeholder goes');
      await t.pump(Motion.reveal);
      expect(_swept(t), _at([_full[0], to / 21, _full[2]]));
    });
  }

  testWidgets('leaving vitals only: the scores fill from empty, not from the '
      'nights counted on the dashed rings', (t) async {
    final d = HomeData(
      dayId: '2026-10-09',
      readiness: _day().readiness,
      strain: _day().strain,
      sleepMin: _day().sleepMin,
      sleepStages: _day().sleepStages,
      sleepAvgNights: 10,
      rhr: const Metric(value: 50, confidence: .8, tier: MetricTier.high),
      hrv: const Metric(value: 60, confidence: .8, tier: MetricTier.high),
      baselines: const {
        'resting_hr': {'n_valid': 10},
        'hrv': {'n_valid': 10},
      },
    );
    await _show(t, d, noScores: true);
    await t.pumpAndSettle();
    expect(
      find
          .byType(CustomPaint)
          .evaluate()
          .where((e) => (e.widget as CustomPaint).painter is DashedRing),
      hasLength(3),
    );

    await _show(t, d);
    expect(_swept(t), _at([0, 0, 0]));
    await t.pump(Motion.reveal);
    expect(_swept(t), _at(_full));
  });

  testWidgets('reduced motion switched on during a fill: the rings are at '
      'their value at once', (t) async {
    await _show(t, _day());
    await t.pump(const Duration(milliseconds: 200));
    expect(_swept(t).first, lessThan(_full.first));

    await _show(t, _day(), reduced: true);
    expect(_swept(t), _at(_full));

    // Switched off again before the fill would have ended: it stays there.
    await _show(t, _day());
    expect(_swept(t), _at(_full));
    await t.pump(const Duration(milliseconds: 200));
    expect(_swept(t), _at(_full));
  });

  testWidgets('reduced motion: the rings are at their value on the first '
      'frame, and a change lands at once', (t) async {
    await _show(t, _day(), reduced: true);
    expect(_swept(t), _at(_full));

    await _show(t, _day(strain: 12), reduced: true);
    expect(_swept(t)[1], closeTo(12 / 21, 1e-9));
  });
}
