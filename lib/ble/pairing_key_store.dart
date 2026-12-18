import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// FIRST-UNLOCK, not the plugin's default WHEN-UNLOCKED. This app is
/// relaunched in the background constantly (BGProcessingTask, the BLE restore
/// central waking on a link drop) and those relaunches routinely happen while
/// the phone is LOCKED, i.e. exactly when a `whenUnlocked` item cannot be read.
/// A background sync that read nothing would conclude the device is unpaired.
const IOSOptions _kApple = IOSOptions(
  accessibility: KeychainAccessibility.first_unlock,
);
const MacOsOptions _kMacos = MacOsOptions(
  accessibility: KeychainAccessibility.first_unlock,
);
const FlutterSecureStorage _secure = FlutterSecureStorage();

/// One device family's pairing keys in the keychain/keystore. Items are named
/// `<prefix>:<deviceId>`, suffixed with the MINTED device id, never the BLE
/// remote id (that rotates). [tag] only labels log lines.
class PairingKeyStore {
  const PairingKeyStore(this.prefix, this.tag);
  final String prefix;
  final String tag;

  String _item(String id) => '$prefix:$id';

  /// The stored key, null when none. THROWS when the keychain is unreadable,
  /// for callers that must not overwrite a key they could not see.
  Future<List<int>?> readOrThrow(String id) async {
    final hex = await _secure.read(
        key: _item(id), iOptions: _kApple, mOptions: _kMacos);
    return hex == null ? null : _unhex(hex);
  }

  /// Like [readOrThrow] but a locked keychain reads as "no key": there is
  /// nothing for the user to redo and the next unlocked run reads it fine.
  Future<List<int>?> read(String id) async {
    try {
      return await readOrThrow(id);
    } catch (e) {
      debugPrint('[$tag] the keychain was unavailable: $e');
      return null;
    }
  }

  Future<void> write(String id, List<int> key) => _secure.write(
        key: _item(id),
        value: key.map((x) => x.toRadixString(16).padLeft(2, '0')).join(),
        iOptions: _kApple,
        mOptions: _kMacos,
      );

  /// Best-effort delete of one key.
  Future<void> drop(String id) async {
    try {
      await _secure.delete(key: _item(id), iOptions: _kApple, mOptions: _kMacos);
    } catch (e) {
      debugPrint('[$tag] could not drop the stored key: $e');
    }
  }

  /// Delete [ids] plus every stored key of this family found by prefix (a key
  /// orphaned by a crash mid-pair has no `device` row). False when any key may
  /// remain: the keychain was unreadable or a delete threw.
  Future<bool> dropAll(Iterable<String> ids) async {
    final head = _item('');
    final items = {for (final id in ids) _item(id)};
    var complete = true;
    try {
      final all = await _secure.readAll(iOptions: _kApple, mOptions: _kMacos);
      items.addAll(all.keys.where((k) => k.startsWith(head)));
    } catch (e) {
      complete = false;
      debugPrint('[$tag] could not list stored keys: $e');
    }
    for (final item in items) {
      try {
        await _secure.delete(key: item, iOptions: _kApple, mOptions: _kMacos);
      } catch (e) {
        complete = false;
        debugPrint('[$tag] could not drop a stored key: $e');
      }
    }
    return complete;
  }
}

List<int>? _unhex(String s) {
  if (s.length.isOdd || s.isEmpty) return null;
  final out = <int>[];
  for (var i = 0; i + 1 < s.length; i += 2) {
    final v = int.tryParse(s.substring(i, i + 2), radix: 16);
    if (v == null) return null;
    out.add(v);
  }
  return out;
}
