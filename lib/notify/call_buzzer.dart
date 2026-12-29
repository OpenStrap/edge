// call_buzzer.dart — buzz the strap while an incoming call rings. iOS ONLY.
//
// iOS lets an app see THAT a call is ringing (CXCallObserver: phone, FaceTime
// and VoIP apps that ring through CallKit), never who is calling. Android gets
// calls through NotificationRelay instead.
//
// A suspended app is told nothing, so while the switch is on this holds the
// live HR stream: each beat wakes the process, and [poll] re-reads the call
// list. That costs battery on both sides, which is why it is off by default.

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'notification_prefs.dart';

class CallBuzzer extends ChangeNotifier {
  CallBuzzer({
    required this.buzz,
    required this.isConnected,
    required this.retainWake,
    required this.releaseWake,
    Future<bool> Function()? quietNow,
    bool? supported,
  })  : quietNow = quietNow ?? _appQuietNow,
        supported = supported ?? Platform.isIOS;

  static const MethodChannel channel = MethodChannel('openstrap/call_monitor');
  static const prefKey = 'call_buzz_enabled';

  /// When the switch last moved, unix seconds. Battery drain measured across
  /// that moment mixes two rates, so forecasts start from here.
  static const sinceKey = 'call_buzz_since_sec';
  static const repeatEvery = Duration(seconds: 2);
  static const pollEvery = Duration(seconds: 1);

  /// 45 buzzes at 2 s: a missed end-of-call never buzzes longer than 90 s.
  static const maxBuzzes = 45;

  /// Buzz once, unless the callback says no when the command is about to go out.
  final Future<void> Function(bool Function() stillWanted) buzz;
  final bool Function() isConnected;

  /// Hold / release the live HR stream that keeps the app awake in background.
  final VoidCallback retainWake, releaseWake;
  final Future<bool> Function() quietNow;
  final bool supported;

  bool _enabled = false;
  bool get enabled => _enabled;
  /// Null when the switch was never touched on this phone.
  DateTime? _since;
  DateTime? get since => _since;
  bool _disposed = false;
  bool _ringing = false;
  int _ticks = 0;
  int _generation = 0, _events = 0, _change = 0, _applied = 0;
  Timer? _timer;
  final Stopwatch _sincePoll = Stopwatch();

  static Future<bool> _appQuietNow() async {
    final prefs = await NotificationPrefs.load();
    final t = DateTime.now();
    return prefs.inQuietHours(t.hour * 60 + t.minute);
  }

  Future<void> bootstrap() async {
    if (!supported) return;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'ringing') onRinging(call.arguments == true);
    });
    await reloadFromPrefs();
  }

  /// [restored]: the settings came from a backup file, so a switch that moves
  /// here moved now, whatever time this phone had stored for it.
  Future<void> reloadFromPrefs({bool restored = false}) async {
    if (!supported) return;
    final change = ++_change;
    final prefs = await SharedPreferences.getInstance();
    // A reset or a tap that came in during a wait is newer than this read.
    if (change != _change) return;
    final on = prefs.getBool(prefKey) ?? false;
    final sec = prefs.getInt(sinceKey);
    _since =
        sec == null ? null : DateTime.fromMillisecondsSinceEpoch(sec * 1000);
    if ((restored && on != _enabled) || (on && _since == null)) {
      await _stampSince(prefs, DateTime.now());
      if (change != _change) return;
    }
    await _apply(on);
  }

  /// False when the choice did not stick: the system would not report calls,
  /// or the setting could not be saved. Switching off always takes effect now,
  /// saved or not; switching on is undone if it fails.
  Future<bool> setEnabled(bool on) async {
    if (!supported || _disposed) return false;
    final change = ++_change;
    final moved = on != _enabled;
    final before = _since;
    if (!await _apply(on)) return false;
    // A later tap owns the outcome.
    if (change != _change) return true;
    var saved = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      final stamped = !moved || await _stampSince(prefs, DateTime.now());
      if (change != _change) return true;
      saved = await prefs.setBool(prefKey, on) && stamped;
    } catch (_) {/* reported as not saved */}
    if (change != _change) return true;
    if (!saved && on) {
      _since = before;
      await _apply(false);
      // The switch may have been written even though its time was not.
      try {
        final prefs = await SharedPreferences.getInstance();
        if (change == _change) await prefs.setBool(prefKey, false);
      } catch (_) {/* already reported as not saved */}
    }
    return saved;
  }

  /// Off in memory only, for a wipe that clears the stored settings itself.
  Future<void> stopForReset() async {
    _change++;
    _since = null;
    await _apply(false);
  }

  Future<bool> _stampSince(SharedPreferences prefs, DateTime at) {
    _since = at;
    return prefs.setInt(sinceKey, at.millisecondsSinceEpoch ~/ 1000);
  }

  /// False only when switching on and the native half did not start.
  Future<bool> _apply(bool on) async {
    if (_disposed) return false;
    if (on == _enabled) return true;
    final attempt = ++_applied;
    _enabled = on;
    if (on) {
      retainWake();
    } else {
      releaseWake();
      _setRinging(false);
    }
    notifyListeners();
    try {
      await channel.invokeMethod<void>(on ? 'start' : 'stop');
      return true;
    } catch (_) {
      if (!on) return true;
      // Nothing will ever report a call: do not keep the HR stream for it.
      if (attempt == _applied && !_disposed) await _apply(false);
      return false;
    }
  }

  /// Called on every engine update; a wake may be the only chance to notice a
  /// call that began while the app was suspended.
  void poll() {
    if (!_enabled) return;
    if (_sincePoll.isRunning && _sincePoll.elapsed < pollEvery) return;
    _sincePoll
      ..reset()
      ..start();
    unawaited(_poll());
  }

  Future<void> _poll() async {
    final events = _events;
    try {
      final ringing = await channel.invokeMethod<bool>('isRinging') ?? false;
      // An event that arrived meanwhile is newer than this answer.
      if (events == _events) _setRinging(ringing);
    } catch (_) {/* next wake tries again */}
  }

  @visibleForTesting
  void onRinging(bool ringing) {
    _events++;
    _setRinging(ringing);
  }

  void _setRinging(bool ringing) {
    final now = ringing && _enabled && !_disposed;
    if (now == _ringing) return;
    _ringing = now;
    _generation++;
    _timer?.cancel();
    _timer = null;
    if (!now) return;
    final ring = _generation;
    _ticks = 0;
    _timer = Timer.periodic(repeatEvery, (_) => unawaited(_tick(ring)));
    unawaited(_tick(ring));
  }

  Future<void> _tick(int ring) async {
    if (_ticks >= maxBuzzes) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    // Quiet ticks count too: the ceiling is on the ringing, not the buzzes.
    _ticks++;
    // Asked every time: quiet hours can begin or end while it rings.
    var quiet = false;
    try {
      quiet = await quietNow();
    } catch (_) {/* a failed prefs read must not silence calls */}
    if (quiet || ring != _generation || !isConnected()) return;
    // The write queue can hold a buzz behind slower commands. By the time its
    // turn comes the call may be over, or the next buzz already due.
    final queued = Stopwatch()..start();
    try {
      await buzz(() => ring == _generation && queued.elapsed < repeatEvery);
    } catch (_) {/* the next tick tries again */}
  }

  @override
  void dispose() {
    if (_enabled) {
      _enabled = false;
      releaseWake();
      unawaited(
          channel.invokeMethod<void>('stop').catchError((Object _) {}));
    }
    _disposed = true;
    _generation++;
    _timer?.cancel();
    if (supported) channel.setMethodCallHandler(null);
    super.dispose();
  }
}
