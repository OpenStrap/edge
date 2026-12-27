import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/call_buzzer.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late int buzzes, holds;
  late bool connected, quiet, ringing;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    buzzes = holds = 0;
    connected = true;
    quiet = ringing = false;
    messenger.setMockMethodCallHandler(CallBuzzer.channel,
        (MethodCall c) async => c.method == 'isRinging' ? ringing : null);
  });

  CallBuzzer make({bool supported = true}) => CallBuzzer(
        buzz: () async => buzzes++,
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

  test('unsupported platforms never enable', () async {
    final b = make(supported: false);
    await b.setEnabled(true);
    expect(b.enabled, isFalse);
    expect(holds, 0);
  });
}
