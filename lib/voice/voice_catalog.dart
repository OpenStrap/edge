import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'voice_http.dart';
import 'voice_models.dart';

class VoiceCatalogUnavailable implements Exception {
  @override
  String toString() => 'VoiceCatalogUnavailable';
}

/// The only network call here is the catalog fetch, made when the voice
/// settings open or the user refreshes. Never at app start, never in the
/// background. The last good copy is kept in shared_preferences.
class VoiceCatalog {
  static final Uri indexUrl = Uri.parse('https://voices.openstrap.org/v1/index.json');
  static const _kBody = 'voice_catalog_body';
  static const _kAt = 'voice_catalog_at_ms';
  static const _fresh = Duration(hours: 1);
  static const _timeout = Duration(seconds: 15);
  static const _maxBytes = 512 * 1024;

  static Future<List<VoicePack>> load({
    bool forceRefresh = false,
    http.Client? client,
    DateTime? now,
  }) async =>
      (await loadChecked(forceRefresh: forceRefresh, client: client, now: now)).packs;

  /// Like [load], and says whether the list is current: fetched just now or
  /// cached within the last hour. A copy served after a failed fetch is not,
  /// so "this pack is gone" cannot be concluded from it.
  static Future<({List<VoicePack> packs, bool current})> loadChecked({
    bool forceRefresh = false,
    http.Client? client,
    DateTime? now,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final cached = prefs.getString(_kBody);
    final at = prefs.getInt(_kAt) ?? 0;
    final t = (now ?? DateTime.now()).millisecondsSinceEpoch;
    // a stamp in the future (clock moved back) is not a fresh copy
    if (!forceRefresh && cached != null && t - at >= 0 && t - at < _fresh.inMilliseconds) {
      final p = parse(cached);
      if (p != null) return (packs: p, current: true);
    }
    final c = client ?? http.Client();
    try {
      final bytes = await voiceGetBytes(c, indexUrl, maxBytes: _maxBytes, timeout: _timeout);
      final body = utf8.decode(bytes);
      final p = parse(body);
      if (p != null) {
        try {
          await prefs.setString(_kBody, body);
          await prefs.setInt(_kAt, t);
        } catch (e) {
          // a fresh list is still a fresh list if caching it failed
          debugPrint('[voice] could not cache catalog: $e');
        }
        return (packs: p, current: true);
      }
    } catch (e) {
      debugPrint('[voice] catalog fetch failed: $e');
    } finally {
      if (client == null) c.close();
    }
    if (cached != null) {
      final p = parse(cached);
      if (p != null) return (packs: p, current: false);
    }
    throw VoiceCatalogUnavailable();
  }

  /// Parses an index.json body; null if the whole document is unusable.
  /// Individual malformed entries are skipped.
  @visibleForTesting
  static List<VoicePack>? parse(String body) {
    try {
      final j = jsonDecode(body);
      if (j is! Map || j['schema'] != 1 || j['packs'] is! List) return null;
      // Relative paths resolve against the fixed host, not the document's own
      // "base", so a bad index cannot point downloads elsewhere.
      final base = Uri.parse('https://voices.openstrap.org/v1/');
      final out = <VoicePack>[];
      for (final e in j['packs'] as List) {
        if (e is! Map) continue;
        try {
          out.add(VoicePack.fromJson(e, base));
        } on FormatException catch (x) {
          debugPrint('[voice] skipped catalog entry: ${x.message}');
        }
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  /// Packs whose language matches [appLang] first, then the rest; stable by id.
  static List<VoicePack> orderedFor(List<VoicePack> all, String appLang) {
    final l = voiceLangOf(appLang);
    final s = [...all]..sort((a, b) => a.id.compareTo(b.id));
    return [
      ...s.where((p) => voiceLangOf(p.lang) == l),
      ...s.where((p) => voiceLangOf(p.lang) != l),
    ];
  }
}
