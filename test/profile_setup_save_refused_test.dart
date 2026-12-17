// A refused profile write (updateProfile throws on purpose) must show a
// message and leave Continue usable, not escape as an unhandled error.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/onboarding/profile_setup.dart';

void main() {
  testWidgets('refused save shows a snackbar and Continue stays tappable',
      (tester) async {
    var calls = 0;
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: ProfileSetupView(
        initial: const {'sex': 'f'},
        onSave: (_) async {
          calls++;
          throw StateError('profile write refused');
        },
      ),
    ));
    await tester.scrollUntilVisible(find.text('Continue'), 300,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('Continue'));
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('profile write refused'), findsOneWidget);
    await tester.tap(find.text('Continue'), warnIfMissed: false);
    await tester.pump();
    expect(calls, 2);
  });
}
