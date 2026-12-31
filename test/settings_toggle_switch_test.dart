// On/off settings now render a visible switch instead of an "On"/"Off" word
// plus a chevron. Pin that a `toggle:` SetRow shows the switch (and no chevron),
// while a `value:` row keeps its value text and chevron.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/grammar.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart';
import 'package:openstrap_edge/ui2/theme.dart';

Future<void> _pump(WidgetTester t, Widget row) async {
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: ListView(children: [row])),
  ));
  await t.pump();
}

void main() {
  testWidgets('a toggle row shows the switch, not a value or chevron',
      (t) async {
    await _pump(
      t,
      SetRow(LucideIcons.map, Colors.green, 'Map on workouts',
          toggle: true, onTap: () {}),
    );
    expect(find.byType(OnOffSwitch), findsOneWidget);
    expect(t.widget<OnOffSwitch>(find.byType(OnOffSwitch)).on, isTrue);
    expect(find.byIcon(LucideIcons.chevronRight), findsNothing);
    expect(find.text('On'), findsNothing);
    expect(find.text('Off'), findsNothing);
  });

  testWidgets('toggle:false renders an off switch', (t) async {
    await _pump(
      t,
      SetRow(LucideIcons.map, Colors.green, 'Map on workouts',
          toggle: false, onTap: () {}),
    );
    expect(t.widget<OnOffSwitch>(find.byType(OnOffSwitch)).on, isFalse);
  });

  testWidgets('a value row keeps its value text and chevron (no switch)',
      (t) async {
    await _pump(
      t,
      SetRow(LucideIcons.ruler, Colors.blue, 'Units',
          value: 'Metric', onTap: () {}),
    );
    expect(find.byType(OnOffSwitch), findsNothing);
    expect(find.text('Metric'), findsOneWidget);
    expect(find.byIcon(LucideIcons.chevronRight), findsOneWidget);
  });

  testWidgets('a toggle row is one semantics node: button + toggled',
      (t) async {
    final h = t.ensureSemantics();
    await _pump(
      t,
      SetRow(LucideIcons.map, Colors.green, 'Map on workouts',
          toggle: true, onTap: () {}),
    );
    final n = t.getSemantics(find.byType(Pressable));
    expect(
        n,
        isSemantics(
            isButton: true, hasToggledState: true, isToggled: true));
    expect(n.label, contains('Map on workouts'));
    h.dispose();
  });

  // iOS calls a switch "dimmed" unless it says that it can be used.
  for (final usable in [true, false]) {
    testWidgets('a toggle row says whether it can be used ($usable)',
        (t) async {
      final h = t.ensureSemantics();
      await _pump(
        t,
        SetRow(LucideIcons.map, Colors.green, 'Map on workouts',
            toggle: true, onTap: usable ? () {} : null),
      );
      expect(t.getSemantics(find.byType(Pressable)),
          isSemantics(hasEnabledState: true, isEnabled: usable));
      h.dispose();
    });
  }

  // VoiceOver reads a checkbox the same way as a switch.
  test('every switch and checkbox says whether it can be used', () {
    final missing = <String>[];
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (!RegExp(r'^\s*(toggled|checked): ').hasMatch(lines[i])) continue;
        if (!lines.skip(i + 1).take(3).any((l) => l.contains('enabled:'))) {
          missing.add('${f.path}:${i + 1}');
        }
      }
    }
    expect(missing, isEmpty);
  });
}
