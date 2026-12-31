import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/series_codec.dart';
import 'package:openstrap_edge/integrations/tcx.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  late Directory tmp;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = await Directory.systemTemp.createTemp('openstrap_tcx_');
    PathProviderPlatform.instance = _Paths(tmp.path);
    LocalDb.dbName = 'openstrap_tcx_frozen_test.db';
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  });
  tearDownAll(() async {
    await LocalDb.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<void> put(String id, int st, int en, Object? trace) =>
      LocalDb.putSession({
        'id': id,
        'start_ts': st,
        'end_ts': en,
        'type': 'run',
        'status': 'done',
        'duration_min': (en - st) ~/ 60,
        'source': 'manual',
        'created_at': st * 1000,
        'trace_json': ?trace,
      });
  String trace(List<Map<String, Object>> hr) =>
      jsonEncode({'hr': SeriesCodec.encodeCurve(hr)});

  test(
    'aged workout takes HR from the encoded frozen trace, keeps unaligned first bucket',
    () async {
      const st = 1_714_600_040; // not minute aligned
      final b0 = st ~/ 60 * 60;
      await put(
        'old',
        st,
        st + 600,
        trace([
          for (var i = 0; i < 10; i++) {'t': b0 + i * 60, 'v': 120 + i},
        ]),
      );
      final a = await tcxActivityForSession('old');
      expect(a, isNotNull);
      expect(a!.hr.length, 10);
      expect(a.hr.first.bpm, 120);
      expect(a.hr.first.time.millisecondsSinceEpoch, st * 1000);
      expect(a.hr.last.bpm, 129);
    },
  );

  test('buckets outside [st, en] are dropped', () async {
    const st = 1_714_700_000;
    await put(
      'win',
      st,
      st + 120,
      trace([
        for (var i = -3; i < 6; i++) {'t': st + i * 60, 'v': 100 + i},
      ]),
    );
    final a = await tcxActivityForSession('win');
    expect(a!.hr.map((h) => h.bpm), [100, 101, 102]);
  });

  test('a stored distance is exported when there is no route', () async {
    const st = 1_714_750_000;
    await put('dist', st, st + 120, trace([{'t': st, 'v': 100}]));
    final db = await LocalDb.instance;
    await db.update('sessions', {'entered_distance_m': 5000.0},
        where: 'id = ?', whereArgs: ['dist']);
    final a = await tcxActivityForSession('dist');
    expect(buildTcx(a!), contains('<DistanceMeters>5000.0</DistanceMeters>'));
  });

  test('corrupt trace and no trace give null', () async {
    const st = 1_714_800_000;
    await put('bad', st, st + 600, '{not json');
    await put('none', st, st + 600, null);
    expect(await tcxActivityForSession('bad'), isNull);
    expect(await tcxActivityForSession('none'), isNull);
  });

  test('1 Hz rows win over the frozen trace', () async {
    const st = 1_714_900_000;
    await put(
      'live',
      st,
      st + 60,
      trace([
        {'t': st, 'v': 90},
        {'t': st + 60, 'v': 91},
      ]),
    );
    final db = await LocalDb.instance;
    for (var i = 0; i < 5; i++) {
      await db.insert('decoded_onehz', {
        'rec_ts': st + i,
        'ts_ms': (st + i) * 1000,
        'counter': i,
        'hr': 150,
      });
    }
    final a = await tcxActivityForSession('live');
    expect(a!.hr.every((h) => h.bpm == 150), isTrue);
  });

  test('partly pruned 1 Hz: frozen curve fills the minutes before the first row', () async {
    const st = 1_715_100_000;
    await put('part', st, st + 300, trace([
      for (var i = 0; i < 5; i++) {'t': st + i * 60, 'v': 100 + i},
    ]));
    final db = await LocalDb.instance;
    for (var i = 0; i < 3; i++) {
      await db.insert('decoded_onehz', {
        'rec_ts': st + 150 + i,
        'ts_ms': (st + 150 + i) * 1000,
        'counter': i,
        'hr': 150,
      });
    }
    final a = await tcxActivityForSession('part');
    expect(a!.hr.map((h) => h.bpm), [100, 101, 102, 150, 150, 150]);
  });

  test('a stored pause is left out of the lap time and the average', () async {
    const st = 1_715_200_020; // minute aligned
    final db = await LocalDb.instance;
    Future<void> pause(String id, int from, int to) => db.update(
        'sessions',
        {'pauses_json': jsonEncode([[(st + from) * 1000, (st + to) * 1000]])},
        where: 'id = ?',
        whereArgs: [id]);
    // Frozen minutes: the second is wholly paused, the third half.
    await put('pfrozen', st, st + 240, trace([
      {'t': st, 'v': 150},
      {'t': st + 60, 'v': 90},
      {'t': st + 120, 'v': 120},
      {'t': st + 180, 'v': 150},
    ]));
    await pause('pfrozen', 60, 150);
    final f = (await tcxActivityForSession('pfrozen'))!;
    expect(f.durationSec, 150);
    expect(f.hr.map((h) => (h.bpm, h.weightSec)),
        [(150, 60), (120, 30), (150, 60)]);

    // A pause inside one minute: the fixes on both sides keep their HR.
    await put('pmid', st, st + 60, trace([{'t': st, 'v': 140}]));
    await pause('pmid', 10, 40);
    final m = (await tcxActivityForSession('pmid'))!;
    expect(
        m.hr.map((h) => (h.time.millisecondsSinceEpoch ~/ 1000 - st, h.weightSec)),
        [(0, 10), (40, 20)]);
    // Two pauses inside one second of each other: no paused second is lost to
    // rounding, so the weights still add up to the active time.
    await put('pnear', st, st + 60, trace([{'t': st, 'v': 140}]));
    await db.update('sessions', {
      'pauses_json': jsonEncode([
        [st * 1000 + 20200, st * 1000 + 22800],
        [st * 1000 + 22900, st * 1000 + 23950],
      ])
    }, where: 'id = ?', whereArgs: ['pnear']);
    final near = (await tcxActivityForSession('pnear'))!;
    expect(near.durationSec, 57);
    expect(near.hr.fold<int>(0, (a, h) => a + h.weightSec), 57);

    final at = DateTime.fromMillisecondsSinceEpoch(st * 1000, isUtc: true);
    String hrAt(int sec) => buildTcx(TcxActivity(
          sport: m.sport,
          start: m.start,
          durationSec: m.durationSec,
          hr: m.hr,
          gps: [TcxPoint(at.add(Duration(seconds: sec)), 1, 1)],
        )).split('</Trackpoint>').singleWhere((t) => t.contains('<Position>'));
    expect(hrAt(5), contains('<Value>140</Value>'));
    expect(hrAt(25), isNot(contains('<HeartRateBpm>')));
    expect(hrAt(55), contains('<Value>140</Value>'));

    await put('paused', st, st + 30, null);
    await pause('paused', 10, 20);
    for (var i = 0; i < 30; i++) {
      await db.insert('decoded_onehz', {
        'rec_ts': st + i,
        'ts_ms': (st + i) * 1000,
        'counter': i,
        'hr': i >= 10 && i < 20 ? 90 : 150,
      });
    }
    final a = (await tcxActivityForSession('paused'))!;
    expect(a.durationSec, 20);
    expect(a.hr, hasLength(20));
    final xml = buildTcx(a);
    expect(xml, contains('<TotalTimeSeconds>20</TotalTimeSeconds>'));
    expect(xml, contains('<AverageHeartRateBpm><Value>150</Value>'));
  });

  test('flag-off sensor session does not leak its frozen trace', () async {
    const st = 1_715_000_000;
    await put(
      'off',
      st,
      st + 120,
      trace([
        {'t': st, 'v': 140},
        {'t': st + 60, 'v': 141},
      ]),
    );
    await LocalDb.stampSessionSensor('off', 'ble_hrs');
    addTearDown(() => LocalDb.sessionSensorSources = const {});
    LocalDb.sessionSensorSources = {'ble_hrs'};
    expect((await tcxActivityForSession('off'))!.hr, hasLength(2));
    LocalDb.sessionSensorSources = const {};
    expect(await tcxActivityForSession('off'), isNull);
  });

  test('summary avg is duration weighted across frozen and 1 Hz points', () {
    final t0 = DateTime.utc(2026, 1, 1);
    final xml = buildTcx(TcxActivity(
      sport: 'Running',
      start: t0,
      durationSec: 3600,
      hr: [
        for (var i = 0; i < 50; i++) TcxHr(t0.add(Duration(minutes: i)), 130, 60),
        for (var i = 0; i < 600; i++) TcxHr(t0.add(Duration(seconds: 3000 + i)), 170),
      ],
    ));
    expect(xml, contains('<AverageHeartRateBpm><Value>137</Value>'));
  });

  test('frozen minute point reaches gps fixes inside its bucket', () {
    final t0 = DateTime.utc(2026, 1, 1);
    final xml = buildTcx(TcxActivity(
      sport: 'Running',
      start: t0,
      durationSec: 120,
      hr: [TcxHr(t0, 120, 60), TcxHr(t0.add(const Duration(minutes: 1)), 130, 60)],
      gps: [
        TcxPoint(t0.add(const Duration(seconds: 30)), 1, 1),
        TcxPoint(t0.add(const Duration(seconds: 90)), 1, 1),
      ],
    ));
    expect(xml, contains('00:30Z</Time><Position><LatitudeDegrees>1.0</LatitudeDegrees><LongitudeDegrees>1.0</LongitudeDegrees></Position><HeartRateBpm><Value>120'));
    expect(xml, contains('01:30Z</Time><Position><LatitudeDegrees>1.0</LatitudeDegrees><LongitudeDegrees>1.0</LongitudeDegrees></Position><HeartRateBpm><Value>130'));
  });

  test('stored max_hr wins over the max of minute means', () {
    final t0 = DateTime.utc(2026, 1, 1);
    final xml = buildTcx(TcxActivity(
      sport: 'Running',
      start: t0,
      durationSec: 60,
      maxHr: 181,
      hr: [TcxHr(t0, 150, 60)],
    ));
    expect(xml, contains('<MaximumHeartRateBpm><Value>181</Value>'));
  });
}
