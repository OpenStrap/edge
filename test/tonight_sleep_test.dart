// A calendar day's own sleep is the night that ENDED that morning. Tonight's
// sleep, begun before midnight, belongs to tomorrow, and used to be counted
// here as waking time: every minute of it paid strain's waking allowance, so
// strain fell while the user slept.
//
// Also the stored-window reader the midsleep prior uses: it only accepted a
// `value` envelope that no writer produces.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/substrate.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/synthetic_day.dart';

const int _t0 = 1786700000;

/// 9 h of wear: an hour of exercise, then quiet, then asleep from 6 h on.
Substrate _daySub() {
  final ts = <int>[], hr = <int>[];
  final ax = <double>[], ay = <double>[], az = <double>[];
  for (var i = 0; i < 9 * 3600; i++) {
    ts.add(_t0 + i);
    hr.add(i >= 3600 && i < 7200 ? 130 : (i >= 6 * 3600 ? 52 : 62));
    ax.add(0.01 * ((i % 7) - 3));
    ay.add(0.01 * ((i % 5) - 2));
    az.add(1.0);
  }
  final n = ts.length;
  return Substrate(
    tsSec: ts,
    hr: hr,
    rrTsMs: const [],
    rrMs: const [],
    ax: ax,
    ay: ay,
    az: az,
    spo2Red: List<int>.filled(n, 0),
    spo2Ir: List<int>.filled(n, 0),
    skinTemp: List<int>.filled(n, 0),
    skinContact: List<int>.filled(n, 0),
    deviceFamily: 'gen4',
  );
}

double _strain({int tonight = 0}) {
  final scalars = <String, dynamic>{};
  final sub = _daySub();
  DerivationEngine.applyDayActivity(
    bundle: <String, dynamic>{},
    scalars: scalars,
    daySub: sub,
    profile:
        const Profile(ageYears: 35, sex: 'm', weightKg: 75, heightCm: 178),
    sleepOnsetSec: 0,
    sleepOffsetSec: 0,
    dayStartSec: sub.tsSec.first,
    dayCalendarEndSec: sub.tsSec.last + 1,
    dataNowSec: sub.tsSec.last + 1,
    restingHr: 50,
    tonightSleepOnsetSec: tonight,
    // Strain is priced on the user's prior quiet-waking levels and abstains
    // without them. A level below this day's waking minutes (62 bpm ≈ 0.09
    // HRR), so they net positive and minutes asleep (≈ 0.015 HRR) would net
    // that back down if they were still counted as waking.
    quietHrrHistory: List<double>.filled(7, 0.05),
  );
  return (scalars['strain'] as num).toDouble();
}

const _profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');
final _tenPm = SyntheticDay.sec(DateTime(2026, 7, 13, 22));

/// July 13 and 14 off a gen5 band whose step counter ticks once a second from
/// 22:00 to midnight on the 13th and never otherwise: 7,199 ticks that evening.
Future<void> _seedEveningTicks(String name) async {
  SharedPreferences.setMockInitialValues({});
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  await LocalDb.close();
  LocalDb.dbName = name;
  await databaseFactory
      .deleteDatabase(p.join(await databaseFactory.getDatabasesPath(), name));
  for (final d in [13, 14]) {
    for (final (raws, samples)
        in SyntheticDay(DateTime(2026, 7, d)).primaryBatches()) {
      await LocalDb.commitSyncBatch(raws, samples, deviceFamily: 'gen5');
    }
  }
  await (await LocalDb.instance).rawUpdate(
      'UPDATE decoded_onehz SET step_count = '
      'MAX(0, MIN(7200, rec_ts - ?))',
      [_tenPm]);
}

Future<num?> _stepsOn13() async {
  expect(await DerivationEngine().runDays(_profile, {'2026-07-13'}), 1);
  final row = await LocalDb.dayResult('2026-07-13');
  final bundle = jsonDecode(row!['payload_json'] as String) as Map;
  return (bundle['steps'] as Map)['value'] as num?;
}

