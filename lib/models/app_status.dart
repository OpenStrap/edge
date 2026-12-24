// AppStatus — the payload of GET /app/status: an optional OTA update pointer.
// Parsed defensively; any missing field collapses to null so a partial/blank config never crashes.

class UpdateInfo {
  final String? latestVersion; // "0.3.0" (display only)
  final int latestBuild;       // monotonic build number; compared to ours
  final String? apkUrl;        // signed-APK download URL
  final String? notes;         // what's new
  final int minBuild;          // clients below this MUST update

  const UpdateInfo({
    this.latestVersion,
    required this.latestBuild,
    this.apkUrl,
    this.notes,
    this.minBuild = 0,
  });

  static UpdateInfo? fromJson(Map<String, dynamic>? j) {
    if (j == null) return null;
    final build = (j['latest_build'] as num?)?.toInt();
    if (build == null) return null; // no version published → no update info
    return UpdateInfo(
      latestVersion: j['latest_version'] as String?,
      latestBuild: build,
      apkUrl: j['apk_url'] as String?,
      notes: j['notes'] as String?,
      minBuild: (j['min_build'] as num?)?.toInt() ?? 0,
    );
  }
}

class AppStatus {
  final UpdateInfo? update;
  const AppStatus({this.update});

  static AppStatus fromJson(Map<String, dynamic> j) => AppStatus(
        update: UpdateInfo.fromJson((j['update'] as Map?)?.cast<String, dynamic>()),
      );
}
