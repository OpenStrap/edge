// The download window moves with every banked batch. Only the sync card draws
// it, so only the sync card may rebuild for it.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

import 'support/loading_tabs_repo.dart';

class _Syncing extends LoadingTabsApp {
  int frontier = 100;

  @override
  bool get syncingNow => true;

  @override
  ({int? oldest, int? newest, int? frontier}) get downloadWindow =>
      (oldest: 0, newest: 1000, frontier: frontier);
}

void main() {
  testWidgets('a banked batch does not rebuild Home', (t) async {
    final app = _Syncing();
    await mountLoadingTab(t, LoadingTabsRepo(), const HomeScreen(hour: 9),
        providedApp: app);
    final rings = t.widget(find.byType(RingTrio));
    final syncCard =
        find.widgetWithText(StatusCard, 'Syncing with your band');
    final card = t.widget(syncCard);

    app.frontier = 900;
    app.notifyListeners();
    await t.pump();

    expect(t.widget(syncCard), isNot(same(card)));
    expect(t.widget(find.byType(RingTrio)), same(rings));
  });
}
