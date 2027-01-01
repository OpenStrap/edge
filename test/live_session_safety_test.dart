import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/activity/stopwatch.dart';
import 'package:openstrap_edge/ui2/theme.dart';

Future<void> _pump(WidgetTester t, Widget home) async {
  t.view.physicalSize = const Size(600, 2000);
  t.view.devicePixelRatio = 1.0;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: home,
  ));
  await t.pump();
}

Future<void> _settle(WidgetTester t) async {
  await t.pump();
  await t.pump(const Duration(milliseconds: 500));
}

void main() {
  setUp(LiveDraft.clear);
  tearDown(LiveDraft.clear);

  test('the interval engine runs the seconds missed while minimised', () {
    final a = IntervalEngine(workSec: 45, restSec: 30, rounds: 8);
    final b = IntervalEngine(workSec: 45, restSec: 30, rounds: 8)
      ..restore(a.toDraft(elapsed: 0), elapsed: 80);
    expect((b.round, b.work, b.left), (2, true, 40));
    expect(b.done.length, 1);
  });

  test('a checkpoint is stamped with what the engine ran, not the clock', () {
    final a = IntervalEngine(workSec: 45, restSec: 30, rounds: 8)
      ..restore(null, elapsed: 0);
    for (var i = 0; i < 30; i++) {
      a.tick(null);
    }
    // The clock says 90: the ticks were delayed.
    final b = IntervalEngine(workSec: 45, restSec: 30, rounds: 8)
      ..restore(a.toDraft(elapsed: 90), elapsed: 90);
    expect((b.round, b.work, b.left), (2, true, 30));
  });

  test('one callback after a suspend runs every missed second', () {
    final e = IntervalEngine(workSec: 45, restSec: 30, rounds: 8)
      ..restore(null, elapsed: 0);
    expect(e.advance(120, 1), isFalse);
    expect(e.left, 44);
    expect(e.advance(150, 300), isTrue);
    expect((e.round, e.work, e.left), (5, true, 45));
    expect(e.done, hasLength(4));
    // The missed seconds had no reading.
    expect(e.done[1].avgHr, isNull);
    // A clock that has not moved still gets its normal tick.
    expect(e.advance(null, 300), isFalse);
    expect(e.left, 44);
  });

  testWidgets('finish asks first, and keep going keeps the session', (t) async {
    var finished = 0;
    await _pump(
        t,
        LiveMatch(activityByName('Tennis')!, onFinish: (r) async {
          finished++;
          return r;
        }));
    await t.tap(find.bySemanticsLabel('Finish session'));
    await _settle(t);
    await t.tap(find.text('Keep going'));
    await _settle(t);
    expect(finished, 0);
    expect(find.text('End set'), findsOneWidget);
  });

  testWidgets('an ended set can be reopened, an empty one is not banked',
      (t) async {
    await _pump(t, LiveMatch(activityByName('Tennis')!));
    await t.tap(find.text('End set'));
    await t.pump();
    expect(find.text('SETS'), findsNothing);
    await t.tap(find.bySemanticsLabel(RegExp(' point\$', multiLine: true)).first);
    await t.pump();
    await t.tap(find.text('End set'));
    await t.pump();
    expect(find.text('1 — 0'), findsOneWidget);
    await t.tap(find.text('Reopen last set'));
    await t.pump();
    expect(find.text('SETS'), findsNothing);
  });

  testWidgets('leaving a running stopwatch asks first', (t) async {
    await _pump(
        t,
        Builder(
            builder: (c) => TextButton(
                onPressed: () => Navigator.of(c).push(MaterialPageRoute<void>(
                    builder: (_) => const StopwatchScreen())),
                child: const Text('open'))));
    await t.tap(find.text('open'));
    await _settle(t);
    await t.tap(find.text('Start'));
    await t.pump(const Duration(milliseconds: 100));
    await Navigator.of(t.element(find.byType(StopwatchScreen))).maybePop();
    await _settle(t);
    expect(find.text('Leave the stopwatch?'), findsOneWidget);
    await t.tap(find.text('Leave'));
    await _settle(t);
    await _settle(t);
    expect(find.byType(StopwatchScreen), findsNothing);
  });
}
