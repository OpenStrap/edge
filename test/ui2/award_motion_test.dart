// The sign-off test for the streak tier art, ported from streak.html#seam-test:
// every tracked point of every ported tier is sampled at 240 Hz and the largest
// change in point speed across every boundary (unlock keys, settle into idle,
// idle keys, loop seam) is bounded. A smooth Hermite track scores low; a kink
// scores high. Bounds are generous (the spec's seam table is 5-10x tighter).

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/streak/award/award_art.dart';
import 'package:openstrap_edge/ui2/streak/award/award_core.dart';
import 'package:openstrap_edge/ui2/streak/award/award_lock.dart';
import 'package:openstrap_edge/ui2/streak/award/award_registry.dart';
import 'package:openstrap_edge/ui2/streak/award_hero.dart';
import 'package:openstrap_edge/ui2/grammar.dart';
import 'package:openstrap_edge/ui2/streak/award_tier.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';
import 'package:openstrap_edge/ui2/streak/streak_unlock_sheet.dart';
import 'package:openstrap_edge/ui2/theme.dart';

/// Every tier has real art.
const _ported = AwardTier.values;

const _lags = [0.0, 20, 40, 60, 80, 100, 120, 140];
const _dt = 1000 / 240;

double _md(double t) => ((t % kAwardIdleMs) + kAwardIdleMs) % kAwardIdleMs;

List<Offset> _unlockPts(AwardArt a, double t) =>
    a.pts(a.track.sample(math.max(0.0, t), idle: false));
List<Offset> _idlePts(AwardArt a, double t) =>
    a.pts(a.track.sample(_md(t), idle: true));

/// Largest change in point speed (px/s on the stage) across time [b].
double _dv(List<Offset> Function(double) fn, double b, [double dt = _dt]) {
  final a = fn(b - dt), c = fn(b), d = fn(b + dt);
  var m = 0.0;
  for (var i = 0; i < a.length; i++) {
    final v1 = (c[i] - a[i]) / dt * 1000, v2 = (d[i] - c[i]) / dt * 1000;
    m = math.max(m, (v2 - v1).distance);
  }
  return m;
}

double _worst(
  List<Offset> Function(double) fn,
  Iterable<double> bs, [
  double dt = _dt,
]) => bs.expand((b) => _lags.map((o) => _dv(fn, b + o, dt))).reduce(math.max);