void main() {
  group('step counter ticks before midnight, asleep', () {
    tearDown(LocalDb.close);

    test('are not steps when the user set that night\'s times', () async {
      await _seedEveningTicks('tonight_ticks_override.db');
      await LocalDb.putSleepOverride(
        dayId: '2026-07-14',
        onsetTs: _tenPm + 3600,
        offsetTs: _tenPm + 9 * 3600,
        source: 'manual',
      );
      expect(await DerivationEngine().runDays(_profile, {'2026-07-14'}), 1);
      final night = jsonDecode((await LocalDb.dayResult('2026-07-14'))![
          'payload_json'] as String) as Map;
      final asleep = <int>{
        for (final s in ((night['series'] as Map)['hypnogram'] as List))
          if (s['stage'] != 'wake' && s['stage'] != 'unobserved')
            for (var t = s['start'] as int; t < (s['end'] as int); t++) t,
      };
      var minutes = 0;
      for (var m = _tenPm; m < _tenPm + 7200; m += 60) {
        if ([for (var i = 0; i < 60; i++) m + i].every(asleep.contains)) {
          minutes++;
        }
      }
      expect(minutes, greaterThan(20));
      expect(await _stepsOn13(), 7199 - 60 * minutes);
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('are not steps when that night is only stored by an older version',
        () async {
      await _seedEveningTicks('tonight_ticks_old_version.db');
      Map<String, Object> seg(int fromMin, int toMin, String stage) => {
            'start': _tenPm + fromMin * 60,
            'end': _tenPm + toMin * 60,
            'stage': stage,
          };
      // Asleep 23:00, up 23:30 to 23:40, asleep again to 07:00.
      await LocalDb.putDayResult(
        dayId: '2026-07-14',
        algoVersion: kAlgoVersion - 1,
        payloadJson: jsonEncode({
          'series': {
            'hypnogram': [
              seg(60, 75, 'light'),
              seg(75, 90, 'deep'),
              seg(90, 100, 'wake'),
              seg(100, 540, 'light'),
            ],
          },
        }),
        windowJson: jsonEncode({
          'onset_ms': (_tenPm + 3600) * 1000,
          'offset_ms': (_tenPm + 9 * 3600) * 1000,
        }),
      );
      expect(await _stepsOn13(), 7199 - 60 * 50);
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  test('falling asleep before midnight does not lower the day\'s strain', () {
    final awake = _strain();
    final asleep = _strain(tonight: _t0 + 6 * 3600);
    // Three hours asleep no longer pay the waking allowance.
    expect(asleep, greaterThan(awake));
  });

  group('tonightSleep', () {
    const dayStart = 1000000, dayEnd = dayStart + 86400;
    test('a night begun this evening is tonight\'s', () {
      final next = (startSec: dayEnd - 3600, endSec: dayEnd + 6 * 3600);
      expect(
        DerivationEngine.tonightSleep(next,
            dayStartSec: dayStart, dayEndSec: dayEnd, sleepOffsetSec: 0),
        next,
      );
    });
    test('a night begun after midnight is not', () {
      expect(
        DerivationEngine.tonightSleep(
            (startSec: dayEnd + 600, endSec: dayEnd + 7 * 3600),
            dayStartSec: dayStart,
            dayEndSec: dayEnd,
            sleepOffsetSec: 0),
        isNull,
      );
    });
  });

  group('storedWindowSpan', () {
    test('reads the bare SleepWindow.toJson() every writer stores', () {
      final raw = jsonEncode({
        'onset_idx': 0,
        'offset_idx': 100,
        'onset_ms': 1786700000000,
        'offset_ms': 1786728800000,
        'spt_sec': 28800,
      });
      expect(DerivationEngine.storedWindowSpan(raw),
          (startSec: 1786700000, endSec: 1786728800));
    });
    test('a night with no sleep holds no window', () {
      expect(DerivationEngine.storedWindowSpan(jsonEncode({'value': '—'})),
          isNull);
      expect(DerivationEngine.storedWindowSpan('{}'), isNull);
    });
  });
}
