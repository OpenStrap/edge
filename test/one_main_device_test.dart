import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';

Map<String, Object?> _row(String adapter, {String id = 'd1', String? label}) => {
      'id': id,
      'role': 'paired',
      'adapter_id': adapter,
      'remote_id': 'AA:BB',
      'label': label,
    };

void main() {
  test('nothing paired holds nothing', () {
    for (final e in [kWhoopGen4, kOura, kBleHrs, kMiScale2]) {
      expect(heldByMainDevice([], e, bandPaired: false), isNull);
    }
  });

  test('a band blocks a wearable, not a sensor or a scale', () {
    expect(heldByMainDevice([], kOura, bandPaired: true, bandName: 'WHOOP 4C'),
        'WHOOP 4C');
    expect(heldByMainDevice([], kBleHrs, bandPaired: true), isNull);
    expect(heldByMainDevice([], kMiScale2, bandPaired: true), isNull);
  });

  test('a band replaces a band through its own flow', () {
    expect(heldByMainDevice([], kWhoopGen4, bandPaired: true), isNull);
  });

  test('a wearable blocks a band and a different wearable', () {
    final rows = [_row(kOura.id, label: 'Oura Ring')];
    expect(heldByMainDevice(rows, kWhoopGen4, bandPaired: false), 'Oura Ring');
    expect(heldByMainDevice(rows, kUltrahuman, bandPaired: false), 'Oura Ring');
  });

  test('the same wearable brand is a re-pair, sensors still pair', () {
    final rows = [_row(kOura.id)];
    expect(heldByMainDevice(rows, kOura, bandPaired: false), isNull);
    expect(heldByMainDevice(rows, kBleHrs, bandPaired: false), isNull);
  });

  test('a restored row with no link holds nothing', () {
    final rows = [_row(kOura.id)..['remote_id'] = ''];
    expect(heldByMainDevice(rows, kUltrahuman, bandPaired: false), isNull);
  });

  test('every wearable row counts, not only the first one', () {
    final rows = [
      _row(kOura.id, id: 'a', label: 'Oura Ring'),
      _row(kGarmin.id, id: 'b', label: 'Garmin watch'),
    ];
    // re-pairing a ring still sees the watch beside it, in either row order
    expect(heldByMainDevice(rows, kOura, bandPaired: false), 'Garmin watch');
    expect(heldByMainDevice(rows.reversed, kOura, bandPaired: false),
        'Garmin watch');
  });
}
