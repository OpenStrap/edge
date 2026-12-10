import 'dart:async';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'voice_models.dart';

/// Hard cap on a pack download, on top of the size the catalog declares.
const int kVoicePackMaxBytes = 20 * 1024 * 1024;

class VoiceInstallException implements Exception {
  final String message;
  VoiceInstallException(this.message);
  @override
  String toString() => 'VoiceInstallException: $message';
}

final _flatM4a = RegExp(r'^[A-Za-z0-9_-]+\.m4a$');

/// Validates [zipBytes] and writes its files flat into [dest] (must exist).
/// Only `manifest.json` and flat `*.m4a` names are accepted; anything else
/// (paths, `..`, absolute, other types) rejects the whole pack.
@visibleForTesting
void extractVoiceZip(Uint8List zipBytes, Directory dest) {
  final Archive a;
  try {
    a = ZipDecoder().decodeBytes(zipBytes);
  } catch (_) {
    throw VoiceInstallException('not a valid zip');
  }
  var manifest = false;
  var clips = 0;
  for (final f in a.files) {
    final n = f.name;
    if (!f.isFile || f.isSymbolicLink || n.contains('/') || n.contains(r'\') || n.contains('..')) {
      throw VoiceInstallException('unsafe entry: $n');
    }
    if (n == 'manifest.json') {
      manifest = true;
    } else if (_flatM4a.hasMatch(n)) {
      clips++;
    } else {
      throw VoiceInstallException('unexpected entry: $n');
    }
  }
  if (!manifest || clips == 0) throw VoiceInstallException('pack is empty');
  for (final f in a.files) {
    File('${dest.path}/${f.name}').writeAsBytesSync(f.content, flush: true);
  }
}

class VoiceStore extends ChangeNotifier {
  VoiceStore({http.Client? client, Future<Directory> Function()? baseDir})
      : _client = client,
        _baseDir = baseDir ?? getApplicationSupportDirectory;

  static final VoiceStore instance = VoiceStore();

  static const _kEnabled = 'voice_enabled';
  static const _kActive = 'voice_active';
  static const _timeout = Duration(seconds: 30);

  final http.Client? _client;
  final Future<Directory> Function() _baseDir;
  bool _enabled = false;
  String? _activeId;
  final Set<String> _installed = {};
  final Set<String> _busy = {};

  bool get enabled => _enabled;
  String? get activeId => _activeId;
  Set<String> get installedIds => Set.unmodifiable(_installed);
  bool isInstalled(String id) => _installed.contains(id);

  Future<Directory> _voicesDir() async =>
      Directory('${(await _baseDir()).path}/voices');

  /// Prefs + a directory listing. No network.
  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    _baseDirSync = (await _baseDir()).path;
    _enabled = prefs.getBool(_kEnabled) ?? false;
    _activeId = prefs.getString(_kActive);
    _installed.clear();
    final root = await _voicesDir();
    if (root.existsSync()) {
      for (final e in root.listSync(followLinks: false)) {
        final id = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (e is Directory && File('${e.path}/manifest.json').existsSync()) {
          _installed.add(id);
        } else if (e is Directory && id.startsWith('.tmp-')) {
          // leftover from an interrupted install
          unawaited(e.delete(recursive: true).catchError((_) => e));
        }
      }
    }
    if (_activeId != null && !_installed.contains(_activeId)) _activeId = null;
    notifyListeners();
  }

  /// File for [cueId] in the active pack, or null if voice is off, no pack is
  /// active, or the clip is missing.
  File? cueFile(String cueId) {
    if (!_enabled || _activeId == null) return null;
    if (!RegExp(r'^[a-z0-9_]+$').hasMatch(cueId)) return null;
    final base = _baseDirSync;
    if (base == null) return null;
    final f = File('$base/voices/$_activeId/$cueId.m4a');
    return f.existsSync() ? f : null;
  }

  String? _baseDirSync;

  Future<void> install(VoicePack p, {void Function(double fraction)? onProgress}) async {
    if (!_busy.add(p.id)) return;
    final base = (await _baseDir()).path;
    _baseDirSync = base;
    final root = Directory('$base/voices')..createSync(recursive: true);
    final tmp = Directory('${root.path}/.tmp-${p.id}');
    final zip = File('${tmp.path}/pack.zip');
    final own = _client == null;
    final c = _client ?? http.Client();
    try {
      if (p.bytes <= 0 || p.bytes > kVoicePackMaxBytes) {
        throw VoiceInstallException('bad declared size');
      }
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      tmp.createSync(recursive: true);
      await _download(c, p, zip, onProgress);
      final unpacked = Directory('${tmp.path}/out')..createSync();
      extractVoiceZip(zip.readAsBytesSync(), unpacked);
      zip.deleteSync();
      final dest = Directory('${root.path}/${p.id}');
      if (dest.existsSync()) dest.deleteSync(recursive: true);
      unpacked.renameSync(dest.path);
      _installed.add(p.id);
      if (_activeId == null) {
        _activeId = p.id;
        await _saveActive();
      }
      notifyListeners();
    } finally {
      _busy.remove(p.id);
      if (own) c.close();
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  Future<void> _download(http.Client c, VoicePack p, File out,
      void Function(double)? onProgress) async {
    final res = await c.send(http.Request('GET', p.packUrl)).timeout(_timeout);
    if (res.statusCode != 200) {
      throw VoiceInstallException('download failed (${res.statusCode})');
    }
    final sink = out.openWrite();
    var got = 0;
    try {
      await for (final chunk in res.stream.timeout(_timeout)) {
        got += chunk.length;
        if (got > p.bytes || got > kVoicePackMaxBytes) {
          throw VoiceInstallException('download larger than the catalog says');
        }
        sink.add(chunk);
        onProgress?.call(got / p.bytes);
      }
    } finally {
      await sink.close();
    }
    if (got != p.bytes) throw VoiceInstallException('size mismatch');
    final sum = await sha256.bind(out.openRead()).first;
    if (sum.toString() != p.sha256) {
      throw VoiceInstallException('checksum mismatch');
    }
  }

  Future<void> remove(String id) async {
    final d = Directory('${(await _voicesDir()).path}/$id');
    if (d.existsSync()) d.deleteSync(recursive: true);
    _installed.remove(id);
    if (_activeId == id) {
      _activeId = null;
      await _saveActive();
    }
    notifyListeners();
  }

  Future<void> setActive(String? id) async {
    if (id != null && !_installed.contains(id)) return;
    _activeId = id;
    await _saveActive();
    notifyListeners();
  }

  Future<void> setEnabled(bool on) async {
    _enabled = on;
    (await SharedPreferences.getInstance()).setBool(_kEnabled, on);
    notifyListeners();
  }

  Future<void> _saveActive() async {
    final p = await SharedPreferences.getInstance();
    if (_activeId == null) {
      await p.remove(_kActive);
    } else {
      await p.setString(_kActive, _activeId!);
    }
  }

  Future<int> bytesOnDisk(String id) async {
    final d = Directory('${(await _voicesDir()).path}/$id');
    if (!d.existsSync()) return 0;
    var n = 0;
    for (final e in d.listSync(recursive: true)) {
      if (e is File) n += e.lengthSync();
    }
    return n;
  }
}
