import 'dart:convert';

/// Converts the Coach's canonical chat history to Google's Gemini
/// `generateContent` REST API and back. HTTP, tool execution, and persistence
/// remain owned by CoachEngine.
/// https://ai.google.dev/api/generate-content
class CoachGemini {
  static const String kDefaultBaseUrl =
      'https://generativelanguage.googleapis.com/v1beta';

  /// True when [base]'s host is Google's Generative Language API host.
  /// Domain-boundary check so a lookalike host never receives `x-goog-api-key`.
  static bool isGeminiHost(String base) {
    final host = (Uri.tryParse(base.trim())?.host ?? '').toLowerCase();
    return host == 'generativelanguage.googleapis.com';
  }

  /// True when [base] points at Google's OpenAI-compatible path rather than
  /// the native Gemini REST API.
  static bool isOpenAiCompatPath(String base) {
    var path = (Uri.tryParse(base.trim())?.path ?? '').toLowerCase();
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    return path == '/v1beta/openai' ||
        path.startsWith('/v1beta/openai/') ||
        path.endsWith('/openai');
  }

  /// Strips an optional leading `models/` resource prefix so both
  /// `gemini-2.5-flash` and `models/gemini-2.5-flash` resolve to one URL.
  static String normalizeModelName(String model) {
    final trimmed = model.trim();
    return trimmed.startsWith('models/') ? trimmed.substring(7) : trimmed;
  }

  /// Builds `{apiBase}/models/{model}:generateContent`.
  static Uri generateContentUri(String apiBase, String model) {
    final name = normalizeModelName(model);
    if (name.isEmpty) {
      throw const FormatException('Model name is required.');
    }
    return Uri.parse('$apiBase/models/${Uri.encodeComponent(name)}:generateContent');
  }

  static Map<String, dynamic> request(
    Map<String, dynamic> body, {
    String? apiBase,
  }) {
    final model = body['model'] as String? ?? '';
    final system = <String>[];
    final contents = <Map<String, dynamic>>[];
    var syntheticCallIds = const <String>{};

    void add(String role, List<Map<String, dynamic>> parts) {
      if (parts.isEmpty) return;
      if (contents.isNotEmpty && contents.last['role'] == role) {
        (contents.last['parts'] as List).addAll(parts);
      } else {
        contents.add({'role': role, 'parts': parts});
      }
    }

    for (final message in _maps(body['messages'])) {
      final role = message['role'];
      final content = message['content'];
      switch (role) {
        case 'system':
        case 'developer':
          final text = _text(content);
          if (text.trim().isNotEmpty) system.add(text);
        case 'user':
          add('user', _textParts(content));
        case 'tool':
          final name = message['name']?.toString() ?? '';
          if (name.isEmpty) {
            throw const FormatException('Tool response is missing its name.');
          }
          final callId = message['tool_call_id']?.toString();
          add('user', [
            {
              'functionResponse': {
                'name': name,
                if (callId != null &&
                    callId.isNotEmpty &&
                    !syntheticCallIds.contains(callId))
                  'id': callId,
                'response': _toolResponseObject(content),
              },
            },
          ]);
        case 'assistant':
          final rawSynthetic = message['_gemini_synthetic_call_ids'];
          syntheticCallIds = rawSynthetic is List
              ? rawSynthetic.map((id) => id.toString()).toSet()
              : const <String>{};
          // Replay Gemini's exact model parts when staying on the same model
          // and endpoint so thought signatures survive multi-turn tool calls.
          if (message['_gemini_parts'] is List &&
              message['_gemini_model'] == model &&
              (apiBase == null || message['_gemini_api_base'] == apiBase)) {
            add(
              'model',
              _maps(message['_gemini_parts'])
                  .map((p) => Map<String, dynamic>.from(p))
                  .toList(),
            );
            continue;
          }
          final parts = _textParts(content);
          for (final call in _maps(message['tool_calls'] ?? const [])) {
            final function = call['function'];
            if (function is! Map) {
              throw const FormatException('Invalid function call in history.');
            }
            final callId = call['id']?.toString();
            parts.add({
              'functionCall': {
                if (callId != null &&
                    callId.isNotEmpty &&
                    !syntheticCallIds.contains(callId))
                  'id': callId,
                'name': function['name'],
                'args': _arguments(function['arguments']),
              },
            });
          }
          add('model', parts);
        default:
          throw const FormatException('Unsupported conversation role.');
      }
    }

    final tools = body['tools'];
    final temp = body['temperature'];
    return {
      if (system.isNotEmpty)
        'systemInstruction': {
          'parts': [
            {'text': system.join('\n\n')},
          ],
        },
      'contents': contents,
      if (tools != null)
        'tools': [
          {
            'functionDeclarations': [
              for (final tool in _maps(tools)) _tool(tool),
            ],
          },
        ],
      if (tools != null && body['tool_choice'] != null)
        'toolConfig': {
          'functionCallingConfig': {
            'mode': _toolMode(body['tool_choice']),
          },
        },
      if (temp != null)
        'generationConfig': {
          'temperature': temp,
        },
    };
  }

