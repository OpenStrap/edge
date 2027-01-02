import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/coach/coach_chat_completions.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart';
import 'package:openstrap_edge/coach/coach_gemini.dart';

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
  'candidates': [
    {
      'content': {
        'role': 'model',
        'parts': [
          {'text': text},
        ],
      },
      'finishReason': 'STOP',
    },
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('CoachGemini.request', () {
    test('maps system instruction, contents, tools, toolConfig and temperature', () {
      final sent = CoachGemini.request({
        'model': 'gemini-2.5-flash',
        'messages': [
          {'role': 'system', 'content': 'You are a coach.'},
          {'role': 'user', 'content': 'Hello'},
        ],
        'tools': [_lookup],
        'tool_choice': 'auto',
        'temperature': 0.3,
      });
      expect(sent['systemInstruction'], {
        'parts': [
          {'text': 'You are a coach.'},
        ],
      });
      expect(sent['contents'], [
        {
          'role': 'user',
          'parts': [
            {'text': 'Hello'},
          ],
        },
      ]);
      expect(sent['tools'], [
        {
          'functionDeclarations': [
            {
              'name': 'lookup',
              'description': 'Read a value',
              'parametersJsonSchema': (_lookup['function'] as Map)['parameters'],
            },
          ],
        },
      ]);
      expect(sent['toolConfig'], {
        'functionCallingConfig': {'mode': 'AUTO'},
      });
      expect(sent['generationConfig'], {'temperature': 0.3});
    });

    test('replays thought signatures and merges consecutive tool responses', () {
      final rawParts = [
        {'thought': true, 'text': 'thinking...'},
        {
          'functionCall': {
            'id': 'call_1',
            'name': 'lookup',
            'args': {'key': 'a'},
          },
          'thoughtSignature': 'sig_abc',
        },
        {
          'functionCall': {
            'id': 'call_2',
            'name': 'lookup',
            'args': {'key': 'b'},
          },
        },
      ];
      final sent = CoachGemini.request({
        'model': 'gemini-2.5-flash',
        'messages': [
          {'role': 'user', 'content': 'Check both'},
          {
            'role': 'assistant',
            'content': '',
            '_gemini_parts': rawParts,
            '_gemini_model': 'gemini-2.5-flash',
            '_gemini_api_base': CoachGemini.kDefaultBaseUrl,
          },
          {
            'role': 'tool',
            'tool_call_id': 'call_1',
            'name': 'lookup',
            'content': '{"val":1}',
          },
          {
            'role': 'tool',
            'tool_call_id': 'call_2',
            'name': 'lookup',
            'content': 'plain text',
          },
        ],
      }, apiBase: CoachGemini.kDefaultBaseUrl);

      final contents = sent['contents'] as List;
      expect(contents, hasLength(3));
      expect((contents[1] as Map)['role'], 'model');
      expect((contents[1] as Map)['parts'], rawParts);
      expect((contents[2] as Map)['role'], 'user');
      expect((contents[2] as Map)['parts'], [
        {
          'functionResponse': {
            'name': 'lookup',
            'id': 'call_1',
            'response': {'val': 1},
          },
        },
        {
          'functionResponse': {
            'name': 'lookup',
            'id': 'call_2',
            'response': {'result': 'plain text'},
          },
        },
      ]);
    });
  });

  group('CoachGemini.reply', () {
    test('skips thought parts and extracts text and functionCall', () {
      final reply = CoachGemini.reply(
        {
          'candidates': [
            {
              'content': {
                'role': 'model',
                'parts': [
                  {'thought': true, 'text': 'internal reasoning'},
                  {'text': 'Checking now.'},
                  {
                    'functionCall': {
                      'id': 'fc_1',
                      'name': 'lookup',
                      'args': {'key': 'hrv'},
                    },
                    'thoughtSignature': 'sig_123',
                  },
                ],
              },
              'finishReason': 'STOP',
            },
          ],
        },
        'gemini-2.5-flash',
        apiBase: CoachGemini.kDefaultBaseUrl,
      );
      expect(reply['role'], 'assistant');
      expect(reply['content'], 'Checking now.');
      expect(reply['tool_calls'], [
        {
          'id': 'fc_1',
          'type': 'function',
          'function': {'name': 'lookup', 'arguments': '{"key":"hrv"}'},
        },
      ]);
      expect(reply['_gemini_parts'], hasLength(3));
      expect(reply['_gemini_model'], 'gemini-2.5-flash');
    });

    test('fails on MAX_TOKENS and safety blocks', () {
      expect(
        () => CoachGemini.reply({
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': 'partial'},
                ],
              },
              'finishReason': 'MAX_TOKENS',
            },
          ],
        }, 'gemini-2.5-flash'),
        throwsFormatException,
      );
      expect(
        () => CoachGemini.reply({
          'promptFeedback': {'blockReason': 'SAFETY'},
        }, 'gemini-2.5-flash'),
        throwsFormatException,
      );
    });
  });

  group('postChat and fetchModels for Gemini', () {
    test('posts generateContent with x-goog-api-key and no redirects', () async {
      final cfg = CoachConfig();
      addTearDown(cfg.dispose);
      await cfg.save(
        baseUrl: CoachGemini.kDefaultBaseUrl,
        model: 'gemini-2.5-flash',
        apiKey: 'AIzaTestKey',
      );
      expect(cfg.api, CoachApi.gemini);

      late http.Request seen;
      final client = MockClient((request) async {
        seen = request;
        return http.Response(jsonEncode(_textReply('Hello from Gemini')), 200);
      });
      final reply = await CoachEngine.postChat(cfg, {
        'model': 'gemini-2.5-flash',
        'messages': [
          {'role': 'system', 'content': 'Sys'},
          {'role': 'user', 'content': 'Hi'},
        ],
      }, client: client);

      expect(reply['content'], 'Hello from Gemini');
      expect(
        seen.url.toString(),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent',
      );
      expect(seen.headers['x-goog-api-key'], 'AIzaTestKey');
      expect(seen.headers.containsKey('authorization'), isFalse);
      expect(seen.followRedirects, isFalse);
    });

    test('fetchModels lists generateContent models and strips models/ prefix', () async {
      final seen = <http.Request>[];
      final client = MockClient((request) async {
        seen.add(request);
        final token = request.url.queryParameters['pageToken'];
        if (token == null) {
          return http.Response(
            jsonEncode({
              'models': [
                {
                  'name': 'models/gemini-2.5-pro',
                  'supportedGenerationMethods': ['generateContent'],
                },
                {
                  'name': 'models/text-embedding-004',
                  'supportedGenerationMethods': ['embedContent'],
                },
              ],
              'nextPageToken': 'page2',
            }),
            200,
          );
        }
        if (token == 'page2') {
          return http.Response(
            jsonEncode({
              'models': [
                {
                  'name': 'models/gemini-2.5-flash',
                  'supportedGenerationMethods': ['generateContent'],
                },
              ],
            }),
            200,
          );
        }
        return http.Response('unexpected pageToken: $token', 400);
      });

      final ids = await CoachEngine.fetchModels(
        CoachGemini.kDefaultBaseUrl,
        'AIzaTestKey',
        api: CoachApi.gemini,
        client: client,
      );
      expect(ids, ['gemini-2.5-flash', 'gemini-2.5-pro']);
      expect(seen, hasLength(2));
      expect(seen[0].url.queryParameters['pageToken'], isNull);
      expect(seen[1].url.queryParameters['pageToken'], 'page2');
      for (final r in seen) {
        expect(r.headers['x-goog-api-key'], 'AIzaTestKey');
        expect(r.headers.containsKey('authorization'), isFalse);
        expect(r.followRedirects, isFalse);
      }
    });

    test('normalizes array-valued JSON Schema types like plot_chart values', () {
      final plotChart = {
        'type': 'function',
        'function': {
          'name': 'plot_chart',
          'description': 'Render a chart',
          'parameters': {
            'type': 'object',
            'properties': {
              'series': {
                'type': 'array',
                'items': {
                  'type': 'object',
                  'properties': {
                    'values': {
                      'type': 'array',
                      'items': {
                        'type': ['number', 'null'],
                      },
                    },
                  },
                },
              },
            },
          },
        },
      };

      final req = CoachGemini.request({
        'model': 'gemini-2.5-flash',
        'messages': [
          {'role': 'user', 'content': 'Plot my HRV'},
        ],
        'tools': [plotChart],
      });
      final decl =
          ((req['tools'] as List).single as Map)['functionDeclarations'][0]
              as Map;
      final schema = decl['parametersJsonSchema'] as Map;
      final valueItems =
          schema['properties']['series']['items']['properties']['values']['items']
              as Map;
      expect(valueItems.containsKey('type'), isFalse);
      expect(valueItems['anyOf'], [
        {'type': 'number'},
        {'type': 'null'},
      ]);
    });

    test('omits functionResponse.id when Gemini functionCall had no id', () {
      final reply = CoachGemini.reply({
        'candidates': [
          {
            'finishReason': 'STOP',
            'content': {
              'role': 'model',
              'parts': [
                {
                  'functionCall': {
                    'name': 'lookup',
                    'args': {'key': 'hrv'},
                  },
                },
              ],
            },
          },
        ],
      }, 'gemini-2.5-flash', apiBase: CoachGemini.kDefaultBaseUrl);

      final call = (reply['tool_calls'] as List).single as Map;
      final syntheticId = call['id'] as String;
      expect(syntheticId, isNotEmpty);
      expect(reply['_gemini_synthetic_call_ids'], [syntheticId]);

      final nextReq = CoachGemini.request({
        'model': 'gemini-2.5-flash',
        'messages': [
          {'role': 'user', 'content': 'Check HRV'},
          reply,
          {
            'role': 'tool',
            'tool_call_id': syntheticId,
            'name': 'lookup',
            'content': '{"value":62}',
          },
        ],
      }, apiBase: CoachGemini.kDefaultBaseUrl);

      final toolPart =
          ((nextReq['contents'] as List).last as Map)['parts'][0] as Map;
      final fnResp = toolPart['functionResponse'] as Map;
      expect(fnResp['name'], 'lookup');
      expect(fnResp.containsKey('id'), isFalse);
      expect(fnResp['response'], {'value': 62});

      // Fallback replay (different model) also omits the synthetic call id.
      final switchedReq = CoachGemini.request({
        'model': 'gemini-2.5-pro',
        'messages': [
          {'role': 'user', 'content': 'Check HRV'},
          reply,
          {
            'role': 'tool',
            'tool_call_id': syntheticId,
            'name': 'lookup',
            'content': '{"value":62}',
          },
        ],
      }, apiBase: CoachGemini.kDefaultBaseUrl);
      final replayedCall =
          (((switchedReq['contents'] as List)[1] as Map)['parts'][0]
              as Map)['functionCall'] as Map;
      expect(replayedCall.containsKey('id'), isFalse);

      // Chat Completions strips all _gemini_* replay metadata.
      final cc = CoachChatCompletions.request({
        'model': 'gpt-4o',
        'messages': [reply],
      });
      final ccMsg = (cc['messages'] as List).single as Map;
      expect(ccMsg.containsKey('_gemini_synthetic_call_ids'), isFalse);
      expect(ccMsg.containsKey('_gemini_parts'), isFalse);
    });

    test('explicit API choice different from URL default survives reload', () async {
      // Non-Google URL (default chatCompletions) explicitly set to Gemini.
      final cfg1 = CoachConfig();
      addTearDown(cfg1.dispose);
      await cfg1.save(
        baseUrl: 'https://proxy.example/v1beta',
        api: CoachApi.gemini,
        model: 'gemini-2.5-flash',
      );
      final reloaded1 = CoachConfig();
      addTearDown(reloaded1.dispose);
      await reloaded1.load();
      expect(reloaded1.api, CoachApi.gemini);

      // Google native URL (default gemini) explicitly set to Chat Completions.
      final cfg2 = CoachConfig();
      addTearDown(cfg2.dispose);
      await cfg2.save(
        baseUrl: CoachGemini.kDefaultBaseUrl,
        api: CoachApi.chatCompletions,
        model: 'gemini-2.5-flash',
      );
      final reloaded2 = CoachConfig();
      addTearDown(reloaded2.dispose);
      await reloaded2.load();
      expect(reloaded2.api, CoachApi.chatCompletions);
    });

    test('saving same-origin Gemini path change between native and /openai updates API', () async {
      final cfg = CoachConfig();
      addTearDown(cfg.dispose);
      await cfg.save(
        baseUrl: CoachGemini.kDefaultBaseUrl,
        model: 'gemini-2.5-flash',
      );
      expect(cfg.api, CoachApi.gemini);

      await cfg.save(
        baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
      );
      expect(cfg.api, CoachApi.chatCompletions);
      expect(
        CoachApi.defaultFor(
          'https://generativelanguage.googleapis.com/v1beta/openai ',
        ),
        CoachApi.chatCompletions,
      );

      await cfg.save(
        baseUrl: CoachGemini.kDefaultBaseUrl,
      );
      expect(cfg.api, CoachApi.gemini);
    });
  });
}
