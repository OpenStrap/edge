// A Polar Loop or Polar 360 as a [BandAdapter]: Polar's file-transfer protocol
// over BLE, reading the history the device keeps on its own file system.
//
// NOTHING HERE HAS MET HARDWARE. Nobody on this project owns a Loop (owner
// ruling R6). The registry entry stays EXPERIMENTAL and its wearable flag stays
// off by default; the codec under it (`protocol`'s `polar_pftp.dart`,
// `polar_data.dart`) is pinned by fixtures built from the field layout, not
// captured off a device.
//
// THE SESSION, in order:
//   1. Tell the device a sync is starting (a query and two notifications).
//   2. First-time use. A Loop does not track activity or sleep until it has the
//      wearer's physical data, so the adapter reads the user-id file: present
//      with a master id means done. If not, it writes the physical data from
//      the profile the host hands in. With no usable profile it stops here with
//      [kPolarLoopNeedsProfileNote] rather than guess a person's sex or age.
//   3. Set the device's clock, system and local, every session.
//   4. Read the day folders (steps, nightly recovery, sleep) from the cursor
//      forward, then the newest 24/7 heart-rate files.
//   5. With detailed recording on, collect what the device recorded for us
//      since the last sync and start it recording again (below).
//   6. Tell the device the sync is over.
//
// ONLY OUR OWN RECORDINGS ARE DELETED. The device's history stays: a re-read is
// harmless, the stores dedupe by timestamp. A recording is megabytes and its
// memory holds about three days of them, so each file is removed once the host
// has committed what it held ([OffloadCheckpoint]), never before.
//
// WHAT BECOMES WHAT:
//   24/7 heart rate  -> sparse samples (`decoded_onehz`, family `polar_loop`)
//   sleep            -> the device's own hypnogram ([VendorHypnogram]) plus
//                       stage-minute observations
//   steps            -> a daily `steps` observation
//   recovery, energy, distance -> vendor observations, labelled Polar's own
//   pulse-to-pulse intervals in the 24/7 files -> decoded by the protocol
//                       layer but NOT stored: durations with no per-beat clock.
//   our recordings   -> heart rate, mean acceleration and skin temperature a
//                       second, and beats at the time each one ended
//
// ASSUMPTIONS (docs/ASSUMPTIONS.md has the falsifiers):
//   * The files' wall clock is the phone's local time, because the adapter sets
//     it that way each session.
//   * A heart-rate run taken at high activity is one value a second; any other
//     run is summarised by its mean at the run's start.
//   * Higher-numbered 24/7 files are newer.
//   * A recording's clock is the phone's UTC or local time: which one is read
//     off the moment we started it, and one that is neither is left alone.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:openstrap_protocol/openstrap_protocol.dart';

import '../../compute/substrate.dart' show plausibleRrOrNull;
import '../../compute/vendor_sleep.dart' show VendorEpoch;
import '../../data/observation.dart';
import '_registry.dart';
import 'adapter.dart';
import 'inbox.dart';
import 'signals.dart';

/// Shown next to every value the device computed itself.
const String kPolarLoopAttribution = 'Polar';

/// Adapter-side `sync_cursor` name (the host stores it as `name:deviceId`).
const String kPolarLoopCursor = 'polar_loop_cursor';
const String kPolarLoopAutosCursor = 'polar_loop_autos_cursor';

/// The Unix second this phone last started the device recording. Empty: it is
/// not recording for us.
const String kPolarLoopRecCursor = 'polar_loop_rec_start';

/// Every recording start of the last days, `second:offset` apart by spaces: the
/// offset is the minutes east of UTC the device was set to when it began.
const String kPolarLoopRecOffsetsCursor = 'polar_loop_rec_offsets';

/// The device answered at least once. A connect alone is not a sync.
const String kPolarLoopHeardNote = 'polar_loop_heard';

/// The device has not had first-time use and the host gave no profile to do it
/// with. Nothing was written and nothing was read.
const String kPolarLoopNeedsProfileNote = 'polar_loop_needs_profile';

/// The device stopped answering or sent something this adapter could not
/// follow; the session ended early and the cursor did not move.
const String kPolarLoopSessionFailedNote = 'polar_loop_session_failed';

/// The physical facts first-time use writes. All required: a Loop's activity
/// and sleep numbers rest on them, so a missing one is not defaulted.
class PolarLoopProfile {
  final DateTime birthDate;
  final PftpSex sex;
  final double? weightKg;
  final double? heightCm;
  final int? sleepGoalMinutes;
  const PolarLoopProfile({
    required this.birthDate,
    required this.sex,
    this.weightKg,
    this.heightCm,
    this.sleepGoalMinutes,
  });
}

/// Physiology, not encoding: a heart rate outside this is not a heart rate.
/// Seconds one stored value stands for inside a high-activity run.
const int _kHrBucketSec = 300;
const int _kHrMin = 25, _kHrMax = 230;

/// A night shorter than this or longer than that is a damaged file.
const int _kSleepMinSec = 30 * 60, _kSleepMaxSec = 20 * 3600;

class PolarLoopAdapter extends BandAdapter {
  final int Function() nowSeconds;

  /// Minutes east of UTC on this phone. The device's day files are in the wall
  /// clock the adapter set, so this turns a (day, second-of-day) into an epoch.
  final int tzOffsetMinutes;

  /// The phone's offset for a local wall time, for stored records made under a
  /// different offset than today's (daylight saving, travel). Null: today's.
  final int Function(DateTime localWall)? tzOffsetAt;

  int _offsetMin(int y, int mo, int d, int h, int mi, int s) =>
      tzOffsetAt?.call(DateTime(y, mo, d, h, mi, s)) ?? tzOffsetMinutes;

  /// The cursor this adapter wrote last time (`yyyyMMdd`), or null on a first
  /// sync. Days before it are not re-read.
  final String? cursorDay;

