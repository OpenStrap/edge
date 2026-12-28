import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'voice_http.dart';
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

/// Caps on what a pack may expand to, whatever its compressed size says.
const int kVoiceMaxEntries = 512;
const int kVoiceMaxEntryBytes = 2 * 1024 * 1024;
const int kVoiceMaxUnpackedBytes = 24 * 1024 * 1024;

/// Validates [zipBytes] and writes its files flat into [dest] (must exist).
/// Only `manifest.json` and flat `*.m4a` names are accepted; anything else
/// (paths, `..`, absolute, other types) rejects the whole pack. So does a
/// pack missing any clip in [kRequiredCues], or one that expands past the caps.
// ponytail: a header that lies about its size is only caught after that one
// entry inflates; stream-inflate with a limit if that ever matters.
@visibleForTesting
void extractVoiceZip(Uint8List zipBytes, Directory dest) {
  final Archive a;
  try {
    a = ZipDecoder().decodeBytes(zipBytes);
  } catch (_) {
    throw VoiceInstallException('not a valid zip');
  }
  if (a.files.length > kVoiceMaxEntries) throw VoiceInstallException('too many entries');
  var manifest = false;
  var declared = 0;
  final clips = <String>{};
  for (final f in a.files) {
    final n = f.name;
    if (!f.isFile || f.isSymbolicLink || n.contains('/') || n.contains(r'\') || n.contains('..')) {
      throw VoiceInstallException('unsafe entry: $n');
    }
    if (f.size > kVoiceMaxEntryBytes) throw VoiceInstallException('entry too large: $n');
    declared += f.size;
    if (declared > kVoiceMaxUnpackedBytes) throw VoiceInstallException('pack unpacks too large');
    if (n == 'manifest.json') {
      manifest = true;
    } else if (_flatM4a.hasMatch(n)) {
      clips.add(n.substring(0, n.length - 4));
    } else {
      throw VoiceInstallException('unexpected entry: $n');
    }
  }
  if (!manifest || clips.isEmpty) throw VoiceInstallException('pack is empty');
  for (final c in kRequiredCues) {
    if (!clips.contains(c)) throw VoiceInstallException('pack lacks the $c clip');
  }
  var written = 0;
  for (final f in a.files) {
    final bytes = f.content;
    written += bytes.length;
    if (bytes.length > kVoiceMaxEntryBytes || written > kVoiceMaxUnpackedBytes) {
      throw VoiceInstallException('pack unpacks too large');
    }
    File('${dest.path}/${f.name}').writeAsBytesSync(bytes, flush: true);
  }
}

/// Runs async jobs strictly one after another.
class _Chain {
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() f) {
    final prev = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return prev.then((_) => f()).whenComplete(done.complete);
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
  static const _overall = Duration(minutes: 5);

  final http.Client? _client;
  final Future<Directory> Function() _baseDir;
  bool _enabled = false;
  String? _activeId;
  final Map<String, VoicePack> _installed = {};
  final Set<String> _busy = {};
  String? _baseDirSync;
  bool _inited = false;
  // Bumped by reset(): an install that began earlier drops itself.
  int _epoch = 0;
  // Two chains. _fs serialises everything that touches the pack files (init,
  // install, update, remove, reset), which can take minutes. _prefs serialises
  // the short preference writes (enabled, active voice) so a toggle never
  // waits behind a download. _fs jobs may enter _prefs; never the reverse.
  final _fs = _Chain();
  final _prefs = _Chain();

  bool get enabled => _enabled;
  String? get activeId => _activeId;
  Set<String> get installedIds => Set.unmodifiable(_installed.keys);

  /// What is on disk, from the metadata written at install. Kept so a pack
  /// stays listed and removable when the catalog no longer has it.
  List<VoicePack> get installedPacks => List.unmodifiable(_installed.values);
  bool isInstalled(String id) => _installed.containsKey(id);
  int? installedVersion(String id) => _installed[id]?.version;

  Future<Directory> _voicesDir() async =>
      Directory('${(await _baseDir()).path}/voices');

  /// Prefs + a directory listing. No network.
  /// Idempotent once it has succeeded; a failed attempt is retried by the next
  /// call (and by install).
  Future<void> init() => _fs.run(_ensureInit);

  Future<void> _ensureInit() async {
    if (_inited) return;
    await _init();
    _inited = true;
  }

  Future<void> _init() async {
    final prefs = await SharedPreferences.getInstance();
    _baseDirSync = (await _baseDir()).path;
    // Through _prefs so a toggle made while this scan runs is not overwritten.
    await _prefs.run(() async {
      _enabled = prefs.getBool(_kEnabled) ?? false;
      _activeId = prefs.getString(_kActive);
    });
    _installed.clear();
    final root = await _voicesDir();
    if (root.existsSync()) {
      for (final e in root.listSync(followLinks: false)) {
        final id = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (e is Directory && id.startsWith('.old-')) {
          // An update died between its two renames: put the old pack back if
          // the new one never arrived, otherwise it is just garbage.
          final real = Directory('${root.path}/${id.substring(5)}');
          try {
            if (real.existsSync()) {
              await e.delete(recursive: true);
            } else {
              await e.rename(real.path);
              _installed[real.uri.pathSegments.where((s) => s.isNotEmpty).last] =
                  _readMeta(real, id.substring(5));
            }
          } catch (_) {}
        } else if (e is Directory && id.startsWith('.tmp-')) {
          // leftover from an interrupted install; awaited so it cannot race
          // an install that starts right after.
          try {
            await e.delete(recursive: true);
          } catch (_) {}
        } else if (e is Directory && File('${e.path}/manifest.json').existsSync()) {
          _installed[id] = _readMeta(e, id);
        }
      }
    }
    await _prefs.run(() async {
      if (_activeId != null && !_installed.containsKey(_activeId)) _activeId = null;
    });
    notifyListeners();
  }

  static final _metaBase = Uri.parse('https://voices.openstrap.org/v1/');

  VoicePack _readMeta(Directory d, String id) {
    try {
      final j = jsonDecode(File('${d.path}/meta.json').readAsStringSync());
      final p = VoicePack.fromJson(j as Map, _metaBase);
      if (p.id == id) return p;
    } catch (_) {}
    // No usable metadata: enough to list and remove it.
    final parts = id.split('-');
    return VoicePack(
      id: id,
      lang: parts.first,
      gender: parts.skip(1).join('-'),
      sha256: '',
      version: 0,
      clips: 0,
      bytes: 0,
      demoBytes: 0,
      packUrl: _metaBase,
      demoUrl: _metaBase,
    );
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

  /// Downloads and installs [p]. An update keeps the old copy until the new
  /// one is verified and swapped in. Every failure, including network and disk
  /// errors, surfaces as [VoiceInstallException].
  Future<void> install(VoicePack p, {void Function(double fraction)? onProgress}) async {
    if (!_busy.add(p.id)) return;
    final epoch = _epoch;
    try {
      await _fs.run(() => _install(p, epoch, onProgress));
    } on VoiceInstallException {
      rethrow;
    } catch (e) {
      // timeouts, sockets, redirects, disk: one error the screen can show
      throw VoiceInstallException('install failed: $e');
    } finally {
      _busy.remove(p.id);
    }
  }

  void _checkEpoch(int epoch) {
    if (epoch != _epoch) throw VoiceInstallException('cancelled by reset');
  }

  Future<void> _install(VoicePack p, int epoch, void Function(double)? onProgress) async {
    _checkEpoch(epoch);
    await _ensureInit();
    final own = _client == null;
    final c = _client ?? http.Client();
    Directory? tmp;
    Directory? old;
    try {
      final base = (await _baseDir()).path;
      _baseDirSync = base;
      final root = Directory('$base/voices')..createSync(recursive: true);
      tmp = Directory('${root.path}/.tmp-${p.id}');
      final zip = File('${tmp.path}/pack.zip');
      if (p.bytes <= 0 || p.bytes > kVoicePackMaxBytes) {
        throw VoiceInstallException('bad declared size');
      }
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      tmp.createSync(recursive: true);
      await _download(c, p, zip, onProgress, () => _checkEpoch(epoch));
      _checkEpoch(epoch);
      final unpacked = Directory('${tmp.path}/out')..createSync();
      extractVoiceZip(zip.readAsBytesSync(), unpacked);
      File('${unpacked.path}/meta.json').writeAsStringSync(jsonEncode(p.toJson()));
      zip.deleteSync();
      final dest = Directory('${root.path}/${p.id}');
      if (dest.existsSync()) {
        // Move the old copy aside rather than delete it: if the swap fails it
        // goes back, so a failed update never costs the installed voice.
        old = Directory('${root.path}/.old-${p.id}');
        if (old.existsSync()) old.deleteSync(recursive: true);
        dest.renameSync(old.path);
      }
      try {
        unpacked.renameSync(dest.path);
      } catch (_) {
        if (old != null && !dest.existsSync()) old.renameSync(dest.path);
        old = null;
        rethrow;
      }
      final isNew = !_installed.containsKey(p.id);
      _installed[p.id] = p;
      notifyListeners();
      // A first install becomes the voice when none is chosen; an update never
      // re-selects what the user switched off. The files are in place either
      // way: if the choice cannot be saved the pack simply is not active and
      // the row offers "Use this voice".
      if (isNew && !await _setActive(p.id, onlyIfNone: true)) {
        debugPrint('[voice] ${p.id} installed but not made active');
      }
    } finally {
      if (own) c.close();
      try {
        if (tmp != null && tmp.existsSync()) tmp.deleteSync(recursive: true);
        if (old != null && old.existsSync()) old.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  @visibleForTesting
  Future<void> downloadForTest(http.Client c, VoicePack p, File out) =>
      _download(c, p, out, null, () {});

  Future<void> _download(http.Client c, VoicePack p, File out,
      void Function(double)? onProgress, void Function() alive) async {
    final sw = Stopwatch()..start();
    final res = await voiceGet(c, p.packUrl, _timeout);
    final sink = out.openWrite();
    var got = 0;
    try {
      await for (final chunk in voiceBounded(res.stream, _timeout, _overall, sw)) {
        alive();
        got += chunk.length;
        if (got > p.bytes || got > kVoicePackMaxBytes) {
          throw VoiceInstallException('download larger than the catalog says');
        }
        sink.add(chunk);
        // Flush each chunk so a failing disk (full, gone) aborts now instead
        // of when the next network chunk happens to arrive.
        try {
          await sink.flush();
        } catch (e) {
          throw VoiceInstallException('could not write the download: $e');
        }
        onProgress?.call(got / p.bytes);
      }
      try {
        await sink.close();
      } catch (e) {
        throw VoiceInstallException('could not write the download: $e');
      }
    } catch (_) {
      // best effort: the temp dir is deleted by the caller either way
      unawaited(sink.close().then((_) {}, onError: (_) {}));
      rethrow;
    }
    if (got != p.bytes) throw VoiceInstallException('size mismatch');
    final sum = await sha256.bind(out.openRead()).first;
    if (sum.toString() != p.sha256) {
      throw VoiceInstallException('checksum mismatch');
    }
  }

  Future<void> remove(String id) => _fs.run(() async {
        final d = Directory('${(await _voicesDir()).path}/$id');
        if (d.existsSync()) d.deleteSync(recursive: true);
        _installed.remove(id);
        await _prefs.run(() async {
          if (_activeId == id) {
            // The files are gone, so memory stops pointing at them even if
            // the write fails (init drops a stale id on the next launch).
            _activeId = null;
            await _saveActive(null);
          }
        });
        notifyListeners();
      });

  /// Reset all data: forget the choice and delete every installed pack. An
  /// install already running is cancelled and finishes before this runs, so
  /// nothing lands after it.
  Future<void> reset() {
    _epoch++;
    return _fs.run(() async {
      _installed.clear();
      try {
        final root = await _voicesDir();
        if (root.existsSync()) root.deleteSync(recursive: true);
      } catch (e) {
        // Files may still be there: let the next init/install rescan.
        _inited = false;
        debugPrint('[voice] reset could not delete packs: $e');
      }
      await _prefs.run(() async {
        _enabled = false;
        _activeId = null;
        try {
          final p = await SharedPreferences.getInstance();
          await p.remove(_kEnabled);
          await p.remove(_kActive);
        } catch (e) {
          debugPrint('[voice] reset could not clear prefs: $e');
        }
      });
      notifyListeners();
    });
  }

  /// Switches the voice. Only touches preferences, so it never waits for a
  /// download. Memory follows the write, never leads it.
  Future<void> setActive(String? id) => _setActive(id);

  Future<bool> _setActive(String? id, {bool onlyIfNone = false}) =>
      _prefs.run(() async {
        if (onlyIfNone && _activeId != null) return true;
        if (id != null && !_installed.containsKey(id)) return false;
        if (!await _saveActive(id)) return false;
        if (id != null && !_installed.containsKey(id)) {
          // removed while the write was in flight: put the old choice back
          await _saveActive(_activeId);
          return false;
        }
        _activeId = id;
        notifyListeners();
        return true;
      });

  /// How often the switch was set, counted when asked for: an install that
  /// ends later must not undo a choice made while it ran.
  int get enabledChoices => _enabledChoices;
  int _enabledChoices = 0;

  /// Persists first; the in-memory switch follows only if the write held, so
  /// the screen never shows a state the next launch would not restore.
  Future<void> setEnabled(bool on) {
    _enabledChoices++;
    return _prefs.run(() async {
        try {
          final ok = await (await SharedPreferences.getInstance()).setBool(_kEnabled, on);
          if (ok) _enabled = on;
        } catch (e) {
          debugPrint('[voice] could not save enabled: $e');
        }
        notifyListeners();
      });
  }

  Future<bool> _saveActive(String? id) async {
    try {
      final p = await SharedPreferences.getInstance();
      return id == null ? await p.remove(_kActive) : await p.setString(_kActive, id);
    } catch (e) {
      debugPrint('[voice] could not save active voice: $e');
      return false;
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
