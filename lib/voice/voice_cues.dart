import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'voice_http.dart';
import 'voice_models.dart';
import 'voice_store.dart';

/// The little of AudioPlayer that VoiceCues uses, so tests can stand in a fake.
@visibleForTesting
abstract class VoicePlayerPort {
  Stream<void> get onComplete;
  Future<void> setContext(AudioContext ctx);
  Future<void> stop();
  Future<void> play(String path);
}

class _AudioPort implements VoicePlayerPort {
  final _p = AudioPlayer();
  @override
  Stream<void> get onComplete => _p.onPlayerComplete;
  @override
  Future<void> setContext(AudioContext ctx) => _p.setAudioContext(ctx);
  @override
  Future<void> stop() => _p.stop();
  @override
  Future<void> play(String path) => _p.play(DeviceFileSource(path));
}

/// Plays short voice cues from the active pack. Every path fails silently.
/// Audio ducks other apps (iOS playback + duckOthers, Android transient
/// may-duck focus) and never stops them.
class VoiceCues {
  static VoicePlayerPort? _player;

  @visibleForTesting
  static bool Function() isIosForTest = () => Platform.isIOS;

  @visibleForTesting
  static VoicePlayerPort Function() portFactory = _AudioPort.new;

  @visibleForTesting
  static void resetForTest() {
    _gen++;
    _player = null;
    _playing = null;
    _starting = false;
    _queue = Future.value();
    portFactory = _AudioPort.new;
    isIosForTest = () => Platform.isIOS;
  }
  static final _ctx = AudioContextConfig(
    focus: AudioContextConfigFocus.duckOthers,
    respectSilence: false,
  ).build();

  // iOS: audioplayers_darwin turns the session on when a clip ends and never
  // turns it off, so other apps would stay ducked. The runner deactivates it.
  static const _native = MethodChannel('openstrap/device_actions');

  /// Bumped by every play and stop. Work that started under an older value
  /// (a slow demo download, a cue queued behind another) drops itself.
  static int _gen = 0;
  static Future<void> _queue = Future.value();
  static Completer<void>? _playing;
  // True while a replacement clip is being stopped/started: a completion
  // that lands now belongs to the clip it replaces, not to the new one.
  static bool _starting = false;

  static Future<VoicePlayerPort> _p() async {
    var p = _player;
    if (p == null) {
      p = _player = portFactory();
      p.onComplete.listen((_) {
        if (!_starting) _ended();
      },
          onError: (Object e) => debugPrint('[voice] player stream error: $e'));
    }
    await p.setContext(_ctx);
    return p;
  }

  /// A clip finished (or was cut off): free the player and hand audio focus
  /// back so whatever was ducked comes up again.
  static Future<void> _releaseSession() async {
    try {
      if (isIosForTest()) await _native.invokeMethod<void>('release_audio_session');
    } catch (e) {
      debugPrint('[voice] release failed: $e');
    }
  }

  static Future<void> _ended() async {
    final done = _playing;
    _playing = null;
    try {
      await _player?.stop();
    } catch (e) {
      debugPrint('[voice] stop failed: $e');
    }
    await _releaseSession();
    if (done != null && !done.isCompleted) done.complete();
  }

  /// Starts [f] in call order: the queue serialises stop+play, a newer play or
  /// stop cancels one that has not started, and a clip that is playing is cut
  /// by the next. Completes when the clip ends or is cut, throws when it could
  /// not be started.
  static Future<void> _play(File f, int gen) {
    Object? failure;
    final started = _queue.then<Completer<void>?>((_) async {
      if (gen != _gen) return null;
      final done = Completer<void>();
      try {
        final p = await _p();
        if (gen != _gen) return null;
        final prev = _playing;
        _playing = done;
        _starting = true;
        if (prev != null && !prev.isCompleted) prev.complete();
        await p.stop();
        // stop() may have landed while the player was being stopped above.
        if (gen != _gen) {
          if (identical(_playing, done)) _playing = null;
          if (!done.isCompleted) done.complete();
          await _releaseSession();
          return done;
        }
        await p.play(f.path);
        // ...or while play() was starting: cut it now rather than let it run.
        if (gen != _gen) {
          await p.stop();
          if (identical(_playing, done)) _playing = null;
          if (!done.isCompleted) done.complete();
          await _releaseSession();
        }
      } catch (e) {
        debugPrint('[voice] play failed: $e');
        failure = e;
        if (identical(_playing, done)) _playing = null;
        if (!done.isCompleted) done.complete();
      } finally {
        _starting = false;
      }
      return done;
    });
    _queue = started.then((_) {}, onError: (_) {});
    return started.then((d) async {
      await d?.future;
      if (failure != null) throw failure!;
    });
  }

  @visibleForTesting
  static Future<void> playFile(File f) => _play(f, ++_gen);

  /// Plays [cueId] only if cues are on, a pack is active and the clip exists.
  static Future<void> say(String cueId) async {
    try {
      final f = VoiceStore.instance.cueFile(cueId);
      if (f == null) return;
      // Fire and queue; do not hold the caller for the clip's length.
      _play(f, ++_gen).ignore();
    } catch (e) {
      debugPrint('[voice] say($cueId) failed: $e');
    }
  }

  /// Downloads the ~20 KB demo to the temp dir and plays it. No install needed.
  /// Completes when the sample ended, was refused or was stopped, and throws
  /// when it could not be fetched or played, so the caller can say so.
  static Future<void> playDemo(VoicePack p) async {
    final gen = ++_gen;
    final c = http.Client();
    try {
      final bytes = await voiceGetBytes(c, p.demoUrl,
          maxBytes: 512 * 1024, timeout: const Duration(seconds: 15));
      if (gen != _gen) return;
      if (bytes.isEmpty) throw const HttpException('empty sample');
      final f = File('${(await getTemporaryDirectory()).path}/voice_demo_${p.id}.m4a');
      await f.writeAsBytes(bytes, flush: true);
      if (gen != _gen) return;
      await _play(f, gen);
    } catch (e) {
      debugPrint('[voice] demo failed: $e');
      // Stopped or replaced while it was loading: not a failure to report.
      if (gen == _gen) rethrow;
    } finally {
      c.close();
    }
  }

  /// Drops every cue that is queued or about to start. A clip already audible
  /// plays out; [stop] is the one that cuts it.
  static void cancelPending() => _gen++;

  /// Stops whatever is playing and cancels anything still downloading or queued.
  static Future<void> stop() async {
    _gen++;
    await _ended();
  }
}
