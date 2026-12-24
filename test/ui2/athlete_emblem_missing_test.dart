// Emblem files that cannot be read: the screen stands without an emblem. In a
// file of its own because a file that was read once stays in memory.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/athlete_type.dart';
import 'package:openstrap_edge/ui2/athlete/athlete_emblem.dart';
import 'package:openstrap_edge/ui2/screens/athlete_type.dart';

import '../support/athlete_emblem_support.dart';

void main() {
  testWidgets('no file, no box', (t) async {
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMessageHandler('flutter/assets', (_) async => null);
    addTearDown(() => messenger.setMockMessageHandler('flutter/assets', null));
    await pumpAthlete(
        t, AthleteTypeScreen(data: athleteResult(AthleteType.knight)));
    await pumpUntil(
        t, () => t.getSize(find.byType(AthleteEmblem)) == Size.zero);
    expect(find.text('Knight'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
