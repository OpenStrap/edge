import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Hands back [path] as the picked file.
class _Picker extends FilePicker {
  String? path;
  bool fails = false;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    if (fails) throw StateError('picker unavailable');
    return FilePickerResult(
        [PlatformFile(name: path!.split('/').last, path: path, size: 0)]);
  }
}

/// A 1×1 PNG.
final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==');

/// The same PNG cut off after its header (signature + IHDR): its size reads,
/// its pixels don't.
final _headerOnly = _png.sublist(0, 33);

/// Real async work (file IO, the engine's decode) only advances outside the
/// test's fake clock, one step per round.
Future<void> _settleIo(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
  }
  await t.pumpAndSettle();
}

Future<AppState> _openSheet(WidgetTester t, {AppState? with_}) async {
  t.view.physicalSize = const Size(1170, 2532);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  final app = with_ ?? AppState.forTesting();
  addTearDown(app.dispose);
  await t.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<ThemeController>(
          create: (_) =>
              ThemeController.seed(AppThemeChoice.light, Brightness.light),
        ),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const Scaffold(body: Center(child: ProfilePhotoPicker())),
      ),
    ),
  );
  await t.tap(find.byType(ProfilePhotoPicker));
  await t.pumpAndSettle();
  return app;
}

/// Tap Add a photo and let the file read and decode finish.
Future<void> _pick(WidgetTester t) async {
  await t.tap(find.text('Add a photo').last);
  await _settleIo(t);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
  });

  testWidgets(
      'the photo sheet uses the shared photo rows, one Save, and a close',
      (t) async {
    t.view.physicalSize = const Size(1170, 2532);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await t.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: app),
          ChangeNotifierProvider<ThemeController>(
            create: (_) =>
                ThemeController.seed(AppThemeChoice.light, Brightness.light),
          ),
        ],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(body: Center(child: ProfilePhotoPicker())),
        ),
      ),
    );
    await t.tap(find.byType(ProfilePhotoPicker));
    await t.pumpAndSettle();

    // No photo yet: the Share screen's add row, no remove row, no drag hint.
    expect(find.text('Edit photo'), findsOneWidget);
    expect(find.text('Add a photo'), findsWidgets);
    expect(find.text('From this phone. Nothing is uploaded'), findsNothing);
    expect(find.text('Remove the photo'), findsNothing);
    expect(find.text('Drag to move, pinch or spread to zoom'), findsNothing);
    // One BigButton — Save — instead of the old stack of three.
    expect(find.byType(BigButton), findsOneWidget);
    expect(find.widgetWithText(BigButton, 'Save'), findsOneWidget);

    // Drag-to-dismiss is off for the photo's sake, so the ✕ is the way out.
    await t.tap(find.byIcon(LucideIcons.x));
    await t.pumpAndSettle();
    expect(find.text('Edit photo'), findsNothing);
  });

  testWidgets('a file that will not decode is refused, not staged for Save',
      (t) async {
    final dir = await t.runAsync(
        () => Directory.systemTemp.createTemp('profile-photo-sheet-'));
    addTearDown(() => dir!.delete(recursive: true));
    // No platform picker under test to put back afterwards.
    final picker = _Picker();
    FilePicker.platform = picker;
    await _openSheet(t);

    picker.path = '${dir!.path}/broken.jpg';
    await t.runAsync(
        () => File(picker.path!).writeAsBytes(utf8.encode('not an image')));
    await _pick(t);
    expect(find.text("Couldn't use that photo. Try another one."),
        findsOneWidget);
    // Still nothing chosen: no Change or Remove, no drag hint.
    expect(find.text('Change photo'), findsNothing);
    expect(find.text('Remove the photo'), findsNothing);

    // Too big to read into memory: refused before it is opened.
    picker.path = '${dir.path}/huge.jpg';
    await t.runAsync(() async {
      final f = await File(picker.path!).open(mode: FileMode.write);
      await f.truncate(kMaxProfilePhotoBytes + 1);
      await f.close();
    });
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
    await _pick(t);
    await _settleIo(t);
    expect(find.text("Couldn't use that photo. Try another one."),
        findsOneWidget);
    expect(find.text('Change photo'), findsNothing);

    // A readable header over pixels that don't decode is refused too.
    picker.path = '${dir.path}/cut.png';
    await t.runAsync(() => File(picker.path!).writeAsBytes(_headerOnly));
    await t.pump(const Duration(seconds: 10)); // the first snackbar goes
    await t.pumpAndSettle();
    await _pick(t);
    expect(find.text("Couldn't use that photo. Try another one."),
        findsOneWidget);
    expect(find.text('Change photo'), findsNothing);

    // A real image is taken.
    picker.path = '${dir.path}/ok.png';
    await t.runAsync(() => File(picker.path!).writeAsBytes(_png));
    await _pick(t);
    expect(find.text('Change photo'), findsOneWidget);
    expect(find.text('Remove the photo'), findsOneWidget);
  });

  testWidgets('a picker that fails says so, not "try another photo"',
      (t) async {
    final picker = _Picker()..fails = true;
    FilePicker.platform = picker;
    await _openSheet(t);
    await _pick(t);
    // Inside the sheet: under it, nobody would see it.
    expect(
        find.descendant(
            of: find.byType(SingleChildScrollView),
            matching: find.text("Couldn't open the photo picker. Try again.")),
        findsOneWidget);
    expect(find.text("Couldn't use that photo. Try another one."),
        findsNothing);
  });

  testWidgets('Save during a pending pick does not close without the photo',
      (t) async {
    final dir = await t.runAsync(
        () => Directory.systemTemp.createTemp('profile-photo-sheet-'));
    addTearDown(() => dir!.delete(recursive: true));
    final picker = _Picker()..path = '${dir!.path}/ok.png';
    FilePicker.platform = picker;
    await _openSheet(t);
    await t.runAsync(() => File(picker.path!).writeAsBytes(_png));

    await t.tap(find.text('Add a photo').last);
    await t.pump(); // the picker has answered; the decode has not finished
    await t.tap(find.text('Save'));
    await t.pump();
    expect(find.text('Save'), findsOneWidget, reason: 'sheet still open');

    await _settleIo(t);
    expect(find.text('Change photo'), findsOneWidget);
  });

  testWidgets('a second pick failing does not release Save for the first',
      (t) async {
    final dir = await t.runAsync(
        () => Directory.systemTemp.createTemp('profile-photo-sheet-'));
    addTearDown(() => dir!.delete(recursive: true));
    final picker = _Picker()..path = '${dir!.path}/ok.png';
    FilePicker.platform = picker;
    await _openSheet(t);
    await t.runAsync(() => File(picker.path!).writeAsBytes(_png));

    await t.tap(find.text('Add a photo').last);
    await t.pump(); // photo A is being checked
    picker.fails = true;
    await t.tap(find.text('Add a photo').last, warnIfMissed: false);
    await t.pump();
    await t.tap(find.text('Save'));
    await t.pump();
    expect(find.text('Save'), findsOneWidget, reason: 'sheet still open');

    picker.fails = false;
    await _settleIo(t);
    expect(find.text('Change photo'), findsOneWidget);
  });

  testWidgets('a framing-only save is refused once another photo is stored',
      (t) async {
    final dir = await t.runAsync(
        () => Directory.systemTemp.createTemp('profile-photo-sheet-'));
    addTearDown(() => dir!.delete(recursive: true));
    final a = '${dir!.path}/profile_photo_1.png';
    await t.runAsync(() => File(a).writeAsBytes(_png));
    final app = AppState.forTesting()
      ..user = {'name': 'Ada', 'photo': 'profile_photo_1.png'}
      ..profilePhotoPath = a;
    await _openSheet(t, with_: app);
    await _settleIo(t);

    await t.drag(find.byType(Panner), const Offset(12, 0));
    await t.pump();
    // Another save lands photo B while this sheet still frames A.
    app.profilePhotoPath = '${dir.path}/profile_photo_2.png';
    await t.tap(find.text('Save'));
    await _settleIo(t);

    expect(app.user?['photo_align'], isNull,
        reason: "A's framing must not be written onto B");
    expect(find.text("Couldn't save the photo. Try again."), findsOneWidget);
  });

  testWidgets('a failed save says to try again, not to pick another photo',
      (t) async {
    final dir = await t.runAsync(
        () => Directory.systemTemp.createTemp('profile-photo-sheet-'));
    addTearDown(() => dir!.delete(recursive: true));
    final picker = _Picker();
    FilePicker.platform = picker;
    await _openSheet(t);
    picker.path = '${dir!.path}/ok.png';
    await t.runAsync(() => File(picker.path!).writeAsBytes(_png));
    await _pick(t);

    // No documents directory under test: the copy, so the save, fails.
    await t.tap(find.widgetWithText(BigButton, 'Save'));
    await _settleIo(t);
    expect(find.text("Couldn't save the photo. Try again."), findsOneWidget);
    expect(find.text("Couldn't use that photo. Try another one."),
        findsNothing);
    // Still open, the pick kept, for another go.
    expect(find.text('Change photo'), findsOneWidget);
  });

  testWidgets('Remove during a pending pick wins: the late decode is dropped',
      (t) async {
    final dir = await t.runAsync(
        () => Directory.systemTemp.createTemp('profile-photo-sheet-'));
    addTearDown(() => dir!.delete(recursive: true));
    final picker = _Picker();
    FilePicker.platform = picker;
    await _openSheet(t);
    picker.path = '${dir!.path}/ok.png';
    await t.runAsync(() => File(picker.path!).writeAsBytes(_png));
    await _pick(t);
    expect(find.text('Remove the photo'), findsOneWidget);

    // Pick again, and Remove while that file is still being read: the real
    // IO only advances in runAsync, so the decode is pending here.
    picker.path = '${dir.path}/ok2.png';
    await t.runAsync(() => File(picker.path!).writeAsBytes(_png));
    await t.tap(find.text('Change photo').last);
    await t.pump();
    await t.tap(find.text('Remove the photo').last);
    await t.pump();
    await _settleIo(t);

    expect(find.text('Change photo'), findsNothing);
    expect(find.text('Remove the photo'), findsNothing);
    expect(find.text('Add a photo'), findsWidgets);
  });

  testWidgets('a photo that fails to load falls back to the initial unzoomed',
      (t) async {
    final app = AppState.forTesting()
      ..user = {'name': 'Ada', 'photo_zoom': 4.0, 'photo_align': [1.0, 1.0]}
      ..profilePhotoPath = '/nonexistent/profile_photo_1.jpg';
    addTearDown(app.dispose);
    await t.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(body: Center(child: AvatarCircle(size: 88))),
        ),
      ),
    );
    await _settleIo(t);
    expect(find.text('A'), findsOneWidget);
    // Not inside the photo's zoom: the glyph is drawn at its own size.
    expect(
        find.ancestor(of: find.text('A'), matching: find.byType(Transform)),
        findsNothing);
    expect(t.getSize(find.text('A')).height, lessThan(88));
  });

  testWidgets(
      'a zoomed square photo pans on both axes through screen-reader actions',
      (t) async {
    final sem = t.ensureSemantics();
    final dir = await t.runAsync(
        () => Directory.systemTemp.createTemp('profile-photo-sheet-'));
    addTearDown(() => dir!.delete(recursive: true));
    final picker = _Picker();
    FilePicker.platform = picker;
    await _openSheet(t);
    picker.path = '${dir!.path}/ok.png';
    await t.runAsync(() => File(picker.path!).writeAsBytes(_png));
    await _pick(t);

    final photo = find.byType(Panner);
    List<int> ids() =>
        t.getSemantics(photo).getSemanticsData().customSemanticsActionIds ??
        const [];
    Set<String> labels() =>
        {for (final id in ids()) CustomSemanticsAction.getAction(id)!.label!};
    Future<void> act(String label) async {
      t.binding.performSemanticsAction(SemanticsActionEvent(
          type: SemanticsAction.customAction,
          viewId: t.view.viewId,
          nodeId: t.getSemantics(photo).id,
          arguments: ids().firstWhere(
              (id) => CustomSemanticsAction.getAction(id)!.label == label)));
      await t.pumpAndSettle();
    }

    Offset at() =>
        t.getTopLeft(find.descendant(of: photo, matching: find.byType(Image)));

    // Unzoomed, a square photo fills the circle: nothing to pan.
    expect(labels(), {'Zoom in', 'Zoom out'});

    // Zoomed past 2x, both axes overflow, and each gets its own actions.
    for (var i = 0; i < 4; i++) {
      await act('Zoom in');
    }
    expect(labels(),
        containsAll(['Pan left', 'Pan right', 'Pan up', 'Pan down']));

    // Pan left shows more of the photo's left: it slides right, not down.
    var before = at();
    await act('Pan left');
    expect(at().dx, greaterThan(before.dx));
    expect(at().dy, before.dy);
    before = at();
    await act('Pan right');
    expect(at().dx, lessThan(before.dx));
    expect(at().dy, before.dy);

    // Pan up shows more of the top: it slides down, not sideways.
    before = at();
    await act('Pan up');
    expect(at().dy, greaterThan(before.dy));
    expect(at().dx, before.dx);
    before = at();
    await act('Pan down');
    expect(at().dy, lessThan(before.dy));
    expect(at().dx, before.dx);
    sem.dispose();
  });
}
