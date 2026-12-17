import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/circadian_detail.dart';

void main() {
  test('shortDay does not throw on two-character month names', () {
    expect(shortDay('2026-08-09', 'zh'), contains('8'));
    expect(shortDay('2026-08-09', 'en'), '9 Aug');
    expect(shortDay(null, 'en'), '');
  });
}
