import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/ui2/streak/award_tier.dart';
import 'package:openstrap_edge/ui2/streak/streak_loader.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';
import 'package:openstrap_edge/ui2/streak/streak_unlock_gate.dart';

// a active, m missed, r rest-today, o today still open
List<StreakDay> cells(String s) => [
      for (final ch in s.split(''))
        switch (ch) {
          'a' => StreakDay.active,
          'm' => StreakDay.missed,
          'r' => StreakDay.rest,
          'o' => StreakDay.open,
          _ => throw ArgumentError(ch),
        },
    ];

void main() {
  group('streakOf', () {
    test('no days is no streak', () {
      expect(streakOf(const []).days, 0);
      expect(streakOf(cells('mmm')).days, 0);
    });

    test('a plain run counts its days', () {
      expect(streakOf(cells('aaa')).days, 3);
    });

    test('today still open never breaks the run', () {
      expect(streakOf(cells('aaao')).days, 3);
      expect(streakOf(cells('aaaa')).days, 4);
    });

    test('one missed day after an active day is kept, not counted', () {
      final r = streakOf(cells('aamaa'));
      expect(r.days, 4);
      expect(r.kept, [2]);
    });

    test('two misses inside a week end the run', () {
      // read back: aa, miss kept (index 4), a, miss at index 2 is under 7 days
      // from the kept one, so the run stops there.
      expect(streakOf(cells('aamamaa')).days, 3);
    });

    test('two misses in a row end the run', () {
      expect(streakOf(cells('aammaa')).days, 2);
    });

    test('a miss with no active day before it ends the run', () {
      expect(streakOf(cells('maaa')).days, 3);
      expect(streakOf(cells('mmaaa')).days, 3);
    });

    test('one miss a week is free', () {
      // misses 7 days apart (indexes 2 and 9): both kept.
      final r = streakOf(cells('aamaaaaaamaaa'));
      expect(r.kept.length, 2);
      expect(r.days, 11);
    });

    test('rest days: free, ordinary, break', () {
      final c = cells('aaraa');
      expect(streakOf(c, rest: StreakRestMode.free).days, 4);
      expect(streakOf(c, rest: StreakRestMode.free).kept, [2]);
      expect(streakOf(c, rest: StreakRestMode.ordinary).days, 4);
      expect(streakOf(c, rest: StreakRestMode.breaks).days, 2);
    });

    test('a free rest day does not use the weekly allowance', () {
      // rest at 2 (free), missed at 4 is the first allowance use, so it is kept.
      final r = streakOf(cells('aaraamaa'));
      expect(r.kept, containsAll([2, 5]));
      expect(r.days, 6);
    });

    test('from points at the first cell of the run', () {
      expect(streakOf(cells('mmaaa')).from, 2);
    });
  });

  group('tiers', () {
    test('tier index', () {
      expect(tierIndexOf(0), -1);
      expect(tierIndexOf(6), -1);
      expect(tierIndexOf(7), 0);
      expect(tierIndexOf(29), 0);
      expect(tierIndexOf(30), 1);
      expect(tierIndexOf(60), 2);
      expect(tierIndexOf(179), 2);
      expect(tierIndexOf(180), 3);
      expect(tierIndexOf(365), 4);
      expect(tierIndexOf(900), 4);
    });

    test('next tier and progress from the tier held', () {
      final a = nextTierOf(0)!;
      expect((a.tier, a.need, a.left), (0, 7, 7));
      expect(a.fraction, 0);
      final b = nextTierOf(11)!;
      expect((b.tier, b.need, b.left), (1, 30, 19));
      expect(b.fraction, closeTo(4 / 23, 1e-9));
      expect(nextTierOf(365), isNull);
    });

    test('lock warmth matches the design table', () {
      double w(int d, int n) =>
          double.parse(lockWarmth(d, n).toStringAsFixed(2));
      expect(w(0, 7), 0);
      expect(w(5, 7), 0.46);
      expect(w(6, 7), 0.75);
      expect(w(11, 30), 0.07);
      expect(w(22, 30), 0.27);
      expect(w(28, 30), 0.64);
      expect(w(29, 30), 0.85);
      expect(w(59, 60), 0.85);
      expect(w(100, 180), 0.15);
      expect(w(300, 365), 0.34);
    });

    test('reduce-motion warmth steps', () {
      expect(lockWarmthStep(0), 0);
      expect(lockWarmthStep(0.07), 0.08);
      expect(lockWarmthStep(0.27), 0.2);
      expect(lockWarmthStep(0.31), 0.38);
      expect(lockWarmthStep(0.57), 0.6);
      expect(lockWarmthStep(0.81), 0.82);
    });

    test('heat levels are fixed bands', () {
      expect([0, 1, 19, 20, 39, 40, 59, 60, 200].map(heatLevelOf).toList(),
          [0, 1, 1, 2, 2, 3, 3, 4, 4]);
    });
  });

  group('buildStreak', () {
    String day(String today, int back) => dayLabelBefore(today, back)!;

    StreakData build(
      String today,
      int weekday,
      Set<int> backs, {
      int minutes = 30,
    }) {
      final m = {for (final b in backs) day(today, b): minutes};
      final w = {for (final b in backs) day(today, b): 1};
      return buildStreak(
        minutesByDay: m,
        workoutsByDay: w,
        today: today,
        weekday: weekday,
      );
    }

    test('no sessions', () {
      final d = build('2026-12-22', 1, {});
      expect(d.days, 0);
      expect(d.hasAnySession, false);
      expect(d.tier, -1);
      expect(d.next!.need, 7);
    });

    test('seven days ending today earn the first tier', () {
      final d = build('2026-12-22', 1, {0, 1, 2, 3, 4, 5, 6});
      expect(d.days, 7);
      expect(d.tier, 0);
      expect(d.doneToday, true);
    });

    test('today open: yesterday back counts', () {
      final d = build('2026-12-22', 1, {1, 2, 3, 4, 5, 6, 7});
      expect(d.days, 7);
      expect(d.doneToday, false);
    });

    test('a kept missed day is reported as a date', () {
      final d = build('2026-12-22', 1, {0, 1, 3, 4});
      expect(d.days, 4);
      expect(d.keptDays, {day('2026-12-22', 2)});
    });

    test('best streak survives a later break', () {
      // 10 days a month ago, then nothing recent but yesterday.
      final backs = {for (var i = 40; i < 50; i++) i, 1};
      final d = build('2026-12-22', 1, backs);
      expect(d.best, 10);
      expect(d.days, 1);
      expect(d.bestTier, 0);
      expect(d.tier, -1);
    });

    test('window counts follow the weekday', () {
      // 25 whole weeks plus the days of this week so far (Saturday = 6).
      final d = build('2026-12-26', 6, {0});
      expect(d.windowDays, 181);
      expect(d.activeDays, 1);
      expect(d.workouts, 1);
    });

    test('minutes outside the window are dropped, sessions after today ignored',
        () {
      final today = '2026-12-22';
      final d = buildStreak(
        minutesByDay: {
          today: 40,
          day(today, 400): 60,
          '2027-01-05': 30,
        },
        workoutsByDay: {today: 1, day(today, 400): 1, '2027-01-05': 1},
        today: today,
        weekday: 1,
      );
      expect(d.minutes.containsKey(day(today, 400)), false);
      expect(d.minutes.containsKey('2027-01-05'), false);
      expect(d.minutes[today], 40);
      expect(d.days, 1);
    });

    test('a week with one miss keeps the run', () {
      final d = build('2026-12-22', 1, {0, 1, 2, 4, 5, 6, 7});
      expect(d.days, 7);
      expect(d.tier, 0);
    });
  });

  group('streakFromStarts', () {
    int ts(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;

    test('groups workouts by local day and counts them', () {
      final now = DateTime(2026, 12, 22, 20);
      final starts = [
        for (var b = 0; b < 7; b++)
          (startTs: ts(DateTime(2026, 12, 22 - b, 7)), minutes: 30),
        (startTs: ts(DateTime(2026, 12, 22, 18)), minutes: null),
      ];
      final d = streakFromStarts(starts, now: now);
      expect(d.days, 7);
      expect(d.tier, 0);
      expect(d.workouts, 8);
      // a workout with no duration still counts as a minute
      expect(d.minutes['2026-12-22'], 31);
    });

    test('nothing stored is no streak', () {
      final d = streakFromStarts(const [], now: DateTime(2026, 12, 22));
      expect(d.days, 0);
      expect(d.hasAnySession, false);
    });
  });

  group('unlock gate', () {
    StreakData data(int days, {int best = 0}) => StreakData(
          days: days,
          best: best > days ? best : days,
          tier: tierIndexOf(days),
          bestTier: tierIndexOf(best > days ? best : days),
          doneToday: true,
          hasAnySession: true,
          minutes: const {},
          keptDays: const {},
          today: '2026-12-22',
          activeDays: 0,
          windowDays: 181,
          workouts: 0,
        );

    test('first run seeds silently from history', () {
      int? marked;
      final t = tierToCelebrate(data(40), markShown: (v) => marked = v);
      expect(t, isNull);
      expect(marked, 1);
    });

    test('a tier above the marker plays once', () {
      expect(tierToCelebrate(data(7), shown: -1), AwardTier.spark);
      expect(tierToCelebrate(data(30), shown: 0), AwardTier.fire);
      expect(tierToCelebrate(data(30), shown: 1), isNull);
    });

    test('a jump over several tiers shows the highest only', () {
      expect(tierToCelebrate(data(70), shown: -1), AwardTier.thunder);
    });

    test('a streak that fell back does not replay', () {
      expect(tierToCelebrate(data(3, best: 70), shown: 2), isNull);
    });
  });

  group('loadStreak', () {
    test('no repository, or one that throws, leaves the tile out', () async {
      expect(await loadStreak(null), isNull);
      expect(await loadStreak(_ThrowingRepo()), isNull);
    });

    test('reads through the repository', () async {
      final now = DateTime(2026, 12, 22, 12);
      final repo = _FakeRepo([
        for (var b = 0; b < 7; b++)
          (
            startTs: DateTime(2026, 12, 22 - b, 7).millisecondsSinceEpoch ~/ 1000,
            minutes: 30,
          ),
      ]);
      final d = await loadStreak(repo, now: now);
      expect(d!.days, 7);
      expect(d.tier, 0);
    });
  });
}

class _FakeRepo extends LocalRepository {
  final List<({int startTs, int? minutes})> rows;
  _FakeRepo(this.rows);
  @override
  Future<List<({int startTs, int? minutes})>> workoutStartsForStreak() async =>
      rows;
}

class _ThrowingRepo extends LocalRepository {}