  /// For first-time use; null when the host has none.
  final PolarLoopProfile? profile;

  /// How many day folders one session reads at most.
  final int maxDays;

  /// How many 24/7 files one session reads at most.
  final int maxAutoFiles;

  /// The newest 24/7 file read last time (re-read once, it may have grown).
  final String? autosCursor;

  /// Request packet size. 20 is always valid (the default ATT payload).
  /// ponytail: fixed at 20; raise it once the link exposes the negotiated MTU.
  final int packetSize;

  /// How long a reply may stall, and how long to wait before asking again
  /// when the first request gets no answer (the OS bonding prompt can sit in
  /// front of it). Shortened by tests.
  final Duration packetTimeout;
  final Duration retryDelay;

  /// Detailed recording (night_stream.dart): keep the device recording heart
  /// rate, beats, acceleration and skin temperature on its own memory.
  final bool record;

  /// [kPolarLoopRecCursor] as the last session left it, or null.
  final int? recordingSince;

  /// [kPolarLoopRecOffsetsCursor] as the last session left it, or null.
  final String? recordingOffsets;

  PolarLoopAdapter({
    this.record = false,
    this.recordingSince,
    this.recordingOffsets,
    int Function()? nowSeconds,
    this.tzOffsetMinutes = 0,
    this.tzOffsetAt,
    this.autosCursor,
    this.cursorDay,
    this.profile,
    this.maxDays = 14,
    this.maxAutoFiles = 3,
    this.packetSize = 20,
    this.packetTimeout = const Duration(seconds: 20),
    this.retryDelay = const Duration(seconds: 3),
  }) : nowSeconds = nowSeconds ??
            (() => DateTime.now().millisecondsSinceEpoch ~/ 1000);

  @override
  BandEntry get entry => kPolarLoop;

  @override
  Map<InputSignal, Duration> get signals => kPolarLoopSignals;

