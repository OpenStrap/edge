// The Polar Loop session through [ReplayBandLink] against a scripted fake
// device: first-time use, the clock, the day files, the 24/7 samples.
//
// NOTHING HERE HAS MET HARDWARE. The fake answers from the documented file
// layout; it proves the adapter drives the protocol and reads what it is
// given, not that a real Loop behaves like the fake.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/band_identity.dart';
import 'package:openstrap_edge/ble/polar_loop_link.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as pth;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/ble/adapters/adapter.dart';
import 'package:openstrap_edge/ble/adapters/polar_loop.dart';
import 'package:openstrap_edge/ble/adapters/signals.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';

// ── a small protobuf encoder for the fixtures ───────────────────────────────

List<int> _varint(int v) {
  final out = <int>[];
  while ((v & ~0x7F) != 0) {
    out.add((v & 0x7F) | 0x80);
    v >>>= 7;
  }
  out.add(v);
  return out;
}

List<int> _v(int f, int v) => [..._varint(f << 3), ..._varint(v)];
List<int> _m(int f, List<int> b) =>
    [..._varint((f << 3) | 2), ..._varint(b.length), ...b];
List<int> _packed(int f, List<int> vs) =>
    _m(f, [for (final v in vs) ..._varint(v)]);
List<int> _date(int y, int m, int d) => [..._v(1, y), ..._v(2, m), ..._v(3, d)];
List<int> _time(int h, int mi, int s) =>
    [..._v(1, h), ..._v(2, mi), ..._v(3, s)];
List<int> _local(int y, int mo, int d, int h, int mi, int s, int tz) => [
      ..._m(1, _date(y, mo, d)),
      ..._m(2, _time(h, mi, s)),
      ..._v(3, 0),
      ..._v(4, tz),
    ];

List<int> _dirEntry(String name) =>
    _m(1, [..._m(1, name.codeUnits), ..._v(2, name.endsWith('/') ? 0 : 100)]);
List<int> _dir(List<String> names) =>
    [for (final n in names) ..._dirEntry(n)];

// ── the fake device ─────────────────────────────────────────────────────────

class FakeLoop {
  FakeLoop(this.link, {Map<String, List<int>>? files})
      : files = files ?? <String, List<int>>{} {
    link.onWrite = _onWrite;
  }

  final ReplayBandLink link;
  final Map<String, List<int>> files;

  /// Every PUT the host made, in order.
  final List<(String, List<int>)> puts = [];

  /// Every query id, with params.
  final List<(int, List<int>)> queries = [];

  /// Every host notification id.
  final List<int> notifications = [];

  /// Paths asked for, in order.
  final List<String> gets = [];

  /// A path whose reply breaks sequence halfway.
  final Set<String> breakOn = {};

  /// A path the device refuses with this error code (not "no such file").
  final Map<String, int> refuse = {};

  final List<int> _acc = [];

  /// Paths the host deleted, in order.
  final List<String> removed = [];

  /// Runs before a delete is honoured.
  Future<void> Function(String path)? onRemove;

  /// Recording types running on the device, and every start it was sent.
  final Set<int> recording = {};
  final List<List<int>> starts = [];

  void _onPmd(List<int> v) {
    var params = <int>[];
    switch (v[0]) {
      case 5:
        params = [for (final t in recording) 0x80 | t];
      case 3:
        recording.remove(v[1]);
      case 1:
        // Rates 1, 10 and 50 Hz, 16 bit, 8 g, 3 channels.
        params = [0, 3, 1, 0, 10, 0, 50, 0, 1, 1, 16, 0, 2, 1, 8, 0, 4, 1, 3];
      case 2:
        starts.add(v);
        recording.add(v[1] & 0x3F);
    }
    final reply = [0xF0, v[0], v.length > 1 ? v[1] : 0, 0, 0, ...params];
    scheduleMicrotask(
        () => link.feed(kPolarPmdControlChar, reply, atSec: 1800000000));
  }

  void _onWrite(String uuid, List<int> value) {
    if (uuid == kPolarPmdControlChar) return _onPmd(value);
    if (uuid == kPolarPftpHostChar) {
      // A notification: one id byte after the packet header.
      notifications.add(value[1]);
      return;
    }
    if (uuid != kPolarPftpRequestChar) return;
    if (value.length == 3 && value.every((b) => b == 0)) return; // cancel
    _acc.addAll(value.sublist(1));
    final status = (value[0] >> 1) & 3;
    if (status != kPftpStatusLast) return; // more packets to come
    final msg = List<int>.of(_acc);
    _acc.clear();
    // Answered on a later turn, like a radio would.
    scheduleMicrotask(() => _answer(msg));
  }

  void _answer(List<int> msg) {
    if (msg.length >= 2 && msg[1] & 0x80 != 0) {
      queries.add((msg[0] | ((msg[1] & 0x7F) << 8), msg.sublist(2)));
      _send([0, 0, 0]); // empty success
      return;
    }
    final len = msg[0] | ((msg[1] & 0x7F) << 8);
    final op = pbFields(msg.sublist(2, 2 + len))!;
    final cmd = op.firstWhere((f) => f.field == 1).value;
    final path = op.firstWhere((f) => f.field == 2).string;
    if (cmd == kPftpCmdPut) {
      puts.add((path, msg.sublist(2 + len)));
      files[path] = msg.sublist(2 + len);
      _send([0, 0, 0]);
      return;
    }
    if (cmd == kPftpCmdRemove) {
      Future<void> go() async {
        await onRemove?.call(path);
        removed.add(path);
        files.remove(path);
        _send([0, 0, 0]);
      }

      unawaited(go());
      return;
    }
    gets.add(path);
    if (refuse.containsKey(path)) {
      _send([0, refuse[path]!, 0]);
      return;
    }
    final body = files[path];
    if (body == null) {
      _send([0, kPftpErrNoSuchFile, 0]);
      return;
    }
    final frames = pftpFrames(Uint8List.fromList(body), 20);
    for (var i = 0; i < frames.length; i++) {
      if (breakOn.contains(path) && i == 1) continue; // lose a packet
      link.feed(kPolarPftpRequestChar, frames[i], atSec: 1800000000);
    }
  }

