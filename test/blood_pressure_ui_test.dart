// The cuff blood-pressure door on the Health overview and its screen: no
// door without a reading, every number with its source, one summary per
// source, and the band's own numbers for the day beside a reading.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/health/cuff_readings.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/screens/blood_pressure.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _pump(WidgetTester t, Widget home) async {
  t.view.physicalSize = const Size(1170, 2532);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: home),
    ),
  );
  await t.pump();
  await t.pump();
}

String _allText(WidgetTester t) =>
    t.widgetList<Text>(find.byType(Text)).map((w) => w.data ?? '').join('\n');

final _at = DateTime(2026, 12, 18, 7, 40);

CuffBpData _data() => CuffBpData(
  [
    CuffReading(at: _at, source: 'OMRON connect', systolic: 128, diastolic: 82),
    CuffReading(
      at: _at.subtract(const Duration(days: 1)),
      source: 'OMRON connect',
      systolic: 122,
      diastolic: 78,
    ),
    CuffReading(
      at: _at.subtract(const Duration(days: 2)),
      source: 'Withings',
      systolic: 140,
      diastolic: 90,
    ),
  ],
  sameDay: {dayLabelOf(_at): (sleepH: 7.4, recovery: 76.0)},
);

void main() {
  testWidgets('no reading, no card', (t) async {
    await _pump(t, CuffBpEntryCard(loader: () async => const CuffBpData([])));
    expect(find.byType(ActionCard), findsNothing);
  });

  testWidgets('the card shows the latest reading and its source', (t) async {
    await _pump(t, CuffBpEntryCard(loader: () async => _data()));
    expect(find.text('Blood pressure'), findsOneWidget);
    expect(find.text('128/82 mmHg · OMRON connect'), findsOneWidget);
  });

  testWidgets('the screen summarises each source on its own', (t) async {
    await _pump(t, BloodPressureScreen(loader: () async => _data()));
    final all = _allText(t);
    expect(all, contains('The band does not measure blood pressure.'));
    expect(all, contains('OMRON connect'));
    expect(all, contains('Readings: 2 · average 125/80 mmHg'));
    expect(all, contains('Readings: 1 · average 140/90 mmHg'));
    expect(all, contains('Range: systolic 122–128, diastolic 78–82'));
    // Never one figure across both apps.
    expect(all, isNot(contains('average 130/83')));
    expect(all, contains('Same day: Sleep 7.4 h · Recovery 76'));
    expect(find.text('128/82'), findsOneWidget);
    expect(find.text('140/90'), findsOneWidget);
  });

  testWidgets('a day without band numbers shows the reading alone', (t) async {
    await _pump(
      t,
      BloodPressureScreen(
        loader: () async =>
            CuffBpData([CuffReading(at: _at, source: 'Omron', systolic: 120)]),
      ),
    );
    final all = _allText(t);
    expect(all, isNot(contains('Same day')));
    expect(find.text('120/–'), findsOneWidget);
  });

  testWidgets('an empty window says so', (t) async {
    await _pump(
      t,
      BloodPressureScreen(loader: () async => const CuffBpData([])),
    );
    expect(find.text('No readings in the last 90 days.'), findsOneWidget);
  });

  testWidgets('a failed read says so, never "no readings"', (t) async {
    await _pump(
      t,
      BloodPressureScreen(loader: () async => throw StateError('db closed')),
    );
    expect(
      find.text('Could not read the blood pressure readings.'),
      findsOneWidget,
    );
    expect(find.text('No readings in the last 90 days.'), findsNothing);
  });

  testWidgets('a failed read can be retried from the screen', (t) async {
    var fail = true;
    await _pump(
      t,
      BloodPressureScreen(
        loader: () async {
          if (fail) throw StateError('db closed');
          return _data();
        },
      ),
    );
    expect(
      find.text('Could not read the blood pressure readings.'),
      findsOneWidget,
    );
    fail = false;
    await t.tap(find.text('Try again'));
    await t.pump();
    await t.pump();
    expect(
      find.text('Could not read the blood pressure readings.'),
      findsNothing,
    );
    expect(find.text('128/82'), findsOneWidget);
  });

  testWidgets('a first read that fails shows a retryable card', (t) async {
    var fail = true;
    await _pump(
      t,
      CuffBpEntryCard(
        loader: () async {
          if (fail) throw StateError('db closed');
          return _data();
        },
      ),
    );
    expect(
      find.text('Could not read the blood pressure readings.'),
      findsOneWidget,
    );
    fail = false;
    await t.tap(find.text('Try again'));
    await t.pump();
    await t.pump();
    expect(find.text('128/82 mmHg · OMRON connect'), findsOneWidget);
  });

  testWidgets('a failed read keeps the card it had', (t) async {
    var fail = false;
    await _pump(
      t,
      CuffBpEntryCard(
        loader: () async {
          if (fail) throw StateError('db closed');
          return _data();
        },
      ),
    );
    expect(find.text('128/82 mmHg · OMRON connect'), findsOneWidget);
    fail = true;
    // What an import's revision tick does.
    (t.state(find.byType(CuffBpEntryCard)) as dynamic).reload();
    await t.pump();
    await t.pump();
    expect(find.text('128/82 mmHg · OMRON connect'), findsOneWidget);
  });
}
