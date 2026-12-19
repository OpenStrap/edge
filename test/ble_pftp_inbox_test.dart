import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/inbox.dart';

// The old hand-rolled _Pftp queue, kept as the oracle.
class _OldQueue {
  final List<List<int>> _queue = [];
  Completer<void>? _wake;
  void add(List<int> p) {
    _queue.add(p);
    final w = _wake;
    if (w != null && !w.isCompleted) w.complete();
  }

  void clear() => _queue.clear();

  Future<List<int>?> next(Duration t) async {
    if (_queue.isEmpty) {
      final w = _wake = Completer<void>();
      await w.future.timeout(t, onTimeout: () {});
      _wake = null;
    }
    return _queue.isEmpty ? null : _queue.removeAt(0);
  }
}

const _t = Duration(milliseconds: 5);

void main() {
  test('empty times out to null on both', () async {
    expect(await _OldQueue().next(_t), isNull);
    expect(await Inbox<List<int>>().next(_t), isNull);
  });

  test('buffered packets come out FIFO, drain discards', () async {
    final o = _OldQueue(), n = Inbox<List<int>>();
    for (final q in [
      [1],
      [2, 3],
      <int>[]
    ]) {
      o.add(q);
      n.add(q);
    }
    for (var i = 0; i < 3; i++) {
      expect(await n.next(_t), await o.next(_t));
    }
    o.add([9]);
    n.add([9]);
    o.clear();
    n.drain();
    expect(await o.next(_t), isNull);
    expect(await n.next(_t), isNull);
  });

  test('seeded random add / next / drain sequences match', () async {
    final r = Random(7);
    for (var run = 0; run < 200; run++) {
      final o = _OldQueue(), n = Inbox<List<int>>();
      for (var step = 0; step < 20; step++) {
        switch (r.nextInt(4)) {
          case 0:
            final p = List.generate(r.nextInt(4), (_) => r.nextInt(256));
            o.add(p);
            n.add(p);
          case 1:
            o.clear();
            n.drain();
          case 2:
            expect(await n.next(_t), await o.next(_t));
          default:
            // packet lands while a reader is waiting
            final p = [r.nextInt(256)];
            final fo = o.next(const Duration(milliseconds: 50));
            final fn = n.next(const Duration(milliseconds: 50));
            o.add(p);
            n.add(p);
            expect(await fn, await fo);
        }
      }
    }
  });
}
