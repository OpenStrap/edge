import 'dart:convert';

/// Converts the Coach's canonical chat history to the Anthropic Messages API
/// and back. HTTP, tool execution, and persistence remain owned by CoachEngine.
/// https://docs.anthropic.com/en/api/messages
class CoachMessages {
  /// The `anthropic-version` header every Messages API request carries.
  static const String kApiVersion = '2023-06-01';

  /// Sent on every request: the Messages API requires `max_tokens` and has no
  /// server-side default. 4096 fits every current Claude model's output limit
  /// and is far above what one coach reply or briefing uses.
  static const int kMaxTokens = 4096;

  static Map<String, dynamic> request(Map<String, dynamic> body) {
    final system = <String>[];
    final messages = <Map<String, dynamic>>[];

    // The API rejects two consecutive turns with the same role, and wants every
    // tool_result of one assistant turn in a single user turn, so blocks are
    // appended to the previous turn when the role repeats.
    void add(String role, List<Map<String, dynamic>> blocks) {
      if (blocks.isEmpty) return;
      if (messages.isNotEmpty && messages.last['role'] == role) {
        (messages.last['content'] as List).addAll(blocks);
      } else {
        messages.add({'role': role, 'content': blocks});
      }
    }

    for (final message in _maps(body['messages'])) {
      final role = message['role'];
      final content = message['content'];
      switch (role) {
        case 'system':
        case 'developer':
          // Top-level `system`, not a turn.
          final text = _text(content);
          if (text.trim().isNotEmpty) system.add(text);
        case 'user':
          add('user', _blocks(content));
        case 'tool':
          add('user', [
            {
              'type': 'tool_result',
              'tool_use_id': message['tool_call_id'],
              'content': content is String ? content : jsonEncode(content),
            },
          ]);
        case 'assistant':
          final blocks = _blocks(content);
          for (final call in _maps(message['tool_calls'] ?? const [])) {
            final function = call['function'];
            if (function is! Map) {
              throw const FormatException('Invalid function call in history.');
            }
            blocks.add({
              'type': 'tool_use',
              'id': call['id'],
              'name': function['name'],
              'input': _arguments(function['arguments']),
            });
          }
          add('assistant', blocks);
        default:
          throw const FormatException('Unsupported conversation role.');
      }
    }

    final tools = body['tools'];
    return {
      'model': body['model'] as String? ?? '',
      'max_tokens': kMaxTokens,
      if (system.isNotEmpty) 'system': system.join('\n\n'),
      'messages': messages,
      if (body['temperature'] != null) 'temperature': body['temperature'],
      if (tools != null)
        'tools': [for (final tool in _maps(tools)) _tool(tool)],
      if (tools != null && body['tool_choice'] != null)
        'tool_choice': _toolChoice(body['tool_choice']),
    };
  }

  static Map<String, dynamic> reply(Map<String, dynamic> response) {
    if (response['type'] == 'error' || response['error'] != null) {
      throw const FormatException('Provider did not complete the response.');
    }
    // Cut off at max_tokens: the text is partial and a tool_use may be
    // incomplete, so never store it as a finished answer (as Responses treats
    // an incomplete status).
    if (response['stop_reason'] == 'max_tokens') {
      throw const FormatException(
        'The reply hit the output limit before it finished. '
        'Ask a narrower question.',
      );
    }
    final text = <String>[];
    final calls = <Map<String, dynamic>>[];
    for (final block in _maps(response['content'])) {
      switch (block['type']) {
        case 'text':
          if (block['text'] is String) text.add(block['text'] as String);
        case 'tool_use':
          if (block['id'] is! String ||
              (block['id'] as String).isEmpty ||
              block['name'] is! String ||
              (block['name'] as String).isEmpty) {
            throw const FormatException(
              'Provider returned an invalid function call.',
            );
          }
          calls.add({
            'id': block['id'],
            'type': 'function',
            'function': {
              'name': block['name'],
              // Only a real object becomes arguments. A missing or null input
              // stays empty, so the engine's argument guard rejects it for any
              // tool that needs arguments instead of running it with defaults.
              'arguments': switch (block['input']) {
                final Map input => jsonEncode(input),
                null => '',
                final other => jsonEncode(other),
              },
            },
          });
        case 'thinking':
        case 'redacted_thinking':
          break; // Not requested; never rendered as an answer if a proxy adds it.
        default:
          throw const FormatException(
            'Provider returned an unsupported content block.',
          );
      }
    }
    if (text.every((part) => part.trim().isEmpty) && calls.isEmpty) {
      throw FormatException(
        response['stop_reason'] == 'refusal'
            ? 'The model declined to answer.'
            : 'Empty response from provider.',
      );
    }
    return {
      'role': 'assistant',
      'content': text.join('\n'),
      if (calls.isNotEmpty) 'tool_calls': calls,
    };
  }

  /// Text blocks for a canonical `content`. An empty string becomes no block
  /// at all: the API rejects empty text blocks.
  static List<Map<String, dynamic>> _blocks(Object? content) {
    if (content is List) {
      return [
        for (final block in _maps(content)) block.cast<String, dynamic>(),
      ];
    }
    final text = _text(content);
    return text.isEmpty
        ? <Map<String, dynamic>>[]
        : [
            {'type': 'text', 'text': text},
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
        // Falls through: the engine already answered this call with an error.
      }
    }
    // A malformed call the engine already answered with an error result still
    // needs a tool_use for that result to point at, or the turn can't be sent.
    return <String, dynamic>{};
  }

  static Map<String, dynamic> _tool(Map tool) {
    final function = tool['function'];
    if (tool['type'] != 'function' || function is! Map) {
      throw const FormatException('Only function tools are supported.');
    }
    return {
      'name': function['name'],
      if (function['description'] != null)
        'description': function['description'],
      'input_schema':
          function['parameters'] ?? const {'type': 'object', 'properties': {}},
    };
  }

  static Map<String, dynamic> _toolChoice(Object? choice) => switch (choice) {
    'required' => {'type': 'any'},
    'none' => {'type': 'none'},
    _ => {'type': 'auto'},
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
