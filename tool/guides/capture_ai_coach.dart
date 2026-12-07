// Opt-in capture of the real AI settings screen. The guide harness uses a
// fixture database and the provider transport never leaves the test process.
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/screens/coach.dart';
import 'package:openstrap_edge/ui2/screens/journal_compose.dart' show OsTextField;
import 'package:openstrap_edge/ui2/guides/guide.dart';
import 'package:openstrap_edge/ui2/guides/guide_content.dart';
import 'package:openstrap_edge/ui2/guides/guide_navigation.dart';
import 'package:openstrap_edge/ui2/guides/guide_run.dart';
import 'package:openstrap_edge/ui2/guides/guide_runner.dart';
import 'package:openstrap_edge/ui2/guides/guide_target.dart';
import 'package:openstrap_edge/ui2/guides/tree_geometry.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';

import '../../test/support/bundled_fonts.dart';
import '../../test/support/guide_r2_scenes.dart' show r2OpenDb;
import '../../test/support/live_guide_harness.dart';
import '../../test/support/guide_text.dart';
import '../../test/support/skeleton_fixture.dart' show skLoadAppFonts;

const _size = Size(412, 915);
const _frameInterval = Duration(milliseconds: 100);

const _providerNames = ['Ollama', 'LM Studio', 'ChatGPT', 'Anthropic', 'OpenRouter', 'OpenAI'];

GuideTarget _label(String text) => GuideTarget.label(fnText((_) => text));

class _SettingsFields implements GuideContent {
  const _SettingsFields();

  @override
  List<TargetFound> resolve(Element root, AppLocalizations l) {
    final bounds = laidOutBox(root);
    if (bounds == null) return const [];
    return [
      for (final element in onstageElements(root))
        if (laidOutBox(element) case final RenderBox box when element.widget is OsTextField || element.widget is Switch)
          TargetFound(
            rectInRoot(box, bounds).intersect(visibleBoundsInRoot(box, bounds)),
            renderObject: box,
          ),
    ];
  }
}

Guide _setupGuide() {
  final setup = _label('Set up the coach');
  final settings = _label('AI settings');
  final choices = ContentList([
    for (final provider in _providerNames)
      TargetContent(_label(provider)),
  ]);
  final fields = [
    const _SettingsFields(),
    LabelledContent([
      for (final text in ['API', 'List models', 'Continue with ChatGPT', 'Apple Intelligence on this iPhone'])
        fnText((_) => text),
    ]),
  ];
  return Guide(
    id: 'ai-coach-setup-capture',
    title: fnText((_) => 'Set up AI Coach'),
    start: GuideStart.today,
    variants: [
      GuideVariant(steps: [
        GuideStep(
          id: 'open-settings',
          node: GuideNode.today,
          target: setup,
          anchor: setup,
          action: GuideAction.tap,
          caption: fnText((_) => 'Tap **Set up the coach** on Today.'),
        ),
        GuideStep(
          id: 'choose-provider',
          node: GuideNode.coachSetup,
          target: _label('Ollama'),
          anchor: settings,
          action: GuideAction.tap,
          caption: fnText((_) => 'Choose a provider. Scroll down to use the provider already selected.'),
          alsoRead: fields,
          alsoTap: [choices],
          multi: GuideMultiTarget(targets: choices, visit: GuideVisit.list),
        ),
        GuideStep(
          id: 'configure-provider',
          node: GuideNode.coachSetup,
          target: _label('Save'),
          anchor: settings,
          enterBelow: GuideTarget.key(CoachSetup.providerDetailsDivider),
          alsoRead: fields,
          action: GuideAction.tap,
          caption: fnText((_) => 'Complete your provider settings, then tap **Save**.'),
        ),
      ]),
    ],
  );
}

class _Capture {
  _Capture(this.tester, this.key, this.directory);

  final WidgetTester tester;
  final GlobalKey key;
  final Directory directory;
  int frame = 0;

  Future<void> frames(int count) async {
    for (var i = 0; i < count; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(_frameInterval);
      await tester.pump();
      expect(tester.takeException(), isNull);
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
      final file = File('${directory.path}/${(frame++).toString().padLeft(5, '0')}.png');
      await tester.runAsync(() async {
        final layer = boundary.debugLayer! as OffsetLayer;
        final image = await layer.toImage(Offset.zero & _size);
        try {
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await file.writeAsBytes(bytes!.buffer.asUint8List());
        } finally {
          image.dispose();
        }
      });
    }
  }

