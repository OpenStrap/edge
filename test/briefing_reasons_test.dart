// The morning "why": deterministic reasons from the user's own history, fed to
// the model as the only causes it may mention. Association wording only.
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:openstrap_edge/ai/ai_prefs.dart';
import 'package:openstrap_edge/ai/briefing.dart';
import 'package:openstrap_edge/ai/briefing_engine.dart';
import 'package:openstrap_edge/ai/briefing_reasons.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart' show CoachException;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/prefs.dart';

class _RefusingStore extends SharedPreferencesStorePlatform {
  @override
  Future<bool> clear() async => false;
  @override
  Future<Map<String, Object>> getAll() async => {};
  @override
  Future<bool> remove(String key) async => false;
  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      false;
}

final _now = DateTime(2026, 12, 5, 9);

/// 20 days of ordinary values with a little wobble (so the MAD is not zero).
List<double> _hist(double mid, double wobble, [int n = 20]) =>
    [for (var i = 0; i < n; i++) mid + (i % 3 - 1) * wobble];

class _Repo extends LocalRepository {
  final Map<String, List<double>> hist; // chart name -> prior days
  final double? strainYesterday;
  final double? alcohol;
  final bool withholdRecovery;
  final bool journalThrows;
  _Repo({
    this.journalThrows = false,
    this.hist = const {},
    this.strainYesterday,
    this.alcohol,
    this.withholdRecovery = false,
  });

  @override
  Future<Map<String, dynamic>> getToday() async => {
        'daily': {
          'readiness': {'value': 52},
          'resting_hr': {'value': 61},
        },
        'hrv': {'rmssd': 38.0},
        'status': {
          'overnight_day': todayLabel(_now),
          'overnight_state': withholdRecovery ? 'building' : 'ready',
        },
      };

  @override
  Future<Map<String, dynamic>> getDaySleep(String date) async =>
      {'has_sleep': true, 'duration_min': 320};

  @override
  Future<Map<String, dynamic>> getChart(String metric,
      {int? from, int? to, Set<String> signals = const {}}) async {
    final h = [...?hist[metric]];
    final pts = <Map<String, dynamic>>[];
    for (var i = 0; i < h.length; i++) {
      final d = DateTime(_now.year, _now.month, _now.day - h.length - 1 + i, 12);
      pts.add({'t': d.millisecondsSinceEpoch ~/ 1000, 'v': h[i]});
    }
    // the charts carry today's own point too; history is strictly before it
    if (h.isNotEmpty && metric != 'strain') {
      final d = DateTime(_now.year, _now.month, _now.day, 7);
      pts.add({'t': d.millisecondsSinceEpoch ~/ 1000, 'v': h.last});
    }
    if (metric == 'strain' && strainYesterday != null) {
      final d = DateTime(_now.year, _now.month, _now.day - 1, 12);
      pts.add({'t': d.millisecondsSinceEpoch ~/ 1000, 'v': strainYesterday});
    }
    return {'points': pts};
  }

  @override
  Future<Map<String, JournalMetricValue>> getJournalMetrics(String date) async =>
      journalThrows
          ? throw StateError('journal db')
          : {if (alcohol != null) 'alcohol_units': JournalMetricValue(alcohol!)};
}

_Repo _week({double? alcohol, bool withhold = false, double strain = 18.5}) =>
    _Repo(
      hist: {
        'strain': _hist(11, 1),
        'sleep': _hist(425, 15),
        'hrv': _hist(55, 3),
        'resting_hr': _hist(54, 1),
        'recovery': _hist(70, 5),
      },
      strainYesterday: strain,
      alcohol: alcohol,
      withholdRecovery: withhold,
    );

/// Today's own readings sit at the user's usual; only yesterday's strain is high.
class _FlipRepo extends _Repo {
  _FlipRepo(Future<void> Function() flip)
      : _flip = flip,
        super(
          hist: {
            'strain': _hist(11, 1),
            'sleep': _hist(320, 15),
            'hrv': _hist(38, 3),
            'resting_hr': _hist(61, 1),
          },
          strainYesterday: 18.5,
          alcohol: 2,
        );
  Future<void> Function()? _flip;
  @override
  Future<Map<String, dynamic>> getToday() async {
    final f = _flip;
    _flip = null;
    if (f != null) await f();
    return super.getToday();
  }
}

