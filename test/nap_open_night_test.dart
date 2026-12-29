// #1431: pieces of a night were listed as possible naps. A sync before the
// night was complete proposed them, and nothing took them back once the night
// covered them, so Confirm could only fail.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/substrate.dart';
import 'package:openstrap_edge/data/activity_store.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';

final _midnight = DateTime(2026, 11, 11);
int _at(int h, int m) =>
    DateTime(2026, 11, 11, h, m).millisecondsSinceEpoch ~/ 1000;

/// 1 Hz from midnight to [edge]: still with a low HR inside [sleep], moving
/// with an awake HR everywhere else.
Substrate _record(int edge, List<(int, int)> sleep) {
  final t0 = _at(0, 0), n = edge - t0;
  final asleep = [
    for (var i = 0; i < n; i++)
      sleep.any((b) => t0 + i >= b.$1 && t0 + i < b.$2),
  ];
  // A ramp, not an alternation: the rolling median erases a 1 Hz square wave.
  double rad(int i) => (i % 9) * 10.0 * math.pi / 180.0;
  return Substrate(
    tsSec: [for (var i = 0; i < n; i++) t0 + i],
    hr: [for (final a in asleep) a ? 54 : 78],
    rrTsMs: const [],
    rrMs: const [],
    ax: [for (var i = 0; i < n; i++) asleep[i] ? 0.0 : math.cos(rad(i))],
    ay: List<double>.filled(n, 0),
    az: [for (var i = 0; i < n; i++) asleep[i] ? 1.0 : math.sin(rad(i))],
    spo2Red: List<int>.filled(n, 0),
    spo2Ir: List<int>.filled(n, 0),
    skinTemp: List<int>.filled(n, 0),
    skinContact: List<int>.filled(n, 0),
  );
}