  Future<void> reveal(Finder finder, Finder scrollable) async {
    final position = tester.state<ScrollableState>(scrollable).position;
    for (var attempt = 0; finder.evaluate().isEmpty && attempt < 12; attempt++) {
      final offset = (position.pixels + position.viewportDimension * 0.45)
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
      if (offset == position.pixels) break;
      final scroll = position.animateTo(offset,
          duration: const Duration(milliseconds: 450), curve: Curves.easeInOut);
      await frames(6);
      await scroll;
    }

    expect(finder, findsOneWidget);
    if (finder.hitTestable().evaluate().isEmpty) {
      final scroll = Scrollable.ensureVisible(tester.element(finder),
          alignment: 0.35,
          duration: const Duration(milliseconds: 550),
          curve: Curves.easeInOut);
      await frames(7);
      await scroll;
    }
  }

  Future<void> tap(Finder finder, {required Finder scrollable}) async {
    await reveal(finder, scrollable);
    expect(finder.hitTestable(), findsOneWidget);
    await tester.tap(finder);
    await frames(12);
  }
}

void main() {
  final output = Platform.environment['GUIDE_SHOTS_DIR'];
  final directory = output == null ? null : Directory('$output/ai-coach/frames');

  setUpAll(() async {
    if (directory == null) return;
    await directory.create(recursive: true);
    await loadFonts();
    await skLoadAppFonts();
    await r2OpenDb('guide_ai_coach_capture.db');
  });
  tearDownAll(() async {
    if (directory != null) await LocalDb.close();
  });

  testWidgets('capture AI Coach provider setup on the live app screens', (tester) async {
    const apple = MethodChannel('openstrap/apple_ai');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(apple, (call) async {
      expect(call.method, 'status');
      return 'available';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));
    FlutterSecureStorage.setMockInitialValues({});
    final config = CoachConfig();
    addTearDown(config.dispose);
    final key = GlobalKey();
    final capture = _Capture(tester, key, directory!);
    final client = MockClient((request) async {
      expect(request.method, 'GET');
      expect(request.url.host, 'api.openai.com');
      return http.Response('{"data":[{"id":"gpt-5-mini"}]}', 200);
    });

    await http.runWithClient(() async {
      final app = await pumpLiveGuideApp(tester, size: _size, captureKey: key,
          brightness: Brightness.dark, coachConfig: config);
      await Prefs.reload();
      final started = await app.runner.start(_setupGuide(), band: null);
      expect(started, isA<GuideStarted>());
      final run = (started as GuideStarted).run;
      await capture.frames(18);
      await capture.tap(find.text('Set up the coach'), scrollable: find.byType(Scrollable).first);

      final screen = find.byType(CoachSetup);
      expect(screen, findsOneWidget);
      final scrollable = find.descendant(of: screen, matching: find.byType(Scrollable)).first;
      Finder text(String label) => find.descendant(of: screen, matching: find.text(label));

      expect(run.currentStep?.id, 'choose-provider');
      final appleCard = text('Apple Intelligence on this iPhone');
      expect(appleCard.hitTestable(), findsOneWidget);
      expect(config.usesApple, isFalse);
      await capture.frames(30);
      expect(text('OpenAI').hitTestable(), findsOneWidget);
      await tester.tap(text('OpenAI'));
      await capture.frames(12);
      expect(run.currentStep?.id, 'configure-provider', reason: 'a real provider tap advances');
      expect(config.configured, isFalse);
      final keyInput = find.byWidgetPredicate(
        (widget) => widget is OsTextField && widget.label == 'API key',
      );
      final apiKey = find.descendant(of: keyInput, matching: find.byType(TextField));
      await capture.reveal(apiKey, scrollable);
      await tester.enterText(apiKey, 'example-key');
      await capture.frames(10);
      await capture.tap(text('List models'), scrollable: scrollable);
      await capture.tap(text('gpt-5-mini'), scrollable: scrollable);
      await capture.tap(text('Save'), scrollable: scrollable);
      expect(config.configured, isTrue);
      expect(config.baseUrl, CoachConfig.defaultBaseUrl);
      expect(config.model, 'gpt-5-mini');
      expect(run.state, isA<GuideFinished>());
      await capture.frames(15);
      app.runner.exit();
      await tester.pumpWidget(const SizedBox());
    }, () => client);
  }, skip: directory == null, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
