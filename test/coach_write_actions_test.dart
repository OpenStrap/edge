// The coach's write tools: the confirmation names every value it stores, and
// start/end go through the app's live session, not just the session row.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/ui2/screens/coach.dart' show coachWorkoutType;
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart';
import 'package:openstrap_edge/data/local_repository.dart';

class _Repo extends LocalRepository {}

class _ToolCallClient extends http.BaseClient {
  _ToolCallClient(this.tool, this.args);
  final String tool;
  final Map<String, dynamic> args;
  int calls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final Map<String, dynamic> message = ++calls == 1
        ? {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': 'call_1',
                'function': {'name': tool, 'arguments': jsonEncode(args)},
              }
            ],
          }
        : {'role': 'assistant', 'content': 'done'};
    final body = utf8.encode(jsonEncode({
      'choices': [
        {'message': message}
      ]
    }));
    return http.StreamedResponse(Stream.value(body), 200,
        headers: {'content-type': 'application/json'});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('workout words resolve to catalogue keys', () {
    expect(coachWorkoutType('run'), 'running');
    expect(coachWorkoutType('Ride'), 'cycling');
    expect(coachWorkoutType('something else'), 'something else');
  });

  Future<({String summary, String out})> run(
    String tool,
    Map<String, dynamic> args, {
    bool ok = false,
    ({String id, bool started}) Function(String)? start,
    Future<Map<String, dynamic>?> Function(String)? stop,
  }) async {
    final config = CoachConfig();
    await config.save(model: 'm', api: CoachApi.chatCompletions);
    final engine = CoachEngine(
        config: config,
        api: _Repo(),
        client: _ToolCallClient(tool, args),
        startLiveWorkout: start,
        stopLiveWorkout: stop);
    var summary = '';
    await engine.send('go', onItem: (_) {}, onStatus: (_) {}, confirm: (r) async {
      summary = r.summary;
      return ok;
    });
    return (
      summary: summary,
      out: engine.debugHistory.firstWhere((m) => m['role'] == 'tool')['content']
          as String,
    );
  }

  test('a medication dose is in the confirmation', () async {
    final r = await run('add_medication', {
      'name': 'Paracetamol',
      'time': '22:00',
      'dose_value': 1000,
      'dose_unit': 'mg',
    });
    expect(r.summary, contains('1000 mg'));
  });

  test('food macros, portion and time are in the confirmation', () async {
    final r = await run('log_food', {
      'label': 'Oats',
      'meal': 'breakfast',
      'time': '08:30',
      'quantity': 80,
      'unit': 'g',
      'protein_g': 11,
      'sodium_mg': 5,
    });
    for (final s in ['80 g', 'time 08:30', 'protein 11 g', 'sodium 5 mg']) {
      expect(r.summary, contains(s));
    }
  });

  test('start_workout starts the live session', () async {
    String? type;
    final r = await run('start_workout', {'type': 'running'}, ok: true,
        start: (t) {
      type = t;
      return (id: 'w1', started: true);
    });
    expect(type, 'running');
    expect(jsonDecode(r.out), {'workout_id': 'w1'});
  });

  test('end_workout finishes the live session', () async {
    final r = await run('end_workout', {'workout_id': 'w1'}, ok: true,
        stop: (id) async => {'workout_id': id, 'ended': true});
    expect(jsonDecode(r.out), {'workout_id': 'w1', 'ended': true});
  });
}
