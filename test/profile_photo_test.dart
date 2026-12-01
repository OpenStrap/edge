import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:flutter/painting.dart' show Alignment;
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show photoAlignOf, photoZoomOf;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
    final app = AppState()..initialized = true;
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
}