_Repo _calm({double? alcohol}) => _Repo(
      hist: {
        'strain': _hist(11, 1),
        'sleep': _hist(320, 15),
        'hrv': _hist(38, 3),
        'resting_hr': _hist(61, 1),
      },
      strainYesterday: 18.5,
      alcohol: alcohol,
    );

const _causal = r'because|caused|due to|led to|result of|reason is';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload(); // same instance the engine's AiPrefs.load sees
  });

  test('golden: fixture week lists strongest three, numbers verbatim', () async {
    final inputs = await collectBriefingInputs(
        _week(alcohol: 2), BriefingPeriod.morning,
        now: _now, wallNow: _now, journalReasons: true);
    final r = inputs[kReasonsKey] as List;
    expect(r.length, kMaxReasons, reason: 'capped');
    // the three largest distances from usual; alcohol (fixed 2.0) ranks below
    // sleep and resting HR z-scores are a one-ulp near-tie: order is not asserted
    expect(r, unorderedEquals([
      'strain yesterday: 18.5, above your usual 11',
      'time asleep: 320 min, below your usual 425 min',
      'resting heart rate: 61 bpm, above your usual 54 bpm',
    ]));
    expect(
        briefingReasons(
          sleepMin: (value: 320, history: _hist(425, 15)),
          hrv: (value: 38, history: _hist(55, 3)),
          restingHr: (value: 61, history: _hist(54, 1)),
        ).map((x) => x.text),
        unorderedEquals([
          'time asleep: 320 min, below your usual 425 min',
          'HRV: 38 ms, below your usual 55 ms',
          'resting heart rate: 61 bpm, above your usual 54 bpm',
        ]));
  });

  test('journal reasons are absent when the opt-in is off', () async {
    final off = await collectBriefingInputs(
        _calm(alcohol: 2), BriefingPeriod.morning,
        now: _now, wallNow: _now);
    expect((off[kReasonsKey] as List? ?? const []).join(' '),
        isNot(contains('alcohol')));
    final on = await collectBriefingInputs(
        _calm(alcohol: 2), BriefingPeriod.morning,
        now: _now, wallNow: _now, journalReasons: true);
    expect((on[kReasonsKey] as List).join(' '), contains('alcohol'));
    // opted in but nothing logged: no line, not "0 units"
    final none = await collectBriefingInputs(
        _calm(), BriefingPeriod.morning,
        now: _now, wallNow: _now, journalReasons: true);
    expect((none[kReasonsKey] as List).join(' '), isNot(contains('alcohol')));
  });

  test('an ordinary day has no reasons block and the prompt has none', () async {
    final inputs = await collectBriefingInputs(
        _Repo(hist: {
          'strain': _hist(11, 1),
          'sleep': _hist(320, 15),
          'hrv': _hist(38, 3),
          'resting_hr': _hist(61, 1),
        }, strainYesterday: 11),
        BriefingPeriod.morning,
        now: _now, wallNow: _now);
    expect(inputs.containsKey(kReasonsKey), isFalse);
    expect(buildBriefingUserPrompt(BriefingPeriod.morning, 'd', inputs, 'morning'),
        isNot(contains('reasons')));
  });

  test('under 14 days of history lists nothing', () {
    expect(
        briefingReasons(
          strainYesterday: (value: 18.5, history: _hist(11, 1, 13)),
          sleepMin: (value: 320, history: _hist(425, 15, 5)),
        ),
        isEmpty);
  });

  test('recovery withheld: no reasons block at all', () async {
    final inputs = await collectBriefingInputs(
        _week(withhold: true), BriefingPeriod.morning,
        now: _now, wallNow: _now);
    expect(inputs.containsKey('readiness'), isFalse);
    expect(inputs.containsKey(kReasonsKey), isFalse);
  });

  test('prompt carries the block, the rule, and no wording of cause', () async {
    final inputs = await collectBriefingInputs(
        _calm(alcohol: 2), BriefingPeriod.morning,
        now: _now, wallNow: _now, journalReasons: true);
    final user =
        buildBriefingUserPrompt(BriefingPeriod.morning, 'd', inputs, 'morning');
    final lines = (inputs[kReasonsKey] as List).cast<String>();
    expect(user, contains('reasons (came with this reading'));
    for (final l in lines) {
      expect(user, contains('- $l'));
      expect(l, isNot(matches(RegExp(_causal, caseSensitive: false))));
    }
    // nothing after the header beyond the listed lines: no unlisted candidate
    final tail = user.split('reasons (').last.split('\n').skip(1);
    expect(tail.where((l) => l.trim().isNotEmpty).toList(),
        [for (final l in lines) '- $l']);
    final sys = briefingSystemPrompt(BriefingPeriod.morning);
    expect(sys, contains('using ONLY those lines'));
    expect(sys, contains('say nothing about why'));
    expect(sys, contains('Reasons never override the band'));
    expect(user.toLowerCase(), isNot(contains('stress')));
  });

  test('cache goes stale when the journal toggle flips', () {
    final b = Briefing(
        day: 'd',
        period: BriefingPeriod.morning,
        oneLiner: 'x',
        breakdownMd: '',
        generatedAtMs: 0,
        inputs: const {},
        lang: 'en',
        journalReasons: false);
    expect(briefingStale(b, 'en'), isFalse);
    expect(briefingStale(b, 'en', journalReasons: true), isTrue);
    expect(Briefing.fromJson(b.toJson())!.journalReasons, isFalse);
  });

  test('journal reasons default OFF and persist', () async {
    expect((await AiPrefs.load()).journalReasons, isFalse);
    await AiPrefs.setJournalReasons(true);
    expect((await AiPrefs.load()).journalReasons, isTrue);
  });

  test('zero-MAD history abstains instead of falling back to mean/SD', () {
    // 12 identical days + 8 varied: MAD 0, SD > 0.
    final flat = [for (var i = 0; i < 20; i++) i < 12 ? 11.0 : 11.0 + i];
    expect(briefingReasons(strainYesterday: (value: 30, history: flat)),
        isEmpty);
  });

  test('a failing journal read keeps the health-series reasons', () async {
    final inputs = await collectBriefingInputs(
        _Repo(
            hist: {
              'strain': _hist(11, 1),
              'sleep': _hist(320, 15),
              'hrv': _hist(38, 3),
              'resting_hr': _hist(61, 1),
            },
            strainYesterday: 18.5,
            journalThrows: true),
        BriefingPeriod.morning,
        now: _now,
        wallNow: _now,
        journalReasons: true);
    final r = (inputs[kReasonsKey] as List).join(' ');
    expect(r, contains('strain yesterday'));
    expect(r, isNot(contains('alcohol')));
  });

  test('the toggle only stales the morning note', () {
    Briefing mk(BriefingPeriod p) => Briefing(
        day: 'd',
        period: p,
        oneLiner: 'x',
        breakdownMd: '',
        generatedAtMs: 0,
        inputs: const {},
        lang: 'en');
    expect(
        briefingStale(mk(BriefingPeriod.evening), 'en', journalReasons: true),
        isFalse);
    expect(
        briefingStale(mk(BriefingPeriod.morning), 'en', journalReasons: true),
        isTrue);
  });

  test('setJournalReasons reports the write and the sync read follows',
      () async {
    expect(AiPrefs.journalReasonsNow(), isFalse);
    expect(await AiPrefs.setJournalReasons(true), isTrue);
    expect(AiPrefs.journalReasonsNow(), isTrue);
    final a = AiPrefs.setJournalReasons(true);
    final b = AiPrefs.setJournalReasons(false);
    await Future.wait([a, b]);
    expect((await AiPrefs.load()).journalReasons, isFalse,
        reason: 'last call wins');
  });

  test('opt-in flipped mid-generation: the stored note matches the setting',
      () async {
    await AiPrefs.setJournalReasons(true);
    var calls = 0;
    final engine = BriefingEngine(
      config: CoachConfig(),
      repo: _calm(alcohol: 2),
      languageCode: 'en',
      complete: ({required system, required user}) async {
        if (++calls == 1) await AiPrefs.setJournalReasons(false);
        return 'Ok.\n---\n- fine';
      },
    );
    final b = await engine.generate(BriefingPeriod.morning,
        now: _now, wallNow: _now);
    expect(calls, 2);
    expect(b.journalReasons, isFalse);
    expect(
        BriefingStore.readAnyLanguage(BriefingPeriod.morning,
                day: todayLabel(_now))
            ?.journalReasons,
        isFalse);
  });

  test('opt-in flipping on both passes still stores a note, marked with the '
      'setting it was built under', () async {
    await AiPrefs.setJournalReasons(true);
    var calls = 0;
    final engine = BriefingEngine(
      config: CoachConfig(),
      repo: _calm(alcohol: 2),
      languageCode: 'en',
      complete: ({required system, required user}) async {
        await AiPrefs.setJournalReasons((++calls).isEven);
        return 'Ok.\n---\n- fine';
      },
    );
    final b = await engine.generate(BriefingPeriod.morning,
        now: _now, wallNow: _now);
    expect(calls, 2);
    final stored = BriefingStore.readAnyLanguage(BriefingPeriod.morning,
        day: todayLabel(_now));
    expect(stored?.journalReasons, b.journalReasons);
    expect(briefingStale(stored!, 'en', journalReasons: !b.journalReasons!),
        isTrue);
  });
  test('consent withdrawn during the chart reads: the prompt never has alcohol',
      () async {
    await AiPrefs.setJournalReasons(true);
    final repo = _FlipRepo(() => AiPrefs.setJournalReasons(false));
    final users = <String>[];
    final engine = BriefingEngine(
      config: CoachConfig(),
      repo: repo,
      languageCode: 'en',
      complete: ({required system, required user}) async {
        users.add(user);
        return 'Ok.\n---\n- fine';
      },
    );
    final b = await engine.generate(BriefingPeriod.morning,
        now: _now, wallNow: _now);
    expect(users, hasLength(1));
    expect(users.single.toLowerCase(), isNot(contains('alcohol')));
    expect(b.journalReasons, isFalse);
  });

  test('a refused enable rolls itself back without a screen', () async {
    final real = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = _RefusingStore();
    addTearDown(() => SharedPreferencesStorePlatform.instance = real);
    final f = AiPrefs.setJournalReasons(true);
    expect(AiPrefs.journalReasonsNow(), isFalse, reason: 'pending reads off');
    expect(await f, isFalse);
    expect(AiPrefs.journalReasonsNow(), isFalse);
  });

  test('a failed redo after an opt-in flip keeps the first note', () async {
    await AiPrefs.setJournalReasons(true);
    var calls = 0;
    final engine = BriefingEngine(
      config: CoachConfig(),
      repo: _calm(alcohol: 2),
      languageCode: 'en',
      complete: ({required system, required user}) async {
        if (++calls == 1) {
          await AiPrefs.setJournalReasons(false);
          return 'Ok.\n---\n- fine';
        }
        throw CoachException('rate limited');
      },
    );
    final b = await engine.generate(BriefingPeriod.morning,
        now: _now, wallNow: _now);
    expect(calls, 2);
    expect(b.journalReasons, isTrue);
    expect(
        BriefingStore.readAnyLanguage(BriefingPeriod.morning,
                day: todayLabel(_now))
            ?.journalReasons,
        isTrue);
  });

  test('AiPrefs.save never writes the journal-reasons consent', () async {
    SharedPreferences.setMockInitialValues({});
    await const AiPrefs(journalReasons: true).save();
    final p = await SharedPreferences.getInstance();
    expect(p.containsKey('ai_journal_reasons'), isFalse);
  });

  test('reasons read only the charts they use', () async {
    final repo = _CountingRepo();
    await collectBriefingInputs(repo, BriefingPeriod.morning,
        now: _now, wallNow: _now, journalReasons: true);
    expect(repo.reads['recovery'], isNull);
    expect(repo.reads['sleep'], 1);
    expect(repo.reads['strain'], 1);
  });
}

class _CountingRepo extends _Repo {
  final reads = <String, int>{};
  _CountingRepo() : super(hist: {'strain': _hist(11, 1), 'recovery': _hist(70, 5)});
  @override
  Future<Map<String, dynamic>> getChart(String metric,
      {int? from, int? to, Set<String> signals = const {}}) {
    reads[metric] = (reads[metric] ?? 0) + 1;
    return super.getChart(metric, from: from, to: to, signals: signals);
  }
}
