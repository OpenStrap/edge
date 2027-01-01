import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/strain_duration.dart';
import 'package:openstrap_edge/ui2/activity/strain_planner.dart';
import 'package:openstrap_edge/ui2/ui2.dart' show buildTheme;
import 'package:shared_preferences/shared_preferences.dart';

Widget frame(DateTime stamp, {bool coach = true}) {
  final basis = StrainBasis.read({
    'as_of': stamp.millisecondsSinceEpoch ~/ 1000,
    'settled': true,
    'exercise': 0,
    'living': 0,
    'rates': [
      for (var i = 2; i <= 4; i++)
        {'zone': i, 'bpm': 100 + i * 10, 'exercise': i, 'living': 0},
    ],
  }, 0, 0)!;
  return MaterialApp(
    theme: buildTheme(Brightness.light),
    home: Scaffold(body: SingleChildScrollView(child: StrainPlanner(
      basis: basis, goal: coach ? {'low': 8, 'high': 10} : null,
    ))),
  );
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('manual target survives reopening until reset to coach', (t) async {
    final slider = find.byType(Slider);
    Future<void> reopen() async {
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpWidget(frame(clock.now()));
      await t.pumpAndSettle();
    }

    await reopen();
    t.widget<Slider>(slider).onChanged!(12.5);
    t.widget<Slider>(slider).onChangeEnd!(12.5);
    await t.pumpAndSettle();
    await reopen();
    expect(t.widget<Slider>(slider).value, 12.5);
    await t.tap(find.text('Use coach target'));
    await t.pumpAndSettle();
    await reopen();
    expect(t.widget<Slider>(slider).value, 9);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('coach midpoint, manual edit and reset', (t) async {
    await t.pumpWidget(frame(clock.now()));
    await t.pumpAndSettle();
    final slider = find.byType(Slider);
    expect(t.widget<Slider>(slider).value, 9);
    expect(find.textContaining('bpm'), findsNWidgets(3));
    t.widget<Slider>(slider).onChanged!(0);
    t.widget<Slider>(slider).onChangeEnd!(0);
    await t.pumpAndSettle();
    expect(find.text('Strain target met'), findsOneWidget);
    await t.tap(find.text('Use coach target'));
    await t.pumpAndSettle();
    expect(t.widget<Slider>(slider).value, 9);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('no recommendation requires a choice, stale days are hidden', (t) async {
    final now = clock.now();
    await t.pumpWidget(frame(now, coach: false));
    await t.pumpAndSettle();
    expect(find.textContaining('bpm'), findsNothing);
    expect(find.byType(Slider), findsOneWidget);
    await t.pumpWidget(frame(now.subtract(const Duration(days: 1))));
    expect(find.byType(Slider), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
