// The Sleep screen's judgement layer, below the fold.
//
// The goldens capture the top of the screen — the viewport is 1400 pt and the
// answer, the hypnogram and the stages fill it. Everything the screen actually
// DECIDES lives further down: which comparison verdict a measure earns, whether
// last night was extreme enough to mention, and whether there is enough history
// to say either. This pumps the whole page into a tall viewport and reads it.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/screens/sleep_load.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _onset = DateTime(2026, 5, 19, 23, 7).millisecondsSinceEpoch ~/ 1000;

Map<String, dynamic> _night({
  int tst = 443,
  int deep = 85,
  bool elevated = false,
}) => {
      'duration_min': tst,
      'in_bed_min': 486,
      'awake_min': 20,
      'efficiency': .91,
      'onset_ts': _onset,
      'wake_ts': _onset + 486 * 60,
      'light_min': 170,
      'deep_min': deep,
      'rem_min': 95,
      'hypnogram': [
        {'t': _onset, 'stage': 'light'},
        {'t': _onset + 3600, 'stage': 'deep'},
        {'t': _onset + 7200, 'stage': 'rem'},
        {'t': _onset + 486 * 60, 'stage': 'awake'},
      ],
      'nocturnal': {
        'sleeping_hr_avg': 52,
        'sleeping_hr_min': 46,
        'vs_baseline_bpm': elevated ? 4.6 : 0.4,
        'elevated': elevated,
      },
    };

List<double> _flat(int n, double v) => List<double>.filled(n, v);

/// The whole page, in a viewport tall enough to build every section — a
/// `RenderFlex` overflow anywhere below the fold fails the pump.
Future<void> _pump(WidgetTester t, SleepData d, {double scale = 1}) async {
  t.view.physicalSize = Size(390 * 3, 5200 * 3 * scale);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MediaQuery(
    data: MediaQueryData(textScaler: TextScaler.linear(scale)),
    child: MaterialApp(
      theme: buildTheme(Brightness.light),
      home: SleepDetail(data: d),
    ),
  ));
  await t.pumpAndSettle();
}

Finder _rangeText(String plain) => find.byWidgetPredicate((w) =>
    w is Text &&
    (w.data ?? '').replaceAll('\u2060', '').replaceAll('\u00A0', ' ') == plain);