  @override
  Stream<BandEvent> run(BandLink link) async* {
    final io = _Pftp(link, packetSize, packetTimeout);
    var heard = false;
    var failed = false;
    // What this session read, for the closing line of the log.
    var held = false;
    var daysRead = 0, hrFiles = 0, hrSamples = 0, rawBanked = 0;
    final sw = Stopwatch()..start();
    link.log('polar_loop: session start; cursor=${cursorDay ?? 'none'} '
        'autosCursor=${autosCursor ?? 'none'} profile=${profile != null} '
        'tz=${tzOffsetMinutes}min maxDays=$maxDays maxAutoFiles=$maxAutoFiles');

    // Marks the session heard on the first answer of any kind.
    bool noteHeard(_Reply r) {
      final first = !heard && r.heard;
      if (first) heard = true;
      return first;
    }

    try {
      // 1. The device wants to know a sync is coming. The very first write is
      // the one that can sit behind the OS bonding prompt, so it is retried.
      _Reply start = _Reply.silent;
      for (var attempt = 0; attempt < 3; attempt++) {
        start = await io.request(
            pftpQueryMessage(kPftpQueryRequestSynchronization),
            what: 'sync request (attempt ${attempt + 1})');
        if (start.heard) break;
        link.log('polar_loop: no answer to the sync request '
            '(attempt ${attempt + 1}); retrying.');
        await Future<void>.delayed(retryDelay);
      }
      if (noteHeard(start)) yield const BandNote(kPolarLoopHeardNote);
      if (!start.heard) {
        yield const BandNote(kPolarLoopSessionFailedNote);
        return;
      }
      await io.notify(kPftpNotifInitializeSession);
      await io.notify(kPftpNotifStartSync);

      // 2. First-time use.
      final userId =
          await io.request(pftpGetRequest(kPftpUserIdPath), what: 'GET $kPftpUserIdPath');
      if (userId.broken) {
        yield const BandNote(kPolarLoopSessionFailedNote);
        return;
      }
      // Missing file, or a file with no master id: first-time use has not
      // happened. A file this cannot read is left alone rather than
      // overwritten.
      final needsFtu = userId.refusedWith(kPftpErrNoSuchFile) ||
          (userId.ok && pftpUserIdHasMaster(userId.bytes) == false);
      link.log('polar_loop: first-time use needed: $needsFtu (user id: '
          '${userId.ok ? 'present, master id ${pftpUserIdHasMaster(userId.bytes)}' : userId.refusedWith(kPftpErrNoSuchFile) ? 'absent' : 'unreadable'})');
      if (needsFtu) {
        final p = profile;
        if (p == null) {
          link.log('polar_loop: first-time use needed and no profile to do '
              'it with; stopping.');
          yield const BandNote(kPolarLoopNeedsProfileNote);
          return;
        }
        final nowUtc =
            DateTime.fromMillisecondsSinceEpoch(nowSeconds() * 1000,
                isUtc: true);
        if (!await _setClock(io, nowUtc)) {
          yield const BandNote(kPolarLoopSessionFailedNote);
          return;
        }
        final phys = await io.request(
            what: 'PUT $kPftpPhysDataPath',
            pftpPutRequest(
            kPftpPhysDataPath,
            pftpUserPhysData(
              birthDate: p.birthDate,
              sex: p.sex,
              now: nowUtc,
              weightKg: p.weightKg,
              heightCm: p.heightCm,
              sleepGoalMinutes: p.sleepGoalMinutes,
            )));
        final uid = phys.ok
            ? await io.request(
                what: 'PUT $kPftpUserIdPath',
                pftpPutRequest(kPftpUserIdPath, pftpUserIdentifier(nowUtc)))
            : phys;
        if (!uid.ok) {
          link.log('polar_loop: first-time use was refused '
              '(${uid.code ?? 'no answer'}); stopping.');
          yield const BandNote(kPolarLoopSessionFailedNote);
          return;
        }
        link.log('polar_loop: first-time use written.');
      }

      // 3. The clock, every session.
      if (!await _setClock(io,
          DateTime.fromMillisecondsSinceEpoch(nowSeconds() * 1000,
              isUtc: true))) {
        yield const BandNote(kPolarLoopSessionFailedNote);
        return;
      }

      // 4a. Day folders.
      final root =
          await io.request(pftpGetRequest(kPolarUserRoot), what: 'GET $kPolarUserRoot');
      if (root.broken || !root.ok) {
        yield const BandNote(kPolarLoopSessionFailedNote);
        return;
      }
      final entries = parsePftpDirectory(root.bytes);
      if (entries == null) {
        link.log('polar_loop: $kPolarUserRoot listing unreadable: '
            '${_shape(root.bytes)}');
        yield const BandNote(kPolarLoopSessionFailedNote);
        return;
      }
      link.log('polar_loop: $kPolarUserRoot: ${entries.length} entries '
          '[${entries.take(24).map((e) => e.name).join(' ')}'
          '${entries.length > 24 ? ' ...' : ''}]');
      final days = [
        for (final e in entries)
          if (RegExp(r'^\d{8}/$').hasMatch(e.name))
            e.name.substring(0, 8),
      ]..sort();
      final wanted = [
        for (final d in days)
          if (cursorDay == null || d.compareTo(cursorDay!) >= 0) d,
      ];
      // OLDEST first: a long gap is caught up over several syncs, and the
      // cursor below only ever moves over days that were read in full.
      final read = wanted.length > maxDays ? wanted.sublist(0, maxDays) : wanted;
      link.log('polar_loop: ${days.length} day folders, ${wanted.length} at or '
          'after the cursor, reading ${read.length}'
          '${read.isEmpty ? '' : ' (${read.first}..${read.last})'}');
      final done = <String>[];

      for (final day in read) {
        final rows = <Observation>[];
        final epochs = <VendorEpoch>[];
        // Each file is independent: a refusal is "absent", a broken stream
        // ends the session.
        for (final (path, kind) in [
          (polarSummaryPath(day), 'summary'),
          (polarRechargePath(day), 'recharge'),
          (polarSleepPath(day), 'sleep'),
        ]) {
          final r = await io.request(pftpGetRequest(path), what: 'GET $path');
          if (r.broken) {
            failed = true;
            break;
          }
          if (!r.ok) {
            if (r.refusedWith(kPftpErrNoSuchFile)) continue; // absent
            // Refused for another reason: not absent, so not skippable. Hold
            // the cursor here and try again next sync.
            link.log('polar_loop: $path refused (${r.code}); holding at $day.');
            held = true;
            break;
          }
          switch (kind) {
            case 'summary':
              final s = parsePolarDailySummary(r.bytes);
              if (s == null) {
                link.log('polar_loop: $day summary undecodable '
                    '${_shape(r.bytes)}; banked raw');
                rawBanked++;
                yield SampleBatch(const [], raw: [r.bytes]);
              } else {
                link.log('polar_loop: $day summary decoded');
                rows.addAll(_summaryRows(s));
              }
            case 'recharge':
              final n = parsePolarNightlyRecovery(r.bytes);
              if (n == null) {
                link.log('polar_loop: $day recharge undecodable '
                    '${_shape(r.bytes)}; banked raw');
                rawBanked++;
                yield SampleBatch(const [], raw: [r.bytes]);
              } else {
                link.log('polar_loop: $day recharge decoded');
                rows.addAll(_rechargeRows(n, day));
              }
            case 'sleep':
              final s = parsePolarSleep(r.bytes);
              if (s == null) {
                link.log('polar_loop: $day sleep undecodable '
                    '${_shape(r.bytes)}; banked raw');
                rawBanked++;
                yield SampleBatch(const [], raw: [r.bytes]);
              } else {
                final night = _sleep(s, epochs, rows);
                if (night == null) {
                  link.log('polar_loop: sleep on $day outside a plausible '
                      'night; not used.');
                } else {
                  link.log('polar_loop: $day sleep decoded, ${epochs.length} '
                      'epochs so far');
                }
              }
          }
        }
        if (failed || held) break;
        if (epochs.isNotEmpty) {
          yield VendorHypnogram('polar_loop', epochs, wholeNights: true);
        }
        if (rows.isNotEmpty) yield VendorScalars(rows);
        link.log('polar_loop: $day done: ${rows.length} rows, ${epochs.length} '
            'sleep epochs');
        done.add(day);
        daysRead++;
      }

      // 4b. 24/7 heart rate. OLDEST unread first, a few files a session, so a
      // backlog is caught up instead of left behind the newest three.
      String? lastAuto;
      if (!failed) {
        final autos = await io.request(pftpGetRequest(kPolarAutosDir),
            what: 'GET $kPolarAutosDir');
        if (autos.broken) {
          failed = true;
        } else if (!autos.ok && !autos.refusedWith(kPftpErrNoSuchFile)) {
          link.log('polar_loop: AUTOS directory refused (${autos.code}); holding.');
          held = true;
        } else if (autos.ok && parsePftpDirectory(autos.bytes) == null) {
          failed = true; // a listing that cannot be read is not an empty one
        } else if (autos.ok) {
          final list = parsePftpDirectory(autos.bytes);
          final names = [
            for (final e in list ?? const <PftpEntry>[])
              if (kPolarAutosFile.hasMatch(e.name) &&
                  (autosCursor == null || e.name.compareTo(autosCursor!) >= 0))
                e.name,
          ]..sort();
          link.log('polar_loop: $kPolarAutosDir: ${list?.length} entries '
              '[${(list ?? const <PftpEntry>[]).take(12).map((e) => e.name).join(' ')}'
              '${(list?.length ?? 0) > 12 ? ' ...' : ''}], '
              '${names.length} unread, reading ${names.take(maxAutoFiles).length}');
          for (final name in names.take(maxAutoFiles)) {
            final r = await io.request(pftpGetRequest('$kPolarAutosDir$name'),
                what: 'GET $kPolarAutosDir$name');
            if (r.broken) {
              failed = true;
              break;
            }
            if (!r.ok) {
              if (r.refusedWith(kPftpErrNoSuchFile)) continue;
              link.log('polar_loop: $name refused (${r.code}); holding.');
              held = true;
              break;
            }
            final a = parsePolarAutoSamples(r.bytes);
            if (a == null) {
              link.log('polar_loop: $name undecodable ${_shape(r.bytes)}; '
                  'banked raw');
              rawBanked++;
              yield SampleBatch(const [], raw: [r.bytes]);
            } else {
              final samples = _hrSamples(a);
              link.log('polar_loop: $name day ${a.day}: ${a.hr.length} hr runs, '
                  '${a.ppi.length} ppi runs -> ${samples.length} samples');
              hrFiles++;
              hrSamples += samples.length;
              if (samples.isNotEmpty) yield SampleBatch(samples);
            }
            lastAuto = name;
          }
        }
      }

      if (failed) {
        yield const BandNote(kPolarLoopSessionFailedNote);
        return;
      }

      // The newest day read can still be filling up, and last night's sleep
      // file can land in the morning: re-read the last day and the one before.
      // Cursors move only over what was read in full, and the host commits the
      // heart-rate samples above before it writes them.
      final cursors = <String, String>{};
      if (done.isNotEmpty) {
        final newestDay = done.last;
        final back = DateTime.utc(int.parse(newestDay.substring(0, 4)),
                int.parse(newestDay.substring(4, 6)),
                int.parse(newestDay.substring(6, 8)))
            .subtract(const Duration(days: 1));
        cursors[kPolarLoopCursor] = '${back.year.toString().padLeft(4, '0')}'
            '${back.month.toString().padLeft(2, '0')}'
            '${back.day.toString().padLeft(2, '0')}';
      }
      if (lastAuto != null) cursors[kPolarLoopAutosCursor] = lastAuto;
      if (cursors.isNotEmpty) yield VendorScalars(const [], cursors: cursors);
      if (held) yield const BandNote(kPolarLoopSessionFailedNote);

      // 5. After the cursors: a long download that breaks off keeps the rest.
      if (record || recordingSince != null) {
        final pmd = _Pmd(link, packetTimeout);
        try {
          yield* _recordings(link, io, pmd,
              days.length > 14 ? days.sublist(days.length - 14) : days);
        } finally {
          await pmd.close();
        }
      }
    } finally {
      link.log('polar_loop: session end; heard=$heard failed=$failed '
          'held=$held days=$daysRead hrFiles=$hrFiles hrSamples=$hrSamples '
          'rawBanked=$rawBanked ${sw.elapsedMilliseconds} ms');
      // Best effort: the link is often already closing by now.
      await io.notify(kPftpNotifStopSync,
          params: pftpStopSyncParams(completed: !failed));
      await io.notify(kPftpNotifTerminateSession);
      await io.close();
    }
  }

