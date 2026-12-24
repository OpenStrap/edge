// UpdateService — the update check. On a direct-distribution/sideload build
// there's no app store in the loop, so the app asks the companion's update
// pointer whether a newer build is out. Installing it is up to the user.
//
// iOS can't sideload-install, so [supported] is false there regardless of the
// flag below.
//
// Store builds (Play Store, and any future App Store build) must NOT offer
// self-update at all — see [kSideloadOtaEnabled].

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../cloud/companion_client.dart';
import '../models/app_status.dart';

/// Compile-time gate for the whole update-check feature. Defaults OFF
/// so the open-source repo — and any store submission built from it without
/// extra flags — never bakes in self-update: app-store review does not allow
/// an app to silently install another build of itself outside the store.
///
/// A direct-distribution/sideload build opts in explicitly:
///   flutter build apk --dart-define=ENABLE_SIDELOAD_OTA=true
///
/// Mirrors the build-time-URL convention in lib/cloud/companion_client.dart
/// — the public repo must not bake a specific
/// distribution channel in by default.
const bool kSideloadOtaEnabled =
    bool.fromEnvironment('ENABLE_SIDELOAD_OTA', defaultValue: false);

class UpdateService {
  /// Only Android can install an APK, and only on a sideload build that opted
  /// into [kSideloadOtaEnabled].
  static bool get supported => Platform.isAndroid && kSideloadOtaEnabled;

  /// Fetch the OTA update pointer from the companion
  /// backend's public, UNAUTHENTICATED `GET /app/status` — the single URL the app
  /// uses for everything. Best-effort: returns null on any failure (no companion
  /// URL configured, offline, bad JSON) so the caller simply skips the update
  /// prompt.
  static Future<AppStatus?> fetchStatus() async {
    // Defense in depth, the same shape as HealthUploader.maybeUpload: the
    // update pointer is the ONLY reason this endpoint is ever contacted, and
    // it belongs to the sideload OTA feature — so a
    // build without that feature must not contact it, whatever the caller
    // believes. It used to fire on every launch and every foreground, gated
    // on nothing but a non-empty URL, in shipped releases. A GET carries no
    // health data, but it still hands the operator an IP, a rough location
    // and a timestamp for every single app open, which is neither disclosed
    // nor refusable. The per-user off switch is [AppState.updateChecksEnabled].
    if (!kSideloadOtaEnabled) return null;
    final base = CompanionClient.effectiveBase;
    if (base.isEmpty) return null;
    try {
      final resp = await http
          .get(Uri.parse('$base/app/status'))
          .timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200 || resp.body.isEmpty) return null;
      final decoded = jsonDecode(resp.body);
      if (decoded is! Map) return null;
      return AppStatus.fromJson(decoded.cast<String, dynamic>());
    } catch (_) {
      return null;
    }
  }
}
