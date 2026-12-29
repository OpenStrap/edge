// The progress bars on Home's "Syncing" and "Crunching" cards.
//
// The sync bar is a fraction of the window the band SAID it holds this
// session, on the band's own clock, so every case where that window is
// missing or unusable must draw no bar rather than a guessed one. The crunch
// bar counts the days a derive pass planned and has finished.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/state/derive_coordinator.dart';
import 'package:openstrap_edge/sync/sync_policy.dart' show kMinPlausibleUnix;
import 'package:openstrap_edge/sync/sync_progress.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart' show formatDayTime;
import 'package:openstrap_edge/ui2/screens/home_screen.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';

// 2026-12-21 00:00 and 08:00 local, as the band's clock would stamp them.
final _midnight = DateTime(2026, 12, 21).millisecondsSinceEpoch ~/ 1000;
final _eight = _midnight + 8 * 3600;
const _today = '2026-12-21';

Widget _harness(Widget child, {String locale = 'en'}) => MaterialApp(
      locale: Locale(locale),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: buildTheme(Brightness.light),
      home: Scaffold(body: Padding(padding: const EdgeInsets.all(16), child: child)),
    );

void main() {
  group('downloadProgress', () {
    test('no window from the band this session: no bar', () {
      expect(
          downloadProgress(
              rangeOldest: null, rangeNewest: null, frontier: _eight),
          isNull);
      expect(
          downloadProgress(
              rangeOldest: _midnight, rangeNewest: null, frontier: _eight),
          isNull);
    });

    test('an empty or backwards window: no bar', () {
      expect(
          downloadProgress(
              rangeOldest: _eight, rangeNewest: _eight, frontier: _eight),
          isNull);
      expect(
          downloadProgress(
              rangeOldest: _eight, rangeNewest: _midnight, frontier: null),
          isNull);
    });

    test('a window whose newest end is not a plausible record time: no bar',
        () {
      expect(
          downloadProgress(
              rangeOldest: 100, rangeNewest: kMinPlausibleUnix - 1, frontier: 200),
          isNull);
    });

    // A corrupt early oldest would stretch the denominator and show the bar
    // nearly full before most records have landed.
    test('a window whose oldest end is not a plausible record time: no bar',
        () {
      expect(
          downloadProgress(
              rangeOldest: kMinPlausibleUnix - 1,
              rangeNewest: _eight,
              frontier: _midnight),
          isNull);
    });

    test('the fraction is the frontier\'s place on the band\'s window', () {
      final p = downloadProgress(
          rangeOldest: _midnight,
          rangeNewest: _eight,
          frontier: _midnight + 2 * 3600)!;
      expect(p.fraction, closeTo(0.25, 1e-9));
      expect(p.through, DateTime.fromMillisecondsSinceEpoch(
          (_midnight + 2 * 3600) * 1000));
      expect(p.bandNewest, DateTime.fromMillisecondsSinceEpoch(_eight * 1000));
    });

    test('nothing banked yet starts at 0 with no "through" time', () {
      final p = downloadProgress(
          rangeOldest: _midnight, rangeNewest: _eight, frontier: null)!;
      expect(p.fraction, 0);
      expect(p.through, isNull);
    });

    test('a frontier outside the window clamps, it never overshoots', () {
      expect(
          downloadProgress(
                  rangeOldest: _midnight,
                  rangeNewest: _eight,
                  frontier: _midnight - 3600)!
              .fraction,
          0);
      expect(
          downloadProgress(
                  rangeOldest: _midnight,
                  rangeNewest: _eight,
                  frontier: _eight + 60)!
              .fraction,
          1);
    });

    test('a frontier from a never-set strap clock shows no "through" time',
        () {
      final p = downloadProgress(
          rangeOldest: _midnight, rangeNewest: _eight, frontier: 5000)!;
      expect(p.through, isNull);
      expect(p.fraction, 0);
    });
  });

  group('the lines under the bars', () {
    test('sync: clock times on the day on screen, dated otherwise', () {
      final p = downloadProgress(
          rangeOldest: _midnight,
          rangeNewest: _eight,
          frontier: _midnight + 4 * 3600 + 12 * 60)!;
      final today = syncStatusProgress(p, _today, null)!;
      expect(today.fraction, closeTo((4 * 60 + 12) / (8 * 60), 1e-9));
      expect(today.line,
          'Data through ${formatClock(4, 12)} · band holds until ${formatClock(8, 0)}');
      final other = syncStatusProgress(p, '2026-12-22', null)!;
      final got = DateTime.fromMillisecondsSinceEpoch(
          (_midnight + 4 * 3600 + 12 * 60) * 1000);
      final until = DateTime.fromMillisecondsSinceEpoch(_eight * 1000);
      expect(other.line,
          'Data through ${formatDayTime(got)} · band holds until ${formatDayTime(until)}');
      expect(other.line, contains(formatClock(4, 12)));
      expect(formatDayTime(got), isNot(formatClock(4, 12)),
          reason: 'the off-day form carries the day, not just the clock');
    });

    test('sync: nothing banked yet says what the band holds', () {
      final p = downloadProgress(
          rangeOldest: _midnight, rangeNewest: _eight, frontier: null);
      expect(syncStatusProgress(p, _today, null)!.line,
          'Band holds data until ${formatClock(8, 0)}');
    });

    test('sync: no window, no bar', () {
      expect(syncStatusProgress(null, _today, null), isNull);
    });

    test('crunch: days done of days planned, then the finishing bar', () {
      expect(deriveStatusProgress(null, null), isNull);
      expect(deriveStatusProgress((done: 0, total: 0), null), isNull);
      final mid = deriveStatusProgress((done: 1, total: 3), null)!;
      expect(mid.fraction, closeTo(1 / 3, 1e-9));
      expect(mid.line, 'Days processed: 1 of 3');
      final end = deriveStatusProgress((done: 3, total: 3), null)!;
      expect(end.fraction, isNull, reason: 'cross-day work has no count');
      expect(end.line, 'Updating your trends');
    });

    test('Italian strings', () {
      final it = lookupAppLocalizations(const Locale('it'));
      expect(deriveStatusProgress((done: 1, total: 2), it)!.line,
          'Giorni elaborati: 1 di 2');
      expect(deriveStatusProgress((done: 2, total: 2), it)!.line,
          'Aggiornamento delle tendenze');
      final p = downloadProgress(
          rangeOldest: _midnight,
          rangeNewest: _eight,
          frontier: _midnight + 3600)!;
      expect(syncStatusProgress(p, _today, it)!.line,
          'Dati fino a ${formatClock(1, 0)} · la fascia ne ha fino a ${formatClock(8, 0)}');
    });
  });

  group('StatusCard', () {
    testWidgets('no progress, no bar: every existing card is unchanged',
        (tester) async {
      await tester.pumpWidget(_harness(const StatusCard('Title', 'Body')));
      expect(find.byType(LinearProgressIndicator), findsNothing);
    });

    testWidgets('a fraction draws the bar and its line', (tester) async {
      await tester.pumpWidget(_harness(const StatusCard('Title', 'Body',
          progress: StatusProgress(0.4, 'Data through 04:12'))));
      final bar = tester.widget<LinearProgressIndicator>(
          find.byType(LinearProgressIndicator));
      expect(bar.value, 0.4);
      expect(find.text('Data through 04:12'), findsOneWidget);
    });

    testWidgets('the line is read once, as the bar\'s label', (tester) async {
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(_harness(const StatusCard('Title', 'Body',
          progress: StatusProgress(0.5, 'Days processed: 1 of 2'))));
      // The card is not one merged node: the line's one reader is the bar.
      final line = find.bySemanticsLabel(RegExp('Days processed'));
      expect(line, findsOneWidget);
      final node = tester.getSemantics(line);
      expect('Days processed: 1 of 2'.allMatches(node.label).length, 1,
          reason: node.label);
      expect(node.value, '50%');
      handle.dispose();
    });

    testWidgets('a null fraction draws the moving bar', (tester) async {
      await tester.pumpWidget(_harness(const StatusCard('Title', 'Body',
          progress: StatusProgress(null, 'Updating your trends'))));
      final bar = tester.widget<LinearProgressIndicator>(
          find.byType(LinearProgressIndicator));
      expect(bar.value, isNull);
      expect(find.text('Updating your trends'), findsOneWidget);
    });
  });

  // The window lives on DeviceState for the life of the process (only a
  // re-pair resets it), so the bar must know whether it answers the drain
  // under way. The request side (`_sendGetDataRange` clears the flag) needs a
  // live link; the reply side is checked here.
  group('DeviceState.dataRangeFresh', () {
    BleEngine engine() => BleEngine(
        onRecord: (sample, raw) async {}, onState: (_) {}, log: null);
    int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
    Decoded reply(int oldest, int newest) => Decoded('cmd_response', {
          'opcode': Cmd.getDataRange,
          'range_oldest': oldest,
          'range_newest': newest,
        });

    test('a plausible reply is fresh', () {
      final e = engine();
      expect(e.state.dataRangeFresh, isFalse);
      e.debugAbsorbDecoded(reply(now() - 86400, now() - 60));
      expect(e.state.dataRangeFresh, isTrue);
    });

    test('a rejected reply is not', () {
      final e = engine();
      e.debugAbsorbDecoded(reply(now() - 86400, now() + 400 * 86400));
      expect(e.state.dataRangeFresh, isFalse);
    });

    test('a re-pair resets it with the window', () {
      final e = engine();
      e.debugAbsorbDecoded(reply(now() - 86400, now() - 60));
      e.state.reset();
      expect(e.state.dataRangeFresh, isFalse);
      expect(e.state.dataRangeNewest, isNull);
    });
  });

  group('DeriveCoordinator.dayProgress', () {
    var hostNotifies = 0;
    DeriveCoordinator make(DerivationEngine engine) => DeriveCoordinator(
          derive: () => engine,
          profile: () => const Profile(),
          repo: () => null,
          background: () => false,
          disposed: () => false,
          log: (_) {},
          notify: () => hostNotifies++,
          refreshPhoneStepsToday: () async {},
          maybeNotifyRecoveryReady: () async {},
          runHealthExport: () async => 0,
          healthSyncEnabled: () => false,
          telemetryConsent: () => false,
          healthShareConsent: () => false,
          maybeReclaimDiskSpace: () async {},
        );

    test('counts the planned days while the pass runs, then clears', () async {
      final engine = _SteppedEngine();
      final coordinator = make(engine);
      addTearDown(coordinator.dispose);
      expect(coordinator.dayProgress.value, isNull);

      final pass = coordinator.afterDrain();
      await engine.planned.future;
      expect(coordinator.dayProgress.value, (done: 0, total: 2),
          reason: 'the total is known before the first day finishes');
      engine.step.complete();
      await engine.firstDone.future;
      expect(coordinator.dayProgress.value, (done: 1, total: 2));
      engine.finish.complete();
      await pass;
      expect(coordinator.dayProgress.value, isNull);
    });

    // The card follows the count through its own listenable; the host's
    // notify cadence (first, every third, last day, end) is pinned elsewhere
    // (derive_coordinator_test, app_state_derive_passes_test) and unchanged.
    test('every finished day reaches the card, and so does the clearing',
        () async {
      final notified = <({int done, int total})?>[];
      final engine = _SteppedEngine();
      final coordinator = make(engine);
      addTearDown(coordinator.dispose);
      coordinator.dayProgress
          .addListener(() => notified.add(coordinator.dayProgress.value));
      final pass = coordinator.afterDrain();
      await engine.planned.future;
      engine.step.complete();
      engine.finish.complete();
      await pass;
      expect(notified, [
        (done: 0, total: 2),
        (done: 1, total: 2),
        (done: 2, total: 2),
        null,
      ]);
      expect(hostNotifies, greaterThan(0));
    });

    // Pass A's engine run is over, but A is still in its post-pass work when
    // pass B starts computing: A finishing must not wipe B's count.
    test('an earlier pass finishing does not clear a later pass\'s count',
        () async {
      final engine = _TwoPassEngine();
      final coordinator = make(engine);
      addTearDown(coordinator.dispose);
      final a = coordinator.afterDrain();
      final b = coordinator.afterDrain();
      await engine.bPlanned.future;
      await a;
      expect(coordinator.dayProgress.value, (done: 0, total: 3),
          reason: 'B is still computing');
      engine.bFinish.complete();
      await b;
      expect(coordinator.dayProgress.value, isNull);
    });

    test('a pass dropped on the engine latch leaves the count alone',
        () async {
      final engine = _SteppedEngine();
      final coordinator = make(engine);
      addTearDown(coordinator.dispose);
      final pass = coordinator.afterDrain();
      await engine.planned.future;
      // A second pass finds the engine busy and returns without running.
      await coordinator.afterDrain();
      expect(coordinator.dayProgress.value, (done: 0, total: 2));
      engine.step.complete();
      engine.finish.complete();
      await pass;
      expect(coordinator.dayProgress.value, isNull);
    });
  });
}