void main() {
  test('Motion.award* durations match the core constants', () {
    expect(Motion.awardIdle.inMilliseconds, kAwardIdleMs);
    expect(Motion.awardUnlock.inMilliseconds, kAwardUnlockMs);
    expect(Motion.awardThunderUnlock.inMilliseconds, kAwardThunderUnlockMs);
    expect(Motion.awardLockBreath.inMilliseconds, kAwardPeriodMs);
    expect(kAwardIdleMs % kAwardPeriodMs, 0);
  });

  test('the first-beat warp has slope 1 at both ends and round-trips', () {
    expect(warp(0), 0);
    expect(warp(535), 860);
    expect((warp(.001) - warp(0)) / .001, closeTo(1, 1e-3));
    expect((warp(536) - warp(535)), closeTo(1, 1e-3));
    for (final t in <double>[0, 100, 300, 535, 900, 2000]) {
      expect(unwarp(warp(t)), closeTo(t, 1e-6));
    }
  });

  for (final tier in _ported) {
    group(tier.name, () {
      final art = awardArtOf(tier), track = art.track;

      test('seams stay smooth at 240 Hz', () {
        final ku = track.keysU
            .where((t) => t > 0 && t < kAwardSettle)
            .map(track.real)
            .toList();
        final ki = track.keysI.where((t) => t > 0).toList();
        final stage = _worst((t) => _unlockPts(art, t), ku);
        final settle = _worst(
          (t) => _unlockPts(art, t),
          [kAwardSettle, kAwardSettle + track.idleLast].map(track.real),
        );
        final idleKeys = _worst((t) => _idlePts(art, t), ki);
        final loop = _worst((t) => _idlePts(art, t), const [0.0]);
        // ignore: avoid_print
        print(
          '${tier.name}: stage ${stage.round()} settle ${settle.round()} idle ${idleKeys.round()} loop ${loop.round()}',
        );
        expect(stage, lessThan(400), reason: 'stage keys');
        expect(settle, lessThan(20), reason: 'settle into idle');
        expect(idleKeys, lessThan(20), reason: 'idle keys');
        expect(loop, lessThan(20), reason: 'loop seam');
        // 4x finer sampling: acceleration falls, a kink would not
        final fine = _worst((t) => _unlockPts(art, t), ku, _dt / 4);
        expect(
          fine,
          lessThan(stage),
          reason: 'finer sampling must shrink the score',
        );
      });

      test('the idle pose repeats every cycle and the loop', () {
        for (final t in <double>[0, 137, 900, 1710, 2345, 3000]) {
          final a = track.sample(t, idle: true),
              b = track.sample(t + track.period, idle: true),
              c = track.sample(t + kAwardIdleMs, idle: true);
          for (var i = 0; i < a.v.length; i++) {
            expect(b.v[i], closeTo(a.v[i], 1e-9));
            expect(c.v[i], closeTo(a.v[i], 1e-9));
          }
          expect(b.dy, closeTo(a.dy, 1e-9));
          expect(b.sc, closeTo(a.sc, 1e-9));
        }
      });

      test('the unlock keeps running into the idle loop with no hand-off', () {
        // Past settle + last idle key + the longest lag the unlock clock hands
        // over to the cyclic evaluator; it must give the idle pose of the same phase.
        final late = track.real(kAwardSettle + track.idleLast + 300);
        final end = track.sample(late, idle: false),
            idle = track.sample(end.ck, idle: true);
        for (var i = 0; i < end.v.length; i++) {
          expect(end.v[i], closeTo(idle.v[i], 1e-9));
        }
        final done = track.sample(track.unlockMs, idle: false);
        expect(done.ui.b2, closeTo(1, 1e-9));
        expect(done.shield, 1);
        expect(done.wash, 1);
      });

      test('no NaN or infinity anywhere on the timeline', () {
        for (var t = 0.0; t <= 4000; t += 7) {
          final s = track.sample(t, idle: false);
          for (final p in art.pts(s)) {
            expect(p.dx.isFinite && p.dy.isFinite, isTrue, reason: 'unlock $t');
          }
        }
        for (var t = 0.0; t < kAwardIdleMs; t += 7) {
          for (final p in art.pts(track.sample(t, idle: true))) {
            expect(p.dx.isFinite && p.dy.isFinite, isTrue, reason: 'idle $t');
          }
        }
      });

      test(
        'paints without throwing: start, middle, end, idle, light, dark, locked',
        () {
          for (final light in [false, true]) {
            final env = AwardEnv.of(light);
            final rec = ui.PictureRecorder();
            final c = ui.Canvas(rec);
            for (final ms in <double>[
              0,
              535,
              900,
              1500,
              1700,
              2000,
              2600,
              3685,
            ]) {
              art.paint(c, ms, idle: false, env: env);
            }
            for (final ms in <double>[
              0,
              900,
              2400,
              6000,
              kShareFrame[tier.index],
            ]) {
              art.paint(c, ms, idle: true, env: env);
            }
            art.paint(c, 1500, idle: false, env: env, reduce: true);
            for (final w in [0.0, .3, .8]) {
              paintLockGlow(c, light, w, 1000);
              c.drawPicture(lockedPicture(art, light, w, 1));
            }
            rec.endRecording().dispose();
          }
        },
      );
    });
  }

  testWidgets(
    'AwardHero builds in every mode and stops its ticker with reduced motion',
    (tester) async {
      Future<void> mount({bool reduce = false, required AwardMode mode}) =>
          tester.pumpWidget(
            MaterialApp(
              home: MediaQuery(
                data: MediaQueryData(disableAnimations: reduce),
                child: Center(
                  child: AwardHero(
                    tier: AwardTier.fire,
                    size: 64,
                    mode: mode,
                    warmth: .5,
                    next: true,
                    semanticLabel: 'Fire',
                  ),
                ),
              ),
            ),
          );
      for (final m in AwardMode.values) {
        await mount(mode: m);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
        expect(find.bySemanticsLabel('Fire'), findsOneWidget);
      }
      await mount(mode: AwardMode.idle, reduce: true);
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        tester.binding.hasScheduledFrame,
        isFalse,
        reason: 'reduce motion: no ticker',
      );
      await mount(mode: AwardMode.idle);
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        tester.binding.hasScheduledFrame,
        isTrue,
        reason: 'idle runs a ticker',
      );
      await mount(mode: AwardMode.frozen);
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        tester.binding.hasScheduledFrame,
        isFalse,
        reason: 'frozen never ticks',
      );
    },
  );

  group('StreakUnlockSheet', () {
    Widget host(
      AwardTier t, {
      bool reduce = false,
      VoidCallback? onDone,
      VoidCallback? onShare,
    }) => MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(390, 844),
          disableAnimations: reduce,
        ),
        child: Scaffold(
          body: SingleChildScrollView(
            child: StreakUnlockSheet(
              tier: t,
              days: t.days,
              next: nextTierOf(t.days),
              onDone: onDone,
              onShare: onShare,
            ),
          ),
        ),
      ),
    );

    testWidgets('reduce motion shows the final state at once and never ticks', (
      tester,
    ) async {
      var done = 0, shared = 0;
      await tester.pumpWidget(
        host(
          AwardTier.fire,
          reduce: true,
          onDone: () => done++,
          onShare: () => shared++,
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
      expect(tester.binding.hasScheduledFrame, isFalse);
      expect(find.text('Done'), findsOneWidget);
      expect(find.text('Share'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.tap(find.text('Share'));
      expect((done, shared), (1, 1));
    });

    for (final t in AwardTier.values) {
      testWidgets('${t.name}: plays through, skips on tap, buttons work', (
        tester,
      ) async {
        final buzz = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'HapticFeedback.vibrate') {
              buzz.add(call.arguments as String);
            }
            return null;
          },
        );
        var done = 0;
        await tester.pumpWidget(host(t, onDone: () => done++));
        for (var i = 0; i < 50; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          expect(tester.takeException(), isNull);
        }
        expect(buzz, isNotEmpty);
        if (t == AwardTier.thunder) {
          expect(buzz.take(2), [
            'HapticFeedbackType.heavyImpact',
            'HapticFeedbackType.lightImpact',
          ]);
        }
        await tester.tap(find.text('Done'));
        expect(done, 1);
        // a second sheet: tap the animation after 300 ms and it jumps to the end
        await tester.pumpWidget(host(t, onDone: () => done++));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byType(Pressable).first);
        await tester.pump(const Duration(milliseconds: 40));
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tap(find.text('Done'));
        expect(done, 2, reason: 'the buttons are there right after a skip');
        await tester.pumpWidget(const SizedBox());
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });
    }
  });
}
