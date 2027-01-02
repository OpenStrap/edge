// "Possible illness signs": the corroboration gate over the overnight
// detectors.
//
// The illness CUSUM watches resting heart rate alone, and its contract
// (illness_cusum.dart in analytics) says nothing may say "illness" until a
// second signal agrees. These cases pin that gate: which pairs count, which
// do not (one signal counted twice, a luteal rise, two different nights), and
// that a missing family leaves the separate findings exactly as they were.

import 'package:flutter/material.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/compute/findings.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';

const _night = '2026-10-01';
const _today = '2026-10-02';

Map<String, dynamic> _cd({
  String? illness, // 'red' | 'yellow' | 'green' | null (no entry)
  String illnessDate = _night,
  bool anomaly = false,
  String anomalyDate = _night,
  String? temp, // 'elevated' | 'lutealConfound' | 'normal' | null
  String tempDate = _night,
  String? watch, // the night the first-night watch flagged
}) =>
    {
      if (illness != null) 'illness': {'date': illnessDate, 'state': illness},
      'anomaly': {'date': anomalyDate, 'flagged': anomaly},
      if (temp != null) 'temp_illness': {'date': tempDate, 'flag': temp},
      if (watch != null) 'illness_watch': {'date': watch, 'flagged': true},
      'recent': [
        {'date': _night, 'unsettled': false},
        {'date': _today, 'unsettled': true},
      ],
    };

List<FindingKind> _kinds(Iterable<Finding> f) => [for (final x in f) x.kind];