  static Map<String, dynamic> reply(
    Map<String, dynamic> response,
    String model, {
    String? apiBase,
  }) {
    if (response['error'] != null) {
      throw const FormatException('Provider did not complete the response.');
    }
    final candidates = response['candidates'];
    if (candidates is! List || candidates.isEmpty || candidates.first is! Map) {
      final feedback = response['promptFeedback'];
      if (feedback is Map && feedback['blockReason'] != null) {
        throw const FormatException('The model declined to answer.');
      }
      throw const FormatException('Empty response from provider.');
    }
    final first = candidates.first as Map;
    final finishReason = first['finishReason']?.toString();
    if (finishReason == 'MAX_TOKENS') {
      throw const FormatException(
        'The reply hit the output limit before it finished. '
        'Ask a narrower question.',
      );
    }
    if (finishReason == 'SAFETY' ||
        finishReason == 'RECITATION' ||
        finishReason == 'PROHIBITED_CONTENT' ||
        finishReason == 'BLOCKLIST' ||
        finishReason == 'SPII') {
      throw const FormatException('The model declined to answer.');
    }

    final content = first['content'];
    if (content is! Map) {
      throw const FormatException('Empty response from provider.');
    }
    final rawParts = content['parts'];
    if (rawParts is! List) {
      throw const FormatException('Empty response from provider.');
    }
    final parts = _maps(rawParts)
        .map((p) => Map<String, dynamic>.from(p))
        .toList();

    final text = <String>[];
    final calls = <Map<String, dynamic>>[];
    final syntheticCallIds = <String>[];
    for (final part in parts) {
      // Thinking summaries carry `thought: true`; keep them in `_gemini_parts`
      // for replay, but never show them as the assistant's final answer.
      if (part['thought'] == true) continue;
      if (part['text'] is String) {
        text.add(part['text'] as String);
      }
      final fc = part['functionCall'];
      if (fc is Map) {
        final name = fc['name'];
        if (name is! String || name.isEmpty) {
          throw const FormatException(
            'Provider returned an invalid function call.',
          );
        }
        final rawId = fc['id']?.toString();
        final hasOriginalId = rawId != null && rawId.isNotEmpty;
        final id = hasOriginalId ? rawId : 'gemini_call_${calls.length}';
        if (!hasOriginalId) syntheticCallIds.add(id);
        calls.add({
          'id': id,
          'type': 'function',
          'function': {
            'name': name,
            'arguments': switch (fc['args']) {
              final Map args => jsonEncode(args),
              null => '{}',
              final other => jsonEncode(other),
            },
          },
        });
      }
    }

    if (text.every((part) => part.trim().isEmpty) && calls.isEmpty) {
      throw const FormatException('Empty response from provider.');
    }

    return {
      'role': 'assistant',
      'content': text.join('\n'),
      if (calls.isNotEmpty) 'tool_calls': calls,
      if (syntheticCallIds.isNotEmpty)
        '_gemini_synthetic_call_ids': syntheticCallIds,
      '_gemini_parts': parts,
      '_gemini_model': model,
      '_gemini_api_base': ?apiBase,
    };
  }

