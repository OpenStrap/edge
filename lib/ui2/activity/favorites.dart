import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../../state/prefs.dart';
import '../grammar.dart';
import '../theme.dart';
import 'catalogue.dart';

/// Ceiling on stored favorite-activities JSON size: the full catalogue of ~70
/// keys fits well under 2 KB, so anything larger is malformed/hostile input.
const _kMaxFavoriteJsonChars = 4096;

/// Decode and canonicalize stored favorite activity keys from JSON.
///
/// Every entry is resolved through [activityByName] once so non-canonical keys
/// (such as `"Walking"` from a restored or hand-edited preference) collapse to
/// their canonical [Activity.typeKey], unknown keys are dropped, and duplicates
/// are removed while preserving order.
List<String> decodeFavoriteActivities(String raw) {
  if (raw.isEmpty || raw.length > _kMaxFavoriteJsonChars) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    final seen = <String>{};
    final out = <String>[];
    for (final item in decoded) {
      if (item is! String || item.isEmpty) continue;
      final key = activityByName(item)?.typeKey;
      if (key != null && seen.add(key)) {
        out.add(key);
      }
    }
    return out;
  } catch (_) {
    return const [];
  }
}

/// Toggle [key] in [keys]. Removing drops it in place; adding appends it so
/// earlier favorites keep their slot position.
List<String> toggleFavoriteKey(List<String> keys, String key) {
  final canonical = activityByName(key)?.typeKey;
  if (canonical == null) return keys;
  final current = [for (final a in resolveFavoriteActivities(keys)) a.typeKey];
  if (current.contains(canonical)) {
    return [for (final k in current) if (k != canonical) k];
  }
  return [...current, canonical];
}

/// Resolve stored keys against the known catalogue, preserving order.
List<Activity> resolveFavoriteActivities(List<String> keys) {
  final seen = <String>{};
  final out = <Activity>[];
  for (final k in keys) {
    final a = activityByName(k);
    if (a != null && seen.add(a.typeKey)) {
      out.add(a);
    }
  }
  return out;
}

/// The three quick tiles on the Activity › For you tab: user favorites first
/// (in order), padded with non-duplicate defaults from [quickStart] up to 3.
List<Activity> forYouQuickActivities(List<Activity> favorites) {
  const count = 3;
  final seen = <String>{};
  final out = <Activity>[];
  for (final a in favorites) {
    if (out.length >= count) break;
    if (seen.add(a.typeKey)) out.add(a);
  }
  for (final a in quickStart) {
    if (out.length >= count) break;
    if (seen.add(a.typeKey)) out.add(a);
  }
  return out;
}

class FavoriteActivities extends ChangeNotifier {
  FavoriteActivities._();
  static final FavoriteActivities instance = FavoriteActivities._();

  int _writeGen = 0;
  String? _latest;

  List<String> get keys =>
      decodeFavoriteActivities(Prefs.getString(Prefs.favoriteActivities, ''));

  List<Activity> get activities => resolveFavoriteActivities(keys);

  bool isFavorite(Activity a) => keys.contains(a.typeKey);

  /// Toggles [a] immediately in the UI and persists via [Prefs.setStringAcked].
  /// Returns true if the platform acknowledged the write; on refusal, rolls
  /// back the optimistic cache entry (unless a newer write or restore
  /// superseded it) and notifies listeners.
  Future<bool> toggle(Activity a) async {
    if (activityByName(a.typeKey) == null) return false;
    final prev = Prefs.getString(Prefs.favoriteActivities, '');
    final next = toggleFavoriteKey(keys, a.typeKey);
    final gen = ++_writeGen;
    // setStringAcked updates SharedPreferences' cache before its first await,
    // so the star flips immediately.
    final encoded = _latest = jsonEncode(next);
    final write = Prefs.setStringAcked(Prefs.favoriteActivities, encoded);
    notifyListeners();
    final ok = await write;
    if (!ok && _writeGen == gen) {
      // refused and still the newest: an older toggle's reload must not
      // reapply this value
      _latest = null;
      try {
        await Prefs.reload();
        // a newer toggle may have landed mid-reload; the reload read the old
        // stored value over its optimistic cache entry, so put it back
        if (_writeGen != gen && _latest != null) {
          await Prefs.setStringAcked(Prefs.favoriteActivities, _latest!);
        }
      } catch (_) {
        // a newer write/restore may have landed while reload was pending
        if (_writeGen == gen) {
          await Prefs.setStringAcked(Prefs.favoriteActivities, prev);
        }
      }
      notifyListeners();
    }
    return ok;
  }

  /// Backup restore rewrote [Prefs] underneath us: invalidate any older
  /// in-flight write and notify listeners so open screens reflect the restore.
  void reloaded() {
    // a pending rollback reload must reapply the restored value, not a
    // pre-restore toggle (Prefs was reloaded before this call)
    _latest = Prefs.getString(Prefs.favoriteActivities, '');
    _writeGen++;
    notifyListeners();
  }
}

/// Shared star toggle used on catalogue rows and the activity setup bar.
class FavoriteStarButton extends StatelessWidget {
  final Activity activity;
  final bool favorite;
  final VoidCallback onTap;

  const FavoriteStarButton({
    super.key,
    required this.activity,
    required this.favorite,
    required this.onTap,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final name = activity.displayName(c);
    return Pressable(
      onTap: onTap,
      semanticLabel: favorite
          ? (l?.activityRemoveFavoriteLabel(name) ??
              'Remove $name from favorites')
          : (l?.activityAddFavoriteLabel(name) ?? 'Add $name to favorites'),
      child: SizedBox(
        width: S.tap,
        height: S.tap,
        child: Center(
          child: Container(
            width: 30,
            height: 30,
            decoration: favorite
                ? BoxDecoration(
                    color: p.wash(C.yellow),
                    shape: BoxShape.circle,
                  )
                : null,
            child: Icon(
              LucideIcons.star,
              size: 18,
              color: favorite ? p.on(C.yellow) : p.ink3,
            ),
          ),
        ),
      ),
    );
  }
}
