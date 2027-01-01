// A Garmin watch's live services through the real adapter and sqlite, and the
// rules of a session that goes on after its sync has answered.

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/garmin_link.dart';
import 'package:openstrap_edge/ble/night_stream.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/garmin_watch.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test('a night runs 21:00 to 10:00', () {
    int at(int d, int h) =>
        DateTime(2026, 12, d, h).millisecondsSinceEpoch ~/ 1000;
    expect(nightEndSec(DateTime(2026, 12, 4, 20, 59)), isNull);
    expect(nightEndSec(DateTime(2026, 12, 4, 21)), at(5, 10));
    expect(nightEndSec(DateTime(2026, 12, 5, 3)), at(5, 10));
    expect(nightEndSec(DateTime(2026, 12, 5, 10)), isNull);
    expect(untilNight(DateTime(2026, 12, 5, 10)), const Duration(hours: 11));
    expect(untilNight(DateTime(2026, 12, 5, 23)), Duration.zero);
  });

  test('a streaming session answers at once, is left alone in the background '
      'and ended by a sync on screen', () async {
    var sessions = 0, stops = 0;
    var wanted = true;
    late Completer<bool> session;
    late NightStream n;
    n = NightStream(() {
      sessions++;
      return (session = Completer<bool>()).future;
    }, stop: () async {
      stops++;
      session.complete(true);
    }, wanted: () async => wanted);

    expect(n.fetching, isFalse);
    final first = n.sync();
    await pumpEventQueue();
    expect(n.fetching, isTrue);
    expect(await n.sync(), isFalse, reason: 'history still coming in');
    await n.started(true);
    expect(await first, isTrue);
    expect(n.fetching, isFalse, reason: 'streaming: a tap may sync again');

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(await n.sync(), isTrue);
    expect([sessions, stops], [1, 0]);

    // Switched off since: a background sync ends it too.
    wanted = false;
    final off = n.sync();
    await pumpEventQueue();
    expect([sessions, stops], [2, 1]);
    // The one after it was let in before the switch was read: it ends there.
    await n.started(true);
    expect(await off, isTrue);
    await pumpEventQueue();
    expect([sessions, stops], [2, 2]);

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final again = n.sync();
    await pumpEventQueue();
    expect([sessions, stops], [3, 2]);
    session.complete(false);
    expect(await again, isFalse);

    // Switched off, nothing starts by itself.
    await n.arm();
    await Future<void>.delayed(Duration.zero);
    expect(sessions, 3);
  });

  test('a Garmin night: files first, then heart rate, beats and acceleration',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'night_stream_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    const id = 'garmin-night', now = 1800000000;
    await LocalDb.upsertDevice(
        id: id, adapterId: 'garmin', remoteId: 'AA:BB', label: 'garmin');
    final watch = GarminWatchScript(const {});
    // x = -1 g, y = 0, z = 1 g, three times over, packed 12 bits each.
    const g = [0x00, 0x0F, 0x00, 0x00, 0x01, 0xF0, 0x00, 0x00, 0x10, 0x00,
        0x0F, 0x00, 0x00, 0x01];
    final link = await GarminLink.instance.ingestForTest(id, (w) {
      final service = w.length >= 12 && w[0] == 0 && w[1] == 0 ? w[10] : 0;
      List<int> granted(int h) =>
          GarminWatchScript.control(0x01, [service, 0, 0, h]);
      return switch (service) {
        kGarminServiceRealtimeHr => [granted(10), [10, 0, 58]],
        kGarminServiceRealtimeHrv => [granted(11), [11, 0xE8, 0x03]],
        kGarminServiceRealtimeAccel => [granted(12)],
        _ => w[0] == 12 ? [[12, 0, 0, ...g]] : watch.reply(w),
      };
    }, nowSeconds: () => now, streamUntilSec: now + 60);
    expect(link.writes.map((w) => w.$2), contains(equals([12, 1])));
    final db = await LocalDb.instance;
    final row = (await db.query('decoded_onehz')).single;
    expect([row['hr'], row['ax'], row['ay'], row['az']], [58, -1.0, 0.0, 1.0]);
    expect((await db.query('decoded_rr')).single['rr_ms'], 1000);
    await LocalDb.close();
  });
}
