// "Delete everything" must drop the intervals.icu token and the Hue link key,
// and sign the live intervals singleton out so it stops pushing.

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openstrap_edge/integrations/hue.dart';
import 'package:openstrap_edge/integrations/intervals_icu.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  test('an auto-push opt-out survives a reinstall that keeps the keychain', () async {
    const saved = {'intervals_icu_auth': '{"id":"i1","secret":"s","key":true}'};
    // opted out on this version, then opted out on an older one
    for (final prefs in [<String, Object>{}, {'intervals_icu_auto_push': false}]) {
      FlutterSecureStorage.setMockInitialValues({...saved});
      SharedPreferences.setMockInitialValues(prefs);
      final before = IntervalsIcu();
      await before.load();
      if (prefs.isEmpty) await before.setAutoPush(false);

      SharedPreferences.setMockInitialValues({}); // the reinstall
      final after = IntervalsIcu();
      expect(await after.load(), isTrue);
      expect(after.signedIn, isTrue);
      expect(after.autoPush, isFalse);

      // disconnect and reconnect on the new install
      await after.signOut();
      await const FlutterSecureStorage()
          .write(key: 'intervals_icu_auth', value: saved['intervals_icu_auth']);
      final reconnected = IntervalsIcu();
      await reconnected.load();
      expect(reconnected.signedIn, isTrue);
      expect(reconnected.autoPush, isFalse);

      await after.setAutoPush(true);
      SharedPreferences.setMockInitialValues({});
      final again = IntervalsIcu();
      await again.load();
      expect(again.autoPush, isTrue);
    }
  });

  test('the opt-out is kept on reconnect, and a load does not undo an opt-in', () async {
    FlutterSecureStorage.setMockInitialValues(
        {'intervals_icu_auth': '{"id":"i1","secret":"s","key":true}'});
    SharedPreferences.setMockInitialValues({'intervals_icu_auto_push': false});
    const s = FlutterSecureStorage();
    final ic = IntervalsIcu(client: MockClient((_) async => http.Response('{}', 200)));
    await ic.load();
    await ic.signOut();
    expect(await s.read(key: 'intervals_icu_auto_off'), isNull);
    await ic.saveApiKey('i1', 's');
    expect(await s.read(key: 'intervals_icu_auto_off'), '1');

    final loading = ic.load(); // reads the pref as off
    await ic.setAutoPush(true);
    await loading;
    expect(ic.autoPush, isTrue);
    expect(await s.read(key: 'intervals_icu_auto_off'), isNull);
  });

  test('a failed keychain read does not turn auto-push back on', () async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    final ic = IntervalsIcu(auth: const IntervalsAuth('i1', 's', apiKey: true))..autoPush = false;
    final prev = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = _ThrowOnDelete(prev, readThrows: true);
    addTearDown(() => FlutterSecureStoragePlatform.instance = prev);
    expect(await ic.load(), isFalse);
    expect(ic.signedIn, isTrue);
    expect(ic.autoPush, isFalse);
  });

  test('forgetStored still deletes the schedules when the bridge delete throws', () async {
    FlutterSecureStorage.setMockInitialValues({'hue.bridge': 'x', 'hue.schedules': '[]'});
    final prev = FlutterSecureStoragePlatform.instance;
    final deleted = <String>[];
    FlutterSecureStoragePlatform.instance = _ThrowOnDelete(prev, onDelete: deleted.add, only: 'hue.bridge');
    addTearDown(() => FlutterSecureStoragePlatform.instance = prev);
    await expectLater(HueBridge.forgetStored(), throwsA(isA<StateError>()));
    expect(deleted, contains('hue.schedules'));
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
}

class _ThrowOnDelete extends FlutterSecureStoragePlatform {
  _ThrowOnDelete(this._p, {this.onDelete, this.only, this.readThrows = false});
  final FlutterSecureStoragePlatform _p;
  final void Function(String)? onDelete;
  final String? only;
  final bool readThrows;
  @override
  Future<void> delete({required String key, required Map<String, String> options}) {
    onDelete?.call(key);
    if (only != null && key != only) return _p.delete(key: key, options: options);
    return Future.error(StateError('keychain'));
  }
  @override
  Future<bool> containsKey({required String key, required Map<String, String> options}) =>
      _p.containsKey(key: key, options: options);
  @override
  Future<void> deleteAll({required Map<String, String> options}) => _p.deleteAll(options: options);
  @override
  Future<String?> read({required String key, required Map<String, String> options}) =>
      readThrows ? Future.error(StateError('keychain')) : _p.read(key: key, options: options);
  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) =>
      _p.readAll(options: options);
  @override
  Future<void> write({required String key, required String value, required Map<String, String> options}) =>
      _p.write(key: key, value: value, options: options);
}
