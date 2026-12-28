// A night whose HRV was measured and refused says why, instead of reading as
// "not yet". The jitter gate refuses a night when its beat-to-beat
// differences look like measurement noise rather than breathing; on an
// optical band that is mostly how the band sits, which the wearer can change.
// The HRV screen used to show "Today has not produced a value yet" on such a
// morning, a promise of a number that was never coming.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _refusedNote = 'rmssd_refused:acf1=-0.388 — the NN successive '
    'differences are essentially differenced white noise';

const _title = 'No HRV for last night';
const _notYet = 'Today has not produced a value yet.';
const _latestLine = 'No HRV for your latest night';

Future<void> _pump(WidgetTester t, MetricData data) async {
  t.view.physicalSize = const Size(390 * 3, 1800 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    home: Scaffold(body: MetricDetail('hrv', data: data)),
  ));
  await t.pumpAndSettle();
}

/// HRV on each of the last [days] days except the newest [blank] ones.
List<ChartPoint> _series(int days, {int blank = 1}) {
  final n = DateTime.now();
  return [
    for (var back = days - 1; back >= blank; back--)
      (
        t: DateTime(n.year, n.month, n.day - back, 12).millisecondsSinceEpoch ~/
            1000,
        v: 120.0 + back,
      ),
  ];
}

void main() {
  group('hrvRefusalReason', () {
    test('a jitter-gate refusal is noisy beats', () {
      expect(hrvRefusalReason({'value': '—', 'note': _refusedNote}),
          'noisy_beats');
    });

    test('a published night has no refusal', () {
      expect(hrvRefusalReason({'value': 122.0, 'note': 'sleep-session HRV'}),
          isNull);
    });

    test('other refusals are not explained as noisy beats', () {
      for (final note in [
        'no RR beats inside the session window',
        'regressing beat time',
        'rr_overcount:coverage=1.2 — more beat-time than elapsed time',
      ]) {
        expect(hrvRefusalReason({'value': '—', 'note': note}), isNull,
            reason: note);
      }
    });

    test('no envelope, or a malformed one, is no refusal', () {
      expect(hrvRefusalReason(null), isNull);
      expect(hrvRefusalReason('—'), isNull);
      expect(hrvRefusalReason({'value': '—'}), isNull);
    });
  });

  testWidgets('Today, last night refused: says why, not "not yet"',
      (t) async {
    await _pump(
        t,
        MetricData(
          daysAvailable: 10,
          series: _series(10),
          hrvRefusal: 'noisy_beats',
          hrvRefusalDay: todayLabel(),
        ));
    expect(find.text(_title), findsOneWidget);
    expect(find.textContaining('measurement noise'), findsOneWidget);
    expect(find.textContaining('snugger'), findsOneWidget);
    expect(find.textContaining(_notYet), findsNothing);
  });

  testWidgets('Today, the refusal is an older night: the usual card',
      (t) async {
    final n = DateTime.now();
    await _pump(
        t,
        MetricData(
          daysAvailable: 10,
          series: _series(10),
          hrvRefusal: 'noisy_beats',
          hrvRefusalDay: todayLabel(DateTime(n.year, n.month, n.day - 1)),
        ));
    expect(find.text(_title), findsNothing);
    expect(find.textContaining(_notYet), findsOneWidget);
  });

  testWidgets('Today, nothing refused: the usual card', (t) async {
    await _pump(t, MetricData(daysAvailable: 10, series: _series(10)));
    expect(find.text(_title), findsNothing);
    expect(find.textContaining(_notYet), findsOneWidget);
  });

  testWidgets('7 days, newest night refused: a line under Latest',
      (t) async {
    await _pump(
        t,
        MetricData(
          daysAvailable: 10,
          series: _series(10),
          hrvRefusal: 'noisy_beats',
          hrvRefusalDay: todayLabel(),
        ));
    await t.tap(find.text('7 days'));
    await t.pumpAndSettle();
    expect(find.textContaining(_latestLine), findsOneWidget);
    expect(find.textContaining('snugger'), findsOneWidget);
  });

  testWidgets('7 days with no reading at all: still says why', (t) async {
    await _pump(
        t,
        MetricData(
          daysAvailable: 10,
          hrvRefusal: 'noisy_beats',
          hrvRefusalDay: todayLabel(),
        ));
    await t.tap(find.text('7 days'));
    await t.pumpAndSettle();
    expect(find.textContaining(_latestLine), findsOneWidget);
  });

  testWidgets('7 days, nothing refused: no line', (t) async {
    await _pump(t, MetricData(daysAvailable: 10, series: _series(10)));
    await t.tap(find.text('7 days'));
    await t.pumpAndSettle();
    expect(find.textContaining(_latestLine), findsNothing);
  });
}
