import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/screens/coach.dart';
import 'package:openstrap_edge/ui2/screens/journal_compose.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _mount(WidgetTester tester, CoachConfig config,
    {String? ask}) async {
  tester.view.physicalSize = const Size(390 * 3, 844 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<CoachConfig>.value(value: config),
        ChangeNotifierProvider(create: (_) => ThemeController.seed(AppThemeChoice.dark, Brightness.dark)),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: CoachSetup(key: UniqueKey(), ask: ask),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder get _apiField => find.byType(DropdownButton<CoachApi>);

CoachApi? _selectedApi(WidgetTester tester) =>
    tester.widget<DropdownButton<CoachApi>>(_apiField).value;

// The form builds every row (the setup guide reads rows off screen), so a
// field below the viewport is built but offstage: find it, then scroll to it.
Finder _textField(String label) => find.descendant(
  of: find.ancestor(
    of: find.text(label, skipOffstage: false),
    matching: find.byType(OsTextField, skipOffstage: false),
  ),
  matching: find.byType(TextField, skipOffstage: false),
);

Future<void> _chooseApi(WidgetTester tester, CoachApi api) async {
  await tester.ensureVisible(_apiField);
  await tester.pumpAndSettle();
  await tester.tap(_apiField);
  await tester.pumpAndSettle();
  await tester.tap(
    find.text(switch (api) {
      CoachApi.responses => 'Responses',
      CoachApi.chatCompletions => 'Chat Completions',
      CoachApi.messages => 'Messages (Anthropic)',
      CoachApi.gemini => 'Gemini (Google AI)',
    }).last,
  );
  await tester.pumpAndSettle();
}

Future<void> _preset(WidgetTester tester, String name) async {
  final scrollable = tester.state<ScrollableState>(
    find.byType(Scrollable).first,
  );
  scrollable.position.jumpTo(0);
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text(name));
  await tester.pumpAndSettle();
  await tester.tap(find.text(name));
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, String label, String value) async {
  await tester.ensureVisible(_textField(label));
  await tester.pumpAndSettle();
  await tester.enterText(_textField(label), value);
  await tester.pumpAndSettle();
}

Future<void> _save(WidgetTester tester) async {
  tester.testTextInput.hide();
  await tester.ensureVisible(find.text('Save'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Save'));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets('the question that opened the setup is asked after saving', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await _mount(tester, config, ask: 'How was last night?');
    await _preset(tester, 'Ollama');
    await _enter(tester, 'Model', 'llama');
    tester.testTextInput.hide();
    await tester.ensureVisible(find.text('Save'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(CoachSetup), findsNothing);
    final coach = tester.widget<CoachScreen>(find.byType(CoachScreen));
    expect(coach.initialMessage, 'How was last night?');
    expect(coach.startNewSession, isTrue);
  });

  testWidgets('every preset chooses its API without inspecting the model', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await _mount(tester, config);
    expect(_selectedApi(tester), CoachApi.responses);

    for (final entry in {
      'Ollama': CoachApi.chatCompletions,
      'LM Studio': CoachApi.chatCompletions,
      'OpenAI': CoachApi.responses,
      'Anthropic': CoachApi.chatCompletions,
      'Google Gemini': CoachApi.gemini,
      'OpenRouter': CoachApi.chatCompletions,
    }.entries) {
      await _chooseApi(
        tester,
        entry.value == CoachApi.responses
            ? CoachApi.chatCompletions
            : CoachApi.responses,
      );
      await _preset(tester, entry.key);
      expect(_selectedApi(tester), entry.value, reason: entry.key);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('a custom endpoint Responses override survives save and reopen', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(
      baseUrl: 'https://provider.example/v1',
      model: 'my-provider-model',
    );
    await _mount(tester, config);
    expect(_selectedApi(tester), CoachApi.chatCompletions);

    await _chooseApi(tester, CoachApi.responses);
    await _save(tester);
    expect(config.api, CoachApi.responses);
    expect(config.model, 'my-provider-model');
    expect(config.apiBase, 'https://provider.example/v1');

    final restored = CoachConfig();
    addTearDown(restored.dispose);
    await restored.load();
    await _mount(tester, restored);
    expect(_selectedApi(tester), CoachApi.responses);
    expect(restored.apiBase, 'https://provider.example/v1');
    expect(restored.model, 'my-provider-model');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a custom endpoint Messages choice survives save and reopen', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(
      baseUrl: 'https://gateway.example/v1',
      model: 'claude-model',
    );
    await _mount(tester, config);
    expect(_selectedApi(tester), CoachApi.chatCompletions);

    await _chooseApi(tester, CoachApi.messages);
    await _save(tester);
    expect(config.api, CoachApi.messages);
    expect(config.apiBase, 'https://gateway.example/v1');

    final restored = CoachConfig();
    addTearDown(restored.dispose);
    await restored.load();
    await _mount(tester, restored);
    expect(_selectedApi(tester), CoachApi.messages);
    expect(restored.model, 'claude-model');
    expect(tester.takeException(), isNull);
  });

  testWidgets('changing the API clears a model list fetched for another API', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(baseUrl: 'https://gateway.example/v1');
    final client = MockClient(
      (_) async =>
          http.Response('{"data":[{"id":"listed-under-bearer"}]}', 200),
    );
    await http.runWithClient(() async {
      await _mount(tester, config);
      await _enter(tester, 'API key', 'test-key');
      tester.testTextInput.hide();
      await tester.ensureVisible(find.text('List models'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('List models'));
      await tester.pumpAndSettle();
    }, () => client);
    expect(find.text('listed-under-bearer', skipOffstage: false), findsWidgets);

    await _chooseApi(tester, CoachApi.messages);
    expect(find.text('listed-under-bearer', skipOffstage: false), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a catalog pick does not carry over to another API, a typed '
      'id does', (tester) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(baseUrl: 'https://gateway.example/v1');
    final client = MockClient(
      (_) async => http.Response('{"data":[{"id":"picked-from-list"}]}', 200),
    );
    await http.runWithClient(() async {
      await _mount(tester, config);
      await _enter(tester, 'API key', 'test-key');
      tester.testTextInput.hide();
      await tester.ensureVisible(find.text('List models'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('List models'));
      await tester.pumpAndSettle();
    }, () => client);
    await tester.ensureVisible(find.text('picked-from-list'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('picked-from-list'));
    await tester.pumpAndSettle();

    await _chooseApi(tester, CoachApi.messages);
    await _save(tester);
    expect(config.api, isNot(CoachApi.messages));
    expect(config.model, isNot('picked-from-list'));

    await _enter(tester, 'Model', 'typed-id');
    await _chooseApi(tester, CoachApi.chatCompletions);
    await _save(tester);
    expect(config.api, CoachApi.chatCompletions);
    expect(config.model, 'typed-id');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a catalog pick does not survive a base URL that changes the '
      'API', (tester) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(baseUrl: 'https://gateway.example/v1');
    final client = MockClient(
      (_) async => http.Response('{"data":[{"id":"picked-from-list"}]}', 200),
    );
    await _mount(tester, config);
    await _chooseApi(tester, CoachApi.messages);
    await http.runWithClient(() async {
      await _enter(tester, 'API key', 'test-key');
      tester.testTextInput.hide();
      await tester.ensureVisible(find.text('List models'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('List models'));
      await tester.pumpAndSettle();
    }, () => client);
    await tester.ensureVisible(find.text('picked-from-list'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('picked-from-list'));
    await tester.pumpAndSettle();
    expect(find.text('picked-from-list', skipOffstage: false), findsWidgets);

    // Another origin: the API goes back to that host's default, and the row
    // picked under Messages goes with it.
    await _enter(tester, 'Base URL', 'https://api.openai.com/v1');
    expect(_selectedApi(tester), isNot(CoachApi.messages));
    expect(find.text('picked-from-list', skipOffstage: false), findsNothing);
    // What Save stores: not the id that was picked under the other API.
    await _enter(tester, 'API key', 'test-key');
    await _save(tester);
    expect(config.model, isNot('picked-from-list'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a saved model that the fetched list also names survives an '
      'API change', (tester) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(
      baseUrl: 'https://gateway.example/v1',
      model: 'saved-model',
      apiKey: 'test-key',
    );
    final client = MockClient(
      (_) async => http.Response('{"data":[{"id":"saved-model"}]}', 200),
    );
    await http.runWithClient(() async {
      await _mount(tester, config);
      await tester.ensureVisible(find.text('List models'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('List models'));
      await tester.pumpAndSettle();
    }, () => client);

    // Never tapped a row: the id is the saved one, not a catalog pick.
    await _chooseApi(tester, CoachApi.messages);
    await _save(tester);
    expect(config.api, CoachApi.messages);
    expect(config.model, 'saved-model');
    expect(tester.takeException(), isNull);
  });

  testWidgets('clearing the base saves the default OpenAI Responses endpoint', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(
      baseUrl: 'https://provider.example/v1',
      model: 'my-model',
    );
    await _mount(tester, config);
    expect(_selectedApi(tester), CoachApi.chatCompletions);

    await _enter(tester, 'Base URL', '');
    expect(_selectedApi(tester), CoachApi.responses);
    await _save(tester);
    expect(config.apiBase, CoachConfig.defaultBaseUrl);
    expect(config.api, CoachApi.responses);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'an OpenAI Chat override survives path edits but resets by origin',
    (tester) async {
      final config = CoachConfig();
      addTearDown(config.dispose);
      await config.save(model: 'legacy-model', apiKey: 'placeholder-key');
      await _mount(tester, config);

      await _chooseApi(tester, CoachApi.chatCompletions);
      await _enter(tester, 'Base URL', 'https://api.openai.com/custom/v1/');
      expect(_selectedApi(tester), CoachApi.chatCompletions);
      expect(
        tester.widget<TextField>(_textField('API key')).controller?.text,
        'placeholder-key',
      );
      await _save(tester);
      expect(config.api, CoachApi.chatCompletions);
      expect(config.apiKey, 'placeholder-key');
      await config.load();
      expect(config.apiKey, 'placeholder-key');

      await _mount(tester, config);
      expect(_selectedApi(tester), CoachApi.chatCompletions);
      await _chooseApi(tester, CoachApi.responses);
      await _enter(tester, 'Base URL', 'https://provider.example/v1');
      expect(_selectedApi(tester), CoachApi.chatCompletions);
      expect(
        tester.widget<TextField>(_textField('API key')).controller?.text,
        '',
      );
      await _save(tester);
      expect(config.apiKey, isNull);
      await config.load();
      expect(config.apiKey, isNull);

      await _mount(tester, config);
      await _enter(tester, 'Base URL', 'https://api.openai.com/v1');
      expect(_selectedApi(tester), CoachApi.responses);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('a saved key comes back with its endpoint, and no key is '
      'reported cleared when there was none', (tester) async {
    final fresh = CoachConfig();
    addTearDown(fresh.dispose);
    await _mount(tester, fresh);
    await _preset(tester, 'Ollama');
    expect(
      find.textContaining('API key was cleared', skipOffstage: false),
      findsNothing,
    );

    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(model: 'gpt-4o', apiKey: 'placeholder-key');
    await _mount(tester, config);
    String? key() =>
        tester.widget<TextField>(_textField('API key')).controller?.text;
    await _preset(tester, 'Anthropic');
    expect(key(), '');
    await _preset(tester, 'OpenAI');
    expect(key(), 'placeholder-key');
    await _save(tester);
    expect(config.apiKey, 'placeholder-key');
  });

  testWidgets('a cloud provider saved without a key stays open and says why', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await _mount(tester, config);
    await _enter(tester, 'Model', 'typed-id');
    await _save(tester);
    expect(find.byType(CoachSetup), findsOneWidget);
    expect(
      find.text('Add an API key to use this provider.', skipOffstage: false),
      findsOneWidget,
    );
  });

  testWidgets('ChatGPT without a sign-in does not replace a working provider', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(baseUrl: 'http://192.168.1.20:11434/v1', model: 'llama');
    expect(config.configured, isTrue);
    await _mount(tester, config);
    await _preset(tester, 'ChatGPT');
    // Dismiss the terms sheet.
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await _enter(tester, 'Model', 'typed-id');
    await _save(tester);
    expect(find.byType(CoachSetup), findsOneWidget);
    expect(config.usesChatGpt, isFalse);
    expect(config.configured, isTrue);
  });

  testWidgets('a model id typed over a saved model is the one saved', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(model: 'gpt-4o', apiKey: 'placeholder-key');
    await _mount(tester, config);
    // The saved model is visible before anything is typed.
    await tester.scrollUntilVisible(
      find.text('Saving model: gpt-4o'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Saving model: gpt-4o'), findsOneWidget);

    await _enter(tester, 'Model', 'gpt-4.1');
    expect(find.text('Saving model: gpt-4o'), findsNothing);
    await _save(tester);
    expect(config.model, 'gpt-4.1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a hand-edited base URL saves the model typed for it', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(model: 'gpt-4o', apiKey: 'placeholder-key');
    await _mount(tester, config);

    await _enter(tester, 'Base URL', 'http://192.168.1.20:11434/v1');
    await _enter(tester, 'Model', 'llama3.1');
    await _save(tester);
    expect(config.apiBase, 'http://192.168.1.20:11434/v1');
    expect(config.model, 'llama3.1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('saving untouched keeps the saved model', (tester) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await config.save(model: 'gpt-4o', apiKey: 'placeholder-key');
    await _mount(tester, config);
    // No field was focused, so there is no keyboard for _save to hide, and
    // nothing has scrolled the lazily built Save button into the tree yet.
    await tester.scrollUntilVisible(
      find.text('Save'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(config.model, 'gpt-4o');
    expect(tester.takeException(), isNull);
  });

  testWidgets('toggling /openai on the Gemini URL updates the API without clearing the key', (
    tester,
  ) async {
    final config = CoachConfig();
    addTearDown(config.dispose);
    await _mount(tester, config);

    await _preset(tester, 'Google Gemini');
    expect(_selectedApi(tester), CoachApi.gemini);
    await _enter(tester, 'API key', 'AIzaKeepMe');

    await _enter(
      tester,
      'Base URL',
      'https://generativelanguage.googleapis.com/v1beta/openai',
    );
    expect(_selectedApi(tester), CoachApi.chatCompletions);
    expect(
      tester.widget<TextField>(_textField('API key')).controller?.text,
      'AIzaKeepMe',
    );

    await _enter(
      tester,
      'Base URL',
      'https://generativelanguage.googleapis.com/v1beta',
    );
    expect(_selectedApi(tester), CoachApi.gemini);
    expect(
      tester.widget<TextField>(_textField('API key')).controller?.text,
      'AIzaKeepMe',
    );
    expect(tester.takeException(), isNull);
  });
}
