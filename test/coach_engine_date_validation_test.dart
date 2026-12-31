// log_journal / log_period were the only two date-taking coach tools
// implemented inline in CoachEngine._runTool, and the only two that skipped
// CoachActions.day() — every sibling tool (log_food, log_journal_fields,
// add_completed_workout, mark_medication) already routes through it. A model
// sending a missing or relative date ("today", "yesterday") interpolated
// straight into the write, silently keying a journal/cycle_log row under a
// string nothing else can ever read back (CoachActions.day's own doc comment
// names this exact failure mode).

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openstrap_edge/ai/briefing.dart' show BriefingStore;
import 'package:openstrap_edge/coach/coach_actions.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/prefs.dart';

class _FakeRepo extends LocalRepository {
  String? journalDate;
  List<String>? journalTags;
  String? journalNote;
  String? cycleDate;
  final List<Map<String, dynamic>> journal = [];

  @override
  Future<List<Map<String, dynamic>>> getJournal({String range = '30d'}) async =>
      journal;

  @override
  Future<void> postJournal(String date, List<String> tags, String note) async {
    journalDate = date;
    journalTags = tags;
    journalNote = note;
  }

  @override
  Future<void> postCycleLog(String date, {String kind = 'start', String? note}) async {
    cycleDate = date;
  }
}

