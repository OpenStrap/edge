// A Garmin watch synced more than once: a sleep file read again as it grows,
// two monitoring files for one day, a vendor write that fails, the derive a
// sync must queue, and the words its numbers are shown with. Each case runs
// the real Garmin link, host and sqlite (GarminLink.ingestForTest).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart' show kGarminNotifyChar;
import 'package:openstrap_edge/ble/adapters/adapter.dart' show BandEvent, BandNote, ReplayBandLink, SampleBatch, VendorHypnogram, VendorScalars;
import 'package:openstrap_edge/ble/adapters/garmin.dart' show GarminAdapter, garminDecodeReadFiles;
import 'package:openstrap_edge/ble/adapters/host.dart';
import 'package:openstrap_edge/ble/garmin_link.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart';
import 'package:openstrap_edge/ui2/screens/day_timeline.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/garmin_watch.dart';
import 'support/synthetic_day.dart';

const String _day = '2026-10-04';
int _sec(DateTime t) => SyntheticDay.sec(t);

/// A sleep file: each (start, level) begins a stage; [end] closes the last.
/// On the wire that is a sleep-start event, then each level at its end.
Uint8List _sleepFile(List<(DateTime, int)> levels, DateTime end) =>
    _levelFile([
      for (var i = 0; i < levels.length; i++)
        (i + 1 < levels.length ? levels[i + 1].$1 : end, levels[i].$2),
    ], start: levels.first.$1);

/// The raw sleep level records (time, level), after a sleep-start event at
/// [start] when given.
Uint8List _levelFile(List<(DateTime, int)> records, {DateTime? start}) {
  final w = FitWriter()
    ..define(0, kFitMsgSleepLevel, [(253, 4, 0x86), (0, 1, 0x00)])
    ..define(1, kFitMsgEvent, [(253, 4, 0x86), (0, 1, 0x00), (1, 1, 0x00)]);
  if (start != null) w.data(1, [...u32le(fitSec(_sec(start))), 74, 0]);
  for (final (t, level) in records) {
    w.data(0, [...u32le(fitSec(_sec(t))), level]);
  }
  return w.build();
}

/// A monitoring file carrying one SpO2 and one respiration sample at [t].
Uint8List _monitorFile(DateTime t, int spo2, double resp) => (FitWriter()
      ..define(2, kFitMsgSpo2Data, [(253, 4, 0x86), (0, 1, 0x02)])
      ..define(3, kFitMsgRespirationRate, [(253, 4, 0x86), (0, 2, 0x84)])
      ..data(2, [...u32le(fitSec(_sec(t))), spo2])
      ..data(3, [...u32le(fitSec(_sec(t))), ...u16le((resp * 100).round())]))
    .build();

/// A monitoring file whose last walking record, at [t], counts [cycles].
Uint8List _stepsFile(DateTime t, int cycles) => (FitWriter()
      ..define(0, kFitMsgMonitoring, [(253, 4, 0x86), (5, 1, 0x00), (3, 4, 0x86)])
      ..data(0, [...u32le(fitSec(_sec(t))), 6, ...u32le(cycles)]))
    .build();

Future<void> _sync(String id, Map<int, (int, int, Uint8List)> files) async {
  await GarminLink.instance.ingestForTest(id, GarminWatchScript(files).reply,
      nowSeconds: () => _sec(DateTime(2026, 10, 4, 22, 30)));
}

Future<void> _watch(String id) async {
  await LocalDb.upsertDevice(
      id: id, adapterId: 'garmin', remoteId: 'AA:BB:CC:00:00:09', label: id);
  await LocalDb.setCursor(kActiveWearableCursor, id);
  await LocalDb.setCursor(wearableEnabledCursor('garmin'), '1');
}

const Profile _profile =
    Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');

Future<num> _served(String row) async =>
    (await dayCells(_day))![row]!['value'] as num;

/// Drives the real [GarminAdapter] against [script] and returns the error
/// its stream ended on, or null. [dropAfterWrites] closes the link once the
/// phone has written that many frames, as a watch walking out of range does.
Future<Object?> _adapterOutcome(GarminWatchScript script,
    {int? dropAfterWrites, List<BandEvent>? events}) async {
  final link = ReplayBandLink();
  final adapter = GarminAdapter(
    nowSeconds: () => _sec(DateTime(2026, 10, 4, 22, 30)),
    handshakeTimeout: const Duration(milliseconds: 200),
    configWait: const Duration(milliseconds: 50),
    sessionWindow: const Duration(seconds: 10),
    registerTimeout: const Duration(milliseconds: 200),
    notReadyDelay: const Duration(milliseconds: 10),
  );
  Object? error;
  final done = Completer<void>();
  adapter.run(link).listen((e) => events?.add(e), onError: (Object e) => error = e,
      onDone: done.complete);
  var served = 0;
  for (var spin = 0; spin < 4000 && !done.isCompleted; spin++) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
    if (dropAfterWrites != null && link.writes.length >= dropAfterWrites) {
      await link.close();
      break;
    }
    while (served < link.writes.length) {
      for (final n in script.reply(link.writes[served++].$2)) {
        link.feed(kGarminNotifyChar, n, atSec: 0);
      }
    }
  }
  await done.future.timeout(const Duration(seconds: 5));
  return error;
}

