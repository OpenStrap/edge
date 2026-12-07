import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/storage_operation.dart';

void main() {
  test(
    'queues independent jobs while allowing awaited nested helpers',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final events = <String>[];
      final first = withStorageOperation(() async {
        events.add('first');
        await withStorageOperation(() async => events.add('nested'));
        entered.complete();
        await release.future;
        events.add('cleanup');
      });
      await entered.future;
      final second = withStorageOperation(() async => events.add('second'));
      final third = withStorageOperation(() async => events.add('third'));
      try {
        await Future<void>.delayed(Duration.zero);
        expect(events, ['first', 'nested']);
      } finally {
        release.complete();
        await Future.wait([first, second, third]);
      }
      expect(events, ['first', 'nested', 'cleanup', 'second', 'third']);
    },
  );

  for (final asynchronous in [false, true]) {
    test('a failed job releases the queue (async=$asynchronous)', () async {
      final first = withStorageOperation<void>(
        asynchronous
            ? () async {
                await Future<void>.delayed(Duration.zero);
                throw StateError('failed');
              }
            : () => throw StateError('failed'),
      );
      final failure = expectLater(first, throwsStateError);
      final next = withStorageOperation(() async => 42);
      await failure;
      expect(await next, 42);
    });
  }

  test('opportunistic jobs skip busy storage instead of waiting', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final first = withStorageOperation(() async {
      entered.complete();
      await release.future;
    });
    await entered.future;
    var called = false;
    try {
      expect(
        await tryStorageOperation(-1, () async {
          called = true;
          return 1;
        }),
        -1,
      );
      expect(called, isFalse);
    } finally {
      release.complete();
      await first;
    }
    expect(await tryStorageOperation(-1, () async => 1), 1);
  });

  test('a callback outliving its owner cannot bypass a later job', () async {
    late Zone oldZone;
    await withStorageOperation(() async => oldZone = Zone.current);
    final entered = Completer<void>();
    final release = Completer<void>();
    final blocker = withStorageOperation(() async {
      entered.complete();
      await release.future;
    });
    await entered.future;
    var lateJobRan = false;
    final lateJob = oldZone.run(
      () => withStorageOperation(() async {
        lateJobRan = true;
      }),
    );
    try {
      await Future<void>.delayed(Duration.zero);
      expect(lateJobRan, isFalse);
    } finally {
      release.complete();
      await Future.wait([blocker, lateJob]);
    }
    expect(lateJobRan, isTrue);
  });
}