/// Replies once with a single tool call, then a plain assistant message so
/// the loop terminates.
class _ToolCallClient extends http.BaseClient {
  _ToolCallClient(this.toolName, this.args);
  final String toolName;
  final Map<String, dynamic> args;
  int calls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    calls++;
    final Map<String, dynamic> message = calls == 1
        ? {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': 'call_1',
                'function': {'name': toolName, 'arguments': jsonEncode(args)},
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
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<CoachEngine> run(String tool, Map<String, dynamic> args, _FakeRepo repo) async {
    final config = CoachConfig();
    await config.save(model: 'm', api: CoachApi.chatCompletions);
    final engine = CoachEngine(
      config: config,
      api: repo,
      client: _ToolCallClient(tool, args),
    );
    await engine.send('log it', onItem: (_) {}, onStatus: (_) {}, confirm: (_) async => true);
    return engine;
  }

  group('log_journal', () {
    test('a well-formed date is written verbatim', () async {
      final repo = _FakeRepo();
      await run('log_journal', {'date': '2026-08-14', 'note': 'x'}, repo);
      expect(repo.journalDate, '2026-08-14');
    });

    test('a missing date defaults to today, not the literal "null"', () async {
      final repo = _FakeRepo();
      await run('log_journal', {'note': 'x'}, repo);
      expect(repo.journalDate, isNotNull);
      expect(repo.journalDate, isNot('null'));
      expect(RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(repo.journalDate!), isTrue);
    });

    test('a relative date is rejected, never written', () async {
      final repo = _FakeRepo();
      final engine = await run('log_journal', {'date': 'yesterday', 'note': 'x'}, repo);
      expect(repo.journalDate, isNull);
      final toolResult = engine.debugHistory.firstWhere((m) => m['role'] == 'tool');
      expect(toolResult['content'], contains('is not a day'));
    });

    // postJournal replaces the day's whole row, so writing only what this
    // utterance carried erased the tags and note already logged that day.
    test('merges into what the day already holds', () async {
      final repo = _FakeRepo()
        ..journal.addAll([
          {'date': '2026-08-13', 'tags': ['other-day'], 'note': 'not this one'},
          {
            'date': '2026-08-14',
            'tags': ['alcohol', 'late_meal'],
            'note': 'dinner out',
          },
        ]);
      await run('log_journal', {
        'date': '2026-08-14',
        'tags': ['caffeine', 'alcohol'],
        'note': 'coffee in the afternoon',
      }, repo);
      expect(repo.journalTags, ['alcohol', 'late_meal', 'caffeine']);
      expect(repo.journalNote, 'dinner out\ncoffee in the afternoon');
    });

    // the bedtime "log your day" nudge reads this flag to skip tonight
    test('logging today marks the journal done, an old day does not',
        () async {
      await Prefs.ensureLoaded();
      final today = todayLabel();
      BriefingStore.markJournalDone(today);
      await run('log_journal', {'date': '2026-08-14', 'note': 'x'}, _FakeRepo());
      // an old day must not overwrite today's mark
      expect(BriefingStore.journalDoneToday(today), isTrue);
      Prefs.setString('ai.journal_done_day', '');
      final repo = _FakeRepo();
      await run('log_journal', {'note': 'x'}, repo);
      expect(BriefingStore.journalDoneToday(repo.journalDate), isTrue);
    });
  });

  test('log_journal_fields request carries the resolved day', () async {
    await Prefs.ensureLoaded();
    // 1440 puts the log day on yesterday at every hour
    Prefs.logDayRolloverMax = 1440;
    addTearDown(() {
      Prefs.logDayRolloverMax = 360;
      Prefs.setInt(Prefs.logDayRolloverMin, 0);
    });
    Prefs.setInt(Prefs.logDayRolloverMin, 1440);
    final args = {
      'fields': {'mood': 4}
    };
    final want = CoachActions.journalFieldsDay(args, 1440);
    ActionRequest? seen;
    final config = CoachConfig();
    await config.save(model: 'm', api: CoachApi.chatCompletions);
    final engine = CoachEngine(
        config: config,
        api: _FakeRepo(),
        client: _ToolCallClient('log_journal_fields', args));
    await engine.send('log it',
        onItem: (_) {},
        onStatus: (_) {},
        confirm: (r) async {
          seen = r;
          return false;
        });
    expect(seen?.args['date'], want);
  });

  test('a model-supplied intake_date never reaches the request', () async {
    await Prefs.ensureLoaded();
    final args = {
      'fields': {'water_ml': 250},
      'intake_date': '1999-01-01'
    };
    ActionRequest? seen;
    final config = CoachConfig();
    await config.save(model: 'm', api: CoachApi.chatCompletions);
    final engine = CoachEngine(
        config: config,
        api: _FakeRepo(),
        client: _ToolCallClient('log_journal_fields', args));
    await engine.send('log it',
        onItem: (_) {},
        onStatus: (_) {},
        confirm: (r) async {
          seen = r;
          return false;
        });
    expect(seen?.args.containsKey('intake_date'), isFalse);
  });

  test('a mixed log_journal_fields confirmation names the intake day',
      () async {
    await Prefs.ensureLoaded();
    Prefs.logDayRolloverMax = 1440;
    addTearDown(() {
      Prefs.logDayRolloverMax = 360;
      Prefs.setInt(Prefs.logDayRolloverMin, 0);
    });
    Prefs.setInt(Prefs.logDayRolloverMin, 1440);
    final args = {
      // padded key: the writer trims it, so the summary must too
      'fields': {'mood': 4, ' water_ml ': 250}
    };
    ActionRequest? seen;
    final config = CoachConfig();
    await config.save(model: 'm', api: CoachApi.chatCompletions);
    final engine = CoachEngine(
        config: config,
        api: _FakeRepo(),
        client: _ToolCallClient('log_journal_fields', args));
    await engine.send('log it',
        onItem: (_) {},
        onStatus: (_) {},
        confirm: (r) async {
          seen = r;
          return false;
        });
    expect(seen?.summary,
        contains('water ml 250 for ${CoachActions.day(null)}'));
    expect(seen?.summary, contains('mood 4 for '));
    // the model's args map is not mutated
    expect(args.containsKey('intake_date'), isFalse);
  });

  group('log_period', () {
    test('a well-formed date is written verbatim', () async {
      final repo = _FakeRepo();
      await run('log_period', {'date': '2026-08-14'}, repo);
      expect(repo.cycleDate, '2026-08-14');
    });

    test('a missing date defaults to today, not the literal "null"', () async {
      final repo = _FakeRepo();
      await run('log_period', <String, dynamic>{}, repo);
      expect(repo.cycleDate, isNotNull);
      expect(repo.cycleDate, isNot('null'));
      expect(RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(repo.cycleDate!), isTrue);
    });

    test('a relative date is rejected, never written', () async {
      final repo = _FakeRepo();
      final engine = await run('log_period', {'date': 'today'}, repo);
      expect(repo.cycleDate, isNull);
      final toolResult = engine.debugHistory.firstWhere((m) => m['role'] == 'tool');
      expect(toolResult['content'], contains('is not a day'));
    });
  });

test('add_calendar_event summary shows local time for a Z timestamp', () async {
  final args = {
    'title': 'Recovery',
    'start': '2026-12-20T21:30:00Z',
    'end': '2026-12-20T22:30:00Z',
    'note': 'Recovery was 34%',
  };
  ActionRequest? seen;
  final config = CoachConfig();
  await config.save(model: 'm', api: CoachApi.chatCompletions);
  final engine = CoachEngine(
      config: config,
      api: _FakeRepo(),
      client: _ToolCallClient('add_calendar_event', args));
  await engine.send('add it',
      onItem: (_) {},
      onStatus: (_) {},
      confirm: (r) async {
        seen = r;
        return false;
      });
  final local = DateTime.utc(2026, 12, 20, 21, 30).toLocal().toString().substring(0, 16);
  expect(seen?.summary, contains('on $local '));
  // The note is written into the event, so it is approved with it.
  expect(seen?.summary, contains('Recovery was 34%'));
});
}
