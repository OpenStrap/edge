// A live IMU stream that stops and restarts must not leave the half-filled
// minute from before the pause in the next chunk: its clock would span the
// pause, the measured rate would fall under the floor and the first minute
// after the restart would be refused. Step calibration starts and stops the
// stream per routine, so this is reachable from it.

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';

// 100 Hz walking-shaped |a| (g): a ~2 Hz gait oscillation on the 1 g baseline.
List<double> _walkFrame(int frameIndex, int samples) => [
      for (var i = 0; i < samples; i++)
        1.0 +
            0.45 *
                math.sin(
                  2 * math.pi * 2.0 * ((frameIndex * samples + i) / 100.0),
                ),
    ];

const _startMs = 1785600000000;

// Frames arrive 10 per second, 10 samples each, from [fromMs].
int _feed(AppState app, int fromMs, int seconds, {int frameBase = 0}) {
  var ms = fromMs;
  for (var i = 0; i < seconds * 10; i++) {
    app.debugFeedLiveAccel(_walkFrame(frameBase + i, 10), atMs: ms);
    ms += 100;
  }
  return ms;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_live_pedometer_gap_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('a minute started before a long stop counts again after the restart',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);

    // 30 s, then the stream stops for two minutes and comes back for a minute.
    final end = _feed(app, _startMs, 30);
    expect(app.liveStrapRawSteps, greaterThan(0), reason: 'the live partial');
    _feed(app, end + 120000, 60, frameBase: 300);

    // Without the gap guard the first 6000 samples span the pause, run at
    // ~40 Hz and are refused, the readout then falls back to the committed
    // count, which is 0. A clean minute of 2 steps a second is ~120.
    expect(app.liveStrapRawSteps, greaterThan(100),
        reason: 'the minute after the restart is a clean chunk');
  });

  test('a stall under a minute keeps its partial: the chunk still counts',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);

    final end = _feed(app, _startMs, 30);
    // 20 s stall inside the minute: 6000 samples over ~80 s is 75 Hz, over the
    // floor, so this chunk counted before and still does.
    _feed(app, end + 20000, 30, frameBase: 300);
    expect(app.liveStrapRawSteps, greaterThan(0));
  });

  test('releasing one owner keeps the partial while another still streams',
      () async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);

    _feed(app, _startMs, 30);
    // The foreground owner still wants the IMU stream, so the minute is still
    // filling and must not be thrown away.
    expect(app.engine.imuStreamWanted, isTrue);
    final before = app.liveStrapRawSteps;
    app.discardLivePartialMinute();
    expect(app.liveStrapRawSteps, before);
    expect(before, greaterThan(0));
  });
}
