// Sleep outside the night that ran past 3 h was dropped by the nap cap, so a
// split night or a shift worker's second sleep appeared nowhere. It is now
// offered for review as a second sleep, and counts only once confirmed.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/nap_edits.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/activity_store.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/health_nap_export.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';

const _day = '2025-06-16';
int _at(int d, int h, [int m = 0]) =>
    DateTime(2025, 6, d, h, m).millisecondsSinceEpoch ~/ 1000;

const _profile = Profile(
    ageYears: 30, weightKg: 75, heightCm: 178, sex: 'm', restingHrManual: 55);

Future<Map> _derive() async {
  await DerivationEngine().runDays(_profile, {_day}, force: true);
  final row = await LocalDb.dayResult(_day);
  return jsonDecode(row!['payload_json'] as String) as Map;
}

num? _napMin(Map bundle) => (bundle['scalars'] as Map)['nap_min'] as num?;

void main() {
  late ActivityStore store;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'second_sleep_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    final db = await LocalDb.instance;
    await db.update('activity_review_meta', {'activated_at': 0});
    store = ActivityStore(db);
    // Night 23:00-06:00, up and moving, asleep again 11:00-15:00.
    final batch = db.batch();
    for (var t = _at(15, 20); t < _at(16, 18); t++) {
      final asleep = (t >= _at(15, 23) && t < _at(16, 6)) ||
          (t >= _at(16, 11) && t < _at(16, 15));
      final rad = asleep ? 0.0 : (t % 9) * 10.0 * math.pi / 180.0;
      batch.insert('decoded_onehz', {
        'device_id': LocalDb.kPrimaryDeviceId,
        'ts_ms': t * 1000,
        'rec_ts': t,
        'counter': t - _at(15, 20),
        'hr': asleep ? 54 : 78,
        'ax': math.cos(rad),
        'ay': 0.0,
        'az': math.sin(rad),
        'device_family': 'gen5',
      });
    }
    await batch.commit(noResult: true);
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('is offered, counts only once confirmed, and survives a re-derive',
      () async {
    expect(_napMin(await _derive()), 0);
    final s = (await (await LocalDb.instance)
            .query('activity_suggestions', where: "kind = 'nap'"))
        .map(ActivitySuggestion.fromRow)
        .single;
    expect(s.isSecondSleep, isTrue);
    expect(s.startTs, closeTo(_at(16, 11), 600));
    expect(s.endTs, closeTo(_at(16, 15), 600));

    // The opt-in that logs clear naps by itself never logs hours of sleep.
    final sure = ActivitySuggestion(
        id: s.id,
        kind: s.kind,
        startTs: s.startTs,
        endTs: s.endTs,
        revision: s.revision,
        details: const {'confidence': 0.85});
    expect(ActivityStore.napAutoLoggable(sure, 0), isFalse);

    await store.confirm(s, startTs: s.startTs, endTs: s.endTs);
    for (var i = 0; i < 2; i++) {
      final b = await _derive();
      expect(_napMin(b), closeTo(240, 15));
      expect(((b['naps'] as Map)['value'] as List), hasLength(1));
    }
  });

  test('times the user corrected are kept too, up to 6 h', () async {
    Future<ActivitySuggestion> offer(int start, int end) async =>
        (await store.reconcile(ActivityKind.nap, [
          {'start': start, 'end': end, 'duration_min': 200},
        ]))
            .single;

    final s = await offer(_at(18, 11), _at(18, 15));
    await expectLater(
        store.confirm(s,
            startTs: _at(18, 9), endTs: _at(18, 15, 1), edited: true),
        throwsA(isA<ActivityReviewException>()));
    await store.confirm(s,
        startTs: _at(18, 10), endTs: _at(18, 15), edited: true);
    final edits =
        await ActivityStore.napEdits(await LocalDb.instance, '2025-06-18');
    final kept = dropOversizedNaps(applyNapEdits(const [], edits));
    expect(napMinutes(kept), 300);

    // A nap stays a nap: its times cannot be stretched past 3 h.
    final n = await offer(_at(19, 14), _at(19, 15));
    await expectLater(
        store.confirm(n,
            startTs: _at(19, 11), endTs: _at(19, 15), edited: true),
        throwsA(isA<ActivityReviewException>()));
  });

  test('the notification is translated', () {
    for (final locale in AppLocalizations.supportedLocales) {
      if (locale.languageCode == 'en') continue;
      final l = lookupAppLocalizations(Locale(locale.languageCode));
      for (final text in [
        'Did you sleep again?',
        'A possible second sleep is ready to review.',
      ]) {
        expect(localizedNotificationText(l, text), isNot(text),
            reason: locale.languageCode);
      }
    }
  });

  test('only a confirmed second sleep gets past the 3 h cap', () {
    Map<String, dynamic> nap(int hours, {bool second = false}) => {
          'start': 0,
          'end': hours * 3600,
          'duration_min': hours * 60,
          if (second) 'second_sleep': true,
        };
    expect(dropOversizedNaps([nap(4)]), isEmpty);
    expect(dropOversizedNaps([nap(4, second: true)]), hasLength(1));
    expect(dropOversizedNaps([nap(7, second: true)]), isEmpty);
    bool exportable(bool second) => napWindowExportable(
        source: 'confirmed',
        startTs: 0,
        endTs: 4 * 3600,
        nowSec: 5 * 3600,
        secondSleep: second);
    expect(exportable(false), isFalse);
    expect(exportable(true), isTrue);
  });
}
