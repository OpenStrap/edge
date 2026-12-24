// A plain stopwatch for timing laps, planks, rests — anything the band's
// structured workouts don't. Double-tap anywhere to start/stop (requested), with
// explicit Start/Stop + Lap/Reset buttons too, since a double-tap alone is
// neither discoverable nor reachable by a screen reader. The display is held on
// while it runs. Nothing is persisted — it is a timer, not a logged session.

import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../gps/screen_wake.dart';
import '../../l10n/app_localizations.dart';
import '../ui2.dart';

/// mm:ss.cs (centiseconds), gaining an hours field past 1 h. Pure, so the
/// formatting is testable without pumping a widget.
String formatStopwatch(Duration d) {
  final neg = d.isNegative;
  final a = d.abs();
  String two(int n) => n.toString().padLeft(2, '0');
  final h = a.inHours;
  final m = a.inMinutes.remainder(60);
  final s = a.inSeconds.remainder(60);
  final cs = a.inMilliseconds.remainder(1000) ~/ 10;
  final core = h > 0
      ? '$h:${two(m)}:${two(s)}.${two(cs)}'
      : '${two(m)}:${two(s)}.${two(cs)}';
  return neg ? '-$core' : core;
}

/// Per-lap splits from the cumulative lap marks: `splits[i]` is lap i's own
/// time (mark[i] minus the previous mark). Pure.
List<Duration> lapSplits(List<Duration> marks) => [
      for (var i = 0; i < marks.length; i++)
        i == 0 ? marks[i] : marks[i] - marks[i - 1],
    ];

const _tabular = [FontFeature.tabularFigures()];

class StopwatchScreen extends StatefulWidget {
  const StopwatchScreen({super.key});
  @override
  State<StopwatchScreen> createState() => _StopwatchScreenState();
}

