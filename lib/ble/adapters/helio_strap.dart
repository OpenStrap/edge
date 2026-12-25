// Amazfit Helio Strap (Huami2021/ZeppOS protocol family) as a [BandAdapter]:
// authenticate over the chunked transport, then walk the plaintext
// activity-fetch channel for every record type the strap stores.
//
// THE WIRE lives in `protocol` (`huami2021_chunks.dart`, `huami2021_auth.dart`,
// `huami2021_fetch.dart`, `huami2021_records.dart`): a B-163 ECDH handshake on
// chars 0016/0017, then a plaintext "give me everything since T" exchange on
// chars 0004/0005, one record type at a time.
//
// THE AUTH KEY IS A PRECONDITION THIS ADAPTER DOES NOT BUILD. The strap's
// first pairing has to go through the real Zepp app and its cloud — nothing
// here attempts that. [authKeyReader] reads a key that already exists in
// secure storage; a session with no key yields [kHelioNoKeyNote] and ends.
// How the key GETS into storage (a typed/scanned key, same shape as this
// project's Oura and Mi Band flows) is a separate, unbuilt piece.
//
// THE STRAP COMPUTES EVERYTHING ITSELF. Unlike WHOOP, there is no raw
// beat-level or accelerometer stream anywhere in this protocol — every
// record is already a finished, device-computed result (its own stress
// score, its own HRV figure, its own sleep stages). Only `hr`, `steps` and
// `temperature_c` are measured quantities comparable to our own; everything
// else is shown attributed to the strap and never feeds a derivation or a
// baseline (ADDING_A_DEVICE.md's honesty contract).
//
// WHAT BECOMES WHAT:
//  * `hr` -> [NeutralSample.hr], signal `hrSparse` (the strap reports once a
//    minute, not continuously).
//  * `temperature_c` -> [NeutralSample.skinTempC] (already absolute Celsius,
//    not a raw ADC count — the protocol layer does that conversion).
//  * `hrv` (0x49) and `respiratory_rate` (0x38) readings -> also
//    [NeutralSample.deviceRmssdMs] / [NeutralSample.deviceRespBrpm] at their
//    own seconds: raw samples our readiness may take under policy exception
//    PE-1 (`kAdmittedDeviceSamples`), never the strap's own aggregate.
//  * `steps` -> a daily `steps` observation (comparable quantity, like
//    Colmi's).
//  * `stress`, `hrv_sdnn`, `pai`, `odi summary` -> daily VENDOR
//    observations, attributed and never fed back into our own analytics.
//  * `hrv`, `respiratory_rate`, `spo2`/`spo2_sleep` -> the strap's mean over
//    each night it staged, on the night's wake date ([nightMeans]); the
//    device slots they fill name the night's value, so a calendar-day mean
//    there would pass waking hours off as the night.
//  * Sleep sessions -> [VendorHypnogram] (the strap's own hypnogram, already
//    mapped to our stage words) plus per-night stage-minute vendor
//    observations and a `nap_min` row per nap — the same shape Colmi uses.
//  * Workout summaries -> vendor observations keyed to the workout's own
//    start time (sport type, duration, calories, HR range). NOTE: this does
//    NOT yet write into the `sessions` table the way a full workout-tracking
//    adapter would — that is a known, deliberate gap, not something this file
//    pretends to have solved.
//
// SCOPE OF THE FETCH ITSELF: one round per type, covering roughly the last
// two days, every session. The real protocol supports persistent per-type
// cursors, stale-feed recovery and DST-robust paging (protocol's
// `huami2021_fetch.dart` header) — none of that multi-session sophistication
// is built here yet. Building it against a protocol nobody has run on real
// hardware has no way to be validated, so it is deliberately deferred rather
// than built speculatively.
//
// EXPERIMENTAL (ASSUMPTIONS R6): nobody on this project has run this against
// a physical strap. Every reply is archived verbatim so a corrected decoder
// can be re-run over what was already banked.

import 'dart:async';
import 'dart:io' show zlib;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:pointycastle/export.dart' show AESEngine, ECBBlockCipher, KeyParameter;

import '../../compute/substrate.dart' show plausibleHrOrNull;
import '../../compute/vendor_sleep.dart' show VendorEpoch;
import '../../data/observation.dart';
import '../night_stream.dart';
import '_registry.dart';
import 'adapter.dart';
import 'inbox.dart';
import 'signals.dart';

/// Shown next to every value the strap computed itself.
const String kHelioStrapAttribution = 'Amazfit';

/// One workout summary as vendor observations. The decoder reads an absent
/// protobuf field as 0, so a zero duration, calories or HR is "not reported"
/// and is dropped instead of published as 0 s / 0 kcal / 0 bpm.
@visibleForTesting
List<Observation> helioWorkoutObservations(Huami2021Workout w) {
  final start = DateTime.fromMillisecondsSinceEpoch(w.startMs);
  Observation row(String key, int value, [String? unit]) => Observation(
        at: start,
        sourceKind: ObservationSource.vendor,
        vendorKey: key,
        value: value,
        unit: unit,
        attribution: kHelioStrapAttribution,
      );
  return [
    row('workout_sport_type', w.sportType),
    if (w.durationSec > 0) row('workout_duration_sec', w.durationSec, 's'),
    if (w.calories > 0) row('workout_calories', w.calories, 'kcal'),
    if (plausibleHrOrNull(w.avgHr) != null) row('workout_avg_hr', w.avgHr, 'bpm'),
    if (plausibleHrOrNull(w.maxHr) != null) row('workout_max_hr', w.maxHr, 'bpm'),
    if (plausibleHrOrNull(w.minHr) != null) row('workout_min_hr', w.minHr, 'bpm'),
  ];
}

