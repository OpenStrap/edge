import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_state.dart';

// the old hand-written lock, kept as the oracle
class _Old {
  Future<void> _lock = Future.value();
  Future<T> run<T>(Future<T> Function() body) {
    final completer = Completer<T>();
    _lock = _lock.then((_) async {
      try {
        completer.complete(await body());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }
}

Future<List<String>> _drive(
    Future<T> Function<T>(Future<T> Function()) run, int seed) async {
  final r = Random(seed);
  final log = <String>[];
  final futs = <Future<void>>[];
  for (var i = 0; i < 40; i++) {
    final kind = r.nextInt(3);
    final delay = r.nextInt(3);
    futs.add(run<int>(() async {
      log.add('s$i');
      for (var k = 0; k < delay; k++) {
        await Future<void>.delayed(Duration.zero);
      }
      if (kind == 0) throw StateError('e$i');
      if (kind == 1) await Future<void>.value();
      log.add('d$i');
      return i;
    }).then((v) => log.add('ok$v'), onError: (Object e) => log.add('err$e')));
  }
  await Future.wait(futs);
  return log;
}

void main() {
  test('empty and single', () async {
    final c = WriteChain();
    expect(await c.add(() async => 1), 1);
    await expectLater(c.add<int>(() async => throw StateError('x')),
        throwsStateError);
    expect(await c.add(() async => 2), 2);
  });

  test('matches old lock on seeded random workloads', () async {
    for (var seed = 0; seed < 300; seed++) {
      final o = _Old();
      final n = WriteChain();
      expect(await _drive(n.add, seed), await _drive(o.run, seed));
    }
  });

  test('withScanLock serialises and isolates errors', () async {
    final log = <int>[];
    final a = withScanLock(() async {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      log.add(1);
      throw StateError('a');
    });
    final b = withScanLock(() async => log.add(2));
    await expectLater(a, throwsStateError);
    await b;
    expect(log, [1, 2]);
  });
}
