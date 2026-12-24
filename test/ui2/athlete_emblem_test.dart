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
    expect(emblem.size, closeTo(288, .01), reason: '72% of 400');
    expect(t.getCenter(find.byType(AthleteEmblem)).dx, closeTo(200, .5));
    await pumpUntil(t, () => emblemDrawn(t));
    expect(gesture, findsOneWidget);
    await t.drag(find.byType(AthleteEmblem), const Offset(60, 0));
    await t.pump(const Duration(milliseconds: 16));
    expect(t.binding.hasScheduledFrame, isTrue, reason: 'it is turning');
    // It springs home and then stops asking for frames.
    await t.pumpAndSettle(const Duration(milliseconds: 16));
    expect(t.takeException(), isNull);
  });

  test('the hero size on a phone, a small phone, a tablet and on its side', () {
    expect(athleteHeroSize(const Size(390, 844)), closeTo(280.8, .01));
    expect(athleteHeroSize(const Size(320, 568)), closeTo(230.4, .01));
    expect(athleteHeroSize(const Size(280, 600)), 220);
    expect(athleteHeroSize(const Size(820, 1180)), 320);
    expect(athleteHeroSize(const Size(844, 390)), 234);
  });

  for (final (name, screen) in [
    ('a 320 wide phone', const Size(320, 568)),
    ('a phone on its side', const Size(844, 390)),
  ]) {
    testWidgets('$name with large text: nothing overflows, all reachable',
        (t) async {
      await pumpAthlete(
          t, AthleteTypeScreen(data: athleteResult(AthleteType.adventurer)),
          screen: screen, textScale: 3.1);
      await pumpUntil(t, () => emblemDrawn(t));
      expect(t.takeException(), isNull);
      await t.scrollUntilVisible(
          find.textContaining('Calculated from your last 90 days'), 200,
          scrollable: find.byType(Scrollable).first);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('on the emblem, up and down scrolls and sideways turns',
      (t) async {
    await pumpAthlete(
        t, AthleteTypeScreen(data: athleteResult(AthleteType.raider)),
        screen: const Size(390, 500));
    await pumpUntil(t, () => emblemDrawn(t));
    double at() => t
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .pixels;
    await t.drag(find.byType(AthleteEmblem), const Offset(80, 0));
    expect(at(), 0);
    await t.pumpAndSettle(const Duration(milliseconds: 16));
    await t.drag(find.byType(AthleteEmblem), const Offset(0, -120));
    await t.pump();
    expect(at(), greaterThan(0));
    await t.pumpAndSettle(const Duration(milliseconds: 16));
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
