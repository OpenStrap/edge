// The device picker's band row PUSHES the pairing screen. In onboarding the
// gate swaps `home` underneath it when the band pairs, and nothing popped the
// pushed copy: the user sat on "Paired · Continue", whose only button re-ran
// the scan. A pushed pairing screen has to close itself on success.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/onboarding/pairing.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _PairsWhenTold extends AppState {
  _PairsWhenTold() : super.forTesting();

  final done = Completer<void>();

  @override
  Future<bool> accessorySetupSupported() async => true;

  @override
  Future<void> pairViaAccessorySetup({String? serial}) => done.future;
}

class _PairsAtOnce extends AppState {
  _PairsAtOnce() : super.forTesting();

  @override
  Future<bool> accessorySetupSupported() async => true;

  @override
  Future<void> pairViaAccessorySetup({String? serial}) async {}
}

Future<void> _openAndPair(WidgetTester t, AppState app) async {
  await t.pumpWidget(
    ChangeNotifierProvider<AppState>.value(
      value: app,
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Builder(
          builder: (c) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(c).push(MaterialPageRoute<void>(
                builder: (_) => const PairingScreen(),
              )),
              child: const Text('under'),
            ),
          ),
        ),
      ),
    ),
  );

  await t.tap(find.text('under'));
  for (var i = 0; i < 30; i++) {
    await t.pump(const Duration(milliseconds: 32));
  }
  expect(find.byType(PairingScreen), findsOneWidget);

  // The back bar pushes the button below the fold of the lazy list.
  await t.scrollUntilVisible(find.text('Find my band'), 200,
      scrollable: find.byType(Scrollable).last);
  await t.pump();
  await t.tap(find.text('Find my band'));
  for (var i = 0; i < 30; i++) {
    await t.pump(const Duration(milliseconds: 32));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('system Back waits while the pairing is being saved', (t) async {
    final app = _PairsWhenTold();
    addTearDown(app.dispose);
    await _openAndPair(t, app);

    await t.binding.handlePopRoute();
    for (var i = 0; i < 30; i++) {
      await t.pump(const Duration(milliseconds: 32));
    }
    expect(find.byType(PairingScreen), findsOneWidget);

    app.done.complete();
    for (var i = 0; i < 30; i++) {
      await t.pump(const Duration(milliseconds: 32));
    }
    expect(find.byType(PairingScreen), findsNothing);
  });

  testWidgets('a pushed pairing screen pops itself once paired', (t) async {
    final app = _PairsAtOnce();
    addTearDown(app.dispose);
    await _openAndPair(t, app);

    expect(find.byType(PairingScreen), findsNothing,
        reason: 'left on "Paired", whose button re-runs the scan');
    expect(find.text('under'), findsOneWidget);
  });
}
