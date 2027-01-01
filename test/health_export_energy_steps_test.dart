import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/health/health_export.dart';

void main() {
  test('health connect workouts carry no energy record', () {
    // A TotalCaloriesBurnedRecord rides in the same atomic insert as the
    // session, and the app can't write that type, so the whole workout failed.
    const r = {'calories': 320.4};
    expect(healthWorkoutEnergyKcal(r, isApplePlatform: false), isNull);
    expect(healthWorkoutEnergyKcal(r, isApplePlatform: true), 320);
  });

  test('today\'s energy buckets stop at now', () {
    final start = DateTime(2026, 8, 5);
    final end = DateTime(2026, 8, 6);
    final now = DateTime(2026, 8, 5, 10, 20);
    final b = healthEnergyBucketBounds(start, end, now);
    expect(b.first, start);
    expect(b.last, now);
    expect(b.length - 1, 11);
    // A past day still gets every hour.
    expect(healthEnergyBucketBounds(start, end, DateTime(2026, 8, 7)).length,
        25);
  });

  test('legacy steps behind the export cursor get purged once', () async {
    final stored = <String, String>{};
    final deletes = <(DateTime, DateTime)>[];
    Future<void> run(String cursor) => purgeLegacyStepsBehindCursor(
      cursor: cursor,
      getCursor: (name) async => stored[name],
      setCursor: (name, value) async => stored[name] = value,
      deleteSteps: (s, e) async {
        deletes.add((s, e));
        return true;
      },
    );

    await run('2026-08-01');
    expect(deletes, hasLength(1));
    expect(deletes.single.$2, DateTime(2026, 8, 2));
    await run('2026-08-03');
    expect(deletes, hasLength(1), reason: 'one-shot');
  });

  test('a first export with no cursor finishes the purge before it writes',
      () async {
    final stored = <String, String>{};
    final deletes = <(DateTime, DateTime)>[];
    Future<void> run(String cursor) => purgeLegacyStepsBehindCursor(
      cursor: cursor,
      getCursor: (name) async => stored[name],
      setCursor: (name, value) async => stored[name] = value,
      deleteSteps: (s, e) async {
        deletes.add((s, e));
        return true;
      },
    );
    await run('');
    expect(deletes, hasLength(1));
    expect(deletes.single.$2.isAfter(DateTime.now()), isTrue);
    // The next pass, cursor advanced over freshly written steps: no purge.
    await run('2026-08-03');
    expect(deletes, hasLength(1));
  });

  test('a purge the store did not confirm is retried, not marked done',
      () async {
    final stored = <String, String>{};
    var attempts = 0;
    Future<bool> run(Future<bool> Function() answer) =>
        purgeLegacyStepsBehindCursor(
          cursor: '2026-08-01',
          getCursor: (name) async => stored[name],
          setCursor: (name, value) async => stored[name] = value,
          deleteSteps: (s, e) {
            attempts++;
            return answer();
          },
        );
    expect(await run(() async => false), isFalse);
    expect(await run(() async => throw StateError('store')), isFalse);
    expect(stored, isEmpty, reason: 'no marker, so step writes stay held');
    expect(await run(() async => true), isTrue);
    expect(await run(() async => true), isTrue);
    expect(attempts, 3, reason: 'done once confirmed');
  });

  test('only strap counter steps are exported', () {
    const span = {'start_ts': 1000, 'end_ts': 4600, 'steps': 30};
    final out = healthStepSpans({
      'steps': {
        'source': 'strap_counter',
        'spans': [span, {'start_ts': 5000, 'end_ts': 5000, 'steps': 3}],
      },
    });
    expect(out, hasLength(1));
    expect(out.single.steps, 30);
    expect(out.single.start.millisecondsSinceEpoch, 1000000);
    // The phone already writes its own steps to the store.
    for (final source in ['phone', 'strap', 'mixed', null]) {
      expect(healthStepSpans({'steps': {'source': source, 'spans': [span]}}),
          isEmpty);
    }
  });

  test('basal is hourly energy on Apple, one kcal/day rate on Health Connect',
      () {
    // UTC so a DST change on the host can't alter the day's length.
    final start = DateTime.utc(2026, 8, 5);
    final day = [for (var h = 0; h <= 24; h++) start.add(Duration(hours: h))];
    final apple = healthBasalEnergySamples(day, 1680, isApplePlatform: true);
    expect(apple, hasLength(24));
    expect(apple.first.value, 70);
    expect(apple.last.end, day.last);

    // Worn 6 h of the day: 420 kcal of basal is still a 1680 kcal/day rate.
    final bmr = healthBmrKcalDay(const Profile(
        ageYears: 30, weightKg: 70, heightCm: 180, sex: 'm'));
    expect(bmr, 1680);
    final hc = healthBasalEnergySamples(day, 420,
        isApplePlatform: false, bmrKcalDay: bmr);
    expect(hc.single.value, 1680);
    expect(hc.single.start, start);
    expect(
        healthBasalEnergySamples([start], 5,
            isApplePlatform: false, bmrKcalDay: bmr),
        isEmpty);
    // No height, no rate, no record.
    final none =
        healthBmrKcalDay(const Profile(ageYears: 30, weightKg: 70, sex: 'm'));
    expect(none, isNull);
    expect(
        healthBasalEnergySamples(day, 420,
            isApplePlatform: false, bmrKcalDay: none),
        isEmpty);
  });

  test('Health Connect days behind the cursor are replayed once for basal',
      () async {
    // '1' is an install that already ran the earlier rewrite.
    final stored = <String, String>{
      'health_export_through': '2026-08-01',
      kHealthBasalRateRewriteCursor: '1',
    };
    Future<void> run({required bool apple}) => ensureHealthBasalRateRewrite(
          getCursor: (name) async => stored[name],
          setCursor: (name, value) async => stored[name] = value,
          isApplePlatform: apple,
        );
    await run(apple: true);
    expect(stored['health_export_through'], '2026-08-01');
    await run(apple: false);
    expect(stored['health_export_through'], '');
    stored['health_export_through'] = '2026-08-03';
    await run(apple: false);
    expect(stored['health_export_through'], '2026-08-03', reason: 'one-shot');
  });
}
