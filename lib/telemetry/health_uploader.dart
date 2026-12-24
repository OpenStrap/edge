// health_uploader.dart — OPT-IN contribution of the FULL local .db (raw + derived)
// to the companion backend. Heavy, so it runs at most once/day and only under good
// conditions (the cadence design): consent ON + Wi-Fi + charging + >24h since the
// last upload. The .db is gzipped before sending; the server keeps only the latest
// per device, so storage stays bounded. Entirely best-effort — never throws into
// the caller (the derive/BLE path).

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:battery_plus/battery_plus.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cloud/companion_client.dart';
import '../data/db.dart';

/// Compile-time gate for the whole health-data-contribution feature (this
/// upload path + the "Contribute my health data" toggle in Settings and
/// onboarding). Defaults OFF, same convention as [kSideloadOtaEnabled] in
/// update_service.dart.
///
/// Two-tier by release channel (see docs/privacy.html's "GitHub releases"
/// section, the user-facing policy): OFF for any official App Store/Play
/// Store submission (once that pipeline exists it must pass
/// `ENABLE_HEALTH_DATA_CONTRIBUTION=false` explicitly), ON for the GitHub
/// Releases build (.github/workflows/build.yml, both android + ios jobs) —
/// but "ON" here only means the feature EXISTS in that binary; actual
/// upload additionally requires the user to explicitly flip the in-app
/// toggle ("Contribute my health data", Settings › Privacy), which defaults
/// off. That row is hidden when this flag is false EXCEPT when the pref is
/// already true — an install that consented under an older build must be
/// able to withdraw it, and a hidden toggle is not a withdrawable consent.
/// Uploading someone's entire raw + derived health history to a
/// backend is by far the biggest privacy/compliance surface this app could
/// have, so keep the App Store/Play Store channel's "we do not collect
/// your health data" promise (docs/privacy.html) true by construction of
/// the CI config, not contingent on nobody flipping this default later.
///
/// This flag exists purely because the code is open source: an independent
/// developer compiling their OWN build from this repo can also opt in and
/// point it at a backend of their own choosing. That is their build and
/// their responsibility, not something our privacy policy governs.
///   flutter build apk --dart-define=ENABLE_HEALTH_DATA_CONTRIBUTION=true
const bool kHealthDataContributionEnabled = bool.fromEnvironment(
  'ENABLE_HEALTH_DATA_CONTRIBUTION',
  defaultValue: false,
);

class HealthUploader {
  HealthUploader._();
  static final HealthUploader instance = HealthUploader._();

  static const String _kLastUpload = 'health_upload_last_ts'; // unix sec
  static const int _minIntervalSec = 24 * 60 * 60; // once/day max

  /// Anchors stamped on the upload (AppState sets these).
  String? deviceId;
  String? userId;
  int consentVersion = 1;

  bool _running = false;

  /// When a full-.db upload last actually happened, or null if never.
  ///
  /// Someone switching this off is owed the answer to "what did you already
  /// send?", and a settings toggle that cannot answer it is asking them to
  /// take the app's word for it.
  Future<DateTime?> lastUploadAt() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final sec = prefs.getInt(_kLastUpload) ?? 0;
      return sec == 0 ? null : DateTime.fromMillisecondsSinceEpoch(sec * 1000);
    } catch (_) {
      return null;
    }
  }

  /// Attempt an upload if [consented] AND on Wi-Fi AND charging AND >24h since the
  /// last one. Returns true if an upload actually happened.
  ///
  /// Defense in depth: even though the Settings/onboarding toggle that sets
  /// [consented] is itself hidden when [kHealthDataContributionEnabled] is
  /// false, gate the actual network call on the same flag directly — no
  /// build without the flag should ever attempt this upload regardless of
  /// how `consented` ended up true (e.g. a stale local pref).
  ///
  /// [consented] is read live, at entry and again right before the send: the
  /// copy and gzip take a while on a large database, and turning the switch
  /// off meanwhile must stop the upload.
  Future<bool> maybeUpload({required bool Function() consented}) async {
    if (!kHealthDataContributionEnabled) return false;
    if (!consented() || !CompanionClient.configured || _running) return false;
    if (deviceId == null) return false;
    _running = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final last = prefs.getInt(_kLastUpload) ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      if (now - last < _minIntervalSec) return false;

      if (!await _onWifi()) return false;
      if (!await _charging()) return false;

      // Snapshot the DB, gzip it, upload, record the timestamp. WITHOUT the
      // substrate archive: what this contributes is unchanged by it, and a
      // year of already-compressed raw history read into memory and re-gzipped
      // here would be both a bigger upload than anyone consented to and a
      // memory spike on the phone.
      final path = await LocalDb.exportCopy(
          includeSubstrateArchive: false, includePrefs: false);
      final file = File(path);
      try {
        final (gz, digest) = await gzipFile(path);
        String? appVersion;
        try {
          appVersion = (await PackageInfo.fromPlatform()).version;
        } catch (_) {}
        if (!consented()) return false; // withdrawn while preparing the file
        final ok = await CompanionClient.uploadHealthDb(
          deviceId: deviceId!,
          gzBytes: gz,
          userId: userId,
          consentVersion: consentVersion,
          appVersion: appVersion,
          // Integrity of what was sent, so the server can record it.
          sha256: digest,
        );
        // Counted locally (into the next contributed database), so a broken
        // uploader shows up as failures instead of as silence.
        await LocalDb.bumpUsageCounter(
            ok ? 'health_upload_ok' : 'health_upload_failed');
        if (ok) {
          await prefs.setInt(_kLastUpload, now);
          return true;
        }
        return false;
      } finally {
        if (await file.exists()) await file.delete(); // don't leave the copy around
      }
    } catch (_) {
      return false; // best-effort
    } finally {
      _running = false;
    }
  }

  /// Gzip [path] and hash the result off the UI isolate. The file is
  /// streamed through the encoder, so the raw database is never held in
  /// memory whole, and the result comes back without a copy.
  @visibleForTesting
  static Future<(Uint8List, String)> gzipFile(String path) =>
      Isolate.run(() async {
        final out = BytesBuilder(copy: false);
        await File(path).openRead().transform(gzip.encoder).forEach(out.add);
        final gz = out.takeBytes();
        return (gz, sha256.convert(gz).toString());
      });

  Future<bool> _onWifi() async {
    try {
      final res = await Connectivity().checkConnectivity();
      return res.contains(ConnectivityResult.wifi) ||
          res.contains(ConnectivityResult.ethernet);
    } catch (_) {
      return false; // unknown → don't burn mobile data
    }
  }

  Future<bool> _charging() async {
    try {
      final s = await Battery().batteryState;
      return s == BatteryState.charging || s == BatteryState.full;
    } catch (_) {
      return false;
    }
  }
}
