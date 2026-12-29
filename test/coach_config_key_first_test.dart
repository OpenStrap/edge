// A refused keychain write must not leave the old key bound to a new endpoint:
// save() used to commit the base URL before the key, so a throw left
// apiBase = B with apiKey = A's key.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';
import 'package:openstrap_edge/coach/coach_config.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final keychain = <String, String>{};
  var refuse = false;

  setUp(() {
    keychain.clear();
    refuse = false;
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      final args = (call.arguments as Map?) ?? const {};
      if (refuse && (call.method == 'write' || call.method == 'delete')) {
        throw PlatformException(code: 'refused');
      }
      switch (call.method) {
        case 'read':
          return keychain[args['key']];
        case 'write':
          keychain[args['key'] as String] = args['value'] as String;
        case 'delete':
          keychain.remove(args['key']);
        case 'containsKey':
          return keychain.containsKey(args['key']);
      }
      return null;
    });
  });

  tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  for (final newKey in ['sk-b', '']) {
    test('refused key ${newKey.isEmpty ? 'delete' : 'write'} keeps the old endpoint',
        () async {
      final cfg = CoachConfig();
      await cfg.save(baseUrl: 'https://a.example.com/v1', apiKey: 'sk-a');
      refuse = true;
      await expectLater(
        cfg.save(baseUrl: 'https://b.example.com/v1', apiKey: newKey),
        throwsA(isA<PlatformException>()),
      );
      expect(cfg.apiBase, contains('a.example.com'));
      expect(cfg.apiKey, 'sk-a');
    });
  }

  test('an endpoint that cannot be stored leaves no key beside the old one',
      () async {
    await CoachConfig().save(
        baseUrl: 'https://a.example.com/v1', apiKey: 'sk-a');
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _RefusesEndpoint();
    final cfg = CoachConfig();
    await expectLater(
      cfg.save(baseUrl: 'https://b.example.com/v1', apiKey: 'sk-b'),
      throwsA(isA<StateError>()),
    );
    expect(cfg.apiBase, isNot(contains('b.example.com')));
    expect(cfg.apiKey, isNull);
    expect(keychain.values, isEmpty);
  });

  for (final newKey in ['sk-a', 'sk-b']) {
    test('an endpoint that cannot be stored keeps the saved key ($newKey sent)',
        () async {
      final store = _RefusesEndpoint()..on = false;
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = store;
      final cfg = CoachConfig();
      await cfg.save(baseUrl: 'https://a.example.com/v1', apiKey: 'sk-a');
      store.on = true;
      await expectLater(
        cfg.save(baseUrl: 'https://b.example.com/v1', apiKey: newKey),
        throwsA(isA<StateError>()),
      );
      expect(cfg.apiBase, contains('a.example.com'));
      expect(cfg.apiKey, 'sk-a');
      expect(keychain.values, ['sk-a']);
      // Same process: the refused endpoint must not come back from the cache.
      final again = CoachConfig();
      await again.load();
      expect(again.apiBase, contains('a.example.com'));
    });
  }

  for (final fails in [true, false]) {
    test('a load ${fails ? 'after a failed' : 'during the'} undo keeps the saved endpoint',
        () async {
      final store = _RefusesEndpoint()..on = false;
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = store;
      final cfg = CoachConfig();
      await cfg.save(baseUrl: 'https://a.example.com/v1', apiKey: 'sk-a');
      var during = '';
      store
        ..on = true
        ..onRead = () async {
          await cfg.load();
          during = cfg.apiBase;
          if (fails) throw StateError('unreadable');
        };
      await expectLater(
        cfg.save(baseUrl: 'https://b.example.com/v1'),
        throwsA(isA<StateError>()),
      );
      await cfg.load();
      expect(during, contains('a.example.com'));
      expect(cfg.apiBase, contains('a.example.com'));
      expect(cfg.apiKey, 'sk-a');
    });
  }

  test('a save made during an undo wins, key and endpoint', () async {
    final store = _RefusesEndpoint()..on = false;
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = store;
    final cfg = CoachConfig();
    await cfg.save(baseUrl: 'https://a.example.com/v1', apiKey: 'sk-a');
    late Future<void> newer;
    store
      ..on = true
      ..onRead = () async {
        store
          ..on = false
          ..onRead = null;
        newer = cfg.save(baseUrl: 'https://c.example.com/v1', apiKey: 'sk-c');
        await pumpEventQueue();
      };
    await expectLater(
      cfg.save(baseUrl: 'https://b.example.com/v1', apiKey: 'sk-b'),
      throwsA(isA<StateError>()),
    );
    await newer;
    expect(cfg.apiBase, contains('c.example.com'));
    expect(cfg.apiKey, 'sk-c');
    expect(keychain.values, ['sk-c']);
  });

  test('a refused endpoint leaves a key read meanwhile alone', () async {
    final store = _RefusesEndpoint()..on = false;
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = store;
    await CoachConfig()
        .save(baseUrl: 'https://a.example.com/v1', apiKey: 'sk-a');
    final cfg = CoachConfig();
    store
      ..on = true
      ..beforeRefuse = cfg.load;
    await expectLater(
      cfg.save(baseUrl: 'https://b.example.com/v1'),
      throwsA(isA<StateError>()),
    );
    expect(cfg.apiKey, 'sk-a');
    expect(keychain.values, ['sk-a']);
  });

  test('a new key the keychain will not give back is not used', () async {
    final store = _RefusesEndpoint()..on = false;
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = store;
    final cfg = CoachConfig();
    await cfg.save(baseUrl: 'https://a.example.com/v1', apiKey: 'sk-a');
    store
      ..on = true
      ..onRefuse = () => refuse = true;
    await expectLater(
      cfg.save(baseUrl: 'https://b.example.com/v1', apiKey: 'sk-b'),
      throwsA(isA<StateError>()),
    );
    expect(cfg.apiBase, contains('a.example.com'));
    expect(cfg.apiKey, isNull);
  });
}

class _RefusesEndpoint extends InMemorySharedPreferencesStore {
  _RefusesEndpoint() : super.empty();
  bool on = true;
  void Function()? onRefuse;
  Future<void> Function()? beforeRefuse;

  /// Runs before the preferences are read again.
  Future<void> Function()? onRead;
  @override
  Future<Map<String, Object>> getAllWithParameters(
      GetAllParameters parameters) async {
    await onRead?.call();
    return super.getAllWithParameters(parameters);
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (on && key.endsWith('coach_base_url')) {
      onRefuse?.call();
      await beforeRefuse?.call();
      return false;
    }
    return super.setValue(valueType, key, value);
  }
}
