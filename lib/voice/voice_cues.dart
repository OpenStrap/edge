import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'voice_models.dart';
import 'voice_store.dart';

/// Plays short voice cues from the active pack. Every path fails silently.
/// Audio ducks other apps (iOS playback + duckOthers, Android transient
/// may-duck focus) and never stops them.
class VoiceCues {
  static AudioPlayer? _player;
  static final _ctx = AudioContextConfig(
    focus: AudioContextConfigFocus.duckOthers,
    respectSilence: false,
  ).build();

  static Future<AudioPlayer> _p() async {
    final p = _player ??= AudioPlayer();
    await p.setAudioContext(_ctx);
    return p;
  }

  static Future<void> _play(File f) async {
    final p = await _p();
    await p.stop();
    await p.play(DeviceFileSource(f.path));
  }

  /// Plays [cueId] only if cues are on, a pack is active and the clip exists.
  static Future<void> say(String cueId) async {
    try {
      final f = VoiceStore.instance.cueFile(cueId);
      if (f != null) await _play(f);
    } catch (e) {
      debugPrint('[voice] say($cueId) failed: $e');
    }
  }

  /// Downloads the ~20 KB demo to the temp dir and plays it. No install needed.
  static Future<void> playDemo(VoicePack p) async {
    final c = http.Client();
    try {
      final r = await c.get(p.demoUrl).timeout(const Duration(seconds: 15));
      if (r.statusCode != 200 || r.bodyBytes.isEmpty || r.bodyBytes.length > 512 * 1024) {
        return;
      }
      final f = File('${(await getTemporaryDirectory()).path}/voice_demo_${p.id}.m4a');
      await f.writeAsBytes(r.bodyBytes, flush: true);
      await _play(f);
    } catch (e) {
      debugPrint('[voice] demo failed: $e');
    } finally {
      c.close();
    }
  }

  static Future<void> stop() async {
    try {
      await _player?.stop();
    } catch (_) {}
  }
}
