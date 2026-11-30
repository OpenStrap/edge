// DEV-ONLY: fake band data for building UI without a band. Kept on purpose:
// it lives behind Settings > Developer (tap the version row to reveal it).
//
// To remove: delete this file, the `fakeDataRow` line and its import in
// lib/ui2/profile/settings.dart, and test/dev_fake_data_test.dart. Nothing
// else references it.
//
// Writes per-second heart rate, beat-to-beat intervals and movement for the
// last N days through the same commit a WHOOP sync uses, then asks the real
// pipeline to derive those days. So every number on screen (vitals, sleep,
// scores, usual ranges) is computed exactly as it would be from a band. No
// SpO2 or skin temperature is written, so those rows stay absent, which is a
// useful missing-data case. Seed fewer than 14 days to see "building baseline".
//
// The model is a cut-down copy of test/support/synthetic_day.dart (lib cannot
// import test/). Each day varies a little (resting HR, bedtime, HRV), and
// every other day has a 40-minute run at 17:30.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../data/day_label.dart';
import '../data/db.dart';
import '../data/models.dart';
import '../state/app_state.dart';
import '../ui2/profile/profile.dart' show SetRow;
import '../ui2/theme.dart';

/// One second of fake band data.
typedef FakeSecond = ({int t, int hr, List<int> rr, double ax, double ay, double az});

/// Every second from 18:00 the evening before the first of [days] days
/// (ending on [today]) up to [until], in hour-long batches.
Iterable<List<FakeSecond>> fakeSeconds(DateTime today, int days, DateTime until,
    {int seed = 7}) sync* {
  final rng = math.Random(seed);
  double gauss() {
    final u = 1 - rng.nextDouble(), v = rng.nextDouble();
    return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * v);
  }

  int sec(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;
  final first = DateTime(today.year, today.month, today.day - (days - 1));

  // Per night (indexed by the day it ends on): onset, offset, HR offset, HRV scale.
  final nights = [
    for (var i = 0; i < days; i++)
      () {
        final d = DateTime(first.year, first.month, first.day + i);
        final shift = (gauss() * 20).round();
        return (
          onset: sec(DateTime(d.year, d.month, d.day - 1, 23, 10 + shift)),
          offset: sec(DateTime(d.year, d.month, d.day, 6, 50 + shift)),
          hrOff: gauss() * 2,
          rsa: 0.85 + rng.nextDouble() * 0.3,
          run: i.isEven ? sec(DateTime(d.year, d.month, d.day, 17, 30)) : null,
        );
      }(),
  ];

  _Stage stageAt(int m) {
    const cycles = [(20, 45, 10, 10), (20, 35, 10, 20), (25, 20, 15, 25), (30, 5, 15, 35), (30, 0, 10, 40)];
    for (final (l1, d, l2, r) in cycles) {
      if (m < l1) return _Stage.light;
      m -= l1;
      if (m < d) return _Stage.deep;
      m -= d;
      if (m < l2) return _Stage.light;
      m -= l2;
      if (m < r) return _Stage.rem;
      m -= r;
    }
    return _Stage.light;
  }

  final t0 = sec(DateTime(first.year, first.month, first.day - 1, 18));
  final t1 = sec(until);
  var n = 0; // the night currently ahead of (or containing) t
  var drift = 0.0;
  var beatMs = t0 * 1000.0;
  var batch = <FakeSecond>[];
  for (var t = t0; t < t1; t++) {
    // Move on to the next night at 18:50, after this day's run has finished.
    while (n < nights.length - 1 && t >= nights[n].offset + 12 * 3600) {
      n++;
    }
    final night = nights[n];
    drift = drift * 0.995 + gauss() * 0.15;
    final asleep = t >= night.onset && t < night.offset;
    final st = asleep ? stageAt((t - night.onset) ~/ 60) : null;
    final run = night.run;
    final running = run != null && t >= run && t < run + 2400;

    final double h;
    if (st != null) {
      final progress = (t - night.onset) / (night.offset - night.onset);
      h = switch (st) { _Stage.deep => 50.0, _Stage.light => 54.0, _Stage.rem => 59.0 } -
          3 * progress +
          night.hrOff;
    } else if (running) {
      final into = t - run;
      h = into < 300 ? 75 + 75 * into / 300 : 150 + 4 * math.sin(into / 40);
    } else {
      final hour = DateTime.fromMillisecondsSinceEpoch(t * 1000).hour;
      h = 70 + 5 * math.sin((hour - 10) / 24 * 2 * math.pi);
    }
    final hr = (h + drift).round().clamp(40, 190);

    final amp = asleep ? 0.003 : (running ? 0.45 : 0.08);
    final (gx, gy, gz) = asleep ? (0.05, -0.98, 0.15) : (0.1 * math.sin(t / 900), -0.2, 0.97);

    // Beats ending in this second, with respiratory sinus arrhythmia (HRV).
    final resp = asleep ? 13.5 : 15.0;
    final rsa = switch (st) {
          _Stage.deep => 38.0,
          _Stage.light => 28.0,
          _Stage.rem => 16.0,
          null => running ? 3.0 : 12.0,
        } *
        night.rsa;
    final beats = <int>[];
    while (beatMs < (t + 1) * 1000) {
      final phase = 2 * math.pi * resp / 60 * (beatMs / 1000);
      final ms = (60000 / hr + rsa * math.sin(phase) + gauss() * (asleep ? 9 : 6))
          .round()
          .clamp(300, 1600);
      beatMs += ms;
      if (beatMs >= t * 1000) beats.add(ms);
    }

    batch.add((t: t, hr: hr, rr: beats, ax: gx + gauss() * amp, ay: gy + gauss() * amp, az: gz + gauss() * amp));
    if (batch.length == 3600) {
      yield batch;
      batch = [];
    }
  }
  if (batch.isNotEmpty) yield batch;
}