/// An engine whose one pass plans two days and stops at each step until the
/// test lets it go on.
class _SteppedEngine extends DerivationEngine {
  final planned = Completer<void>();
  final step = Completer<void>();
  final firstDone = Completer<void>();
  final finish = Completer<void>();
  bool _busy = false;

  @override
  Future<int> run(
    Profile profile, {
    bool heavy = false,
    bool force = false,
    Set<String> editedDays = const {},
    void Function(int total)? onDaysPlanned,
    void Function(String day, int index, int total)? onDayDone,
    void Function(int failedDays, String? error)? onOutcome,
  }) async {
    if (_busy) return 0; // the real engine's latch: a held pass is dropped
    _busy = true;
    onDaysPlanned?.call(2);
    if (!planned.isCompleted) planned.complete();
    await step.future;
    onDayDone?.call('2026-12-21', 1, 2);
    if (!firstDone.isCompleted) firstDone.complete();
    await finish.future;
    onDayDone?.call('2026-12-20', 2, 2);
    onOutcome?.call(0, null);
    _busy = false;
    return 2;
  }
}

/// Two passes back to back: A runs its one day and returns at once; B plans
/// three days and waits for the test.
class _TwoPassEngine extends DerivationEngine {
  final bPlanned = Completer<void>();
  final bFinish = Completer<void>();
  int _calls = 0;

  @override
  Future<int> run(
    Profile profile, {
    bool heavy = false,
    bool force = false,
    Set<String> editedDays = const {},
    void Function(int total)? onDaysPlanned,
    void Function(String day, int index, int total)? onDayDone,
    void Function(int failedDays, String? error)? onOutcome,
  }) async {
    final call = ++_calls;
    if (call == 1) {
      onDaysPlanned?.call(1);
      onDayDone?.call('2026-12-21', 1, 1);
      onOutcome?.call(0, null);
      return 1;
    }
    onDaysPlanned?.call(3);
    bPlanned.complete();
    await bFinish.future;
    onOutcome?.call(0, null);
    return 3;
  }
}
