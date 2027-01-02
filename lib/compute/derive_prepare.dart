import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;

import '../ble/adapters/signals.dart';
import '../data/coverage_resolver.dart';
import 'substrate.dart';
import 'substrate_retention.dart';
import 'substrate_union.dart';
import 'vendor_sleep.dart';

class PreparedDerivationDay {
  final String date;
  final int endSec;
  final double confidence;
  final List<String> flags;
  final Map<String, dynamic> sleepJson;
  final List<String> hypnoStages;
  final int sleepOnsetSec;
  final int sleepOffsetSec;
  final String sleepSource;

  /// Captured before staging so the cache and bundle worker use one choice.
  final bool useHmmStages;
  final Substrate daySub;
  final Substrate sleepSub;

  /// Same as [daySub] but extended [napBoundaryBufferSec] past the calendar
  /// end — a nap/secondary-sleep block that starts before midnight and runs
  /// past it was being silently bisected at the exact day boundary (each half
  /// falling under the 20-min floor and vanishing from BOTH days). Only nap
  /// detection reads this wider slice; every other day-scoped calc keeps using
  /// the strict [daySub] so steps/wear/activity are never double-counted.
  final Substrate napSub;

  /// TONIGHT's sleep: the main sleep of the NEXT day when it began before this
  /// day ended (bed at 22:00, the night ends tomorrow), epoch seconds, 0 when
  /// there is none or it is not known yet. This day's own window is the night
  /// that ended this morning, so without this the hours asleep before
  /// midnight count as waking time (strain, daytime HRV, the HR dip) and can
  /// be booked again as a nap.
  final int tonightSleepOnsetSec;
  final int tonightSleepOffsetSec;

  /// Whole clock minutes (`epochSec ~/ 60`) of tonight's sleep scored asleep,
  /// from the same row as the window above. Empty for a band with no step
  /// counter.
  final Set<int> tonightAsleepMinutes;

  /// Waking HR of the day before this sleep, the HR dip's baseline
  /// (hr_dip_baseline.dart). Empty when there is none.
  final List<int> dipBaselineHr;

  /// The next day is being derived in this same pass and has no stored
  /// window yet, so tonight's sleep is unknown only for now. Such a day is not
  /// finalized this pass: the next pass reads the window and locks it then.
  final bool tonightPending;

  /// M5: the resolved exclusive-owner spans, one entry per anchor signal
  /// (`hr1Hz`, `rrIntervals`), over the union window `_prepareTargetDay`
  /// resolved once. Empty (never populated) on the import path — a bulk
  /// import has no `device_coverage` rows to resolve, and the masking call
  /// site treats a missing signal key the same way an empty-table single-
  /// device install does: one full-window span owned by the primary.
  ///
  /// NOT threaded through `toJson`/`fromJson` — see the ponytail note below.
  final Map<InputSignal, List<OwnedSpan>> ownership;

  /// M5: the priority order ACTUALLY USED to resolve [ownership], with
  /// `_prepareTargetDay`'s empty-table fallback already applied. Carried
  /// rather than re-read at stamp time: the day's `priority_hash` must name
  /// the order the day derived under, and a user reordering the editor mid-
  /// derive would otherwise have the stamp record an order no output used.
  /// Empty on the import path, exactly like [ownership].
  ///
  /// NOT threaded through `toJson`/`fromJson`, same reason as [ownership].
  final Map<InputSignal, List<String>> priority;

  const PreparedDerivationDay({
    required this.date,
    required this.endSec,
    required this.confidence,
    required this.flags,
    required this.sleepJson,
    required this.hypnoStages,
    required this.sleepOnsetSec,
    required this.sleepOffsetSec,
    required this.daySub,
    required this.sleepSub,
    Substrate? napSub,
    this.sleepSource = 'auto',
    this.useHmmStages = false,
    this.tonightSleepOnsetSec = 0,
    this.tonightSleepOffsetSec = 0,
    this.tonightAsleepMinutes = const {},
    this.tonightPending = false,
    this.dipBaselineHr = const [],
    this.ownership = const {},
    this.priority = const {},
  }) : napSub = napSub ?? daySub;

  Map<String, dynamic> toJson() => {
    'date': date,
    'end_sec': endSec,
    'confidence': confidence,
    'flags': flags,
    'sleep_json': sleepJson,
    'hypno_stages': hypnoStages,
    'sleep_onset_sec': sleepOnsetSec,
    'sleep_offset_sec': sleepOffsetSec,
    'sleep_source': sleepSource,
    if (useHmmStages) 'use_hmm_stages': true,
    'day_sub': daySub.toJson(),
    'sleep_sub': sleepSub.toJson(),
    'nap_sub': napSub.toJson(),
    'tonight_sleep_onset_sec': tonightSleepOnsetSec,
    'tonight_sleep_offset_sec': tonightSleepOffsetSec,
    'tonight_asleep_minutes': tonightAsleepMinutes.toList(),
    'tonight_pending': tonightPending,
    'dip_baseline_hr': dipBaselineHr,
    // ponytail: `ownership` is NOT round-tripped here. Grepped for real
    // callers of PreparedDerivationDay.toJson()/fromJson() outside this file
    // — none exist (only `candidate.toPreparedDay(...)` at
    // derivation_engine.dart constructs one, and it is consumed directly,
    // never serialized). Add JSON threading if a real caller appears.
  };