enum _Stage { light, deep, rem }

bool _busy = false;

/// Commit [days] days of fake data ending now, then derive them. Returns
/// how many days failed to analyse (their raw data is committed either way).
Future<int> seedFakeData(AppState app, int days, {void Function(String)? progress}) async {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  var counter = 0;
  var hours = 0;
  for (final batch in fakeSeconds(today, days, now)) {
    final base = counter;
    counter += batch.length;
    await LocalDb.commitSyncBatch(
      [
        for (var i = 0; i < batch.length; i++)
          RawRecord(
              counter: base + i + 1,
              packetType: 0x2F,
              hex: 'fake${batch[i].t.toRadixString(16)}',
              capturedAt: batch[i].t * 1000,
              recTs: batch[i].t),
      ],
      [
        for (var i = 0; i < batch.length; i++)
          Sample(
              tsEpoch: batch[i].t,
              counter: base + i + 1,
              hr: batch[i].hr,
              rrIntervalsMs: batch[i].rr,
              ax: batch[i].ax,
              ay: batch[i].ay,
              az: batch[i].az),
      ],
    );
    if (++hours % 24 == 0) progress?.call('Writing day ${hours ~/ 24} of $days…');
  }
  // One day per pass, oldest first. A multi-day pass freezes the baseline
  // history at its start, so every day in it would only see the nights that
  // existed before the seed. A band syncs a day at a time; so does this.
  var failed = 0;
  for (var i = days - 1; i >= 0; i--) {
    progress?.call('Analysing day ${days - i} of $days…');
    if (!await app.rederiveDays(
        {dayLabelOf(DateTime(today.year, today.month, today.day - i))})) {
      failed++;
    }
  }
  return failed;
}

/// The Developer row. Asks how many days, then seeds them.
Widget fakeDataRow(BuildContext c) => SetRow(
      LucideIcons.flaskConical,
      C.orange,
      'Seed fake data',
      sub: 'Writes fake band readings and analyses them. 21 days shows usual '
          'ranges, 7 days shows building baseline',
      onTap: () => _ask(c),
    );

Future<void> _ask(BuildContext c) async {
  if (_busy) return;
  final days = await showDialog<int>(
    context: c,
    builder: (d) => SimpleDialog(
      title: const Text('Seed fake data'),
      children: [
        for (final n in const [7, 21])
          SimpleDialogOption(onPressed: () => Navigator.pop(d, n), child: Text('$n days')),
      ],
    ),
  );
  if (days == null || !c.mounted) return;
  final app = c.read<AppState>();
  final messenger = ScaffoldMessenger.of(c);
  void say(String s, {bool done = false}) => messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
        content: Text(s),
        duration: done ? const Duration(seconds: 4) : const Duration(minutes: 10)));
  _busy = true;
  try {
    say('Writing day 0 of $days…');
    final failed = await seedFakeData(app, days, progress: say);
    say(
        failed == 0
            ? 'Done: $days days of fake data'
            : 'Wrote $days days, but $failed failed to analyse. The data is '
                'saved; re-run analysis to retry',
        done: true);
  } catch (e) {
    say('Seeding failed: $e', done: true);
  } finally {
    _busy = false;
  }
}
