// Pure Auto Wake retrospective onset detection over 1-minute HR + accel
// buckets. No DB/SQL here: the SQL aggregate itself is covered in
// auto_wake_runtime_test.dart.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/auto_wake.dart';

AutoWakeMinuteBucket _bucket(
  DateTime minute, {
  int n = 40,
  double hr = 58,
  double dev = 0.01,
  double variance = 0.001,
}) => AutoWakeMinuteBucket(
  minTs: minute.millisecondsSinceEpoch ~/ 1000,
  n: n,
  hrMean: hr,
  accelDev: dev,
  accelVar: variance,
);

void _add(
  List<AutoWakeMinuteBucket> out,
  DateTime start,
  int minutes, {
  int n = 40,
  double hr = 58,
  double dev = 0.01,
  double variance = 0.001,
}) {
  for (var i = 0; i < minutes; i++) {
    out.add(
      _bucket(
        start.add(Duration(minutes: i)),
        n: n,
        hr: hr,
        dev: dev,
        variance: variance,
      ),
    );
  }
}

void main() {
  // Night ending on 2026-06-02; evening gate opens 2026-06-01 20:00 local.
  final evening = DateTime(2026, 6, 1, 20, 0);

  group('detectSleepOnset', () {
    test('trusted onset after an awake pre-hour', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(
        b,
        DateTime(2026, 6, 1, 21, 0),
        60,
        hr: 72,
        dev: 0.12,
        variance: 0.02,
      ); // awake
      _add(b, DateTime(2026, 6, 1, 22, 0), 40); // asleep

      final r = detectSleepOnset(
        b,
        personalRhr: 55,
        eveningStart: evening,
        now: DateTime(2026, 6, 1, 23, 0),
      );
      expect(r, isNotNull);
      expect(r!.onset, DateTime(2026, 6, 1, 22, 0));
      expect(r.trusted, isTrue);
    });

    test('personal RHR check uses median <= +8 and p90 <= +16 bpm', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(
        b,
        DateTime(2026, 6, 1, 21, 0),
        60,
        hr: 72,
        dev: 0.12,
        variance: 0.02,
      );
      _add(b, DateTime(2026, 6, 1, 22, 0), 40, hr: 63); // exactly +8
      expect(
        detectSleepOnset(
          b,
          personalRhr: 55,
          eveningStart: evening,
          now: DateTime(2026, 6, 1, 23, 0),
        )?.onset,
        DateTime(2026, 6, 1, 22, 0),
      );

      final high = <AutoWakeMinuteBucket>[];
      _add(
        high,
        DateTime(2026, 6, 1, 21, 0),
        60,
        hr: 72,
        dev: 0.12,
        variance: 0.02,
      );
      _add(high, DateTime(2026, 6, 1, 22, 0), 40, hr: 64); // +9 median
      expect(
        detectSleepOnset(
          high,
          personalRhr: 55,
          eveningStart: evening,
          now: DateTime(2026, 6, 1, 23, 0),
        ),
        isNull,
      );
    });

    test('p90 heart-rate outlier rejects the window', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(
        b,
        DateTime(2026, 6, 1, 21, 0),
        60,
        hr: 72,
        dev: 0.12,
        variance: 0.02,
      );
      // 17 calm minutes + 3 elevated minutes in the 20-minute window.
      for (var i = 0; i < 20; i++) {
        final high = i == 0 || i == 5 || i == 10;
        b.add(
          _bucket(
            DateTime(2026, 6, 1, 22, 0).add(Duration(minutes: i)),
            hr: high ? 75 : 58,
          ),
        );
      }
      expect(
        detectSleepOnset(
          b,
          personalRhr: 55,
          eveningStart: evening,
          now: DateTime(2026, 6, 1, 23, 0),
        ),
        isNull,
      );
    });

    test('movement rejects the window (max accel_dev >= 0.14)', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(
        b,
        DateTime(2026, 6, 1, 21, 0),
        60,
        hr: 72,
        dev: 0.12,
        variance: 0.02,
      );
      _add(b, DateTime(2026, 6, 1, 22, 0), 40);
      // One big movement inside every 20-minute candidate window.
      for (var i = 5; i < 35; i += 5) {
        b.add(
          _bucket(
            DateTime(2026, 6, 1, 22, 0).add(Duration(minutes: i)),
            dev: 0.15,
          ),
        );
      }
      expect(
        detectSleepOnset(
          b,
          personalRhr: 55,
          eveningStart: evening,
          now: DateTime(2026, 6, 1, 23, 0),
        ),
        isNull,
      );
    });

    test('afternoon naps are excluded by the evening gate', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(b, DateTime(2026, 6, 1, 14, 0), 40);
      expect(
        detectSleepOnset(
          b,
          personalRhr: 55,
          eveningStart: evening,
          now: DateTime(2026, 6, 1, 23, 0),
        ),
        isNull,
      );
    });

    test('thin data (< 16 valid minutes / n < 30) abstains', () {
      final tooShort = <AutoWakeMinuteBucket>[];
      _add(tooShort, DateTime(2026, 6, 1, 22, 0), 15);
      expect(
        detectSleepOnset(
          tooShort,
          personalRhr: 55,
          eveningStart: evening,
          now: DateTime(2026, 6, 1, 23, 0),
        ),
        isNull,
      );

      final thin = <AutoWakeMinuteBucket>[];
      _add(thin, DateTime(2026, 6, 1, 22, 0), 30, n: 29);
      expect(
        detectSleepOnset(
          thin,
          personalRhr: 55,
          eveningStart: evening,
          now: DateTime(2026, 6, 1, 23, 0),
        ),
        isNull,
      );
    });

    test('no personal RHR uses pre-sleep awake minutes, never a default', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(
        b,
        DateTime(2026, 6, 1, 21, 30),
        30,
        hr: 78,
        dev: 0.12,
        variance: 0.02,
      );
      _add(b, DateTime(2026, 6, 1, 22, 0), 30, hr: 70);
      final r = detectSleepOnset(
        b,
        eveningStart: evening,
        now: DateTime(2026, 6, 1, 23, 0),
      );
      expect(r, isNotNull);
      expect(r!.onset, DateTime(2026, 6, 1, 22, 0));
      expect(r.trusted, isTrue);
    });

    test('no personal RHR and no awake baseline abstains', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(b, DateTime(2026, 6, 1, 22, 0), 40, hr: 70);
      expect(
        detectSleepOnset(
          b,
          eveningStart: evening,
          now: DateTime(2026, 6, 1, 23, 0),
        ),
        isNull,
      );
    });

    test('late reconnect with no awake evidence is untrusted', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(b, DateTime(2026, 6, 2, 1, 0), 30, hr: 58);
      final r = detectSleepOnset(
        b,
        personalRhr: 55,
        eveningStart: evening,
        now: DateTime(2026, 6, 2, 2, 0),
      );
      expect(r, isNotNull);
      expect(r!.onset, DateTime(2026, 6, 2, 1, 0));
      expect(r.trusted, isFalse);
    });

    test('a > 10 min data gap in the prior hour makes onset untrusted', () {
      final b = <AutoWakeMinuteBucket>[];
      // Awake 20:40–20:50, then a 70-minute hole, asleep at 22:00.
      _add(
        b,
        DateTime(2026, 6, 1, 20, 40),
        10,
        hr: 75,
        dev: 0.12,
        variance: 0.02,
      );
      _add(b, DateTime(2026, 6, 1, 22, 0), 25, hr: 58);
      final r = detectSleepOnset(
        b,
        personalRhr: 55,
        eveningStart: evening,
        now: DateTime(2026, 6, 1, 23, 0),
      );
      expect(r, isNotNull);
      expect(r!.onset, DateTime(2026, 6, 1, 22, 0));
      expect(r.trusted, isFalse);
    });

    test('getting back up within 90 min rejects the false onset', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(
        b,
        DateTime(2026, 6, 1, 21, 0),
        60,
        hr: 72,
        dev: 0.12,
        variance: 0.02,
      );
      _add(b, DateTime(2026, 6, 1, 22, 0), 35); // asleep
      _add(
        b,
        DateTime(2026, 6, 1, 22, 36),
        20,
        hr: 78,
        dev: 0.12,
        variance: 0.02,
      ); // up again
      expect(
        detectSleepOnset(
          b,
          personalRhr: 55,
          eveningStart: evening,
          now: DateTime(2026, 6, 1, 23, 10),
        ),
        isNull,
      );
    });

    test('brief waking after 90 min keeps the planned onset', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(
        b,
        DateTime(2026, 6, 1, 21, 0),
        60,
        hr: 72,
        dev: 0.12,
        variance: 0.02,
      );
      _add(b, DateTime(2026, 6, 1, 22, 0), 95); // asleep past 90 min
      _add(
        b,
        DateTime(2026, 6, 1, 23, 35),
        20,
        hr: 78,
        dev: 0.12,
        variance: 0.02,
      );
      final r = detectSleepOnset(
        b,
        personalRhr: 55,
        eveningStart: evening,
        now: DateTime(2026, 6, 2, 0, 10),
      );
      expect(r, isNotNull);
      expect(r!.onset, DateTime(2026, 6, 1, 22, 0));
      expect(r.trusted, isTrue);
    });

    test('an untrusted calm spell does not hide the later real bedtime', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(b, DateTime(2026, 6, 1, 20, 0), 25); // quiet on the couch
      _add(
        b,
        DateTime(2026, 6, 1, 20, 25),
        155,
        hr: 72,
        dev: 0.09,
        variance: 0.02,
      ); // pottering around
      _add(b, DateTime(2026, 6, 1, 23, 0), 40); // asleep

      final r = detectSleepOnset(
        b,
        personalRhr: 55,
        eveningStart: evening,
        now: DateTime(2026, 6, 1, 23, 40),
      );
      expect(r!.onset, DateTime(2026, 6, 1, 23, 0));
      expect(r.trusted, isTrue);
    });

    test('a brief night waking after a late reconnect stays untrusted', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(b, DateTime(2026, 6, 2, 1, 0), 120);
      _add(
        b,
        DateTime(2026, 6, 2, 3, 0),
        20,
        hr: 72,
        dev: 0.09,
        variance: 0.02,
      );
      _add(b, DateTime(2026, 6, 2, 3, 20), 40);

      final r = detectSleepOnset(
        b,
        personalRhr: 55,
        eveningStart: evening,
        now: DateTime(2026, 6, 2, 4, 0),
      );
      expect(r!.onset, DateTime(2026, 6, 2, 1, 0));
      expect(r.trusted, isFalse);
    });

    test('evening activity does not vouch for a waking after later sleep', () {
      final b = <AutoWakeMinuteBucket>[];
      _add(b, DateTime(2026, 6, 1, 20, 0), 20);
      _add(
        b,
        DateTime(2026, 6, 1, 21, 0),
        30,
        hr: 80,
        dev: 0.09,
        variance: 0.02,
      );
      _add(b, DateTime(2026, 6, 1, 23, 0), 180); // data gap before this
      _add(
        b,
        DateTime(2026, 6, 2, 2, 0),
        10,
        hr: 80,
        dev: 0.09,
        variance: 0.02,
      );
      _add(b, DateTime(2026, 6, 2, 2, 10), 50);

      final r = detectSleepOnset(
        b,
        personalRhr: 60,
        eveningStart: evening,
        now: DateTime(2026, 6, 2, 3, 0),
      );
      expect(r!.onset, DateTime(2026, 6, 1, 20, 0));
      expect(r.trusted, isFalse);
    });

    test('bucket fromRow rejects missing/non-numeric SQL fields', () {
      expect(
        AutoWakeMinuteBucket.tryFromRow({
          'min_ts': 60,
          'n': 40,
          'hr_mean': 58.0,
          'accel_dev': 0.01,
          'accel_var': 0.001,
        }),
        isNotNull,
      );
      expect(
        AutoWakeMinuteBucket.tryFromRow({
          'min_ts': 60,
          'n': 40,
          'hr_mean': null,
          'accel_dev': 0.01,
          'accel_var': 0.001,
        }),
        isNull,
      );
    });
  });
}
