import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_auth/local_auth.dart';
import 'package:openstrap_edge/state/app_lock.dart';

class _Env {
  bool loaded = true;
  bool stored = false;
  bool writeOk = true;
  Object? supportError;
  bool supported = true;
  Object? authError;
  bool authResult = true;
  Future<bool> Function()? authHook;
  Duration mono = Duration.zero;
  DateTime wall = DateTime(2026, 12, 10, 9);
  final writes = <bool>[];

  AppLock build() => AppLock.withSeams(
        isSupported: () async {
          if (supportError != null) throw supportError!;
          return supported;
        },
        authenticate: (_) async {
          if (authError != null) throw authError!;
          return authHook != null ? authHook!() : authResult;
        },
        storageLoaded: () => loaded,
        readEnabled: () => stored,
        writeEnabled: (v) async {
          writes.add(v);
          if (writeOk) stored = v;
          return writeOk;
        },
        loadStorage: () async {},
        monotonic: () => mono,
        wall: () => wall,
      );
}

Future<AppLock> _enabled(_Env e) async {
  final l = e.build();
  expect(await l.enable('r'), AppLockChange.done);
  return l;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('enable: failed write leaves the lock off and reports failure', () async {
    final e = _Env()..writeOk = false;
    final l = e.build();
    expect(await l.enable('r'), AppLockChange.failed);
    expect(l.enabled, isFalse);
  });

  test('enable: a reset that begins during the prompt wins and nothing is written', () async {
    final e = _Env();
    final hold = Completer<bool>();
    e.authHook = () => hold.future;
    final l = e.build();
    final pending = l.enable('r');
    await Future<void>.delayed(Duration.zero);
    l.beginReset(); // "Reset all data" starts while the prompt is up
    hold.complete(true);
    expect(await pending, AppLockChange.cancelled);
    expect(e.writes, isEmpty, reason: 'the wiped preference must not be restored');
    expect(l.enabled, isFalse);
  });

  test('enable: a reset during the write takes the write back', () async {
    final e = _Env();
    final l = e.build();
    final gate = Completer<void>();
    final lock = AppLock.withSeams(
      isSupported: () async => true,
      authenticate: (_) async => true,
      storageLoaded: () => true,
      readEnabled: () => e.stored,
      writeEnabled: (v) async {
        e.writes.add(v);
        if (v) await gate.future; // the enable's own write is slow
        e.stored = v;
        return true;
      },
      loadStorage: () async {},
      monotonic: () => e.mono,
      wall: () => e.wall,
    );
    final pending = lock.enable('r');
    await Future<void>.delayed(Duration.zero);
    lock.beginReset();
    gate.complete();
    expect(await pending, AppLockChange.cancelled);
    expect(e.stored, isFalse, reason: 'the write is undone');
    expect(lock.enabled, isFalse);
    expect(l.enabled, isFalse);
  });

  test('enable: refused for the whole reset, allowed again once it ends', () async {
    final e = _Env();
    final l = e.build();
    l.beginReset();
    expect(await l.enable('r'), AppLockChange.cancelled);
    expect(e.writes, isEmpty);
    l.endReset(); // finished or aborted: the same call either way
    expect(await l.enable('r'), AppLockChange.done);
    expect(l.enabled, isTrue);
  });

  test('enable: one that slips in during a reset and outlives it is dropped', () async {
    final e = _Env();
    final hold = Completer<bool>();
    e.authHook = () => hold.future;
    final l = e.build();
    final pending = l.enable('r'); // waiting on the prompt, started before the reset
    await Future<void>.delayed(Duration.zero);
    l.beginReset();
    l.endReset(); // the reset aborted quickly; the older enable must still not publish
    hold.complete(true);
    expect(await pending, AppLockChange.cancelled);
    expect(e.writes, isEmpty);
    expect(l.enabled, isFalse);
  });

  test('disable: failed write keeps the lock on', () async {
    final e = _Env();
    final l = await _enabled(e);
    e.writeOk = false;
    expect(await l.disable(), isFalse);
    expect(l.enabled, isTrue);
  });

  test('disable: acknowledged write turns it off and unlocks', () async {
    final e = _Env();
    final l = await _enabled(e);
    expect(await l.disable(), isTrue);
    expect(l.enabled, isFalse);
    expect(e.stored, isFalse);
  });

  test('unreadable storage starts locked, then follows the stored value',
      () async {
    final e = _Env()
      ..loaded = false
      ..stored = true;
    final l = e.build();
    expect(l.locked, isTrue);
    await l.unlock('r'); // still unreadable: stays locked, no prompt
    expect(l.locked, isTrue);
    e.loaded = true;
    await l.unlock('r');
    expect(l.enabled, isTrue);
    expect(l.locked, isFalse); // read as on, prompt passed
  });

  test('storage that turns out readable and off unlocks without a prompt',
      () async {
    final e = _Env()
      ..loaded = false
      ..stored = false
      ..authResult = false;
    final l = e.build();
    e.loaded = true;
    await l.unlock('r');
    expect(l.locked, isFalse);
    expect(l.enabled, isFalse);
  });

  test('grace uses the monotonic clock: wall clock set back does not skip',
      () async {
    final e = _Env();
    final l = await _enabled(e);
    l.onBackground();
    e.mono += const Duration(minutes: 2);
    e.wall = e.wall.add(const Duration(seconds: 30)); // clock set back 90 s
    l.onResume();
    expect(l.locked, isTrue);
  });

  test('short absence does not lock', () async {
    final e = _Env();
    final l = await _enabled(e);
    l.onBackground();
    e.mono += const Duration(seconds: 20);
    e.wall = e.wall.add(const Duration(seconds: 20));
    l.onResume();
    expect(l.locked, isFalse);
  });

  test('support-check error keeps it locked and enabled; retry works',
      () async {
    final e = _Env();
    final l = await _enabled(e);
    l.onBackground();
    e.mono += const Duration(minutes: 5);
    l.onResume();
    expect(l.locked, isTrue);
    e.supportError = Exception('transient');
    await l.unlock('r');
    expect(l.locked, isTrue);
    expect(l.enabled, isTrue);
    expect(e.stored, isTrue);
    e.supportError = null;
    await l.unlock('r');
    expect(l.locked, isFalse);
  });

  test('confirmed credential removal unlocks and turns the lock off',
      () async {
    final e = _Env();
    final l = await _enabled(e);
    l.onBackground();
    e.mono += const Duration(minutes: 5);
    l.onResume();
    e.supported = false;
    await l.unlock('r');
    expect(l.locked, isFalse);
    expect(l.enabled, isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(e.stored, isFalse);
  });

  test('the credential screen stopping the activity still unlocks', () async {
    final e = _Env();
    final l = await _enabled(e);
    l.onBackground();
    e.mono += const Duration(minutes: 5);
    l.onResume();
    e.authHook = () async {
      l.onBackground(); // the PIN screen is its own activity
      e.mono += const Duration(seconds: 10);
      e.wall = e.wall.add(const Duration(seconds: 10));
      return true;
    };
    await l.unlock('r');
    expect(l.locked, isFalse);
    l.onResume();
    expect(l.locked, isFalse);
  });

  test('prompt result arriving after a long trip to the background is discarded',
      () async {
    final e = _Env();
    final l = await _enabled(e);
    l.onBackground();
    e.mono += const Duration(minutes: 5);
    l.onResume();
    e.authHook = () async {
      l.onBackground(); // app hidden while the prompt was up
      e.mono += const Duration(minutes: 2);
      return true;
    };
    await l.unlock('r');
    expect(l.locked, isTrue);
  });

  test('prompt error or cancel keeps it locked', () async {
    final e = _Env();
    final l = await _enabled(e);
    l.onBackground();
    e.mono += const Duration(minutes: 5);
    l.onResume();
    e.authError = const LocalAuthException(
        code: LocalAuthExceptionCode.userCanceled);
    await l.unlock('r');
    expect(l.locked, isTrue);
    expect(l.enabled, isTrue);
  });

  test('reset clears the singleton state', () async {
    final e = _Env();
    final l = await _enabled(e);
    l.onBackground();
    e.mono += const Duration(minutes: 5);
    l.onResume();
    expect(l.locked, isTrue);
    l.resetAfterWipe();
    expect(l.enabled, isFalse);
    expect(l.locked, isFalse);
  });

  testWidgets('locking drops keyboard focus from the covered UI',
      (tester) async {
    final e = _Env();
    final l = await _enabled(e);
    final node = FocusNode();
    await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: Focus(focusNode: node, child: const SizedBox())));
    node.requestFocus();
    await tester.pump();
    expect(node.hasPrimaryFocus, isTrue);
    l.onBackground();
    e.mono += const Duration(minutes: 5);
    l.onResume();
    await tester.pump();
    expect(node.hasPrimaryFocus, isFalse);
  });
}