  void _send(List<int> packet) =>
      link.feed(kPolarPftpRequestChar, packet, atSec: 1800000000);
}

// ── a recording on the device ───────────────────────────────────────────────

List<int> _le(int v, int n) => [for (var i = 0; i < n; i++) (v >> (8 * i)) & 0xFF];

/// Nanoseconds since 2000 of a Unix second.
int _ns(int sec) => (sec - 946684800) * 1000000000;

/// One recording file started at Unix second [start] on the device's own clock.
List<int> _rec(int type, int start, List<(int ns, List<int> data, int frameType)> frames,
    {List<int> settings = const []}) {
  final at = DateTime.fromMillisecondsSinceEpoch(start * 1000, isUtc: true);
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp = '${at.year}-${two(at.month)}-${two(at.day)} '
      '${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
  final out = <int>[
    0, ..._le(0x3D7C4C2B, 4), ..._le(1, 4), ..._le(0, 4), ..._le(0, 4), //
    ...stamp.codeUnits, 0,
    settings.length, ...settings, 0,
  ];
  for (final (ns, data, ft) in frames) {
    final f = [type, ..._le(ns, 8), ft, ...data];
    out.addAll([..._le(f.length, 2), ...f]);
  }
  return out;
}

List<int> _ppi(int hr, int ms, {int flags = 0x06}) =>
    [hr, ..._le(ms, 2), ..._le(5, 2), flags];

// ── fixtures ────────────────────────────────────────────────────────────────

const int _tz = 330; // +05:30

final List<int> _userIdDone = pftpUserIdentifier(DateTime.utc(2026, 11, 1));

List<int> _sleepFile() => [
      ..._m(1, _local(2026, 12, 4, 23, 0, 0, _tz)),
      ..._m(2, _local(2026, 12, 5, 6, 30, 0, _tz)),
      ..._v(4, 480),
      ..._m(5, [..._v(1, 0), ..._v(2, -5)]), // light
      ..._m(5, [..._v(1, 3600), ..._v(2, -6)]), // deep
      ..._m(5, [..._v(1, 7200), ..._v(2, -3)]), // rem
      ..._m(5, [..._v(1, 10800), ..._v(2, -2)]), // wake
      ..._m(5, [..._v(1, 11400), ..._v(2, -5)]), // light to the end
    ];

List<int> _summaryFile() => [
      ..._m(1, _date(2026, 12, 5)),
      ..._v(2, 8421),
      ..._v(3, 310),
      ..._v(5, 1650),
    ];

List<int> _rechargeFile() => [
      ..._v(4, 4),
      ..._v(9, 55),
      ..._m(20, _date(2026, 12, 5)),
    ];

List<int> _autosFile() => [
      ..._m(1, _date(2026, 12, 5)),
      // a low-activity run: summarised by its mean at the start (10:00:00)
      ..._m(2, [..._v(1, 2), ..._m(2, _time(10, 0, 0)), ..._packed(3, [60, 62, 64])]),
      // a high-activity run: one a second; the 0 and the 300 are not readings
      ..._m(2, [
        ..._v(1, 1),
        ..._m(2, _time(18, 0, 0)),
        ..._packed(3, [120, 0, 125, 300, 130]),
      ]),
    ];

Map<String, List<int>> _fullDevice() => {
      kPftpUserIdPath: _userIdDone,
      kPolarUserRoot: _dir(['20261204/', '20261205/', 'S/', 'AUTOS/']),
      polarSummaryPath('20261205'): _summaryFile(),
      polarRechargePath('20261205'): _rechargeFile(),
      polarSleepPath('20261205'): _sleepFile(),
      kPolarAutosDir: _dir(['AUTOS000.BPB', 'AUTOS001.BPB']),
      '${kPolarAutosDir}AUTOS001.BPB': _autosFile(),
    };

PolarLoopAdapter _adapter({
  PolarLoopProfile? profile,
  String? cursorDay,
  Duration timeout = const Duration(seconds: 2),
}) =>
    PolarLoopAdapter(
      nowSeconds: () =>
          DateTime.utc(2026, 12, 5, 4, 0).millisecondsSinceEpoch ~/ 1000,
      tzOffsetMinutes: _tz,
      profile: profile,
      cursorDay: cursorDay,
      packetTimeout: timeout,
      retryDelay: const Duration(milliseconds: 5),
    );

Future<(List<BandEvent>, FakeLoop, ReplayBandLink)> _drive(
  PolarLoopAdapter adapter,
  Map<String, List<int>> files, {
  Set<String> breakOn = const {},
  Map<String, int> refuse = const {},
}) async {
  final link = ReplayBandLink();
  final dev = FakeLoop(link, files: files)
    ..breakOn.addAll(breakOn)
    ..refuse.addAll(refuse);
  final events = <BandEvent>[];
  await adapter.run(link).forEach(events.add);
  return (events, dev, link);
}

