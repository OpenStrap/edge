// The cue gates against the REAL widget tree: LiveStrength and LiveInterval
// BUILD the LiveShell, so they are its parents, not its descendants.

import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:openstrap_edge/voice/voice_cues.dart';
import 'package:openstrap_edge/voice/voice_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Port implements VoicePlayerPort {
  final plays = <String>[];
  /// When set, player setup waits on it: a cue sits in the queue, admitted but not playing.
  Completer<void>? gate;
  @override
  Stream<void> get onComplete => const Stream.empty();
  @override
  Future<void> setContext(AudioContext ctx) async {
    await gate?.future;
  }
  @override
  Future<void> stop() async {}
  @override
  Future<void> play(String path) async => plays.add(path.split('/').last);
}

/// Cue playback hops through real async work; drain it.
Future<void> flush(WidgetTester t) async {
  for (var i = 0; i < 3; i++) {
    await t.pump();
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late _Port port;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('voice_live');
    final pack = Directory('${dir.path}/voices/en-male')..createSync(recursive: true);
    File('${pack.path}/manifest.json').writeAsStringSync('{}');
    for (final c in ['rest', 'rest_over', 'done']) {
      File('${pack.path}/$c.m4a').writeAsBytesSync([1]);
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'),
            (c) async => dir.path);
    final files = Directory('assets/fonts/Manrope')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.ttf'));
    for (final family in const ['Manrope', '.SF Pro Text']) {
      final loader = FontLoader(family);
      for (final f in files) {
        loader.addFont(f
            .readAsBytes()
            .then((b) => ByteData.sublistView(Uint8List.fromList(b))));
      }
      await loader.load();
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(
        {'voice_enabled': true, 'voice_active': 'en-male'});
    await Prefs.ensureLoaded();
    await Prefs.reload();
    await VoiceStore.instance.init();
    VoiceCues.resetForTest();
    port = _Port(); 
    VoiceCues.portFactory = () => port;
  });
  tearDown(() {
    VoiceCues.resetForTest();
    LiveDraft.clear();
  });
  tearDownAll(() => dir.deleteSync(recursive: true));

  Widget frame(Widget c) =>
      MaterialApp(theme: buildTheme(Brightness.light), home: c);

  Future<void> strength(WidgetTester t, Completer<void>? hold) async {
    t.view.physicalSize = const Size(390 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final a = activityByName('weight_training')!;
    LiveDraft.begin(a);
    LiveDraft.current!.put('exercise_plan', ['bench_press']);
    await t.pumpWidget(frame(liveFor(a,
        host: ActivityHost(onFinish: (d) async {
          await hold?.future;
          return d;
        }))));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('Log set'));
    await flush(t);
  }

  Future<void> secs(WidgetTester t, int n) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(seconds: 1));
      await flush(t);
    }
  }

  testWidgets('strength: rest cues fire in a normal session', (t) async {
    await strength(t, null);
    expect(port.plays, ['rest.m4a']);
    await secs(t, 91);
    expect(port.plays, ['rest.m4a', 'rest_over.m4a']);
  });

  testWidgets('strength: no rest-over cue once finish() has started', (t) async {
    final hold = Completer<void>();
    await strength(t, hold);
    unawaited(t.state<LiveShellState>(find.byType(LiveShell)).finish());
    await secs(t, 91);
    expect(port.plays, ['rest.m4a'], reason: 'finishing is seen by the strength timer');
    hold.complete();
    await t.pumpAndSettle();
  });

  testWidgets('strength: the gate stays shut if the route goes while the save runs',
      (t) async {
    final hold = Completer<void>();
    await strength(t, hold);
    unawaited(t.state<LiveShellState>(find.byType(LiveShell)).finish());
    await t.pump();
    expect(LiveShellState.anyFinishingForTest, isTrue);
    // The route is torn down while onFinish is still pending.
    await t.pumpWidget(const SizedBox());
    expect(LiveShellState.anyFinishingForTest, isTrue,
        reason: 'dispose must not open the gate while the save is pending');
    hold.complete();
    await t.pumpAndSettle();
    expect(LiveShellState.anyFinishingForTest, isFalse,
        reason: 'the settled save opens it again for the next session');
  });

  testWidgets('strength: pausing drops a cue that is already queued', (t) async {
    port.gate = Completer<void>();
    await strength(t, null); // taps Log set: the rest cue is queued, held in setup
    expect(port.plays, isEmpty);
    await t.tap(find.bySemanticsLabel('Pause'));
    await t.pump();
    port.gate!.complete();
    await flush(t);
    expect(port.plays, isEmpty, reason: 'the queued cue was invalidated by pausing');
  });

  testWidgets('strength: an auto-pause drops a cue that is already queued', (t) async {
    port.gate = Completer<void>();
    await strength(t, null); // the rest cue is queued, held in player setup
    expect(port.plays, isEmpty);
    // The workout tick pauses the session by itself; the shell notices on its next tick.
    LiveDraft.current!.setPaused(true, auto: true);
    await t.pump(const Duration(seconds: 1));
    port.gate!.complete();
    await flush(t);
    expect(port.plays, isEmpty, reason: 'the queued cue was invalidated by the auto-pause');
  });

  Future<void> interval(WidgetTester t, Completer<void>? hold) async {
    t.view.physicalSize = const Size(390 * 3, 2200 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final a = activityByName('crossfit')!;
    LiveDraft.begin(a, workSec: 2, restSec: 2, rounds: 4);
    await t.pumpWidget(frame(liveFor(a,
        host: ActivityHost(onFinish: (d) async {
          await hold?.future;
          return d;
        }))));
    await t.pump();
  }

  testWidgets('interval: flips speak in a normal session', (t) async {
    await interval(t, null);
    await secs(t, 2);
    expect(port.plays, ['rest.m4a']);
  });

  testWidgets('interval: no cue on a flip after finish() has started', (t) async {
    final hold = Completer<void>();
    await interval(t, hold);
    unawaited(t.state<LiveShellState>(find.byType(LiveShell)).finish());
    await secs(t, 6);
    expect(port.plays, isEmpty);
    hold.complete();
    await t.pumpAndSettle();
  });
}
