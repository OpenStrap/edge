// Free space on a volume, from the platform.
//
// VACUUM and backup extraction both need a second copy on disk, so neither
// should consume the space the rest of the app needs to keep working.

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:sqflite/sqflite.dart' show getDatabasesPath;

const MethodChannel _channel = MethodChannel('openstrap/storage');

/// Test seam: when set, answers instead of the platform.
@visibleForTesting
Future<int?> Function()? debugFreeDiskBytes;

/// Bytes free for the app on [path]'s volume (the database's by default), or
/// null when the platform cannot say. Callers must handle unknown capacity.
Future<int?> freeDiskBytes({String? path}) async {
  final override = debugFreeDiskBytes;
  if (override != null) return override();
  try {
    final v = await _channel.invokeMethod<Object?>('freeBytes', {
      'path': path ?? await getDatabasesPath(),
    });
    return v is num ? v.toInt() : null;
  } catch (_) {
    return null;
  }
}
