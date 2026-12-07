import 'dart:convert';

/// Saved strength routines: just the exercise keys in order. Weights and reps
/// are not stored, the live screen already opens each exercise at what was
/// lifted last time. Kept in Prefs as a JSON list, newest first.
const kMaxRoutines = 10;

List<List<String>> decodeRoutines(String raw) {
  try {
    final v = jsonDecode(raw);
    if (v is! List) return const [];
    return [
      for (final r in v)
        if (r is List && r.isNotEmpty && r.every((k) => k is String && k.isNotEmpty))
          List<String>.from(r),
    ];
  } catch (_) {
    return const [];
  }
}

String encodeRoutines(List<List<String>> routines) => jsonEncode(routines);

bool hasRoutine(List<List<String>> routines, List<String> keys) =>
    routines.any((r) => r.join('\u0000') == keys.join('\u0000'));

/// [keys] at the front, any identical routine dropped, capped at
/// [kMaxRoutines]. An empty list is not a routine.
List<List<String>> withRoutine(List<List<String>> routines, List<String> keys) {
  if (keys.isEmpty) return routines;
  return [
    keys,
    for (final r in routines)
      if (r.join('\u0000') != keys.join('\u0000')) r,
  ].take(kMaxRoutines).toList();
}
