import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_state.dart';

bool _stamp({
  bool tailDurable = true,
  bool hasClockRef = true,
  int buffered = 0,
  int frontier = 1700000000,
  int? newest,
}) =>
    DrainedEmptyPolicy.shouldStamp(
      tailDurable: tailDurable,
      hasClockRef: hasClockRef,
      bufferedRecords: buffered,
      frontierSec: frontier,
      newestSec: newest,
      gapSec: 300,
    );

void main() {
  group('DrainedEmptyPolicy', () {
    test('a clean connected drain stamps', () => expect(_stamp(), isTrue));

    test('no strap clock correlation: no marker (the frame is unknown)', () {
      expect(_stamp(hasClockRef: false), isFalse);
    });

    test('a tail that is not durable, or records still buffered: no marker',
        () {
      expect(_stamp(tailDurable: false), isFalse);
      expect(_stamp(buffered: 3), isFalse);
    });

    test('no frontier yet: no marker', () => expect(_stamp(frontier: 0), isFalse));

    test('the band holding records well past the frontier: no marker', () {
      expect(_stamp(newest: 1700000000 + 301), isFalse);
      expect(_stamp(newest: 1700000000 + 300), isTrue);
      expect(_stamp(newest: 1699999000), isTrue);
    });
  });
}
