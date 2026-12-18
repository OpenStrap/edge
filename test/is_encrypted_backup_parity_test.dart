import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/import/backup_crypto.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';

// old hand-written comparison, kept as the oracle
bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Future<bool> _oldIsEncryptedBackup(String path) async {
  try {
    final raf = await File(path).open();
    try {
      return _sameBytes(await raf.read(kBackupMagic.length), kBackupMagic);
    } finally {
      await raf.close();
    }
  } catch (_) {
    return false;
  }
}

void main() {
  test('isEncryptedBackup matches the old byte compare', () async {
    final dir = Directory.systemTemp.createTempSync('osbk_parity');
    addTearDown(() => dir.deleteSync(recursive: true));
    final rnd = Random(7);
    final cases = <List<int>>[
      [],
      [0x4f],
      [0x4f, 0x53, 0x42],
      kBackupMagic,
      [...kBackupMagic, 1, 2, 3],
      [0x4f, 0x53, 0x42, 0x4c],
      [0x00, 0x53, 0x42, 0x4b],
      [0xff, 0xff, 0xff, 0xff],
      for (var i = 0; i < 300; i++)
        [
          for (var j = 0; j < rnd.nextInt(8); j++)
            i.isEven && j < 4 ? kBackupMagic[j] : rnd.nextInt(256)
        ],
    ];
    for (var i = 0; i < cases.length; i++) {
      final f = File('${dir.path}/f$i')..writeAsBytesSync(cases[i]);
      expect(await isEncryptedBackup(f.path), await _oldIsEncryptedBackup(f.path),
          reason: 'case $i ${cases[i]}');
    }
    final missing = '${dir.path}/nope';
    expect(await isEncryptedBackup(missing), false);
    expect(await _oldIsEncryptedBackup(missing), false);
    expect(await isEncryptedBackup(dir.path), await _oldIsEncryptedBackup(dir.path));
  });
}
