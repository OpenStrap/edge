import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/inbox.dart';

// The old per-adapter copy, kept as the oracle.
class _OldInbox {
  final List<int> _buf = [];
  Completer<int?>? _waiter;
  bool _closed = false;
  void add(int f) {
    final w = _waiter;
    if (w != null && !w.isCompleted) {
      _waiter = null;
      w.complete(f);
      return;
    }
    _buf.add(f);
  }

  void close() {
    _closed = true;
    final w = _waiter;
    _waiter = null;
    if (w != null && !w.isCompleted) w.complete(null);
  }

  void drain() => _buf.clear();

  Future<int?> next(Duration timeout) {
    if (_buf.isNotEmpty) return Future.value(_buf.removeAt(0));
    if (_closed) return Future.value(null);
    final w = Completer<int?>();
    _waiter = w;
    return w.future.timeout(timeout, onTimeout: () {
      if (identical(_waiter, w)) _waiter = null;
      return null;
    });
  }

  Future<int?> firstWhere(bool Function(int) test, Duration timeout) async {
    final deadline = Stopwatch()..start();
    while (deadline.elapsed < timeout) {
      final rec = await next(timeout - deadline.elapsed);
      if (rec == null) return null;
      if (test(rec)) return rec;
    }
    return null;
  }
}

void main() {
  test('matches the old inbox on random scripts', () async {
    final rng = Random(7);
    for (var run = 0; run < 100; run++) {
      final a = Inbox<int>(), b = _OldInbox();
      final outA = <int?>[], outB = <int?>[];
      for (var step = 0; step < 12; step++) {
        final op = rng.nextInt(7);
        final v = rng.nextInt(6);
        switch (op) {
          case 0:
          case 1:
            a.add(v);
            b.add(v);
          case 2:
            a.drain();
            b.drain();
          case 3:
            a.close();
            b.close();
          case 4:
            outA.add(await a.next(const Duration(milliseconds: 2)));
            outB.add(await b.next(const Duration(milliseconds: 2)));
          default:
            bool t(int x) => x == v;
            outA.add(await a.firstWhere(t, const Duration(milliseconds: 25)));
            outB.add(await b.firstWhere(t, const Duration(milliseconds: 25)));
        }
      }
      expect(outA, outB, reason: 'run $run');
    }
  });

  test('waiter gets a late add, timeout leaves no stale waiter', () async {
    final i = Inbox<int>();
    final f = i.next(const Duration(seconds: 1));
    i.add(5);
    expect(await f, 5);
    expect(await i.next(const Duration(milliseconds: 1)), isNull);
    i.add(6);
    expect(await i.next(const Duration(milliseconds: 1)), 6);
  });
}