void main() {
  // No-scores mode words the duration row against your usual, not a need.
  testWidgets('no-scores asks about your usual sleep duration', (t) async {
    SharedPreferences.setMockInitialValues({'ui.vitals_only': true});
    await Prefs.reload();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs.reload();
    });
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        night: _night(),
        tstHistory: [for (var i = 0; i < 20; i++) 400 + i * 5],
        deepHistory: _flat(20, 85),
        effHistory: _flat(20, 91),
      ),
    );
    expect(find.text('Did you get your usual sleep duration?'), findsOneWidget);
    expect(find.text('Did you sleep enough?'), findsNothing);
  });

  testWidgets('a measure inside the middle half of your nights is typical',
      (t) async {
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        night: _night(),
        tstHistory: [for (var i = 0; i < 20; i++) 400 + i * 5],
        deepHistory: _flat(20, 85),
        effHistory: _flat(20, 91),
      ),
    );
    expect(find.text('Did you sleep enough?'), findsOneWidget);
    expect(find.textContaining('Typical for you'), findsWidgets);
  });

  testWidgets('a short night is measured against the median, not the band edge',
      (t) async {
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        // 60 minutes under a history that never moves.
        night: _night(tst: 340),
        tstHistory: _flat(20, 400),
      ),
    );
    expect(find.textContaining('1h 00m shorter than usual'), findsOneWidget);
  });

  testWidgets('a dismissed rough night is not swapped for the high-HR card',
      (t) async {
    SharedPreferences.setMockInitialValues(
        {'rough_night.dismissed': '2026-05-20'});
    await Prefs.reload();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs.reload();
    });
    await _pump(t,
        SleepData(day: '2026-05-20', night: _night(elevated: true)));
    expect(find.text('Sleeping heart rate ran high'), findsNothing);
  });

  testWidgets('an extreme night and an elevated sleeping heart rate are called '
      'out; nothing else is', (t) async {
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        night: _night(deep: 120, elevated: true),
        tstHistory: _flat(20, 440),
        deepHistory: [for (var i = 0; i < 20; i++) 60 + i.toDouble()],
        effHistory: _flat(20, 91),
      ),
    );
    expect(find.text('Unusual on Wednesday, 20 May'), findsOneWidget);
    // SLP-13a — the Light/Deep split is unvalidated and flagged
    // `deep_low_confidence` all the way up, so ranking last night's deep
    // minutes against 20 other nights of the same split is not a claim we own.
    expect(find.text('Most deep sleep lately'), findsNothing);
    expect(find.textContaining('Deep sleep came to'), findsNothing);
    expect(find.text('Sleeping heart rate ran high'), findsOneWidget);
    // Detection against the user's own baseline is never a diagnosis, and the
    // card has to say so on the card.
    expect(find.textContaining('not a diagnosis'), findsOneWidget);
    expect(find.textContaining('Nothing stood out'), findsNothing);
  });

  testWidgets('a tie with the record is not an extreme', (t) async {
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        // Stage minutes are whole minutes, so tying the lowest of the last 20
        // is ordinary. It used to print "less than any of your last 20 nights,
        // the lowest of which was 41m".
        night: _night(deep: 41),
        tstHistory: _flat(20, 443),
        deepHistory: [41, for (var i = 0; i < 19; i++) 60 + i.toDouble()],
        effHistory: _flat(20, 91),
      ),
    );
    expect(find.text('Least deep sleep lately'), findsNothing);
    expect(find.textContaining('Nothing stood out'), findsOneWidget);
  });

  // ── SLP-13: stage minutes are intervals, and the width is this night's ──
  //
  // The share column that used to be here is gone with the exact minutes it was
  // computed from — a percentage beside a range restores, on the same row, the
  // precision the range exists to retire.
  group('stage ranges', () {
    Map<String, dynamic> staged({double? conf}) => {
          ..._night(tst: 420, deep: 80),
          'light_min': 250,
          'rem_min': 90,
          'awake_min': 60,
          'stages_confidence': ?conf,
        };

    testWidgets('a stage is a range, never a count', (t) async {
      await _pump(t,
          SleepData(day: '2026-05-20', night: staged(), tstHistory: _flat(20, 420)));
      // No confidence published => the WIDEST interval, which is the honest
      // default: we do not know how well we saw the night, so we say least.
      // deep 80m, half-width 0.75x = 60m.
      // Twice: the Stages row and the header of the Deep comparison below
      // it. Both had to move — one card showing a range while another still
      // showed a count is the contradiction this item exists to remove. Range
      // totals are too wide to sit beside the lanes on a 390pt phone without
      // starving the plot, so the hypnogram leaves them to the table.
      expect(_rangeText('20m–2h 20m'), findsNWidgets(2));
      // And the share column is gone with the count it was computed from.
      for (final share in const ['52%', '17%', '19%', '13%']) {
        expect(find.text(share), findsNothing);
      }
      expect(find.textContaining('Shares of'), findsNothing);
    });

    testWidgets("a device-staged night shows the device's own minutes, no "
        'range', (t) async {
      final n = {
        ...staged(conf: 0.95),
        'sleep_source': 'vendor_staged',
        'rem_min': null,
      };
      await _pump(t,
          SleepData(day: '2026-05-20', night: n, tstHistory: _flat(20, 420)));
      // Three times: the Deep lane, the Stages row and the Deep comparison,
      // all the count.
      expect(find.text('1h 20m'), findsNWidgets(3));
      // Beside the Light lane and in the Stages row.
      expect(find.text('4h 10m'), findsNWidgets(2));
      expect(find.textContaining('Each stage is a range'), findsNothing);
    });

    testWidgets('a better-seen night gets a narrower range', (t) async {
      await _pump(
          t,
          SleepData(
              day: '2026-05-20',
              night: staged(conf: 0.6), // the segmenter's ceiling
              tstHistory: _flat(20, 420)));
      // Same 80 minutes, half-width 0.45x = 36m. Narrower than the 60m above,
      // from the night's own confidence rather than one published figure.
      expect(_rangeText('44m–1h 56m'), findsNWidgets(2));
    });

    testWidgets('the deep comparison stops asserting a difference', (t) async {
      await _pump(
        t,
        SleepData(
          day: '2026-05-20',
          night: staged(),
          tstHistory: _flat(20, 420),
          // Every past night 70 minutes: a degenerate band that last night's 80
          // sits above. On the old scalar row that printed "10m more than
          // usual" — a confident difference between two numbers neither of
          // which is a count.
          deepHistory: _flat(20, 70),
        ),
      );
      expect(find.textContaining('more than usual'), findsNothing);
      expect(find.textContaining('Not far enough from usual to call'),
          findsOneWidget);
    });
  });

  testWidgets('an ordinary night says so rather than manufacturing a finding',
      (t) async {
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        night: _night(),
        tstHistory: [for (var i = 0; i < 20; i++) 400 + i * 5],
        deepHistory: [for (var i = 0; i < 20; i++) 70 + i.toDouble()],
        effHistory: _flat(20, 91),
      ),
    );
    expect(find.textContaining('Nothing stood out'), findsOneWidget);
  });

  testWidgets('with no history the screen compares nothing and claims nothing',
      (t) async {
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        night: _night(elevated: true),
        tstHistory: const [430, 465, 410],
      ),
    );
    // Too little history to compare against. The section stays, carrying the
    // COUNT — absent-but-expected says when it arrives — but it must not claim
    // a comparison it cannot make.
    expect(find.textContaining('3 of 7 nights so far'), findsOneWidget);
    expect(find.textContaining('Typical for you'), findsNothing);
    // The extremes need history; the nocturnal detection carries its own
    // baseline, so the section is present for that alone.
    expect(find.text('Your shortest night lately'), findsNothing);
    expect(find.text('Sleeping heart rate ran high'), findsOneWidget);
  });

  for (final scale in const [2.0, 3.1]) {
    testWidgets('every section survives ${scale}x text', (t) async {
      await _pump(
        t,
        SleepData(
          day: '2026-05-20',
          night: _night(deep: 120, elevated: true),
          timeline: {
            'hr': [
              for (var i = 0; i < 60; i++)
                {'t': _onset + i * 480, 'v': 52 + (i % 11) - 5},
            ],
          },
          need: const Metric(
              value: 462, unit: 'min', confidence: .7, tier: MetricTier.estimate),
          bedtime: const Metric(
              value: 1360, confidence: .7, tier: MetricTier.estimate),
          tstHistory: _flat(20, 440),
          deepHistory: [for (var i = 0; i < 20; i++) 60 + i.toDouble()],
          effHistory: _flat(20, 91),
          onsetHistory: [
            for (var i = 0; i < 20; i++) _onset - (i + 1) * 86400 - 900,
          ],
        ),
        scale: scale,
      );
      expect(find.text('Unusual on Wednesday, 20 May'), findsOneWidget);
    });
  }

  // The lane names and totals sit beside the plot. Russian names and range
  // totals are long, so on a narrow phone at large text they used to squeeze
  // the hypnogram to a sliver or overflow the row outright.
  for (final (lang, scale) in const [
    ('ru', 1.0), ('ru', 1.3), ('ru', 3.1), ('en', 1.3),
  ]) {
    testWidgets('$lang at ${scale}x on a 360pt phone keeps the hypnogram wide',
        (t) async {
      t.view.physicalSize = Size(360 * 3, 5200 * 3 * scale);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        locale: Locale(lang),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildTheme(Brightness.light),
        builder: (c, child) => MediaQuery(
          data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: SleepDetail(data: SleepData(day: '2026-05-20', night: _night())),
      ));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      final label = lang == 'ru' ? 'Гипнограмма' : 'Hypnogram';
      final plot =
          find.byWidgetPredicate((w) => w is Scrubber && w.label == label);
      expect(plot, findsOneWidget);
      // Over half of the 360pt screen, whatever the language or text size.
      expect(t.getSize(plot).width, greaterThanOrEqualTo(180));
    });
  }

  // ── SLP-01 · a hole in the record is not sleep ────────────────────────────

  test('an unobserved stretch is not light sleep', () {
    // First half of the window never recorded, second half deep. The old
    // `_ => SleepStage.light` catch-all turned the whole first half into light
    // sleep, so a band that dropped four hours drew — and read — as a night.
    final st = SleepData(night: {
      ..._night(),
      'hypnogram': [
        {'t': _onset, 'stage': 'unobserved'},
        {'t': _onset + 243 * 60, 'stage': 'deep'},
        {'t': _onset + 486 * 60, 'stage': 'deep'},
      ],
    }).stages;
    expect(st.first, isNull);
    expect(st.last, SleepStage.deep);
    // Nothing in the hole became a stage, and nothing outside it became a hole.
    expect(st.where((s) => s == null).length, closeTo(st.length / 2, 4));
    expect(st.contains(SleepStage.light), isFalse);
  });

  testWidgets('a night with a hole names the window it was measured over',
      (t) async {
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        night: _night(),
        tstHistory: _flat(20, 440),
        unobservedMin: 106, // 486 in bed, 380 watched
      ),
    );
    expect(find.text('RECORDED'), findsOneWidget);
    expect(find.text('6h 20m'), findsOneWidget);
    expect(find.textContaining('Percentages use the recorded time'),
        findsOneWidget);
  });

  testWidgets('a fully observed night says nothing about watching', (t) async {
    await _pump(t, SleepData(day: '2026-05-20', night: _night()));
    expect(find.text('RECORDED'), findsNothing);
    expect(find.text('ASLEEP OF THAT'), findsOneWidget);
  });

  Map<String, dynamic> withPeriods(int mainMin, List<int> others, int total) =>
      {
        ..._night(),
        'total_asleep_min': total,
        'periods': [
          {'is_main': true, 'duration_min': mainMin},
          for (final o in others) {'is_main': false, 'duration_min': o},
        ],
      };

  testWidgets('a second sleep the same day is added under the total, once',
      (t) async {
    // 443 min main + 240 min second sleep = 683 min (11h 23m) in all.
    await _pump(
      t,
      SleepData(day: '2026-05-20', night: withPeriods(443, [240], 683)),
    );
    expect(find.textContaining('Plus 4h'), findsOneWidget);
    expect(find.textContaining('11h 23m in all'), findsOneWidget);
  });

  testWidgets('other sleep comes from the periods, so a clamped main does not '
      'hide it', (t) async {
    // The headline duration (600) is bigger than the bounded main period (480):
    // total - duration_min would read 0 and drop the line.
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        night: {...withPeriods(480, [120], 600), 'duration_min': 600},
      ),
    );
    expect(find.textContaining('Plus 2h'), findsOneWidget);
  });

  testWidgets('no line without a total, without periods, or for a few minutes '
      'of nap', (t) async {
    await _pump(t, SleepData(day: '2026-05-20', night: _night()));
    expect(find.textContaining('other sleep'), findsNothing);
    await _pump(
      t,
      SleepData(day: '2026-05-20', night: withPeriods(443, [10], 453)),
    );
    expect(find.textContaining('other sleep'), findsNothing);
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        night: {...withPeriods(443, [240], 683)}..remove('total_asleep_min'),
      ),
    );
    expect(find.textContaining('other sleep'), findsNothing);
  });

  // ── SLP-02 · settling time, forced windows only ───────────────────────────

  testWidgets('sleep-onset latency is banded, and only on your own window',
      (t) async {
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        night: {..._night(), 'sleep_source': 'manual'},
        solMin: 37,
      ),
    );
    expect(find.textContaining('30–45 minutes'), findsOneWidget);
    // Never a single minute: the stager sees a wrist.
    expect(find.textContaining('37 minutes'), findsNothing);
  });

  testWidgets('an auto window never claims a settling time', (t) async {
    await _pump(
      t,
      SleepData(day: '2026-05-20', night: _night(), solMin: 37),
    );
    expect(find.textContaining('to asleep'), findsNothing);
  });

  // ── SLP-03 · the shape of the night ───────────────────────────────────────

  testWidgets('wake-ups are a floor with the threshold stated', (t) async {
    await _pump(
      t,
      SleepData(
        day: '2026-05-20',
        night: _night(),
        awakenings: 3,
        longestSleepMin: 162,
      ),
    );
    expect(find.textContaining('At least 3 wake-ups of 5 minutes or more'),
        findsOneWidget);
    expect(find.textContaining('invisible to a wrist'), findsNothing);
    expect(
        find.textContaining('Longest unbroken stretch 2h 42m'), findsOneWidget);
  });

  SleepData planned(String day, {String? latest}) => SleepData(
        day: day,
        latestDay: latest,
        night: _night(),
        need: const Metric(
            value: 462, unit: 'min', confidence: .7, tier: MetricTier.estimate),
        debt: const Metric(
            value: 22, unit: 'min', confidence: .7, tier: MetricTier.estimate),
        bedtime:
            const Metric(value: 1360, confidence: .7, tier: MetricTier.estimate),
      );

  // With one night on disk there is no stepper, so the subtitle dates the
  // screen. It printed the raw day key ('2026-05-20') in every locale.
  testWidgets('a lone night is dated by name, never by its raw key',
      (t) async {
    await _pump(t, SleepData(day: '2026-05-20', night: _night()));
    expect(find.text('2026-05-20'), findsNothing);
    expect(find.text(prettyDay('2026-05-20').toUpperCase()), findsOneWidget);
  });

  testWidgets('tonight is one takeaway, not six numbers', (t) async {
    await _pump(t, planned(todayLabel()));
    expect(find.text('Turn in by'), findsOneWidget);
    expect(find.textContaining('Your need is 7h 42m'), findsOneWidget);
    expect(find.textContaining('22m down'), findsOneWidget);
  });

  // Need, debt and bedtime are today's rollup whichever night is selected.
  testWidgets('a past night carries no plan for tonight', (t) async {
    await _pump(t, planned('2026-05-20'));
    expect(find.text('Turn in by'), findsNothing);
    expect(find.textContaining('Your need is'), findsNothing);
  });

  // The landing view sits on a held-over night whenever one is served, which
  // is a day or more behind the calendar. Tonight's plan still belongs there.
  testWidgets('a held-over night the screen opened on keeps tonight',
      (t) async {
    await _pump(t, planned('2026-05-20', latest: '2026-05-20'));
    expect(find.text('Turn in by'), findsOneWidget);
  });

  testWidgets('a night older than the held-over one carries no plan',
      (t) async {
    await _pump(t, planned('2026-05-18', latest: '2026-05-20'));
    expect(find.text('Turn in by'), findsNothing);
  });

  group('SleepData.load', () {
    test('the newest night on offer is the held-over one, not the calendar',
        () async {
      final repo = _HeldOverRepo();
      final opened = await SleepData.load(repo);
      expect(opened.day, '2026-05-20');
      expect(opened.latestDay, '2026-05-20');
      expect(opened.isLatestNight, isTrue);

      final stepped = await SleepData.load(repo, want: '2026-05-19');
      expect(stepped.day, '2026-05-19');
      expect(stepped.latestDay, '2026-05-20');
      expect(stepped.isLatestNight, isFalse);
    });

    test('today\'s provisional night wins over the held-over one', () async {
      // #739: Home's Sleep ring is drawn from `sleep_provisional` while the
      // night drains, so the tap that opens this screen must land on TODAY.
      // The held-over 2026-05-20 night is not the night the ring showed.
      final opened = await SleepData.load(_ProvisionalRepo());
      expect(opened.day, '2026-05-22');
      expect(opened.latestDay, '2026-05-22');

      // Stepping back to a named night still opens that night.
      final stepped = await SleepData.load(_ProvisionalRepo(), want: '2026-05-19');
      expect(stepped.day, '2026-05-19');
      expect(stepped.latestDay, '2026-05-22');
    });

    test('failed timeline still loads history independently', () async {
      final repo = _FailingTimelineRepo();
      final failed = <SleepSection>[];
      final loaded = <SleepSection>[];
      final data = await SleepData.load(
        repo,
        onSection: (s, _) => loaded.add(s),
        onSectionFailed: failed.add,
      );
      expect(failed, [SleepSection.signals]);
      expect(loaded, [SleepSection.dates, SleepSection.night]);
      expect(data.tstHistory, [420]);
    });

    test('failed history still emits signals independently', () async {
      final repo = _FailingHistoryRepo();
      final failed = <SleepSection>[];
      final loaded = <SleepSection>[];
      await SleepData.load(
        repo,
        onSection: (s, _) => loaded.add(s),
        onSectionFailed: failed.add,
      );
      expect(failed, [SleepSection.history]);
      expect(loaded, [SleepSection.dates, SleepSection.night, SleepSection.signals]);
    });
  });

  group('sleepScrubTempDelta', () {
    test('a relative sensor delta is signed and keeps its one decimal', () {
      expect(sleepScrubTempDelta(-12.4), '−12.4');
      expect(sleepScrubTempDelta(3.1), '+3.1');
    });

    test('zero carries no sign it does not have', () {
      expect(sleepScrubTempDelta(0), '±0.0');
      expect(sleepScrubTempDelta(-0.04), '±0.0');
    });
  });

  group('sleepScrubTempSmoothed', () {
    List<Map<String, num>> series(List<(int, num)> pts) =>
        [for (final (t, v) in pts) {'t': t, 'v': v}];

    test('medians the window, so a lone spike does not jump the reading', () {
      // Five 5-min samples; the one at t=600 is a spike. The median ignores it.
      final s = series([(0, 1), (300, 2), (600, 20), (900, 3), (1200, 2)]);
      expect(sleepScrubTempSmoothed(s, 600), 2);
    });

    test('an even count averages the two middle samples', () {
      // Around t=0 the 900 s window takes t=0,300,600,900 -> [1,2,20,3].
      final s = series([(0, 1), (300, 2), (600, 20), (900, 3), (1200, 2)]);
      expect(sleepScrubTempSmoothed(s, 0), 2.5);
    });

    test('a lone sample in range returns itself, out of range is null', () {
      final s = series([(0, 7)]);
      expect(sleepScrubTempSmoothed(s, 0), 7);
      expect(sleepScrubTempSmoothed(s, 950), isNull);
    });

    test('no samples and a non-list are null, never imputed', () {
      expect(sleepScrubTempSmoothed(series([(0, 1)]), 100000), isNull);
      expect(sleepScrubTempSmoothed(null, 0), isNull);
      expect(sleepScrubTempSmoothed('nope', 0), isNull);
    });
  });

  group('sleepStepperDay', () {
    test('stepping onto the newest night follows it rather than pinning it',
        () {
      expect(sleepStepperDay('2026-10-17', '2026-10-17'), isNull);
    });

    test('an older night stays pinned', () {
      expect(sleepStepperDay('2026-10-16', '2026-10-17'), '2026-10-16');
    });

    test('without a known newest night the chosen date is kept', () {
      expect(sleepStepperDay('2026-10-17', null), '2026-10-17');
    });
  });

  group('sleepDayAfterOverride', () {
    test('a correction to the newest night stops pinning it', () {
      expect(sleepDayAfterOverride('2026-10-17', '2026-10-17', '2026-10-17'),
          isNull);
    });

    test('an edited night that is no longer the newest stays pinned', () {
      expect(sleepDayAfterOverride('2026-10-16', '2026-10-16', '2026-10-17'),
          '2026-10-16');
    });

    test('a night the user stepped to meanwhile is left alone', () {
      expect(sleepDayAfterOverride('2026-10-15', '2026-10-17', '2026-10-17'),
          '2026-10-15');
      expect(sleepDayAfterOverride(null, '2026-10-16', '2026-10-17'), isNull);
    });
  });

  group('the Sleep tab', () {
    Future<void> tab(WidgetTester t, String day, {String? latest}) async {
      t.view.physicalSize = const Size(390 * 3, 5200 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: SleepDetail(
            embedded: true,
            data: planned(day, latest: latest),
            todayFooter: const [Text('the sleep plan')],
            footer: const [Text('alarm and body clock')],
          ),
        ),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('says when to turn in once, with the plan below it',
        (t) async {
      await tab(t, todayLabel());
      expect(find.text('Turn in by'), findsOneWidget);
      expect(find.text('the sleep plan'), findsOneWidget);
      expect(find.text('alarm and body clock'), findsOneWidget);
    });

    testWidgets('keeps the plan on a held-over night it opened on',
        (t) async {
      await tab(t, '2026-05-20', latest: '2026-05-20');
      expect(find.text('the sleep plan'), findsOneWidget);
    });

    testWidgets('drops the plan under a past night, keeps the links',
        (t) async {
      await tab(t, '2026-05-20');
      expect(find.text('the sleep plan'), findsNothing);
      expect(find.text('alarm and body clock'), findsOneWidget);
    });
  });

  group('correctedSleepWindow', () {
    test('an overlong live tap does not push the wake a day late', () {
      // bed tap Dec 1 23:00, wake tap Dec 2 21:00; user picks 23:00 and 07:00
      final (on, off) = correctedSleepWindow(
        DateTime(2026, 12, 1, 23, 0),
        DateTime(2026, 12, 2, 21, 0),
        const TimeOfDay(hour: 23, minute: 0),
        const TimeOfDay(hour: 7, minute: 0),
      );
      expect(on, DateTime(2026, 12, 1, 23, 0));
      expect(off, DateTime(2026, 12, 2, 7, 0));
    });

    test('a bedtime moved past midnight stays on the same night', () {
      final (on, off) = correctedSleepWindow(
        DateTime(2026, 3, 1, 23, 50),
        DateTime(2026, 3, 2, 7, 0),
        const TimeOfDay(hour: 0, minute: 20),
        const TimeOfDay(hour: 7, minute: 10),
      );
      expect(on, DateTime(2026, 3, 2, 0, 20));
      expect(off, DateTime(2026, 3, 2, 7, 10));
    });

    test('a bedtime moved back before midnight stays on the same night', () {
      final (on, off) = correctedSleepWindow(
        DateTime(2026, 3, 2, 0, 30),
        DateTime(2026, 3, 2, 7, 0),
        const TimeOfDay(hour: 23, minute: 40),
        const TimeOfDay(hour: 7, minute: 0),
      );
      expect(on, DateTime(2026, 3, 1, 23, 40));
      expect(off, DateTime(2026, 3, 2, 7, 0));
    });

    test('an ordinary correction only moves the clock', () {
      final (on, off) = correctedSleepWindow(
        DateTime(2026, 3, 1, 23, 7),
        DateTime(2026, 3, 2, 7, 5),
        const TimeOfDay(hour: 22, minute: 45),
        const TimeOfDay(hour: 6, minute: 30),
      );
      expect(on, DateTime(2026, 3, 1, 22, 45));
      expect(off, DateTime(2026, 3, 2, 6, 30));
    });

    test('a wake moved far later on a truncated night lands the same day', () {
      final (on, off) = correctedSleepWindow(
        DateTime(2026, 3, 2, 0, 30),
        DateTime(2026, 3, 2, 1, 0),
        const TimeOfDay(hour: 0, minute: 30),
        const TimeOfDay(hour: 13, minute: 30),
      );
      expect(on, DateTime(2026, 3, 2, 0, 30));
      expect(off, DateTime(2026, 3, 2, 13, 30));
    });
  });

  group('a night that began before midnight', () {
    List<int> times(SleepData d, String lane) =>
        [for (final e in d.timeline[lane] as List) (e as Map)['t'] as int];
    final own = [
      for (final (h, m) in [(1, 0), (22, 0), (23, 0), (23, 30)])
        _MidnightRepo.at(20, h, m),
    ];

    test('its signals start at the onset, not at midnight', () async {
      final d = await SleepData.load(_MidnightRepo(), want: '2026-05-20');
      for (final lane in ['hr', 'hrv', 'resp']) {
        expect(times(d, lane),
            [_MidnightRepo.at(19, 23), _MidnightRepo.at(19, 23, 30), ...own],
            reason: lane);
      }
      expect(times(d, 'skin_temp'), own,
          reason: 'each day is relative to its own median');
    });

    test('a failed read of the evening keeps the day\'s own lanes', () async {
      final d = await SleepData.load(_MidnightRepo(failEvening: true),
          want: '2026-05-20');
      expect(times(d, 'hr'), own);
    });
  });

  group('a device\'s own staging, beside ours', () {
    Map<String, Object?> deviceNight(String id, String label, String family,
            Map<String, int> minutes) =>
        {
          'device_id': id,
          'label': label,
          'family': family,
          'onset_ts': _onset,
          'wake_ts': _onset + 480 * 60,
          'duration_min': 460,
          'stage_min': minutes,
          'hypnogram': [
            {'t': _onset, 'stage': 'light'},
            {'t': _onset + 3600, 'stage': 'deep'},
            {'t': _onset + 480 * 60, 'stage': 'deep'},
          ],
        };

    testWidgets('a switcher offers OpenStrap and each device; picking one '
        'says whose staging it is and what it cannot report', (t) async {
      await _pump(
        t,
        SleepData(
          day: '2026-05-20',
          night: _night(),
          awakenings: 0,
          longestSleepMin: 430,
          deviceNights: [
            deviceNight('mb-1', 'Mi Band', 'miband234',
                {'light': 400, 'deep': 60, 'wake': 20}),
            deviceNight('cm-1', 'Colmi ring', 'colmi',
                {'light': 250, 'deep': 100, 'rem': 110, 'wake': 20}),
          ],
        ),
      );
      expect(find.text('OpenStrap'), findsOneWidget);
      expect(find.text('Mi Band'), findsOneWidget);
      expect(find.text('Colmi ring'), findsOneWidget);
      expect(find.textContaining('Staged by'), findsNothing,
          reason: 'ours is the default view');
      expect(find.textContaining('No wake-ups of 5 minutes'), findsOneWidget);

      await t.tap(find.text('Mi Band'));
      await t.pumpAndSettle();
      expect(find.text('Staged by Mi Band'), findsOneWidget);
      expect(find.textContaining('No wake-ups of 5 minutes'), findsNothing,
          reason: 'our count, not the device\'s');
      expect(find.textContaining('Deep 1h'), findsOneWidget);
      expect(find.textContaining('does not report REM'), findsOneWidget);

      // The pill row scrolls sideways; bring the last pill into view first.
      await t.ensureVisible(find.text('Colmi ring'));
      await t.pumpAndSettle();
      await t.tap(find.text('Colmi ring'));
      await t.pumpAndSettle();
      expect(find.text('Staged by Colmi ring'), findsOneWidget);
      expect(find.textContaining('does not report'), findsNothing);

      await t.ensureVisible(find.text('OpenStrap'));
      await t.pumpAndSettle();
      await t.tap(find.text('OpenStrap'));
      await t.pumpAndSettle();
      expect(find.textContaining('Staged by'), findsNothing);
    });

    testWidgets('no device night means no switcher', (t) async {
      await _pump(t, SleepData(day: '2026-05-20', night: _night()));
      expect(find.text('OpenStrap'), findsNothing);
    });
  });

  testWidgets("a band that folds REM into light: its light and deep show, "
      "and no REM row of 0", (t) async {
    final n = _night()..['rem_min'] = null;
    n['hypnogram'] = [
      for (final p in n['hypnogram'] as List)
        if ((p as Map)['stage'] != 'rem') p,
    ];
    await _pump(t, SleepData(day: '2026-05-20', night: _night()));
    final light = find.text('Light').evaluate().length;
    final deep = find.text('Deep').evaluate().length;
    await t.pumpWidget(const SizedBox());
    await _pump(t, SleepData(day: '2026-05-20', night: n));
    expect(find.text('Light').evaluate().length, light);
    expect(find.text('Deep').evaluate().length, deep);
    expect(find.text('REM'), findsNothing);
  });

  testWidgets('a night with nothing found offers "I was asleep" at 44 pt',
      (t) async {
    await _pump(t, const SleepData(day: '2026-05-20'));
    expect(find.text('No night to show'), findsOneWidget);
    final b = find.widgetWithText(TextButton, 'I was asleep');
    expect(b, findsOneWidget);
    expect(t.getSize(b).height, greaterThanOrEqualTo(44));
    await t.tap(b);
    await t.pumpAndSettle();
    // The same pickers as "Change the times", seeded on the night before.
    expect(find.text('WHEN YOU GOT INTO BED'), findsOneWidget);
  });

  testWidgets('a day with no row at all still offers "I was asleep"', (t) async {
    await _pump(t, const SleepData());
    await t.tap(find.widgetWithText(TextButton, 'I was asleep'));
    await t.pumpAndSettle();
    expect(find.text('WHEN YOU GOT INTO BED'), findsOneWidget);
  });

  testWidgets('a night marked not sleep offers undo, not "I was asleep"',
      (t) async {
    await _pump(t, const SleepData(
        day: '2026-05-20', night: {'sleep_source': 'rejected'}));
    expect(find.text('Marked as not sleep'), findsOneWidget);
    expect(find.text('I was asleep'), findsNothing);
  });
}