/// A watch that sends a malformed chunk (payload too short to parse) before
/// the first download status (no download active) and another right after it
/// (mid-download), and records the status of every chunk ack.
class _StrayChunkWatch extends GarminWatchScript {
  _StrayChunkWatch(super.files, {this.midCount = 1, this.midSkip = 0, this.lateCount = 0});
  /// junk chunks sent after the last file, once the queue has drained
  final int lateCount;
  final int midCount;
  /// multi-message replies to let pass before the mid-download junk, so it
  /// can land on a file rather than the directory
  int midSkip;
  final _tx = GarminCobsReassembler();
  final ackStatuses = <int>[];
  var _strayed = false;
  var _midDownload = false;
  final offsets = <int>[];

  // the directory plus every file has been asked for
  bool _isLast(List<int> written) => downloaded.length == files.length + 1;

  @override
  List<List<int>> reply(List<int> written) {
    if (written.length > 1 && written[0] == GarminWatchScript.handle) {
      for (final raw in _tx.feed(written.sublist(1))) {
        final f = garminParseGfdiFrame(raw);
        if (f != null &&
            garminMessageType(f.type) == kGarminMsgResponse &&
            f.payload.length >= 4 &&
            (f.payload[0] | (f.payload[1] << 8)) == kGarminMsgFileTransferData) {
          ackStatuses.add(f.payload[3]);
          offsets.add(f.payload[4] | (f.payload[5] << 8));
        }
      }
    }
    final out = super.reply(written);
    final bad = [
      GarminWatchScript.handle,
      ...garminCobsEncode(
          garminBuildGfdiFrame(kGarminMsgFileTransferData, [0, 1]))
    ];
    if (lateCount > 0 && out.length > 1 && written.length > 1 && _isLast(written)) {
      for (var i = 0; i < lateCount; i++) {
        out.add(bad);
      }
    }
    if (!_strayed && out.length > 1) {
      _strayed = true;
      out.add(bad); // setup traffic: nothing is downloading
    } else if (!_midDownload && out.length > 1 && midSkip-- <= 0) {
      _midDownload = true;
      for (var i = 0; i < midCount; i++) {
        out.insert(1, bad); // right after the status: a download is active
      }
    }
    return out;
  }
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'garmin_sync_fixes_test.db';
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    BandHost.onWearableStored = null;
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  test('a sleep file read again as it grows replaces its stage minutes',
      () async {
    const id = 'garmin-regrow';
    await _watch(id);
    final onset = DateTime(2026, 10, 3, 23);
    // A sync at 02:00, mid-night: 60 deep minutes so far.
    await _sync(id, {
      2: (kGarminFitSleep, _sec(DateTime(2026, 10, 4, 2)),
          _sleepFile([(onset, 2), (DateTime(2026, 10, 4, 1), 3)],
              DateTime(2026, 10, 4, 2))),
    });
    expect(await _served('sleep_stages'), 60);
    // The same file after the night: 90 deep minutes in all, not 60 + 90.
    await _sync(id, {
      2: (kGarminFitSleep, _sec(DateTime(2026, 10, 4, 7)),
          _sleepFile([
            (onset, 2),
            (DateTime(2026, 10, 4, 1), 3),
            (DateTime(2026, 10, 4, 2, 30), 2),
          ], DateTime(2026, 10, 4, 7))),
    });
    expect(await _served('sleep_stages'), 90);
  });

  test('a first stage whose start moves as the file grows is not added twice',
      () async {
    const id = 'garmin-sleep-regrow-invalid';
    await _watch(id);
    final start = DateTime(2026, 10, 4, 1);
    final first = [
      (DateTime(2026, 10, 4, 1, 1), 0),
      (DateTime(2026, 10, 4, 1, 40), 3),
    ];
    // Records a minute apart so far: the stage reaches back 5 at most.
    await _sync(id, {
      2: (kGarminFitSleep, _sec(DateTime(2026, 10, 4, 2)),
          _levelFile(first, start: start)),
    });
    expect(await _served('sleep_stages'), 5);
    // Longer spacing later in the night: now it reaches the record before it.
    await _sync(id, {
      2: (kGarminFitSleep, _sec(DateTime(2026, 10, 4, 7)),
          _levelFile([
            ...first,
            for (var i = 1; i <= 5; i++)
              (DateTime(2026, 10, 4, 1, 40 + 30 * i), 2),
          ], start: start)),
    });
    expect(await _served('sleep_stages'), 39);
  });

  test('a file stamped with device uptime stores nothing at 1990', () async {
    const id = 'garmin-uptime-stamp';
    await _watch(id);
    final f = (FitWriter()
          ..define(2, kFitMsgSpo2Data, [(253, 4, 0x86), (0, 1, 0x02)])
          ..data(2, [...u32le(0xF000), 90]))
        .build();
    await _sync(id, {1: (kGarminFitMonitor, 1, f)});
    for (final d in ['1989-12-31', '1990-01-01']) {
      expect((await dayCells(d))?['spo2']?['value'], isNull, reason: d);
    }
  });

