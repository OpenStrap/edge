import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'support/loading_tabs_repo.dart';

// Section loading ships behind `sectionLoading`, off by default. Off, Home
// keeps the presentation it had before: an unrequested reload cross-fades the
// whole region it retains, and figures swap as plain text. The flag-on rules
// are pinned by the loading tests run with --dart-define=sectionLoading=true.

void main() {
  testWidgets('with section loading off, a revision refreshes retained '
      'regions the old way', (t) async {
    final repo = LoadingTabsRepo();
    final app = await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    expect(find.text('73'), findsOneWidget);
    expect(find.byType(AcceptedText), findsNothing,
        reason: 'figures are plain text with the flag off');
    await t.pump(const Duration(seconds: 1));

    final gate = repo.hold('today');
    app.bumpInsights();
    await loadingFrames(t);
    expect(gate.isCompleted, isFalse);
    final region = find.ancestor(of: find.text('73'),
        matching: find.byWidgetPredicate((w) => w is PendingContent));
    expect(region, findsWidgets);
    final shown = t.widgetList<PendingContent>(region);
    expect(shown.any((w) => w.pending && w.refreshing), isTrue,
        reason: 'the retained region shows the legacy refresh');
    gate.complete(repo.today());
    await loadingFrames(t);
    await t.pump(const Duration(seconds: 1));
  }, skip: LoadingPolicy.enabled);
}