void main() {
  test('nothing raised, nothing found', () {
    expect(crossDayAlertFindings(_cd(illness: 'green', temp: 'normal')),
        isEmpty);
    expect(planExceptionNotices(_cd(illness: 'green', temp: 'normal'),
            today: _today),
        isEmpty);
  });

  test('resting heart rate alone stays the one-signal finding', () {
    expect(_kinds(crossDayAlertFindings(_cd(illness: 'red', temp: 'normal'))),
        [FindingKind.illness]);
  });

  test('skin temperature alone stays the one-signal finding', () {
    expect(_kinds(crossDayAlertFindings(_cd(illness: 'green', temp: 'elevated'))),
        [FindingKind.tempElevated]);
  });

  test('both raised on the same night are one finding, not two', () {
    final f = crossDayAlertFindings(_cd(illness: 'red', temp: 'elevated'));
    expect(f, const [Finding(FindingKind.possibleIllness, _night)]);
    expect(f.single.medical, isTrue);
  });

  // The anomaly is built from RHR, HRV, skin temperature and respiration, so
  // with either of the other two it can be the same rise counted twice.
  test('the multivariate anomaly never counts as the second signal', () {
    expect(_kinds(crossDayAlertFindings(_cd(illness: 'red', anomaly: true))),
        [FindingKind.illness, FindingKind.anomaly]);
    expect(
        _kinds(crossDayAlertFindings(
            _cd(illness: 'green', anomaly: true, temp: 'elevated'))),
        [FindingKind.anomaly, FindingKind.tempElevated]);
  });

  test('with all three, the anomaly is still listed beside the pair', () {
    expect(
        _kinds(crossDayAlertFindings(
            _cd(illness: 'red', anomaly: true, temp: 'elevated'))),
        [FindingKind.possibleIllness, FindingKind.anomaly]);
  });

  test('a luteal rise does not corroborate', () {
    expect(
        _kinds(crossDayAlertFindings(
            _cd(illness: 'red', temp: 'lutealConfound'))),
        [FindingKind.illness]);
  });

  test('a yellow (not yet red) heart rate does not corroborate', () {
    expect(
        _kinds(crossDayAlertFindings(_cd(illness: 'yellow', temp: 'elevated'))),
        [FindingKind.tempElevated]);
  });

  // Each family is dated by its own newest scored night. Raised on two
  // different nights is two separate one-signal findings.
  test('two different nights are not one corroborated night', () {
    final f = crossDayAlertFindings(_cd(
        illness: 'red',
        illnessDate: _night,
        temp: 'elevated',
        tempDate: '2026-09-30'));
    expect(f, const [
      Finding(FindingKind.illness, _night),
      Finding(FindingKind.tempElevated, '2026-09-30'),
    ]);
  });

  test('no temperature on this band: no throw, no invented finding', () {
    expect(_kinds(crossDayAlertFindings(_cd(illness: 'red'))),
        [FindingKind.illness]);
    expect(_kinds(crossDayAlertFindings({
      'illness': {'date': _night, 'state': 'red'},
      'temp_illness': {'date': _night}, // no flag key at all
    })), [FindingKind.illness]);
    expect(crossDayAlertFindings(const {}), isEmpty);
    expect(corroboratedIllness(), isNull);
    expect(corroboratedIllness(rhrDate: _night), isNull);
    expect(corroboratedIllness(tempDate: _night), isNull);
  });

  test('no heart-rate verdict yet (short baseline): temperature stands alone',
      () {
    expect(_kinds(crossDayAlertFindings(_cd(temp: 'elevated'))),
        [FindingKind.tempElevated]);
  });

  group('the first-night watch', () {
    test('is the same finding, before the others have answered', () {
      expect(
          crossDayAlertFindings(
              _cd(illness: 'green', temp: 'normal', watch: _night)),
          const [Finding(FindingKind.possibleIllness, _night)]);
    });

    test('takes in what the others say about the same night', () {
      for (final temp in ['normal', 'elevated']) {
        expect(
            crossDayAlertFindings(
                _cd(illness: 'red', temp: temp, watch: _night)),
            const [Finding(FindingKind.possibleIllness, _night)]);
      }
    });

    test('leaves another night alone', () {
      expect(
          crossDayAlertFindings(_cd(
              illness: 'red', illnessDate: '2026-09-30', watch: _night)),
          const [
            Finding(FindingKind.possibleIllness, _night),
            Finding(FindingKind.illness, '2026-09-30'),
          ]);
    });

    test('a quiet night adds nothing, and the log reads it too', () {
      expect(
          crossDayAlertFindings({
            'illness_watch': {'date': _night, 'flagged': false},
          }),
          isEmpty);
      expect(
          findingsHistory({
            'recent': [
              {'date': _night, 'unsettled': false, 'illness_watch': true},
            ],
          }),
          const [Finding(FindingKind.possibleIllness, _night)]);
    });
  });

  group('the push', () {
    test('leads with the corroborated finding, one medical notice', () {
      final n = planExceptionNotices(
              _cd(illness: 'red', anomaly: true, temp: 'elevated'),
              today: _today)
          .single;
      expect(n.date, _night);
      expect(n.dedupeKey, '$_night:exception:corroborated');
      expect(n.title, 'Possible illness signs');
      expect(n.body, contains('• Possible illness signs — '));
      expect(n.body, contains('• Unusual overnight physiology — '));
    });

    test('alone, it is its own title and sentence', () {
      final n =
          planExceptionNotices(_cd(illness: 'red', temp: 'elevated'), today: _today)
              .single;
      const f = Finding(FindingKind.possibleIllness, _night);
      expect(n.title, f.title);
      expect(n.body, f.detail);
    });

    test('a corroborated night from last week is history: no push', () {
      expect(
          planExceptionNotices(
              _cd(
                  illness: 'red',
                  illnessDate: '2026-09-24',
                  temp: 'elevated',
                  tempDate: '2026-09-24'),
              today: _today),
          isEmpty);
    });

    // A re-derive that sees the same night again plans the same notice with
    // the same key: the fire-once ledger (NotificationCenter) keys on it.
    test('the same night plans the same key on every pass', () {
      final cd = _cd(illness: 'red', temp: 'elevated');
      final a = planExceptionNotices(cd, today: _today);
      final b = planExceptionNotices(cd, today: _today);
      expect([for (final n in a) n.dedupeKey], [for (final n in b) n.dedupeKey]);
      expect(a.single.dedupeKey, '$_night:exception:corroborated');
    });

    test('without the pair, the count title is unchanged', () {
      final n = planExceptionNotices(_cd(illness: 'red', anomaly: true),
              today: _today)
          .single;
      expect(n.title, '2 things to look at');
    });
  });

  group('the log', () {
    Map<String, dynamic> row(String date,
            {bool illness = false,
            bool temp = false,
            bool unsettled = false}) =>
        {
          'date': date,
          'illness': illness,
          'anomaly': false,
          'temp': temp,
          'unsettled': unsettled,
        };

    test('says it the way the push does', () {
      final f = findingsHistory({
        'recent': [
          row('2026-09-29', illness: true),
          row('2026-09-30', temp: true),
          row(_night, illness: true, temp: true),
        ]
      });
      expect(f, const [
        Finding(FindingKind.possibleIllness, _night),
        Finding(FindingKind.tempElevated, '2026-09-30'),
        Finding(FindingKind.illness, '2026-09-29'),
      ]);
    });

    test('an unsettled day is not logged, corroborated or not', () {
      expect(
          findingsHistory({
            'recent': [row(_today, illness: true, temp: true, unsettled: true)]
          }),
          isEmpty);
    });
  });

  // The real detectors, not hand-written verdicts: a fever-like rise on both
  // channels from the same night turns into the corroborated finding, and the
  // same rise in a luteal phase does not.
  group('end to end on the analytics detectors', () {
    final dates = [
      for (var i = 0; i < 40; i++) dayLabelOf(DateTime(2026, 8, 20 + i)),
    ];
    // 35 ordinary nights, then 5 raised ones on both channels.
    final rhr = <double?>[
      for (var i = 0; i < 35; i++) 52.0 + i % 4,
      for (var i = 0; i < 5; i++) 64.0,
    ];
    final temp = <double?>[
      for (var i = 0; i < 35; i++) 3300.0 + (i % 5) * 4,
      for (var i = 0; i < 5; i++) 3400.0,
    ];

    Map<String, dynamic> rollup({List<bool>? luteal}) {
      final ill = ana.illnessCusum(dates, rhr);
      final tmp = ana.tempIllnessFlag(dates, temp, luteal: luteal);
      return {
        'illness': ill.last.toJson(),
        'temp_illness': tmp.last.toJson(),
        'anomaly': {'date': dates.last, 'flagged': false},
      };
    }

    test('both rise: one corroborated finding on the last night', () {
      final cd = rollup();
      expect((cd['illness'] as Map)['state'], 'red', reason: 'premise');
      expect((cd['temp_illness'] as Map)['flag'], 'elevated',
          reason: 'premise');
      expect(crossDayAlertFindings(cd),
          [Finding(FindingKind.possibleIllness, dates.last)]);
    });

    test('the same rise in a luteal phase is not corroboration', () {
      final cd = rollup(luteal: [
        for (var i = 0; i < 40; i++) i >= 35,
      ]);
      expect((cd['temp_illness'] as Map)['flag'], 'lutealConfound',
          reason: 'premise');
      expect(_kinds(crossDayAlertFindings(cd)), [FindingKind.illness]);
    });
  });

  test('the sentence claims no diagnosis, no fever and no streak', () {
    const f = Finding(FindingKind.possibleIllness, _night);
    final copy = '${f.title} ${f.detail}'.toLowerCase();
    for (final claim in [
      'you have a fever',
      'you are sick',
      'you are ill',
      'confirmed',
      'hrv',
      'in a row',
      'consecutive',
      'nights running',
    ]) {
      expect(copy, isNot(contains(claim)), reason: claim);
    }
    expect(f.detail, contains('Not a diagnosis'));
    expect(f.detail, contains('not a fever reading'));
  });

  // Several findings on one night make a bullet list, which never matches the
  // whole-string dictionary; each finding is translated on its own, including
  // a title that itself holds " — ".
  group('a multi-finding body in the app language', () {
    final it = lookupAppLocalizations(const Locale('it'));
    const findings = [
      Finding(FindingKind.possibleIllness, _night),
      Finding(FindingKind.anomaly, _night),
      Finding(FindingKind.irregularRhythm, _night),
    ];
    final body = const ExceptionNotice(_night, findings).body;

    test('every bullet is translated', () {
      final lines = localizedNotificationText(it, body).split('\n');
      expect(lines, [
        '• ${it.findingPossibleIllnessTitle} — ${it.findingPossibleIllnessDetail}',
        for (final f in findings.skip(1))
          '• ${localizedText(it, f.title)} — ${localizedText(it, f.detail)}',
      ]);
      for (final f in findings) {
        expect(lines.join('\n'), isNot(contains(f.title)), reason: f.title);
      }
    });

    test('English stays as it is', () {
      expect(localizedNotificationText(
              lookupAppLocalizations(const Locale('en')), body),
          body);
    });

    test('a line that is not a finding is left alone', () {
      const text = '• Something new — not in the dictionary';
      expect(localizedNotificationText(it, text), text);
    });
  });
}
