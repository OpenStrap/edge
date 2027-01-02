import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
        return http.Response(
          jsonEncode(
            token == null
                ? {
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
                  }
                : {
                    'models': [
                      {
                        'name': 'models/gemini-2.5-flash',
                        'supportedGenerationMethods': ['generateContent'],
                      },
                    ],
                  },
          ),
          200,
        );
      });

      final ids = await CoachEngine.fetchModels(
        CoachGemini.kDefaultBaseUrl,
        'AIzaTestKey',
        api: CoachApi.gemini,
        client: client,
      );
      expect(ids, ['gemini-2.5-flash', 'gemini-2.5-pro']);
      expect(seen, hasLength(2));
      for (final r in seen) {
        expect(r.headers['x-goog-api-key'], 'AIzaTestKey');
        expect(r.headers.containsKey('authorization'), isFalse);
        expect(r.followRedirects, isFalse);
      }
    });

    test('Gemini choice survives reload', () async {
      final cfg = CoachConfig();
      addTearDown(cfg.dispose);
      await cfg.save(
        baseUrl: CoachGemini.kDefaultBaseUrl,
        api: CoachApi.gemini,
        model: 'gemini-2.5-flash',
      );
      final reloaded = CoachConfig();
      addTearDown(reloaded.dispose);
      await reloaded.load();
      expect(reloaded.api, CoachApi.gemini);
    });
  });
}