/// The [BandNote] a session carries when no auth key is in secure storage —
/// the session ends immediately, nothing else is attempted.
const String kHelioNoKeyNote = 'helio_no_key';

/// The [BandNote] a session carries when the handshake was rejected or
/// timed out, with a short machine-readable reason as its value.
const String kHelioAuthFailedNote = 'helio_auth_failed';

/// The [BandNote] a session carries when a fetch round FAILED (a refused
/// write, no reply, or a round that never added up after its retries), as
/// opposed to the strap confirming it had nothing. What the other rounds
/// fetched is kept; the sync just must not read as complete.
const String kHelioIncompleteNote = 'helio_fetch_incomplete';

/// How far back one session's single fetch round reaches, for every type,
/// counted in whole local days: the fetch starts at the local midnight this
/// many days before today.
const Duration kHelioFetchWindow = Duration(days: 2);

/// Adapter-side `sync_cursor` name: the newest second of [HelioStrapAdapter]'s
/// per-second heart rate already banked.
const String kHelioSecondHrCursor = 'helio_second_hr';

/// The secure-storage key the adapter reads from and the pairing screen
/// writes to — shared so the two can never drift onto different items.
const String kHelioStrapSecureStorageKey = 'helio_strap_auth_key';

/// FIRST-UNLOCK, not the plugin's default WHEN-UNLOCKED — same choice as
/// `oura_link.dart`'s `_kApple`, for the identical reason: this app is
/// relaunched in the background while the phone is LOCKED (BGProcessingTask,
/// the BLE restore central waking on a link drop), exactly when a
/// `whenUnlocked` item cannot be read. A background sync that read nothing
/// would conclude the strap has no key at all. Exported so the pairing
/// function (`helio_strap_link.dart`) writes under the identical
/// accessibility level this reads under.
const IOSOptions kHelioStrapIosKeyOptions = IOSOptions(
  accessibility: KeychainAccessibility.first_unlock,
);
const MacOsOptions kHelioStrapMacosKeyOptions = MacOsOptions(
  accessibility: KeychainAccessibility.first_unlock,
);

const FlutterSecureStorage _secure = FlutterSecureStorage();