  /// Both clocks. The system time is UTC and trusted; the local time carries
  /// the phone's offset so the device's day boundaries match ours.
  Future<bool> _setClock(_Pftp io, DateTime nowUtc) async {
    final local = nowUtc.add(Duration(minutes: tzOffsetMinutes));
    final sys = await io.request(pftpQueryMessage(
        kPftpQuerySetSystemTime, pftpSetSystemTimeParams(nowUtc)));
    // The device may refuse the system time (it is optional); the local time
    // is what its day files follow.
    final loc = await io.request(pftpQueryMessage(kPftpQuerySetLocalTime,
        pftpSetLocalTimeParams(local, tzOffsetMinutes)));
    return !sys.broken && !loc.broken && loc.ok;
  }

  // ── our own recordings ────────────────────────────────────────────────────

  /// The recordings asked for, in the order their files are read.
  static const List<int> _recTypes = [
    kPolarPmdMeasTypeOfflineHr,
    kPolarPmdMeasTypeAcc,
    kPolarPmdMeasTypePpi,
    kPolarPmdMeasTypeSkinTemp,
  ];

  /// Stop the recording, list what it left, start the next one, and only then
  /// download: the hole between two recordings is a few seconds, not the whole
  /// transfer.
  Stream<BandEvent> _recordings(
      BandLink link, _Pftp io, _Pmd pmd, List<String> days) async* {
    final offered = polarPmdFeatures(
        await link.read(kPolarPmdControlChar) ?? const <int>[]);
    if (offered == null) {
      link.log('polar_loop: recording controls not readable; skipped.');
      return;
    }
    if (!await _stopRecording(link, pmd)) return;

    // Newest first, so the recording whose start we know sets the clock.
    final dirs = <String>[];
    for (final day in days.reversed) {
      final root = '$kPolarUserRoot$day/R/';
      final r = await io.request(pftpGetRequest(root), what: 'GET $root');
      if (r.broken) {
        yield const BandNote(kPolarLoopSessionFailedNote);
        return;
      }
      final names = [
        for (final e in (r.ok ? parsePftpDirectory(r.bytes) : null) ??
            const <PftpEntry>[])
          if (RegExp(r'^\d{6}/$').hasMatch(e.name)) e.name,
      ]..sort();
      dirs.addAll([for (final n in names.reversed) '$root$n']);
    }

    if (record) {
      final started = <int>[];
      for (final type in _recTypes) {
        if (offered.contains(type) && await _startRecording(link, pmd, type)) {
          started.add(type);
        }
      }
      link.log('polar_loop: recording types $started');
      if (started.isNotEmpty) {
        final now = nowSeconds();
        yield VendorScalars(const [], cursors: {
          kPolarLoopRecCursor: '$now',
          kPolarLoopRecOffsetsCursor: [
            // As far back as the folders above are searched, and a day.
            for (final (at, tz) in _starts)
              if (now - at < 15 * 86400) '$at:$tz',
            '$now:$tzOffsetMinutes',
          ].join(' '),
        });
      }
    }

    // Which clocks the recording we know the start of fits.
    ({int shift, bool utc, bool local})? clock;
    final unreadable = <int>{};
    for (final dir in dirs) {
      final r = await io.request(pftpGetRequest(dir), what: 'GET $dir');
      if (r.broken) {
        yield const BandNote(kPolarLoopSessionFailedNote);
        return;
      }
      final entries = r.ok ? parsePftpDirectory(r.bytes) : null;
      if (entries == null) continue;
      int order(PftpEntry e) => _recTypes.indexOf(polarRecType(e.name) ?? -1);
      final files = [
        for (final e in entries)
          if (e.size > 0 && order(e) >= 0) e,
      ]..sort((a, b) {
          final t = order(a).compareTo(order(b));
          if (t != 0) return t;
          // Numbered parts: PPI2 before PPI10.
          final n = a.name.length.compareTo(b.name.length);
          return n != 0 ? n : a.name.compareTo(b.name);
        });
      var left = entries.length - files.length;
      int? hrNext;
      // One per recording: the device keeps the offset it was started under.
      int? shift;
      for (final f in files) {
        final type = polarRecType(f.name)!;
        final path = '$dir${f.name}';
        if (unreadable.contains(type)) {
          left++;
          continue;
        }
        final got = await io.request(pftpGetRequest(path), what: 'GET $path');
        if (got.broken) {
          yield const BandNote(kPolarLoopSessionFailedNote);
          return;
        }
        var rec = got.ok ? parsePolarRecording(got.bytes, type) : null;
        if (rec != null &&
            rec.incomplete &&
            rec.hr.isEmpty &&
            rec.acc.isEmpty &&
            rec.ppi.isEmpty &&
            rec.skinTempC.isEmpty) {
          rec = null; // not one frame of it read
        }
        if (rec != null && shift == null) {
          if (clock == null) {
            clock = _clockOf(rec.startSec);
            shift = clock?.shift;
          } else {
            shift = _shiftOn(clock, rec.startSec);
          }
        }
        if (rec == null || shift == null) {
          // Left on the device, whose own memory bounds what can pile up. One
          // file a type is tried a session, not megabytes of them.
          link.log('polar_loop: ${f.name} (${got.bytes.length} bytes) '
              '${rec == null ? 'not decodable' : 'has a clock we cannot place'}'
              '; left on the device.');
          unreadable.add(type);
          left++;
          continue;
        }
        final samples = <NeutralSample>[];
        if (type == kPolarPmdMeasTypeOfflineHr) {
          final n = rec.hr.length;
          final end = rec.hrEndNs;
          // A later part with no clock of its own follows the part before it.
          final first = end != null
              ? end ~/ 1000000000 - n + 1
              : math.max(rec.startSec, hrNext ?? 0);
          hrNext = first + n;
          for (var i = 0; i < n; i++) {
            final bpm = rec.hr[i];
            if (bpm < _kHrMin || bpm > _kHrMax) continue;
            samples.add(NeutralSample(
                anchor: TimeAnchor.measured,
                tsEpoch: first + i + shift,
                hr: bpm));
          }
        } else {
          samples.addAll(_recSamples(rec, shift));
        }
        final now = nowSeconds();
        samples.removeWhere((s) => s.tsEpoch > now + 300);
        link.log('polar_loop: ${f.name}: ${got.bytes.length} bytes -> '
            '${samples.length} seconds'
            '${rec.incomplete ? ' (not all of it read)' : ''}');
        // The file goes once this is stored, so what the samples do not hold
        // is kept as sent: frames that did not read, and beats the device did
        // not time. In pieces, a row being no place for megabytes.
        final keep = rec.incomplete || rec.ppiEndNs.contains(null);
        const piece = 64 * 1024;
        final banked = Completer<bool>();
        yield SampleBatch(samples,
            raw: keep
                ? [
                    for (var o = 0; o < got.bytes.length; o += piece)
                      got.bytes.sublist(
                          o, math.min(o + piece, got.bytes.length)),
                  ]
                : null);
        yield OffloadCheckpoint(() async {
          if (!banked.isCompleted) banked.complete(true);
          return true;
        });
        if (!await banked.future
            .timeout(packetTimeout, onTimeout: () => false)) {
          link.log('polar_loop: ${f.name} was not stored; keeping it.');
          return;
        }
        final gone =
            await io.request(pftpRemoveRequest(path), what: 'REMOVE $path');
        if (gone.broken) {
          yield const BandNote(kPolarLoopSessionFailedNote);
          return;
        }
        // It would refuse the rest too: no use downloading them every sync.
        if (!gone.ok) return;
      }
      if (left == 0) {
        await io.request(pftpRemoveRequest(dir), what: 'REMOVE $dir');
      }
    }
    // Only now: until every file has been through, the next sync still needs to
    // know when this recording began.
    if (!record) {
      yield const VendorScalars([],
          cursors: {kPolarLoopRecCursor: '', kPolarLoopRecOffsetsCursor: ''});
    }
  }

