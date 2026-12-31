// GpsSource — the (impure) boundary between geolocator and the pure
// RouteTracker. It owns permission handling and maps platform `Position`s to
// `GpsSample`s. Nothing here is uploaded: fixes flow only into the local
// RouteTracker → workout_route table.
//
// Authorization stays WHILE-IN-USE — "always" is never requested. Background
// delivery during a workout does not need it: on iOS the "location"
// UIBackgroundMode + allowsBackgroundLocationUpdates is enough (blue indicator
// shown), and on Android the existing EdgeTrackingService claims the `location`
// foreground-service type for the duration (EdgeTracking.start(location: true)).
//
// Both are armed ONLY while a route session is live. That is the difference
// between a workout that survives a pocketed phone and one that silently dies
// the moment the screen locks.

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:geolocator/geolocator.dart';

import 'route_models.dart';

/// Why (or whether) we may read GPS fixes. `granted` is the only success state;
/// the rest let the UI say WHY the map is missing instead of silently skipping.
enum GpsPermissionStatus {
  granted,
  serviceOff, // device location services are disabled
  denied, // user declined this time (can re-prompt)
  deniedForever, // user permanently declined → only Settings can fix it
  approximate, // allowed, but too coarse for a route → Settings
  error, // platform exception while checking
}

class GpsSource {
  /// Ensure location services are on and while-in-use permission is granted,
  /// prompting the user if needed. Returns [GpsPermissionStatus.granted] only
  /// when we may read fixes; other values say why not (so the caller can show
  /// a "Location off — enable in Settings" affordance instead of silence).
  static Future<GpsPermissionStatus> ensurePermission() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        return GpsPermissionStatus.serviceOff;
      }
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      switch (perm) {
        case LocationPermission.always:
        case LocationPermission.whileInUse:
          return await _isApproximate()
              ? GpsPermissionStatus.approximate
              : GpsPermissionStatus.granted;
        case LocationPermission.deniedForever:
          return GpsPermissionStatus.deniedForever;
        case LocationPermission.denied:
        case LocationPermission.unableToDetermine:
          return GpsPermissionStatus.denied;
      }
    } catch (_) {
      return GpsPermissionStatus.error;
    }
  }

  /// Location is allowed with precise location off: every fix is far worse
  /// than RouteTracker accepts. A platform that can't say counts as precise.
  static Future<bool> _isApproximate() async {
    try {
      return await Geolocator.getLocationAccuracy() ==
          LocationAccuracyStatus.reduced;
    } catch (_) {
      return false;
    }
  }

  /// Whether route fixes could be read right now. Never prompts, so it is safe on
  /// every app resume (a permission dialog closing is itself a resume).
  static Future<bool> isAllowed() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return false;
      final perm = await Geolocator.checkPermission();
      return (perm == LocationPermission.always ||
              perm == LocationPermission.whileInUse) &&
          !await _isApproximate();
    } catch (_) {
      return false;
    }
  }

  /// What a position-stream error mid-session means. A lost permission reads as
  /// [GpsPermissionStatus.deniedForever]: the recorder is already running, so
  /// Settings is the way back, not a second prompt.
  static GpsPermissionStatus issueOf(Object error) => switch (error) {
        LocationServiceDisabledException() => GpsPermissionStatus.serviceOff,
        PermissionDeniedException() => GpsPermissionStatus.deniedForever,
        _ => GpsPermissionStatus.error,
      };

  /// Open the screen that can actually fix [issue]: the app's permission page
  /// for denied/deniedForever/approximate, the system location toggle for serviceOff.
  static Future<void> openSettingsFor(GpsPermissionStatus issue) async {
    try {
      if (issue == GpsPermissionStatus.serviceOff) {
        await Geolocator.openLocationSettings();
      } else {
        await Geolocator.openAppSettings();
      }
    } catch (_) {}
  }

  /// A stream of GPS fixes suited to activity tracking (~5 m between fixes,
  /// best navigation accuracy), mapped to [GpsSample].
  ///
  /// [standstillFixes] drops the distance filter and asks for ~1 fix a second,
  /// so a standing phone still reports. Auto-pause needs that: with the filter
  /// a stop is silence, the same as a lost signal. Costs battery, so only then.
  static Stream<GpsSample> stream({bool standstillFixes = false}) {
    return Geolocator.getPositionStream(
            locationSettings: settings(standstillFixes: standstillFixes))
        .map(toSample);
  }

  @visibleForTesting
  static LocationSettings settings({bool standstillFixes = false}) {
    final distanceFilter = standstillFixes ? 0 : 5; // metres
    const accuracy = LocationAccuracy.bestForNavigation;
    if (Platform.isAndroid) {
      // No geolocator foregroundNotificationConfig: that would spawn a SECOND
      // foreground service + notification. The app's own EdgeTrackingService is
      // already an FGS and is retyped to connectedDevice|location while a route
      // session is live (see EdgeTracking.start(location: true)), which is what
      // keeps fixes flowing when the screen turns off.
      return AndroidSettings(
        accuracy: accuracy,
        distanceFilter: distanceFilter,
        // Unset means 5 s in the plugin, the whole age auto-pause accepts.
        intervalDuration: standstillFixes ? const Duration(seconds: 1) : null,
      );
    }
    if (Platform.isIOS) {
      return AppleSettings(
        accuracy: accuracy,
        distanceFilter: distanceFilter,
        activityType: ActivityType.fitness,
        pauseLocationUpdatesAutomatically: false,
        // Background updates are the ONLY thing that keeps a workout alive
        // across a screen lock or an app switch. Without this (and the
        // matching "location" UIBackgroundMode) iOS suspends the process
        // within seconds, the fix stream stops, and a suspended app is first
        // in line for jetsam — which is what "the app closed mid-ride" was.
        //
        // Armed only for [stream], i.e. only while a route session is live,
        // and torn down with the subscription when the workout ends. The blue
        // background-location indicator stays ON for the whole session: if we
        // are reading location with the app backgrounded, the user sees it.
        allowBackgroundLocationUpdates: true,
        showBackgroundLocationIndicator: true,
      );
    }
    return LocationSettings(
      accuracy: accuracy,
      distanceFilter: distanceFilter,
    );
  }

  @visibleForTesting
  static GpsSample toSample(Position p) => GpsSample(
        lat: p.latitude,
        lng: p.longitude,
        // A fix with no altitude arrives as 0.0. hasAltitude alone can't tell:
        // geolocator_android 4.6.2 drops it, so it is always false there. The
        // cost is that an exact 0.0 reading on Android is stored as unknown.
        alt: (p.hasAltitude || p.altitude != 0) ? p.altitude : null,
        accuracy: p.accuracy,
        // Negative speed is a known platform artifact (bad fix) — treat as
        // unknown rather than a real negative pace.
        speed: (p.speed.isFinite && p.speed >= 0) ? p.speed : null,
        speedAccuracy: p.speedAccuracy.isFinite ? p.speedAccuracy : null,
        tsMs: p.timestamp.millisecondsSinceEpoch,
      );
}
