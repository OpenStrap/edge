import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/call_buzzer.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late int buzzes, holds;
  late bool connected, quiet, ringing, startFails;
  late List<String> native;
  late bool Function() lastWanted;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    buzzes = holds = 0;
    connected = true;
    quiet = ringing = startFails = false;
    native = [];
    messenger.setMockMethodCallHandler(CallBuzzer.channel,
        (MethodCall c) async {
      native.add(c.method);
      if (c.method == 'start' && startFails) {
        throw PlatformException(code: 'no');
      }
      return c.method == 'isRinging' ? ringing : null;
    });
  });

  CallBuzzer make({bool supported = true}) => CallBuzzer(
        buzz: (wanted) async {
          buzzes++;
          lastWanted = wanted;
        },
        isConnected: () => connected,
        retainWake: () => holds++,
        releaseWake: () => holds--,
        quietNow: () async => quiet,
        supported: supported,
      );

  void run(void Function(FakeAsync a, CallBuzzer b) body) => fakeAsync((a) {
        final b = make();
        b.setEnabled(true);
        a.flushMicrotasks();
        body(a, b);
        b.dispose();
      });

  test('repeats while ringing and stops when the call is answered',
      () => run((a, b) {
            b.onRinging(true);
            a.elapse(const Duration(seconds: 5));
            expect(buzzes, 3); // 0, 2, 4 s
            b.onRinging(false);
            a.elapse(const Duration(seconds: 10));
            expect(buzzes, 3);
          }));

  test('a missed end of call stops at the ceiling', () => run((a, b) {
        b.onRinging(true);
        a.elapse(const Duration(minutes: 10));
        expect(buzzes, CallBuzzer.maxBuzzes);
      }));

  test('a poll on wake notices a call that began while suspended',
      () => run((a, b) {
            ringing = true;
            b.poll();
            a.elapse(const Duration(milliseconds: 100));
            expect(buzzes, 1);
          }));

  test('quiet hours and a dropped band stay silent', () => run((a, b) {
        quiet = true;
        b.onRinging(true);
        a.elapse(const Duration(seconds: 5));
        b.onRinging(false);
        quiet = false;
        connected = false;
        b.onRinging(true);
        a.elapse(const Duration(seconds: 5));
        expect(buzzes, 0);
      }));

  test('switching off mid-ring stops buzzing and releases the HR hold',
      () => run((a, b) {
            expect(holds, 1);
            b.onRinging(true);
            a.elapse(const Duration(seconds: 1));
            b.setEnabled(false);
            a.elapse(const Duration(seconds: 10));
            expect(buzzes, 1);
            expect(holds, 0);
          }));

  test('quiet hours that begin or end mid-ring apply at once',
      () => run((a, b) {
            b.onRinging(true);
            a.elapse(const Duration(seconds: 3)); // 0, 2 s
            quiet = true;
            a.elapse(const Duration(seconds: 4)); // 4, 6 s silent
            expect(buzzes, 2);
            quiet = false;
            a.elapse(const Duration(seconds: 2)); // 8 s
            expect(buzzes, 3);
          }));

  test('a buzz still queued when the call is answered is dropped',
      () => run((a, b) {
            b.onRinging(true);
            a.elapse(const Duration(seconds: 1));
            expect(lastWanted(), isTrue);
            b.onRinging(false);
            expect(lastWanted(), isFalse);
          }));

  test('a poll answered after the call ended does not restart buzzing',
      () => run((a, b) {
            ringing = true;
            b.poll();
            b.onRinging(false);
            a.elapse(const Duration(seconds: 5));
            expect(buzzes, 0);
          }));

  test('a failed native start switches back off and frees the HR stream',
      () async {
    startFails = true;
    final b = make();
    expect(await b.setEnabled(true), isFalse);
    expect(b.enabled, isFalse);
    expect(holds, 0);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(CallBuzzer.prefKey), isNull);
    b.dispose();
  });

  test('a refused save is reported, and only "off" stays in effect', () async {
    final store = _Refusing();
    SharedPreferencesStorePlatform.instance = store;
    SharedPreferences.resetStatic();
    final b = make();
    expect(await b.setEnabled(true), isFalse);
    expect(b.enabled, isFalse);
    store.refuse = false;
    expect(await b.setEnabled(true), isTrue);
    store.refuse = true;
    expect(await b.setEnabled(false), isFalse);
    expect(b.enabled, isFalse);
    expect(holds, 0);
    b.dispose();
  });

  test('disposing or resetting while on frees the HR stream', () async {
    final a = make();
    await a.setEnabled(true);
    a.dispose();
    expect(holds, 0);
    expect(native.last, 'stop');

    final b = make();
    await b.setEnabled(true);
    await b.stopForReset();
    expect(b.enabled, isFalse);
    expect(b.since, isNull);
    expect(holds, 0);
    b.dispose();
  });

  test('a reset during a reload wins', () async {
    SharedPreferences.setMockInitialValues({CallBuzzer.prefKey: true});
    final b = make();
    final reload = b.reloadFromPrefs();
    await b.stopForReset();
    await reload;
    expect(b.enabled, isFalse);
    expect(holds, 0);
    b.dispose();
  });

  test('a refused time stamp counts as not saved', () async {
    SharedPreferencesStorePlatform.instance =
        _Refusing(only: CallBuzzer.sinceKey);
    SharedPreferences.resetStatic();
    final b = make();
    expect(await b.setEnabled(true), isFalse);
    expect(b.enabled, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(CallBuzzer.prefKey), isFalse);
    b.dispose();
  });

  test('remembers when the switch last moved, across a restart', () async {
    final a = make();
    await a.setEnabled(true);
    final at = a.since!;
    await a.setEnabled(true); // no change, no new time
    expect(a.since, at);
    a.dispose();
    final b = make();
    await b.reloadFromPrefs();
    expect(b.enabled, isTrue);
    expect(b.since!.difference(at).inSeconds.abs(), lessThanOrEqualTo(1));
    b.dispose();
  });

  test('unsupported platforms never enable', () async {
    final b = make(supported: false);
    await b.setEnabled(true);
    expect(b.enabled, isFalse);
    expect(holds, 0);
  });
}

class _Refusing extends InMemorySharedPreferencesStore {
  _Refusing({this.only}) : super.empty();

  /// Refuse this key alone; null refuses every key.
  final String? only;
  bool refuse = true;

  @override
  Future<bool> setValue(String type, String key, Object value) async =>
      refuse && (only == null || key.endsWith(only!))
          ? false
          : super.setValue(type, key, value);
}
