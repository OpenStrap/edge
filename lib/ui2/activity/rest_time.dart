import 'dart:convert';

import '../../state/prefs.dart';

/// The rest between strength sets, chosen per exercise: a heavy squat and a
/// curl do not need the same one. Kept in Prefs as a JSON map of exercise key
/// to seconds. An exercise nobody changed is not in it and gets the default.
const kDefaultRestSec = 90;
const kMinRestSec = 15;
const kMaxRestSec = 600;
const kRestStepSec = 15;

Map<String, int> decodeRestTimes(String raw) {
  try {
    final v = jsonDecode(raw);
    if (v is! Map) return {};
    return {
      for (final e in v.entries)
        if (e.key is String && e.value is int)
          e.key as String: (e.value as int).clamp(kMinRestSec, kMaxRestSec),
    };
  } catch (_) {
    return {};
  }
}

int restSecFor(String exerciseKey) =>
    decodeRestTimes(Prefs.getString(Prefs.restByExercise, ''))[exerciseKey] ??
    kDefaultRestSec;

void saveRestSec(String exerciseKey, int sec) {
  final all = decodeRestTimes(Prefs.getString(Prefs.restByExercise, ''));
  all[exerciseKey] = sec.clamp(kMinRestSec, kMaxRestSec);
  Prefs.setString(Prefs.restByExercise, jsonEncode(all));
}