int _epoch(int y, int mo, int d, int h, int mi) =>
    DateTime.utc(y, mo, d, h, mi).millisecondsSinceEpoch ~/ 1000 - _tz * 60;

void main() {
  test('registry: the Loop is found by name and the sensor entry leaves it',
      () {
    expect(kPolarLoop.nameMatcher!('polar loop 1a2b3c'), isTrue);
    expect(kPolarLoop.nameMatcher!('polar 360 1a2b3c'), isTrue);
    expect(kPolarLoop.nameMatcher!('polar verity sense 1'), isFalse);
    expect(kPolarPmd.nameMatcher!('polar loop 1a2b3c'), isFalse);
    expect(kPolarPmd.nameMatcher!('polar 360 1a2b3c'), isFalse);
    expect(kPolarPmd.nameMatcher!('polar verity sense 1'), isTrue);
    expect(kPolarLoop.requiredCharacteristics, [
      kPolarPftpRequestChar,
      kPolarPftpDeviceChar,
      kPolarPftpHostChar,
    ]);
    expect(kBandRegistry.indexOf(kPolarLoop),
        lessThan(kBandRegistry.indexOf(kPolarPmd)));
    expect(kAdapterSignals['polar_loop'], kPolarLoopSignals);
  });

  test('FEEE alone is a Polar sensor too: it does not make a Loop', () {
    expect(bandIdentityOf(advertisedServiceUuids: [kPolarPftpService], name: null),
        isNull);
    expect(
        bandIdentityOf(
            advertisedServiceUuids: [kPolarPftpService], name: 'Polar Sense 1A2B'),
        isNull);
    expect(bandIdentityFromGatt([kPolarPftpService]), isNull);
    expect(
        bandIdentityOf(advertisedServiceUuids: const [], name: 'Polar Loop 1A2B')
            ?.entry,
        kPolarLoop);
  });

  test('the bond-trigger value is the first packet of a GET for /', () {
    final first = pftpFrames(pftpGetRequest('/'), 20).first;
    expect(kPolarLoop.bondTriggerValue, first);
    // the Pebble value is untouched
    expect(kPebble.bondTriggerValue, kPebblePairingTriggerValue);
  });

  test('a finished first-time use is not written again; the session reads '
      'the days and the 24/7 file and moves the cursor', () async {
    final (events, dev, link) = await _drive(_adapter(), _fullDevice());

    // no writes of files
    expect(dev.puts, isEmpty);
    // the clock was set, system then local, after the sync request
    expect(dev.queries.map((q) => q.$1),
        [kPftpQueryRequestSynchronization, kPftpQuerySetSystemTime,
         kPftpQuerySetLocalTime]);
    // local time params: the phone's local wall clock and offset
    final loc = pbFields(dev.queries[2].$2)!;
    expect(loc.firstWhere((f) => f.field == 3).int32, _tz);
    // the sync was announced and closed, in order
    expect(dev.notifications, [
      kPftpNotifInitializeSession,
      kPftpNotifStartSync,
      kPftpNotifStopSync,
      kPftpNotifTerminateSession,
    ]);

    expect(events.whereType<BandNote>().map((n) => n.key),
        [kPolarLoopHeardNote]);

    // steps: a daily observation under OUR key, others under the vendor's
    final rows = [for (final e in events.whereType<VendorScalars>()) ...e.rows];
    final steps = rows.firstWhere((o) => o.key == 'steps');
    expect(steps.value, 8421);
    expect(steps.attribution, kPolarLoopAttribution);
    expect(rows.firstWhere((o) => o.vendorKey == 'bmr_kcal').value, 1650);
    expect(rows.firstWhere((o) => o.vendorKey == 'nightly_rmssd_ms').value, 55);
    expect(rows.firstWhere((o) => o.vendorKey == 'sleep_in_bed_min').value, 450);
    expect(rows.firstWhere((o) => o.vendorKey == 'sleep_deep_min').value, 60);
    // nothing the device computed is under one of OUR keys but steps
    expect(rows.where((o) => o.key != null).map((o) => o.key), ['steps']);

    // the hypnogram: the device's own phases, whole nights
    final hyp = events.whereType<VendorHypnogram>().single;
    expect(hyp.source, 'polar_loop');
    expect(hyp.wholeNights, isTrue);
    final t0 = _epoch(2026, 12, 4, 23, 0);
    expect([for (final e in hyp.epochs) (e.startSec - t0, e.endSec - t0, e.stage)],
        [
      (0, 3600, 'light'),
      (3600, 7200, 'deep'),
      (7200, 10800, 'rem'),
      (10800, 11400, 'wake'),
      (11400, 27000, 'light'),
    ]);

    // heart rate: the low run is its mean at the run start
    final hr = [for (final b in events.whereType<SampleBatch>()) ...b.samples];
    final low = hr.firstWhere((s) => s.vendor['trigger'] == 'timed' ||
        s.vendor['trigger'] == 'lowActivity');
    expect(low.hr, 62);
    expect(low.tsEpoch, _epoch(2026, 12, 5, 10, 0));
    // a high-activity run is one value per five minutes, the mean of its good
    // seconds (the two bad ones are left out, not counted as zero)
    final hi = hr.where((s) => s.vendor['trigger'] == 'high_activity').toList();
    expect(hi.map((s) => s.hr), [125]);
    expect(hi.single.tsEpoch, _epoch(2026, 12, 5, 18, 0));
    expect(hr.every((s) => s.anchor == TimeAnchor.measured), isTrue);

    // the cursors: the day before the newest read, and the newest 24/7 file
    final cursors = {
      for (final e in events.whereType<VendorScalars>()) ...e.cursors,
    };
    expect(cursors, {
      kPolarLoopCursor: '20261204',
      kPolarLoopAutosCursor: 'AUTOS001.BPB',
    });

    // nothing here is a trim: no checkpoint, ever
    expect(events.whereType<OffloadCheckpoint>(), isEmpty);
    expect(link.writes.isNotEmpty, isTrue);
  });

  test('a cursor skips the days before it', () async {
    final files = _fullDevice()
      ..[polarSummaryPath('20261204')] = [
        ..._m(1, _date(2026, 12, 4)),
        ..._v(2, 100),
      ];
    final (_, dev, _) =
        await _drive(_adapter(cursorDay: '20261205'), files);
    expect(dev.gets.where((g) => g.contains('20261204')), isEmpty);
    expect(dev.gets.where((g) => g.contains('20261205')), isNotEmpty);
  });

  test('first-time use writes the physical data, then the user id, then reads',
      () async {
    final files = _fullDevice()..remove(kPftpUserIdPath);
    final (events, dev, _) = await _drive(
        _adapter(
            profile: PolarLoopProfile(
          birthDate: DateTime(1990, 6, 15),
          sex: PftpSex.female,
          weightKg: 62,
          heightCm: 168,
        )),
        files);
    expect(dev.puts.map((p) => p.$1), [kPftpPhysDataPath, kPftpUserIdPath]);
    // the physical data is the real encoder's output
    final phys = pbFields(dev.puts[0].$2)!;
    expect(phys.map((f) => f.field), containsAll([1, 2, 3, 4, 100]));
    expect(pftpUserIdHasMaster(dev.puts[1].$2), isTrue);
    // and the session carried on to read the days
    expect(events.whereType<VendorScalars>(), isNotEmpty);
    expect(events.whereType<BandNote>().map((n) => n.key),
        [kPolarLoopHeardNote]);
  });

  test('a user-id file with no master id also means first-time use', () async {
    final files = _fullDevice()..[kPftpUserIdPath] = _userIdDone.sublist(11);
    final (_, dev, _) = await _drive(
        _adapter(
            profile: PolarLoopProfile(
                birthDate: DateTime(1990, 1, 1), sex: PftpSex.male)),
        files);
    expect(dev.puts.map((p) => p.$1), contains(kPftpPhysDataPath));
  });

  test('first-time use with no profile stops and says why; nothing written',
      () async {
    final files = _fullDevice()..remove(kPftpUserIdPath);
    final (events, dev, _) = await _drive(_adapter(), files);
    expect(dev.puts, isEmpty);
    expect(dev.gets.any((g) => g.startsWith('/U/0/2026')), isFalse);
    expect(events.whereType<BandNote>().map((n) => n.key),
        [kPolarLoopHeardNote, kPolarLoopNeedsProfileNote]);
    expect(events.whereType<VendorScalars>(), isEmpty);
    // the sync is still closed politely
    expect(dev.notifications.last, kPftpNotifTerminateSession);
  });

  test('missing day files are absent, not a failure; the cursor still moves',
      () async {
    final files = {
      kPftpUserIdPath: _userIdDone,
      kPolarUserRoot: _dir(['20261205/']),
    };
    final (events, _, _) = await _drive(_adapter(), files);
    expect(events.whereType<BandNote>().map((n) => n.key),
        [kPolarLoopHeardNote]);
    expect(events.whereType<VendorScalars>().single.cursors,
        {kPolarLoopCursor: '20261204'});
  });

  test('a night that is not plausible is dropped, not guessed at', () async {
    final files = _fullDevice()
      ..[polarSleepPath('20261205')] = [
        ..._m(1, _local(2026, 12, 5, 6, 0, 0, _tz)),
        ..._m(2, _local(2026, 12, 5, 6, 5, 0, _tz)), // five minutes
      ];
    final (events, _, _) = await _drive(_adapter(), files);
    expect(events.whereType<VendorHypnogram>(), isEmpty);
    final rows = [for (final e in events.whereType<VendorScalars>()) ...e.rows];
    expect(rows.where((o) => (o.vendorKey ?? '').startsWith('sleep_')), isEmpty);
  });

  test('a file that cannot be decoded is banked raw, not dropped', () async {
    final files = _fullDevice()..[polarSummaryPath('20261205')] = [0xFF, 0xFF];
    final (events, _, link) = await _drive(_adapter(), files);
    final raw = events
        .whereType<SampleBatch>()
        .where((b) => b.samples.isEmpty && b.raw != null);
    expect(raw.single.raw!.single, [0xFF, 0xFF]);
    // the log names the file's shape, never its bytes: it ships in every report
    final line = link.logs.firstWhere((l) => l.contains('summary undecodable'));
    expect(line, contains('2 bytes'));
    expect(line.toLowerCase(), isNot(contains('ffff')));
  });

  test('a device that never answers ends the session; cursor does not move',
      () async {
    final link = ReplayBandLink();
    final events = <BandEvent>[];
    await _adapter(timeout: const Duration(milliseconds: 30))
        .run(link)
        .forEach(events.add);
    expect(events.whereType<BandNote>().map((n) => n.key),
        [kPolarLoopSessionFailedNote]);
    expect(events.whereType<VendorScalars>(), isEmpty);
  });

  test('a stream that loses a packet ends the session, cancels it, and the '
      'cursor does not move', () async {
    final big = List<int>.generate(200, (i) => i & 0x7F);
    final files = _fullDevice()
      ..[polarSummaryPath('20261205')] = [
        ..._m(1, _date(2026, 12, 5)),
        ..._m(15, big), // unknown field, long enough to span packets
      ];
    final (events, _, link) = await _drive(
        _adapter(timeout: const Duration(milliseconds: 100)), files,
        breakOn: {polarSummaryPath('20261205')});
    expect(events.whereType<BandNote>().map((n) => n.key),
        contains(kPolarLoopSessionFailedNote));
    expect(events.any((e) => e is VendorScalars && e.cursors.isNotEmpty),
        isFalse);
    // the abandoned stream was cancelled with the three-zero packet
    expect(link.writes.any((w) => w.$1 == kPolarPftpRequestChar &&
        w.$2.length == 3 && w.$2.every((b) => b == 0)), isTrue);
  });

  test('declared signals appear in what a session emits', () async {
    final (events, _, _) = await _drive(_adapter(), _fullDevice());
    final hasHr = events
        .whereType<SampleBatch>()
        .any((b) => b.samples.any((s) => s.hr != null));
    final hasSteps = events
        .whereType<VendorScalars>()
        .any((e) => e.rows.any((o) => o.key == 'steps'));
    final hasStages = events.whereType<VendorHypnogram>().isNotEmpty;
    expect(hasHr, isTrue);
    expect(hasSteps, isTrue);
    expect(hasStages, isTrue);
    expect(kPolarLoopSignals.keys, containsAll([
      InputSignal.hrSparse,
      InputSignal.steps,
      InputSignal.deviceStages,
    ]));
  });

  test('a file refused for another reason holds the cursor; absent does not',
      () async {
    final files = _fullDevice()
      ..[kPolarUserRoot] = _dir(['20261203/', '20261204/', '20261205/']);
    files[polarSummaryPath('20261203')] = _summaryFile();
    files[polarSummaryPath('20261204')] = _summaryFile();
    final (events, _, _) = await _drive(_adapter(), files,
        refuse: {polarSummaryPath('20261205'): 7});
    // 0203 and 0204 were read in full; 0205 was refused, so it is retried
    final cursors = {
      for (final e in events.whereType<VendorScalars>()) ...e.cursors,
    };
    expect(cursors[kPolarLoopCursor], '20261203');
    expect(events.whereType<BandNote>().map((n) => n.key).last,
        kPolarLoopSessionFailedNote);
  });

  test('the log says what was asked, how it ended, and how the session closed',
      () async {
    final (_, _, link) = await _drive(_adapter(), _fullDevice());
    final log = link.logs.join('\n');
    expect(log, contains('session start; cursor=none'));
    expect(log, contains('GET /U/0/USERID.BPB: ok'));
    expect(log, contains('first-time use needed: false'));
    expect(log, contains('day folders'));
    expect(log, contains('20261205 sleep decoded'));
    expect(log, contains('AUTOS001.BPB day 20261205'));
    expect(log, contains('session end; heard=true failed=false held=false'));
    expect(log, contains('hrSamples='));
  });

  test('a refused file and a silent device both leave a reason in the log',
      () async {
    final (_, _, a) = await _drive(_adapter(), _fullDevice(),
        refuse: {polarSleepPath('20261205'): 9});
    expect(a.logs.join('\n'), contains('refused, code 9'));
    expect(a.logs.join('\n'), contains('holding at 20261205'));
    final silent = ReplayBandLink(); // nothing answers
    await _adapter(timeout: const Duration(milliseconds: 50))
        .run(silent)
        .drain<void>();
    expect(silent.logs.join('\n'), contains('no answer after 0 packet(s)'));
  });

  test('a refused 24/7 directory is a failure, not an empty one', () async {
    final (events, _, _) = await _drive(_adapter(), _fullDevice(),
        refuse: {kPolarAutosDir: 7});
    expect(events.whereType<BandNote>().map((n) => n.key).last,
        kPolarLoopSessionFailedNote);
    // the days read before it still moved their cursor
    expect(
        {for (final e in events.whereType<VendorScalars>()) ...e.cursors},
        {kPolarLoopCursor: '20261204'});
  });

  test('a backlog is read oldest first, a window a session', () async {
    final names = [for (var d = 1; d <= 20; d++) '202611${d.toString().padLeft(2, '0')}/'];
    final files = {
      kPftpUserIdPath: _userIdDone,
      kPolarUserRoot: _dir(names),
    };
    final (events, dev, _) = await _drive(_adapter(), files);
    final days = [
      for (final g in dev.gets)
        if (g.endsWith('DSUM.BPB')) g.substring(5, 13),
    ];
    expect(days.first, '20261101');
    expect(days.last, '20261114'); // maxDays = 14, none skipped
    expect(days, hasLength(14));
    expect(
        events
            .whereType<VendorScalars>()
            .expand((e) => e.cursors.values)
            .single,
        '20261113');
  });

  test('24/7 files already read are not fetched again, older ones come first',
      () async {
    final files = _fullDevice()
      ..[kPolarAutosDir] = _dir(
          ['AUTOS000.BPB', 'AUTOS001.BPB', 'AUTOS002.BPB', 'AUTOS003.BPB'])
      ..['${kPolarAutosDir}AUTOS002.BPB'] = _autosFile()
      ..['${kPolarAutosDir}AUTOS003.BPB'] = _autosFile();
    final adapter = PolarLoopAdapter(
      nowSeconds: () =>
          DateTime.utc(2026, 12, 5, 4, 0).millisecondsSinceEpoch ~/ 1000,
      tzOffsetMinutes: _tz,
      autosCursor: 'AUTOS001.BPB',
      maxAutoFiles: 2,
      packetTimeout: const Duration(seconds: 2),
      retryDelay: const Duration(milliseconds: 5),
    );
    final (events, dev, _) = await _drive(adapter, files);
    final autos = [for (final g in dev.gets) if (g.contains('AUTOS0')) g];
    expect(autos.map((g) => g.split('/').last),
        ['AUTOS001.BPB', 'AUTOS002.BPB']);
    expect(
        {for (final e in events.whereType<VendorScalars>()) ...e.cursors}[
            kPolarLoopAutosCursor],
        'AUTOS002.BPB');
  });

  test('a record made under another offset keeps that offset', () async {
    final adapter = PolarLoopAdapter(
      nowSeconds: () =>
          DateTime.utc(2026, 12, 5, 4, 0).millisecondsSinceEpoch ~/ 1000,
      tzOffsetMinutes: _tz,
      tzOffsetAt: (w) => w.month == 12 ? 60 : 120,
      packetTimeout: const Duration(seconds: 2),
      retryDelay: const Duration(milliseconds: 5),
    );
    final (events, _, _) = await _drive(adapter, _fullDevice());
    final hr = [for (final b in events.whereType<SampleBatch>()) ...b.samples];
    final low = hr.firstWhere((s) => s.vendor['trigger'] == 'timed' ||
        s.vendor['trigger'] == 'lowActivity');
    // 10:00 local at +01:00, not at the phone's +05:30
    expect(low.tsEpoch, DateTime.utc(2026, 12, 5, 9, 0).millisecondsSinceEpoch ~/ 1000);
  });

  group('banked through the real host and sqlite', () {
    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await LocalDb.close();
      LocalDb.dbName = 'polar_loop_link_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(pth.join(dir, LocalDb.dbName));
      await LocalDb.upsertDevice(
          id: 'loop-test',
          adapterId: 'polar_loop',
          remoteId: 'AA:BB:CC:00:00:09',
          label: 'polar loop');
    });
    tearDownAll(() async => LocalDb.close());

    test('rows land under the device id, steps under our key, cursor saved',
        () async {
      await PolarLoopLink.instance.ingestForTest('loop-test',
          nowSeconds: () =>
              DateTime.utc(2026, 12, 5, 4, 0).millisecondsSinceEpoch ~/ 1000,
          adapter: _adapter(),
          script: (link) => FakeLoop(link, files: _fullDevice()));
      expect(PolarLoopLink.instance.lastSyncHeard, isTrue);
      final db = await LocalDb.instance;
      final obs = await db.query('observation',
          where: "device_id = 'loop-test' AND key = 'steps'");
      expect(obs.single['value'], 8421);
      expect(obs.single['attribution'], kPolarLoopAttribution);
      expect(
          (await db.query('vendor_sleep_epoch',
                  where: "device_id = 'loop-test'"))
              .length,
          5);
      expect(
          (await db.rawQuery("SELECT COUNT(*) c FROM decoded_onehz "
                  "WHERE device_id = 'loop-test'"))
              .first['c'] as int,
          greaterThan(0));
      expect(await LocalDb.getCursor('$kPolarLoopCursor:loop-test'),
          '20261204');
    });

    // The recording started 22:00:03 local by its own clock (the device keeps
    // local time), 2 s after we asked for it.
    const dir = '/U/0/20261204/R/220003/';
    final began = _epoch(2026, 12, 4, 22, 0) + 1;
    final own = began + 2 + _tz * 60; // the device's clock
    Map<String, List<int>> recorded() => {
          kPftpUserIdPath: _userIdDone,
          kPolarUserRoot: _dir(['20261204/']),
          '/U/0/20261204/R/': _dir(['220003/']),
          dir: _dir(['PPI0.REC', 'ACC0.REC', 'HR0.REC']),
          '${dir}HR0.REC': _rec(14, own, [
            (0, [60, 0, 61], 0),
          ]),
          '${dir}ACC0.REC': _rec(2, own, [
            (_ns(own + 1), [for (var i = 0; i < 10; i++) ...[..._le(0, 2), ..._le(500, 2), ..._le(1000, 2)]], 1),
          ], settings: [0, 1, 10, 0]),
          '${dir}PPI0.REC': _rec(3, own, [
            // The middle beat is marked invalid.
            (_ns(own + 2), [..._ppi(60, 1000), ..._ppi(60, 900, flags: 0x07), ..._ppi(61, 980)], 0),
          ]),
        };
    PolarLoopAdapter recorder({bool record = true, int? since}) =>
        PolarLoopAdapter(
          nowSeconds: () => _epoch(2026, 12, 5, 9, 30),
          tzOffsetMinutes: _tz,
          packetTimeout: const Duration(seconds: 2),
          retryDelay: const Duration(milliseconds: 5),
          record: record,
          recordingSince: since,
        );
    Future<List<Map<String, Object?>>> stored() async =>
        (await LocalDb.instance).query('decoded_onehz',
            where: "device_id = 'loop-test' AND rec_ts BETWEEN $began AND "
                '${began + 60}',
            orderBy: 'rec_ts');

    test('a recording is stored on our clock, then deleted, and the next one '
        'is running before the download', () async {
      late FakeLoop dev;
      final atDelete = <int>[];
      await PolarLoopLink.instance.ingestForTest('loop-test',
          nowSeconds: () => _epoch(2026, 12, 5, 9, 30),
          adapter: recorder(since: began),
          script: (link) {
            link.readValues[kPolarPmdControlChar] = [0x0F, 0x8C, 0x40];
            dev = FakeLoop(link, files: recorded())
              ..recording.addAll([2, 3, 14])
              ..onRemove = (_) async => atDelete.add((await stored()).length);
          });
      expect(PolarLoopLink.instance.lastSyncFailed, isFalse);
      expect([for (final s in dev.starts) s[1]], [0x8E, 0x82, 0x83, 0x87]);
      expect(dev.starts[1],
          [2, 0x82, 0, 1, 10, 0, 1, 1, 16, 0, 2, 1, 8, 0, 4, 1, 3]);
      expect(dev.recording, {2, 3, 7, 14});
      expect(dev.removed,
          ['${dir}HR0.REC', '${dir}ACC0.REC', '${dir}PPI0.REC', dir]);
      expect(atDelete.first, greaterThan(0), reason: 'stored before deleted');
      expect(await LocalDb.getCursor('$kPolarLoopRecCursor:loop-test'),
          '${_epoch(2026, 12, 5, 9, 30)}');

      final rows = {for (final r in await stored()) r['rec_ts']: r};
      expect(rows[began + 2]!['hr'], 60);
      expect(rows[began + 4]!['hr'], 61, reason: 'a zero second between them');
      expect(rows[began + 3]!['ay'], closeTo(0.5, 1e-9));
      expect(rows[began + 3]!['az'], closeTo(1.0, 1e-9));
      final beats = await (await LocalDb.instance).query('decoded_rr',
          where: "device_id = 'loop-test'", orderBy: 'beat_ts_ms');
      expect([for (final b in beats) (b['rr_ms'], b['beat_ts_ms'])], [
        (1000, (began + 4) * 1000 - 980 - 900),
        (980, (began + 4) * 1000),
      ]);
    });

    test('a recording whose clock is unknown stays on the device', () async {
      late FakeLoop dev;
      await PolarLoopLink.instance.ingestForTest('loop-test',
          adapter: recorder(since: began - 7200), script: (link) {
        link.readValues[kPolarPmdControlChar] = [0x0F, 0x8C, 0x40];
        dev = FakeLoop(link, files: recorded());
      });
      expect(dev.removed, isEmpty);
    });

    test('local-clock recordings are placed by the offset of their own start, '
        'not today\'s', () async {
      // Today +07:30; the newest recording ran at +05:30, the older at +06:30.
      const oldDir = '/U/0/20261130/R/220003/';
      final oldOwn = _epoch(2026, 11, 30, 22, 0) + 3 + _tz * 60;
      final files = recorded()
        ..[kPolarUserRoot] = _dir(['20261130/', '20261204/'])
        ..['/U/0/20261130/R/'] = _dir(['220003/'])
        ..[oldDir] = _dir(['HR0.REC'])
        ..['${oldDir}HR0.REC'] = _rec(14, oldOwn, [(0, [70, 71], 0)]);
      late FakeLoop dev;
      await PolarLoopLink.instance.ingestForTest('loop-test',
          nowSeconds: () => _epoch(2026, 12, 5, 9, 30),
          adapter: PolarLoopAdapter(
            nowSeconds: () => _epoch(2026, 12, 5, 9, 30),
            tzOffsetMinutes: _tz + 120,
            tzOffsetAt: (w) => w.month == 12 ? _tz : _tz + 60,
            packetTimeout: const Duration(seconds: 2),
            retryDelay: const Duration(milliseconds: 5),
            recordingSince: began,
          ), script: (link) {
        link.readValues[kPolarPmdControlChar] = [0x0F, 0x8C, 0x40];
        dev = FakeLoop(link, files: files);
      });
      expect(dev.removed, containsAll([dir, oldDir]));
      final rows = await (await LocalDb.instance).query('decoded_onehz',
          where: "device_id = 'loop-test' AND hr IN (60, 70)",
          orderBy: 'rec_ts');
      expect([for (final r in rows) (r['hr'], r['rec_ts'])],
          containsAll([(70, oldOwn - (_tz + 60) * 60), (60, began + 2)]));
    });

    test('recordings started before a flight are placed by the offset they were '
        'started under', () async {
      // Started at +05:30, first sync at +01:00. The older one was left behind.
      const oldDir = '/U/0/20261203/R/220003/';
      final oldBegan = began - 86400;
      final files = recorded()
        ..[kPolarUserRoot] = _dir(['20261203/', '20261204/'])
        ..['/U/0/20261203/R/'] = _dir(['220003/'])
        ..[oldDir] = _dir(['HR0.REC'])
        ..['${oldDir}HR0.REC'] = _rec(14, own - 86400, [(0, [75, 76], 0)]);
      final now = _epoch(2026, 12, 5, 9, 30);
      late FakeLoop dev;
      await PolarLoopLink.instance.ingestForTest('loop-test',
          nowSeconds: () => now,
          adapter: PolarLoopAdapter(
            nowSeconds: () => now,
            tzOffsetMinutes: 60,
            tzOffsetAt: (_) => 60,
            packetTimeout: const Duration(seconds: 2),
            retryDelay: const Duration(milliseconds: 5),
            record: true,
            recordingSince: began,
            recordingOffsets: '$oldBegan:$_tz $began:$_tz',
          ), script: (link) {
        link.readValues[kPolarPmdControlChar] = [0x0F, 0x8C, 0x40];
        dev = FakeLoop(link, files: files);
      });
      expect(dev.removed, containsAll([dir, oldDir]));
      final rows = await (await LocalDb.instance).query('decoded_onehz',
          where: "device_id = 'loop-test' AND hr = 75");
      expect(rows.single['rec_ts'], oldBegan + 2);
      expect((await stored()).first['rec_ts'], began + 2);
      expect(
          await LocalDb.getCursor('$kPolarLoopRecOffsetsCursor:loop-test'),
          '$oldBegan:$_tz $began:$_tz $now:60');
    });

    // One left behind, started at [old] and 2 s later by the device, which is
    // [clockMin] ahead of UTC. The newest began at [began].
    Future<List<Object?>> leftBehind(int old, int hr,
        {required int clockMin, required String offsets}) async {
      const oldDir = '/U/0/20261202/R/220003/';
      late FakeLoop dev;
      await PolarLoopLink.instance.ingestForTest('loop-test',
          nowSeconds: () => _epoch(2026, 12, 5, 9, 30),
          adapter: PolarLoopAdapter(
            nowSeconds: () => _epoch(2026, 12, 5, 9, 30),
            tzOffsetMinutes: clockMin,
            packetTimeout: const Duration(seconds: 2),
            retryDelay: const Duration(milliseconds: 5),
            record: true,
            recordingSince: began,
            recordingOffsets: offsets,
          ), script: (link) {
        link.readValues[kPolarPmdControlChar] = [0x0F, 0x8C, 0x40];
        dev = FakeLoop(link, files: {
          kPftpUserIdPath: _userIdDone,
          kPolarUserRoot: _dir(['20261202/', '20261204/']),
          '/U/0/20261204/R/': _dir(['220003/']),
          dir: _dir(['HR0.REC']),
          '${dir}HR0.REC':
              _rec(14, began + 2 + clockMin * 60, [(0, [60, 0, 61], 0)]),
          '/U/0/20261202/R/': _dir(['220003/']),
          oldDir: _dir(['HR0.REC']),
          '${oldDir}HR0.REC':
              _rec(14, old + 2 + clockMin * 60, [(0, [hr], 0)]),
        });
      });
      final rows = await (await LocalDb.instance).query('decoded_onehz',
          where: "device_id = 'loop-test' AND hr = $hr");
      expect(dev.removed, contains(dir));
      expect(dev.removed.contains(oldDir), rows.isNotEmpty);
      return [for (final r in rows) r['rec_ts']];
    }

    test('two noted starts that read the same: the closest one places it',
        () async {
      final old = began - 2 * 86400;
      // Started at +01:00; one at +05:30 four and a half hours before it reads
      // nearly the same.
      final at = await leftBehind(old, 77,
          clockMin: 60,
          offsets: '${old - 16200 - 200}:330 $old:60 $began:60');
      expect(at, [old + 2]);
      // Exactly the same: not guessed, and not deleted.
      final none = await leftBehind(old, 78,
          clockMin: 60, offsets: '${old - 16200}:330 $old:60 $began:60');
      expect(none, isEmpty);
    });

    test('a UTC device is not taken for a local one by an earlier noted start',
        () async {
      final old = began - 2 * 86400;
      // The newest began at offset 0, where both clocks fit.
      final at = await leftBehind(old, 79,
          clockMin: 0, offsets: '${old - 3600 - 200}:60 $old:60 $began:0');
      expect(at, [old + 2]);
      final none = await leftBehind(old, 80,
          clockMin: 0, offsets: '${old - 3600}:60 $old:60 $began:0');
      expect(none, isEmpty);
    });

    test('switched off mid-download, the rest is collected at the next sync; '
        'what did not read is kept as sent', () async {
      final files = recorded();
      // Its last frame is cut short.
      final hr = files['${dir}HR0.REC'] = [
        ..._rec(14, own, [(0, [60, 0, 61], 0)]), 90, 0, 14,
      ];
      late FakeLoop dev;
      Future<String?> go({String? breakOn}) async {
        await PolarLoopLink.instance.ingestForTest('loop-test',
            nowSeconds: () => _epoch(2026, 12, 5, 9, 30),
            adapter: recorder(record: false, since: began), script: (link) {
          link.readValues[kPolarPmdControlChar] = [0x0F, 0x8C, 0x40];
          dev = FakeLoop(link, files: files);
          if (breakOn != null) dev.breakOn.add(breakOn);
        });
        return LocalDb.getCursor('$kPolarLoopRecCursor:loop-test');
      }

      await LocalDb.setCursor('$kPolarLoopRecCursor:loop-test', '$began');
      expect(await go(breakOn: '${dir}ACC0.REC'), '$began');
      expect(dev.removed, ['${dir}HR0.REC']);
      final kept = await (await LocalDb.instance)
          .query(LocalDb.rawArchiveTable, columns: ['frame']);
      expect(kept.map((r) => r['frame']), contains(equals(hr)));
      files.remove('${dir}HR0.REC');
      expect(await go(), '');
      expect(dev.removed, contains('${dir}PPI0.REC'));
    });

    test('switched off, the last recording is collected and none started; '
        'never on, the controls are not touched', () async {
      late FakeLoop dev;
      Future<void> go(int? since) => PolarLoopLink.instance.ingestForTest(
              'loop-test',
              nowSeconds: () => _epoch(2026, 12, 5, 9, 30),
              adapter: recorder(record: false, since: since), script: (link) {
            link.readValues[kPolarPmdControlChar] = [0x0F, 0x8C, 0x40];
            dev = FakeLoop(link, files: recorded())..recording.add(14);
          });
      await go(began);
      expect(dev.starts, isEmpty);
      expect(dev.recording, isEmpty);
      expect(dev.removed, isNotEmpty);
      expect(await LocalDb.getCursor('$kPolarLoopRecCursor:loop-test'), '');
      await go(null);
      expect(dev.recording, {14});
      expect(dev.removed, isEmpty);
    });
  });
}
