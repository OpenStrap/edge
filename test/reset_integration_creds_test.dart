// "Delete everything" must drop the intervals.icu token and the Hue link key,
// and sign the live intervals singleton out so it stops pushing.

import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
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

  test('signOut clears the live token even when the keychain delete throws', () async {
    FlutterSecureStorage.setMockInitialValues({
      'intervals_icu_auth': '{"id":"i1","secret":"s","key":true}',
    });
    final ic = IntervalsIcu();
    await ic.load();
    expect(ic.signedIn, isTrue);
    final prev = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = _ThrowOnDelete(prev);
    addTearDown(() => FlutterSecureStoragePlatform.instance = prev);
    await expectLater(ic.signOut(), throwsA(isA<StateError>()));
    expect(ic.signedIn, isFalse);
  });

  test('resetAllData calls both, each in its own try so one failure does not stop the reset', () {
    final src = File('lib/state/app_state.dart').readAsStringSync();
    expect(
        src,
        matches(RegExp(r'try \{\s*await IntervalsIcu\.instance\.signOut\(\);\s*\} catch[\s\S]*?'
            r'try \{\s*await HueBridge\.forgetStored\(\);\s*\} catch')));
  });
}

class _ThrowOnDelete extends FlutterSecureStoragePlatform {
  _ThrowOnDelete(this._p);
  final FlutterSecureStoragePlatform _p;
  @override
  Future<void> delete({required String key, required Map<String, String> options}) =>
      Future.error(StateError('keychain'));
  @override
  Future<bool> containsKey({required String key, required Map<String, String> options}) =>
      _p.containsKey(key: key, options: options);
  @override
  Future<void> deleteAll({required Map<String, String> options}) => _p.deleteAll(options: options);
  @override
  Future<String?> read({required String key, required Map<String, String> options}) =>
      _p.read(key: key, options: options);
  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) =>
      _p.readAll(options: options);
  @override
  Future<void> write({required String key, required String value, required Map<String, String> options}) =>
      _p.write(key: key, value: value, options: options);
}
