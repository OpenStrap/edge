// Simple append-only file logger for field debugging.
//
// Writes to the app's external files dir on Android so it can be pulled with a
// plain `adb pull` (no run-as needed):
//   /storage/emulated/0/Android/data/wtf.openstrap.openstrap_edge/files/openstrap_sync.log
//
// Bounded: rotates to a single .1 sibling at [_maxBytes] so a 24/7 headless
// process can't grow it without limit, and appends WITHOUT a per-line fsync —
// AppState routes every log line here, so `flush: true` was a full
// open→write→fsync→close flash cycle per line, around the clock. The page
// cache still lands the line on process crash; only a hard power loss can drop
// the last few lines of a diagnostics log, which is an acceptable trade.

import 'dart:io';
import 'package:path_provider/path_provider.dart';

class FileLog {
  static File? _file;

  static const int _maxBytes = 2 * 1024 * 1024;
  // ponytail: the size check stats the file only once every 128 writes, so the
  // log can overshoot _maxBytes by a burst's worth of lines before rotating.
  static const int _sizeCheckEvery = 128;
  static int _writesSinceCheck = 0;

  // Every caller awaits the same resolution, so lines written while the
  // directory lookup is still in flight wait for it instead of being dropped.
  static Future<void>? _init;

  static Future<void> _ensure() => _init ??= _resolve();

  static Future<void> _resolve() async {
    try {
      // External storage exists only on Android; on iOS the call throws, and
      // this catch used to switch the log off there entirely.
      final dir = (Platform.isAndroid ? await getExternalStorageDirectory() : null) ??
          await getApplicationDocumentsDirectory();
      _file = File('${dir.path}/openstrap_sync.log');
    } catch (_) {
      _file = null;
    }
  }

  // Writes run one at a time: append mode seeks to the end on open, so two
  // unawaited writes in flight together land at the same offset and one line
  // overwrites the other. _append never throws, so the chain never breaks.
  static Future<void> _tail = Future.value();

  // ponytail: a stalled disk drops new lines past _maxPending instead of
  // queueing them forever; diagnostics only, so losing the overflow is fine.
  static const int _maxPending = 1000;
  static int _pending = 0;

  static Future<void> write(String line) {
    if (_pending >= _maxPending) return _tail;
    _pending++;
    return _tail = _tail.then((_) => _append(line)).whenComplete(() => _pending--);
  }

  static Future<void> _append(String line) async {
    await _ensure();
    final f = _file;
    if (f == null) return;
    try {
      if (_writesSinceCheck++ % _sizeCheckEvery == 0) {
        await _rotateIfNeeded(f);
      }
      await f.writeAsString('$line\n', mode: FileMode.append);
    } catch (_) {}
  }

  /// One-file rotation: current → .1 (replacing any previous .1), and the next
  /// append recreates the live file. Keeps at most ~2×[_maxBytes] on disk.
  static Future<void> _rotateIfNeeded(File f) async {
    try {
      if (!await f.exists() || await f.length() < _maxBytes) return;
      final old = File('${f.path}.1');
      if (await old.exists()) await old.delete();
      await f.rename('${f.path}.1');
    } catch (_) {}
  }

  static Future<String?> path() async {
    await _ensure();
    return _file?.path;
  }

  /// Queued behind the lines already waiting, so none of them lands (or
  /// rotates the old file back in) after the clear.
  static Future<void> clear() => _tail = _tail.then((_) => _clear());

  static Future<void> _clear() async {
    await _ensure();
    final f = _file;
    if (f == null) return;
    try {
      await f.writeAsString('');
    } catch (_) {}
    try {
      final old = File('${f.path}.1');
      if (await old.exists()) await old.delete();
    } catch (_) {}
  }
}
