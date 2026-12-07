import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:flutter/painting.dart' show Alignment;
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show photoAlignOf, photoZoomOf;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/failing_preferences_store.dart';

class _DocumentsProvider extends PathProviderPlatform {
  _DocumentsProvider(this.root);
  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // signOut unpairs, which touches the database.
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'profile_photo_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });
  tearDownAll(LocalDb.close);

  test('a profile photo is copied in, replaced, removed and wiped on sign-out',
      () async {
    SharedPreferences.setMockInitialValues({});
    final docs = await Directory.systemTemp.createTemp('profile-photo-docs-');
    final picks = await Directory.systemTemp.createTemp('profile-photo-pick-');
    final original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _DocumentsProvider(docs.path);
    // forTesting: no launch running underneath, sweeping these files.
    final app = AppState.forTesting();
    addTearDown(() async {
      app.dispose();
      PathProviderPlatform.instance = original;
      await docs.delete(recursive: true);
      await picks.delete(recursive: true);
    });

    // A copy, not the picked file: the picker's cache can be cleared.
    final first = await File('${picks.path}/IMG_1.JPG').writeAsBytes([1]);
    await app.setProfilePhoto(first.path);
    final firstCopy = app.profilePhotoPath!;
    expect(firstCopy, startsWith(docs.path));
    expect(firstCopy, endsWith('.jpg'));
    expect(await File(firstCopy).readAsBytes(), [1]);
    expect(app.user?['photo'], firstCopy.split('/').last);

    // A moved photo keeps its position until a different photo replaces it.
    await app.updateProfile({'photo_align': [0.0, -0.5], 'photo_zoom': 2.5});
    expect(photoAlignOf(app.user?['photo_align']), const Alignment(0, -0.5));
    expect(photoZoomOf(app.user?['photo_zoom']), 2.5);

    // Replacing gets a new name (no stale image cache) and drops the old file.
    await Future<void>.delayed(const Duration(milliseconds: 2));
    final second = await File('${picks.path}/b.png').writeAsBytes([2]);
    await app.setProfilePhoto(second.path);
    expect(app.profilePhotoPath, isNot(firstCopy));
    expect(await File(firstCopy).exists(), isFalse);
    expect(await File(app.profilePhotoPath!).readAsBytes(), [2]);
    expect(photoAlignOf(app.user?['photo_align']), Alignment.center);
    expect(photoZoomOf(app.user?['photo_zoom']), 1);

    // Framed before saving: the sheet hands the framing over with the photo.
    final framed = await File('${picks.path}/c.jpg').writeAsBytes([3]);
    await app.setProfilePhoto(framed.path,
        framing: (align: [0.5, 0.0], zoom: 2.0));
    expect(photoAlignOf(app.user?['photo_align']), const Alignment(0.5, 0));
    expect(photoZoomOf(app.user?['photo_zoom']), 2);

    final secondCopy = app.profilePhotoPath!;
    await app.setProfilePhoto(null);
    expect(app.profilePhotoPath, isNull);
    expect(app.user?['photo'], isNull);
    expect(await File(secondCopy).exists(), isFalse);

    await app.setProfilePhoto(first.path);
    final third = app.profilePhotoPath!;
    await app.signOut();
    expect(app.profilePhotoPath, isNull);
    expect(await File(third).exists(), isFalse);
  });

  test('only names setProfilePhoto writes resolve to a photo', () {
    // The name comes back from prefs a restored backup can write.
    final ok = AppState.profilePhotoName.hasMatch;
    expect(ok('profile_photo_1700000000000.jpg'), isTrue);
    expect(ok('../secret.db'), isFalse);
    expect(ok('profile_photo_1/../../x.jpg'), isFalse);
    expect(ok('/etc/passwd'), isFalse);
    expect(ok('local.db'), isFalse);
  });

  test('a stored position is clamped, and anything malformed is the centre',
      () {
    expect(photoAlignOf([0.25, -1]), const Alignment(0.25, -1));
    expect(photoAlignOf([4, -9]), const Alignment(1, -1));
    expect(photoAlignOf(null), Alignment.center);
    expect(photoAlignOf('0.5,0.5'), Alignment.center);
    expect(photoAlignOf([0.5]), Alignment.center);
    expect(photoAlignOf(['a', 1]), Alignment.center);
  });

  test('a stored zoom is clamped to 1..4, and anything malformed is 1', () {
    expect(photoZoomOf(2), 2);
    expect(photoZoomOf(0.3), 1);
    expect(photoZoomOf(40), 4);
    expect(photoZoomOf(double.nan), 1);
    expect(photoZoomOf(double.infinity), 1);
    expect(photoZoomOf('2'), 1);
    expect(photoZoomOf(null), 1);
  });

  /// A fresh AppState over its own documents directory, and a folder to
  /// "pick" photos from.
  Future<({AppState app, Directory docs, Directory picks})> setUpPhotos() async {
    SharedPreferences.setMockInitialValues({});
    final docs = await Directory.systemTemp.createTemp('profile-photo-docs-');
    final picks = await Directory.systemTemp.createTemp('profile-photo-pick-');
    final original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _DocumentsProvider(docs.path);
    // forTesting: no launch running underneath, sweeping these files.
    final app = AppState.forTesting();
    addTearDown(() async {
      app.dispose();
      PathProviderPlatform.instance = original;
      await docs.delete(recursive: true);
      await picks.delete(recursive: true);
    });
    return (app: app, docs: docs, picks: picks);
  }

