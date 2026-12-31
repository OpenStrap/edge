// Detailed recording: the per-device switch that has a wearable bank what our
// own stager and beat maths need (inputs/raw_inputs.dart), and the overnight
// session of the two that can only send it live.
//
// A Polar Loop records on its own memory and hands files over at each sync. A
// Helio Strap and a Garmin watch send acceleration (and the watch its beats)
// only while connected, so between [_kNightFromHour] and [_kNightToHour] their
// sync stays connected after the stored history is in, and the app starts one
// itself when the night begins ([NightStream.arm]).
//
// OFF BY DEFAULT, and off means the sync is exactly what it was.
//
// ponytail: a phone out of reach is retried every [_kRetry], and only while the
// app is running; a dedicated keep-alive service if real nights show holes.

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../compute/inputs/canonical.dart' show activeWearable;
import '../data/db.dart';
import 'adapters/_registry.dart' show TimeAnchor;
import 'adapters/adapter.dart';

const int _kNightFromHour = 21, _kNightToHour = 10;
const Duration _kRetry = Duration(minutes: 5);

/// The [BandNote] a session sends when its stored history is in and it goes on
/// streaming. Its value: whether that history came in whole.
const String kNightStreamNote = 'night_stream';

String detailedRecordingCursor(String family) => 'detailed_recording:$family';

/// Whether [deviceId] should bank raw seconds: its switch is on and it is the
/// wearable whose days we derive.
Future<bool> detailedRecording(String family, String deviceId) async {
  if (await LocalDb.getCursor(detailedRecordingCursor(family)) != '1') {
    return false;
  }
  return (await activeWearable())?.$1 == deviceId;
}

/// The Unix second a night's stream begun at [now] runs to, or null by day.
int? nightEndSec(DateTime now) {
  if (now.hour >= _kNightToHour && now.hour < _kNightFromHour) return null;
  final end = DateTime(now.year, now.month,
      now.hour >= _kNightFromHour ? now.day + 1 : now.day, _kNightToHour);
  return end.millisecondsSinceEpoch ~/ 1000;
}

/// How long from [now] until a night's stream may begin: nothing at night.
Duration untilNight(DateTime now) => nightEndSec(now) != null
    ? Duration.zero
    : DateTime(now.year, now.month, now.day, _kNightFromHour).difference(now);

bool get _headless => switch (WidgetsBinding.instance.lifecycleState) {
      null || AppLifecycleState.detached => true,
      _ => false,
    };

/// [nightEndSec] for a device whose detailed recording is on. Null in a
/// headless isolate, which does not live long enough to hold a night.
Future<int?> nightStreamUntil(String family, String deviceId) async {
  if (_headless) return null;
  final end = nightEndSec(DateTime.now());
  return end != null && await detailedRecording(family, deviceId) ? end : null;
}

/// Runs a link's session so that one which goes on streaming answers its
/// caller as soon as the stored history is in, and comes back when it drops.
class NightStream {
  NightStream(this._session, {required this.stop, required this.wanted});

  final Future<bool> Function() _session;

  /// Ends the running session.
  final Future<void> Function() stop;

  /// Whether the paired device's detailed recording is on.
  final Future<bool> Function() wanted;

  Future<void>? _running;
  Completer<bool>? _answer;
  Timer? _next;
  bool _streaming = false;

  /// A session is running and its stored history is still coming in, so
  /// [sync] would be refused.
  bool get fetching => _running != null && !_streaming;

  /// One sync. While a session runs a second call is refused, except that a
  /// person's (the app is on screen) ends a night's stream and syncs again,
  /// and a background one leaves a stream that is still wanted alone.
  Future<bool> sync() async {
    final running = _running;
    if (running != null) {
      if (!_streaming) return false;
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        if (await wanted()) return true;
        // Ended or replaced meanwhile: that session is not this call's to stop.
        if (_running != running) return false;
      }
      _streaming = false;
      await stop();
      await running;
      if (_running != null) return false;
    }
    _next?.cancel();
    final answer = _answer = Completer<bool>();
    void done(bool ok) {
      if (!answer.isCompleted) answer.complete(ok);
    }

    _running = _session().then(done, onError: (Object _) => done(false))
        .whenComplete(() {
      _running = null;
      _streaming = false;
      unawaited(arm(nightWait: _kRetry));
    });
    return answer.future;
  }

  /// The session's history is in and it goes on streaming, unless it was
  /// switched off while that came in.
  Future<void> started(bool ok) async {
    final running = _running;
    _streaming = true;
    final a = _answer;
    if (a != null && !a.isCompleted) a.complete(ok);
    if (!await wanted() && running != null && _running == running) await stop();
  }

  /// Has the next night start by itself: [nightWait] from now when it is night,
  /// else at [_kNightFromHour]. Called whenever the app comes on screen,
  /// a sleeping phone's timers being late, and when a session ends.
  Future<void> arm({Duration nightWait = Duration.zero}) async {
    try {
      if (_headless || _running != null) return;
      if (!await wanted() || _running != null) return;
      _next?.cancel();
      final wait = untilNight(DateTime.now());
      _next = Timer(
          wait == Duration.zero ? nightWait : wait, () => unawaited(sync()));
    } catch (_) {/* the store is closing; the next sync starts over */}
  }
}

/// Folds a live acceleration stream to one mean per second.
class AccelSeconds {
  int? _sec;
  double _x = 0, _y = 0, _z = 0;
  int _n = 0;

  /// Adds samples that arrived in [sec]; returns the second before it once
  /// that one is over.
  NeutralSample? add(int sec, List<(double, double, double)> g) {
    final out = sec == _sec ? null : take();
    _sec = sec;
    for (final (x, y, z) in g) {
      _x += x;
      _y += y;
      _z += z;
      _n++;
    }
    return out;
  }

  /// The second being filled, and starts over.
  NeutralSample? take() {
    final sec = _sec, n = _n;
    final mean = n == 0 ? null : (_x / n, _y / n, _z / n);
    _sec = null;
    _x = _y = _z = 0;
    _n = 0;
    return sec == null || mean == null
        ? null
        : NeutralSample(
            anchor: TimeAnchor.arrival, tsEpoch: sec, accelG: mean);
  }
}
