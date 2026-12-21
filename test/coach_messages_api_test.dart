import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart';
import 'package:openstrap_edge/coach/coach_messages.dart';

const _lookup = {
  'type': 'function',
  'function': {
    'name': 'lookup',
    'description': 'Read a value',
    'parameters': {
      'type': 'object',
      'properties': {
        'key': {'type': 'string'},
      },
      'required': ['key'],
    },
  },
};

Map<String, dynamic> _textReply(String text) => {
  'id': 'msg_1',
  'type': 'message',
  'role': 'assistant',
  'model': 'claude-test',
  'content': [
    {'type': 'text', 'text': text},
  ],
  'stop_reason': 'end_turn',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('CoachMessages.request', () {
    test('moves system out of the turns and always sets max_tokens', () {
      final sent = CoachMessages.request({
        'model': 'claude-test',
        'messages': [
          {'role': 'system', 'content': 'You are a coach.'},
          {'role': 'user', 'content': 'Hello'},
        ],
        'temperature': 0.4,
      });
      expect(sent['model'], 'claude-test');
      expect(sent['system'], 'You are a coach.');
      expect(sent['max_tokens'], CoachMessages.kMaxTokens);
      expect(sent['temperature'], 0.4);
      expect(sent['messages'], [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'Hello'},
          ],
        },
      ]);
      expect(sent, isNot(contains('tools')));
      expect(sent, isNot(contains('tool_choice')));
    });

    test('maps function tools to input_schema and tool_choice auto', () {
      final sent = CoachMessages.request({
        'model': 'claude-test',
        'messages': [
          {'role': 'user', 'content': 'Hi'},
        ],
        'tools': [_lookup],
        'tool_choice': 'auto',
      });
      expect(sent['tools'], [
        {
          'name': 'lookup',
          'description': 'Read a value',
          'input_schema': (_lookup['function'] as Map)['parameters'],
        },
      ]);
      expect(sent['tool_choice'], {'type': 'auto'});
    });

    test('replays tool calls as tool_use and results as one user turn', () {
      final sent = CoachMessages.request({
        'model': 'claude-test',
        'messages': [
          {'role': 'system', 'content': 'S'},
          {'role': 'user', 'content': 'Two values?'},
          {
            'role': 'assistant',
            'content': 'Checking.',
            'tool_calls': [
              {
                'id': 'toolu_a',
                'type': 'function',
                'function': {'name': 'lookup', 'arguments': '{"key":"a"}'},
              },
              {
                'id': 'toolu_b',
                'type': 'function',
                'function': {'name': 'lookup', 'arguments': '{"key":"b"}'},
              },
            ],
          },
          {
            'role': 'tool',
            'tool_call_id': 'toolu_a',
            'name': 'lookup',
            'content': '1',
          },
          {
            'role': 'tool',
            'tool_call_id': 'toolu_b',
            'name': 'lookup',
            'content': '2',
          },
          {'role': 'assistant', 'content': 'a=1, b=2'},
          {'role': 'user', 'content': 'Thanks'},
        ],
      });
      expect(sent['messages'], [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'Two values?'},
          ],
        },
        {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'Checking.'},
            {
              'type': 'tool_use',
              'id': 'toolu_a',
              'name': 'lookup',
              'input': {'key': 'a'},
            },
            {
              'type': 'tool_use',
              'id': 'toolu_b',
              'name': 'lookup',
              'input': {'key': 'b'},
            },
          ],
        },
        {
          'role': 'user',
          'content': [
            {'type': 'tool_result', 'tool_use_id': 'toolu_a', 'content': '1'},
            {'type': 'tool_result', 'tool_use_id': 'toolu_b', 'content': '2'},
          ],
        },
        {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'a=1, b=2'},
          ],
        },
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'Thanks'},
          ],
        },
      ]);
    });

    test('an assistant turn with only tool calls sends no empty text block', () {
      final sent = CoachMessages.request({
        'model': 'claude-test',
        'messages': [
          {'role': 'user', 'content': 'Go'},
          {
            'role': 'assistant',
            'content': '',
            'tool_calls': [
              {
                'id': 'toolu_x',
                'type': 'function',
                // Malformed arguments are answered with an error result by the
                // engine; the tool_use must still exist for it to point at.
                'function': {'name': 'lookup', 'arguments': ''},
              },
            ],
          },
          {'role': 'tool', 'tool_call_id': 'toolu_x', 'content': 'Error'},
        ],
      });
      final assistant = (sent['messages'] as List)[1] as Map;
      expect(assistant['content'], [
        {
          'type': 'tool_use',
          'id': 'toolu_x',
          'name': 'lookup',
          'input': <String, dynamic>{},
        },
      ]);
    });

    test('malformed tool arguments still replay as a tool_use with an empty '
        'input, so the recorded tool error reaches the model', () {
      for (final bad in ['{"key":', 'not json', '[1, 2]', '42']) {
        final sent = CoachMessages.request({
          'model': 'claude-test',
          'messages': [
            {'role': 'user', 'content': 'Go'},
            {
              'role': 'assistant',
              'content': '',
              'tool_calls': [
                {
                  'id': 'toolu_bad',
                  'type': 'function',
                  'function': {'name': 'lookup', 'arguments': bad},
                },
              ],
            },
            {
              'role': 'tool',
              'tool_call_id': 'toolu_bad',
              'content': 'Error: not a JSON object',
            },
          ],
        });
        final turns = sent['messages'] as List;
        expect((turns[1] as Map)['content'], [
          {
            'type': 'tool_use',
            'id': 'toolu_bad',
            'name': 'lookup',
            'input': <String, dynamic>{},
          },
        ], reason: bad);
        expect(
          ((turns[2] as Map)['content'] as List).single['tool_use_id'],
          'toolu_bad',
          reason: bad,
        );
      }
    });

    test('drops Responses replay state from the canonical history', () {
      final sent = CoachMessages.request({
        'model': 'claude-test',
        'messages': [
          {'role': 'user', 'content': 'Hi'},
          {
            'role': 'assistant',
            'content': 'Hello',
            '_responses_output': [
              {'type': 'reasoning', 'encrypted_content': 'opaque'},
            ],
            '_responses_model': 'other',
            '_responses_api_base': 'https://example.invalid/v1',
          },
          {'role': 'user', 'content': 'Again'},
        ],
      });
      expect(jsonEncode(sent), isNot(contains('opaque')));
      expect((sent['messages'] as List)[1], {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Hello'},
        ],
      });
    });
  });

  group('CoachMessages.reply', () {
    test('joins text blocks', () {
      final reply = CoachMessages.reply({
        ..._textReply('Hello'),
        'content': [
          {'type': 'text', 'text': 'Hello'},
          {'type': 'text', 'text': 'there'},
        ],
      });
      expect(reply['role'], 'assistant');
      expect(reply['content'], 'Hello\nthere');
      expect(reply, isNot(contains('tool_calls')));
    });

    test('maps tool_use to OpenAI-style tool_calls with JSON arguments', () {
      final reply = CoachMessages.reply({
        'type': 'message',
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Let me check.'},
          {
            'type': 'tool_use',
            'id': 'toolu_1',
            'name': 'lookup',
            'input': {'key': 'a'},
          },
        ],
        'stop_reason': 'tool_use',
      });
      expect(reply['content'], 'Let me check.');
      expect(reply['tool_calls'], [
        {
          'id': 'toolu_1',
          'type': 'function',
          'function': {'name': 'lookup', 'arguments': '{"key":"a"}'},
        },
      ]);
    });

    test('a missing or non-object tool input is not turned into {}', () {
      Map call(Object? input) =>
          (CoachMessages.reply({
                        'type': 'message',
                        'content': [
                          {
                            'type': 'tool_use',
                            'id': 'toolu_1',
                            'name': 'log_period',
                            if (input != #absent) 'input': input,
                          },
                        ],
                        'stop_reason': 'tool_use',
                      })['tool_calls']
                      as List)
                  .single['function']
              as Map;
      expect(call(#absent)['arguments'], '');
      expect(call(null)['arguments'], '');
      expect(call([1])['arguments'], '[1]');
      expect(call(<String, dynamic>{})['arguments'], '{}');
    });

    test(
      'a reply cut off at max_tokens is an error, not a finished answer',
      () {
        expect(
          () => CoachMessages.reply({
            ..._textReply('The first half of a sent'),
            'stop_reason': 'max_tokens',
          }),
          throwsFormatException,
        );
        expect(
          () => CoachMessages.reply({
            'type': 'message',
            'content': [
              {
                'type': 'tool_use',
                'id': 'toolu_1',
                'name': 'lookup',
                'input': {},
              },
            ],
            'stop_reason': 'max_tokens',
          }),
          throwsFormatException,
        );
      },
    );

    test('rejects an empty reply, a bad tool_use and unknown blocks', () {
      expect(
        () => CoachMessages.reply({'type': 'message', 'content': []}),
        throwsFormatException,
      );
      expect(
        () => CoachMessages.reply({
          'type': 'message',
          'content': [
            {'type': 'tool_use', 'id': '', 'name': 'lookup', 'input': {}},
          ],
        }),
        throwsFormatException,
      );
      expect(
        () => CoachMessages.reply({
          'type': 'message',
          'content': [
            {'type': 'image', 'source': {}},
          ],
        }),
        throwsFormatException,
      );
      expect(
        () => CoachMessages.reply({
          'type': 'error',
          'error': {'type': 'overloaded_error', 'message': 'busy'},
        }),
        throwsFormatException,
      );
    });
  });

  group('postChat over the Messages API', () {
    Future<CoachConfig> config(String base) async {
      final c = CoachConfig();
      addTearDown(c.dispose);
      await c.save(
        baseUrl: base,
        api: CoachApi.messages,
        model: 'claude-test',
        apiKey: 'test-key',
      );
      return c;
    }

    test(
      'posts {base}/messages with x-api-key + anthropic-version only',
      () async {
        // Any host, not only anthropic.com: a gateway that serves Claude on
        // /messages takes the same request.
        final cfg = await config('https://gateway.example.com/v1/');
        late http.Request seen;
        final client = MockClient((request) async {
          seen = request;
          return http.Response(
            jsonEncode(_textReply('Hi back')),
            200,
            headers: {'content-type': 'application/json'},
          );
        });
        final reply = await CoachEngine.postChat(cfg, {
          'model': 'claude-test',
          'messages': [
            {'role': 'system', 'content': 'S'},
            {'role': 'user', 'content': 'Hi'},
          ],
          'tools': [_lookup],
          'tool_choice': 'auto',
          'temperature': 0.3,
        }, client: client);
        expect(reply['content'], 'Hi back');
        expect(seen.method, 'POST');
        expect(seen.url.toString(), 'https://gateway.example.com/v1/messages');
        expect(seen.headers['x-api-key'], 'test-key');
        expect(seen.headers['anthropic-version'], CoachMessages.kApiVersion);
        expect(seen.headers.containsKey('authorization'), isFalse);
        final sent = jsonDecode(seen.body) as Map<String, dynamic>;
        expect(sent['system'], 'S');
        expect(sent['max_tokens'], CoachMessages.kMaxTokens);
        expect(sent['tool_choice'], {'type': 'auto'});
        expect(sent['temperature'], 0.3);
        expect(sent, isNot(contains('store')));
        expect(sent, isNot(contains('input')));
      },
    );

    test('a chat to a remote http address is refused before it is sent',
        () async {
      final cfg = await config('http://gateway.example.com/v1');
      var called = false;
      final client = MockClient((request) async {
        called = true;
        return http.Response(jsonEncode(_textReply('Hi back')), 200);
      });
      await expectLater(
        CoachEngine.postChat(cfg, {
          'model': 'claude-sonnet-4-5',
          'messages': [
            {'role': 'user', 'content': 'hi'},
          ],
        }, client: client),
        throwsA(isA<CoachException>()),
      );
      expect(called, isFalse);
    });

    test('a redirect is not followed with the key, and fails', () async {
      final cfg = await config('https://gateway.example.com/v1');
      late http.BaseRequest seen;
      final client = MockClient((request) async {
        seen = request;
        return http.Response(
          '',
          303,
          headers: {'location': 'https://elsewhere.example/messages'},
        );
      });
      await expectLater(
        CoachEngine.postChat(cfg, {
          'model': 'claude-test',
          'messages': [
            {'role': 'user', 'content': 'Hi'},
          ],
        }, client: client),
        throwsA(isA<CoachException>()),
      );
      expect(seen.followRedirects, isFalse);
    });

    test('strips sampling for the Claude versions that reject it', () async {
      final cfg = await config('https://gateway.example.com/v1');
      late Map<String, dynamic> sent;
      final client = MockClient((request) async {
        sent = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(jsonEncode(_textReply('ok')), 200);
      });
      await CoachEngine.postChat(cfg, {
        'model': 'claude-sonnet-5',
        'messages': [
          {'role': 'user', 'content': 'Hi'},
        ],
        'temperature': 0.3,
      }, client: client);
      expect(sent, isNot(contains('temperature')));
    });

    test('a provider error surfaces its message', () async {
      final cfg = await config('https://gateway.example.com/v1');
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'type': 'error',
            'error': {'type': 'invalid_request_error', 'message': 'bad model'},
          }),
          400,
        ),
      );
      await expectLater(
        CoachEngine.postChat(cfg, {
          'model': 'claude-test',
          'messages': [
            {'role': 'user', 'content': 'Hi'},
          ],
        }, client: client),
        throwsA(
          isA<CoachException>().having(
            (e) => e.toString(),
            'message',
            contains('bad model'),
          ),
        ),
      );
    });
  });

  group('fetchModels for the Messages API', () {
    test('uses Anthropic headers and pagination on any host', () async {
      final seen = <http.Request>[];
      final client = MockClient((request) async {
        seen.add(request);
        final after = request.url.queryParameters['after_id'];
        return http.Response(
          jsonEncode(
            after == null
                ? {
                    'data': [
                      {'id': 'claude-b'},
                    ],
                    'has_more': true,
                    'last_id': 'claude-b',
                  }
                : {
                    'data': [
                      {'id': 'claude-a'},
                    ],
                    'has_more': false,
                  },
          ),
          200,
        );
      });
      final ids = await CoachEngine.fetchModels(
        'https://gateway.example.com/v1/',
        'test-key',
        api: CoachApi.messages,
        client: client,
      );
      expect(ids, ['claude-a', 'claude-b']);
      expect(seen, hasLength(2));
      expect(seen.first.url.path, '/v1/models');
      expect(seen.last.url.queryParameters['after_id'], 'claude-b');
      for (final r in seen) {
        expect(r.headers['x-api-key'], 'test-key');
        expect(r.headers['anthropic-version'], CoachMessages.kApiVersion);
        expect(r.headers.containsKey('authorization'), isFalse);
      }
    });

    test('a remote http address is refused before the key is sent', () async {
      var called = false;
      final client = MockClient((request) async {
        called = true;
        return http.Response('{"data":[]}', 200);
      });
      await expectLater(
        CoachEngine.fetchModels(
          'http://gateway.example.com/v1',
          'test-key',
          api: CoachApi.messages,
          client: client,
        ),
        throwsA(isA<CoachException>()),
      );
      expect(called, isFalse);
      // A host on this network can still be reached over http.
      final ids = await CoachEngine.fetchModels(
        'http://192.168.1.20:11434/v1',
        '',
        client: client,
      );
      expect(ids, isEmpty);
      expect(called, isTrue);
    });

    test('never follows a redirect with the key, and a 3xx fails', () async {
      late http.BaseRequest seen;
      final client = MockClient((request) async {
        seen = request;
        return http.Response(
          '',
          302,
          headers: {'location': 'https://elsewhere.example/models'},
        );
      });
      await expectLater(
        CoachEngine.fetchModels(
          'https://gateway.example.com/v1',
          'test-key',
          api: CoachApi.messages,
          client: client,
        ),
        throwsA(isA<CoachException>()),
      );
      expect(seen.followRedirects, isFalse);
    });

    test('stops paging when the cursor does not move', () async {
      var calls = 0;
      final client = MockClient((request) async {
        calls++;
        return http.Response(
          jsonEncode({
            'data': [
              {'id': 'claude-a'},
            ],
            'has_more': true,
            'last_id': 'claude-a',
          }),
          200,
        );
      });
      final ids = await CoachEngine.fetchModels(
        'https://gateway.example.com/v1',
        'test-key',
        api: CoachApi.messages,
        client: client,
      );
      expect(calls, 2);
      expect(ids, ['claude-a', 'claude-a']);
    });

    test('a moving cursor stops after 50 pages, not 51', () async {
      var calls = 0;
      final client = MockClient((request) async {
        calls++;
        return http.Response(
          jsonEncode({
            'data': [
              {'id': 'claude-$calls'},
            ],
            'has_more': true,
            'last_id': 'claude-$calls',
          }),
          200,
        );
      });
      final ids = await CoachEngine.fetchModels(
        'https://gateway.example.com/v1',
        'test-key',
        api: CoachApi.messages,
        client: client,
      );
      expect(calls, 50);
      expect(ids, hasLength(50));
    });

    test('one 20 s budget covers the headers and the body together', () {
      fakeAsync((async) {
        // 12 s to the headers, then 12 s for the body: each phase alone is
        // under 20 s, the page as a whole is not.
        final client = MockClient.streaming((request, body) async {
          await Future<void>.delayed(const Duration(seconds: 12));
          return http.StreamedResponse(
            (() async* {
              await Future<void>.delayed(const Duration(seconds: 12));
              yield utf8.encode('{"data":[{"id":"claude-a"}]}');
            })(),
            200,
          );
        });
        Object? error;
        List<String>? ids;
        CoachEngine.fetchModels(
          'https://gateway.example.com/v1',
          'test-key',
          api: CoachApi.messages,
          client: client,
        ).then<void>(
          (v) => ids = v,
          onError: (Object e) {
            error = e;
          },
        );
        async.elapse(const Duration(seconds: 21));
        expect(ids, isNull);
        expect(error, isA<TimeoutException>());
        async.flushTimers();
      });
    });

    test('other APIs on the same host keep the bearer token', () async {
      late http.Request seen;
      final client = MockClient((request) async {
        seen = request;
        return http.Response(jsonEncode({'data': []}), 200);
      });
      await CoachEngine.fetchModels(
        'https://gateway.example.com/v1',
        'test-key',
        api: CoachApi.chatCompletions,
        client: client,
      );
      expect(seen.headers['authorization'], 'Bearer test-key');
      expect(seen.headers.containsKey('x-api-key'), isFalse);
    });
  });

  test('the Messages choice survives a reload', () async {
    final cfg = CoachConfig();
    addTearDown(cfg.dispose);
    await cfg.save(
      baseUrl: 'https://gateway.example.com/v1',
      api: CoachApi.messages,
    );
    final reloaded = CoachConfig();
    addTearDown(reloaded.dispose);
    await reloaded.load();
    expect(reloaded.api, CoachApi.messages);
  });
}
