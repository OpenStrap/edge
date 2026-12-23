// The exercise picker's bodyweight filter: every lift you can do with no
// weights in one list, whatever its muscle group, and the search stays in it.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/exercise_drawing.dart';
import 'package:openstrap_edge/ui2/activity/exercise_picker.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _open(WidgetTester t, {Locale locale = const Locale('en')}) async {
  // Tall enough for the lazy list to build every row.
  t.view.physicalSize = const Size(1170, 18000);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    locale: locale,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    builder: (c, child) => MediaQuery(
      data: MediaQuery.of(c).copyWith(disableAnimations: true),
      child: child!,
    ),
    home: Scaffold(
      body: Builder(
        builder: (c) => TextButton(
          onPressed: () => showExercisePicker(c, mode: ExercisePickMode.choose),
          child: const Text('open'),
        ),
      ),
    ),
  ));
  await t.tap(find.text('open'));
  await t.pumpAndSettle();
}

Set<String> _rows(WidgetTester t) => {
      for (final d
          in t.widgetList<ExerciseDrawing>(find.byType(ExerciseDrawing)))
        d.exerciseKey,
    };

void main() {
  testWidgets('the bodyweight filter lists every bodyweight lift and no other',
      (t) async {
    await _open(t);
    await t.tap(find.text('Bodyweight'));
    await t.pumpAndSettle();
    expect(_rows(t), {
      for (final e in exerciseLibrary)
        if (e.bodyweight) e.key,
    });
    expect(_rows(t), containsAll(['push_up', 'dip', 'lunge', 'plank']));

    await t.enterText(find.byType(TextField), 'squat');
    await t.pumpAndSettle();
    expect(_rows(t), contains('pistol_squat'));
    expect(_rows(t), isNot(contains('back_squat')),
        reason: 'the search stays inside the filter');

    await t.tap(find.text('All'));
    await t.pumpAndSettle();
    expect(_rows(t), contains('back_squat'));
    expect(t.takeException(), isNull);
  });

  testWidgets('the bodyweight filter is translated', (t) async {
    await _open(t, locale: const Locale('it'));
    expect(find.text('Corpo libero'), findsOneWidget);
    expect(find.text('Bodyweight'), findsNothing);
  });
}
