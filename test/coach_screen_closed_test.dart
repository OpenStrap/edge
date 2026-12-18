// A confirm callback whose screen is gone must end the turn: the model hears
// "not done" once and gets no further LLM request to retry the write.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeRepo extends LocalRepository {}

class _LoopClient extends http.BaseClient {
  int calls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    calls++;
    final reply = {
      'choices': [
        {
          'message': {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': 'call_$calls',
                'type': 'function',
                'function': {
                  'name': 'log_period',
                  'arguments': '{"date":"2026-01-01"}',
                },
              },
            ],
          },
        },
      ],
    };
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(reply))),
      200,
      headers: {'content-type': 'application/json'},
    );
  }

  @override
  void close() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('closed screen stops the turn after one request', () async {
    final config = CoachConfig();
    await config.save(
      api: CoachApi.chatCompletions,
      baseUrl: 'https://example.test/v1',
      model: 'test-model',
    );
    addTearDown(config.dispose);
    final client = _LoopClient();
    final engine = CoachEngine(config: config, api: _FakeRepo(), client: client);
    addTearDown(engine.dispose);
    await engine.send(
      'log it',
      onItem: (_) {},
      onStatus: (_) {},
      confirm: (_) async => throw CoachScreenClosed(),
    );
    expect(client.calls, 1);
    final tool = engine.debugHistory.singleWhere((m) => m['role'] == 'tool');
    expect('${tool['content']}', startsWith('Not done'));
  });
}