  test('uptime-stamped steps and sleep store nothing at 1990', () async {
    const id = 'garmin-uptime-steps';
    await _watch(id);
    final steps = (FitWriter()
          ..define(0, kFitMsgMonitoring,
              [(253, 4, 0x86), (5, 1, 0x00), (3, 4, 0x86)])
          ..data(0, [...u32le(0xF000), 6, ...u32le(900)]))
        .build();
    final sleep = (FitWriter()
          ..define(0, kFitMsgSleepLevel, [(253, 4, 0x86), (0, 1, 0x00)])
          ..data(0, [...u32le(0xF000), 2])
          ..data(0, [...u32le(0xF000 + 3600), 0xff]))
        .build();
    await _sync(id, {
      1: (kGarminFitMonitor, 1, steps),
      2: (kGarminFitSleep, 2, sleep),
    });
    for (final d in ['1989-12-31', '1990-01-01']) {
      final c = await dayCells(d);
      expect(c?['steps']?['value'], isNull, reason: d);
      expect(c?['sleep_stages']?['value'], isNull, reason: d);
    }
  });

  test('a future-stamped record is dropped, a valid one beside it kept',
      () async {
    const id = 'garmin-future-stamp';
    await _watch(id);
    final f = (FitWriter()
          ..define(2, kFitMsgSpo2Data, [(253, 4, 0x86), (0, 1, 0x02)])
          ..data(2, [...u32le(fitSec(_sec(DateTime(2026, 10, 4, 20)))), 95])
          ..data(2, [...u32le(fitSec(_sec(DateTime(2026, 10, 5, 1, 30)))), 80]))
        .build();
    await _sync(id, {1: (kGarminFitMonitor, 1, f)});
    expect(await _served('spo2'), 95);
    expect((await dayCells('2026-10-05'))?['spo2']?['value'], isNull);
  });

  test('a bad stamp after a sleep stage does not eat that stage', () async {
    const id = 'garmin-sleep-badend';
    await _watch(id);
    await _sync(id, {
      2: (kGarminFitSleep, 2,
          _levelFile([
            (DateTime(2026, 10, 4, 1), 3),
            (DateTime(2026, 10, 5, 5), 2),
          ])),
    });
    expect(await _served('sleep_stages'), 1);
  });

  test('a bad stamp between two stages does not stretch the second', () async {
    const id = 'garmin-sleep-badmid';
    await _watch(id);
    await _sync(id, {
      2: (kGarminFitSleep, 2,
          _levelFile([
            (DateTime(2026, 10, 4, 1), 3),
            (DateTime(2026, 10, 7, 1), 2),
            (DateTime(2026, 10, 4, 3), 3),
          ])),
    });
    expect(await _served('sleep_stages'), 2);
  });

  test('uptime-stamped hr, hrv, resting hr, respiration, stress store nothing',
      () async {
    const id = 'garmin-uptime-all';
    await _watch(id);
    final t = u32le(0xF000);
    final f = (FitWriter()
          ..define(0, kFitMsgMonitoring, [(253, 4, 0x86), (27, 1, 0x02)])
          ..define(1, kFitMsgHrvStatusSummary, [(253, 4, 0x86), (1, 2, 0x84)])
          ..define(2, kFitMsgMonitoringHrData, [(253, 4, 0x86), (1, 1, 0x02)])
          ..define(3, kFitMsgRespirationRate, [(253, 4, 0x86), (0, 2, 0x84)])
          ..define(4, kFitMsgStressLevel, [(253, 4, 0x86), (0, 1, 0x01)])
          ..data(0, [...t, 70])
          ..data(1, [...t, ...u16le(60 * 128)])
          ..data(2, [...t, 55])
          ..data(3, [...t, ...u16le(1500)])
          ..data(4, [...t, 40]))
        .build();
    await _sync(id, {1: (kGarminFitMonitor, 1, f)});
    for (final d in ['1989-12-31', '1990-01-01']) {
      final c = await dayCells(d);
      expect(c == null || c.values.every((v) => v['value'] == null), isTrue,
          reason: d);
    }
  });