  /// The recordings we started, each with its offset in minutes.
  late final List<(int, int)> _starts = [
    for (final e in (recordingOffsets ?? '').split(' '))
      if (e.split(':') case [final at, final tz])
        if ((int.tryParse(at), int.tryParse(tz)) case (final int a, final int t))
          (a, t),
  ];

  /// The clock of the recording we started at [recordingSince], and the seconds
  /// to add to it to get Unix time. Null when its start is neither that moment
  /// in UTC nor on the local clock of then. Both fit where the offset was 0.
  ({int shift, bool utc, bool local})? _clockOf(int startSec) {
    final since = recordingSince;
    if (since == null) return null;
    final at = DateTime.fromMillisecondsSinceEpoch(since * 1000);
    var min = tzOffsetAt?.call(at) ?? tzOffsetMinutes;
    for (final (a, t) in _starts) {
      if (a == since) min = t;
    }
    final tz = min * 60;
    final utc = (startSec - since).abs() <= 300;
    final local = (startSec - tz - since).abs() <= 300;
    if (!utc && !local) return null;
    return (shift: utc ? 0 : -tz, utc: utc, local: local);
  }

  /// The same for an older recording on that [clock]: a local one ran at the
  /// offset of its own start. Null when it could be either and they differ.
  int? _shiftOn(({int shift, bool utc, bool local}) clock, int startSec) {
    if (!clock.local) return 0;
    // One whose start we noted: the phone may have changed zone since. Starts
    // under two offsets can read the same, so the closest one, if it is clear.
    final fits = [
      for (final (at, tz) in _starts)
        for (final shift in [-tz * 60, if (clock.utc) 0])
          if ((startSec + shift - at).abs() <= 300)
            ((startSec + shift - at).abs(), shift),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    if (fits.isNotEmpty) {
      final (gap, shift) = fits.first;
      return fits.any((f) => f.$2 != shift && f.$1 - gap < 30) ? null : shift;
    }
    final w = DateTime.fromMillisecondsSinceEpoch(startSec * 1000, isUtc: true);
    final tz =
        _offsetMin(w.year, w.month, w.day, w.hour, w.minute, w.second) * 60;
    return clock.utc && tz != 0 ? null : -tz;
  }

  List<NeutralSample> _recSamples(PolarRecording rec, int shift) {
    int sec(int ns) => ns ~/ 1000000000 + shift;
    final beats = <int, (List<int>, List<int>)>{};
    for (var i = 0; i < rec.ppi.length; i++) {
      final p = rec.ppi[i];
      final end = rec.ppiEndNs[i];
      final ms = plausibleRrOrNull(p.ppiMs)?.round();
      if (end == null || ms == null || p.blocker || p.contact == false) continue;
      final (rr, at) = beats[sec(end)] ??= ([], []);
      rr.add(ms);
      at.add(end ~/ 1000000 + shift * 1000);
    }
    return [
      for (final MapEntry(:key, value: (rr, at)) in beats.entries)
        NeutralSample(
            anchor: TimeAnchor.measured,
            tsEpoch: key,
            rrMs: rr,
            beatTsMs: at),
      for (final MapEntry(:key, :value) in polarAccPerSecond(rec.acc).entries)
        NeutralSample(
            anchor: TimeAnchor.measured, tsEpoch: key + shift, accelG: value),
      for (final (ns, c) in rec.skinTempC)
        NeutralSample(
            anchor: TimeAnchor.measured, tsEpoch: sec(ns), skinTempC: c),
    ];
  }

  /// Ends every recording of ours and waits until the device says it has: a
  /// file is whole only then.
  Future<bool> _stopRecording(BandLink link, _Pmd pmd) async {
    for (var i = 0; i < 10; i++) {
      final status = await pmd.request(polarPmdStatusRequest());
      if (status == null) {
        link.log('polar_loop: no recording status; skipped.');
        return false;
      }
      final active = polarPmdOfflineActive(status).intersection({..._recTypes});
      if (active.isEmpty) return true;
      if (i == 0) {
        for (final type in active) {
          await pmd.request(polarPmdOfflineStop(type));
        }
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
    link.log('polar_loop: the recording did not stop; left alone.');
    return false;
  }

  Future<bool> _startRecording(BandLink link, _Pmd pmd, int type) async {
    var settings = const <int, int>{};
    if (type == kPolarPmdMeasTypeAcc || type == kPolarPmdMeasTypeSkinTemp) {
      final params = await pmd.request(polarPmdOfflineSettingsRequest(type));
      final offered = params == null ? null : parsePolarPmdSettings(params);
      if (offered == null) return false;
      settings = {
        for (final key in const [
          kPolarSettingSampleRate,
          kPolarSettingResolution,
          kPolarSettingRange,
          kPolarSettingChannels,
        ])
          if (offered[key] case final List<int> v when v.isNotEmpty)
            key: key == kPolarSettingSampleRate ? _rate(v) : v.reduce(math.max),
      };
    }
    return await pmd.request(polarPmdOfflineStart(type, settings)) != null;
  }

  /// The slowest rate that still shows a movement within a second.
  static int _rate(List<int> offered) {
    final enough = [for (final r in offered) if (r >= 10) r];
    return enough.isEmpty ? offered.reduce(math.max) : enough.reduce(math.min);
  }

  // ── decoding into rows ────────────────────────────────────────────────────

  int _epoch(PolarWall w) =>
      w.epochSec ??
      DateTime.utc(w.year, w.month, w.day, w.hour, w.minute, w.second)
              .millisecondsSinceEpoch ~/
          1000 -
          _offsetMin(w.year, w.month, w.day, w.hour, w.minute, w.second) * 60;

  /// Local noon of a `yyyyMMdd`: a point safely inside the day for
  /// `dayLabelOf`.
  DateTime _noon(String day) => DateTime(int.parse(day.substring(0, 4)),
      int.parse(day.substring(4, 6)), int.parse(day.substring(6, 8)), 12);

  List<Observation> _summaryRows(PolarDailySummary s) {
    final at = _noon(s.date);
    return [
      if (s.steps != null) _obs(at, 'steps', s.steps!, 'steps', ours: true),
      if (s.activityKcal != null)
        _obs(at, 'activity_kcal', s.activityKcal!, 'kcal'),
      if (s.trainingKcal != null)
        _obs(at, 'training_kcal', s.trainingKcal!, 'kcal'),
      if (s.bmrKcal != null) _obs(at, 'bmr_kcal', s.bmrKcal!, 'kcal'),
      if (s.distanceM != null) _obs(at, 'distance_m', s.distanceM!, 'm'),
      if (s.secondsNonWear != null)
        _obs(at, 'non_wear_min', s.secondsNonWear! ~/ 60, 'min'),
      if (s.secondsSedentary != null)
        _obs(at, 'sedentary_min', s.secondsSedentary! ~/ 60, 'min'),
    ];
  }

  List<Observation> _rechargeRows(PolarNightlyRecovery n, String day) {
    final at = _noon(n.sleepResultDate ?? day);
    return [
      if (n.recoveryIndicator != null)
        _obs(at, 'recovery_indicator', n.recoveryIndicator!, ''),
      if (n.ansStatus != null) _obs(at, 'ans_status', n.ansStatus!, ''),
      if (n.ansRate != null) _obs(at, 'ans_rate', n.ansRate!, ''),
      if (n.meanRmssd != null) _obs(at, 'nightly_rmssd_ms', n.meanRmssd!, 'ms'),
      if (n.meanRri != null) _obs(at, 'nightly_rri_ms', n.meanRri!, 'ms'),
      if (n.meanRespirationInterval != null)
        _obs(at, 'nightly_breath_interval_ms', n.meanRespirationInterval!,
            'ms'),
      if (n.baselineRmssd != null)
        _obs(at, 'baseline_rmssd_ms', n.baselineRmssd!, 'ms'),
    ];
  }

  /// Fills [epochs] and [rows] from one night. Returns the wake time, or null
  /// when the night is not plausible and nothing was added.
  int? _sleep(PolarSleep s, List<VendorEpoch> epochs, List<Observation> rows) {
    final start = _epoch(s.start);
    final end = _epoch(s.end);
    final span = end - start;
    if (span < _kSleepMinSec || span > _kSleepMaxSec) return null;
    final ph = s.phases;
    final stageSec = <String, int>{};
    for (var i = 0; i < ph.length; i++) {
      final from = start + ph[i].secondsFromStart;
      final to = math.min(end, i + 1 < ph.length
          ? start + ph[i + 1].secondsFromStart
          : end);
      final stage = switch (ph[i].state) {
        PolarSleepState.wake => 'wake',
        PolarSleepState.rem => 'rem',
        PolarSleepState.nonRem12 => 'light',
        PolarSleepState.nonRem3 => 'deep',
        PolarSleepState.unknown => null,
      };
      if (stage == null || to <= from) continue;
      epochs.add(VendorEpoch(from, to, stage));
      stageSec[stage] = (stageSec[stage] ?? 0) + (to - from);
    }
    final at = DateTime.fromMillisecondsSinceEpoch(end * 1000);
    rows.add(_obs(at, 'sleep_in_bed_min', span ~/ 60, 'min'));
    for (final e in stageSec.entries) {
      rows.add(_obs(at, 'sleep_${e.key}_min', e.value ~/ 60, 'min'));
    }
    return end;
  }

  /// One value per run, or one per five minutes inside a long high-activity
  /// run (the cadence this device's column declares): the mean of the valid
  /// seconds in it. Values outside physiology are dropped, and a zero is the
  /// device's "no reading", never a low one. A dense one-a-second run would
  /// outweigh the rest of the day in the sparse-heart-rate detectors.
  List<NeutralSample> _hrSamples(PolarAutoSamples a) {
    final y = int.parse(a.day.substring(0, 4));
    final m = int.parse(a.day.substring(4, 6));
    final d = int.parse(a.day.substring(6, 8));
    final out = <NeutralSample>[];
    for (final run in a.hr) {
      final h = run.secondsOfDay ~/ 3600;
      final mi = run.secondsOfDay % 3600 ~/ 60;
      final sec = run.secondsOfDay % 60;
      // The offset at the run's own wall time, so a daylight-saving change
      // inside the day moves nothing; later seconds are elapsed time.
      final t0 = DateTime.utc(y, m, d, h, mi, sec).millisecondsSinceEpoch ~/
              1000 -
          _offsetMin(y, m, d, h, mi, sec) * 60;
      void emit(int at, List<int> vs, Map<String, Object?> vendor) {
        if (vs.isEmpty) return;
        final mean = vs.reduce((x, y) => x + y) / vs.length;
        out.add(NeutralSample(
            anchor: TimeAnchor.measured,
            tsEpoch: at,
            hr: mean.round(),
            vendor: vendor));
      }

      bool valid(int b) => b >= _kHrMin && b <= _kHrMax;
      if (run.trigger == PolarHrTrigger.highActivity) {
        for (var from = 0; from < run.bpm.length; from += _kHrBucketSec) {
          final to = from + _kHrBucketSec < run.bpm.length
              ? from + _kHrBucketSec
              : run.bpm.length;
          emit(t0 + from, [for (final b in run.bpm.sublist(from, to)) if (valid(b)) b],
              const {'trigger': 'high_activity'});
        }
      } else {
        final vs = [for (final b in run.bpm) if (valid(b)) b];
        emit(t0, vs, {'trigger': run.trigger.name, 'n': vs.length});
      }
    }
    return out;
  }

  static Observation _obs(DateTime at, String name, num value, String unit,
          {bool ours = false}) =>
      Observation(
        at: at,
        sourceKind: ObservationSource.vendor,
        key: ours ? name : null,
        vendorKey: ours ? null : name,
        value: value,
        unit: unit.isEmpty ? null : unit,
        attribution: kPolarLoopAttribution,
      );
}

/// What one request came to.
class _Reply {
  /// The message, when [ok].
  final Uint8List bytes;

  /// The device's refusal code, when it refused.
  final int? code;
  final bool ok;

  /// The stream went out of sequence, timed out or a write failed: the link is
  /// in an unknown state and the session should end.
  final bool broken;
  const _Reply._(this.bytes, this.code, this.ok, this.broken);

  static final _Reply silent = _Reply._(Uint8List(0), null, false, true);
  factory _Reply.good(Uint8List b) => _Reply._(b, null, true, false);
  factory _Reply.refused(int code) =>
      _Reply._(Uint8List(0), code, false, false);

  /// The device answered with a message or a refusal.
  bool get heard => ok || code != null;

  bool refusedWith(int c) => code == c;
}

/// One PFTP conversation over a [BandLink]: frame and write a request, collect
/// the reply. Strictly one request at a time.
class _Pftp {
  _Pftp(this._link, this._packetSize, this._packetTimeout) {
    // Subscribed at once and buffered: the device can answer the moment the
    // first request lands.
    _subs.add(_link.notify(kPolarPftpRequestChar).listen(_onPacket));
    // The device's own unprompted messages: not acted on, but a session that
    // goes wrong is easier to read with them in the log.
    _subs.add(_link.notify(kPolarPftpDeviceChar).listen((p) =>
        _link.log('polar_loop: device message, ${p.$2.length} bytes, id ${p.$2.isEmpty ? '-' : p.$2[0]}')));
  }

  final BandLink _link;
  final int _packetSize;
  final List<StreamSubscription<(int, List<int>)>> _subs = [];
  final _inbox = Inbox<List<int>>();

  /// How long a reply may take to produce its next packet.
  final Duration _packetTimeout;

  void _onPacket((int, List<int>) p) => _inbox.add(p.$2);

  Future<List<int>?> _next() => _inbox.next(_packetTimeout);

  /// One request and its whole answer. [what] names it in the log, which gets
  /// exactly one line per request: what was asked, how it ended, how big, how
  /// long, and how many packets it took.
  Future<_Reply> request(Uint8List message, {String what = 'request'}) async {
    final sw = Stopwatch()..start();
    // A packet left over from an abandoned request is not this one's answer.
    _inbox.drain();
    var sent = 0;
    for (final p in pftpFrames(message, _packetSize)) {
      if (!await _link.write(kPolarPftpRequestChar, p)) {
        _link.log('polar_loop: $what: write failed at packet $sent '
            '(${sw.elapsedMilliseconds} ms)');
        return _Reply.silent;
      }
      sent++;
    }
    final r = PftpReassembler();
    var got = 0;
    while (true) {
      final pkt = await _next();
      if (pkt == null) {
        _link.log('polar_loop: $what: no answer after $got packet(s) '
            '(${sw.elapsedMilliseconds} ms)');
        return _Reply.silent;
      }
      got++;
      switch (r.feed(pkt)) {
        case PftpFeed.more:
          continue;
        case PftpFeed.done:
          _link.log('polar_loop: $what: ok ${r.message.length} bytes, '
              '$got packet(s), ${sw.elapsedMilliseconds} ms');
          return _Reply.good(r.message);
        case PftpFeed.error:
          _link.log('polar_loop: $what: refused, code ${r.errorCode} '
              '(${sw.elapsedMilliseconds} ms)');
          return _Reply.refused(r.errorCode!);
        case PftpFeed.broken:
          _link.log('polar_loop: $what: stream broken at packet $got '
              '(header ${pkt.isEmpty ? '-' : pkt[0].toRadixString(16)}); cancelling');
          await _link.write(
              kPolarPftpRequestChar, Uint8List.fromList(kPftpCancelPacket));
          return _Reply.silent;
      }
    }
  }

  /// A host-to-device notification. No reply is expected.
  Future<bool> notify(int id, {List<int> params = const <int>[]}) async {
    for (final p in pftpFrames(pftpNotificationMessage(id, params),
        _packetSize)) {
      if (!await _link.write(kPolarPftpHostChar, p)) {
        _link.log('polar_loop: notification $id: write failed');
        return false;
      }
    }
    _link.log('polar_loop: notification $id sent');
    return true;
  }

  Future<void> close() async {
    for (final s in _subs) {
      await s.cancel();
    }
  }
}

/// The device's measurement control point: one command, one answer.
class _Pmd {
  _Pmd(this._link, this._timeout) {
    _sub = _link.notify(kPolarPmdControlChar).listen((p) => _inbox.add(p.$2),
        onDone: _inbox.close);
  }

  final BandLink _link;
  final Duration _timeout;
  final _inbox = Inbox<List<int>>();
  late final StreamSubscription<(int, List<int>)> _sub;

  /// The answer's parameters, or null when it was refused or none came.
  Future<List<int>?> request(List<int> command) async {
    _inbox.drain();
    if (!await _link.write(kPolarPmdControlChar, command)) return null;
    final params = <int>[];
    while (true) {
      // `F0 | command | type | status | more | parameters`.
      final r = await _inbox.firstWhere(
          (b) => b.length >= 4 && b[0] == 0xF0 && b[1] == command[0], _timeout);
      if (r == null || r[3] != 0) {
        _link.log('polar_loop: recording command ${command.take(2).toList()} '
            '${r == null ? 'got no answer' : 'refused, status ${r[3]}'}');
        return null;
      }
      params.addAll(r.skip(5));
      if (r.length < 5 || r[4] == 0) return params;
    }
  }

  Future<void> close() => _sub.cancel();
}

/// What a file looks like without what it says: its size and, when it is a
/// protobuf, the field numbers and wire types at the top level. Enough to see
/// a layout that differs from the one decoded; no value from the file. The
/// sync log ships in every report, health data or not.
String _shape(List<int> b) {
  final f = pbFields(b);
  if (f == null) return '${b.length} bytes, not a protobuf';
  const wires = {0: 'v', 1: 'd', 2: 'l', 5: 'f'};
  return '${b.length} bytes, fields ['
      '${f.take(24).map((x) => '${x.field}${wires[x.wire] ?? x.wire}').join(' ')}'
      '${f.length > 24 ? ' ...' : ''}]';
}
