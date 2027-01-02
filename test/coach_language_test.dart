// Coach + briefing replies follow the app language: one closing line on every
// prompt, nothing else changes, and a cached briefing in another language is
// stale.
import 'dart:async';

import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/ai/briefing.dart';
import 'package:openstrap_edge/ai/briefing_engine.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart';
import 'package:openstrap_edge/coach/coach_prompt.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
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
  'ar': 'Arabic',
  'de': 'German',
  'es': 'Spanish',
  'fr': 'French',
  'it': 'Italian',
  'hi': 'Hindi',
  'ru': 'Russian',
  'zh': 'Chinese',
  'th': 'Thai',
  'pt': 'Brazilian Portuguese',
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
      expect(d, startsWith('Reply in ${e.value} (${e.key}).'));
      expect(d, contains('never translated'), reason: 'canonical tags');
      // Scores are named as the app's own screens name them in that language.
      final l = lookupAppLocalizations(Locale(e.key));
      expect(d, contains('"Recovery" is "${l.homeRingRecovery}"'));
      expect(d, contains('"Strain" is "${l.homeRingStrain}"'));
      expect(d, contains('"training load" is "${l.workoutTrainingLoad}"'));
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

  test('italian replies use Recupero and Sforzo, as the app does', () {
    final d = languageDirective('it');
    expect(d, contains('"Recovery" is "Recupero"'));
    expect(d, contains('"Strain" is "Sforzo"'));
    expect(d, contains('"training load" is "Carico di allenamento"'));
  });

  test('en leaves every prompt byte-identical', () {
    final coach =
        CoachEngine(config: CoachConfig(), api: _Repo(), languageCode: 'en')
            .debugSystemPrompt;
    expect(coach, startsWith(kCoachSystemPrompt));
    expect(coach, endsWith('all day-keyed data uses these local dates).'));
    expect(coach, isNot(contains('Reply in')));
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
    final at = DateTime(2026, 3, 4, 8, 30);
    final b = await engine.generate(BriefingPeriod.morning, now: at);
    expect(sys, endsWith(languageDirective('de')));
    expect(sentUser, isNot(contains('German')), reason: 'numbers unchanged');
    expect(b.lang, 'de');
    expect(briefingStale(b, 'de'), isFalse);
    expect(briefingStale(b, 'fr'), isTrue);
    final day = todayLabel(at);
    expect(BriefingStore.readAnyLanguage(BriefingPeriod.morning, day: day)?.lang,
        'de');
    // read() hides a note in another language than the one asked for.
    expect(BriefingStore.read(BriefingPeriod.morning, day: day, lang: 'de'),
        isNotNull);
    expect(BriefingStore.read(BriefingPeriod.morning, day: day, lang: 'fr'),
        isNull);
  });

  test('an older generation does not overwrite a newer note', () async {
    final at = DateTime(2026, 3, 4, 8, 30);
    final gate = Completer<String>();
    final slow = BriefingEngine(
        config: CoachConfig(),
        repo: _Repo(),
        languageCode: 'en',
        complete: ({required system, required user}) => gate.future);
    final old = slow.generate(BriefingPeriod.morning,
        now: at, wallNow: at);
    await Future<void>.delayed(Duration.zero);
    await BriefingEngine(
        config: CoachConfig(),
        repo: _Repo(),
        languageCode: 'de',
        complete: ({required system, required user}) async =>
            'Gut.\n---\n- ok').generate(BriefingPeriod.morning,
        now: at, wallNow: at.add(const Duration(minutes: 1)));
    gate.complete('Fine.\n---\n- ok');
    final r = await old;
    expect(r.lang, 'de');
    expect(
        BriefingStore.readAnyLanguage(BriefingPeriod.morning,
                day: todayLabel(at))
            ?.lang,
        'de');
  });

  test('a note saved before lang existed counts as English', () {
    final b = Briefing.fromJson({'day': '2026-01-01', 'one_liner': 'x'})!;
    expect(b.lang, isNull);
    expect(briefingStale(b, 'en'), isFalse);
    expect(briefingStale(b, 'de'), isTrue);
  });
}
