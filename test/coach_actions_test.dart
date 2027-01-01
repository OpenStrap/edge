import 'dart:convert';

// The coach's write tools, at the seam where a model's arguments meet a store.
//
// Two failure modes are worth pinning here and nowhere else:
//   • a tool that reports success and writes nothing (P2's `set_step_goal`);
//   • a tool that writes what it was asked and DESTROYS what it was not —
//     `postJournalMetrics` replaces the whole day, so logging water at lunch
//     would erase the morning's mood unless the day is merged first.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/coach/coach_actions.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';

class _FakeRepo extends LocalRepository {
  Map<String, JournalMetricValue> stored = {};
  String? wroteDay;

  @override
  Future<List<JournalFieldSpec>> getJournalFields() async => kJournalFields;

  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(String date) async =>
      Map.of(stored);

  @override
  Future<void> postJournalMetrics(
    String date,
    Map<String, JournalMetricValue> fields,
  ) async {
    wroteDay = date;
    stored = Map.of(fields);
  }
}

class _FailLastRepo extends _SplitRepo {
  _FailLastRepo(super.days);
  int writes = 0;
  int failOn = 2;

  @override
  Future<void> postJournalMetrics(
    String date,
    Map<String, JournalMetricValue> fields,
  ) async {
    if (++writes == failOn) throw StateError('locked');
    await super.postJournalMetrics(date, fields);
  }
}

class _SplitRepo extends _FakeRepo {
  _SplitRepo(this.days);
  final Map<String, Map<String, JournalMetricValue>> days;

  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(String date) async =>
      Map.of(days[date] ?? {});

  @override
  Future<void> postJournalMetrics(
    String date,
    Map<String, JournalMetricValue> fields,
  ) async {
    days[date] = Map.of(fields);
  }
}

