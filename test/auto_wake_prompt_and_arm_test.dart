// Auto Wake's prompt policy (pre-onset 15-min cadence) and the explicit target
// arming seam used by both AppState and the headless re-arm.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/sync/sync_policy.dart';

BleEngine _engine(bool delivered, List<Uint8List> writes) {
  final engine = BleEngine(onRecord: (_, _) async {}, onState: (_) {});
  engine.debugInstallFakeLink(
    onWrite: (f) async {
      writes.add(f);
      return delivered;
    },
    listening: true,
  );
  return engine;
}

void main() {
  group('BandPromptPolicy Auto Wake onset watch', () {
    final now = DateTime(2026, 9, 21, 23, 0);

    test('watch asks for 15-min prompts on a 2 h renewable lease', () {
      final r = BandPromptPolicy.plan(
        smartWake: null,
        autoWakeOnset: true,
        iosBackgrounded: false,
        currentReason: null,
        currentUntil: null,
        now: now,
      )!;
      expect(r.intervalSeconds, kIosBackgroundPromptIntervalSeconds);
      expect(r.intervalSeconds, 900);
      expect(r.duration, kIosBackgroundPromptLease);
      expect(r.until, now.add(kIosBackgroundPromptLease));
      expect(r.reason, kAutoWakeOnsetPromptReason);
      expect(r.intervalSeconds, greaterThan(60));
      expect(r.duration.inSeconds, lessThan(28800));
    });

    test('smart wake beats the onset watch', () {
      final smart = BandPromptRequest.smartWake(
        target: now.add(const Duration(hours: 7)),
        lease: const Duration(minutes: 60),
        source: 'habitual',
      );
      final r = BandPromptPolicy.plan(
        smartWake: smart,
        autoWakeOnset: true,
        iosBackgrounded: true,
        currentReason: kAutoWakeOnsetPromptReason,
        currentUntil: now.add(const Duration(minutes: 80)),
        now: now,
      );
      expect(r, smart);
    });

    test('onset watch beats iOS background and renews past half-way', () {
      final until = now.add(const Duration(minutes: 50));
      final r = BandPromptPolicy.plan(
        smartWake: null,
        autoWakeOnset: true,
        iosBackgrounded: true,
        currentReason: kAutoWakeOnsetPromptReason,
        currentUntil: until,
        now: now,
      )!;
      expect(r.reason, kAutoWakeOnsetPromptReason);
      expect(r.until, now.add(kIosBackgroundPromptLease));
    });

    test(
      'more than half left is kept unchanged; watch off leaves background',
      () {
        final until = now.add(const Duration(minutes: 70));
        final kept = BandPromptPolicy.plan(
          smartWake: null,
          autoWakeOnset: true,
          iosBackgrounded: false,
          currentReason: kAutoWakeOnsetPromptReason,
          currentUntil: until,
          now: now,
        )!;
        expect(kept.until, until);

        final ios = BandPromptPolicy.plan(
          smartWake: null,
          autoWakeOnset: false,
          iosBackgrounded: true,
          currentReason: kAutoWakeOnsetPromptReason,
          currentUntil: until,
          now: now,
        )!;
        expect(ios.reason, kIosBackgroundPromptReason);

        expect(
          BandPromptPolicy.plan(
            smartWake: null,
            autoWakeOnset: false,
            iosBackgrounded: false,
            currentReason: kAutoWakeOnsetPromptReason,
            currentUntil: until,
            now: now,
          ),
          isNull,
        );
      },
    );
  });

  group('armWakeTarget', () {
    test('arms the resolved target and reports its epoch', () async {
      final writes = <Uint8List>[];
      final target = DateTime(2026, 12, 17, 6, 30);
      final r = await armWakeTarget(
        engine: _engine(true, writes),
        target: target,
        currentArmedEpoch: null,
        now: DateTime(2026, 12, 16, 22),
      );
      expect(writes, isNotEmpty);
      expect(r.epoch, target.millisecondsSinceEpoch ~/ 1000);
      expect(r.failed, isFalse);
      expect(r.disabled, isFalse);
    });

    test(
      'preserves an expected arm inside skew grace, replaces otherwise',
      () async {
        final target = DateTime(2026, 12, 17, 7, 0);
        final epoch = target.millisecondsSinceEpoch ~/ 1000;
        final now = target.add(const Duration(seconds: 20));

        final keptWrites = <Uint8List>[];
        final kept = await armWakeTarget(
          engine: _engine(true, keptWrites),
          target: DateTime(2026, 12, 18, 7, 0),
          currentArmedEpoch: epoch,
          now: now,
          preserveIf: (_) => true,
        );
        expect(keptWrites, isEmpty);
        expect(kept.epoch, isNull);

        final replacedWrites = <Uint8List>[];
        final replaced = await armWakeTarget(
          engine: _engine(true, replacedWrites),
          target: DateTime(2026, 12, 18, 7, 0),
          currentArmedEpoch: epoch,
          now: now,
          preserveIf: (_) => false,
        );
        expect(replacedWrites, isNotEmpty);
        expect(
          replaced.epoch,
          DateTime(2026, 12, 18, 7).millisecondsSinceEpoch ~/ 1000,
        );
      },
    );

    test('null target disables when a band arm exists', () async {
      final writes = <Uint8List>[];
      final r = await armWakeTarget(
        engine: _engine(true, writes),
        target: null,
        currentArmedEpoch: 1800000000,
      );
      expect(writes, isNotEmpty);
      expect(r.disabled, isTrue);
      expect(r.epoch, isNull);
    });
  });
}
