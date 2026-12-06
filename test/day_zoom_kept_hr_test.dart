import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/ui2/screens/day_timeline.dart';

const _gone = 'no longer kept';

Widget _app() => MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (c) => SingleChildScrollView(
            child: Column(children: timelineBody(
              c,
              TimelineData(
                day: '1970-01-01',
                graph: DayGraph(
                  dayStart: 0,
                  hr: [for (var i = 0; i < 240; i++) 70.0],
                  movement: const [],
                ),
              ),
            )),
          ),
        ),
      ),
    );

Future<void> _zoom(WidgetTester t) async {
  final s = t.widget<RangeSlider>(find.byType(RangeSlider));
  s.onChanged!(const RangeValues(0, 60));
  await t.pump();
  s.onChangeEnd!(const RangeValues(0, 60));
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
  await t.pump();
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_day_zoom_kept_hr_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  testWidgets('zoom over rejected-only hr rows is not "no longer kept"',
      (t) async {
    final db = (await t.runAsync(() => LocalDb.instance))!;
    await t.runAsync(() async {
      await db.delete('decoded_onehz');
      await db.insert('decoded_onehz',
          {'rec_ts': 100, 'ts_ms': 100000, 'counter': 1, 'hr': 240, 'source': null});
    });
    await t.pumpWidget(_app());
    await _zoom(t);
    expect(find.textContaining(_gone), findsNothing);
  });

  testWidgets('zoom with no rows says "no longer kept"', (t) async {
    final db = (await t.runAsync(() => LocalDb.instance))!;
    await t.runAsync(() => db.delete('decoded_onehz'));
    await t.pumpWidget(_app());
    await _zoom(t);
    expect(find.textContaining(_gone), findsOneWidget);
  });
}
