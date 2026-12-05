// A session is priced on the same per-method-family quiet levels as its day.
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/quiet_level.dart';
import 'package:openstrap_edge/data/db.dart';

import 'support/ed2a_recalc_fixture.dart';

void main() {
  setUpAll(edInit);
  setUp(() => edFresh('quiet_level_family.db'));
  tearDown(edDrop);

  test('a wearable session ignores band levels, and the reverse', () async {
    final db = await LocalDb.instance;
    Future<void> level(String d, double v, String family) async {
      await LocalDb.putMetricSeriesValue(d, 'quiet_hrr', v);
      await db.insert('metric_method', {
        'date': d,
        'key': 'quiet_hrr',
        'method': 'test',
        'family': family,
        'class': 'measured',
      });
    }

    for (final d in ['2026-09-01', '2026-09-02', '2026-09-03']) {
      await level(d, 0.1, 'hr_1hz');
    }
    await level('2026-09-04', 0.3, 'hr_1min');
    await level('2026-09-05', 0.3, 'hr_1min');

    final watch =
        await personalQuietLevelBefore('2026-09-06', deviceFamily: 'garmin');
    expect(watch.present, isFalse, reason: 'two watch levels is below three');
    final band =
        await personalQuietLevelBefore('2026-09-06', deviceFamily: 'gen4');
    expect(band.value!.days, 3);
  });
}
