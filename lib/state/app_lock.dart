// Optional app lock. UI-only: it hides the screens behind the platform
// credential prompt and touches nothing else. BLE, headless sync, derivation,
// widgets and notifications never look at it.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:local_auth/local_auth.dart';

import '../l10n/app_localizations.dart';
import '../ui2/theme.dart';
import 'prefs.dart';

const Duration kAppLockGrace = Duration(minutes: 1);

/// Whether coming back to the foreground should lock the app. Two clocks are
/// compared, and either one saying "away too long" locks: [monoAway] is a
/// monotonic reading (immune to the user changing the phone's clock, but on
/// some phones it does not tick while the device sleeps) and [wallAway] is the
/// wall clock (counts sleep, but can be moved). A wall clock moved BACKWARDS
/// past the departure counts as away too. Both null: the app never left.
/// Fail closed: a clock moved forward can force a prompt, never skip one.
@visibleForTesting
bool shouldLockOnResume({
  required bool enabled,
  required Duration? monoAway,
  required Duration? wallAway,
  Duration grace = kAppLockGrace,
}) {
  if (!enabled || monoAway == null || wallAway == null) return false;
  return monoAway > grace || wallAway > grace || wallAway.isNegative;
}

/// Whether the screen should be blanked for the OS app switcher / recents
/// snapshot: lock on and the app is not the active foreground app. This is
/// only a cover. It never locks, so the system credential prompt (which makes
/// the app inactive) cannot cause a re-lock or a second prompt.
@visibleForTesting
bool shouldCover({required bool enabled, required AppLifecycleState state}) =>
    enabled && state != AppLifecycleState.resumed;

/// What [AppLock.enable] did, so Settings can say the right thing.
enum AppLockChange { done, unsupported, cancelled, failed }

enum _Support { yes, removed, error }

final Stopwatch _uptime = Stopwatch()..start();

class AppLock extends ChangeNotifier {
  AppLock._()
      : this.withSeams(
          isSupported: () => LocalAuthentication().isDeviceSupported(),
          authenticate: (reason) =>
              LocalAuthentication().authenticate(localizedReason: reason),
          storageLoaded: () => Prefs.loaded,
          readEnabled: () => Prefs.getBool(_kEnabled, false),
          writeEnabled: (v) => Prefs.setBoolAcked(_kEnabled, v),
          loadStorage: Prefs.ensureLoaded,
          monotonic: () => _uptime.elapsed,
          wall: DateTime.now,
        );

  @visibleForTesting
  AppLock.withSeams({
    required this.isSupported,
    required this.authenticate,
    required this.storageLoaded,
    required this.readEnabled,
    required this.writeEnabled,
    required this.loadStorage,
    required this.monotonic,
    required this.wall,
  }) {
    // Storage we cannot read says nothing about the lock being off: stay
    // locked, and pick the real value up as soon as storage opens.
    _unknown = !storageLoaded();
    _enabled = !_unknown && readEnabled();
    _locked = _unknown || _enabled;
    if (_unknown) unawaited(_resolve());
  }

  static final AppLock instance = AppLock._();
  static const String _kEnabled = 'app_lock';

  final Future<bool> Function() isSupported;
  final Future<bool> Function(String reason) authenticate;
  final bool Function() storageLoaded;
  final bool Function() readEnabled;
  final Future<bool> Function(bool value) writeEnabled;
  final Future<void> Function() loadStorage;
  final Duration Function() monotonic;
  final DateTime Function() wall;

  late bool _enabled;
  late bool _locked;
  late bool _unknown;
  bool _prompting = false;
  bool _busy = false;
  bool _covered = false;
  Duration? _leftMono;
  DateTime? _leftWall;
  // Bumped on every trip to the background; a prompt that finishes after one
  // unlocks only if the whole prompt took no longer than the grace.
  int _bgEpoch = 0;

  bool get enabled => _enabled;
  bool get locked => _locked;
  bool get covered => _covered;

  void _lock() {
    _locked = true;
    // A focused field under the lock must not keep taking keyboard input.
    FocusManager.instance.primaryFocus?.unfocus();
  }

  /// Reads the stored choice once storage is readable. Until then the app
  /// stays locked.
  Future<void> _resolve() async {
    if (!_unknown) return;
    try {
      await loadStorage();
    } catch (_) {}
    if (!_unknown || !storageLoaded()) return;
    _unknown = false;
    _enabled = readEnabled();
    _locked = _enabled;
    notifyListeners();
  }

  /// Called on every lifecycle change; only toggles the cover.
  void onLifecycle(AppLifecycleState state) {
    final c = shouldCover(enabled: _enabled, state: state);
    if (c == _covered) return;
    _covered = c;
    notifyListeners();
  }

  Future<_Support> _support() async {
    try {
      return await isSupported() ? _Support.yes : _Support.removed;
    } catch (_) {
      return _Support.error;
    }
  }

  /// Whether the phone has a biometric or a passcode to check against. A
  /// failed check reads as "no" here, which only ever refuses to switch the
  /// lock on; it never switches it off (see [unlock]).
  Future<bool> available() async => await _support() == _Support.yes;

