// ChartFrame used `excludeSemantics: true` to stop a screen reader saying the
// bare axis ticks and the doubled header. That worked, and it also deleted
// every descendant semantics node — including `child`, which on the sleep
// screen is the Scrubber. The one interactive control inside a chart was
// therefore invisible to VoiceOver and Switch Control.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/shown.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _Source extends ChangeNotifier implements SectionSource {
  SectionState<Object?> state;
  _Source(this.state);
  void set(SectionState<Object?> next) {
    state = next;
    notifyListeners();
  }

  @override
  SectionState<Object?>? section(Object key) => key == 'night' ? state : null;
}

void main() {
  Widget frame(Widget child) => MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: ChartFrame(
            title: 'Resting heart rate',
            unit: 'bpm',
            xLabels: const ['29 days ago', 'Today'],
            footnote: 'Your usual range is 52-64 bpm.',
            child: child,
          ),
        ),
      );

  testWidgets('an interactive child keeps its semantics', (t) async {
    await t.pumpWidget(frame(
      Semantics(button: true, label: 'Scrub the night', child: const SizedBox.expand()),
    ));
    expect(find.bySemanticsLabel('Scrub the night'), findsOneWidget,
        reason: 'the control inside the chart must stay reachable');
  });

  testWidgets('the decoration is still not read out', (t) async {
    await t.pumpWidget(frame(const SizedBox.expand()));
    // The frame speaks one sentence of its own; the tick labels and footnote
    // must not also be announced as loose text.
    expect(find.bySemanticsLabel('29 days ago'), findsNothing);
    expect(find.bySemanticsLabel('Your usual range is 52-64 bpm.'), findsNothing);
  });

  // why: CodeRabbit on #1213 and #1214: a keyed chart is masked by its
  // section during a requested re-read, while the frame's own label still
  // read out the retained time range.
  // catches: gating the spoken summary on `pending` alone.
  testWidgets('a masked keyed chart does not read out its retained range', (t) async {
    final about = About.day('sleep', '2026-12-17');
    final source = _Source(SectionValue(about, LoadCause.initial, 1));
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(
        body: ShownScope(
          source: source,
          builder: (c) => ChartFrame(
            title: 'Hypnogram',
            unit: 'stage',
            section: 'night',
            xLabels: const ['22:00', '06:00'],
            child: const SizedBox(height: 80),
          ),
        ),
      ),
    ));
    expect(find.bySemanticsLabel(RegExp('from 22:00 to 06:00')), findsOneWidget);
    source.set(SectionUnread(about, LoadCause.retry));
    await t.pump();
    expect(find.bySemanticsLabel(RegExp('from 22:00 to 06:00')), findsNothing);
  });
}
