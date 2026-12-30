// The rep counter as the live stream drives it: a real capture replayed ten
// samples at a time.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/rep_exercises.dart';
import 'package:openstrap_edge/compute/rep_session.dart';
import 'package:openstrap_edge/state/live_stream_controller.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';

void main() {
  final j = jsonDecode(
          File('test/fixtures/hammer_curls_3x8.json').readAsStringSync())
      as Map<String, dynamic>;
  final scale = (j['scale'] as num).toDouble();
  final hz = (j['hz'] as num).toDouble();
  List<double> axis(String k) =>
      [for (final v in j[k] as List) (v as num) * scale];
  final x = axis('ax'), y = axis('ay'), z = axis('az');

  /// (arrival second, reps) for every set the session reports.
  List<(double, int)> replay(RepSession s) {
    final out = <(double, int)>[];
    for (var i = 0; i < x.length; i += 10) {
      final end = math.min(i + 10, x.length);
      final set = s.add(
          x.sublist(i, end), y.sublist(i, end), z.sublist(i, end),
          nowMs: (end / hz * 1000).round());
      if (set != null) out.add((end / hz, set.reps));
    }
    return out;
  }

  test('each set is reported once, shortly after it ends; 8, 8, 8', () {
    final got = replay(RepSession(hz: hz));
    expect([for (final g in got) g.$2], [8, 8, 8]);
    const ends = [35.9, 113.3, 149.0];
    for (var i = 0; i < 3; i++) {
      expect(got[i].$1, inInclusiveRange(ends[i], ends[i] + 10));
    }
  });

  test('a dropout discards the half-received set', () {
    final s = RepSession(hz: hz);
    final half = (20 * hz).round(); // mid first set
    s.add(x.sublist(0, half), y.sublist(0, half), z.sublist(0, half), nowMs: 0);
    final rest = x.length - half;
    expect(
        s.add(List.filled(rest, 0), List.filled(rest, 0), List.filled(rest, 1),
            nowMs: 10000),
        isNull);
  });

  test('every supported exercise exists in the catalogue', () {
    for (final k in kRepCountExercises) {
      expect(exerciseByKey(k), isNotNull, reason: k);
    }
  });

  test('rep counting wants the stream only during a foreground workout', () {
    String? workout;
    var background = false;
    final c = LiveStreamController(
      background: () => background,
      activeWorkoutType: () => workout,
      breathing: () => false,
      reconcileLiveStreams: () async {},
    )..setRepCounting(true);
    expect(c.owners.repCounting, isFalse); // no session
    workout = 'strength';
    expect(c.owners.repCounting, isTrue);
    background = true;
    expect(c.owners.repCounting, isFalse);
    background = false;
    c.setRepCounting(false); // exercise unsupported or screen gone
    expect(c.owners.repCounting, isFalse);
  });
}
