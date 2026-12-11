// Optional app lock. UI-only: it hides the screens behind the platform
// credential prompt and touches nothing else. BLE, headless sync, derivation,
// widgets and notifications never look at it.

import 'package:flutter/material.dart';
import 'package:local_auth/local_auth.dart';

import '../l10n/app_localizations.dart';
import '../ui2/theme.dart';
import 'prefs.dart';

const Duration kAppLockGrace = Duration(minutes: 1);

/// Whether coming back to the foreground should lock the app. [leftAt] is when
/// the app last went to the background (null: it has not). A clock moved
/// backwards while away counts as away too, so it cannot be used to skip the
/// prompt.
@visibleForTesting
bool shouldLockOnResume({
  required bool enabled,
  required DateTime? leftAt,
  required DateTime now,
  Duration grace = kAppLockGrace,
}) {
  if (!enabled || leftAt == null) return false;
  final away = now.difference(leftAt);
  return away.isNegative || away > grace;
}

/// Whether the screen should be blanked for the OS app switcher / recents
/// snapshot: lock on and the app is not the active foreground app. This is
/// only a cover. It never locks, so the system credential prompt (which makes
/// the app inactive) cannot cause a re-lock or a second prompt.
@visibleForTesting
bool shouldCover({required bool enabled, required AppLifecycleState state}) =>
    enabled && state != AppLifecycleState.resumed;

class AppLock extends ChangeNotifier {
  AppLock._();
  static final AppLock instance = AppLock._();

  static const String _kEnabled = 'app_lock';
  final LocalAuthentication _auth = LocalAuthentication();

  bool _enabled = Prefs.getBool(_kEnabled, false);
  // A cold start with the lock on begins locked.
  late bool _locked = _enabled;
  bool _prompting = false;
  bool _covered = false;
  DateTime? _leftAt;

  bool get enabled => _enabled;
  bool get locked => _locked;
  bool get covered => _covered;

  /// Called on every lifecycle change; only toggles the cover.
  void onLifecycle(AppLifecycleState state) {
    final c = shouldCover(enabled: _enabled, state: state);
    if (c == _covered) return;
    _covered = c;
    notifyListeners();
  }

  /// Whether the phone has a biometric or a passcode to check against.
  Future<bool> available() async {
    try {
      return await _auth.isDeviceSupported();
    } catch (_) {
      return false;
    }
  }

  /// Turns the lock on after one successful prompt, so a user whose
  /// credential does not work is not locked out by their own switch.
  /// False when the phone has nothing to check against or the prompt failed.
  Future<bool> enable(String reason) async {
    if (!await available()) return false;
    try {
      if (!await _auth.authenticate(localizedReason: reason)) return false;
    } catch (_) {
      return false;
    }
    _enabled = true;
    Prefs.setBool(_kEnabled, true);
    notifyListeners();
    return true;
  }

  void disable() {
    _enabled = false;
    _locked = false;
    _leftAt = null;
    _covered = false;
    Prefs.setBool(_kEnabled, false);
    notifyListeners();
  }

  void onBackground() => _leftAt ??= DateTime.now();

  void onResume() {
    final left = _leftAt;
    _leftAt = null;
    if (!_locked &&
        shouldLockOnResume(
            enabled: _enabled, leftAt: left, now: DateTime.now())) {
      _locked = true;
      notifyListeners();
    }
  }

  /// Shows the credential prompt. If the phone can no longer check anything
  /// (credential removed), unlock and switch the lock off rather than trap the
  /// user in the app.
  Future<void> unlock(String reason) async {
    if (!_locked || _prompting) return;
    _prompting = true;
    try {
      if (!await available()) return disable();
      if (await _auth.authenticate(localizedReason: reason)) {
        _locked = false;
        notifyListeners();
      }
    } on LocalAuthException catch (e) {
      if (e.code == LocalAuthExceptionCode.noCredentialsSet ||
          e.code == LocalAuthExceptionCode.noBiometricHardware) {
        disable();
      }
    } catch (_) {
      // Cancelled or failed: stay locked, the button tries again.
    } finally {
      _prompting = false;
    }
  }
}

/// Covers the app's UI while locked. The app underneath keeps running.
class AppLockScope extends StatelessWidget {
  const AppLockScope({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: AppLock.instance,
      builder: (context, _) {
        final locked = AppLock.instance.locked;
        final covered = AppLock.instance.covered;
        return Stack(children: [
          Offstage(offstage: locked || covered, child: child),
          if (locked)
            const Positioned.fill(child: _LockScreen())
          else if (covered)
            Positioned.fill(child: ColoredBox(color: P.of(context).bg)),
        ]);
      },
    );
  }
}

class _LockScreen extends StatefulWidget {
  const _LockScreen();
  @override
  State<_LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<_LockScreen> {
  void _unlock() => AppLock.instance.unlock(
      AppLocalizations.of(context)?.appLockReason ?? 'Unlock OpenStrap');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _unlock();
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = P.of(context);
    final l = AppLocalizations.of(context);
    return Scaffold(
      backgroundColor: p.bg,
      body: Center(
        child: FilledButton(
          onPressed: _unlock,
          child: Text(l?.appLockUnlock ?? 'Unlock'),
        ),
      ),
    );
  }
}
