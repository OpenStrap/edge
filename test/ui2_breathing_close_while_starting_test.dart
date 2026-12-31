// Closing the breathing screen while the session is still starting skipped
// every teardown branch (not running yet, no quiet window), so the session,
// its Live Activity and the live streams kept going with no screen left to
// stop them.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/stress/breath_phases.dart';
import 'package:openstrap_edge/ui2/screens/calm_breathing.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _SlowStart extends AppState {
  _SlowStart() : super.forTesting();

  final gate = Completer<void>();
  int stops = 0;

  @override
  Future<List<Map<String, dynamic>>> breathingHistory({int limit = 30}) async =>
      const [];

  @override
  Future<void> startBreathingSession({BreathPattern? pattern, Duration? target}) =>
      gate.future;

  @override
  Future<void> stopBreathingSession() async => stops++;

  @override
  Future<void> closeBreathingWindow() async {}
}

/// A session that starts at once and can be ended from the Live Activity.
class _LiveActivityEnd extends AppState {
  _LiveActivityEnd() : super.forTesting();

  @override
  bool get isConnected => true;

  int starts = 0;

  /// When set, a start or stop waits on the band until it completes.
  Completer<void>? startGate, stopGate;
  int buzzes = 0;

  /// The end tap was made but its flag has not been read yet.
  bool endTapped = false;

  @override
  Future<List<Map<String, dynamic>>> breathingHistory({int limit = 30}) async =>
      const [];

  @override
  Future<void> startBreathingSession(
      {BreathPattern? pattern, Duration? target}) async {
    starts++;
    breathingActive = true;
    await startGate?.future;
  }

  @override
  Future<void> stopBreathingSession() async {
    breathingActive = false;
    await stopGate?.future;
  }

  @override
  Future<void> closeBreathingWindow() async {}

  @override
  Future<void> maybeStopBreathingFromLiveActivity() async {
    if (endTapped) breathingActive = false;
  }

  @override
  void buzzBreathPhase(BreathPhaseKind kind) => buzzes++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('closing mid-start stops the session once it starts', (t) async {
    final app = _SlowStart();
    addTearDown(app.dispose);

    await t.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Builder(
            builder: (c) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(c).push(MaterialPageRoute<void>(
                  builder: (_) => const CalmBreathing(),
                )),
                child: const Text('under'),
              ),
            ),
          ),
        ),
      ),
    );

    await t.tap(find.text('under'));
    await t.pumpAndSettle();
    await t.tap(find.text('Begin'));
    await t.pump();
    await t.tap(find.bySemanticsLabel('Close breathing'));
    await t.pumpAndSettle();
    expect(find.byType(CalmBreathing), findsNothing);

    app.gate.complete();
    await t.pumpAndSettle();
    expect(app.stops, 1, reason: 'session left running behind a closed screen');
  });

  Future<_LiveActivityEnd> startSweep(WidgetTester t) async {
    final app = _LiveActivityEnd();
    addTearDown(app.dispose);
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const CalmBreathing(),
        ),
      ),
    );
    await t.pump();
    await t.tap(find.text('Find the pace your heart follows'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(app.starts, 1);
    expect(app.buzzes, greaterThan(0));
    return app;
  }

  testWidgets('a session ended from the Live Activity stops the pacer',
      (t) async {
    final app = await startSweep(t);
    app.breathingActive = false;
    await t.pump(const Duration(seconds: 1));
    final buzzes = app.buzzes;
    for (var i = 0; i < 200; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    expect(app.buzzes, buzzes);
    expect(app.starts, 1, reason: 'the next pace started after the end tap');
  });

  testWidgets('an unread end tap still ends the sweep at the block target',
      (t) async {
    final app = await startSweep(t);
    app.endTapped = true;
    await t.pump(const Duration(minutes: kPaceSweepBlockMinutes));
    await t.pump(const Duration(seconds: 1));
    expect(app.starts, 1, reason: 'the next pace started after the end tap');
  });

  testWidgets('a block that reaches its target starts the next pace',
      (t) async {
    final app = await startSweep(t);
    await t.pump(const Duration(minutes: kPaceSweepBlockMinutes));
    await t.pump(const Duration(seconds: 1));
    expect(app.starts, 2);
  });

  Future<void> stopsForGood(WidgetTester t, _LiveActivityEnd app) async {
    final starts = app.starts, buzzes = app.buzzes;
    for (var i = 0; i < 200; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    expect(app.buzzes, buzzes, reason: 'the pacer ran on after Stop');
    expect(app.starts, starts, reason: 'the next pace started after Stop');
    expect(app.breathingActive, isFalse);
    expect(find.text('Done'), findsOneWidget);
  }

  testWidgets('Stop while the next pace is starting ends the sweep', (t) async {
    final app = await startSweep(t);
    final gate = app.startGate = Completer<void>();
    await t.pump(const Duration(minutes: kPaceSweepBlockMinutes));
    await t.pump(const Duration(seconds: 1));
    expect(app.starts, 2);
    await t.tap(find.text('Stop'));
    await t.pump();
    gate.complete();
    await t.pump();
    await stopsForGood(t, app);
  });

  testWidgets('Stop while a finished pace is being saved ends the sweep',
      (t) async {
    final app = await startSweep(t);
    final gate = app.stopGate = Completer<void>();
    await t.pump(const Duration(minutes: kPaceSweepBlockMinutes));
    await t.pump(const Duration(seconds: 1));
    await t.tap(find.text('Stop'));
    await t.pump();
    gate.complete();
    await t.pump();
    await stopsForGood(t, app);
  });

  testWidgets('a second Begin tap mid-start is ignored', (t) async {
    final app = _LiveActivityEnd();
    addTearDown(app.dispose);
    final gate = app.startGate = Completer<void>();
    await t.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const CalmBreathing(),
        ),
      ),
    );
    await t.pump();
    await t.tap(find.text('Begin'));
    await t.pump();
    await t.tap(find.text('Begin'));
    await t.pump();
    expect(app.starts, 1);
    gate.complete();
    await t.pump();
    await t.pump();
    expect(find.text('End session'), findsOneWidget);
  });
}
