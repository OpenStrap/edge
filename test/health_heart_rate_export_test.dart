import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/health/health_heart_rate_batch.dart';

int _seconds(DateTime value) => value.millisecondsSinceEpoch ~/ 1000;

Map<String, Object?> _row(DateTime time, num bpm) => {
  'minute_ts': _seconds(time),
  'avg_hr': bpm,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('continuous heart-rate export', () {
    final start = DateTime(2026, 8, 5);
    final end = DateTime(2026, 8, 6);

    test('normalizes ordered unique in-range whole-minute samples', () {
      final samples = normalizeHealthHeartRateSamples(
        [
          _row(start.add(const Duration(minutes: 3)), 73.9),
          _row(start.subtract(const Duration(minutes: 1)), 65),
          _row(start.add(const Duration(minutes: 1)), 72.8),
          _row(start.add(const Duration(minutes: 3)), 74),
          _row(start.add(const Duration(minutes: 2)), 0),
          _row(start.add(const Duration(minutes: 4)), 301),
          _row(end, 69),
        ],
        start,
        end,
      );

      expect(samples, hasLength(2));
      expect(samples.map((sample) => sample.time), [
        DateTime(2026, 8, 5, 0, 1),
        DateTime(2026, 8, 5, 0, 3),
      ]);
      expect(samples[0].beatsPerMinute, 72);
      expect(samples[1].beatsPerMinute, anyOf(73, 74));
    });

    test('Android sends all normalized samples in one replace call', () async {
      const channel = MethodChannel('openstrap/test_health_connect_heart_rate');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return true;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final wrote = await exportContinuousHeartRateDay(
        rows: [
          _row(start.add(const Duration(minutes: 2)), 81.9),
          _row(start.add(const Duration(minutes: 1)), 80.1),
          _row(start.add(const Duration(minutes: 2)), 82),
        ],
        start: start,
        end: end,
        useAndroidBatch: true,
        androidWriter: MethodChannelHealthConnectHeartRateWriter(
          channel: channel,
        ),
        writeGeneric: (_, _) async => throw StateError('not Apple'),
        clearGeneric: (_, _) async => throw StateError('not Apple'),
      );

      expect(wrote, isTrue);
      expect(calls, hasLength(1));
      expect(calls.single.method, 'replaceHeartRateDay');
      final args = (calls.single.arguments as Map).cast<String, Object?>();
      // The day is one Health Connect record: the replace window must stay
      // the whole day even when the first held minute is later, or an older
      // whole-day record survives (duplicates) or loses its early minutes.
      expect(args['startTime'], start.millisecondsSinceEpoch);
      expect(args['endTime'], end.millisecondsSinceEpoch);
      expect(args['samples'], [
        {
          'time': DateTime(2026, 8, 5, 0, 1).millisecondsSinceEpoch,
          'beatsPerMinute': 80,
        },
        {
          'time': DateTime(2026, 8, 5, 0, 2).millisecondsSinceEpoch,
          'beatsPerMinute': anyOf(81, 82),
        },
      ]);
    });

    test('Android batch false result is retryable', () async {
      const channel = MethodChannel(
        'openstrap/test_health_connect_heart_rate_failure',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (_) async => false);
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      expect(
        await exportContinuousHeartRateDay(
          rows: [_row(start, 70)],
          start: start,
          end: end,
          useAndroidBatch: true,
          androidWriter: MethodChannelHealthConnectHeartRateWriter(
            channel: channel,
          ),
          writeGeneric: (_, _) async => true,
          clearGeneric: (_, _) async => true,
        ),
        isFalse,
      );
    });

    test(
      'Apple writes each valid minute and aggregates false results',
      () async {
        final writes = <(HealthHeartRateSample, DateTime)>[];

        final wrote = await exportContinuousHeartRateDay(
          rows: [
            _row(start.add(const Duration(minutes: 2)), 90.5),
            _row(start.add(const Duration(minutes: 1)), 80.9),
            _row(start.add(const Duration(minutes: 3)), 0),
          ],
          start: start,
          end: end,
          useAndroidBatch: false,
          androidWriter: _UnusedHeartRateWriter(),
          writeGeneric: (sample, sampleEnd) async {
            writes.add((sample, sampleEnd));
            return sample.beatsPerMinute != 80;
          },
          clearGeneric: (_, _) async => true,
        );

        expect(wrote, isFalse);
        expect(writes, [
          (
            HealthHeartRateSample(DateTime(2026, 8, 5, 0, 1), 80),
            DateTime(2026, 8, 5, 0, 2),
          ),
          (
            HealthHeartRateSample(DateTime(2026, 8, 5, 0, 2), 90),
            DateTime(2026, 8, 5, 0, 3),
          ),
        ]);
      },
    );

    test(
      'a day with pruned 1 Hz rows only clears the minutes it can rewrite',
      () async {
        final clears = <(DateTime, DateTime)>[];
        final wrote = await exportContinuousHeartRateDay(
          rows: [_row(DateTime(2026, 8, 5, 18), 70)],
          start: start,
          end: end,
          useAndroidBatch: false,
          androidWriter: _UnusedHeartRateWriter(),
          writeGeneric: (_, _) async => true,
          clearGeneric: (from, to) async {
            clears.add((from, to));
            return true;
          },
        );
        expect(wrote, isTrue);
        expect(clears, [(DateTime(2026, 8, 5, 18), end)]);
      },
    );

    test(
      'clear starts at the first retained minute even if it was filtered',
      () async {
        final clears = <(DateTime, DateTime)>[];
        final first = start.add(const Duration(minutes: 5));
        Future<bool> run(List<Map<String, Object?>> rows) =>
            exportContinuousHeartRateDay(
              rows: rows,
              start: start,
              end: end,
              clearFrom: first,
              useAndroidBatch: false,
              androidWriter: _UnusedHeartRateWriter(),
              writeGeneric: (_, _) async => true,
              clearGeneric: (f, t) async {
                clears.add((f, t));
                return true;
              },
            );
        // minute 5 was implausible and filtered; first kept sample is minute 6
        expect(
          await run([_row(start.add(const Duration(minutes: 6)), 80)]),
          isTrue,
        );
        // every retained minute implausible: still clears
        expect(await run(const []), isTrue);
        expect(clears, [(first, end), (first, end)]);
      },
    );

    test('no clearFrom and no samples never clears (pruned day)', () async {
      var clears = 0;
      final android = _UnusedHeartRateWriter();
      for (final useAndroid in [false, true]) {
        expect(
          await exportContinuousHeartRateDay(
            rows: const [],
            start: start,
            end: end,
            useAndroidBatch: useAndroid,
            androidWriter: android,
            writeGeneric: (_, _) async => true,
            clearGeneric: (_, _) async {
              clears++;
              return true;
            },
          ),
          isTrue,
        );
      }
      expect(clears, 0);
      expect(android.calls, 0);
    });

    test('Android passes clearFrom to the native replace, even with no samples',
        () async {
      final first = start.add(const Duration(minutes: 5));
      final android = _UnusedHeartRateWriter();
      Future<bool> run(List<Map<String, Object?>> rows) =>
          exportContinuousHeartRateDay(
            rows: rows,
            start: start,
            end: end,
            clearFrom: first,
            useAndroidBatch: true,
            androidWriter: android,
            writeGeneric: (_, _) async => throw StateError('not Apple'),
            clearGeneric: (_, _) async => throw StateError('not Apple'),
          );
      expect(await run([_row(start.add(const Duration(minutes: 6)), 80)]), isTrue);
      expect(android.calls, 1);
      expect(android.lastClearFrom, first);
      expect(await run(const []), isTrue);
      expect(android.calls, 2);
      expect(android.lastClearFrom, first);
    });

    test('a failed clear writes nothing on top of the survivors', () async {
      var writes = 0;
      final wrote = await exportContinuousHeartRateDay(
        rows: [_row(start.add(const Duration(minutes: 1)), 70)],
        start: start,
        end: end,
        useAndroidBatch: false,
        androidWriter: _UnusedHeartRateWriter(),
        writeGeneric: (_, _) async {
          writes++;
          return true;
        },
        clearGeneric: (_, _) async => false,
      );
      expect(wrote, isFalse);
      expect(writes, 0);
    });

    test('empty normalized input succeeds without either writer', () async {
      var genericCalls = 0;
      final androidWriter = _UnusedHeartRateWriter();

      expect(
        await exportContinuousHeartRateDay(
          rows: [
            _row(start.subtract(const Duration(minutes: 1)), 70),
            _row(start, 0),
            _row(end, 70),
          ],
          start: start,
          end: end,
          useAndroidBatch: true,
          androidWriter: androidWriter,
          writeGeneric: (_, _) async {
            genericCalls++;
            return true;
          },
          clearGeneric: (_, _) async {
            genericCalls++;
            return true;
          },
        ),
        isTrue,
      );
      expect(androidWriter.calls, 0);
      expect(genericCalls, 0);
    });

    test('native empty request completes before Health Connect availability', () {
      final source = File(
        'android/app/src/main/kotlin/wtf/openstrap/openstrap_edge/HealthConnectHeartRateWriter.kt',
      ).readAsStringSync();
      final replace = source.substring(
        source.indexOf('private suspend fun replace'),
        source.indexOf('private data class Request'),
      );

      expect(
        replace.indexOf('val request = buildRequest(call)'),
        lessThan(replace.indexOf('HealthConnectClient.getSdkStatus(context)')),
      );
      expect(
        replace.indexOf(
          'if (request.samples.isEmpty() && request.clearFrom == null) return@withLock true',
        ),
        lessThan(replace.indexOf('HealthConnectClient.getSdkStatus(context)')),
      );
    });
  });
}

class _UnusedHeartRateWriter implements HealthConnectHeartRateWriter {
  var calls = 0;
  DateTime? lastClearFrom;

  @override
  Future<bool> replaceDay(
    DateTime start,
    DateTime end,
    List<HealthHeartRateSample> samples, {
    DateTime? clearFrom,
  }) async {
    calls++;
    lastClearFrom = clearFrom;
    return true;
  }
}
