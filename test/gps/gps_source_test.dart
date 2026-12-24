import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:openstrap_edge/gps/gps_source.dart';

// geolocator_android 4.6.2 never sets hasAltitude, so these leave it false.
Position _android(double altitude) => AndroidPosition(
      satelliteCount: 0.0,
      satellitesUsedInFix: 0.0,
      longitude: 77.6,
      latitude: 12.9,
      timestamp: DateTime(2026, 8, 5, 10),
      accuracy: 5.0,
      altitude: altitude,
      altitudeAccuracy: 0.0,
      heading: 0.0,
      headingAccuracy: 0.0,
      speed: 0.0,
      speedAccuracy: 0.0,
    );

void main() {
  test('standstill fixes drop the distance filter, other sessions keep it', () {
    expect(GpsSource.settings().distanceFilter, 5);
    expect(GpsSource.settings(standstillFixes: true).distanceFilter, 0);
  });

  test('a fix with no altitude stays unknown, not sea level', () {
    expect(GpsSource.toSample(_android(900)).alt, 900);
    expect(GpsSource.toSample(_android(0)).alt, isNull);
  });

  test('a reported 0 m is kept', () {
    final p = Position(
      longitude: 77.6,
      latitude: 12.9,
      timestamp: DateTime(2026, 8, 5, 10),
      accuracy: 5,
      altitude: 0,
      altitudeAccuracy: 3,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
      hasAltitude: true,
    );
    expect(GpsSource.toSample(p).alt, 0);
  });
}
