// The corroborated "Possible illness signs" push through the real
// `_runNotifications`, across passes.
//
// The corroborated notice has its own slot one step above the medical one, so
// a one-signal notice for the same night cannot take the slot it needs, and a
// presented corroborated notice burns the medical slot, so a pass that read an
// older rollup (RHR only) and lands late cannot buzz about a night already
// told about.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/notify/fired_keys.dart';
import 'package:openstrap_edge/notify/notification_center.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_ids.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String dir;
  final shown = <NotificationEvent>[];
  final original = NotificationCenter.instance.presentSink;
  // Read once from the real clock: the fired-key store prunes claims against
  // the real clock, so a fixed date would age out between passes.
  final today = todayLabel();
  final night = dayLabelBefore(today, 1)!;
  Future<void> runPass() =>
      DerivationEngine().runNotificationsForTest(today: today);

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_possible_illness_notice_engine_test.db';
    dir = await databaseFactory.getDatabasesPath();
    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    SharedPreferences.setMockInitialValues({'notif_quiet_enabled': false});
    NotificationIds.instance.resetForTest();
    shown.clear();
    NotificationCenter.instance.presentSink = (e,
        {bool allowPermissionPrompt = true}) async {
      shown.add(e);
      return true;
    };
  });

  tearDown(() async {
    NotificationCenter.instance.presentSink = original;
    await LocalDb.close();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  // A red RHR verdict about [night], with or without the elevated skin
  // temperature for the same night. Today is still settling.
  Future<void> seed({required bool temp}) => LocalDb.putBaseline(
        'crossday',
        jsonEncode({
          'illness': {'date': night, 'state': 'red'},
          if (temp) 'temp_illness': {'date': night, 'flag': 'elevated'},
          'recent': [
            {'date': today, 'unsettled': true},
          ],
        }),
      );

  test('the corroborated night buzzes once, under its own key', () async {
    await seed(temp: true);
    await runPass();
    await runPass();
    expect([for (final e in shown) e.dedupeKey],
        ['$night:exception:corroborated']);
    expect(shown.single.title, 'Possible illness signs');
    expect(shown.single.date, night);
  });

  // The temperature verdict arrives after the RHR one already buzzed: the
  // upgrade is news, and gets through once.
  test('RHR alone first, then both: the escalation buzzes once', () async {
    await seed(temp: false);
    await runPass();
    await seed(temp: true);
    await runPass();
    await runPass();
    expect([for (final e in shown) e.dedupeKey], [
      '$night:exception:medical',
      '$night:exception:corroborated',
    ]);
  });

  // A pass that read the rollup before the temperature verdict was stored,
  // and emits after the corroborated notice: it must not buzz again about a
  // night the corroborated notice already named.
  test('a late RHR-only plan after the corroborated one stays silent',
      () async {
    await seed(temp: true);
    await runPass();
    await seed(temp: false);
    await runPass();
    expect([for (final e in shown) e.dedupeKey],
        ['$night:exception:corroborated']);
  });

  // No window between the corroborated present and the record: the night's
  // medical slot is already held while the corroborated notice is on its way,
  // so a one-signal emit running at that moment in another pass or isolate
  // loses the atomic claim instead of buzzing a second time.
  test('the medical slot is held before the corroborated notice presents',
      () async {
    final heldDuringPresent = <bool>[];
    NotificationCenter.instance.presentSink = (e,
        {bool allowPermissionPrompt = true}) async {
      heldDuringPresent.add(
          await const FiredKeyStore().hasFired('$night:exception:medical'));
      shown.add(e);
      return true;
    };
    await seed(temp: true);
    await runPass();
    expect(heldDuringPresent, [true]);
    expect([for (final e in shown) e.dedupeKey],
        ['$night:exception:corroborated']);
  });

  // Not presented (here: the OS refused it): the held medical slot is given
  // back, so the night is not silenced by a notice nobody saw.
  test('a corroborated notice that did not present gives the slot back',
      () async {
    NotificationCenter.instance.presentSink = (e,
        {bool allowPermissionPrompt = true}) async => false;
    await seed(temp: true);
    await runPass();
    expect(await const FiredKeyStore().hasFired('$night:exception:medical'),
        isFalse);
    expect(
        await const FiredKeyStore().hasFired('$night:exception:corroborated'),
        isFalse);
  });
}
