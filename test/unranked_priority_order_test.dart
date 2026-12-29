import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart' show LocalDb;
import 'package:openstrap_edge/ui2/profile/devices.dart';

void main() {
  test('an unranked signal lists the primary band first, as the engine uses it',
      () {
    expect(unrankedOrder(['ble_hrs-0a1b', LocalDb.kPrimaryDeviceId]),
        [LocalDb.kPrimaryDeviceId, 'ble_hrs-0a1b']);
    expect(unrankedOrder(['a', 'b']), ['a', 'b']);
  });
}
