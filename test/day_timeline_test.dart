// What goes on a clock, and what does not. `dayMoments`, `dayNotes` and
// `dayGraph` are pure, so the placement rules are testable without a database
// or a frame — and they are the rules the page is only honest because of. A
// mis-slotted sample puts a workout under the wrong hour; a missed hole draws
// a line through the time the band spent on the charger.

import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/journal_fields.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/med_store.dart';
import 'package:openstrap_edge/data/nutrition_store.dart';
import 'package:openstrap_edge/ui2/screens/day_timeline.dart';
import 'package:openstrap_edge/ui2/screens/home_screen.dart' show clockOfTs;
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final int _day = DateTime(2026, 8, 14).millisecondsSinceEpoch ~/ 1000;
int _at(int h, [int m = 0]) => _day + h * 3600 + m * 60;

void main() {
  test('a dose marked on a later day is listed without a time', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'day_timeline_test.db';
    final path = p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName);
    await databaseFactory.deleteDatabase(path);
    addTearDown(() async {
      await LocalDb.close();
      await databaseFactory.deleteDatabase(path);
    });
    final db = await LocalDb.instance;
    await MedDb.putDef(
        db,
        const MedDef(
            key: 'd', label: 'Vitamin D', schedule: [MedSchedule(1260, [])]));
    Future<void> dose(String date, int slot, int takenTs) async {
      await MedDb.mark(db,
          medKey: 'd', date: date, slotMin: slot, taken: true);
      await db.update('med_dose', {'taken_ts': takenTs},
          where: 'date = ? AND slot_min = ?', whereArgs: [date, slot]);
    }

    await dose('2026-08-14', 480, _at(8));
    await dose('2026-08-14', 1260, _at(32)); // 08:00 the next morning
    final d =
        await TimelineData.load(LocalRepositoryImpl(getProfileMap: () => null), want: '2026-08-14');
    expect([
      for (final m in d.moments)
        if (m.title == 'Vitamin D') m.at,
    ], [_at(8)]);
    expect([for (final n in d.notes) (n.title, n.detail)],
        [('Vitamin D', 'taken')]);
  });

  group('the day timeline places only what carries a clock', () {
    test('everything is ordered by time and nothing else', () {
      final m = dayMoments(
        timeline: {
          'day_start': _day,
          // Deliberately out of order in the input.
          'sessions': [
            {'start_ts': _at(18), 'end_ts': _at(19), 'type': 'football'},
          ],
          'sleep': [
            {'onset_ts': _day - 3600, 'wake_ts': _at(6, 30)},
          ],
          'naps': [
            {'start': _at(14), 'end': _at(14, 40), 'duration_min': 40},
          ],
        },
      );
      expect([for (final x in m) x.at], [_day - 3600, _at(14), _at(18)]);
      // The night that ended this morning started yesterday, and the page says
      // so by putting it first rather than by clipping it to midnight.
      expect(m.first.at, lessThan(_day));
    });

    test('an off-wrist gap under the floor is a dropout, not an event', () {
      final m = dayMoments(
        timeline: {'day_start': _day},
        wear: {
          'segments': [
            {'on': true, 'start': _at(0), 'end': _at(20), 'len_min': 1200},
            {'on': false, 'start': _at(20), 'end': _at(21), 'len_min': 60},
            {'on': false, 'start': _at(22), 'end': _at(22, 3), 'len_min': 3},
          ],
        },
      );
      expect(m, hasLength(1));
      expect(m.single.at, _at(20));
      // A fact about the band, not about the person: no domain colour.
      expect(m.single.color, isNull);
    });

    test('a repeated band event produces one line', () {
      final m = dayMoments(timeline: {
        'day_start': _day,
        'events': [
          {'event_id': 7, 'ts': _at(20)},
          {'event_id': 7, 'ts': _at(20)},
          {'event_id': 7, 'ts': _at(20)},
          // A different id at the same instant is a different fact.
          {'event_id': 8, 'ts': _at(20)},
          // Not in the allow-list: a bond is about the strap, not the day.
          {'event_id': 31, 'ts': _at(20)},
        ],
      });
      expect(m, hasLength(2));
    });

    test('a run of double-taps is one line with its count, not one per tap',
        () {
      // Volleyball: every ball contact the firmware reads as a double-tap. The
      // run stays on the page (it happened, and the count is the band's), but
      // as one span instead of forty lines burying the day.
      final m = dayMoments(timeline: {
        'day_start': _day,
        'events': [
          for (var i = 0; i < 14; i++) {'event_id': 14, 'ts': _at(18, 2 + i * 4)},
          // A tap on its own hours later is still its own line.
          {'event_id': 14, 'ts': _at(21)},
        ],
      });
      expect(m, hasLength(2));
      final run = m.first;
      expect(run.at, _at(18, 2));
      expect(run.until, _at(18, 54));
      expect(run.detail, contains('14×'));
      expect(m.last.at, _at(21));
      expect(m.last.until, isNull);
      expect(m.last.detail, isNot(contains('×')));
    });

    test('taps exactly 10 minutes apart are two lines', () {
      final m = dayMoments(timeline: {
        'day_start': _day,
        'events': [
          {'event_id': 14, 'ts': _at(18)},
          {'event_id': 14, 'ts': _at(18, 10)},
        ],
      });
      expect(m, hasLength(2));
      expect(m.every((x) => x.until == null), isTrue);
    });

    test('any repeated band event is one line with its count and each time',
        () {
      // Three restarts in a boot loop, a snoozed alarm ringing twice.
      final m = dayMoments(timeline: {
        'day_start': _day,
        'events': [
          for (final i in [0, 3, 6]) {'event_id': 15, 'ts': _at(9, i)},
          for (final i in [0, 9]) {'event_id': 57, 'ts': _at(7, i)},
        ],
      });
      expect(m, hasLength(2));
      final alarm = m.first, restart = m.last;
      expect(alarm.at, _at(7));
      expect(alarm.until, _at(7, 9));
      expect(alarm.detail, '${clockOfTs(_at(7))}–${clockOfTs(_at(7, 9))} · 2×');
      expect(alarm.members, [_at(7), _at(7, 9)]);
      expect(restart.detail, '${clockOfTs(_at(9))}–${clockOfTs(_at(9, 6))} · 3×');
      expect(restart.members, [_at(9), _at(9, 3), _at(9, 6)]);
    });

    test('a run is counted after the (id, ts) dedupe, never before', () {
      final m = dayMoments(timeline: {
        'day_start': _day,
        'events': [
          {'event_id': 15, 'ts': _at(9)},
          {'event_id': 15, 'ts': _at(9)},
          {'event_id': 15, 'ts': _at(9, 4)},
        ],
      });
      expect(m.single.members, [_at(9), _at(9, 4)]);
      expect(m.single.detail, contains('2×'));
    });

    test('a lone band event is unchanged and carries no members', () {
      final m = dayMoments(timeline: {
        'day_start': _day,
        'events': [
          {'event_id': 15, 'ts': _at(9)},
        ],
      });
      expect(m.single.until, isNull);
      expect(m.single.members, isEmpty);
      expect(m.single.detail, isNot(contains('×')));
    });

    test('a different visible band event in between ends the run', () {
      // On and off alternate: folding the ons together would put the offs in
      // the middle of their span and misorder what happened.
      final m = dayMoments(timeline: {
        'day_start': _day,
        'events': [
          {'event_id': 7, 'ts': _at(22)},
          {'event_id': 8, 'ts': _at(22, 2)},
          {'event_id': 7, 'ts': _at(22, 4)},
          {'event_id': 8, 'ts': _at(22, 6)},
        ],
      });
      expect(m, hasLength(4));
      expect(m.every((x) => x.members.isEmpty), isTrue);
    });

    test('the gap applies to every kind: 10 minutes apart are two lines', () {
      final m = dayMoments(timeline: {
        'day_start': _day,
        'events': [
          {'event_id': 15, 'ts': _at(9)},
          {'event_id': 15, 'ts': _at(9, 10)},
        ],
      });
      expect(m, hasLength(2));
    });

    // Hidden diagnostics must not create unexplained breaks in visible rows.
    test('a hidden band event does not end a visible run', () {
      final m = dayMoments(timeline: {
        'events': [
          {'event_id': 15, 'ts': _at(9)},
          {'event_id': 31, 'ts': _at(9, 1)},
          {'event_id': 15, 'ts': _at(9, 2)},
        ],
      });
      expect(m, hasLength(1));
      expect(m.single.members, [_at(9), _at(9, 2)]);
      expect(m.single.detail, contains('2×'));
    });

    // The threshold bounds adjacent gaps, with equality starting a new row.
    test('599 seconds groups and 600 seconds splits', () {
      final m = dayMoments(timeline: {
        'events': [
          {'event_id': 15, 'ts': _at(9)},
          {'event_id': 15, 'ts': _at(9) + 599},
          {'event_id': 15, 'ts': _at(9) + 1199},
        ],
      });
      expect(m, hasLength(2));
      expect(m.first.members, [_at(9), _at(9) + 599]);
      expect(m.first.until, _at(9) + 599);
      expect(m.last.at, _at(9) + 1199);
      expect(m.last.members, isEmpty);
      expect(m.last.until, isNull);
    });

    // Delivery order must not change grouping or the order of member times.
    test('reversed input still groups chronologically with visible separators',
        () {
      final m = dayMoments(timeline: {
        'events': [
          {'event_id': 15, 'ts': _at(9, 4)},
          {'event_id': 57, 'ts': _at(9, 3)},
          {'event_id': 15, 'ts': _at(9, 2)},
          {'event_id': 15, 'ts': _at(9)},
        ],
      });
      expect(m, hasLength(3));
      expect(m.map((x) => x.at), [_at(9), _at(9, 3), _at(9, 4)]);
      expect(m.first.members, [_at(9), _at(9, 2)]);
      expect(m.first.until, _at(9, 2));
      expect(m.skip(1).every((x) => x.members.isEmpty), isTrue);
    });

    test('sleep, sessions and naps are never folded into a run', () {
      final m = dayMoments(timeline: {
        'day_start': _day,
        'sessions': [
          {'start_ts': _at(10), 'end_ts': _at(10, 5), 'type': 'run'},
          {'start_ts': _at(10, 6), 'end_ts': _at(10, 9), 'type': 'run'},
        ],
        'naps': [
          {'start': _at(10, 1), 'end': _at(10, 4), 'duration_min': 3},
          {'start': _at(10, 5), 'end': _at(10, 8), 'duration_min': 3},
        ],
      });
      expect(m, hasLength(4));
      expect(m.every((x) => x.members.isEmpty), isTrue);
    });

    testWidgets('a run opens to each time when tapped and closes again',
        (t) async {
      final m = dayMoments(timeline: {
        'day_start': _day,
        'events': [
          for (final i in [0, 3, 6]) {'event_id': 15, 'ts': _at(9, i)},
        ],
      }).single;
      await t.pumpWidget(MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: MomentRow(m)))));
      final mid = clockOfTs(_at(9, 3));
      expect(find.text(mid), findsNothing);
      await t.tap(find.text(m.title));
      await t.pumpAndSettle();
      expect(find.text(mid), findsOneWidget);
      // The last time is only in the run's range text until the run opens.
      expect(find.text(clockOfTs(_at(9, 6))), findsOneWidget);
      await t.tap(find.text(m.title));
      await t.pumpAndSettle();
      expect(find.text(mid), findsNothing);
    });

    // Screen readers activate semantics actions without a pointer gesture.
    testWidgets('semantic tap expands and collapses a run', (t) async {
      final semantics = t.ensureSemantics();
      try {
        final m = dayMoments(timeline: {
          'events': [
            for (final i in [0, 3, 6]) {'event_id': 15, 'ts': _at(9, i)},
          ],
        }).single;
        await t.pumpWidget(MaterialApp(
            home: Scaffold(body: SingleChildScrollView(child: MomentRow(m)))));
        final control = find.bySemanticsLabel(
            '${clockOfTs(m.at)}, ${m.title}. ${m.detail}');
        expect(control, findsOneWidget);
        final mid = clockOfTs(_at(9, 3));
        for (var step = 0; step < 3; step++) {
          final expanded = step == 1;
          final node = t.getSemantics(control);
          expect(node.flagsCollection.isButton, isTrue);
          expect(node.flagsCollection.isExpanded,
              expanded ? Tristate.isTrue : Tristate.isFalse);
          expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
          expect(find.text(mid), expanded ? findsOneWidget : findsNothing);
          if (step < 2) {
            node.owner!.performAction(node.id, SemanticsAction.tap);
            await t.pumpAndSettle();
          }
        }
      } finally {
        semantics.dispose();
      }
    });

    testWidgets('at big text the time goes over the title, nothing overflows',
        (t) async {
      t.view.physicalSize = const Size(360, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      t.platformDispatcher.textScaleFactorTestValue = 3.1;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      final m = dayMoments(timeline: {
        'day_start': _day,
        'events': [
          {'event_id': 15, 'ts': _at(9)},
        ],
      }).single;
      await t.pumpWidget(MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: MomentRow(m)))));
      expect(t.takeException(), isNull);
      expect(t.getBottomLeft(find.text(clockOfTs(m.at)).first).dy,
          lessThanOrEqualTo(t.getTopLeft(find.text(m.title)).dy));
    });

    testWidgets('a lone event is not tappable', (t) async {
      final semantics = t.ensureSemantics();
      try {
        final m = dayMoments(timeline: {
          'day_start': _day,
          'events': [
            {'event_id': 15, 'ts': _at(9)},
          ],
        }).single;
        await t.pumpWidget(MaterialApp(home: Scaffold(body: MomentRow(m))));
        expect(find.byType(Pressable), findsNothing);
        final node = t.getSemantics(find.bySemanticsLabel(
            '${clockOfTs(m.at)}, ${m.title}. ${m.detail}'));
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
        expect(node.flagsCollection.isButton, isFalse);
        expect(node.flagsCollection.isExpanded, Tristate.none);
      } finally {
        semantics.dispose();
      }
    });

    // A reload that keeps the rows on screen (a locale change re-reads the
    // day without clearing it) must not hand an open run's state to the row
    // that now sits at its old position.
    testWidgets('an open run stays open when an earlier moment is inserted',
        (t) async {
      List<Moment> moments({required bool earlier}) => dayMoments(timeline: {
            'day_start': _day,
            'events': [
              for (final i in [0, 3, 6]) {'event_id': 15, 'ts': _at(9, i)},
              for (final i in [0, 9]) {'event_id': 57, 'ts': _at(7, i)},
              if (earlier) {'event_id': 7, 'ts': _at(6)},
            ],
          });
      Future<void> show(List<Moment> m) => t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(
                  child: Builder(
                      builder: (c) => Column(
                          children:
                              timelineBody(c, TimelineData(moments: m))))))));

      await show(moments(earlier: false));
      final restarts = clockOfTs(_at(9, 3)), alarm = clockOfTs(_at(7, 9));
      await t.tap(find.text('The band restarted'));
      await t.pumpAndSettle();
      expect(find.text(restarts), findsOneWidget);
      expect(find.text(alarm), findsNothing);

      await show(moments(earlier: true));
      await t.pumpAndSettle();
      expect(find.text(restarts), findsOneWidget,
          reason: 'the restart run is still the open one');
      expect(find.text(alarm), findsNothing,
          reason: 'the alarm run, now one position lower, stayed closed');
    });

    // A run is a span, like a workout: other timeline rows may fall inside it.
    test('other timeline rows stay inside a tap run', () {
      final moments = dayMoments(
        timeline: {
          'events': [for (final minute in [0, 5])
            {'event_id': 14, 'ts': _at(9, minute)}],
          'sessions': [
            {'start_ts': _at(9, 2), 'end_ts': _at(9, 3), 'type': 'run'}],
          'highs': {'peak_hr': {'t': _at(9, 2), 'v': 100}},
        },
        meals: [FoodEntry(id: 'm', date: '2026-08-14', meal: 'Lunch',
            label: 'Soup', atTs: _at(9, 2))],
        doses: [(label: 'Dose', at: _at(9, 2))],
      );
      final taps = moments.where((m) => m.title == 'You double-tapped the band');
      expect(taps, hasLength(1));
      expect(taps.single.members, [_at(9), _at(9, 5)]);
      expect(moments, hasLength(5));
    });

    // why: simultaneous event IDs must not decide whether chronology is hidden.
    test('a simultaneous different event splits either numeric event order', () {
      for (final other in [7, 57]) {
        final moments = dayMoments(timeline: {'events': [
          {'event_id': 15, 'ts': _at(9)},
          {'event_id': other, 'ts': _at(9)},
          {'event_id': 15, 'ts': _at(9, 5)},
        ]});
        expect(moments.where((m) => m.title == 'The band restarted'), hasLength(2));
      }
    });

    test('a meal with no time is never placed, and is not lost either', () {
      const timed = FoodEntry(
          id: 'a', date: '2026-08-14', meal: 'Lunch', label: 'Soup', kcal: 300);
      final withTime = FoodEntry(
          id: 'b',
          date: '2026-08-14',
          meal: 'Lunch',
          label: 'Soup',
          atTs: _at(13),
          kcal: 300);
      expect(
        dayMoments(
            timeline: {'day_start': _day}, meals: const [timed]),
        isEmpty,
      );
      expect(
        dayMoments(timeline: {'day_start': _day}, meals: [withTime]),
        hasLength(1),
      );
      expect(dayNotes(meals: const [timed]), hasLength(1));
      expect(dayNotes(meals: [withTime]), isEmpty);
    });

    test('a bare eating occasion carries no energy figure', () {
      final m = dayMoments(timeline: {
        'day_start': _day
      }, meals: [
        FoodEntry(
            id: 'a',
            date: '2026-08-14',
            meal: 'Snack',
            label: 'Apple',
            atTs: _at(16)),
      ]);
      expect(m.single.detail, isNot(contains('kcal')));
    });

    test('a timed journal field lands at its own minute, an untimed one below',
        () {
      final m = dayMoments(
        timeline: {'day_start': _day},
        journal: const {
          'caffeine': JournalMetricValue(3, atMinuteOfDay: 16 * 60 + 40),
          'alcohol': JournalMetricValue(2),
        },
        fields: kJournalFields,
      );
      expect(m, hasLength(1));
      expect(m.single.at, _at(16, 40));
      expect(
        dayNotes(
          journal: const {
            'caffeine': JournalMetricValue(3, atMinuteOfDay: 100),
            'alcohol': JournalMetricValue(2),
          },
          fields: kJournalFields,
        ),
        hasLength(1),
      );
    });

    test('a timed journal field keeps its wall-clock minute on a DST day', () {
      // The first 23- or 25-hour day of the year in this zone, if it has one.
      DateTime? dst;
      for (var d = DateTime(2026, 1, 1); d.year == 2026;) {
        final next = DateTime(d.year, d.month, d.day + 1);
        if (next.difference(d) != const Duration(hours: 24)) {
          dst = d;
          break;
        }
        d = next;
      }
      if (dst == null) {
        markTestSkipped('no DST in this time zone');
        return;
      }
      final m = dayMoments(
        timeline: {'day_start': dst.millisecondsSinceEpoch ~/ 1000},
        journal: const {
          'caffeine': JournalMetricValue(3, atMinuteOfDay: 15 * 60),
        },
        fields: kJournalFields,
      );
      final at = DateTime.fromMillisecondsSinceEpoch(m.single.at * 1000);
      expect((at.hour, at.minute), (15, 0));
    });

    test('a journal row is read off tags_json, not tags', () {
      final n = dayNotes(journalRows: const [
        {'date': '2026-08-14', 'tags_json': '["travel","late meal"]', 'note': ''},
      ]);
      expect(n.single.detail, 'travel · late meal');
    });
  });

  _graphTests();
}