  static PreparedDerivationDay fromJson(Map<String, dynamic> m) {
    List<String> strs(String k) =>
        ((m[k] as List?) ?? const []).map((e) => e.toString()).toList();
    final daySub = Substrate.fromJson(
      ((m['day_sub'] as Map?) ?? const {}).cast<String, dynamic>(),
    );
    return PreparedDerivationDay(
      date: m['date'] as String? ?? '',
      endSec: (m['end_sec'] as num?)?.toInt() ?? 0,
      confidence: (m['confidence'] as num?)?.toDouble() ?? 0,
      flags: strs('flags'),
      sleepJson: ((m['sleep_json'] as Map?) ?? const {})
          .cast<String, dynamic>(),
      hypnoStages: strs('hypno_stages'),
      sleepOnsetSec: (m['sleep_onset_sec'] as num?)?.toInt() ?? 0,
      sleepOffsetSec: (m['sleep_offset_sec'] as num?)?.toInt() ?? 0,
      useHmmStages: m['use_hmm_stages'] == true,
      sleepSource: m['sleep_source'] as String? ?? 'auto',
      dipBaselineHr: ((m['dip_baseline_hr'] as List?) ?? const [])
          .map((e) => (e as num).toInt())
          .toList(),
      tonightSleepOnsetSec:
          (m['tonight_sleep_onset_sec'] as num?)?.toInt() ?? 0,
      tonightSleepOffsetSec:
          (m['tonight_sleep_offset_sec'] as num?)?.toInt() ?? 0,
      tonightAsleepMinutes: {
        for (final k in (m['tonight_asleep_minutes'] as List?) ?? const [])
          (k as num).toInt(),
      },
      tonightPending: m['tonight_pending'] == true,
      daySub: daySub,
      sleepSub: Substrate.fromJson(
        ((m['sleep_sub'] as Map?) ?? const {}).cast<String, dynamic>(),
      ),
      napSub: m['nap_sub'] is Map
          ? Substrate.fromJson((m['nap_sub'] as Map).cast<String, dynamic>())
          : daySub,
    );
  }
}

/// How far past a day's calendar end nap detection is allowed to look, so a
/// nap/secondary-sleep block spanning midnight is seen whole by the day it
/// started on. Naps starting inside this buffer belong to tomorrow, which
/// sees them anyway in its own regular (unbuffered) window.
///
/// That buffer stops the day that OWNS the nap from bisecting it, but it does
/// NOT by itself stop the double-count: tomorrow re-detects the post-midnight
/// remainder as a fresh bout starting at index 0 of its own window. See
/// [napLeadingEdgeContiguitySec] for the guard that drops it.
const int napBoundaryBufferSec = 3 * 3600;

/// How close a day's first sample must be to local midnight for the record to
/// count as CONTIGUOUS into the day boundary.
///
/// Within this tolerance, a nap bout beginning at the very first sample is the
/// tail of one yesterday already saw (through [napBoundaryBufferSec]) and
/// emitted whole, so today must not count it again. Beyond it there is a real
/// recording gap at the boundary — yesterday's detector broke on that same
/// discontinuity and dropped the bout too, so today is its only chance to be
/// counted at all.
const int napLeadingEdgeContiguitySec = 60;

class PreparedDerivationPayload {
  final int dataNowSec;
  final List<PreparedDerivationDay> days;

  const PreparedDerivationPayload({
    required this.dataNowSec,
    required this.days,
  });

  Map<String, dynamic> toJson() => {
    'data_now_sec': dataNowSec,
    'days': [for (final day in days) day.toJson()],
  };

  static PreparedDerivationPayload fromJson(Map<String, dynamic> m) {
    final rows = ((m['days'] as List?) ?? const []);
    return PreparedDerivationPayload(
      dataNowSec: (m['data_now_sec'] as num?)?.toInt() ?? 0,
      days: [
        for (final row in rows)
          PreparedDerivationDay.fromJson(
            ((row as Map?) ?? const {}).cast<String, dynamic>(),
          ),
      ],
    );
  }
}

class SleepSessionCandidate {
  final String dayId;
  final double confidence;
  final List<String> flags;
  final Map<String, dynamic> sleepJson;
  final List<String> hypnoStages;
  final int sleepOnsetSec;
  final int sleepOffsetSec;
  final String sleepSource;

  /// Staged off a paired device's records, not the primary band's rows: such
  /// a night is re-staged rather than served or kept from the cache.
  final bool deviceNight;

  /// The paired device whose records staged a [deviceNight], when known.
  final String? deviceId;

  /// An HR-led night ('auto_fallback') whose dip was still going when the
  /// record ran out: a guess made mid-sync, not a night that was seen to end.
  final bool openEnded;

  const SleepSessionCandidate({
    required this.dayId,
    required this.confidence,
    required this.flags,
    required this.sleepJson,
    required this.hypnoStages,
    required this.sleepOnsetSec,
    required this.sleepOffsetSec,
    this.sleepSource = 'auto',
    this.deviceNight = false,
    this.deviceId,
    this.openEnded = false,
  });

  bool get present => sleepJson['tst_sec'] != null;

  Map<String, dynamic> toJson() => {
    'day_id': dayId,
    'confidence': confidence,
    'flags': flags,
    'sleep_json': sleepJson,
    'hypno_stages': hypnoStages,
    'sleep_onset_sec': sleepOnsetSec,
    'sleep_offset_sec': sleepOffsetSec,
    'sleep_source': sleepSource,
    if (deviceNight) 'device_night': true,
    if (deviceId != null) 'device_id': deviceId,
    if (openEnded) 'open_ended': true,
  };