  static List<Map<String, dynamic>> _textParts(Object? content) {
    if (content is List) {
      final out = <Map<String, dynamic>>[];
      for (final block in _maps(content)) {
        if (block['text'] is String && (block['text'] as String).isNotEmpty) {
          out.add({'text': block['text'] as String});
        }
      }
      return out;
    }
    final text = _text(content);
    return text.isEmpty
        ? <Map<String, dynamic>>[]
        : [
            {'text': text},
          ];
  }

  static String _text(Object? content) {
    if (content == null) return '';
    if (content is String) return content;
    throw const FormatException('Unsupported message content.');
  }

  static Map<String, dynamic> _arguments(Object? arguments) {
    if (arguments is Map) return arguments.cast<String, dynamic>();
    if (arguments is String && arguments.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(arguments);
        if (decoded is Map) return decoded.cast<String, dynamic>();
      } on FormatException {
        // Falls through to empty args so recorded tool errors still replay.
      }
    }
    return <String, dynamic>{};
  }

  static Map<String, dynamic> _toolResponseObject(Object? content) {
    if (content is Map) return content.cast<String, dynamic>();
    final s = content?.toString() ?? '';
    if (s.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(s);
        if (decoded is Map) return decoded.cast<String, dynamic>();
      } on FormatException {
        // Plain text tool output; wrap below.
      }
    }
    return {'result': s};
  }

  static Map<String, dynamic> _tool(Map tool) {
    final function = tool['function'];
    if (tool['type'] != 'function' || function is! Map) {
      throw const FormatException('Only function tools are supported.');
    }
    return {
      'name': function['name'],
      'description': function['description']?.toString() ?? '',
      'parametersJsonSchema': _normalizeSchema(function['parameters']),
    };
  }

  /// Normalizes JSON Schema constructs that Gemini rejects — notably
  /// array-valued `type` declarations such as `['number', 'null']` — into
  /// `anyOf` unions while preserving every other schema keyword recursively.
  static Map<String, dynamic> _normalizeSchema(Object? schema) {
    if (schema is! Map) {
      return const {'type': 'object', 'properties': <String, dynamic>{}};
    }
    final out = <String, dynamic>{};
    List<String>? unionTypes;
    for (final entry in schema.entries) {
      final key = entry.key.toString();
      final value = entry.value;
      if (key == 'type' && value is List) {
        final types = value
            .map((t) => t?.toString() ?? '')
            .where((t) => t.isNotEmpty)
            .toSet()
            .toList();
        if (types.length == 1) {
          out['type'] = types.single;
        } else if (types.length > 1) {
          unionTypes = types;
        }
      } else if (key == 'properties' && value is Map) {
        out[key] = {
          for (final prop in value.entries)
            prop.key.toString(): _normalizeSchema(prop.value),
        };
      } else if (key == 'items' && value is Map) {
        out[key] = _normalizeSchema(value);
      } else if ((key == 'anyOf' || key == 'oneOf' || key == 'allOf') &&
          value is List) {
        out[key] = [
          for (final item in value)
            item is Map ? _normalizeSchema(item) : item,
        ];
      } else if (key == 'additionalProperties' && value is Map) {
        out[key] = _normalizeSchema(value);
      } else {
        out[key] = value;
      }
    }
    if (unionTypes != null) {
      final branches = [
        for (final t in unionTypes) <String, dynamic>{'type': t},
      ];
      if (out['anyOf'] is List) {
        out['anyOf'] = [...(out['anyOf'] as List), ...branches];
      } else {
        out['anyOf'] = branches;
      }
    }
    return out;
  }

  static String _toolMode(Object? choice) => switch (choice) {
    'required' => 'ANY',
    'none' => 'NONE',
    _ => 'AUTO',
  };

  static Iterable<Map> _maps(Object? value) sync* {
    if (value is! List) {
      throw const FormatException('Provider returned an invalid list.');
    }
    for (final item in value) {
      if (item is! Map) {
        throw const FormatException('Provider returned an invalid item.');
      }
      yield item;
    }
  }
}
