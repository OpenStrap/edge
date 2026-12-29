// The 3D exercise clips on this phone. [sync] fetches the ones it is told are
// wanted and deletes every file no wanted clip needs. It has no progress and no
// errors to show: a clip is either ready or the app goes on without it.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../voice/voice_http.dart';

/// Files of one version belong together, and never change on the host.
const kClipVersion = 'f28f0b3';
final Uri kClipBase = Uri.parse('https://exercises.openstrap.org/v1/$kClipVersion/');

/// The largest file is under 1.5 MB.
const kClipMaxFileBytes = 4 * 1024 * 1024;

final _safeName = RegExp(r'^[A-Za-z0-9_-]+$');

/// What a clip needs besides itself, as paths on the host and on the phone.
/// [clip] is the unpacked file. Names become paths, so they are checked.
Set<String> clipNeeds(Uint8List clip) {
  if (clip.length < 16 || latin1.decode(Uint8List.sublistView(clip, 0, 4)) != 'TTF1') {
    throw const FormatException('not a clip');
  }
  final start = ByteData.sublistView(clip).getUint32(4, Endian.little);
  if (start < 16 || start > clip.length) throw const FormatException('damaged clip');
  final h = jsonDecode(utf8.decode(Uint8List.sublistView(clip, 8, start)));
  if (h is! Map) throw const FormatException('damaged clip');
  String safe(Object? name) =>
      name is String && _safeName.hasMatch(name) ? name : throw const FormatException('bad name');
  List<Object?> list(String key) => switch (h[key]) {
        null => const [],
        final List<Object?> v => v,
        _ => throw const FormatException('damaged clip'),
      };
  final rig = safe(h['rig']);
  final equipment = [
    ?h['prop'],
    ?h['stationary'],
    for (final p in list('pieces')) p is List && p.isNotEmpty ? p.first : null,
    ...list('rigid'),
  ].map(safe);
  return {
    'rigs/$rig.json.gz',
    'rigs/$rig.bin.gz',
    'skins/${rig.endsWith('-male') ? 'male' : 'female'}.jpg',
    for (final e in equipment) ...['equipment/$e.json.gz', 'equipment/$e.bin.gz'],
  };
}

class ClipStore extends ChangeNotifier {
  ClipStore({http.Client? client, Future<Directory> Function()? baseDir})
      : _client = client,
        _baseDir = baseDir ?? getApplicationCacheDirectory;

  static final ClipStore instance = ClipStore();

  final http.Client? _client;

  /// The cache: not in backups, and the system may clear it.
  final Future<Directory> Function() _baseDir;

  Directory? _dir;
  Set<String> _ready = {};
  Future<void> _queue = Future.value();

  /// Counts [sync] calls and resets: work from before the last one is stale.
  int _turn = 0, _resets = 0;

  /// The client of the sync that is downloading, closed by [reset].
  http.Client? _fetching;

  /// Folder of the files, once known.
  Directory? get dir => _dir;

  /// Whether [clip] (`barbell-squat-male`) and all it needs are on the phone.
  bool isReady(String clip) => _ready.contains(clip);

  /// Makes the phone hold the [wanted] clips and nothing else. Fetches in the
  /// order given. Never throws; what is missing is tried again next time.
  Future<void> sync(Set<String> wanted) {
    final turn = ++_turn, resets = _resets;
    return _queue = _queue.then((_) async {
      if (turn != _turn || resets != _resets) return; // a newer set waits
      try {
        await _sync(wanted, () => resets != _resets);
      } catch (e) {
        debugPrint('[clips] sync stopped: $e');
      }
    });
  }

  /// Deletes everything. A download on its way is thrown away.
  Future<void> reset() {
    _resets++;
    _fetching?.close(); // or a stalled file holds the reset up
    return _queue = _queue.then((_) async {
      _set({});
      try {
        final root = Directory('${(await _baseDir()).path}/exercise_clips');
        if (await root.exists()) await root.delete(recursive: true);
      } catch (e) {
        debugPrint('[clips] reset failed: $e');
      }
    });
  }

  void _set(Set<String> ready) {
    if (setEquals(ready, _ready)) return;
    _ready = ready;
    notifyListeners();
  }

  static String _clipPath(String clip) => 'clips/$clip.bin.gz';

  File _file(String path) => File('${_dir!.path}/$path');

  Future<void> _sync(Set<String> wanted, bool Function() stale) async {
    final root = Directory('${(await _baseDir()).path}/exercise_clips');
    _dir = Directory('${root.path}/$kClipVersion');

    // What is here.
    final needs = <String, Set<String>>{};
    for (final clip in wanted) {
      final file = _file(_clipPath(clip));
      if (!await file.exists()) continue;
      try {
        needs[clip] = clipNeeds(_unpack(await file.readAsBytes()));
      } on FormatException {
        // Damaged: not kept below, so it goes and comes again.
      }
    }
    Future<bool> complete(String clip) async {
      for (final path in needs[clip] ?? const <String>{}) {
        if (!await _file(path).exists()) return false;
      }
      return needs.containsKey(clip);
    }

    final ready = {for (final c in wanted) if (await complete(c)) c};
    if (stale()) return;
    _set(ready);

    // What can go: other versions, clips no longer wanted, half-written files.
    final keep = {for (final e in needs.entries) ...[_clipPath(e.key), ...e.value]};
    if (await root.exists()) {
      await for (final f in root.list(recursive: true, followLinks: false)) {
        if (f is! File) continue;
        final path = f.path.replaceAll(r'\', '/');
        if (!keep.any((k) => path == '${_dir!.path}/$k')) await f.delete();
      }
    }

    if (ready.length == wanted.length) return;
    final client = _client ?? http.Client();
    if (_client == null) _fetching = client;
    try {
      for (final clip in wanted) {
        if (ready.contains(clip)) continue;
        try {
          if (!needs.containsKey(clip)) {
            final bytes = await _fetch(client, _clipPath(clip), stale);
            needs[clip] = clipNeeds(_unpack(bytes));
          }
          for (final path in needs[clip]!) {
            if (!await _file(path).exists()) await _fetch(client, path, stale);
          }
        } on VoiceHttpException catch (e) {
          debugPrint('[clips] $clip skipped: $e');
          continue;
        } on FormatException catch (e) {
          debugPrint('[clips] $clip skipped: $e');
          continue;
        }
        _set({..._ready, clip});
      }
    } finally {
      _fetching = null;
      if (_client == null) client.close();
    }
  }

  static Uint8List _unpack(List<int> bytes) => Uint8List.fromList(gzip.decode(bytes));

  /// Checks a file before it gets its name, so a file here is a whole one.
  Future<Uint8List> _fetch(http.Client client, String path, bool Function() stale) async {
    void check() => stale() ? throw StateError('reset') : null;
    check();
    final bytes = await voiceGetBytes(client, kClipBase.resolve(path),
        maxBytes: kClipMaxFileBytes, timeout: const Duration(seconds: 30));
    if (path.endsWith('.gz')) {
      final plain = _unpack(bytes);
      if (path.startsWith('clips/')) clipNeeds(plain);
    }
    check();
    final file = _file(path), tmp = File('${file.path}.tmp');
    await file.parent.create(recursive: true);
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(file.path);
    return bytes;
  }
}
