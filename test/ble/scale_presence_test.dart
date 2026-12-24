// The scale watcher: a hit syncs the scale once and then rests; no hit, no
// paired scale, or a failing scan never syncs and never kills the loop.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/scale_presence.dart';

const _ms = Duration(milliseconds: 10);

ScalePresenceWatcher _w({
  required Map<String, String> paired,
  required Future<String?> Function() hear,
  required List<String> synced,
  Duration cooldown = const Duration(seconds: 5),
  Future<void> Function(String)? syncFn,
  Duration syncTimeout = const Duration(minutes: 2),
  Future<void> Function(String)? abort,
}) => ScalePresenceWatcher(
  pairedScales: () async => paired,
  hear: (ids, window) => hear(),
  sync: syncFn == null
      ? (id, _) async => synced.add(id)
      : (id, _) => syncFn(id),
  syncTimeout: syncTimeout,
  abort: abort,
  window: _ms,
  gap: _ms,
  cooldown: cooldown,
);

void main() {
  test('the sync is told which remote id woke, not just the adapter', () async {
    final got = <String>[];
    final done = Completer<void>();
    final w = ScalePresenceWatcher(
      pairedScales: () async => {'aa:aa': 'miscale_bc', 'bb:bb': 'miscale_bc'},
      hear: (ids, window) async => 'BB:BB',
      sync: (adapter, remote) async {
        got.add('$adapter/$remote');
        done.complete();
      },
      window: _ms,
      gap: _ms,
    );
    w.start();
    await done.future.timeout(const Duration(seconds: 2));
    await w.stop();
    expect(got, ['miscale_bc/bb:bb']);
  });

  test(
    'a hit syncs that scale once, then the cooldown holds it back',
    () async {
      final synced = <String>[];
      final first = Completer<void>();
      final w = _w(
        paired: {'aa:bb': 'miscale_bc'},
        hear: () async => 'AA:BB',
        synced: synced,
        syncFn: (id) async {
          synced.add(id);
          if (!first.isCompleted) first.complete();
        },
      );
      w.start();
      await first.future.timeout(const Duration(seconds: 2));
      // Many 10 ms gaps pass; the 5 s cooldown must hold every later hit back.
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await w.stop();
      expect(synced, ['miscale_bc']);
    },
  );

  test(
    'nothing heard, or nothing paired: no sync, loop keeps running',
    () async {
      final synced = <String>[];
      var scans = 0;
      final w = _w(
        paired: {'aa:bb': 'miscale_bc'},
        hear: () async {
          scans++;
          return null;
        },
        synced: synced,
      );
      w.start();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await w.stop();
      expect(synced, isEmpty);
      expect(scans, greaterThan(2));

      var scanned = false;
      final none = _w(
        paired: {},
        hear: () async {
          scanned = true;
          return null;
        },
        synced: synced,
      );
      none.start();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await none.stop();
      expect(scanned, isFalse);
    },
  );

  test(
    'a scan that throws backs off for the cooldown instead of spinning',
    () async {
      var scans = 0;
      final w = _w(
        paired: {'aa:bb': 'miscale_bc'},
        hear: () async {
          scans++;
          throw StateError('bluetooth off');
        },
        synced: [],
        cooldown: const Duration(milliseconds: 60),
      );
      w.start();
      await Future<void>.delayed(const Duration(milliseconds: 260));
      await w.stop().timeout(const Duration(seconds: 1));
      // Retried after the cooldown (so the loop is alive), but not every 10 ms
      // gap (that would be ~25 scans).
      expect(scans, inInclusiveRange(2, 8));
    },
  );

  test(
    'a session that never finishes is aborted and abandoned, scanning resumes',
    () async {
      var scans = 0;
      final aborted = <String>[];
      final w = _w(
        paired: {'aa:bb': 'miscale_bc'},
        hear: () async {
          scans++;
          return 'aa:bb';
        },
        synced: [],
        syncFn: (_) => Completer<void>().future, // hangs forever
        syncTimeout: const Duration(milliseconds: 30),
        abort: (id) async => aborted.add(id),
        cooldown: const Duration(milliseconds: 40),
      );
      w.start();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await w.stop().timeout(const Duration(seconds: 1));
      expect(scans, greaterThan(1));
      expect(aborted, isNotEmpty);
      expect(aborted.toSet(), {'miscale_bc'});
    },
  );

  test(
    'a start() while a stopped loop is still draining restarts it, every time',
    () async {
      var scans = 0, inFlight = 0, maxInFlight = 0;
      Completer<void>? entered;
      final w = _w(
        paired: {'aa:bb': 'miscale_bc'},
        hear: () async {
          scans++;
          inFlight++;
          if (inFlight > maxInFlight) maxInFlight = inFlight;
          if (entered?.isCompleted == false) entered!.complete();
          await Future<void>.delayed(const Duration(milliseconds: 30));
          inFlight--;
          return null;
        },
        synced: [],
      );
      entered = Completer<void>();
      w.start();
      w.start(); // a second start() while running must not add a second loop
      await entered.future.timeout(const Duration(seconds: 2));
      // Two stop/start rounds: a restart flag that is never cleared would show
      // up as a spurious extra loop on the second round.
      for (var round = 0; round < 2; round++) {
        final stopped = w.stop();
        w.start(); // the old scan is still in flight
        await stopped;
        final before = scans;
        entered = Completer<void>();
        await entered.future.timeout(const Duration(seconds: 2));
        expect(scans, greaterThan(before), reason: 'round $round restarted');
      }
      await w.stop();
      expect(maxInFlight, 1);
    },
  );

  test('stop() cancels a pending restart', () async {
    var scans = 0;
    final started = Completer<void>();
    final w = _w(
      paired: {'aa:bb': 'miscale_bc'},
      hear: () async {
        scans++;
        if (!started.isCompleted) started.complete();
        await Future<void>.delayed(const Duration(milliseconds: 40));
        return null;
      },
      synced: [],
    );
    w.start();
    await started.future.timeout(const Duration(seconds: 2));
    final stopped = w.stop();
    w.start();
    await w.stop();
    await stopped;
    final after = scans;
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(scans, after);
  });

  test('no paired scale ends the loop; start() after pairing hears it',
      () async {
    var reads = 0;
    final paired = <String, String>{};
    final heard = Completer<void>();
    final w = ScalePresenceWatcher(
      pairedScales: () async {
        reads++;
        return paired;
      },
      hear: (ids, window) async {
        if (!heard.isCompleted) heard.complete();
        return null;
      },
      sync: (_, _) async {},
      window: _ms,
      gap: _ms,
    );
    w.start();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(reads, 1);
    paired['aa:bb'] = 'miscale_bc';
    w.start();
    await heard.future.timeout(const Duration(seconds: 2));
    await w.stop();
  });

  test('a start() during the read that finds no scale is not lost', () async {
    final firstRead = Completer<Map<String, String>>();
    var reads = 0;
    final heard = Completer<void>();
    final w = ScalePresenceWatcher(
      pairedScales: () =>
          reads++ == 0 ? firstRead.future : Future.value({'aa:bb': 'miscale_bc'}),
      hear: (ids, window) async {
        if (!heard.isCompleted) heard.complete();
        return null;
      },
      sync: (_, _) async {},
      window: _ms,
      gap: _ms,
    );
    w.start();
    w.start(); // paired while the first read was still out
    firstRead.complete({});
    await heard.future.timeout(const Duration(seconds: 2));
    await w.stop();
  });
}
