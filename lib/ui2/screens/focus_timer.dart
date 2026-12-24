// Focus timer — pick a length, start, and get told when it ends: on this screen,
// by a phone notification, and by a buzz on the band when it is connected.
// The state lives in AppState.focusTimer so leaving this screen does not stop it.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../notify/focus_timer.dart' show FocusAlert;
import '../../state/app_state.dart';
import '../ui2.dart';
import 'metric_detail.dart' show detailScaffold;

const _presets = <int>[5, 10, 25, 45];
const _custom = -1;
const _maxMinutes = 240;

String _clock(Duration d) {
  final s = d.inSeconds + (d.inMilliseconds % 1000 > 0 ? 1 : 0);
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  final sec = s % 60;
  final mm = m.toString().padLeft(2, '0');
  final ss = sec.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

class FocusTimerScreen extends StatefulWidget {
  const FocusTimerScreen({super.key});

  @override
  State<FocusTimerScreen> createState() => _FocusTimerScreenState();
}

class _FocusTimerScreenState extends State<FocusTimerScreen> {
  int _pick = 25;
  final _minutes = TextEditingController(text: '15');
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(Motion.tick, (_) {
      if (!mounted) return;
      context.read<AppState>().focusTimer.sync();
      setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _minutes.dispose();
    super.dispose();
  }

  int? get _length {
    if (_pick != _custom) return _pick;
    final n = int.tryParse(_minutes.text.trim());
    return n != null && n >= 1 && n <= _maxMinutes ? n : null;
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final app = c.read<AppState>();
    final t = app.focusTimer;
    return ListenableBuilder(
      listenable: t,
      builder: (c, _) {
        final List<Widget> body;
        if (t.finished) {
          body = [
            const SizedBox(height: S.x8),
            Text(l?.focusTimerDone ?? 'Time is up.',
                textAlign: TextAlign.center,
                style: F.display.copyWith(color: p.ink)),
            const SizedBox(height: S.x8),
            BigButton(l?.focusTimerDismiss ?? 'Done', onTap: t.stop),
          ];
        } else if (t.running) {
          body = [
            const SizedBox(height: S.x8),
            Text(_clock(t.remaining),
                textAlign: TextAlign.center,
                style: F.display.copyWith(color: p.ink)),
            if (!app.isConnected) ...[
              const SizedBox(height: S.x3),
              Text(
                  l?.focusTimerNoBand ??
                      'Your band is not connected, so it will not buzz.',
                  textAlign: TextAlign.center,
                  style: F.cap.copyWith(color: p.ink2)),
            ],
            if (t.alert == FocusAlert.failed) ...[
              const SizedBox(height: S.x3),
              Text(
                  l?.focusTimerNoAlert ??
                      'The phone notification could not be set. Keep the app open if you want the band to buzz.',
                  textAlign: TextAlign.center,
                  style: F.cap.copyWith(color: p.ink2)),
            ],
            if (t.cancelFailed) ...[
              const SizedBox(height: S.x3),
              Text(
                  l?.focusTimerCancelFailed ??
                      'The notification from the last timer could not be cleared and may still appear.',
                  textAlign: TextAlign.center,
                  style: F.cap.copyWith(color: p.ink2)),
            ],
            const SizedBox(height: S.x8),
            BigButton(l?.focusTimerStop ?? 'Stop', soft: true, onTap: t.stop),
          ];
        } else {
          body = [
            Text(
                l?.focusTimerMeta ??
                    'You get a notification at about the end time. Your band buzzes only if the app is still running and the band is connected.',
                style: F.body.copyWith(color: p.ink2)),
            if (Theme.of(c).platform == TargetPlatform.android) ...[
              const SizedBox(height: S.x2),
              Text(
                  l?.focusTimerAndroidDelay ??
                      'Battery saving may delay the notification.',
                  style: F.cap.copyWith(color: p.ink2)),
            ],
            if (t.cancelFailed) ...[
              const SizedBox(height: S.x3),
              Text(
                  l?.focusTimerCancelFailed ??
                      'The notification from the last timer could not be cleared and may still appear.',
                  style: F.cap.copyWith(color: p.ink2)),
              const SizedBox(height: S.x3),
              BigButton(l?.focusTimerRetry ?? 'Try again',
                  soft: true, onTap: t.stop),
            ],
            const SizedBox(height: S.x4),
            ChoiceTiles<int>(
              options: [
                for (final m in _presets)
                  (m, l?.focusTimerMinutes(m) ?? '$m min'),
              ],
              selected: _pick,
              onPick: (v) => setState(() => _pick = v),
            ),
            // own row: five equal tiles broke "Custom" mid-word
            const SizedBox(height: S.x2),
            ChoiceTiles<int>(
              options: [(_custom, l?.focusTimerCustom ?? 'Custom')],
              selected: _pick,
              onPick: (v) => setState(() => _pick = v),
            ),
            if (_pick == _custom) ...[
              const SizedBox(height: S.x3),
              TextField(
                controller: _minutes,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                    labelText: l?.focusTimerMinutesLabel ?? 'Minutes',
                    helperText: '1–$_maxMinutes'),
              ),
            ],
            const SizedBox(height: S.x6),
            BigButton(
              l?.focusTimerStart ?? 'Start',
              onTap: _length == null
                  ? null
                  : () => t.start(Motion.tick * (60 * _length!)),
            ),
          ];
        }
        return detailScaffold(c, l?.focusTimerTitle ?? 'Focus timer', body);
      },
    );
  }
}
