// Where the athlete type emblem shows, and when it can be turned.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/athlete_type.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/athlete/athlete_emblem.dart';
import 'package:openstrap_edge/ui2/screens/athlete_type.dart';
import 'package:openstrap_edge/ui2/screens/health_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/athlete_emblem_support.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  final gesture = find.descendant(
      of: find.byType(AthleteEmblem), matching: find.byType(GestureDetector));

  testWidgets('a full type has its emblem, and it turns and comes back',
      (t) async {
    await pumpAthlete(
        t, AthleteTypeScreen(data: athleteResult(AthleteType.raider)));
    final emblem = t.widget<AthleteEmblem>(find.byType(AthleteEmblem));
    expect(emblem.type, AthleteType.raider);
    expect(emblem.size, 72);
    await pumpUntil(t, () => emblemDrawn(t));
    expect(gesture, findsOneWidget);
    await t.drag(find.byType(AthleteEmblem), const Offset(60, 0));
    await t.pump(const Duration(milliseconds: 16));
    expect(t.binding.hasScheduledFrame, isTrue, reason: 'it is turning');
    // It springs home and then stops asking for frames.
    await t.pumpAndSettle(const Duration(milliseconds: 16));
    expect(t.takeException(), isNull);
  });

  testWidgets('a partial type has none', (t) async {
    await pumpAthlete(
        t,
        AthleteTypeScreen(
            data: athleteResult(AthleteType.raider, partial: true)));
    await t.pump();
    expect(find.text('No type yet'), findsOneWidget);
    expect(find.byType(AthleteEmblem), findsNothing);
  });

  testWidgets('reduced motion: the still, and nothing to drag', (t) async {
    await pumpAthlete(
        t, AthleteTypeScreen(data: athleteResult(AthleteType.raider)),
        reducedMotion: true);
    await pumpUntil(t, () => emblemDrawn(t));
    expect(gesture, findsNothing);
  });

  testWidgets('the Health card has the small one, which never turns',
      (t) async {
    await pumpAthlete(
        t,
        const Scaffold(
          body: HealthScreen(
            data: HealthData(
              profile: {'age': 20, 'sex': 'm'},
              athlete: AthleteReadings(
                  vo2max: 60, hrrBpm: 25, hrrCount: 3, driftPct: 2, driftCount: 3),
            ),
          ),
        ));
    await pumpUntil(t, () => emblemDrawn(t));
    final emblem = t.widget<AthleteEmblem>(find.byType(AthleteEmblem));
    expect(emblem.type, AthleteType.gladiator);
    expect(emblem.size, 40);
    expect(gesture, findsNothing);
  });
}
