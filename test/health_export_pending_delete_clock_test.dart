import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/health/health_export.dart';

void main() {
  test('pending delete hold expires by monotonic age only', () {
    expect(HealthExporter.pendingDeleteExpired(const Duration(minutes: 5)),
        isFalse);
    expect(HealthExporter.pendingDeleteExpired(const Duration(minutes: 30)),
        isTrue);
  });
}
