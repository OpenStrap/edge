import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/detail_load.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/skeleton/shown.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _Source extends ChangeNotifier implements SectionSource {
  SectionState<Object?> state = SectionValue<Object?>(
    About.undated('core'),
    LoadCause.initial,
    'A reading',
  );

  @override
  SectionState<Object?>? section(Object key) => key == 'core' ? state : null;

  void set(SectionState<Object?> next) {
    state = next;
    notifyListeners();
  }
}

void main() {
  // why: CodeRabbit on #1390: after a day is accepted, asking for another and
  // coming back masks the section while the first day's value is still held.
  // The region took that value, so readings (and their icons) drew under the
  // mask instead of the counts-only shape.
  // catches: `value ?? shape()` choosing a held reading over the shape.
  testWidgets('a masked region draws the shape, not a value it still holds',
      (t) async {
    final source = _Source();
    addTearDown(source.dispose);
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: ShownScope(
            source: source,
            builder: (_) => Builder(
              builder: (c) => detailRegion<String>(
                c,
                'core',
                value: Shown.data<String>(c, 'core'),
                shape: () => 'SHAPE',
                body: (v) => Text(v),
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('A reading', skipOffstage: false), findsOneWidget);

    // The same thing is asked for again, by the user: masked, value still held.
    source.set(SectionUnread<Object?>(About.undated('core'), LoadCause.day));
    await t.pump();
    expect(find.text('SHAPE', skipOffstage: false), findsOneWidget);
    expect(find.text('A reading', skipOffstage: false), findsNothing);
  });
}
