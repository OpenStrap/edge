// What counts as "yesterday is already logged" for the daily log prompt, and
// the opt-in setting that gates it.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';
import 'package:openstrap_edge/ui2/daily_log_prompt.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _day = '2026-03-10';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await LocalDb.close();
    LocalDb.dbName = 'daily_log_prompt_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  group('dayLogged', () {
    test('an empty day is not logged', () async {
      expect(await dayLogged(_day), isFalse);
    });

    test('water alone is not a reflection', () async {
      await LocalDb.putJournalMetrics(_day, {
        'water_ml': const JournalMetricValue(500),
      });
      expect(await dayLogged(_day), isFalse);
    });

    test('a mood rating counts', () async {
      await LocalDb.putJournalMetrics(_day, {
        'mood': const JournalMetricValue(4),
      });
      expect(await dayLogged(_day), isTrue);
    });

    test('a written note counts', () async {
      await LocalDb.putJournal(_day, '[]', 'ok');
      expect(await dayLogged(_day), isTrue);
    });

    test('a journal row with no note and no tags does not count', () async {
      await LocalDb.putJournal(_day, '[]', '');
      expect(await dayLogged(_day), isFalse);
    });

    test('tags alone count', () async {
      await LocalDb.putJournal(_day, '["tired"]', '');
      expect(await dayLogged(_day), isTrue);
    });
  });

  group('dailyLogPromptEnabled', () {
    test('defaults to off', () async {
      expect((await NotificationPrefs.load()).dailyLogPromptEnabled, isFalse);
    });

    test('round-trips', () async {
      final on = const NotificationPrefs().copyWith(
        dailyLogPromptEnabled: true,
      );
      await on.save();
      expect((await NotificationPrefs.load()).dailyLogPromptEnabled, isTrue);
    });
  });
}