  test("a record from minutes ago still stores today's steps", () async {
    const id = 'garmin-fresh-steps';
    await _watch(id);
    final t = DateTime(2026, 10, 4, 22, 25); // 5 min before the pinned clock
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(t), _stepsFile(t, 700)),
    });
    final d = DateTime(t.year, t.month, t.day);
    final date = '${d.year}-${d.month.toString().padLeft(2, '0')}-'
        '${d.day.toString().padLeft(2, '0')}';
    expect((await dayCells(date))?['steps']?['value'], 700);
  });

  test('steps stamped a couple of days past the clock store nothing', () async {
    const id = 'garmin-future-steps';
    await _watch(id);
    final t = DateTime(2026, 10, 7, 12);
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 22, 25)), _stepsFile(t, 700)),
    });
    expect((await dayCells('2026-10-07'))?['steps']?['value'], isNull);
  });

  test('steps later today but past the clock bound store nothing', () async {
    const id = 'garmin-late-steps';
    await _watch(id);
    final t = DateTime(2026, 10, 4, 23, 59);
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 22, 25)), _stepsFile(t, 700)),
    });
    expect((await dayCells('2026-10-04'))?['steps']?['value'], isNull);
  });

  // One file with a step, an HR and a sleep-level record, all at [sec].
  Future<List<BandEvent>> badClockEvents(int sec) async {
    final file = (FitWriter()
          ..define(0, kFitMsgMonitoring,
              [(253, 4, 0x86), (5, 1, 0x00), (3, 4, 0x86), (27, 1, 0x02)])
          ..data(0, [...u32le(fitSec(sec)), 6, ...u32le(900), 60])
          ..define(1, kFitMsgSleepLevel, [(253, 4, 0x86), (0, 1, 0x00)])
          ..data(1, [...u32le(fitSec(sec)), 3])
          ..data(1, [...u32le(fitSec(sec) + 600), 0xff]))
        .build();
    final events = <BandEvent>[];
    await _adapterOutcome(
        GarminWatchScript({1: (kGarminFitMonitor, sec, file)}),
        events: events);
    return events;
  }

  void expectNothingFiled(List<BandEvent> events) {
    expect(events.whereType<VendorScalars>(), isEmpty);
    expect(events.whereType<VendorHypnogram>(), isEmpty);
    expect(events.whereType<SampleBatch>().expand((b) => b.samples), isEmpty);
  }

  test('a file stamped on the watch\'s power-on clock files nothing', () async {
    // 5000 s since power-on reads as 1990 once the FIT epoch is added
    expectNothingFiled(await badClockEvents(5000));
  });

  test('a far-future stamp files nothing', () async {
    final now = _sec(DateTime(2026, 10, 4, 22, 30)); // the pinned clock
    expectNothingFiled(await badClockEvents(now + 2 * 86400));
  });

  test('an hrv summary of 0 or a corrupt u16 is not the watch hrv', () async {
    const id = 'garmin-bad-hrv';
    await _watch(id);
    Uint8List hrv(DateTime t, int raw) => (FitWriter()
          ..define(1, kFitMsgHrvStatusSummary, [(253, 4, 0x86), (1, 2, 0x84)])
          ..data(1, [...u32le(fitSec(_sec(t))), ...u16le(raw)]))
        .build();
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 6)),
          hrv(DateTime(2026, 10, 4, 6), 0)),
      2: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 7)),
          hrv(DateTime(2026, 10, 4, 7), 0xFFFE)),
      3: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 8)),
          hrv(DateTime(2026, 10, 4, 8), 45 * 128)),
    });
    expect(await _served('hrv'), 45);
  });

  test('a current file files its steps, hr and sleep', () async {
    final now = _sec(DateTime(2026, 10, 4, 22, 30)); // the pinned clock
    final events = await badClockEvents(now - 3600);
    expect(events.whereType<VendorScalars>(), isNotEmpty);
    expect(events.whereType<VendorHypnogram>(), isNotEmpty);
    expect(events.whereType<SampleBatch>().expand((b) => b.samples),
        isNotEmpty);
  });

  test("two monitoring files of one day: the day's mean is both files'",
      () async {
    const id = 'garmin-two-files';
    await _watch(id);
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 8)),
          _monitorFile(DateTime(2026, 10, 4, 8), 90, 12)),
      4: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 16)),
          _monitorFile(DateTime(2026, 10, 4, 16), 98, 16)),
    });
    expect(await _served('spo2'), 94);
    expect(await _served('respiratory_rate'), 14);
  });

  test('an out of range spo2 byte is dropped, not averaged into the day',
      () async {
    const id = 'garmin-bad-spo2';
    await _watch(id);
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 8)),
          _monitorFile(DateTime(2026, 10, 4, 8), 96, 12)),
      4: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 16)),
          _monitorFile(DateTime(2026, 10, 4, 16), 200, 16)),
    });
    expect(await _served('spo2'), 96);
  });

  test('an out of range respiration value is dropped, not averaged in',
      () async {
    const id = 'garmin-bad-resp';
    await _watch(id);
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 8)),
          _monitorFile(DateTime(2026, 10, 4, 8), 96, 12)),
      4: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 16)),
          _monitorFile(DateTime(2026, 10, 4, 16), 96, 327)),
    });
    expect(await _served('respiratory_rate'), 12);
  });

  test('an out of range resting hr and stress score are not stored',
      () async {
    const id = 'garmin-bad-hr-stress';
    await _watch(id);
    final t = fitSec(_sec(DateTime(2026, 10, 4, 8)));
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 8)),
          (FitWriter()
                ..define(0, kFitMsgMonitoringHrData, [(253, 4, 0x86), (1, 1, 2)])
                ..data(0, [...u32le(t), 240])
                ..define(1, kFitMsgStressLevel, [(253, 4, 0x86), (0, 1, 2)])
                ..data(1, [...u32le(t), 101]))
              .build()),
    });
    final keys = {
      for (final r in await LocalDb.observationsForDay(_day))
        if (r['device_id'] == id) r['vendor_key']
    };
    expect(keys, isNot(contains('resting_hr')));
    expect(keys, isNot(contains('stress_avg')));
  });

  test('a stored out of range row is dropped and its file read again',
      () async {
    const id = 'garmin-stale-range';
    await _watch(id);
    final at = DateTime(2026, 10, 4, 9);
    final file = _monitorFile(at, 96, 12);
    final entry = (kGarminFitMonitor, _sec(at), file);
    // a row an older build stored, and the file marked as already read
    await (await LocalDb.instance).insert('observation', {
      'device_id': id,
      'ts_ms': at.millisecondsSinceEpoch,
      'date': _day,
      'source_kind': 'vendor',
      'vendor_key': 'spo2_avg',
      'value': 149.0,
      'unit': '%',
      'attribution': 'garmin',
    });
    Future<void> bad(String dev, String key, num v, [String kind = 'vendor']) async =>
        (await LocalDb.instance).insert('observation', {
          'device_id': dev,
          'ts_ms': at.millisecondsSinceEpoch + 1,
          'date': _day,
          'source_kind': kind,
          'vendor_key': key,
          'value': v,
          'unit': '',
          'attribution': 'garmin',
        });
    await bad(id, 'resting_hr', 0);
    await bad(id, 'respiration_avg', 327);
    await bad(id, 'stress_avg', 150);
    await bad('garmin-other-device', 'spo2_avg', 149);
    await LocalDb.setCursor('garmin_fit_files:$id',
        '1:${entry.$2}:${file.length}');
    await _sync(id, {1: entry});
    final rows = [
      for (final r in await LocalDb.observationsForDay(_day))
        if (r['device_id'] == id && r['vendor_key'] == 'spo2_avg') r['value']
    ];
    expect(rows, [96]);
    final left = {
      for (final r in await LocalDb.observationsForDay(_day))
        if (r['device_id'] == id) '${r['vendor_key']}=${r['value']}'
    };
    expect(left, isNot(contains('resting_hr=0')));
    expect(left, isNot(contains('respiration_avg=327')));
    expect(left, isNot(contains('stress_avg=150')));
    expect([
      for (final r in await LocalDb.observationsForDay(_day))
        if (r['device_id'] == 'garmin-other-device') r['value']
    ], [149]);
  });

  Future<String> backupWithBadRow(String id, String name) async {
    final dir = await databaseFactory.getDatabasesPath();
    final path = '$dir/$name.db';
    await databaseFactory.deleteDatabase(path);
    final db = await LocalDb.instance;
    await db.execute("ATTACH DATABASE '$path' AS bk");
    await db.execute('CREATE TABLE bk.observation AS SELECT * FROM observation WHERE 0');
    await db.execute("INSERT INTO bk.observation (device_id, ts_ms, date, source_kind, "
        "vendor_key, value, unit, attribution) VALUES "
        "('$id', 1, '$_day', 'vendor', 'spo2_avg', 149, '%', 'Garmin')");
    await db.execute('DETACH DATABASE bk');
    return path;
  }

  test('a restore brings back an old bad row and the next sync cleans it',
      () async {
    const id = 'garmin-restore-range';
    await _watch(id);
    await LocalDb.setCursor('garmin_range_reconciled:$id', '1');
    await LocalDb.importFromDbFile(await backupWithBadRow(id, 'garmin_restore_range'));
    expect(await LocalDb.getCursor('garmin_range_reconciled:$id'), isNull);
    Future<List<Object?>> vals() async => [
          for (final r in await LocalDb.observationsForDay(_day))
            if (r['device_id'] == id && r['vendor_key'] == 'spo2_avg') r['value']
        ];
    // gone right after the restore, before any sync
    expect(await vals(), isEmpty);
    final at = DateTime(2026, 10, 4, 9);
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(at), _monitorFile(at, 96, 12)),
    });
    expect(await vals(), [96]);
  });

  test('a bad row is not merged in the first place', () async {
    const id = 'garmin-restore-skip';
    await LocalDb.importFromDbFile(await backupWithBadRow(id, 'garmin_restore_skip'));
    final rows = await LocalDb.observationsForDay(_day);
    expect(rows.where((r) => r['device_id'] == id), isEmpty);
  });

  test('restore keeps another vendor row and a sub-1 spo2 is dropped',
      () async {
    const id = 'garmin-restore-vendors';
    final path = await backupWithBadRow(id, 'garmin_restore_vendors');
    final bk = await openDatabase(path, singleInstance: false);
    await bk.execute("INSERT INTO observation (device_id, ts_ms, date, "
        "source_kind, vendor_key, value, unit, attribution) VALUES "
        "('other-ring', 2, '$_day', 'vendor', 'respiration_avg', 65, 'rpm', 'Helio'), "
        "('$id', 3, '$_day', 'vendor', 'spo2_avg', 0.5, '%', 'Garmin')");
    await bk.close();
    await LocalDb.importFromDbFile(path);
    final rows = await LocalDb.observationsForDay(_day);
    expect(rows.where((r) => r['device_id'] == 'other-ring'), hasLength(1));
    expect(rows.where((r) => r['device_id'] == id), isEmpty);
  });

  test('a marker carried inside the backup is not restored', () async {
    const id = 'garmin-restore-marker';
    final path = await backupWithBadRow(id, 'garmin_restore_marker');
    final bk = await openDatabase(path, singleInstance: false);
    await bk.execute('CREATE TABLE sync_cursor (name TEXT PRIMARY KEY, '
        'value TEXT, updated_at INTEGER)');
    await bk.execute("INSERT INTO sync_cursor VALUES "
        "('garmin_range_reconciled:$id', '1', 1)");
    await bk.close();
    await LocalDb.importFromDbFile(path);
    expect(await LocalDb.getCursor('garmin_range_reconciled:$id'), isNull);
  });

  test('a restore whose settings step fails still clears the marker',
      () async {
    const id = 'garmin-restore-fail';
    SharedPreferences.setMockInitialValues({});
    await LocalDb.setCursor('garmin_range_reconciled:$id', '1');
    final path = await backupWithBadRow(id, 'garmin_restore_fail');
    // a prefs table the settings restore cannot read, after the merge
    final bk = await openDatabase(path, singleInstance: false);
    await bk.execute('CREATE TABLE backup_prefs (nope TEXT)');
    await bk.execute("INSERT INTO backup_prefs VALUES ('x')");
    await bk.close();
    Object? err;
    try {
      await LocalDb.importFromDbFile(path);
    } catch (e) {
      err = e;
    }
    expect(err, isNotNull);
    expect(await LocalDb.getCursor('garmin_range_reconciled:$id'), isNull);
  });

  test('a restore of an odd backup leaves no marker behind', () async {
    const id = 'garmin-restore-merge-fail';
    await LocalDb.setCursor('garmin_range_reconciled:$id', '1');
    final path = '${Directory.systemTemp.path}/garmin_restore_merge_fail.db';
    await databaseFactory.deleteDatabase(path);
    final bk = await openDatabase(path, singleInstance: false);
    await bk.execute('CREATE TABLE observation (nope TEXT)');
    await bk.execute("INSERT INTO observation VALUES ('x')");
    await bk.close();
    try {
      await LocalDb.importFromDbFile(path);
    } catch (_) {}
    expect(await LocalDb.getCursor('garmin_range_reconciled:$id'), isNull);
  });

  test('a day whose first spo2 sample is invalid keeps one row on re-read',
      () async {
    const id = 'garmin-first-bad';
    await _watch(id);
    final t1 = fitSec(_sec(DateTime(2026, 10, 4, 9)));
    final t2 = fitSec(_sec(DateTime(2026, 10, 4, 10)));
    final file = (FitWriter()
          ..define(2, kFitMsgSpo2Data, [(253, 4, 0x86), (0, 1, 0x02)])
          ..data(2, [...u32le(t1), 200])
          ..data(2, [...u32le(t2), 80]))
        .build();
    for (final size in [1, 2]) {
      await _sync(id, {
        1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 9)) + size, file),
      });
    }
    final rows = [
      for (final r in await LocalDb.observationsForDay(_day))
        if (r['device_id'] == id && r['vendor_key'] == 'spo2_avg') r['value']
    ];
    expect(rows, [80]);
  });

  test("the day timeline lists the watch's split mean once, and not its "
      'stress index', () async {
    const id = 'garmin-two-files';
    final db = await LocalDb.instance;
    await db.insert('observation', {
      'device_id': id,
      'ts_ms': DateTime(2026, 10, 4, 12).millisecondsSinceEpoch,
      'date': _day,
      'source_kind': 'device',
      'vendor_key': 'stress_avg',
      'value': 31,
      'unit': '',
      'attribution': 'Garmin',
    });
    final rows = [
      for (final r
          in await timelineObservations(await LocalDb.observationsForDay(_day)))
        if (r['device_id'] == id) r,
    ];
    expect({for (final r in rows) r['vendor_key']: r['value']},
        {'spo2_avg': 94, 'respiration_avg': 14});
    expect(rows, hasLength(2));
  });

  test("an earlier monitoring file read after a later one keeps the day's "
      'larger step total', () async {
    const id = 'garmin-steps-reread';
    await _watch(id);
    final files = {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 12)),
          _stepsFile(DateTime(2026, 10, 4, 11, 59), 2880)),
      4: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 22)),
          _stepsFile(DateTime(2026, 10, 4, 21, 59), 5280)),
    };
    // The morning's file is refused past the retries: only the evening's
    // is read this sync, and the next reads the morning's alone.
    await GarminLink.instance.ingestForTest(
        id, GarminWatchScript(files, notReady: {1: 99}).reply,
        nowSeconds: () => _sec(DateTime(2026, 10, 4, 22, 30)));
    expect(await _served('steps'), 5280);
    await _sync(id, files);
    expect(await _served('steps'), 5280);
  });

  test('a failed vendor write leaves the file unread, so the next sync '
      'banks it', () async {
    const id = 'garmin-write-fails';
    await _watch(id);
    final files = {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 9)),
          _monitorFile(DateTime(2026, 10, 4, 9), 95, 15)),
    };
    final db = await LocalDb.instance;
    // The write fails; the read of the stored step totals before it does not.
    await db.execute('CREATE TRIGGER observation_off BEFORE INSERT ON '
        "observation BEGIN SELECT RAISE(ABORT, 'off'); END");
    try {
      await _sync(id, files);
    } finally {
      await db.execute('DROP TRIGGER observation_off');
    }
    expect(await LocalDb.getCursor('garmin_fit_files:$id'), isNull,
        reason: 'the bookmark must not outrun the numbers');
    await _sync(id, files);
    expect(await LocalDb.getCursor('garmin_fit_files:$id'), isNotNull);
    expect(await _served('spo2'), 95);
  });

  test("a sync that banked something queues a derive of the watch's days",
      () async {
    const id = 'garmin-derive';
    await _watch(id);
    var pokes = 0;
    BandHost.onWearableStored = () => pokes++;
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 10)),
          _monitorFile(DateTime(2026, 10, 4, 10), 96, 14)),
    });
    expect(pokes, 1);
    // Headless (no app to poke): the job is queued for the app to drain.
    BandHost.onWearableStored = null;
    final db = await LocalDb.instance;
    await db.delete('compute_jobs');
    await _sync(id, {
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 11)),
          _monitorFile(DateTime(2026, 10, 4, 11), 96, 14)),
    });
    expect(
        await db.query('compute_jobs',
            where: 'state = ? AND type = ?',
            whereArgs: ['queued', 'derive_heavy']),
        isNotEmpty);
  });

  test('a sync that banks several days derives every one of them', () async {
    const id = 'garmin-days';
    await _watch(id);
    BandHost.onWearableStored = null;
    final db = await LocalDb.instance;
    await db.delete('compute_jobs');
    await _sync(id,
        SyntheticDay.garminDays([for (final d in [28, 29]) SyntheticDay(DateTime(2026, 9, d))]));
    // Drain the queued job the way the scheduler does.
    final job = (await LocalDb.takeNextComputeJob())!;
    await DerivationEngine().run(_profile,
        heavy: job['type'] == 'derive_heavy');
    for (final day in ['2026-09-28', '2026-09-29']) {
      expect(await LocalDb.dayResult(day), isNotNull, reason: day);
    }
  });

  test("a nap's sleep file on the night's date adds nothing to the night's "
      'stage minutes', () async {
    const id = 'garmin-nap';
    await _watch(id);
    BandHost.onWearableStored = null;
    final truth = SyntheticDay(DateTime(2026, 9, 20));
    await _sync(id, {
      ...SyntheticDay.garminDays([truth]),
      // 14:00 to 14:30 deep, the night's date.
      10: (kGarminFitSleep, _sec(DateTime(2026, 9, 20, 14, 30)),
          _sleepFile([(DateTime(2026, 9, 20, 14), 3)],
              DateTime(2026, 9, 20, 14, 30))),
    });
    await DerivationEngine().runDays(_profile, {'2026-09-20'}, force: true);
    final cells = (await dayCells('2026-09-20'))!;
    expect(cells['sleep_stages']!['value'], truth.deepMin);
    // The day timeline lists the night's deep minutes once, as the cell.
    final deep = [
      for (final r in await timelineObservations(
          await LocalDb.observationsForDay('2026-09-20'),
          date: '2026-09-20'))
        if (r['device_id'] == id && r['vendor_key'] == 'sleep_deep_min')
          r['value'],
    ];
    expect(deep, [truth.deepMin]);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test("a second watch's stage rows on the timeline are its own files', "
      "not the active watch's night", () async {
    // Runs after the nap case: garmin-nap is active and 2026-09-20 is its.
    const id = 'garmin-nap-other';
    await LocalDb.upsertDevice(
        id: id, adapterId: 'garmin', remoteId: 'AA:BB:CC:00:00:0A', label: id);
    await _sync(id, {
      1: (kGarminFitSleep, _sec(DateTime(2026, 9, 20, 14, 30)),
          _sleepFile([(DateTime(2026, 9, 20, 14), 3)],
              DateTime(2026, 9, 20, 14, 30))),
      2: (kGarminFitSleep, _sec(DateTime(2026, 9, 20, 16, 20)),
          _sleepFile([(DateTime(2026, 9, 20, 16), 3)],
              DateTime(2026, 9, 20, 16, 20))),
    });
    final deep = [
      for (final r in await timelineObservations(
          await LocalDb.observationsForDay('2026-09-20'),
          date: '2026-09-20'))
        if (r['device_id'] == id && r['vendor_key'] == 'sleep_deep_min')
          r['value'],
    ];
    expect(deep, [30, 20]);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test("on a day the band derived, the watch's stage rows are its files', "
      'not their sum', () async {
    const id = 'garmin-nap';
    const day = '2026-09-21';
    await LocalDb.putDayResult(
        dayId: day,
        algoVersion: 1,
        payloadJson: jsonEncode({'device_family': 'gen4'}),
        windowJson: '{}');
    await _sync(id, {
      11: (kGarminFitSleep, _sec(DateTime(2026, 9, 21, 14, 30)),
          _sleepFile([(DateTime(2026, 9, 21, 14), 3)],
              DateTime(2026, 9, 21, 14, 30))),
      12: (kGarminFitSleep, _sec(DateTime(2026, 9, 21, 16, 20)),
          _sleepFile([(DateTime(2026, 9, 21, 16), 3)],
              DateTime(2026, 9, 21, 16, 20))),
    });
    expect(await dayCells(day), isNull);
    final deep = [
      for (final r in await timelineObservations(
          await LocalDb.observationsForDay(day),
          date: day))
        if (r['device_id'] == id && r['vendor_key'] == 'sleep_deep_min')
          r['value'],
    ];
    expect(deep, [30, 20]);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test("a vendor row on the day timeline reads as words, to one decimal",
      () {
    expect(observationTitle('respiration_avg'), 'Respiration avg');
    expect(observationTitle('BioCharge'), 'BioCharge');
    expect(observationValue(14.333333333333334), '14.3');
    expect(observationValue(96.0), '96');
  });

  test("a value off a strap's beats names the strap", () {
    final l = lookupAppLocalizations(const Locale('en'));
    expect(sourceLine(l, MetricClass.ours, 'rr_strap', 'Garmin watch'),
        contains('strap'));
  });

  test('a watch that answered but kept a file back is unfinished, not '
      'unreachable', () async {
    const id = 'garmin-unfinished';
    await _watch(id);
    final at = DateTime(2026, 10, 4, 8);
    final files = {1: (32, _sec(at), _monitorFile(at, 96, 14))};
    await GarminLink.instance.ingestForTest(
        id, GarminWatchScript(files, notReady: {1: 999}).reply,
        nowSeconds: () => _sec(DateTime(2026, 10, 4, 22, 30)));
    expect(GarminLink.instance.lastSyncUnfinished, isTrue);

    await _sync(id, files);
    expect(GarminLink.instance.lastSyncUnfinished, isFalse);

    // Never answered at all: that one is unreachable.
    await GarminLink.instance.ingestForTest(id, (_) => const [],
        nowSeconds: () => _sec(DateTime(2026, 10, 4, 22, 30)));
    expect(GarminLink.instance.lastSyncUnfinished, isFalse);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a failed Garmin sync does not call the watch a ring', () {
    final src = File('lib/ui2/profile/devices.dart').readAsStringSync();
    final body = src.substring(src.indexOf('Future<void> _syncGarminWatch'));
    final fn = body.substring(0, body.indexOf(';\n'));
    expect(fn, contains('_watchFail(l)'));
    expect(fn, contains('lastSyncUnfinished'));
    final w = src.substring(src.indexOf('String _watchFail'));
    expect(w.substring(0, w.indexOf(';\n')),
        isNot(contains('devicesCouldNotReachRing')));
  });

  testWidgets("the watch's page on a day the band derived says so, not blank",
      (t) async {
    const id = 'garmin-band-day';
    await t.runAsync(() async {
      await _watch(id);
      await LocalDb.putDayResult(
          dayId: todayLabel(),
          algoVersion: 1,
          payloadJson: jsonEncode({'device_family': 'gen4'}),
          windowJson: '{}');
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const WearableDayScreen(deviceId: id, adapterId: 'garmin'),
      ));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await t.pump();
    final l = lookupAppLocalizations(const Locale('en'));
    // The band's day never becomes the watch's: not "yet".
    expect(find.text(l.wearableBandDayTitle), findsOneWidget);
    expect(find.text(l.wearableNoDayTitle), findsNothing);
  });

  group('a download the watch did not finish', () {
    Map<int, (int, int, Uint8List)> files() => {
          1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 12)),
              _monitorFile(DateTime(2026, 10, 4, 12), 96, 14.5)),
        };

    test('a full session ends cleanly', () async {
      expect(await _adapterOutcome(GarminWatchScript(files())), isNull);
    });

    test('a watch that drops part-way ends the session on an error, so the '
        'sync is not reported as done', () async {
      expect(
          await _adapterOutcome(GarminWatchScript(files()),
              dropAfterWrites: 4),
          isA<StateError>());
    });

    test('an empty file is read, not refused, so the sync still finishes',
        () async {
      final script = GarminWatchScript(
          {...files(), 2: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 13)), Uint8List(0))});
      expect(await _adapterOutcome(script), isNull);
      expect(script.downloaded, contains(2));
    });

    test('a decoded file is not banked raw, whole or in chunks', () async {
      final events = <BandEvent>[];
      expect(await _adapterOutcome(GarminWatchScript(files()), events: events),
          isNull);
      final raw = [
        for (final e in events)
          if (e is SampleBatch) ...?e.raw,
      ];
      final file = files()[1]!.$3;
      expect(raw.where((r) => r.length >= file.length), isEmpty);
      expect(
          raw.where((r) {
            final f = garminParseGfdiFrame(r);
            return f != null &&
                garminMessageType(f.type) == kGarminMsgFileTransferData;
          }),
          isEmpty);
    });
  });

  test('a stray and a malformed chunk are answered without breaking the '
      'download that follows', () async {
    final script = _StrayChunkWatch({
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 9)),
          _monitorFile(DateTime(2026, 10, 4, 9), 95, 15)),
    });
    final events = <BandEvent>[];
    expect(await _adapterOutcome(script, events: events), isNull);
    expect(script.ackStatuses.where((s) => s != kGarminTransferOk),
        [kGarminTransferOffsetMismatch, kGarminTransferOffsetMismatch]);
    // junk arrives before any bytes are taken, so it asks for offset 0
    expect(script.offsets.take(2), [0, 0]);
    expect(script.downloaded, contains(1));
    expect(events.whereType<SampleBatch>(), isNotEmpty);
  });

  test('a watch that keeps resending junk is cut off after 3', () async {
    final script = _StrayChunkWatch({
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 9)),
          _monitorFile(DateTime(2026, 10, 4, 9), 95, 15)),
      2: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 10)),
          _monitorFile(DateTime(2026, 10, 4, 10), 96, 15)),
    }, midCount: 3, midSkip: 1);
    final events = <BandEvent>[];
    await _adapterOutcome(script, events: events);
    expect(script.ackStatuses, contains(kGarminTransferAbort));
    // the session moves on to the next file after the abort
    expect(script.downloaded, contains(2));
    // the aborted file is never marked read
    final readNotes = [
      for (final e in events)
        if (e is BandNote && e.key == 'garmin_fit_files')
          garminDecodeReadFiles(e.value as String?),
    ];
    expect(readNotes.any((m) => m.containsKey(1)), isFalse);
  });

  test('junk after the last file cannot undo a finished sync', () async {
    final script = _StrayChunkWatch({
      1: (kGarminFitMonitor, _sec(DateTime(2026, 10, 4, 9)),
          _monitorFile(DateTime(2026, 10, 4, 9), 95, 15)),
    }, lateCount: 3);
    expect(await _adapterOutcome(script), isNull);
    // all three answered as strays; none reached the 3-strike abort
    expect(script.ackStatuses, isNot(contains(kGarminTransferAbort)));
  });
}
