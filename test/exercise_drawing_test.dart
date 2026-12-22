// Exercise drawings: every row of the table is a real exercise with its files,
// the loop stops when it should, and an exercise without a drawing says so with
// its pictogram.

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/exercise_drawing.dart';
import 'package:openstrap_edge/ui2/activity/exercise_drawings.dart';
import 'package:openstrap_edge/ui2/activity/exercise_icon.dart';
import 'package:openstrap_edge/ui2/activity/exercise_picker.dart';
import 'package:openstrap_edge/ui2/activity/strength_progress.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

import '../tool/update_exercise_drawings.dart' show slimPath;

/// Lunges with a barbell: the artwork only has dumbbells.
const _undrawn = 'wger:04e7d7e4-f8d2-406d-97df-3df3bceec22c';

/// Fails to load the assets whose name contains [missing].
class _Bundle extends CachingAssetBundle {
  _Bundle(this.missing, this.after);
  final String missing;
  final Duration after;

  @override
  Future<ByteData> load(String key) => key.contains(missing)
      ? Future.delayed(
          after, () => throw FlutterError('Unable to load asset: $key'))
      : rootBundle.load(key);
}

Widget _app(Widget home, {bool still = false}) => MaterialApp(
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (c, child) => MediaQuery(
        data: MediaQuery.of(c).copyWith(disableAnimations: still),
        child: child!,
      ),
      home: home,
    );

Widget _drawing(String key) => Scaffold(
      body: ExerciseDrawing(key, color: Colors.black, size: 100),
    );

/// flutter_svg calls the errorBuilder, and its cache also leaves the same error
/// unhandled. The drawing is built inside a zone that takes that second copy.
///
/// The wait is real time and long enough for a flip.
Future<void> _pumpMissing(WidgetTester t, String missing, String key,
    {Duration after = Duration.zero}) async {
  final on = ValueNotifier(false);
  addTearDown(on.dispose);
  await t.pumpWidget(DefaultAssetBundle(
    bundle: _Bundle(missing, after),
    child: _app(
      ValueListenableBuilder(
        valueListenable: on,
        builder: (_, on, _) => on ? _drawing(key) : const SizedBox(),
      ),
    ),
  ));
  final leaked = <Object>[];
  await t.runAsync(() async {
    runZonedGuarded(() {
      on.value = true;
      t.binding.buildOwner!.buildScope(t.binding.rootElement!);
    }, (e, _) => leaked.add(e));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await t.pump(); // the error reaches the screen before the first flip
    await Future<void>.delayed(kExerciseDrawingPose);
    await t.pump();
    await Future<void>.delayed(after);
  });
  expect(leaked, everyElement(predicate((e) => '$e'.contains(missing))));
  await t.pump();
}

/// The asset on screen; the other pose of a loop is offstage.
String _shown(WidgetTester t) =>
    (t.widget<SvgPicture>(find.byType(SvgPicture)).bytesLoader
            as SvgAssetLoader)
        .assetName;

Finder _icon(String key) => find.byWidgetPredicate(
    (w) => w is ExerciseIcon && w.exerciseKey == key);

Future<void> _openPicker(WidgetTester t) async {
  await t.pumpWidget(_app(Scaffold(
    body: Builder(
      builder: (c) => TextButton(
        onPressed: () => showExercisePicker(c, mode: ExercisePickMode.choose),
        child: const Text('open'),
      ),
    ),
  )));
  await t.tap(find.text('open'));
  await t.pumpAndSettle();
}