  static SleepSessionCandidate fromJson(Map<String, dynamic> m) {
    List<String> strs(String k) =>
        ((m[k] as List?) ?? const []).map((e) => e.toString()).toList();
    return SleepSessionCandidate(
      dayId: m['day_id']?.toString() ?? '',
      confidence: (m['confidence'] as num?)?.toDouble() ?? 0,
      flags: strs('flags'),
      sleepJson: ((m['sleep_json'] as Map?) ?? const {}).cast<String, dynamic>(),
      hypnoStages: strs('hypno_stages'),
      sleepOnsetSec: (m['sleep_onset_sec'] as num?)?.toInt() ?? 0,
      sleepOffsetSec: (m['sleep_offset_sec'] as num?)?.toInt() ?? 0,
      sleepSource: m['sleep_source'] as String? ?? 'auto',
      deviceNight: m['device_night'] == true,
      deviceId: m['device_id'] as String?,
      openEnded: m['open_ended'] == true,
    );
  }

  static SleepSessionCandidate absent(String dayId) => SleepSessionCandidate(
    dayId: dayId,
    confidence: 0,
    flags: const ['NO_SLEEP_DETECTED'],
    sleepJson: const {},
    hypnoStages: const [],
    sleepOnsetSec: 0,
    sleepOffsetSec: 0,
    sleepSource: 'none',
  );

  PreparedDerivationDay toPreparedDay({
    required Substrate daySub,
    required Substrate sleepSub,
    Substrate? napSub,
    int tonightSleepOnsetSec = 0,
    int tonightSleepOffsetSec = 0,
    Set<int> tonightAsleepMinutes = const {},
    bool tonightPending = false,
    bool useHmmStages = false,
    List<int> dipBaselineHr = const [],
    Map<InputSignal, List<OwnedSpan>> ownership = const {},
    Map<InputSignal, List<String>> priority = const {},
  }) => PreparedDerivationDay(
    date: dayId,
    // `endSec` is what the engine anchors FINALIZATION on
    // (`endSec + 48 h < dataNowSec` ⇒ lock). An empty substrate used to yield
    // endSec = 0, which makes that comparison unconditionally true — so a day
    // whose raw has been pruned (retention is `rawRetentionDays`) derived an
    // all-absent bundle and wrote it FINALIZED over the good historical row,
    // permanently. With no data, fall back to the day's real calendar end so an
    // empty result is aged exactly like a real one.
    endSec: daySub.lastTs != null
        ? daySub.lastTs! + 1
        : localNextMidnightSecForDayLabel(dayId),
    confidence: confidence,
    flags: flags,
    sleepJson: sleepJson,
    hypnoStages: hypnoStages,
    sleepOnsetSec: sleepOnsetSec,
    sleepOffsetSec: sleepOffsetSec,
    sleepSource: sleepSource,
    useHmmStages: useHmmStages,
    daySub: daySub,
    napSub: napSub,
    sleepSub: sleepSub,
    tonightSleepOnsetSec: tonightSleepOnsetSec,
    tonightSleepOffsetSec: tonightSleepOffsetSec,
    tonightAsleepMinutes: tonightAsleepMinutes,
    tonightPending: tonightPending,
    dipBaselineHr: dipBaselineHr,
    ownership: ownership,
    priority: priority,
  );
}

/// Local midnight at the START OF THE NEXT day for a `YYYY-MM-DD` day label.
///
/// `DateTime(y, m, d + 1)` normalizes the overflow itself and
/// `millisecondsSinceEpoch` respects local DST rules, so this is correct on the
/// two 23 h/25 h days a year — unlike `startOfDay + 86400`.
int localNextMidnightSecForDayLabel(String dayId) {
  final d = DateTime.tryParse(dayId);
  if (d == null) return 0;
  return DateTime(d.year, d.month, d.day + 1).millisecondsSinceEpoch ~/ 1000;
}

