// The athlete type share card: every type in both formats, the size of the
// exported image, and the way in.
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/compute/athlete_type.dart';
import 'package:openstrap_edge/ui2/activity/poster.dart' show PosterFormat;
import 'package:openstrap_edge/ui2/athlete/athlete_share.dart';
import 'package:openstrap_edge/ui2/athlete/emblem_painter.dart';
import 'package:openstrap_edge/ui2/screens/athlete_type.dart';
import 'package:openstrap_edge/ui2/streak/streak_card.dart'
    show kStreakCardRatio;
import 'package:openstrap_edge/ui2/ui2.dart';

import '../support/athlete_emblem_support.dart';

void main() {
  for (final f in PosterFormat.values) {
    testWidgets('${f.name}: all eight fit and say their sides', (t) async {
      for (final type in AthleteType.values) {
        await pumpAthlete(t,
            Center(child: AthleteCard(type, format: f, core: C.orange)));
        expect(t.takeException(), isNull, reason: type.label);
        expect(t.getSize(find.byType(AthleteCard)), f.size);
        expect(find.text(type.label), findsOneWidget);
        for (final axis in ['Power', 'Regen', 'Endurance']) {
          expect(find.text(axis), findsOneWidget);
        }
        final highs =
            [type.engine, type.rebound, type.durability].where((h) => h).length;
        expect(find.text('High'), findsNWidgets(highs));
        expect(find.text('Low'), findsNWidgets(3 - highs));
      }
    });
  }

  testWidgets('exports are 1080 wide, whole, with the emblem on them',
      (t) async {
    Map<PosterFormat, EmblemArt>? art;
    await t.runAsync(() async => art = await loadAthleteCardArt(AthleteType.raider));
    for (final (f, h) in [(PosterFormat.post, 1080), (PosterFormat.story, 1920)]) {
      final key = GlobalKey();
      await pumpAthlete(
          t,
          Center(
            child: RepaintBoundary(
              key: key,
              child: AthleteCard(AthleteType.raider,
                  format: f, core: C.orange, art: art![f]),
            ),
          ));
      await t.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: kStreakCardRatio);
        expect((image.width, image.height), (1080, h));
        final bytes = (await image.toByteData())!;
        // Opaque to the corner.
        expect(bytes.getUint8(3), 255);
        expect(bytes.getUint8(bytes.lengthInBytes - 1), 255);
        image.dispose();
      });
    }
    await t.pumpWidget(const SizedBox());
    for (final a in art!.values) {
      a.dispose();
    }
  });

  testWidgets('the share screen: the button waits for the emblem', (t) async {
    await pumpAthlete(t, const AthleteShareScreen(AthleteType.guardian));
    BigButton button() => t.widget<BigButton>(find.byType(BigButton));
    expect(button().onTap, isNull);
    await pumpUntil(t, () => button().onTap != null);
    expect(t.widget<AthleteCard>(find.byType(AthleteCard)).art, isNotNull);
    expect(t.widget<AthleteCard>(find.byType(AthleteCard)).format,
        PosterFormat.post);
    await t.tap(find.text('Story'));
    await t.pump();
    final card = t.widget<AthleteCard>(find.byType(AthleteCard));
    expect(card.format, PosterFormat.story);
    expect(card.art, isNotNull);
    expect(t.takeException(), isNull);
  });

  testWidgets('the way in is there for a full type only', (t) async {
    await pumpAthlete(
        t, AthleteTypeScreen(data: athleteResult(AthleteType.ninja)));
    expect(find.byIcon(LucideIcons.share2), findsOneWidget);
    await pumpAthlete(
        t,
        AthleteTypeScreen(
            key: UniqueKey(),
            data: athleteResult(AthleteType.ninja, partial: true)));
    expect(find.byIcon(LucideIcons.share2), findsNothing);
  });
}