void main() {
  test('every row is an exercise in the catalogue', () {
    expect(exerciseDrawings.keys.where((k) => exerciseByKey(k) == null),
        isEmpty);
  });

  test('the table and the shipped files are the same set', () {
    final wanted = {
      for (final slug in exerciseDrawings.values)
        for (final f in exerciseDrawingFrames(slug))
          exerciseDrawingAsset(slug, f),
    };
    final shipped = {
      for (final f in Directory(exerciseDrawingDir).listSync())
        f.path.replaceAll(r'\', '/'),
    };
    expect(shipped, wanted);
  });

  test('every shipped file loads as an SVG', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    for (final f in Directory(exerciseDrawingDir).listSync()) {
      final asset = f.path.replaceAll(r'\', '/');
      final info = await vg.loadPicture(SvgAssetLoader(asset), null);
      expect(info.size.width, info.size.height, reason: asset);
      info.picture.dispose();
    }
  });

  test('slimming rounds each point in place, so the error does not add up',
      () {
    // 0.04 on its own rounds to nothing; ten of them are 0.4.
    final p = slimPath('M10 10${'l.04 0' * 10}V20z');
    expect(p.d, startsWith('m10 10'));
    expect(p.bounds.right, closeTo(10.4, 1e-9));
    final xs = RegExp(r'[-\d.]+ [-\d.]+').allMatches(
        p.d.substring(6).split('v').first.replaceFirst('l', ''));
    final moved = xs.fold(
        0.0, (n, m) => n + double.parse(m[0]!.split(' ').first));
    expect(moved, closeTo(.4, 1e-9));
  });

  test('slimming reads what an SVG writer may leave out', () {
    // Arc flags with nothing after them, numbers split by a dot or a sign,
    // lines implied after a move, and a move relative to a closed subpath.
    expect(slimPath('M1 1a2 2 0 013.5.5').d, 'm1 1a2 2 0 0 1 3.5 .5');
    expect(slimPath('m1.5.5 2-3zm1 1h2').d, 'm1.5 .5 2-3zm1 1h2');
    expect(() => slimPath('M1 1 L2'), throwsFormatException);
  });

  testWidgets('the two poses take turns', (t) async {
    await t.pumpWidget(_app(_drawing('bench_press')));
    expect(_shown(t), endsWith('bench-press-1.svg'));
    await t.pump(kExerciseDrawingPose);
    expect(_shown(t), endsWith('bench-press-3.svg'));
    await t.pump(kExerciseDrawingPose);
    expect(_shown(t), endsWith('bench-press-1.svg'));
    // Gone from the tree with a pose pending: the test binding fails on a
    // timer that outlives it.
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('reduced motion shows one still pose', (t) async {
    await t.pumpWidget(_app(_drawing('bench_press'), still: true));
    await t.pump(kExerciseDrawingPose * 3);
    expect(_shown(t), endsWith('bench-press-1.svg'));
    expect(t.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('a hold is still', (t) async {
    await t.pumpWidget(_app(_drawing('plank')));
    await t.pump(kExerciseDrawingPose);
    expect(_shown(t), endsWith('plank-1.svg'));
  });

  testWidgets('a covered page stops looping, and starts again', (t) async {
    await t.pumpWidget(_app(_drawing('bench_press')));
    final nav = t.state<NavigatorState>(find.byType(Navigator));
    nav.push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
    await t.pumpAndSettle();
    // The still pose is all that is left of it.
    expect(find.byType(ExerciseDrawing, skipOffstage: false), findsOneWidget);
    expect(find.byType(IndexedStack, skipOffstage: false), findsNothing);
    nav.pop();
    await t.pumpAndSettle();
    final before = _shown(t);
    await t.pump(kExerciseDrawingPose);
    expect(_shown(t), isNot(before));
  });

  testWidgets('another exercise in the same place starts over', (t) async {
    await t.pumpWidget(_app(_drawing('bench_press')));
    final old = t.element(find.byType(SvgPicture));
    await t.pump(kExerciseDrawingPose);
    await t.pumpWidget(_app(_drawing('deadlift')));
    expect(_shown(t), endsWith('deadlift-1.svg'));
    // The picture is new too, not the last one waiting to be replaced.
    expect(t.element(find.byType(SvgPicture)), isNot(same(old)));
    await t.pumpWidget(_app(_drawing(_undrawn)));
    expect(find.byType(SvgPicture), findsNothing);
    expect(_icon(_undrawn), findsOneWidget);
  });

  testWidgets('no drawing keeps the pictogram', (t) async {
    await t.pumpWidget(_app(_drawing(_undrawn)));
    expect(find.byType(SvgPicture), findsNothing);
    expect(_icon(_undrawn), findsOneWidget);
  });

  testWidgets('a drawing that does not load gives the pictogram', (t) async {
    await _pumpMissing(t, 'front-squat-1', 'front_squat');
    expect(_icon('front_squat'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('a second pose that does not load leaves the first', (t) async {
    await _pumpMissing(t, 'leg-press-3', 'leg_press');
    expect(_icon('leg_press'), findsNothing);
    expect(_shown(t), endsWith('leg-press-1.svg'));
    expect(t.takeException(), isNull);
  });

  testWidgets('a second pose that fails while it is up gives way to the first',
      (t) async {
    await _pumpMissing(t, 'hip-thrust-3', 'hip_thrust',
        after: kExerciseDrawingPose * 1.5);
    expect(_icon('hip_thrust'), findsNothing);
    expect(
        (t.widgetList<SvgPicture>(find.byType(SvgPicture)).last.bytesLoader
                as SvgAssetLoader)
            .assetName,
        endsWith('hip-thrust-1.svg'));
    expect(t.takeException(), isNull);
  });

  testWidgets('the picker draws each exercise and credits the artwork',
      (t) async {
    t.view.physicalSize = const Size(1170, 6000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await _openPicker(t);
    expect(find.byType(ExerciseDrawing), findsNWidgets(coreExerciseCount));
    expect(find.byType(SvgPicture), findsNWidgets(coreExerciseCount));
    expect(find.text('Exercise drawings from Workout Guide'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'Barbell Lunges Standing');
    await t.pumpAndSettle();
    expect(find.byType(SvgPicture), findsNothing);
    expect(find.byType(ExerciseIcon), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('the picker fits a small phone with the keyboard up and large text',
      (t) async {
    t.view.physicalSize = const Size(360, 640);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearAllTestValues);
    await _openPicker(t);
    t.view.viewInsets = const FakeViewPadding(bottom: 300);
    await t.pumpAndSettle();
    expect(find.text('Exercise drawings from Workout Guide'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('the page of an exercise opens with its drawing', (t) async {
    await t.pumpWidget(_app(ExerciseProgressScreen(
      'bench_press',
      loader: ({exerciseKey}) async => [
        {
          'session_id': 's',
          'exercise_key': 'bench_press',
          'reps': 5,
          'load_kg': 60.0,
          'session_ts': 1764000000,
        },
      ],
    )));
    await t.pump();
    await t.pump();
    expect(_shown(t), endsWith('bench-press-1.svg'));
    expect(t.takeException(), isNull);
  });
}
