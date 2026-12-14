import 'package:flutter/material.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import '../support/loading_tabs_repo.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'parity_fixture.dart';

void main() {
  // why: a single opacity fade cannot produce a spatial top-to-bottom reveal.
  // catches: M-405 replace-spatial-reveal-with-global-opacity
  // reaches: same ready red section sampled at independent rendered y positions halfway through reveal.
  testWidgets(
    'real reveal advances down the section independently of guide ink',
    (t) async {
      final image = await solidImage(t, Colors.red);
      addTearDown(image.dispose);
      Widget page(bool pending, {bool reduced = false}) => parityHost(
        paintRegion(
          RawImage(image: image, width: 120, height: 50, fit: BoxFit.fill),
          pending: pending,
        ),
        reduced: reduced,
      );
      await t.pumpWidget(page(false));
      final settled = await rgba(t);
      expect(pixel(settled, 12, 5), [244, 67, 54]);
      expect(pixel(settled, 12, 45), [244, 67, 54]);
      await t.pumpWidget(page(true));
      await t.pump(const Duration(milliseconds: 100));
      expect(pixel(await rgba(t), 12, 5)[0], inInclusiveRange(34, 44));
      await t.pumpWidget(page(false));
      // Initial ink holds 200ms, exits over 250ms, then reveals over 250ms.
      await t.pump(const Duration(milliseconds: 100));
      await t.pump(const Duration(milliseconds: 250));
      expect(pixel(await rgba(t), 12, 5), [11, 16, 23]);
      await t.pump(const Duration(milliseconds: 125));
      final middle = await rgba(t);
      await t.pump(const Duration(milliseconds: 125));
      expect(pixel(await rgba(t), 12, 45), [244, 67, 54]);
      await t.pumpWidget(page(true, reduced: true));
      await t.pumpWidget(page(false, reduced: true));
      await t.pump(const Duration(milliseconds: 200));
      final direct = await rgba(t);
      expect(pixel(direct, 12, 45), [244, 67, 54]);
      await t.pumpWidget(const SizedBox());
      // Independent positions, literal end controls above. At halfway, upper
      // content must be more revealed than lower content; alpha-only is equal.
      expect(pixel(middle, 12, 5)[0], greaterThan(pixel(middle, 12, 45)[0]));
    },
  );

  // why: nested presentation must announce one genuine completion, never background work.
  // catches: M-406 anonymous-pending-or-duplicate-user-completion
  // reaches: named pending semantics precede one completed user action and a background cycle.
  testWidgets('named loading and one polite user completion survive nesting', (
    t,
  ) async {
    final semantics = t.ensureSemantics();
    try {
      final screenObservations = await realActionSemantics(t);
      Widget page(bool pending, bool user) => parityHost(
        PendingContent(
          pending: pending,
          pendingLabel: 'Sleep',
          userInitiated: user,
          query: 'night-A',
          child: PendingContent(
            pending: pending,
            pendingLabel: 'Sleep',
            userInitiated: user,
            query: 'night-A',
            child: const Text('7h 17m'),
          ),
        ),
      );
      await t.pumpWidget(page(false, false));
      expect(find.bySemanticsLabel('7h 17m'), findsOneWidget);
      await t.pumpWidget(page(true, true));
      final named = find.bySemanticsLabel('Loading, Sleep').evaluate().length;
      await t.pumpWidget(page(false, true));
      await t.pump(const Duration(milliseconds: 200));
      await t.pump(const Duration(milliseconds: 250));
      final completions = find.bySemanticsLabel('Loaded, Sleep');
      final completionCount = completions.evaluate().length;
      final polite = completions
          .evaluate()
          .map(
            (e) => t
                .getSemantics(find.byElementPredicate((x) => identical(x, e)))
                .getSemanticsData()
                .flagsCollection
                .isLiveRegion,
          )
          .toList();
      await t.pump();
      final repeated = find.bySemanticsLabel('Loaded, Sleep').evaluate().length;
      await t.pumpWidget(page(true, false));
      await t.pumpWidget(page(false, false));
      await t.pump(const Duration(milliseconds: 200));
      await t.pump(const Duration(milliseconds: 250));
      await t.pump(const Duration(milliseconds: 250));
      expect(find.bySemanticsLabel('Loaded, Sleep'), findsNothing);
      expect(find.bySemanticsLabel('7h 17m'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      expect(named, 1);
      expect(completionCount, 1);
      expect(polite, [true]);
      expect(repeated, 0);
      expect(
        screenObservations,
        everyElement({
          'pending': true,
          'completed': 1,
          'polite': true,
          'background': 0,
          'error': 0,
          'obsolete': 0,
          'current': 2,
          'noop': 0,
          'afterNoop': 0,
        }),
      );
    } finally {
      semantics.dispose();
    }
  });
}

// Capture native semantic frames, rather than requiring an announcement transport.
Future<List<Map<String, Object>>> realActionSemantics(WidgetTester t) async {
  final observed = <Map<String, Object>>[];
  for (final sleep in [false, true]) {
    for (final german in [false, true]) {
      final repo = LoadingTabsRepo();
      final app = await mountLoadingTab(
        t,
        repo,
        sleep
            ? SleepDetail(embedded: true, day: loadingYesterday)
            : const HomeScreen(hour: 9),
        locale: Locale(german ? 'de' : 'en'),
      );
      final coreKey = sleep ? 'sleep:$loadingOlder' : 'home:$loadingYesterday';
      final gate = repo.hold(coreKey);
      await t.tap(
        find.bySemanticsLabel(german ? 'Vorheriger Tag' : 'Previous day'),
      );
      await t.pump();
      final pendingPattern = RegExp(
        german ? '^Wird geladen, .+' : '^Loading, .+',
      );
      final loadedPattern = RegExp(german ? '^Geladen, .+' : '^Loaded, .+');
      final named = find.bySemanticsLabel(pendingPattern).evaluate().isNotEmpty;
      expect(repo.reads, contains(coreKey));
      gate.complete(
        sleep ? repo.night(281) : {'readiness': 41, 'resting_hr': 59},
      );
      var completed = 0;
      var polite = false;
      for (var frame = 0; frame < 15; frame++) {
        await t.pump(const Duration(milliseconds: 20));
        final labels = find.bySemanticsLabel(loadedPattern);
        completed += labels.evaluate().length;
        for (final e in labels.evaluate()) {
          polite =
              polite ||
              t
                  .getSemantics(find.byElementPredicate((x) => identical(x, e)))
                  .getSemanticsData()
                  .flagsCollection
                  .isLiveRegion;
        }
      }
      final refresh = repo.hold(coreKey);
      app.bumpInsights();
      await loadingFrames(t);
      expect(refresh.isCompleted, false);
      refresh.complete(
        sleep ? repo.night(302) : {'readiness': 48, 'resting_hr': 57},
      );
      var background = 0;
      for (var i = 0; i < 15; i++) {
        await t.pump(const Duration(milliseconds: 20));
        background += find.bySemanticsLabel(loadedPattern).evaluate().length;
      }
      // Replacing a user-owned A with user-owned B must retire only A's intent.
      // Complete old success AND old failure before B, so an announcement made
      // ahead of the owner's token guard cannot hide behind B's completion.
      Future<int> announcements() async {
        var count = 0;
        for (var i = 0; i < 15; i++) {
          await t.pump(const Duration(milliseconds: 20));
          count += find.bySemanticsLabel(loadedPattern).evaluate().length;
        }
        return count;
      }

      var obsolete = 0, current = 0;
      final currentKey = sleep ? 'sleep:$loadingYesterday' : 'today';
      for (final oldFailure in [false, true]) {
        final beforeA = repo.reads.where((key) => key == currentKey).length;
        final a = repo.hold(currentKey);
        await t.tap(
          find.bySemanticsLabel(german ? 'Nächster Tag' : 'Next day'),
        );
        await loadingFrames(t);
        expect(a.isCompleted, false);
        expect(
          repo.reads.where((key) => key == currentKey).length,
          beforeA + 1,
        );
        expect(repo.gates[currentKey], isEmpty);
        final beforeB = repo.reads.where((key) => key == coreKey).length;
        final b = repo.hold(coreKey);
        await t.tap(
          find.bySemanticsLabel(german ? 'Vorheriger Tag' : 'Previous day'),
        );
        await loadingFrames(t);
        expect(b.isCompleted, false);
        expect(repo.reads.where((key) => key == coreKey).length, beforeB + 1);
        expect(repo.gates[coreKey], isEmpty);
        if (oldFailure) {
          a.completeError(StateError('obsolete user A'));
        } else {
          a.complete(sleep ? repo.night(437) : repo.today(86));
        }
        obsolete += await announcements();
        b.complete(
          sleep ? repo.night(281) : {'readiness': 41, 'resting_hr': 59},
        );
        current += await announcements();
        expect(find.text(sleep ? '4h 41m' : '41'), findsOneWidget);
      }
      // The shipped chooser guards both null cancellation and selected-day OK.
      // Neither may manufacture a read or leave intent for a later revision.
      var noop = 0, afterNoop = 0;
      for (final cancel in [true, false]) {
        final readsBefore = repo.reads.length;
        await t.tap(
          find.bySemanticsLabel(
            RegExp(german ? '^Tag auswählen\\.' : '^Choose a day\\.'),
          ),
        );
        await t.pumpAndSettle();
        expect(find.byType(DatePickerDialog), findsOneWidget);
        final dialog = t.element(find.byType(DatePickerDialog));
        final material = MaterialLocalizations.of(dialog);
        await t.tap(
          find.text(
            cancel ? material.cancelButtonLabel : material.okButtonLabel,
          ),
        );
        await t.pumpAndSettle();
        expect(repo.reads.length, readsBefore);
        noop += await announcements();
        final backgroundGate = repo.hold(coreKey);
        app.bumpInsights();
        await loadingFrames(t);
        expect(backgroundGate.isCompleted, false);
        backgroundGate.complete(
          sleep ? repo.night(281) : {'readiness': 41, 'resting_hr': 59},
        );
        afterNoop += await announcements();
      }
      final failure = repo.hold(sleep ? 'sleep:$loadingYesterday' : 'today');
      await t.tap(find.bySemanticsLabel(german ? 'Nächster Tag' : 'Next day'));
      await loadingFrames(t);
      failure.completeError(StateError('requested read failed'));
      var errors = 0;
      for (var i = 0; i < 15; i++) {
        await t.pump(const Duration(milliseconds: 20));
        errors += find.bySemanticsLabel(loadedPattern).evaluate().length;
      }
      observed.add({
        'pending': named,
        'completed': completed,
        'polite': polite,
        'background': background,
        'error': errors,
        'obsolete': obsolete,
        'current': current,
        'noop': noop,
        'afterNoop': afterNoop,
      });
      await t.pumpWidget(const SizedBox());
    }
  }
  return observed;
}