/// Reads this device's 16-byte auth key, or null if none is stored yet, the
/// keychain is unavailable, or the stored value is malformed. Never throws —
/// a session with no readable key is `kHelioNoKeyNote`, the same as a
/// session with no key at all, not an uncaught crash.
Future<Uint8List?> _defaultAuthKeyReader() async {
  String? hex;
  try {
    hex = await _secure.read(
      key: kHelioStrapSecureStorageKey,
      iOptions: kHelioStrapIosKeyOptions,
      mOptions: kHelioStrapMacosKeyOptions,
    );
  } catch (_) {
    return null;
  }
  // All 32 characters checked BEFORE parsing: a stored value of the right
  // length with a non-hex pair would throw out of `int.parse` instead of
  // taking the no-key path.
  if (hex == null || !RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(hex)) return null;
  return Uint8List.fromList(
      [for (var i = 0; i < 32; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
}

Uint8List _aesEcb(Uint8List key, Uint8List data, bool encrypt) {
  final c = ECBBlockCipher(AESEngine())..init(encrypt, KeyParameter(key));
  final out = Uint8List(data.length);
  for (var i = 0; i < data.length; i += 16) {
    c.processBlock(data, i, out, i);
  }
  return out;
}

Uint8List _aesEncrypt(Uint8List k, Uint8List d) => _aesEcb(k, d, true);
Uint8List _aesDecrypt(Uint8List k, Uint8List d) => _aesEcb(k, d, false);

/// The outcome of [runHelioHandshake]: either the strap authenticated, or it
/// didn't — with a short machine-readable reason either a session's
/// [BandNote] or a pairing screen's error sentence can be built from.
sealed class HelioHandshakeResult {
  const HelioHandshakeResult(this.rawFrames);

  /// Every raw chunk the strap sent during the handshake, win or lose —
  /// banked the same "capture everything, decide what to do with it later"
  /// way every fetch-channel frame already is, so a session that fails
  /// partway through authentication still leaves something to re-decode.
  final List<Uint8List> rawFrames;
}

class HelioHandshakeOk extends HelioHandshakeResult {
  const HelioHandshakeOk(this.event, List<Uint8List> rawFrames) : super(rawFrames);
  final Huami2021Authenticated event;
}

class HelioHandshakeFailed extends HelioHandshakeResult {
  const HelioHandshakeFailed(this.reason, List<Uint8List> rawFrames) : super(rawFrames);
  final String reason;
}

/// Runs the Huami2021 auth handshake over [link]'s chunked transport
/// (chars 0016/0017) with [authKey]. Shared by [HelioStrapAdapter.run] (a
/// full session) and the pairing screen (which only needs to prove the key
/// works, never touches the fetch channel) — kept in one place so the two
/// callers cannot silently drift apart on how the handshake is actually
/// driven.
Future<HelioHandshakeResult> runHelioHandshake(
  BandLink link,
  Uint8List authKey, {
  required Duration timeout,
}) async {
  final chunkInbox = Inbox<Uint8List>();
  final rawFrames = <Uint8List>[];
  final sub = link.notify(kHuami2021ChunkNotifyChar).listen(
      (r) => chunkInbox.add(Uint8List.fromList(r.$2)),
      onDone: chunkInbox.close,
      onError: (Object _) => chunkInbox.close());
  try {
    final encoder = Huami2021Encoder(encrypt: _aesEncrypt);
    final decoder = Huami2021Decoder(decrypt: _aesDecrypt);
    final auth = Huami2021Auth(authKey, aesEcb: _aesEncrypt);

    Future<bool> sendAuthPayload(List<int> body) async {
      for (final chunk in encoder.encode(kHuami2021AuthEndpoint, body)) {
        if (!await link.write(kHuami2021ChunkWriteChar, chunk)) return false;
      }
      return true;
    }

    if (!await sendAuthPayload(auth.start())) {
      return HelioHandshakeFailed('link_write_failed', rawFrames);
    }

    // ONE deadline for the whole handshake: a strap chattering other
    // notifications more often than [timeout] would otherwise restart the
    // wait forever and hold the shared BLE slot.
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) {
        return HelioHandshakeFailed('timeout', rawFrames);
      }
      final chunk = await chunkInbox.next(left);
      if (chunk == null) return HelioHandshakeFailed('timeout', rawFrames);
      rawFrames.add(chunk);
      final frame = decoder.feed(chunk, sessionKey: null);
      if (frame == null) continue;
      if (frame.needsAck) {
        // Per the chunked-transport spec: any reassembled frame flagged
        // needs-ack gets this written back on the same characteristic,
        // regardless of which endpoint it was for — the spec's own rule is
        // "a failed ack write is logged, not fatal", so a failure here
        // doesn't end the handshake; it's logged and the loop continues.
        final acked = await link.write(
            kHuami2021ChunkWriteChar, huami2021Ack(frame.handle, frame.count));
        if (!acked) link.log('helio_strap: chunk ack write failed.');
      }
      if (frame.endpoint != kHuami2021AuthEndpoint) continue;
      final event = auth.onPayload(frame.payload);
      if (event is Huami2021AuthSendProof) {
        if (!await sendAuthPayload(event.payload)) {
          return HelioHandshakeFailed('link_write_failed', rawFrames);
        }
        continue;
      }
      if (event is Huami2021Authenticated) {
        return HelioHandshakeOk(event, rawFrames);
      }
      if (event is Huami2021AuthFailed) {
        final failure = event.failure;
        return HelioHandshakeFailed(
            switch (failure) {
              WrongAuthKey() => 'wrong_key',
              AuthRejected(:final step, :final status) =>
                'rejected_step${step}_status$status',
              AuthMalformed(:final reason) => 'malformed_$reason',
            },
            rawFrames);
      }
      // Huami2021AuthIgnored: keep waiting.
    }
  } finally {
    await sub.cancel();
  }
}

class HelioStrapAdapter extends BandAdapter {
  /// Wall-clock now, in Unix seconds. Injected so a replay is deterministic.
  final int Function() nowSeconds;

  /// Reads the auth key from secure storage. Injected for testability.
  final Future<Uint8List?> Function() authKeyReader;

  /// How long to wait for the handshake's first reply before giving up.
  final Duration authTimeout;

  /// How long to wait for a fetch round's first reply, and between later
  /// packets of the same round.
  final Duration firstReplyTimeout;
  final Duration quietTimeout;

  /// Detailed recording (night_stream.dart): also read the strap's heart rate
  /// of every second, from [secondHrSince] on. Off: the strap's per-minute
  /// history alone.
  final bool detailed;
  final int? secondHrSince;

  /// Stay connected after the history and bank the strap's acceleration until
  /// this Unix second. Null: end with the history.
  final int? streamUntilSec;

  /// How long the acceleration may go quiet before its run is taken as over
  /// (the strap ends one itself after a minute), and the pause before the next.
  final Duration streamQuiet, streamPause;

  HelioStrapAdapter({
    this.detailed = false,
    this.secondHrSince,
    this.streamUntilSec,
    this.streamQuiet = const Duration(seconds: 2),
    this.streamPause = const Duration(seconds: 1),
    int Function()? nowSeconds,
    Future<Uint8List?> Function()? authKeyReader,
    this.authTimeout = const Duration(seconds: 8),
    this.firstReplyTimeout = const Duration(seconds: 10),
    this.quietTimeout = const Duration(milliseconds: 800),
  })  : nowSeconds = nowSeconds ??
            (() => DateTime.now().millisecondsSinceEpoch ~/ 1000),
        authKeyReader = authKeyReader ?? _defaultAuthKeyReader;

  @override
  BandEntry get entry => kHelioStrap;

  @override
  Map<InputSignal, Duration> get signals => kHelioStrapSignals;

  @override
  Stream<BandEvent> run(BandLink link) async* {
    final key = await authKeyReader();
    if (key == null) {
      yield const BandNote(kHelioNoKeyNote);
      return;
    }

    final dataInbox = Inbox<Uint8List>();
    final subData = link.notify(kHuami2021FetchDataChar).listen(
        (r) => dataInbox.add(Uint8List.fromList(r.$2)),
        onDone: dataInbox.close,
        onError: (Object _) => dataInbox.close());
    final controlInbox = Inbox<Uint8List>();
    final subControl = link.notify(kHuami2021FetchControlChar).listen(
        (r) => controlInbox.add(Uint8List.fromList(r.$2)),
        onDone: controlInbox.close,
        onError: (Object _) => controlInbox.close());

    try {
      final handshake = await runHelioHandshake(link, key, timeout: authTimeout);
      if (handshake.rawFrames.isNotEmpty) {
        yield SampleBatch(const [], raw: handshake.rawFrames);
      }
      if (handshake is HelioHandshakeFailed) {
        yield BandNote(kHelioAuthFailedNote, handshake.reason);
        return;
      }

      // ── authenticated: the fetch channel itself is plaintext ──
      final now = DateTime.fromMillisecondsSinceEpoch(nowSeconds() * 1000);
      // From a local midnight, never mid-day: each day's step total and
      // daily means replace the stored ones (one row per day), so a day the
      // window cut into would overwrite the whole day an earlier sync read.
      final since = DateTime(
          now.year, now.month, now.day - kHelioFetchWindow.inDays);
      // The offset AT `since`, not now's: across a DST change the two
      // differ, and `since`'s wall time sent with now's offset names an
      // instant an hour off the midnight it means.
      final utcOffsetMinutes = since.timeZoneOffset.inMinutes;
      // Replies that belong to no published round (a refused or retried
      // attempt, a stale frame): archived anyway, never decoded.
      final strayRaw = <Uint8List>[];
      var incomplete = false;

      Future<_FetchRound?> fetch(int type) => _fetchOneRound(
          link, controlInbox, dataInbox, type, since, utcOffsetMinutes, now,
          // only these decode off the header date; the rest carry their own
          // timestamps, so a bad header date is harmless for them
          checkStart: type == kHuami2021TypeActivity ||
              type == kHuami2021TypeTemperature ||
              type == kHuami2021TypeStress,
          firstReplyTimeout: firstReplyTimeout,
          quietTimeout: quietTimeout,
          strayRaw: strayRaw,
          onFailed: () => incomplete = true);

      final raw = <Uint8List>[];
      final samples = <NeutralSample>[];
      final steps = <DateTime, int>{};
      final stress = <DateTime, List<num>>{};
      final hrvSdnn = <DateTime, List<num>>{};
      // The strap's own night readings, kept with their times: they are
      // averaged over the night it staged ([nightMeans]), never over a
      // calendar day, which would fold waking hours into a "night" figure.
      final night = <String, List<(int, num)>>{
        'hrv_avg': [],
        'respiration_avg': [],
        'spo2_avg': [],
      };
      // hrv and respiration carry their own absolute second, which nothing
      // else bounds: a corrupt or clock-reset record (0 / 0xFFFFFFFE) would
      // be stored at 1970 or 2106. Same window oura uses.
      bool plausibleSec(int sec) => isPlausibleSec(sec, nowSeconds());
      DateTime dayOf(int ms) {
        final t = DateTime.fromMillisecondsSinceEpoch(ms);
        return DateTime(t.year, t.month, t.day);
      }

      final activity = await fetch(kHuami2021TypeActivity);
      if (activity != null) {
        raw.addAll(activity.raw);
        for (final s in parseHuami2021Activity(activity.bytes, activity.roundStartMs,
            expectedRecordCount: activity.expectedCount)) {
          if (!plausibleSec(s.ms ~/ 1000)) continue;
          if (s.metric == 'hr') {
            final hr = plausibleHrOrNull(s.value.round());
            if (hr == null) continue;
            samples.add(NeutralSample(
                anchor: TimeAnchor.measured, tsEpoch: s.ms ~/ 1000, hr: hr));
          } else if (s.metric == 'steps') {
            final d = dayOf(s.ms);
            steps[d] = (steps[d] ?? 0) + s.value.round();
          }
        }
      }

      final temperature = await fetch(kHuami2021TypeTemperature);
      if (temperature != null) {
        raw.addAll(temperature.raw);
        for (final s in parseHuami2021Temperature(temperature.bytes, temperature.roundStartMs)) {
          if (!plausibleSec(s.ms ~/ 1000)) continue;
          samples.add(NeutralSample(
              anchor: TimeAnchor.measured, tsEpoch: s.ms ~/ 1000, skinTempC: s.value));
        }
      }

      final stressFetch = await fetch(kHuami2021TypeStress);
      if (stressFetch != null) {
        raw.addAll(stressFetch.raw);
        for (final s in parseHuami2021Stress(stressFetch.bytes, stressFetch.roundStartMs)) {
          if (s.value > 100) continue; // 0-100 scale, 0xfe etc is a bad byte
          if (!plausibleSec(s.ms ~/ 1000)) continue;
          (stress[dayOf(s.ms)] ??= []).add(s.value);
        }
      }

      final hrvFetch = await fetch(kHuami2021TypeHrv);
      if (hrvFetch != null) {
        raw.addAll(hrvFetch.raw);
        for (final s in parseHuami2021Hrv(hrvFetch.bytes)) {
          if (s.value > 250) continue; // rmssd ms, not a real reading
          if (!plausibleSec(s.ms ~/ 1000)) continue;
          night['hrv_avg']!.add((s.ms, s.value));
          // The raw reading too, at its own second (PE-1): our readiness
          // takes the night's samples, not the strap's mean of them.
          samples.add(NeutralSample(
              anchor: TimeAnchor.measured,
              tsEpoch: s.ms ~/ 1000,
              deviceRmssdMs: s.value.toDouble()));
        }
      }

      final sdnnFetch = await fetch(kHuami2021TypeHrvSdnn);
      if (sdnnFetch != null) {
        raw.addAll(sdnnFetch.raw);
        for (final s in parseHuami2021HrvSdnn(sdnnFetch.bytes)) {
          if (s.value > 300) continue; // ms, a u32 can hold far more
          if (plausibleSec(s.ms ~/ 1000)) {
            (hrvSdnn[dayOf(s.ms)] ??= []).add(s.value);
          }
        }
      }

      final respFetch = await fetch(kHuami2021TypeRespiratoryRate);
      if (respFetch != null) {
        raw.addAll(respFetch.raw);
        for (final s in parseHuami2021RespiratoryRate(respFetch.bytes)) {
          if (s.value < 4 || s.value > 60) continue; // brpm
          if (!plausibleSec(s.ms ~/ 1000)) continue;
          night['respiration_avg']!.add((s.ms, s.value));
          samples.add(NeutralSample(
              anchor: TimeAnchor.measured,
              tsEpoch: s.ms ~/ 1000,
              deviceRespBrpm: s.value.toDouble()));
        }
      }

      final spo2Fetch = await fetch(kHuami2021TypeSpo2Spot);
      if (spo2Fetch != null) {
        raw.addAll(spo2Fetch.raw);
        for (final s in parseHuami2021Spo2Spot(spo2Fetch.bytes)) {
          night['spo2_avg']!.add((s.ms, s.value)); // nightMeans bounds it
        }
      }
      final spo2SleepFetch = await fetch(kHuami2021TypeSpo2Sleep);
      if (spo2SleepFetch != null) {
        raw.addAll(spo2SleepFetch.raw);
        for (final s in parseHuami2021Spo2Sleep(spo2SleepFetch.bytes)) {
          night['spo2_avg']!.add((s.ms, s.value)); // nightMeans bounds it
        }
      }

      if (samples.isNotEmpty || raw.isNotEmpty) {
        yield SampleBatch(samples, raw: raw);
      }

      // Each section below is fetched, decoded and YIELDED on its own,
      // deliberately not batched into one list collected across the whole
      // session: a `yield` yields what the host already has, so a problem
      // decoding a LATER section (a firmware shape this decoder doesn't
      // expect, say) can never retroactively lose an EARLIER section's
      // already-emitted data. A workout-record crash used to wipe out
      // every scalar fetched before it, and stop sleep from being fetched
      // at all — this structure is what prevents that class of bug, not
      // just the one instance of it that's already been hardened.
      final earlyRows = <Observation>[
        for (final MapEntry(:key, :value) in steps.entries)
          _obs(key, value, unit: 'steps', key: 'steps'),
        for (final MapEntry(:key, :value) in stress.entries)
          _obs(key, _mean(value), vendorKey: 'stress_avg'),
        for (final MapEntry(:key, :value) in hrvSdnn.entries)
          _obs(key, _mean(value), unit: 'ms', vendorKey: 'hrv_sdnn_avg'),
      ];
      if (earlyRows.isNotEmpty) yield VendorScalars(earlyRows);

      // ── PAI ──
      final paiFetch = await fetch(kHuami2021TypePai);
      if (paiFetch != null) {
        final paiRows = <Observation>[];
        for (final p in parseHuami2021Pai(paiFetch.bytes)) {
          if (!plausibleSec(p.ms ~/ 1000)) continue;
          final d = dayOf(p.ms);
          paiRows.add(_obs(d, p.daily, vendorKey: 'pai_daily'));
          paiRows.add(_obs(d, p.total, vendorKey: 'pai_total'));
        }
        if (paiRows.isNotEmpty) yield VendorScalars(paiRows);
        if (paiFetch.raw.isNotEmpty) yield SampleBatch(const [], raw: paiFetch.raw);
      }

      // ── ODI (sleep-apnea) summary ──
      final odiFetch = await fetch(kHuami2021TypeOdiSummary);
      if (odiFetch != null) {
        final odiRows = <Observation>[];
        for (final o in parseHuami2021OdiSummary(odiFetch.bytes)) {
          if (!plausibleSec(o.belongTimeMs ~/ 1000)) continue;
          final d = dayOf(o.belongTimeMs);
          odiRows.add(_obs(d, o.validTimeSec, unit: 's', vendorKey: 'odi_valid_time'));
          if (o.odiRefined != null) {
            odiRows.add(_obs(d, o.odiRefined!, vendorKey: 'odi_refined'));
          }
          if (o.score != null) {
            odiRows.add(_obs(d, o.score!, vendorKey: 'odi_score'));
          }
        }
        if (odiRows.isNotEmpty) yield VendorScalars(odiRows);
        if (odiFetch.raw.isNotEmpty) yield SampleBatch(const [], raw: odiFetch.raw);
      }

      // ── workouts: vendor-attributed summary fields, not yet a `sessions`
      // row (see the file header's known-gap note) ──
      final workoutFetch = await fetch(kHuami2021TypeWorkout);
      if (workoutFetch != null) {
        final workoutRows = <Observation>[];
        for (final w in parseHuami2021Workouts(workoutFetch.bytes)) {
          if (!plausibleSec(w.startMs ~/ 1000)) continue;
          workoutRows.addAll(helioWorkoutObservations(w));
        }
        if (workoutRows.isNotEmpty) yield VendorScalars(workoutRows);
        if (workoutFetch.raw.isNotEmpty) {
          yield SampleBatch(const [], raw: workoutFetch.raw);
        }
      }

      // ── sleep: the strap's own hypnogram ──
      final sleepFetch = await fetch(kHuami2021TypeSleep);
      if (sleepFetch != null) {
        final epochs = <VendorEpoch>[];
        final stageRows = <Observation>[];
        // Only sessions the window holds whole: one begun before `since`
        // is read from `since` on, and its stage minutes and night means
        // would replace the whole night an earlier sync stored.
        final sessions = wholeSessions(parseHuami2021Sleep(sleepFetch.bytes),
            since.millisecondsSinceEpoch,
            untilMs: (nowSeconds() + 300) * 1000);
        for (final session in sessions) {
          _emitSleepSession(session, epochs, stageRows);
        }
        stageRows.addAll(nightMeans(sessions, night));
        if (epochs.isNotEmpty) {
          yield VendorHypnogram('helio_strap', epochs, wholeNights: true);
        }
        if (stageRows.isNotEmpty) yield VendorScalars(stageRows);
        if (sleepFetch.raw.isNotEmpty) {
          yield SampleBatch(const [], raw: sleepFetch.raw);
        }
      }
      if (strayRaw.isNotEmpty) yield SampleBatch(const [], raw: strayRaw);
      if (incomplete) yield const BandNote(kHelioIncompleteNote);

      if (detailed) {
        // Its own cursor, not the window above: two days of seconds would be
        // most of a megabyte over the air on every sync.
        final from = math.max(secondHrSince ?? 0, nowSeconds() - 86400);
        final hr = await _secondHr(link, controlInbox, dataInbox,
            DateTime.fromMillisecondsSinceEpoch(from * 1000), now);
        final rows = [
          for (final (sec, bpm) in hr)
            if (plausibleSec(sec))
              NeutralSample(
                  anchor: TimeAnchor.measured, tsEpoch: sec, hr: bpm),
        ];
        if (rows.isNotEmpty) {
          yield SampleBatch(rows);
          yield VendorScalars(const [],
              cursors: {kHelioSecondHrCursor: '${rows.last.tsEpoch}'});
        }
      }
      final until = streamUntilSec;
      if (until != null && nowSeconds() < until) {
        yield BandNote(kNightStreamNote, !incomplete);
        yield* _streamAccel(link, until);
      }
    } finally {
      await subData.cancel();
      await subControl.cancel();
    }
  }

  /// The strap's heart rate of every second since [since]. Newer firmware
  /// keeps it as plain records, older as compressed blocks and refuses the
  /// type it does not know, so each is asked in turn. Empty when none answered.
  Future<List<(int, int)>> _secondHr(BandLink link, Inbox<Uint8List> control,
      Inbox<Uint8List> data, DateTime since, DateTime now) async {
    for (final type in const [
      kHuami2021TypeSecondHr,
      kHuami2021TypeSecondHrV2,
      kHuami2021TypeSecondHrV1,
    ]) {
      var refused = false;
      final round = await _fetchOneRound(link, control, data, type, since,
          since.timeZoneOffset.inMinutes, now,
          checkStart: false,
          anyCount: type != kHuami2021TypeSecondHr,
          firstReplyTimeout: firstReplyTimeout,
          quietTimeout: quietTimeout,
          strayRaw: [],
          onFailed: () => refused = true);
      if (round == null) {
        if (refused) continue;
        return const []; // nothing newer
      }
      if (type == kHuami2021TypeSecondHr) {
        return parseHuami2021SecondHr(round.bytes);
      }
      try {
        return parseHuami2021SecondHrBlocks(
            Uint8List.fromList(zlib.decode(round.bytes)));
      } catch (e) {
        link.log('helio_strap: per-second heart rate did not unpack.');
        return const [];
      }
    }
    link.log('helio_strap: this firmware keeps no per-second heart rate.');
    return const [];
  }

  /// The strap's acceleration, one mean a second, until [until] or the link
  /// goes. Its seconds are the phone's: a packet is a fraction of a second old.
  Stream<BandEvent> _streamAccel(BandLink link, int until) async* {
    final inbox = Inbox<Uint8List>();
    final sub = link.notify(kHuami2021RawDataChar).listen(
        (r) => inbox.add(Uint8List.fromList(r.$2)),
        onDone: inbox.close,
        onError: (Object _) => inbox.close());
    // The strap answers its control writes only while someone listens.
    final control =
        link.notify(kHuami2021RawControlChar).listen((_) {}, onError: (_) {});
    final seconds = AccelSeconds();
    try {
      for (var empty = 0; empty < 5 && nowSeconds() < until;) {
        for (final w in kHuami2021RawStart) {
          if (!await link.write(kHuami2021RawControlChar, w)) return;
        }
        var got = false;
        while (nowSeconds() < until) {
          final b = await inbox.next(streamQuiet);
          if (b == null) break;
          final g = parseHuami2021RawAccel(b);
          if (g == null) continue;
          got = true;
          final s = seconds.add(nowSeconds(), g);
          if (s != null) yield SampleBatch([s]);
        }
        empty = got ? 0 : empty + 1;
        await Future<void>.delayed(streamPause);
      }
      final last = seconds.take();
      if (last != null) yield SampleBatch([last]);
      await link.write(kHuami2021RawControlChar, kHuami2021RawStop);
    } finally {
      await sub.cancel();
      await control.cancel();
    }
  }

  static void _emitSleepSession(
    Huami2021SleepSession session,
    List<VendorEpoch> epochs,
    List<Observation> rows,
  ) {
    if (session.isNap) {
      final asleep = session.stages
          .where((s) => s.type != kHuami2021StageAwake)
          .fold(0, (sum, s) => sum + ((s.endMs - s.startMs) ~/ 60000));
      if (asleep > 0) {
        rows.add(Observation(
          at: DateTime.fromMillisecondsSinceEpoch(session.sessionStartMs),
          sourceKind: ObservationSource.vendor,
          vendorKey: 'nap_min',
          value: asleep,
          unit: 'min',
          attribution: kHelioStrapAttribution,
        ));
      }
      return;
    }
    // The night's wake date: a night begun at 23:00 is the next day's.
    final dayStamp =
        _wakeDate(_nightSpan(session)?.$2 ?? session.sessionStartMs);
    for (final stage in session.stages) {
      final name = _stageName(stage.type);
      if (name != null && stage.endMs > stage.startMs) {
        epochs.add(VendorEpoch(stage.startMs ~/ 1000, stage.endMs ~/ 1000, name));
      }
    }
    for (final entry in <String, int>{
      'rem': session.remMin,
      'light': session.lightMin,
      'deep': session.deepMin,
      'wake': session.wakeMin,
    }.entries) {
      rows.add(Observation(
        at: dayStamp,
        sourceKind: ObservationSource.vendor,
        vendorKey: 'sleep_${entry.key}_min',
        value: entry.value,
        unit: 'min',
        attribution: kHelioStrapAttribution,
      ));
    }
  }

  /// A strap timestamp [sec] that is past 2023 and no more than 5 min ahead
  /// of [nowSec]; anything else is a bad strap clock and is dropped.
  @visibleForTesting
  static bool isPlausibleSec(int sec, int nowSec) =>
      sec >= 1700000000 && sec <= nowSec + 300;

  /// [sessions] that start at or after [sinceMs] (first stage, else the
  /// session start): the ones a fetch from [sinceMs] holds whole. With
  /// [untilMs], one that ends after it (a strap clock ahead) is dropped too.
  @visibleForTesting
  static List<Huami2021SleepSession> wholeSessions(
          List<Huami2021SleepSession> sessions, int sinceMs,
          {int? untilMs}) =>
      [
        for (final s in sessions)
          if ((_nightSpan(s)?.$1 ?? s.sessionStartMs) >= sinceMs &&
              (untilMs == null ||
                  (_nightSpan(s)?.$2 ?? s.sessionStartMs) <= untilMs))
            s,
      ];

  /// The strap's own mean of each reading in [samples] (vendor key ->
  /// (epoch ms, value)) over each night it staged, stamped on the night's
  /// wake date, the day our day model files that night under. A reading
  /// outside every staged night is dropped, and a night with none gets no
  /// row: absent, never a calendar-day mean standing in for the night's.
  @visibleForTesting
  static List<Observation> nightMeans(
    List<Huami2021SleepSession> sessions,
    Map<String, List<(int, num)>> samples,
  ) {
    final rows = <Observation>[];
    for (final session in sessions) {
      if (session.isNap) continue;
      final span = _nightSpan(session);
      if (span == null) continue;
      final (start, end) = span;
      for (final MapEntry(:key, :value) in samples.entries) {
        final inNight = [
          for (final (ms, v) in value)
            if (ms >= start && ms < end) v,
        ];
        if (inNight.isEmpty) continue;
        rows.add(_obs(_wakeDate(end), _mean(inNight),
            unit: _nightUnit[key], vendorKey: key));
      }
    }
    return rows;
  }

  static const Map<String, String> _nightUnit = {
    'hrv_avg': 'ms',
    'respiration_avg': 'breaths/min',
    'spo2_avg': '%',
  };

  /// First stage start to last stage end, epoch ms; null with no stages.
  static (int, int)? _nightSpan(Huami2021SleepSession session) {
    if (session.stages.isEmpty) return null;
    var start = session.stages.first.startMs, end = session.stages.first.endMs;
    for (final st in session.stages) {
      if (st.startMs < start) start = st.startMs;
      if (st.endMs > end) end = st.endMs;
    }
    return end > start ? (start, end) : null;
  }

  static DateTime _wakeDate(int endMs) {
    final t = DateTime.fromMillisecondsSinceEpoch(endMs);
    return DateTime(t.year, t.month, t.day);
  }

  static String? _stageName(int type) => switch (type) {
        kHuami2021StageAwake => 'wake',
        kHuami2021StageLight => 'light',
        kHuami2021StageDeep => 'deep',
        kHuami2021StageRem => 'rem',
        _ => null,
      };

  static double _mean(List<num> v) =>
      v.fold<double>(0, (s, x) => s + x) / v.length;

  static Observation _obs(DateTime day, num value,
          {String? unit, String? key, String? vendorKey}) =>
      Observation(
        at: day,
        sourceKind: ObservationSource.vendor,
        key: key,
        vendorKey: vendorKey,
        value: value,
        unit: unit,
        attribution: kHelioStrapAttribution,
      );
}

/// One completed fetch round's accumulated bytes, raw frames (for
/// `raw_archive`), and the round's own `roundStart` (for the record types
/// that need it — activity, stress, temperature).
class _FetchRound {
  const _FetchRound(this.bytes, this.raw, this.roundStart, this.expectedCount);
  final Uint8List bytes;
  final List<Uint8List> raw;
  final DateTime roundStart;
  /// The start reply's own announced record/byte count — for type 0x01,
  /// passed to [parseHuami2021Activity] so it never has to guess at the
  /// 4-byte-vs-8-byte record size (see that function's own doc for why the
  /// guess is unsafe).
  final int expectedCount;
  int get roundStartMs => roundStart.millisecondsSinceEpoch;
}

/// One start -> send -> data -> end -> ack round for [type], with up to 2
/// retries on a counter gap or a byte-count mismatch (per the spec's
/// documented retry policy). Returns null on "nothing to send", a refused
/// start, or exhausted retries.
Future<_FetchRound?> _fetchOneRound(
  BandLink link,
  Inbox<Uint8List> controlInbox,
  Inbox<Uint8List> dataInbox,
  int type,
  DateTime since,
  int utcOffsetMinutes,
  DateTime now, {
  required Duration firstReplyTimeout,
  required Duration quietTimeout,
  required List<Uint8List> strayRaw,
  required void Function() onFailed,
  required bool checkStart,
  bool anyCount = false,
}) async {
  for (var attempt = 0; attempt <= 2; attempt++) {
    // A frame that arrived late for an EARLIER round (a previous type, or
    // a previous attempt at this same type) must never be read as part of
    // THIS round — drain both channels before this round's first write.
    controlInbox.drain();
    dataInbox.drain();
    if (!await link.write(kHuami2021FetchControlChar,
        huami2021FetchStartRequest(type, since, utcOffsetMinutes))) {
      onFailed();
      return null;
    }
    // The start reply, skipping stale control frames (a late end reply of
    // the previous round can still land after the drain) until one parses
    // or the reply window closes.
    final deadline = DateTime.now().add(firstReplyTimeout);
    Uint8List? startFrame;
    Huami2021FetchStart? start;
    while (start == null) {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) break;
      startFrame = await controlInbox.next(left);
      if (startFrame == null) break;
      start = parseHuami2021FetchStart(startFrame);
      if (start == null) strayRaw.add(startFrame);
    }
    if (start == null || startFrame == null) {
      onFailed();
      return null;
    }
    // Status ok but a zeroed or out-of-range header date: the protocol reports
    // that as not ok. Payload-dated types carry their own timestamps, so their
    // header date is irrelevant and the round still decodes; every other type
    // is acked and dropped. Any other bad status is a real failure.
    final badDate = !start.ok && start.status == 0x01;
    if (!start.ok && !(badDate && !checkStart)) {
      strayRaw.add(startFrame);
      if (badDate &&
          await link.write(kHuami2021FetchControlChar, kHuami2021FetchAckKeep)) {
        return null;
      }
      onFailed();
      return null;
    }
    if (start.expected <= 0) {
      // Confirmed empty: the strap has nothing for this type. Not a failure.
      strayRaw.add(startFrame);
      await link.write(kHuami2021FetchControlChar, kHuami2021FetchAckKeep);
      return null;
    }

    // A zeroed or corrupt date parses to 1970; nothing real starts before
    // the window, and nothing real starts far in the future (a corrupt year
    // parses fine). A day of slack each side covers tz rounding and strap
    // clock drift. Ack and drop the round.
    if (checkStart &&
        (start.roundStart.isBefore(since.subtract(const Duration(days: 1))) ||
            start.roundStart.isAfter(now.add(const Duration(days: 1))))) {
      strayRaw.add(startFrame);
      if (!await link.write(kHuami2021FetchControlChar, kHuami2021FetchAckKeep)) {
        onFailed();
      }
      return null;
    }

    if (!await link.write(kHuami2021FetchControlChar, kHuami2021FetchSendData)) {
      strayRaw.add(startFrame);
      onFailed();
      return null;
    }

    final buffer = Huami2021FetchBuffer();
    final rawFrames = <Uint8List>[startFrame];
    var timeout = firstReplyTimeout;
    while (true) {
      final packet = await dataInbox.next(timeout);
      if (packet == null) break; // quiet: assume the round-end reply follows
      rawFrames.add(packet);
      buffer.add(packet);
      timeout = quietTimeout;
      if (!buffer.ok) break;
    }

    final endFrame = await controlInbox.next(firstReplyTimeout);
    if (endFrame != null) rawFrames.add(endFrame);
    final endStatus = endFrame == null ? null : parseHuami2021FetchRoundEnd(endFrame);

    final countOk = buffer.ok &&
        endStatus != null &&
        // A compressed round announces its unpacked size.
        (anyCount ||
            huami2021FetchCountMatches(
                type, start.expected, buffer.bytes.length));
    if (!countOk) {
      // ack(keep), discard, retry same cursor. The replies are archived,
      // not decoded.
      strayRaw.addAll(rawFrames);
      await link.write(kHuami2021FetchControlChar, kHuami2021FetchAckKeep);
      continue;
    }

    await link.write(kHuami2021FetchControlChar, kHuami2021FetchAckKeep);
    return _FetchRound(buffer.bytes, rawFrames, start.roundStart, start.expected);
  }
  onFailed();
  return null;
}

/// The single instance. Holds no per-strap state.
final HelioStrapAdapter kHelioStrapAdapter = HelioStrapAdapter();
