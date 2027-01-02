import 'dart:ui' show AccessibilityFeatures;

import 'package:flutter/cupertino.dart' show CupertinoPageTransition;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/theme.dart';

void main() {
  Future<NavigatorState> mount(WidgetTester t) async {
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      builder: (_, child) => ReducedMotionScope(child: child!),
      home: Builder(
          builder: (c) => Text(Motion.enabled(c) ? 'moves' : 'still')),
    ));
    return t.state<NavigatorState>(find.byType(Navigator));
  }

  void ask(WidgetTester t, AccessibilityFeatures f) {
    t.platformDispatcher.accessibilityFeaturesTestValue = f;
    addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
  }

  MaterialPageRoute<void> page() =>
      MaterialPageRoute(builder: (_) => const Scaffold(body: Text('pushed')));

  for (final (name, features) in [
    ('Android\'s remove animations',
        const FakeAccessibilityFeatures(disableAnimations: true)),
    ('the iPhone\'s Reduce Motion',
        const FakeAccessibilityFeatures(reduceMotion: true)),
  ]) {
    testWidgets('$name stills widgets and page changes', (t) async {
      ask(t, features);
      final nav = await mount(t);
      expect(find.text('still'), findsOneWidget);
      nav.push(page());
      await t.pump();
      await t.pump();
      expect(find.text('pushed'), findsOneWidget);
      expect(t.getTopLeft(find.byType(Scaffold)), Offset.zero);
      nav.pop();
      await t.pump();
      await t.pump();
      expect(find.text('pushed'), findsNothing);
    });
  }

  testWidgets('turning Reduce Motion on takes effect while the app is open',
      (t) async {
    await mount(t);
    expect(find.text('moves'), findsOneWidget);
    ask(t, const FakeAccessibilityFeatures(reduceMotion: true));
    await t.pump();
    expect(find.text('still'), findsOneWidget);
  });

  testWidgets('Reduce Motion keeps the swipe back on iPhone', (t) async {
    ask(t, const FakeAccessibilityFeatures(reduceMotion: true));
    final nav = await mount(t);
    nav.push(page());
    await t.pumpAndSettle();
    expect(find.byType(CupertinoPageTransition), findsWidgets);
    await t.dragFrom(const Offset(5, 300), const Offset(600, 0));
    await t.pumpAndSettle();
    expect(find.text('pushed'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