  /// Turns the lock on after one successful prompt, so a user whose
  /// credential does not work is not locked out by their own switch. The
  /// choice only counts once storage has acknowledged it.
  Future<AppLockChange> enable(String reason) async {
    if (_busy || _resetting > 0) return AppLockChange.cancelled;
    _busy = true;
    // A "Reset all data" that starts while the prompt is up must win: this
    // enable may not write the preference back after the wipe cleared it.
    final gen = _resetGen;
    try {
      final s = await _support();
      if (s == _Support.removed) return AppLockChange.unsupported;
      if (s == _Support.error) return AppLockChange.failed;
      try {
        if (!await authenticate(reason)) return AppLockChange.cancelled;
      } on LocalAuthException catch (e) {
        return _removalCode(e)
            ? AppLockChange.unsupported
            : AppLockChange.cancelled;
      } catch (_) {
        return AppLockChange.cancelled;
      }
      if (gen != _resetGen) return AppLockChange.cancelled;
      if (!await _persist(true)) return AppLockChange.failed;
      if (gen != _resetGen) {
        // The reset began during the write: take the write back.
        try {
          await writeEnabled(false);
        } catch (_) {}
        return AppLockChange.cancelled;
      }
      _enabled = true;
      notifyListeners();
      return AppLockChange.done;
    } finally {
      _busy = false;
    }
  }

  /// Turns the lock off. False (and nothing changes) when the save did not
  /// land, so the switch never shows a state the next launch will not have.
  Future<bool> disable() async {
    if (_busy) return false;
    _busy = true;
    try {
      if (!await _persist(false)) return false;
      _forceOff();
      return true;
    } finally {
      _busy = false;
    }
  }

  /// Acknowledged write; on failure the optimistic cache is put back.
  Future<bool> _persist(bool v) async {
    var ok = false;
    try {
      ok = await writeEnabled(v);
    } catch (_) {}
    if (!ok) {
      try {
        await writeEnabled(!v);
      } catch (_) {}
    }
    return ok;
  }

  void _forceOff() {
    _enabled = false;
    _locked = false;
    _leftMono = _leftWall = null;
    _covered = false;
    notifyListeners();
  }

  int _resetGen = 0;
  int _resetting = 0;

  /// Call at the very start of "Reset all data", before its first await, so an
  /// enable that is waiting on the unlock prompt cannot restore the preference
  /// the wipe is about to clear. Until [endReset], new enables are refused.
  void beginReset() {
    _resetGen++;
    _resetting++;
  }

  /// Pair of [beginReset], in a `finally`: the reset is over, finished or
  /// aborted. Invalidates anything that slipped in meanwhile and lets enables
  /// work again.
  void endReset() {
    _resetGen++;
    if (_resetting > 0) _resetting--;
  }

  /// "Reset all data" cleared the stored preferences; make this process agree.
  void resetAfterWipe() {
    _unknown = false;
    _bgEpoch++;
    _forceOff();
  }

  void onBackground() {
    _bgEpoch++;
    _leftMono ??= monotonic();
    _leftWall ??= wall();
  }

  void onResume() {
    final mono = _leftMono, w = _leftWall;
    _leftMono = _leftWall = null;
    if (_unknown) {
      unawaited(_resolve());
      return;
    }
    if (!_locked &&
        shouldLockOnResume(
          enabled: _enabled,
          monoAway: mono == null ? null : monotonic() - mono,
          wallAway: w == null ? null : wall().difference(w),
        )) {
      _lock();
      notifyListeners();
    }
  }

  bool _removalCode(LocalAuthException e) =>
      e.code == LocalAuthExceptionCode.noCredentialsSet ||
      e.code == LocalAuthExceptionCode.noBiometricHardware;

  /// Shows the credential prompt. Only a CONFIRMED removal of the phone's
  /// credential (not a failed check) switches the lock off rather than trap
  /// the user. Anything else (error, cancel) leaves it locked for another try,
  /// and so does a result that arrives after a trip to the background longer
  /// than the grace. A shorter trip is allowed because the prompt itself can
  /// cause one (Android's separate PIN / pattern screen stops the activity).
  Future<void> unlock(String reason) async {
    if (!_locked || _prompting) return;
    _prompting = true;
    final epoch = _bgEpoch;
    try {
      if (_unknown) {
        await _resolve();
        if (_unknown || !_locked) return;
      }
      final s = await _support();
      if (s == _Support.error) return;
      if (s == _Support.removed) return _removed();
      final mono = monotonic(), w = wall();
      final ok = await authenticate(reason);
      final stale = epoch != _bgEpoch &&
          shouldLockOnResume(
            enabled: _enabled,
            monoAway: monotonic() - mono,
            wallAway: wall().difference(w),
          );
      if (ok && !stale && _enabled) {
        _locked = false;
        notifyListeners();
      }
    } on LocalAuthException catch (e) {
      if (_removalCode(e)) _removed();
    } catch (_) {
      // Cancelled or failed: stay locked, the button tries again.
    } finally {
      _prompting = false;
    }
  }

  /// The credential is gone for good: unlock and switch off. The save is best
  /// effort; if it fails the next launch finds the credential still gone and
  /// lands here again.
  void _removed() {
    _forceOff();
    unawaited(_persist(false));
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
          Offstage(
              offstage: locked || covered,
              child: ExcludeFocus(excluding: locked || covered, child: child)),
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