class _StopwatchScreenState extends State<StopwatchScreen>
    with SingleTickerProviderStateMixin {
  // Per-instance, so one screen releasing can't drop another's hold.
  late final String _wakeOwner = 'stopwatch-$hashCode';
  // Wall time, not a Stopwatch: its monotonic clock stops while a locked phone
  // sleeps, so a pocketed effort read short.
  // ponytail: a clock change mid-run shifts the reading.
  Duration _banked = Duration.zero;
  DateTime? _since;
  // A frame-synced Ticker (no Duration, pauses with the route) repaints the
  // clock; [_elapsed] keeps the time.
  late final Ticker _ticker;
  final List<Duration> _laps = [];
  // Only the clock text listens; the rest of the screen rebuilds on actions.
  final _tick = ValueNotifier<int>(0);

  bool get _running => _since != null;

  Duration get _elapsed {
    final since = _since;
    if (since == null) return _banked;
    final run = clock.now().difference(since);
    return run.isNegative ? _banked : _banked + run;
  }

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((_) {
      _tick.value++;
    });
  }

  void _toggle() {
    setState(() {
      if (_running) {
        _banked = _elapsed;
        _since = null;
        _ticker.stop();
        unawaited(ScreenWake.releaseOwner(_wakeOwner));
      } else {
        _since = clock.now();
        if (!_ticker.isActive) _ticker.start();
        unawaited(ScreenWake.hold(_wakeOwner));
      }
    });
  }

  void _lap() {
    final at = _elapsed;
    if (at == Duration.zero) return;
    setState(() => _laps.add(at));
  }

  void _reset() {
    setState(() {
      _banked = Duration.zero;
      _since = null;
      _laps.clear();
      _ticker.stop();
    });
    unawaited(ScreenWake.releaseOwner(_wakeOwner));
  }

  @override
  void dispose() {
    _ticker.dispose();
    _tick.dispose();
    // Never leave the display pinned on once the screen is gone.
    unawaited(ScreenWake.releaseOwner(_wakeOwner));
    super.dispose();
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final elapsed = _elapsed;
    final splits = lapSplits(_laps);
    final idle = elapsed == Duration.zero && _laps.isEmpty;
    // Nothing is saved, so leaving with a time on the clock asks first.
    return PopScope(
      canPop: idle && !_running,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final ok = await confirmRemove(c,
            title: l?.stopwatchLeaveTitle ?? 'Leave the stopwatch?',
            body: l?.stopwatchLeaveBody ?? 'The time and laps are not saved.',
            remove: l?.stopwatchLeave ?? 'Leave',
            keep: l?.stopwatchStay ?? 'Stay',
            icon: LucideIcons.logOut);
        if (ok && c.mounted) Navigator.of(c).pop();
      },
      child: Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              child: NavBar(l?.stopwatchTitle ?? 'Stopwatch',
                  onBack: () => Navigator.of(c).maybePop()),
            ),
            // The whole area above the controls is the double-tap target, not
            // just the clock — the hint promises "double-tap to start"
            // anywhere. The timer scales down and the lap list scrolls, so a
            // short screen or large text never overflows the column.
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onDoubleTap: _toggle,
                child: Column(
                  children: [
                    Expanded(
                      child: Center(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // Repaints every frame; keep it off the rest.
                              RepaintBoundary(
                                child: ValueListenableBuilder<int>(
                                  valueListenable: _tick,
                                  builder: (_, _, _) => Text(
                                    formatStopwatch(_elapsed),
                                    style: F.n48.copyWith(
                                      color: p.ink,
                                      fontFeatures: _tabular,
                                      height: 1,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: S.x3),
                              Text(
                                _running
                                    ? (l?.stopwatchDoubleTapStop ??
                                        'Double-tap to stop')
                                    : (l?.stopwatchDoubleTapStart ??
                                        'Double-tap to start'),
                                style: F.cap.copyWith(color: p.ink3),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (_laps.isNotEmpty)
                      Flexible(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 180),
                          child: ListView.builder(
                            shrinkWrap: true,
                            padding:
                                const EdgeInsets.symmetric(horizontal: S.x4),
                            itemCount: _laps.length,
                            itemBuilder: (_, i) {
                              // Newest lap on top.
                              final idx = _laps.length - 1 - i;
                              return Padding(
                                padding:
                                    const EdgeInsets.symmetric(vertical: S.x2),
                                child: Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Expanded(
                                      child: Text(
                                          l?.stopwatchLapN(idx + 1) ??
                                              'Lap ${idx + 1}',
                                          style:
                                              F.body.copyWith(color: p.ink2)),
                                    ),
                                    Text(formatStopwatch(splits[idx]),
                                        style: F.body.copyWith(
                                            color: p.ink,
                                            fontFeatures: _tabular)),
                                    const SizedBox(width: S.x3),
                                    Text(formatStopwatch(_laps[idx]),
                                        style: F.cap.copyWith(
                                            color: p.ink3,
                                            fontFeatures: _tabular)),
                                  ],
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            // Two buttons share the width, so very large text is capped here
            // rather than wrapping a word letter by letter off the screen.
            MediaQuery.withClampedTextScaling(
              maxScaleFactor: 1.5,
              child: Padding(
              padding: const EdgeInsets.fromLTRB(S.x4, S.x3, S.x4, S.x4),
              child: Row(
                children: [
                  Expanded(
                    child: BigButton(
                      _running
                          ? (l?.stopwatchLap ?? 'Lap')
                          : (l?.stopwatchReset ?? 'Reset'),
                      icon: _running ? LucideIcons.flag : LucideIcons.rotateCcw,
                      color: C.domMove,
                      soft: true,
                      // Reset only once there is something to clear.
                      onTap: _running ? _lap : (idle ? null : _reset),
                    ),
                  ),
                  const SizedBox(width: S.x3),
                  Expanded(
                    child: BigButton(
                      _running
                          ? (l?.stopwatchStop ?? 'Stop')
                          : (l?.stopwatchStart ?? 'Start'),
                      icon: _running ? LucideIcons.pause : LucideIcons.play,
                      color: C.domMove,
                      onTap: _toggle,
                    ),
                  ),
                ],
              ),
            ),
            ),
          ],
        ),
      ),
    ),
    );
  }
}
