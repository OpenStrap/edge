import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;

import '../../state/prefs.dart';

/// A saved strength routine: a name, which may be empty, and the exercise keys
/// in order. Weights and reps are not stored, the live screen already opens
/// each exercise at what was lifted last time. Kept in Prefs as a JSON list,
/// newest first.
class Routine {
  const Routine(this.keys, {this.name = ''});
  final String name;
  final List<String> keys;
}

/// Reads both shapes: a bare key list (every routine saved before names, and
/// still how an unnamed one is written) and `{name, keys}`.
List<Routine> decodeRoutines(String raw) {
  try {
    final v = jsonDecode(raw);
    if (v is! List) return const [];
    return [for (final r in v) ?_decode(r)];
  } catch (_) {
    return const [];
  }
}

Routine? _decode(Object? r) {
  final keys = r is Map ? r['keys'] : r;
  if (keys is! List || keys.isEmpty) return null;
  if (!keys.every((k) => k is String && k.isNotEmpty)) return null;
  final name = r is Map ? r['name'] : null;
  // Once each: the live plan and the edit sheet both tell exercises apart by key.
  return Routine(List<String>.from(keys.toSet()),
      name: name is String ? name : '');
}

String encodeRoutines(List<Routine> routines) => jsonEncode([
      for (final r in routines)
        r.name.isEmpty ? r.keys : {'name': r.name, 'keys': r.keys},
    ]);

bool hasRoutine(List<Routine> routines, List<String> keys) =>
    routines.any((r) => listEquals(r.keys, keys));

List<Routine> loadRoutines() =>
    decodeRoutines(Prefs.getString(Prefs.routines, ''));

/// False when storage refused the write. The cache is then read back, so no
/// screen goes on showing a change that would be gone at the next start.
Future<bool> storeRoutines(List<Routine> routines) async {
  final ok =
      await Prefs.setStringAcked(Prefs.routines, encodeRoutines(routines));
  if (!ok) {
    try {
      await Prefs.reload();
    } catch (_) {}
  }
  return ok;
}
