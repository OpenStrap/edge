import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/profile/voice_cues_screen.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:openstrap_edge/voice/voice_catalog.dart';
import 'package:openstrap_edge/voice/voice_models.dart';
import 'package:openstrap_edge/voice/voice_store.dart';

VoicePack _p(String lang, String gender) => VoicePack(
      id: '$lang-$gender',
      lang: lang,
      gender: gender,
      sha256: '0' * 64,
      version: 1,
      clips: 3,
      bytes: 1850000,
      demoBytes: 20000,
      packUrl: Uri.parse('https://voices.openstrap.org/v1/p.zip'),
      demoUrl: Uri.parse('https://voices.openstrap.org/v1/d.m4a'),
    );

class _FakeStore extends VoiceStore {
  _FakeStore() : super(baseDir: () async => Directory.systemTemp);
  final ids = <String>{};
  final local = <VoicePack>[];
  final versions = <String, int>{};
  String? active;
  bool on = false;
  Completer<void>? gate;
  bool fail = false;
  @override
  Future<void> init() async {}
  @override
  bool get enabled => on;
  @override
  String? get activeId => active;
  @override
  Set<String> get installedIds => ids;
  @override
  bool isInstalled(String id) => ids.contains(id);
  @override
  List<VoicePack> get installedPacks => local;
  @override
  int? installedVersion(String id) => versions[id];
  @override
  Future<void> setEnabled(bool v) async {
    on = v;
    notifyListeners();
  }

  @override
  Future<void> setActive(String? id) async {
    active = id;
    notifyListeners();
  }

  @override
  Future<void> install(VoicePack p, {void Function(double)? onProgress}) async {
    onProgress?.call(0.5);
    await gate?.future;
    if (fail) throw VoiceInstallException('bad');
    ids.add(p.id);
    active ??= p.id;
    notifyListeners();
  }

  @override
  Future<void> remove(String id) async {
    ids.remove(id);
    if (active == id) active = null;
    notifyListeners();
  }

  @override
  Future<int> bytesOnDisk(String id) async => 1850000;
}

Widget _app(Widget w, {String locale = 'en'}) => MaterialApp(
      locale: Locale(locale),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: buildTheme(Brightness.light),
      home: w,
    );

