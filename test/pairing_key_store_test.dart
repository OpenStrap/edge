// Differential check: PairingKeyStore against the hand-written per-family code
// it replaced, kept here as the oracle.
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/pairing_key_store.dart';

const _apple = IOSOptions(accessibility: KeychainAccessibility.first_unlock);
const _mac = MacOsOptions(accessibility: KeychainAccessibility.first_unlock);
const _s = FlutterSecureStorage();

List<int>? _unhexOld(String s) {
  if (s.length.isOdd || s.isEmpty) return null;
  final out = <int>[];
  for (var i = 0; i + 1 < s.length; i += 2) {
    final v = int.tryParse(s.substring(i, i + 2), radix: 16);
    if (v == null) return null;
    out.add(v);
  }
  return out;
}

class _Old {
  _Old(this.prefix, this.tag);
  final String prefix, tag;
  String item(String id) => '$prefix:$id';

  Future<bool> dropStoredKeys(Iterable<String> ids) async {
    final p = item('');
    final items = {for (final id in ids) item(id)};
    var complete = true;
    try {
      final all = await _s.readAll(iOptions: _apple, mOptions: _mac);
      items.addAll(all.keys.where((k) => k.startsWith(p)));
    } catch (e) {
      complete = false;
      debugPrint('[$tag] could not list stored keys: $e');
    }
    for (final i in items) {
      try {
        await _s.delete(key: i, iOptions: _apple, mOptions: _mac);
      } catch (e) {
        complete = false;
        debugPrint('[$tag] could not drop a stored key: $e');
      }
    }
    return complete;
  }

  Future<List<int>?> readKey(String id) async {
    try {
      final hex = await _s.read(key: item(id), iOptions: _apple, mOptions: _mac);
      return hex == null ? null : _unhexOld(hex);
    } catch (e) {
      return null;
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const store = PairingKeyStore('oura_pairing_key', 'oura');
  final old = _Old('oura_pairing_key', 'oura');
  final rnd = Random(7);

  String hexOf(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  // Must run before any setMockInitialValues: that swaps the platform out.
  test('failures: dropAll false, drop swallowed, read null, readOrThrow throws',
      () async {
    const ch = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            ch, (c) async => throw PlatformException(code: 'x'));
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, null));
    expect(await store.dropAll(['a']), await old.dropStoredKeys(['a']));
    expect(await store.dropAll(['a']), isFalse);
    await store.drop('a');
    expect(await store.read('a'), isNull);
    expect(() => store.readOrThrow('a'), throwsA(anything));
  });

  test('dropAll matches the old sweep on random keychains', () async {
    for (var n = 0; n < 300; n++) {
      final init = <String, String>{};
      for (var i = rnd.nextInt(8); i > 0; i--) {
        final pfx = ['oura_pairing_key', 'miband234_pairing_key', 'other']
            [rnd.nextInt(3)];
        init['$pfx:id${rnd.nextInt(6)}'] = 'aa';
      }
      final ids = [for (var i = rnd.nextInt(4); i > 0; i--) 'id${rnd.nextInt(8)}'];
      FlutterSecureStorage.setMockInitialValues(Map.of(init));
      final a = await old.dropStoredKeys(ids);
      final left1 = await _s.readAll();
      FlutterSecureStorage.setMockInitialValues(Map.of(init));
      final b = await store.dropAll(ids);
      final left2 = await _s.readAll();
      expect(b, a);
      expect(left2, left1);
    }
    // empty
    FlutterSecureStorage.setMockInitialValues({});
    expect(await store.dropAll(const []), isTrue);
  });

  test('read, write and malformed values match the old code', () async {
    FlutterSecureStorage.setMockInitialValues({
      'oura_pairing_key:odd': 'abc',
      'oura_pairing_key:empty': '',
      'oura_pairing_key:bad': 'zz',
    });
    for (final id in ['odd', 'empty', 'bad', 'missing']) {
      expect(await store.read(id), await old.readKey(id), reason: id);
    }
    for (var n = 0; n < 200; n++) {
      final k = List<int>.generate(16, (_) => rnd.nextInt(256));
      await store.write('d$n', k);
      expect(await _s.read(key: 'oura_pairing_key:d$n'), hexOf(k));
      expect(await store.read('d$n'), k);
      expect(await store.readOrThrow('d$n'), k);
    }
  });

}