void derivationPrepareWorker(SendPort mainSendPort) {
  final port = ReceivePort();
  final state = _PrepareAccumulator();
  String? targetDay;
  var mode = 'prepared_day';
  SubstrateUnionWindow? unionWindow;
  var loadFrom = 0, loadTo = -1;
  Map<InputSignal, List<OwnedSpan>> loadOwnership = const {};
  mainSendPort.send(port.sendPort);

  void handle(Object? message) {
    if (message is! Map) return;
    final type = message['type'];
    if (type == 'page') {
      final frames = ((message['frames'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList();
      final rr = ((message['rr'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList();
      // A page with beats but NO frames is a real page, not an empty one — see
      // addDecodedPage. Only a page with neither is a raw-hex page.
      if (frames.isNotEmpty || rr.isNotEmpty) {
        state.addDecodedPage(frames, rr);
        return;
      }
      final hexes = ((message['hexes'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList();
      state.addRawPage(hexes);
      return;
    }
    if (type == 'config') {
      targetDay = message['target_day']?.toString();
      final cfgMode = message['mode']?.toString();
      if (cfgMode != null && cfgMode.isNotEmpty) mode = cfgMode;
      state.retain = message['retain'] == true;
      unionWindow = message['union_window'] as SubstrateUnionWindow?;
      loadFrom = message['load_from'] as int? ?? 0;
      loadTo = message['load_to'] as int? ?? -1;
      loadOwnership = message['ownership'] as Map<InputSignal, List<OwnedSpan>>? ?? const {};
      return;
    }
    if (type == 'seed') {
      state.seed(message);
      return;
    }
    if (type == 'finish') {
      try {
        final substrate = state.buildSubstrate();
        if (mode == 'substrate') {
          final extras = state.retainable ? state.retainExtras() : null;
          final request = unionWindow;
          final window = request == null || extras == null ? null :
              cutSubstrateUnion(RetainedSubstrate(version: 0, context: '',
                revisions: const {}, sub: substrate, extras: extras, cut: loadFrom,
                from: loadFrom, to: loadTo, ownership: loadOwnership),
                request.from, request.to, request.ownership,
                retainMetadata: false)?.sub;
          mainSendPort.send({
            'type': 'result',
            'kind': 'substrate',
            'payload': substrate.toJson(),
            'retain': ?extras,
            if (window != null) 'union_window': window.toJson(),
          });
        } else {
          final payload = prepareDerivationPayload(
            substrate,
            targetDay: targetDay,
          );
          mainSendPort.send({
            'type': 'result',
            'kind': 'prepared_day',
            'payload': payload.toJson(),
          });
        }
      } finally {
        port.close();
      }
    }
  }

  // EVERY branch is guarded, not just 'finish'. A throw inside the 'page'
  // handler (a malformed SQLite row reaching one of the numeric reads) used to
  // kill this worker silently: the only error report lived in the 'finish'
  // branch, so the main side awaited a Completer that could never complete —
  // `_running` stayed true and DerivationEngine's scheduler never drained
  // again, i.e. ALL derivation was dead until app restart. Now any failure is
  // reported back and the port is closed so the isolate exits.
  port.listen((message) {
    try {
      handle(message);
    } catch (e, st) {
      mainSendPort.send({'type': 'error', 'error': '$e\n$st'});
      port.close();
    }
  });
}

/// One decoded page + its beats through the accumulator, the way the worker
/// feeds it. Exists so the page seam — the `beat_ts_ms` coalesce and the
/// frame/beat union — is testable without spinning an isolate, and for a day
/// read back from the archive (stress_archive_fill.dart).
Substrate substrateFromDecodedPage(
  List<Map<String, dynamic>> frames,
  List<Map<String, dynamic>> rrRows,
) => (_PrepareAccumulator()..addDecodedPage(frames, rrRows)).buildSubstrate();

@visibleForTesting
PreparedDerivationPayload prepareDerivationPayload(
  Substrate sub, {
  String? targetDay,
  SleepWindowOverride? override,
  List<({int startSec, int endSec, String dayKey})> priorSleep = const [],
  List<VendorNight> vendorNights = const [],
  bool skipUnusedDays = false,
  ana.CardioRowCache? rowCache,
  bool recordTargetOnly = false,
  // False for a caller that reads only the night, not the day's samples.
  bool keepDaySlices = true,
}) {
  if (sub.isEmpty || sub.lastTs == null) {
    return const PreparedDerivationPayload(dataNowSec: 0, days: []);
  }
  final days = <PreparedDerivationDay>[];
  for (final day in calendarDays(
    sub,
    rowCache: rowCache,
    recordTargetOnly: recordTargetOnly,
    override: override,
    targetDay: targetDay,
    skipUnusedDays: skipUnusedDays,
    priorSleep: priorSleep,
    vendorNights: vendorNights,
  )) {
    if (targetDay != null && day.date != targetDay) continue;
    final daySub = keepDaySlices
        ? sub.slice(day.startSec, day.endSec)
        : Substrate.empty;
    final napSub = keepDaySlices
        ? sub.slice(day.startSec, day.endSec + napBoundaryBufferSec)
        : Substrate.empty;
    final sleepSub = day.hasSleep
        ? sub.sliceIdx(day.sleepLoIdx, day.sleepHiIdx)
        : Substrate.empty;
    final hypno = day.sleep.stages4.isNotEmpty
        ? List<String>.from(day.sleep.stages4)
        : <String>[
            for (final s in day.sleep.stages)
              s == ana.SleepStage.wake
                  ? 'wake'
                  : (s == ana.SleepStage.rem ? 'rem' : 'light'),
          ];
    final win = day.sleep.window;
    final onsetSec = win == null
        ? 0
        : (win.onsetMs != null
              ? (win.onsetMs! / 1000).round()
              : (sleepSub.firstTs ?? 0));
    final offsetSec = win == null
        ? 0
        : (win.offsetMs != null
              ? (win.offsetMs! / 1000).round() + 1
              : ((sleepSub.lastTs ?? -1) + 1));
    days.add(
      PreparedDerivationDay(
        date: day.date,
        endSec: day.endSec,
        confidence: day.confidence,
        flags: List<String>.from(day.flags),
        sleepJson: day.sleep.toJson(),
        hypnoStages: hypno,
        sleepOnsetSec: onsetSec,
        sleepOffsetSec: offsetSec,
        sleepSource: day.sleepSource,
        daySub: daySub,
        sleepSub: sleepSub,
        napSub: napSub,
      ),
    );
  }
  return PreparedDerivationPayload(dataNowSec: sub.lastTs!, days: days);
}

SleepSessionCandidate prepareSleepSessionCandidate(
  Substrate sub, {
  required String targetDay,
  SleepWindowOverride? override,
  List<({int startSec, int endSec, String dayKey})> priorSleep = const [],
  List<VendorNight> vendorNights = const [],
  bool skipUnusedDays = false,
  ana.CardioRowCache? rowCache,
  bool recordTargetOnly = false,
}) {
  // An UNCLAIMED device night (our rows saw under half of it) ending today IS
  // the night: above our detection, below the user's word. It never reaches
  // calendarDays, whose gates all measure it against data we do not have —
  // and with no rows at all there would be no day there to gate.
  final claimed = <VendorNight>[];
  for (final n in vendorNights) {
    if (override == null &&
        n.epochs.isNotEmpty &&
        localDateLabel(n.offsetSec) == targetDay &&
        vendorNightUnclaimed(n, sub.tsSec)) {
      if (vendorNightRejection(n,
              dataStartSec: 0, dataEndSec: 0, ours: null, unclaimed: true) ==
          null) {
        final seg = vendorOnlySegmentation(n);
        final win = seg.window;
        if (seg.present && win != null) {
          return SleepSessionCandidate(
            dayId: targetDay,
            confidence: seg.confidence,
            flags: [if (n.source == kRawNightSource) kRawNightFlag],
            sleepJson: seg.toJson(),
            hypnoStages: List<String>.from(seg.stages4),
            sleepOnsetSec: (win.onsetMs! / 1000).round(),
            sleepOffsetSec: (win.offsetMs! / 1000).round() + 1,
            // A night we staged ourselves off a ring's records
            // (inputs/ultrahuman_inputs.dart) is ours, not the device's.
            // Our HR-led window alone is the HR fallback's night.
            sleepSource: switch (n.source) {
              kOurRingNightSource || kRawNightSource => 'auto',
              kHrWindowNightSource => 'auto_fallback',
              _ => 'vendor_staged',
            },
            deviceNight: true,
            deviceId: n.deviceId,
          );
        }
      }
      continue;
    }
    claimed.add(n);
  }
  final payload = prepareDerivationPayload(sub,
      rowCache: rowCache,
      recordTargetOnly: recordTargetOnly,
      keepDaySlices: false,
      targetDay: targetDay,
      override: override,
      skipUnusedDays: skipUnusedDays,
      priorSleep: priorSleep,
      vendorNights: claimed);
  if (payload.days.isEmpty) return SleepSessionCandidate.absent(targetDay);
  final day = payload.days.first;
  return SleepSessionCandidate(
    dayId: day.date,
    confidence: day.confidence,
    flags: day.flags,
    sleepJson: day.sleepJson,
    hypnoStages: day.hypnoStages,
    sleepOnsetSec: day.sleepOnsetSec,
    sleepOffsetSec: day.sleepOffsetSec,
    sleepSource: day.sleepSource,
    openEnded: day.sleepSource == 'auto_fallback' &&
        sub.lastTs! - day.sleepOffsetSec <= ana.kUnfinishedNightEdgeSec,
  );
}

class _PrepareAccumulator {
  final List<int> tsSec = [];
  final List<int> hr = [];
  final List<double> rrTsMs = [];
  final List<double> rrMs = [];
  final List<double> ax = [];
  final List<double> ay = [];
  final List<double> az = [];
  final List<int> spo2Red = [];
  final List<int> spo2Ir = [];
  final List<int> skinTemp = [];
  final List<int> skinContact = [];

  /// Gen5 on-chip cumulative step counter, `-1` = the record carried none.
  /// See [Substrate.stepCount] for why the sentinel is not 0.
  final List<int> stepCount = [];
  final List<int> hrValid = [];
  final List<int> bandSleepState = [];

  /// The DISTINCT non-null `device_family` stamps seen across every page fed in
  /// (see [Substrate.deviceFamily]). Exactly one ⇒ that is the substrate's
  /// family. Zero (nothing stamped: pre-v41 rows, imports, the raw-hex replay
  /// path) or more than one (the athlete changed straps inside this window) ⇒
  /// null, i.e. UNKNOWN, and per-family metrics refuse. Cheaper than a
  /// per-second array and it answers the only question anyone asks.
  ///
  /// WHAT THIS DOES NOT CATCH, and cannot today: a change of UNIT within one
  /// family. A warranty-replacement WHOOP 4 stamps `gen4` exactly like the one
  /// it replaced, so the singleton test passes and one thermistor calibration
  /// is applied across two physical units' ADC counts — `skin_temp_raw` then
  /// gets z-scored straight across the seam. Nothing on a `decoded_onehz` row
  /// distinguishes two units: `counter` is flash-local and resets on reboot,
  /// and the one real per-unit identifier the app holds (the HELLO serial, via
  /// `PairedDevice.serial`) lives in SharedPreferences, not on the row and not
  /// in this isolate.
  ///
  /// ponytail: family-level guard only; the unit-level guard needs the
  /// per-row `device_id` from the phase-2 storage re-key (BANDAGNOSTIC B1/B2),
  /// after which this set keys on `device_id` and a second unit refuses the
  /// same way a second family does. Deliberately NOT approximated here — the
  /// alternatives (refusing every family, or guessing a unit change from a
  /// data gap) cost every user their skin-temp driver on every day, to catch
  /// an event that happens at most a handful of times in a band's life.
  final Set<String> _families = {};

  /// Distinct `device_id`s seen across every page fed in (see
  /// [Substrate.deviceIds]). Unlike [_families] this is NOT collapsed to a
  /// singleton — it answers "which devices contributed", not "whose
  /// calibration applies", and a real multi-device day has more than one.
  final Set<String> _deviceIds = {};

  void _noteDeviceId(Object? v) {
    if (v is String) _deviceIds.add(v);
  }

  /// Which column supplied this day's skin temperature: `'raw'` (a relative
  /// ADC count) or `'c'` (centi-°C). Null until the first row carries one.
  ///
  /// ONE UNIT PER DAY, AND THE FIRST ROW PICKS IT. `skinTemp` is a positional
  /// array with no unit tag and the two columns are different quantities —
  /// gen4's raw count is ~30 000, centi-°C is ~3 300 — so a day holding both
  /// produces a z over a 10x step change and renders as a fever. A row in the
  /// minority unit lands on the array's ABSENT sentinel (0, which every ADC
  /// consumer's `v > 0` gate already reads as "no reading"), never converted
  /// and never scaled: there is no per-family calibration that would make the
  /// conversion honest.
  ///
  /// Unreachable today — a day's admitted rows are all one family, because
  /// `derivableSourceSql()` renders `source IS NULL` (db.dart:116) — and that
  /// is exactly why it is written now rather than discovered when the M5
  /// resolver starts admitting two devices to one day.
  String? _skinTempUnit;
  // Read only by test/skin_temp_unit_test.dart today (via _skinTempFor's
  // return value, not this field directly); M5 surfaces it as a refusal note.
  // ignore: unused_field
  int _skinTempUnitDrops = 0;

  /// The array value for one row's two temperature columns, in the day's
  /// established unit. 0 = absent (see [_skinTempUnit]).
  int _skinTempFor(int? tempRaw, double? tempC) {
    final unit = tempRaw != null ? 'raw' : (tempC != null ? 'c' : null);
    if (unit == null) return 0;
    _skinTempUnit ??= unit;
    if (unit != _skinTempUnit) {
      _skinTempUnitDrops++;
      return 0;
    }
    return unit == 'raw' ? tempRaw! : (tempC! * 100).round();
  }

  void _noteFamily(Object? v) {
    if (v is String && v.isNotEmpty) _families.add(v);
  }

  String? get deviceFamily =>
      _families.length == 1 ? _families.first : null;

  /// Defensive numeric read. The decoded-page rows come straight out of SQLite,
  /// where a column's storage class is per-VALUE, not per-column — a row written
  /// by an older/importing path can hand back a String or null where an INTEGER
  /// is declared. A bare `row['hr'] as num?` throws on that, and a throw in this
  /// worker used to hang the whole engine (see [derivationPrepareWorker]).
  static num? _num(Object? v) => v is num ? v : null;

  // Retention is recorded only for decoded loads requested by the engine.
  bool retain = false;
  bool _retainBroken = false;
  bool get retainable => retain && !_retainBroken;
  final List<int> _rrStart = [];
  final Map<int, _BucketAcc> _buckets = {};
  Float64List? _rrTsRaw;
  final List<List<Object?>> _provenance = [];

  void seed(Map message) {
    List<int> ints(String k) => message[k] as List<int>;
    List<double> dbls(String k) => message[k] as List<double>;
    final ts = ints('ts_sec');
    final cut = message['cut'] as int;
    var n = 0;
    while (n < ts.length && ts[n] < cut) { n++; }
    final starts = ints('rr_start');
    final beats = n < ts.length ? starts[n] : dbls('rr_ms').length;
    void take(List<int> into, String k) => into.addAll(ints(k).getRange(0, n));
    take(tsSec, 'ts_sec');
    take(hr, 'hr');
    take(spo2Red, 'spo2_red');
    take(spo2Ir, 'spo2_ir');
    take(skinTemp, 'skin_temp');
    take(skinContact, 'skin_contact');
    take(stepCount, 'step_count');
    take(hrValid, 'hr_valid');
    take(bandSleepState, 'band_sleep_state');
    ax.addAll(dbls('ax').getRange(0, n));
    ay.addAll(dbls('ay').getRange(0, n));
    az.addAll(dbls('az').getRange(0, n));
    // Start from the raw axis: buildSubstrate applies the running max once
    // across the entire rebuilt load, including the prefix/tail seam.
    rrTsMs.addAll(dbls('rr_ts_raw').getRange(0, beats));
    rrMs.addAll(dbls('rr_ms').getRange(0, beats));
    _rrStart.addAll(starts.getRange(0, n));
    for (final run in (message['provenance'] as List?) ?? const []) {
      final r = (run as List).cast<Object?>();
      if ((r[0] as int) >= n) break;
      _provenance.add(List<Object?>.from(r));
    }
    for (final wire in message['meta'] as List) {
      final m = wire as List;
      final bucket = m[0] as int;
      if (bucket >= cut ~/ 900) continue;
      final acc = _buckets[bucket] = _BucketAcc()
        ..families.addAll((m[1] as List).cast<String>())
        ..deviceIds.addAll((m[2] as List).cast<String>())
        ..skinUnit = m[3] as String?;
      _families.addAll(acc.families);
      _deviceIds.addAll(acc.deviceIds);
      _skinTempUnit ??= acc.skinUnit;
    }
  }

  Map<String, Object?> retainExtras() => {
    'rr_start': Int32List.fromList(_rrStart),
    'rr_ts_raw': _rrTsRaw!,
    'provenance': _provenance,
    'meta': [for (final e in _buckets.entries)
      [e.key, e.value.families.toList(), e.value.deviceIds.toList(),
        e.value.skinUnit]],
  };

  void addRawPage(List<String> hexes) {
    if (hexes.isEmpty) return;
    final sub = decodeSubstrate(hexes);
    if (sub.isEmpty) return;
    _retainBroken = true;
    tsSec.addAll(sub.tsSec);
    hr.addAll(sub.hr);
    rrTsMs.addAll(sub.rrTsMs);
    rrMs.addAll(sub.rrMs);
    ax.addAll(sub.ax);
    ay.addAll(sub.ay);
    az.addAll(sub.az);
    spo2Red.addAll(sub.spo2Red);
    spo2Ir.addAll(sub.spo2Ir);
    skinTemp.addAll(sub.skinTemp);
    skinContact.addAll(sub.skinContact);
    // decodeSubstrate fills -1 for the whole page (gen4 R24 has no counter),
    // but read it rather than assuming, so the arrays stay 1:1 with tsSec.
    stepCount.addAll(sub.stepCount.length == sub.length
        ? sub.stepCount
        : List<int>.filled(sub.length, -1));
    hrValid.addAll(sub.hrValid.length == sub.length
        ? sub.hrValid
        : List<int>.filled(sub.length, -1));
    bandSleepState.addAll(sub.bandSleepState.length == sub.length
        ? sub.bandSleepState
        : List<int>.filled(sub.length, -1));
  }

  void addDecodedPage(
    List<Map<String, dynamic>> frames,
    List<Map<String, dynamic>> rrRows,
  ) {
    if (frames.isEmpty && rrRows.isEmpty) return;
    // Associate beats to frames by rec_ts (their shared key). The strap's counter
    // resets on reboot, so grouping by counter mis-joined two seconds that reused
    // one counter within a page.
    final rrByRecTs = <int, List<Map<String, dynamic>>>{};
    for (final row in rrRows) {
      final recTs = _num(row['rec_ts'])?.toInt();
      if (recTs == null) continue;
      rrByRecTs.putIfAbsent(recTs, () => <Map<String, dynamic>>[]).add(row);
    }
    // THE UNION OF FRAME SECONDS AND BEAT SECONDS, not just the frames.
    //
    // A beat can exist for a second that has NO `decoded_onehz` row, and the
    // band produces those on purpose: gen4 historical R10-lite is hr-only, so
    // `_queueDecodedOneHz` (db.dart) keeps it out of the 1 Hz store and banks
    // its R-R block on its own. Walking only `frames` dropped every one of
    // those beats on the floor — silently, and permanently once the record was
    // acked and trimmed. The beat-only second still gets a 1 Hz slot so the
    // positional arrays stay 1:1 with `tsSec`; its sensor channels land on the
    // ABSENT sentinels (accel exactly (0,0,0), ADC 0, hr 0), never on a
    // fabricated reading.
    final frameByRecTs = <int, Map<String, dynamic>>{};
    final seconds = <int>[];
    for (final row in frames) {
      final recTs = _num(row['rec_ts'])?.toInt();
      if (recTs == null || recTs <= 0) continue;
      if (frameByRecTs.containsKey(recTs)) continue;
      frameByRecTs[recTs] = row;
      seconds.add(recTs);
    }
    for (final recTs in rrByRecTs.keys) {
      if (recTs > 0 && !frameByRecTs.containsKey(recTs)) seconds.add(recTs);
    }
    // Cheap when nothing was added (the page arrived sorted); required when it
    // was, since every downstream slice assumes `tsSec` is ascending.
    seconds.sort();
    for (final recTs in seconds) {
      final row = frameByRecTs[recTs];
      _noteFamily(row?['device_family']);
      _noteDeviceId(row?['device_id']);
      if (retain) {
        _rrStart.add(rrMs.length);
        _buckets.putIfAbsent(recTs ~/ 900, _BucketAcc.new).note(row);
        final family = row?['device_family'];
        final id = row?['device_id'];
        final unit = row?['skin_temp_cand'] is num ? 'raw' :
            (row?['skin_temp_c'] is num ? 'c' : null);
        final f = family is String && family.isNotEmpty ? family : null;
        final d = id is String ? id : null;
        final last = _provenance.isEmpty ? null : _provenance.last;
        if (last == null || last[1] != f || last[2] != d || last[3] != unit) {
          _provenance.add([tsSec.length, f, d, unit]);
        }
      }
      tsSec.add(recTs);
      // NULL (absent), a beat-only second (no row at all) and an impossible
      // byte all land on the same 0 — the array's one "no usable HR this
      // second" value. It is NOT a wear verdict; see [Substrate.hr].
      hr.add(plausibleHrOrNull(_num(row?['hr'])?.toInt() ?? 0) ?? 0);
      // The 1 Hz arrays are POSITIONAL — one entry per second, 1:1 with tsSec —
      // so a NULL sensor column (schema v39: absent, never coerced to a real
      // reading) must still occupy its slot. It lands as the array's ABSENT
      // SENTINEL, which is what every reader tests, not as a measurement:
      //   accel  → exact (0, 0, 0), read back through `Substrate.accelPresentAt`
      //            (no real sensor reads 0 g on all three axes — see that doc)
      //   ADC    → 0, read back through the `v > 0` gate every ADC consumer uses
      // Same discipline as `stepCount`'s -1 below.
      ax.add(_num(row?['ax'])?.toDouble() ?? 0);
      ay.add(_num(row?['ay'])?.toDouble() ?? 0);
      az.add(_num(row?['az'])?.toDouble() ?? 0);
      spo2Red.add(_num(row?['spo2_red_raw'])?.toInt() ?? 0);
      spo2Ir.add(_num(row?['spo2_ir_raw'])?.toInt() ?? 0);
      // gen4 stores skin temp as a raw ADC count (`skin_temp_raw`); gen5 v18
      // decodes it to °C and stores THAT (`skin_temp_c`), leaving skin_temp_raw
      // NULL on every row. Reading only the gen4 column meant a WHOLE gen5
      // install never produced a skin-temp reading and readiness ran on three
      // drivers forever, with the band delivering the measurement all along.
      // Both are only ever used RELATIVE to the user's own baseline (a z), so
      // carry whichever the row has, in centi-°C to stay integral and positive
      // through the `v > 0` gate every ADC consumer uses. A user who swaps
      // gen4 → gen5 mid-history steps the baseline once; the z re-settles.
      // See [_skinTempFor]/[_skinTempUnit] for the ONE-UNIT-PER-DAY guard
      // that stops a second device's other unit from mixing into this array.
      // gen4's channel is `skin_temp_cand` (u16@72). `skin_temp_raw` (u16@68)
      // is not a temperature and is never a fallback: a row that predates the
      // column reads absent.
      final tempRaw = _num(row?['skin_temp_cand'])?.toInt();
      final tempC = _num(row?['skin_temp_c'])?.toDouble();
      skinTemp.add(_skinTempFor(tempRaw, tempC));
      // NO skin contact on the decoded path, and no column to read: the byte the
      // name refers to is the sign+exponent half of a float32, never a contact
      // measurement. The array stays 1:1 with tsSec, all-zero ⇒ absent.
      skinContact.add(0);
      // `decoded_onehz.step_count` is NULL on every gen4 row and on any gen5
      // row decoded before schema v34. NULL is ABSENT (-1), not 0: 0 is a real
      // reading from a band that has not moved since its counter last wrapped.
      stepCount.add(_num(row?['step_count'])?.toInt() ?? -1);
      // CV-04a — the band's own "this second's beat is valid" flag, the first
      // of the five write-only gen5 columns to reach Substrate.
      //
      // NULL IS ABSENT (-1), NOT FALSE. gen4's R24 has no such field, so every
      // gen4 row is NULL here, and a `?? 0` would tell every downstream reader
      // that a whole generation's beats were rejected BY THE BAND. 0 is a real
      // reading and only a decoder that read the flag off the wire can produce
      // it. `Substrate.hrValidAt` gates the read on THIS sentinel alone — the
      // `device_family == 'gen5'` check that used to sit on top of it was a
      // band id in the neutral layer (BANDAGNOSTIC C12).
      hrValid.add(_num(row?['hr_valid'])?.toInt() ?? -1);
      // The band's own envelope (0 wake, 1 still, 2 sleep, 3 up). NULL is ABSENT
      // (-1): gen4 has no such field, and 0 is a real "wake". On a two-device
      // second this is the hr1Hz owner's row (composeOneHzFrames keeps base
      // columns) — fine for one WHOOP 5.
      bandSleepState.add(_num(row?['band_sleep_state'])?.toInt() ?? -1);
      final beats = rrByRecTs[recTs];
      if (beats == null) continue;
      for (final beat in beats) {
        // The SAME physiological bound the raw-replay path applies
        // (`decodeSubstrate`), not just `> 0`: an interval outside
        // kMinPlausibleRrMs..kMaxPlausibleRrMs is a missed or doubled beat
        // detection, and it has to be refused on both ingest paths or the two
        // disagree about the same band's beats.
        final raw = _num(beat['rr_ms']);
        final rr = raw == null ? null : plausibleRrOrNull(raw);
        if (rr == null) continue;
        // `beat_ts_ms` FIRST — it is where the beat actually was. `rr_ts_ms` is
        // `rec_ts * 1000`, so every beat in a record shares one millisecond and
        // the axis is a whole-second staircase: an inter-record gap shorter than
        // a second is invisible to `_beatTimes`' re-anchor test and gets spliced
        // out of the time base. COALESCE, never fabricate — the column is NULL
        // for every row banked before it existed and for any source with no
        // sub-second, and there the staircase is still the honest best answer.
        rrTsMs.add(_num(beat['beat_ts_ms'])?.toDouble() ??
            _num(beat['rr_ts_ms'])?.toDouble() ??
            recTs * 1000.0);
        rrMs.add(rr);
      }
    }
  }

  Substrate buildSubstrate() {
    // The page seam, which neither page loader can see: `addDecodedPage` and
    // `addRawPage` each place their own beats correctly and then APPEND, so an
    // overlap between the last record of one page and the first of the next is
    // only visible once every page is in. See [monotonizeBeatAxis].
    if (retainable) _rrTsRaw = Float64List.fromList(rrTsMs);
    monotonizeBeatAxis(rrTsMs);
    // `_skinTempUnitDrops` (see [_skinTempFor]) is structurally 0 today —
    // `derivableSourceSql()` renders `source IS NULL` (db.dart:116), so a
    // day's admitted rows are all one family and never trip the guard.
    // Deliberately NOT a crashing `assert` here: this file's own test fixture
    // (test/two_device_fixture_test.dart case 3) exercises the guard by
    // bypassing that admission filter on purpose — which a debug-mode assert
    // would turn into a test crash instead of the intended "minority unit
    // reads as absent" assertion. `Substrate` has no field to carry the
    // count, and adding one is an analytics-shaped change with a pin bump,
    // which M0 must not take; M5 — which is what makes two-device admission
    // reachable for real — turns this into a refusal note on
    // `wellness.skin_temp` instead.
    List<int> packed(List<int> values) =>
        retainable ? Int64List.fromList(values) : values;
    return Substrate(
      tsSec: packed(tsSec),
      hr: packed(hr),
      rrTsMs: rrTsMs,
      rrMs: rrMs,
      ax: ax,
      ay: ay,
      az: az,
      spo2Red: packed(spo2Red),
      spo2Ir: packed(spo2Ir),
      skinTemp: packed(skinTemp),
      skinContact: packed(skinContact),
      stepCount: packed(stepCount),
      hrValid: packed(hrValid),
      bandSleepState: packed(bandSleepState),
      deviceFamily: deviceFamily,
      deviceIds: _deviceIds,
    );
  }
}

class _BucketAcc {
  final Set<String> families = {};
  final Set<String> deviceIds = {};
  String? skinUnit;

  void note(Map<String, dynamic>? row) {
    if (row == null) return;
    final family = row['device_family'];
    if (family is String && family.isNotEmpty) families.add(family);
    final id = row['device_id'];
    if (id is String) deviceIds.add(id);
    skinUnit ??= row['skin_temp_cand'] is num
        ? 'raw' : (row['skin_temp_c'] is num ? 'c' : null);
  }
}
