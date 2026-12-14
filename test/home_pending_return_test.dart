import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';

import 'support/loading_tabs_repo.dart';

void main() {
  // why: R1 hid the independent direct return action during a historical read.
  // Repository gates exercise Home's shipped request owner; dates and readings
  // differ so an obsolete result cannot masquerade as today's settled output.
  // catches: hide Back to today when mask is true, or accept an obsolete read.
  for (final lateFailure in [false, true]) {
    testWidgets(
      'Home pending historical return survives late ${lateFailure ? 'failure' : 'success'}',
      (t) async {
        final semantics = t.ensureSemantics();
        try {
          final repo = LoadingTabsRepo();
          await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
          expect(find.text('73'), findsOneWidget);
          selectLoadingDay(t, loadingYesterday);
          await loadingFrames(t);
          expect(repo.reads, contains('home:$loadingYesterday'));
          expect(find.text('41'), findsOneWidget);
          final back = find.text('Back to today');
          expect(back.hitTestable(), findsOneWidget);
          expect(find.bySemanticsLabel('Back to today'), findsOneWidget);
          final ringBounds = t.getRect(find.byType(RingTrio));
          final historical = repo.hold('home:$loadingOlder');
          selectLoadingDay(t, loadingOlder);
          await loadingFrames(t);
          expect(repo.reads, contains('home:$loadingOlder'));
          expect(historical.isCompleted, isFalse);
          expect(t.widget<DayNav>(find.byType(DayNav)).day, loadingOlder);
          expect(find.byWidgetPredicate((w) => w is PendingContent && w.pending), findsWidgets);
          expect(back.hitTestable(), findsOneWidget);
          expect(find.bySemanticsLabel('Back to today'), findsOneWidget);
          expect(t.getRect(find.byType(RingTrio)), ringBounds);
          final focus = Focus.of(t.element(back));
          expect(focus.canRequestFocus, isTrue);
          focus.requestFocus();
          await t.pump();
          expect(focus.hasFocus, isTrue);
          final todayReads = repo.reads.where((k) => k == 'today').length;
          final today = repo.hold('today');
          await t.tap(back);
          await loadingFrames(t);
          expect(repo.reads.where((k) => k == 'today').length, todayReads + 1);
          expect(today.isCompleted, isFalse);
          expect(historical.isCompleted, isFalse);
          expect(t.widget<DayNav>(find.byType(DayNav)).day, loadingToday);
          expect(find.byWidgetPredicate((w) => w is PendingContent && w.pending), findsWidgets);
          today.complete(repo.today(86));
          await loadingFrames(t);
          expect(find.text('86'), findsOneWidget);
          expect(back, findsNothing);
          if (lateFailure) {
            historical.completeError(StateError('obsolete historical read'));
          } else {
            historical.complete({'readiness': 29, 'resting_hr': 59});
          }
          await loadingFrames(t);
          expect(t.widget<DayNav>(find.byType(DayNav)).day, loadingToday);
          expect(find.text('86'), findsOneWidget);
          expect(find.text('29'), findsNothing);
          expect(find.textContaining('could not be read'), findsNothing);
          expect(find.byWidgetPredicate((w) => w is PendingContent && w.pending), findsNothing);
        } finally {
          semantics.dispose();
        }
      },
    );
  }
}