void main() {
  final catalog = [_p('en', 'male'), _p('de', 'female'), _p('en', 'female')];

  testWidgets('loading then list, app language first, others collapsed',
      (t) async {
    final c = Completer<List<VoicePack>>();
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: _FakeStore(), loadCatalog: ({bool forceRefresh = false}) => c.future)));
    expect(find.text('Loading voices'), findsOneWidget);
    c.complete(catalog);
    await t.pumpAndSettle();
    expect(find.text('English'), findsOneWidget);
    expect(find.text('Male'), findsOneWidget);
    expect(find.text('Deutsch'), findsNothing);
    await t.tap(find.text('More languages'));
    await t.pumpAndSettle();
    expect(find.text('Deutsch'), findsOneWidget);
    expect(t.getTopLeft(find.text('English')).dy,
        lessThan(t.getTopLeft(find.text('Deutsch')).dy));
  });

  testWidgets('German app shows Deutsch first', (t) async {
    await t.pumpWidget(_app(
        VoiceCuesScreen(
            store: _FakeStore(),
            loadCatalog: ({bool forceRefresh = false}) async => catalog),
        locale: 'de'));
    await t.pumpAndSettle();
    expect(find.text('Deutsch'), findsOneWidget);
    expect(find.text('English'), findsNothing);
  });

  testWidgets('unavailable shows retry, retry reloads with force', (t) async {
    var calls = 0;
    var forced = false;
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: _FakeStore(),
        loadCatalog: ({bool forceRefresh = false}) async {
          calls++;
          forced = forceRefresh;
          if (calls == 1) throw VoiceCatalogUnavailable();
          return catalog;
        })));
    await t.pumpAndSettle();
    expect(find.textContaining('could not be loaded'), findsOneWidget);
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(forced, isTrue);
    expect(find.text('English'), findsOneWidget);
  });

  testWidgets('install shows progress then installed and active; remove', (t) async {
    final s = _FakeStore()..gate = Completer();
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: s, loadCatalog: ({bool forceRefresh = false}) async => catalog)));
    await t.pumpAndSettle();
    await t.tap(find.text('Download').first);
    await t.pump();
    expect(find.text('Downloading 50%'), findsOneWidget);
    s.gate!.complete();
    await t.pumpAndSettle();
    expect(s.ids, {'en-female'});
    expect(find.text('In use'), findsOneWidget);
    await t.tap(find.bySemanticsLabel('Remove'));
    await t.pumpAndSettle();
    expect(find.textContaining('frees 2 MB'), findsOneWidget);
    await t.tap(find.text('Remove').last);
    await t.pumpAndSettle();
    expect(s.ids, isEmpty);
    expect(find.text('In use'), findsNothing);
  });

  testWidgets('sizes use the language unit: French reads Mo, not MB', (t) async {
    await t.pumpWidget(_app(
        VoiceCuesScreen(
            store: _FakeStore(),
            appLang: 'en', // keep the English rows open while the UI is French
            loadCatalog: ({bool forceRefresh = false}) async => catalog),
        locale: 'fr'));
    await t.pumpAndSettle();
    expect(find.textContaining(' Mo'), findsWidgets);
    expect(find.textContaining('MB'), findsNothing);
  });

  testWidgets('install failure shows a message and stays retryable', (t) async {
    final s = _FakeStore()..fail = true;
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: s, loadCatalog: ({bool forceRefresh = false}) async => catalog)));
    await t.pumpAndSettle();
    await t.tap(find.text('Download').first);
    await t.pumpAndSettle();
    expect(find.text('The download failed. Try again.'), findsOneWidget);
    expect(find.text('Download'), findsWidgets);
  });

  testWidgets('switch toggles enabled without fetching a pack', (t) async {
    final s = _FakeStore();
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: s, loadCatalog: ({bool forceRefresh = false}) async => catalog)));
    await t.pumpAndSettle();
    await t.tap(find.text('Voice cues').last);
    await t.pumpAndSettle();
    expect(s.on, isTrue);
    expect(s.ids, isEmpty);
  });

  testWidgets('an installed pack the catalog no longer lists stays removable',
      (t) async {
    final s = _FakeStore()
      ..ids.add('fr-male')
      ..local.add(_p('fr', 'male'))
      ..active = 'fr-male';
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: s, loadCatalog: ({bool forceRefresh = false}) async => catalog)));
    await t.pumpAndSettle();
    await t.tap(find.text('More languages'));
    await t.pumpAndSettle();
    expect(find.text('Français'), findsOneWidget);
    await t.tap(find.bySemanticsLabel('Remove'));
    await t.pumpAndSettle();
    await t.tap(find.text('Remove').last);
    await t.pumpAndSettle();
    expect(s.ids, isEmpty);
  });

  group('remove confirmation wording', () {
    Future<void> open(WidgetTester t,
        {required Future<List<VoicePack>> Function({bool forceRefresh}) load,
        bool current = true}) async {
      final s = _FakeStore()
        ..ids.add('en-male')
        ..local.add(_p('en', 'male'))
        ..active = 'en-male';
      await t.pumpWidget(_app(VoiceCuesScreen(
          store: s, loadCatalog: load, catalogCurrent: current, appLang: 'en')));
      await t.pumpAndSettle();
      await t.tap(find.bySemanticsLabel('Remove'));
      await t.pumpAndSettle();
    }

    testWidgets('current catalog lists it: promises a download', (t) async {
      await open(t, load: ({bool forceRefresh = false}) async => [_p('en', 'male')]);
      expect(find.textContaining('download it again later'), findsOneWidget);
    });

    testWidgets('current catalog lacks it: says it is gone', (t) async {
      await open(t, load: ({bool forceRefresh = false}) async => [_p('de', 'female')]);
      expect(find.textContaining('no longer offered'), findsOneWidget);
    });

    testWidgets('stale catalog promises nothing', (t) async {
      await open(t,
          load: ({bool forceRefresh = false}) async => [_p('en', 'male')], current: false);
      expect(find.textContaining('may not be available'), findsOneWidget);
      expect(find.textContaining('download it again later'), findsNothing);
    });

    testWidgets('failed catalog promises nothing', (t) async {
      await open(t, load: ({bool forceRefresh = false}) async => throw VoiceCatalogUnavailable());
      expect(find.textContaining('may not be available'), findsOneWidget);
      expect(find.textContaining('no longer offered'), findsNothing);
    });
  });

  testWidgets('catalog unavailable still lists installed packs', (t) async {
    final s = _FakeStore()
      ..ids.add('en-male')
      ..local.add(_p('en', 'male'));
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: s,
        loadCatalog: ({bool forceRefresh = false}) async =>
            throw VoiceCatalogUnavailable())));
    await t.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('English'), findsOneWidget);
    expect(find.text('In use'), findsNothing); // not active, still listed
    expect(find.bySemanticsLabel('Remove'), findsOneWidget);
  });

  testWidgets('region tags group with the app language', (t) async {
    final regional = [_p('en-US', 'male'), _p('de', 'female')];
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: _FakeStore(),
        loadCatalog: ({bool forceRefresh = false}) async => regional)));
    await t.pumpAndSettle();
    expect(find.text('English'), findsOneWidget);
    expect(find.text('Deutsch'), findsNothing);
  });

  testWidgets('a newer catalog version offers Update and reinstalls', (t) async {
    final s = _FakeStore()
      ..ids.add('en-male')
      ..versions['en-male'] = 0
      ..active = 'en-male';
    final cat = [_p('en', 'male')]; // version 1
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: s, loadCatalog: ({bool forceRefresh = false}) async => cat)));
    await t.pumpAndSettle();
    expect(find.text('Update'), findsOneWidget);
    s.versions['en-male'] = 1;
    s.notifyListeners();
    await t.pumpAndSettle();
    expect(find.text('Update'), findsNothing);
  });

  testWidgets('sample control resets when playback ends or fails', (t) async {
    final play = Completer<void>();
    var calls = 0;
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: _FakeStore(),
        loadCatalog: ({bool forceRefresh = false}) async => [_p('en', 'male')],
        playDemo: (_) {
          calls++;
          return calls == 1 ? play.future : Future.error(StateError('404'));
        },
        stopDemo: () async {})));
    await t.pumpAndSettle();
    await t.tap(find.bySemanticsLabel('Play sample'));
    await t.pump();
    expect(find.bySemanticsLabel('Stop sample'), findsOneWidget);
    play.complete();
    await t.pumpAndSettle();
    expect(find.bySemanticsLabel('Play sample'), findsOneWidget);
    await t.tap(find.bySemanticsLabel('Play sample'));
    await t.pumpAndSettle();
    expect(find.bySemanticsLabel('Play sample'), findsOneWidget);
    expect(find.text('Could not play the sample. Check your connection.'),
        findsOneWidget);
  });

  testWidgets('an unexpected install error shows the failure message', (t) async {
    final s = _FakeStore()..gate = Completer();
    await t.pumpWidget(_app(VoiceCuesScreen(
        store: s, loadCatalog: ({bool forceRefresh = false}) async => catalog)));
    await t.pumpAndSettle();
    await t.tap(find.text('Download').first);
    await t.pump();
    s.gate!.completeError(TimeoutException('slow'));
    await t.pumpAndSettle();
    expect(find.text('The download failed. Try again.'), findsOneWidget);
  });
}
