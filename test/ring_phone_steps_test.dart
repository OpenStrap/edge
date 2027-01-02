// A ring that counts no steps: the phone's count is still the day's steps.

import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart'
    show sourceLine;

void main() {
  test('native cards keep the phone\'s steps on a ring day', () {
    final day = <String, dynamic>{
      'device_family': kOuraFamily,
      'scalars': {'steps': 8000, 'strain': 9.0},
    };
    expect(withoutWearableEstimates(day)['scalars'],
        {'steps': 8000, 'strain': 9.0});
  });

  test('the ring column serves the phone\'s steps, unavailable without them',
      () {
    Map<String, Object?> steps(Map day) => resolveCells(
          kOuraColumn,
          day: day,
          crossDay: const {},
          deviceValues: const {},
          method: null,
          family: kOuraFamily,
        )['steps']!;
    final counted = steps({
      'scalars': {'steps': 8000},
    });
    expect(counted['class'], 'ours');
    expect(counted['value'], 8000);
    // The phone counted them, so the ring is not credited.
    final phone = steps({
      'scalars': {'steps': 8000},
      'steps': {'source': 'phone'},
    });
    expect(
        sourceLine(lookupAppLocalizations(const Locale('en')),
            MetricClass.ours, phone['method'] as String?, 'Oura ring'),
        'From your phone');
    final none = steps({'scalars': <String, Object?>{}});
    expect(none['class'], 'unavailable');
    expect(none['reason'], 'notDecoded');
  });
}