void main() {
  group('argument coercion — the model is an untrusted caller', () {
    test('a relative word is not a date', () {
      expect(
        () => CoachActions.day('yesterday'),
        throwsA(isA<CoachActionError>()),
      );
      expect(CoachActions.day('2026-08-14'), '2026-08-14');
    });

    test('a calendar-invalid date is rejected, not silently normalized', () {
      // DateTime(2026, 2, 30) silently rolls forward to 2026-03-02 instead of
      // throwing — day() must catch that before it desyncs from epochOf().
      expect(
        () => CoachActions.day('2026-02-30'),
        throwsA(isA<CoachActionError>()),
      );
      expect(
        () => CoachActions.day('2026-13-01'),
        throwsA(isA<CoachActionError>()),
      );
      // Valid dates, including a leap day, still pass through unchanged.
      expect(CoachActions.day('2026-02-28'), '2026-02-28');
      expect(CoachActions.day('2024-02-29'), '2024-02-29');
    });

    test('an empty date means today, in LOCAL time', () {
      final now = DateTime(2026, 8, 14, 23, 30);
      expect(CoachActions.day(null, now: now), '2026-08-14');
    });

    test('a time must be a real time of day', () {
      expect(CoachActions.minuteOfDay('08:30'), 8 * 60 + 30);
      expect(() => CoachActions.minuteOfDay('25:00'),
          throwsA(isA<CoachActionError>()));
      expect(() => CoachActions.minuteOfDay('half eight'),
          throwsA(isA<CoachActionError>()));
    });

    test('a non-finite number string is not a number', () {
      expect(CoachActions.num_('NaN'), isNull);
      expect(CoachActions.num_('Infinity'), isNull);
      expect(CoachActions.num_('-Infinity'), isNull);
      expect(CoachActions.num_(' 2.5 '), 2.5);
    });

    test('local wall clock is what epochOf converts, not UTC', () {
      final sec = CoachActions.epochOf('2026-08-14', 7 * 60 + 15);
      final back = DateTime.fromMillisecondsSinceEpoch(sec * 1000);
      expect(back.hour, 7);
      expect(back.minute, 15);
      expect(back.day, 14);
    });
  });

  group('log_journal_fields', () {
    test('merges the day rather than replacing it', () async {
      final repo = _FakeRepo()
        ..stored = {'mood': const JournalMetricValue(4)};
      await CoachActions.logJournalFields(repo, {
        'date': '2026-08-14',
        'fields': {'water_ml': 1000},
      });
      expect(repo.wroteDay, '2026-08-14');
      expect(repo.stored['water_ml']?.value, 1000);
      // The morning's mood survives the afternoon's water.
      expect(repo.stored['mood']?.value, 4);
    });

    test('a 1-5 rating of zero is refused, not stored', () async {
      final repo = _FakeRepo();
      await expectLater(
        CoachActions.logJournalFields(repo, {
          'date': '2026-08-14',
          'fields': {'mood': 0},
        }),
        throwsA(isA<CoachActionError>()),
      );
      expect(repo.stored, isEmpty);
    });

    test('a mixed call writes intake to its day and the rest to the log day',
        () async {
      final days = <String, Map<String, JournalMetricValue>>{};
      final r = _SplitRepo(days);
      await CoachActions.logJournalFields(r, {
        'date': '2026-08-13',
        'intake_date': '2026-08-14',
        'fields': {'water_ml': 250, 'mood': 4},
      });
      expect(days['2026-08-14']!.keys, ['water_ml']);
      expect(days['2026-08-13']!.keys, ['mood']);
    });

    test('same day: a mixed call over the water cap writes nothing', () async {
      final days = {
        '2026-08-14': {'water_ml': const JournalMetricValue(6000)},
      };
      await expectLater(
        CoachActions.logJournalFields(_SplitRepo(days), {
          'date': '2026-08-14',
          'fields': {'mood': 4, 'water_ml': 1},
        }),
        throwsA(isA<CoachActionError>()),
      );
      expect(days['2026-08-14']!.keys, ['water_ml']);
    });

    test('a failed intake write does not double the dose on retry', () async {
      final days = <String, Map<String, JournalMetricValue>>{};
      final r = _FailLastRepo(days);
      final args = {
        'date': '2026-08-13',
        'intake_date': '2026-08-14',
        'fields': {'water_ml': 250, 'mood': 4},
      };
      await expectLater(
        CoachActions.logJournalFields(r, args),
        throwsA(isA<StateError>()),
      );
      expect(days['2026-08-13']!['mood']!.value, 4);
      await CoachActions.logJournalFields(r, args);
      expect(days['2026-08-14']!['water_ml']!.value, 250);
    });

    test('an unknown field is refused, not invented', () async {
      final repo = _FakeRepo();
      await expectLater(
        CoachActions.logJournalFields(repo, {
          'fields': {'hydration_score': 8},
        }),
        throwsA(isA<CoachActionError>()),
      );
      expect(repo.wroteDay, isNull);
    });

    test('a value past the field range is refused, not clamped', () async {
      final repo = _FakeRepo();
      await expectLater(
        CoachActions.logJournalFields(repo, {
          'fields': {'water_ml': 8000},
        }),
        throwsA(isA<CoachActionError>()),
      );
      await expectLater(
        CoachActions.logJournalFields(repo, {
          'fields': {'water_ml': -5},
        }),
        throwsA(isA<CoachActionError>()),
      );
      expect(repo.wroteDay, isNull);
    });

    test('a time only rides along on a field that carries one', () async {
      final repo = _FakeRepo();
      await CoachActions.logJournalFields(repo, {
        'date': '2026-08-14',
        'time': '21:00',
        'fields': {'caffeine_mg': 80, 'water_ml': 250},
      });
      expect(repo.stored['caffeine_mg']?.atMinuteOfDay, 21 * 60);
      expect(repo.stored['water_ml']?.atMinuteOfDay, isNull);
    });

    test('water adds to what was already logged', () async {
      final repo = _FakeRepo()
        ..stored = {
          'water_ml': const JournalMetricValue(1500),
          'caffeine_mg': const JournalMetricValue(100, atMinuteOfDay: 15 * 60),
          'mood': const JournalMetricValue(4),
        };
      await CoachActions.logJournalFields(repo, {
        'date': '2026-08-14',
        'time': '08:00',
        'fields': {'water_ml': 1000, 'caffeine_mg': 80, 'mood': 2},
      });
      expect(repo.stored['water_ml']?.value, 2500);
      expect(repo.stored['caffeine_mg']?.value, 180);
      // An earlier cup never moves the latest-dose time.
      expect(repo.stored['caffeine_mg']?.atMinuteOfDay, 15 * 60);
      // A rating is still a replace.
      expect(repo.stored['mood']?.value, 2);
    });

    test('the first intake of the day still reports its total', () async {
      final repo = _FakeRepo();
      final out = jsonDecode(await CoachActions.logJournalFields(repo, {
        'date': '2026-08-14',
        'fields': {'water_ml': 250, 'mood': 3},
      })) as Map<String, dynamic>;
      expect(out['day_totals'], {'water_ml': 250});
    });

    test('a running total past the range is refused, nothing written', () async {
      final repo = _FakeRepo()
        ..stored = {'water_ml': const JournalMetricValue(5500)};
      await expectLater(
        CoachActions.logJournalFields(repo, {
          'fields': {'water_ml': 1000},
        }),
        throwsA(isA<CoachActionError>()),
      );
      expect(repo.wroteDay, isNull);
      expect(repo.stored['water_ml']?.value, 5500);
    });
  });

  group('setStepGoal actually stores something (P2)', () {
    test('a process with no profile writer FAILS instead of pretending', () {
      final repo = LocalRepositoryImpl(getProfileMap: () => {});
      expect(repo.setStepGoal(9000), throwsA(isA<RepositoryException>()));
    });

    test('the goal reaches the writer', () async {
      Map<String, dynamic>? seen;
      final repo = LocalRepositoryImpl(
        getProfileMap: () => {'name': 'x'},
        saveProfileFields: (f) async {
          seen = f;
          return {'name': 'x', ...f};
        },
      );
      final out = await repo.setStepGoal(9000);
      expect(seen, {'step_goal': 9000});
      expect(out['step_goal'], 9000);
    });

    test('an absurd goal is refused at the boundary', () {
      final repo = LocalRepositoryImpl(
        getProfileMap: () => {},
        saveProfileFields: (f) async => f,
      );
      expect(repo.setStepGoal(3), throwsA(isA<RepositoryException>()));
      expect(repo.setStepGoal(900000), throwsA(isA<RepositoryException>()));
    });
  });
}