/// `getToday` holding the 2026-05-20 night over while TODAY's own night is
/// still draining (#638): both nights are in the payload at once.
class _ProvisionalRepo extends _HeldOverRepo {
  @override
  Future<Map<String, dynamic>> getToday() async => {
        'status': {
          'today_day': '2026-05-22',
          'showing_prior_overnight': true,
          'overnight_day': '2026-05-20',
          'recovery_state': 'night_in_progress',
        },
        'sleep_provisional': {
          'duration_min': {
            'value': 360,
            'confidence': .8,
            'tier': 'ESTIMATE',
            'unit': 'min',
          },
          'provisional': true,
        },
      };
}

/// `getToday` holding the 2026-05-20 night over, with older nights on disk.
class _HeldOverRepo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getToday() async => {
        'status': {
          'today_day': '2026-05-22',
          'showing_prior_overnight': true,
          'overnight_day': '2026-05-20',
        },
      };

  @override
  Future<List<String>> availableDays() async =>
      ['2026-05-22', '2026-05-20', '2026-05-19'];

  @override
  Future<Map<String, dynamic>> getDaySleepV2(String date) async => {};

  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) async => {};

  @override
  Future<Map<String, dynamic>> getInsights() async => {};

  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async =>
      {};

  @override
  Future<List<Map<String, dynamic>>> sleepWindows(
          {int days = 60, String? before}) async =>
      [];
}