void main() {
  group('a bout that may still be the night is not asked about', () {
    List<int> asked(int edge, List<(int, int)> sleep, {(int, int)? night}) {
      final out = <Map<String, dynamic>>[];
      DerivationEngine.debugAttachNaps(
        <String, dynamic>{},
        <String, dynamic>{},
        _record(edge, sleep),
        night?.$1 ?? 0,
        night?.$2 ?? 0,
        candidates: out,
        attributionStartSec: _at(0, 0),
        attributionEndSec: _at(24, 0),
        dataEdgeSec: edge,
      );
      // To the minute: the detector's smoothing moves a start by a few seconds.
      return [for (final c in out) (c['start'] as int) ~/ 60 * 60];
    }

    final night = (_at(0, 30), _at(3, 15));
    final bout = (_at(3, 42), _at(4, 59));

    test('held just after it ends, asked once the night cannot resume', () {
      expect(asked(_at(5, 10), [night, bout], night: night), isEmpty);
      expect(asked(_at(6, 28), [night, bout], night: night), isEmpty);
      expect(asked(_at(6, 30), [night, bout], night: night), [bout.$1]);
    });

    test('bouts chained to the night are held together', () {
      final later = (_at(6, 10), _at(7, 20));
      // 04:59 is long past, but the bout after it is not.
      expect(asked(_at(7, 40), [night, bout, later], night: night), isEmpty);
      expect(asked(_at(8, 55), [night, bout, later], night: night),
          [bout.$1, later.$1]);
    });

    test('with no night found yet, the first bouts are held', () {
      final first = (_at(2, 0), _at(2, 40));
      expect(asked(_at(3, 0), [first]), isEmpty);
      expect(asked(_at(4, 15), [first]), [first.$1]);
    });

    test('a bout after midnight still holds the evening one', () {
      final evening = (_at(22, 50), _at(23, 30));
      final next = (_at(24, 41), _at(25, 20));
      expect(asked(_at(25, 30), [evening, next]), isEmpty);
      expect(asked(_at(26, 55), [evening, next]), [evening.$1]);
    });

    test('an afternoon nap is asked about straight away', () {
      final full = (_at(0, 30), _at(7, 30));
      final nap = (_at(14, 0), _at(14, 50));
      expect(asked(_at(15, 0), [full, nap], night: full), [nap.$1]);
    });
  });

  group('storing the night', () {
    late Database db;
    late ActivityStore store;

    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });
    setUp(() async {
      await LocalDb.close();
      LocalDb.dbName = 'nap_open_night_test.db';
      await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
      );
      db = await LocalDb.instance;
      await db.update('activity_review_meta', {'activated_at': _at(0, 0) - 86400});
      store = ActivityStore(db);
    });
    tearDown(() async {
      await LocalDb.close();
      await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
      );
    });

    Future<ActivitySuggestion> propose(int s, int e) async =>
        (await store.reconcile(ActivityKind.nap, [
          {'start': s, 'end': e, 'duration_min': 30, 'confidence': 0.7},
        ])).single;
    Future<void> storeNight(int s, int e) => LocalDb.putDayResult(
          dayId: dayLabelOf(_midnight),
          algoVersion: kAlgoVersion,
          payloadJson: jsonEncode({
            'sleep': {
              'window': {
                'value': {'onset_ms': s * 1000, 'offset_ms': e * 1000}
              }
            }
          }),
          windowJson: '{}',
          source: 'band',
          series: const {},
        );
    Future<List<String>> pending() async =>
        [for (final s in await store.pending(nowTs: _at(15, 0))) s.id];

    test('retires the nap suggestions it covers and no others', () async {
      final inside = await propose(_at(3, 42), _at(4, 59));
      final before = await propose(_at(0, 0) - 7200, _at(0, 0) - 5400);
      final after = await propose(_at(14, 0), _at(14, 50));
      await storeNight(_at(0, 30), _at(7, 30));
      expect(await pending(), unorderedEquals([before.id, after.id]));
      expect(await store.get(inside.id), isNull);
    });

    test('a night corrected off a nap lets it be proposed again', () async {
      final nap = await propose(_at(3, 42), _at(4, 59));
      await storeNight(_at(0, 30), _at(7, 30));
      expect(await pending(), isEmpty);
      await storeNight(_at(0, 30), _at(3, 15));
      final again = await propose(_at(3, 42), _at(4, 50));
      expect(again.id, nap.id);
      // A screen still showing the old one cannot save its times.
      await expectLater(
          store.confirm(nap, startTs: nap.startTs, endTs: nap.endTs),
          throwsA(isA<ActivityReviewException>()));
      expect(
          await store.confirm(again, startTs: again.startTs, endTs: again.endTs),
          isTrue);
    });

    test('times moved off the night are saved though it removed the nap',
        () async {
      final nap = await propose(_at(3, 42), _at(4, 59));
      await storeNight(_at(0, 30), _at(7, 30));
      Future<bool> save(int s, int e, {required bool edited}) =>
          store.confirm(nap, startTs: s, endTs: e, edited: edited);
      final refused = throwsA(isA<ActivityReviewException>());
      await expectLater(
          save(nap.startTs, nap.endTs, edited: false), refused);
      await expectLater(save(_at(4, 0), _at(5, 0), edited: true), refused);
      expect(await save(_at(8, 0), _at(8, 40), edited: true), isTrue);
      // The same save again is a no-op; another over that nap is refused.
      expect(await save(_at(8, 0), _at(8, 40), edited: true), isFalse);
      await expectLater(save(_at(8, 0), _at(8, 50), edited: true), refused);
      final saved = (await db.query('sleep_nap')).single;
      expect([saved['start_ts'], saved['end_ts'], saved['source']],
          [_at(8, 0), _at(8, 40), 'manual']);
      // Still a no-op once the night no longer covers the old times.
      await storeNight(_at(0, 30), _at(3, 15));
      expect(await save(_at(8, 0), _at(8, 40), edited: true), isFalse);
    });

    test('moved times are not saved when no night removed the nap', () async {
      final nap = await propose(_at(3, 42), _at(4, 59));
      await db.delete('activity_suggestions'); // as erasing the day does
      await expectLater(
          store.confirm(nap,
              startTs: _at(8, 0), endTs: _at(8, 40), edited: true),
          throwsA(isA<ActivityReviewException>()));
      expect(await db.query('sleep_nap'), isEmpty);
    });

    test("an erased day stays empty though the next day's night covers the nap",
        () async {
      Future<void> keep(String day, Map<String, dynamic> payload) =>
          LocalDb.putDayResult(
            dayId: day,
            algoVersion: kAlgoVersion,
            payloadJson: jsonEncode(payload),
            windowJson: '{}',
            source: 'band',
            series: const {},
          );
      final before = dayLabelOf(_midnight.subtract(const Duration(hours: 12)));
      await keep(before, const {});
      final nap = await propose(_at(0, 0) - 3600, _at(0, 0) - 1200);
      await storeNight(_at(0, 0) - 5400, _at(7, 30));
      expect(await store.get(nap.id), isNull);
      await LocalDb.deleteDays({before});
      await expectLater(
          store.confirm(nap,
              startTs: _at(0, 0) - 36000,
              endTs: _at(0, 0) - 33600,
              edited: true),
          throwsA(isA<ActivityReviewException>()));
      expect(await db.query('sleep_nap'), isEmpty);
    });

    test('a nap held back for the night can still remind', () async {
      final nap = await propose(_at(3, 42), _at(4, 59));
      expect(await store.mayNotifyNew(nap, nowTs: _at(8, 20)), isTrue);
      expect(await store.mayNotifyNew(nap, nowTs: _at(8, 29)), isFalse);
      await storeNight(_at(0, 30), _at(7, 30));
      expect(await store.mayNotifyNew(nap, nowTs: _at(8, 20)), isFalse);
      // Back under the same id but shorter: its own end decides.
      await storeNight(_at(0, 30), _at(3, 15));
      expect((await propose(_at(3, 42), _at(4, 30))).id, nap.id);
      expect(await store.mayNotifyNew(nap, nowTs: _at(8, 20)), isFalse);
      expect(await store.mayNotifyNew(nap, nowTs: _at(7, 50)), isTrue);
    });

    test('a nap the user turned down stays turned down', () async {
      final nap = await propose(_at(3, 42), _at(4, 59));
      await store.discard(nap);
      await storeNight(_at(0, 30), _at(7, 30));
      expect((await store.get(nap.id))!.status, ActivityReviewStatus.discarded);
    });

    test('an import does not wait for data that never comes', () async {
      // No night, and the file ends 40 minutes after the nap.
      final nap = (_at(4, 0), _at(4, 50));
      await DerivationEngine().deriveImportedDays(
          _record(_at(5, 30), [nap]), const Profile(), {dayLabelOf(_midnight)});
      expect([for (final s in await store.pending(nowTs: _at(15, 0))) s.kind],
          [ActivityKind.nap]);
    });

    test('retires one filed under the day before', () async {
      await propose(_at(0, 0) - 1500, _at(0, 0) - 300);
      await storeNight(_at(0, 0) - 1800, _at(7, 30));
      expect(await pending(), isEmpty);
    });
  });
}
