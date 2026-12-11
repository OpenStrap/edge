import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/vo2max_standing_read.dart';
import 'package:openstrap_edge/data/session_load.dart';

const _now = 1800000000;

Map<String, dynamic> _s(int daysAgo, Object? v) =>
    {'start_ts': _now - daysAgo * 86400, 'vo2max_estimate': v};

void main() {
  test('null until three runs carry an estimate', () {
    expect(
        readVo2maxStanding([_s(1, 42.0), _s(2, 44.0), _s(3, null)],
            nowSec: _now),
        isNull);
  });

  test('the median of the recent estimates, not the newest or the oldest', () {
    // newest 40, middle 44, oldest 50: only the median is 44.
    expect(
        readVo2maxStanding([_s(1, 40.0), _s(2, 44.0), _s(3, 50.0)],
            nowSec: _now),
        44.0);
  });

  test('a private run does not count towards the standing figure', () {
    final rows = [
      _s(1, 40.0),
      _s(2, 41.0),
      {..._s(3, 42.0), 'private': 1},
    ];
    expect(readVo2maxStanding(rows, nowSec: _now), isNull);
    expect(readVo2maxStanding([...rows, _s(4, 43.0)], nowSec: _now),
        isNotNull);
  });

  group('fitnessAgeFor', () {
    test('an 18-year-old with 46 is a few years older than 18', () {
      // mean for 18 (men) 54.4, 8.4 below it, 0.434 years per mL/kg/min.
      expect(fitnessAgeFor(46, {'sex': 'm', 'age': 18}), closeTo(21.6, 0.1));
    });

    test('no age or sex means no fitness age, not a default one', () {
      expect(fitnessAgeFor(40, {'sex': 'm'}), isNull);
      expect(fitnessAgeFor(40, {'age': 30}), isNull);
    });

    test('follows an age edit, through the reference mean for that age', () {
      expect(fitnessAgeFor(40, {'sex': 'm', 'age': 30}), closeTo(35.0, 0.1));
      expect(fitnessAgeFor(40, {'sex': 'm', 'age': 50}), closeTo(52.0, 0.1));
    });
  });

  test('a ruck, or any session holding a weight, carries a load', () {
    expect(sessionCarriedLoad({'type': 'rucking'}), isTrue);
    expect(sessionCarriedLoad({'type': 'walking', 'load_kg': 12.0}), isTrue);
    expect(sessionCarriedLoad({'type': 'run'}), isFalse);
    expect(sessionCarriedLoad({'type': 'run', 'load_kg': 0}), isFalse);
  });
}
