// Coach + briefing replies follow the app language: one closing line on every
// prompt, nothing else changes, and a cached briefing in another language is
// stale.
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/ai/briefing.dart';
import 'package:openstrap_edge/ai/briefing_engine.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart';
import 'package:openstrap_edge/coach/coach_prompt.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/prefs.dart';

class _Repo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getToday() async => {
        'daily': {
          'readiness': {'value': 74},
          'resting_hr': {'value': 52},
        },
        'hrv': {'rmssd': 61.2},
      };
}

const _names = {
  'de': 'German',
  'es': 'Spanish',
  'fr': 'French',
  'hi': 'Hindi',
  'ru': 'Russian',
  'zh': 'Chinese',
  'th': 'Thai',
};

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
  });

  test('directive is empty for en and unknown codes, never a guess', () {
    expect(languageDirective('en'), isEmpty);
    expect(languageDirective('xx'), isEmpty);
    expect(languageDirective(null), isEmpty);
  });

  for (final e in _names.entries) {
    test('${e.key}: appended to coach, morning, evening and journal prompts',
        () {
      final d = languageDirective(e.key);
      expect(d, contains(e.value));
      final coach = CoachEngine(
              config: CoachConfig(), api: _Repo(), languageCode: e.key)
          .debugSystemPrompt;
      expect(coach, startsWith(kCoachSystemPrompt));
      expect(coach, endsWith(d));
      for (final p in BriefingPeriod.values) {
        final s = briefingSystemPrompt(p, lang: e.key);
        expect(s, endsWith(d));
        expect(s, startsWith(briefingSystemPrompt(p)));
      }
    });
  }

  test('en leaves every prompt byte-identical', () {
    expect(
        CoachEngine(config: CoachConfig(), api: _Repo(), languageCode: 'en')
            .debugSystemPrompt,
        startsWith(kCoachSystemPrompt));
    expect(briefingSystemPrompt(BriefingPeriod.morning, lang: 'en'),
        briefingSystemPrompt(BriefingPeriod.morning));
  });

  test('engine sends the language line and the cache keys on it', () async {
    var sys = '';
    var sentUser = '';
    final engine = BriefingEngine(
      config: CoachConfig(),
      repo: _Repo(),
      languageCode: 'de',
      complete: ({required system, required user}) async {
        sys = system;
        sentUser = user;
        return 'Gut erholt.\n---\n- Erholung 74';
      },
    );
    final b = await engine.generate(BriefingPeriod.morning);
    expect(sys, endsWith(languageDirective('de')));
    expect(sentUser, isNot(contains('German')), reason: 'numbers unchanged');
    expect(b.lang, 'de');
    expect(briefingStale(b, 'de'), isFalse);
    expect(briefingStale(b, 'fr'), isTrue);
    expect(BriefingStore.read(BriefingPeriod.morning)?.lang, 'de');
  });

  test('a note saved before lang existed counts as English', () {
    final b = Briefing.fromJson({'day': '2026-01-01', 'one_liner': 'x'})!;
    expect(b.lang, isNull);
    expect(briefingStale(b, 'en'), isFalse);
    expect(briefingStale(b, 'de'), isTrue);
  });
}