// ── the same day, drawn ───────────────────────────────────────────────────

const _gDay = '2026-08-12';
final int _gStart = localDayStartSec(_gDay)!;

int _gAt(int h, [int m = 0]) => _gStart + h * 3600 + m * 60;

Map<String, dynamic> _gTimeline({
  List<Map<String, dynamic>> hr = const [],
  List<Map<String, dynamic>> activity = const [],
  List<Map<String, dynamic>> sleep = const [],
  List<Map<String, dynamic>> naps = const [],
  List<Map<String, dynamic>> sessions = const [],
}) =>
    {
      'date': _gDay,
      'day_start': _gStart,
      'hr': hr,
      'activity': activity,
      'sleep': sleep,
      'naps': naps,
      'sessions': sessions,
    };

void _graphTests() {
  test('a day with no start is not a graph', () {
    expect(dayGraph(const {}).isEmpty, isTrue);
    expect(dayGraph(const {'day_start': 0}).isEmpty, isTrue);
  });

  test('an empty day has every lane empty and no curve', () {
    final g = dayGraph(_gTimeline());
    expect(g.hasCurve, isFalse);
    expect(g.isEmpty, isTrue);
    expect(g.slots, 1440);
  });

  group('the graph puts a sample on its own minute', () {
    test('midnight, half past one, and the last minute of the day', () {
      final g = dayGraph(_gTimeline(hr: [
        {'t': _gAt(0), 'v': 55},
        {'t': _gAt(1, 30), 'v': 62},
        {'t': _gAt(23, 59), 'v': 71},
      ]));
      expect(g.hr[0], 55);
      expect(g.hr[90], 62);
      expect(g.hr[1439], 71);
      expect(g.hr[1], isNull);
    });

    test('a sample outside the day is dropped, not clamped onto its edge', () {
      final g = dayGraph(_gTimeline(hr: [
        {'t': _gStart - 60, 'v': 50},
        {'t': _gStart + 1440 * 60, 'v': 50},
        {'t': _gAt(12), 'v': 88},
      ]));
      expect(g.hr.where((v) => v != null), hasLength(1));
      expect(g.hr[720], 88);
    });

    test('heart rate 0 is the pipeline saying no lock, not a resting heart',
        () {
      final g = dayGraph(_gTimeline(hr: [
        {'t': _gAt(3), 'v': 0},
        {'t': _gAt(4), 'v': 61},
      ]));
      expect(g.hr[180], isNull);
      expect(g.hr[240], 61);
    });

    test('a five-minute movement bucket fills five minutes and no more', () {
      final g = dayGraph(_gTimeline(activity: [
        {'t': _gAt(6), 'v': 0.4},
      ]));
      expect(g.movement.sublist(360, 365), everyElement(0.4));
      expect(g.movement[359], isNull);
      expect(g.movement[365], isNull);
    });
  });

  group('a gap is a gap', () {
    test('a hole in both lanes is one; a hole in one of them is not', () {
      final g = dayGraph(_gTimeline(
        hr: [
          {'t': _gAt(0), 'v': 60},
          {'t': _gAt(0, 2), 'v': 60},
        ],
        // Minute 1 has movement and no heart rate — a minute we were there
        // for, so it must not read as absent.
        activity: [
          {'t': _gAt(0, 1), 'v': 0.0},
        ],
      ));
      expect(g.unmeasured, [(6, 1440)]);
    });

    test('the leading and trailing holes are gaps too', () {
      final g = dayGraph(_gTimeline(hr: [
        {'t': _gAt(20, 0), 'v': 70},
        {'t': _gAt(20, 1), 'v': 70},
      ]));
      expect(g.unmeasured, [(0, 1200), (1202, 1440)]);
    });

    test('a measured zero is not a gap', () {
      final g = dayGraph(_gTimeline(activity: [
        {'t': _gAt(0), 'v': 0.0},
      ]));
      expect(g.movement[0], 0.0);
      expect(g.unmeasured, [(5, 1440)]);
    });

    test('a night we know about is not a hole, even with no curve over it', () {
      final g = dayGraph(_gTimeline(
        hr: [
          {'t': _gAt(12), 'v': 70},
        ],
        sleep: [
          {'onset_ts': _gStart - 3600, 'wake_ts': _gAt(6)},
        ],
      ));
      expect(g.unmeasured, [(360, 720), (721, 1440)]);
    });

    test('a fully covered day has no gaps at all', () {
      final g = dayGraph(_gTimeline(activity: [
        for (var m = 0; m < 1440; m += 5) {'t': _gStart + m * 60, 'v': 0.1},
      ]));
      expect(g.unmeasured, isEmpty);
    });
  });

  group('which lanes exist', () {
    test('a night that began yesterday clips to midnight, it is not dropped',
        () {
      final g = dayGraph(_gTimeline(sleep: [
        {'onset_ts': _gStart - 3600, 'wake_ts': _gAt(7, 30)},
      ]));
      expect(g.rest, hasLength(1));
      expect(g.rest.first.$1, 0);
      expect(g.rest.first.$2, 450);
    });

    test('naps join sleep in one lane and one colour', () {
      final g = dayGraph(_gTimeline(
        sleep: [
          {'onset_ts': _gAt(0), 'wake_ts': _gAt(6)},
        ],
        naps: [
          {'start': _gAt(14), 'end': _gAt(14, 40)},
        ],
      ));
      expect(g.rest, hasLength(2));
      expect(g.rest.map((r) => r.$3).toSet(), {C.blue});
      expect(g.work, isEmpty);
    });

    test('a span wholly outside the day contributes nothing', () {
      final g = dayGraph(_gTimeline(sessions: [
        {'start_ts': _gStart - 7200, 'end_ts': _gStart - 3600},
      ]));
      expect(g.work, isEmpty);
    });

    test('a workout is its own lane, in one colour whatever it was', () {
      final g = dayGraph(_gTimeline(sessions: [
        {'start_ts': _gAt(18), 'end_ts': _gAt(18, 45), 'type': 'running'},
        {'start_ts': _gAt(20), 'end_ts': _gAt(20, 30), 'type': 'yoga'},
      ]));
      expect(g.work, [(1080, 1125, C.orange), (1200, 1230, C.orange)]);
    });

    test('a zero-length or backwards span is not a lane', () {
      final g = dayGraph(_gTimeline(sessions: [
        {'start_ts': _gAt(9), 'end_ts': _gAt(9)},
        {'start_ts': _gAt(11), 'end_ts': _gAt(10)},
      ]));
      expect(g.work, isEmpty);
    });
  });

  group('the card it draws', () {
    Widget frame(TimelineData d, {double scale = 1}) => MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Builder(
            builder: (c) => MediaQuery(
              data: MediaQuery.of(c)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: Scaffold(body: ListView(children: timelineBody(c, d))),
            ),
          ),
        );

    TimelineData full() => TimelineData(
          day: _gDay,
          graph: dayGraph(_gTimeline(
            hr: [
              for (var m = 300; m < 1200; m++)
                {'t': _gStart + m * 60, 'v': 55 + (m % 40)},
            ],
            activity: [
              for (var m = 300; m < 1200; m += 5)
                {'t': _gStart + m * 60, 'v': (m % 10) / 10},
            ],
            sleep: [
              {'onset_ts': _gStart - 3600, 'wake_ts': _gAt(6)},
            ],
            sessions: [
              {'start_ts': _gAt(17), 'end_ts': _gAt(18)},
            ],
          )),
        );

    testWidgets('a day with no curve draws no axis', (t) async {
      await t.pumpWidget(frame(const TimelineData(day: _gDay)));
      expect(find.text('Heart rate'), findsNothing);
      expect(find.text('Nothing was recorded on this day'), findsOneWidget);
    });

    testWidgets('a day with a curve draws one axis, labelled once', (t) async {
      await t.pumpWidget(frame(full()));
      expect(find.text('Heart rate'), findsOneWidget);
      expect(find.text('bpm'), findsOneWidget);
      expect(find.text('Midnight'), findsNWidgets(2));
      expect(find.text('Noon'), findsOneWidget);
      // Every lane with something in it is named, and none that is empty.
      expect(find.text('Asleep'), findsOneWidget);
      expect(find.text('Workout'), findsOneWidget);
      expect(find.text('Moving'), findsOneWidget);
      expect(find.text('Not recorded'), findsOneWidget);
    });

    testWidgets('nothing overflows at 3.1x', (t) async {
      t.view.physicalSize = const Size(390 * 3, 4000 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final errors = <String>[];
      final previous = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString());
      await t.pumpWidget(frame(full(), scale: 3.1));
      await t.pump();
      FlutterError.onError = previous;
      expect(errors.where((e) => e.contains('overflowed')), isEmpty);
    });
  });
}