/// A night from 23:00 on the 19th to 07:00 on the 20th, each day's lanes
/// holding only its own calendar day.
class _MidnightRepo extends _HeldOverRepo {
  _MidnightRepo({this.failEvening = false});
  final bool failEvening;
  static int at(int day, int hour, [int min = 0]) =>
      DateTime(2026, 5, day, hour, min).millisecondsSinceEpoch ~/ 1000;

  @override
  Future<Map<String, dynamic>> getDaySleepV2(String date) async =>
      {'duration_min': 460, 'onset_ts': at(19, 23), 'wake_ts': at(20, 7)};

  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) async {
    final d = DateTime.parse(date).day;
    if (d == 19 && failEvening) throw StateError('evening boom');
    final lane = [
      for (final (h, m) in [(1, 0), (22, 0), (23, 0), (23, 30)])
        {'t': at(d, h, m), 'v': d},
    ];
    return {
      'date': date,
      'day_start': at(d, 0),
      for (final k in ['hr', 'hrv', 'resp', 'skin_temp']) k: lane,
    };
  }
}

class _FailingTimelineRepo extends _HeldOverRepo {
  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) async =>
      throw StateError('timeline boom');

  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async =>
      metric == 'sleep'
          ? {
              'points': [
                {'t': 1000, 'v': 420},
              ],
            }
          : {};
}

class _FailingHistoryRepo extends _HeldOverRepo {
  @override
  Future<Map<String, dynamic>> getInsights() async =>
      throw StateError('insights boom');
}
