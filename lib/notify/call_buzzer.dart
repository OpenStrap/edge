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
  static const repeatEvery = Duration(seconds: 2);
  static const pollEvery = Duration(seconds: 1);

  /// 45 buzzes at 2 s: a missed end-of-call never buzzes longer than 90 s.
  static const maxBuzzes = 45;

  final Future<void> Function() buzz;
  final bool Function() isConnected;

  /// Hold / release the live HR stream that keeps the app awake in background.
  final VoidCallback retainWake, releaseWake;
  final Future<bool> Function() quietNow;
  final bool supported;

  bool _enabled = false;
  bool get enabled => _enabled;
  bool _disposed = false;
  bool _ringing = false;
  int _buzzes = 0;
  int _generation = 0;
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

  Future<void> reloadFromPrefs() async {
    if (!supported) return;
    final prefs = await SharedPreferences.getInstance();
    await _apply(prefs.getBool(prefKey) ?? false);
  }

  Future<void> setEnabled(bool on) async {
    if (!supported) return;
    await _apply(on);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKey, on);
  }

  Future<void> _apply(bool on) async {
    if (_disposed || on == _enabled) return;
    _enabled = on;
    if (on) {
      retainWake();
    } else {
      releaseWake();
      onRinging(false);
    }
    notifyListeners();
    try {
      await channel.invokeMethod<void>(on ? 'start' : 'stop');
    } catch (_) {/* native half absent: stay silent */}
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
    try {
      onRinging(await channel.invokeMethod<bool>('isRinging') ?? false);
    } catch (_) {/* next wake tries again */}
  }

  @visibleForTesting
  void onRinging(bool ringing) {
    final now = ringing && _enabled && !_disposed;
    if (now == _ringing) return;
    _ringing = now;
    _generation++;
    _timer?.cancel();
    _timer = null;
    if (now) unawaited(_start(_generation));
  }

  Future<void> _start(int generation) async {
    var quiet = false;
    try {
      quiet = await quietNow();
    } catch (_) {/* a failed prefs read must not silence calls */}
    // Answered, declined or switched off while the read was pending.
    if (quiet || generation != _generation) return;
    _buzzes = 0;
    _tick();
    _timer = Timer.periodic(repeatEvery, (_) => _tick());
  }

  void _tick() {
    if (_buzzes >= maxBuzzes) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _buzzes++;
    if (isConnected()) unawaited(buzz().catchError((_) {}));
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _timer?.cancel();
    if (supported) channel.setMethodCallHandler(null);
    super.dispose();
  }
}
