// The rest between strength sets: chosen per exercise, kept for next time, and
// still counting after the live screen is minimised and reopened.

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/live.dart';
import 'package:openstrap_edge/ui2/activity/rest_time.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/bundled_fonts.dart';

Widget _frame(Widget child, {double textScale = 1, Locale? locale}) =>
    MaterialApp(
      locale: locale,
      debugShowCheckedModeBanner: false,
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (c, w) => MediaQuery(
        data: MediaQuery.of(c)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: w!,
      ),
      home: child,
    );

Future<void> _prefs([Map<String, Object> values = const {}]) async {
  SharedPreferences.setMockInitialValues(values);
  await Prefs.ensureLoaded();
  await Prefs.reload();
}

Future<void> _open(WidgetTester tester,
    {List<String> plan = const ['bench_press'], double textScale = 1,
    double width = 390,
    Locale? locale}) async {
  tester.view.physicalSize = Size(width * 3, 2400 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  addTearDown(LiveDraft.clear);
  final a = activityByName('weight_training')!;
  LiveDraft.begin(a);
  LiveDraft.current!.put('exercise_plan', plan);
  await tester.pumpWidget(
      _frame(LiveStrength(a), textScale: textScale, locale: locale));
  await tester.pumpAndSettle();
}

/// Minimise (the route goes, the draft stays), wait, open it again.
Future<void> _reopenAfter(WidgetTester tester, Duration away) async {
  await tester.pumpWidget(_frame(const SizedBox()));
  await tester.pump(away);
  LiveDraft.debugForget();
  await tester
      .pumpWidget(_frame(LiveStrength(activityByName('weight_training')!)));
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadFonts);
  setUp(_prefs);

  testWidgets('a minimised session keeps its rest countdown', (tester) async {
    await _open(tester);
    await tester.tap(find.text('Log set'));
    await tester.pump();
    expect(find.text('01:30'), findsOneWidget);

    await _reopenAfter(tester, const Duration(seconds: 20));
    expect(find.text('01:10'), findsOneWidget);
    expect(find.text('Skip rest'), findsOneWidget);

    await tester.pump(const Duration(seconds: 70));
    await tester.pump();
    expect(find.text('Log set'), findsOneWidget);
  });

  testWidgets('a rest that ran out while minimised is over', (tester) async {
    await _open(tester);
    await tester.tap(find.text('Log set'));
    await tester.pump();
    await _reopenAfter(tester, const Duration(minutes: 5));
    expect(find.text('Log set'), findsOneWidget);
    expect(find.text('Skip rest'), findsNothing);
  });

  testWidgets('a saved rest that makes no sense is ignored', (tester) async {
    for (final junk in [
      'x',
      [1],
      ['a', 90],
      [1, 0],
      [9000000000000000000, -5],
    ]) {
      await _open(tester);
      LiveDraft.current!.put('rest', junk);
      await _reopenAfter(tester, Duration.zero);
      expect(tester.takeException(), isNull, reason: '$junk');
      expect(find.text('Log set'), findsOneWidget, reason: '$junk');
    }
  });

  testWidgets('a finished rest is dropped from the draft on reopening',
      (tester) async {
    await _open(tester);
    await tester.tap(find.text('Log set'));
    await tester.pump();
    expect(LiveDraft.current!.data['rest'], isNotNull);
    await _reopenAfter(tester, const Duration(minutes: 5));
    expect(LiveDraft.current!.data['rest'], isNull);
  });

  group('the phone clock', () {
    /// Runs [body] on a clock it can push forward or back.
    Future<void> shifted(
        Future<void> Function(void Function(Duration) shift) body) {
      final real = clock;
      var by = Duration.zero;
      return withClock(
          Clock(() => real.now().add(by)), () => body((d) => by += d));
    }

    List<Object?> haptics(WidgetTester tester) {
      final calls = <Object?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate') calls.add(call.arguments);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      return calls;
    }

    testWidgets('set back mid-rest does not stretch it', (tester) async {
      await shifted((shift) async {
        await _open(tester);
        await tester.tap(find.text('Log set'));
        for (var i = 0; i < 60; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(find.text('00:30'), findsOneWidget);
        shift(const Duration(hours: -1));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(find.text('00:20'), findsOneWidget);
      });
    });

    testWidgets('a rest that ends on screen gives its cue', (tester) async {
      await shifted((shift) async {
        await _open(tester);
        await tester.tap(find.text('Log set'));
        await tester.pump();
        final calls = haptics(tester);
        for (var i = 0; i < 90; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(find.text('Log set'), findsOneWidget);
        expect(calls, hasLength(1));
      });
    });

    testWidgets('a rest that ended while suspended gives none',
        (tester) async {
      await shifted((shift) async {
        await _open(tester);
        await tester.tap(find.text('Log set'));
        await tester.pump();
        final calls = haptics(tester);
        // Suspended: the clock moves on, the timer does not.
        shift(const Duration(minutes: 5));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        expect(find.text('Log set'), findsOneWidget);
        expect(calls, isEmpty);
      });
    });
  });

  testWidgets('a skipped rest does not come back', (tester) async {
    await _open(tester);
    await tester.tap(find.text('Log set'));
    await tester.pump();
    await tester.tap(find.text('Skip rest'));
    await tester.pump();
    await _reopenAfter(tester, const Duration(seconds: 5));
    expect(find.text('Log set'), findsOneWidget);
  });

  testWidgets('each exercise keeps its own rest, in the next session too',
      (tester) async {
    await _open(tester, plan: ['bench_press', 'squat']);
    expect(find.text('01:30'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Rest up'));
    await tester.tap(find.bySemanticsLabel('Rest up'));
    await tester.pump();
    // Two taps in one frame are two steps, not one.
    expect(find.text('02:00'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Next exercise'));
    await tester.pump();
    expect(find.text('01:30'), findsOneWidget);

    LiveDraft.clear();
    await tester.pumpWidget(_frame(const SizedBox()));
    await _open(tester);
    expect(find.text('02:00'), findsOneWidget);
    await tester.tap(find.text('Log set'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('01:59'), findsOneWidget);
  });

  testWidgets('+30s stretches this rest only, and the ring stays within a turn',
      (tester) async {
    await _open(tester);
    await tester.tap(find.text('Log set'));
    await tester.pump();
    await tester.tap(find.text('+30s'));
    await tester.pump();
    expect(find.text('02:00'), findsOneWidget);
    final rings = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((w) => w.painter)
        .whereType<Ring>();
    expect(rings, isNotEmpty);
    expect(rings.every((r) => r.v <= 1), isTrue);
    expect(restSecFor('bench_press'), kDefaultRestSec);
  });

  for (final code in ['en', 'it', 'de', 'ru']) {
    testWidgets('the row fits a small phone at 200% text ($code)',
        (tester) async {
      await _open(tester,
          textScale: 2, width: 320, locale: Locale(code));
      // The links under the weight already overflow at this size; this holds
      // the rest row alone.
      tester.takeException();
      final value = find.text('01:30');
      expect(value, findsOneWidget);
      final row = find.ancestor(of: value, matching: find.byType(Wrap)).first;
      final screen = Offset.zero & const Size(320, 2400);
      for (final part in [
        find.byType(Text),
        find.byType(Pressable),
      ]) {
        for (final e
            in find.descendant(of: row, matching: part).evaluate()) {
          final r = tester.getRect(find.byWidget(e.widget));
          expect(screen.contains(r.topLeft) && screen.contains(r.bottomRight),
              isTrue, reason: '$r');
        }
      }
    });
  }

  test('stays between 15 seconds and 10 minutes', () {
    saveRestSec('a', 0);
    expect(restSecFor('a'), kMinRestSec);
    saveRestSec('a', 9999);
    expect(restSecFor('a'), kMaxRestSec);
  });

  test('junk falls back to the default', () async {
    for (final raw in ['', 'x', '[]', '{"a":"b"}', '{"a":null}']) {
      await _prefs({Prefs.restByExercise: raw});
      expect(restSecFor('a'), kDefaultRestSec, reason: raw);
    }
  });
}