  List<String> photoFiles(Directory d) => [
        for (final e in d.listSync())
          if (AppState.profilePhotoName.hasMatch(e.uri.pathSegments.last))
            e.uri.pathSegments.last,
      ]..sort();

  test('a reset during the copy refuses the write and leaves no file',
      () async {
    final (:app, :docs, :picks) = await setUpPhotos();
    final src = await File('${picks.path}/a.jpg').writeAsBytes([1]);
    addTearDown(ResetGate.resetForTest);
    // The generation is read before the first await, so a reset that lands
    // while the copy runs is one this save must see.
    final save = app.setProfilePhoto(src.path);
    ResetGate.enter();
    ResetGate.leave();
    await expectLater(save, throwsStateError);
    expect(app.profilePhotoPath, isNull);
    expect(app.user?['photo'], isNull);
    expect(photoFiles(docs), isEmpty);
  });

  test('a refused preferences write keeps the old photo and its file',
      () async {
    final (:app, :docs, :picks) = await setUpPhotos();
    final first = await File('${picks.path}/a.jpg').writeAsBytes([1]);
    await app.setProfilePhoto(first.path);
    final kept = app.profilePhotoPath!;

    final store = SharedPreferencesStorePlatform.instance;
    addTearDown(() => SharedPreferencesStorePlatform.instance = store);
    // setString answering false, not throwing: still a failed save.
    SharedPreferencesStorePlatform.instance = FailingPreferencesStore(store,
        key: 'local_profile_json', throws: false);
    final second = await File('${picks.path}/b.jpg').writeAsBytes([2]);
    await expectLater(app.setProfilePhoto(second.path), throwsStateError);

    expect(app.profilePhotoPath, kept);
    expect(app.user?['photo'], kept.split('/').last);
    expect(await File(kept).readAsBytes(), [1]);
    expect(photoFiles(docs), [kept.split('/').last]);
  });

  test('a replacement never reuses an existing name, same extension or not',
      () async {
    final (:app, :docs, :picks) = await setUpPhotos();
    // Every name the clock could give for the next while is taken.
    final now = DateTime.now().millisecondsSinceEpoch;
    for (var ms = now; ms < now + 3000; ms++) {
      await File('${docs.path}/profile_photo_$ms.jpg').writeAsBytes([9]);
    }
    final src = await File('${picks.path}/a.jpg').writeAsBytes([1]);
    await app.setProfilePhoto(src.path);
    final name = app.profilePhotoPath!.split('/').last;
    final ms = int.parse(RegExp(r'\d+').firstMatch(name)!.group(0)!);
    expect(ms, greaterThanOrEqualTo(now + 3000));
    expect(await File(app.profilePhotoPath!).readAsBytes(), [1]);
    expect(await File('${docs.path}/profile_photo_$now.jpg').readAsBytes(),
        [9]);
  });

  test('launch sweeps unreferenced photo files; a restore does not', () async {
    final (:app, :docs, picks: _) = await setUpPhotos();
    for (final n in ['profile_photo_1.jpg', 'profile_photo_2.png']) {
      await File('${docs.path}/$n').writeAsBytes([1]);
    }
    final other = await File('${docs.path}/local.db').writeAsBytes([1]);
    app.user = {'photo': 'profile_photo_1.jpg'};

    await app.resolveProfilePhoto();
    expect(photoFiles(docs), ['profile_photo_1.jpg', 'profile_photo_2.png']);

    await app.resolveProfilePhoto(sweep: true);
    expect(app.profilePhotoPath, '${docs.path}/profile_photo_1.jpg');
    expect(photoFiles(docs), ['profile_photo_1.jpg']);
    expect(await other.exists(), isTrue);
  });

  test('sign-out removes every photo file, including retained strays',
      () async {
    final (:app, :docs, picks: _) = await setUpPhotos();
    for (final n in ['profile_photo_1.jpg', 'profile_photo_2.png']) {
      await File('${docs.path}/$n').writeAsBytes([1]);
    }
    final other = await File('${docs.path}/local.db').writeAsBytes([1]);
    // A restored profile naming a photo this phone does not have: nothing
    // resolves, and a restore does not sweep.
    app.user = {'photo': 'profile_photo_9.jpg'};
    await app.resolveProfilePhoto();
    expect(app.profilePhotoPath, isNull);
    expect(photoFiles(docs), hasLength(2));

    await app.signOut();
    expect(photoFiles(docs), isEmpty);
    expect(await other.exists(), isTrue);
  });

  test('a stored name outside the allow-list resolves to no photo', () async {
    final (:app, :docs, picks: _) = await setUpPhotos();
    final secret = await File('${docs.path}/secret.db').writeAsBytes([1]);
    for (final name in [
      'secret.db',
      '../${docs.uri.pathSegments.where((s) => s.isNotEmpty).last}/secret.db',
      secret.path,
    ]) {
      app.user = {'photo': name};
      await app.resolveProfilePhoto(sweep: true);
      expect(app.profilePhotoPath, isNull, reason: name);
    }
    expect(await secret.exists(), isTrue);
  });
}
