// "Delete everything" must drop the intervals.icu token and the Hue link key,
// and sign the live intervals singleton out so it stops pushing.

import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/integrations/hue.dart';
import 'package:openstrap_edge/integrations/intervals_icu.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('signOut and forgetStored clear both keychain entries', () async {
    FlutterSecureStorage.setMockInitialValues({
      'intervals_icu_auth': '{"id":"i1","secret":"s","key":true}',
      'hue.bridge': '{"ip":"192.0.2.1","user":"u"}',
      'hue.schedules': '[]',
    });
    final ic = IntervalsIcu();
    await ic.load();
    expect(ic.signedIn, isTrue);
    await ic.signOut();
    await HueBridge.forgetStored();
    const s = FlutterSecureStorage();
    expect(ic.signedIn, isFalse);
    expect(await s.readAll(), isEmpty);
  });

  test('resetAllData calls both', () {
    final src = File('lib/state/app_state.dart').readAsStringSync();
    expect(src, contains('IntervalsIcu.instance.signOut()'));
    expect(src, contains('HueBridge.forgetStored()'));
  });
}
