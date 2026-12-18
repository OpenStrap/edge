import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/health/health_export.dart';

void main() {
  final now = DateTime(2026, 1, 1, 12);
  test('pending delete hold expires by age and on a backwards clock', () {
    expect(
        HealthExporter.pendingDeleteExpired(
            now, now.subtract(const Duration(minutes: 5))),
        isFalse);
    expect(
        HealthExporter.pendingDeleteExpired(
            now, now.subtract(const Duration(minutes: 30))),
        isTrue);
    expect(
        HealthExporter.pendingDeleteExpired(
            now, now.add(const Duration(days: 1))),
        isTrue);
  });
}
