// HealthKit RMSSD (iOS 27+): the nightly RMSSD, written next to the SDNN
// sample. See ios/Runner/HealthKitRmssdWriter.swift.
//
// iOS 27 added a heart-rate-variability RMSSD quantity type. Health Connect
// already gets the nightly `rmssd`; on Apple Health only the SDNN went out,
// because SDNN was HealthKit's only HRV type (#599). The `health` plugin maps
// RMSSD to Health Connect only, so this goes over a native channel.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Set once the export cursor was cleared under an RMSSD grant, so finalized
/// nights already behind it got their RMSSD too. Cleared when the grant is
/// revoked.
const kHealthRmssdBackfillCursor = 'health_rmssd_backfilled';

/// Clears the export cursor once per grant of RMSSD write access. Days behind
/// the cursor are never exported again, so without this only nights derived
/// after the grant would carry RMSSD. Same replay
/// `ensureHealthSleepExportEpoch` uses; every per-day write is delete-then-
/// write, so the replay does not duplicate anything.
///
/// Waits for the grant rather than running on update: a replay before the
/// user allows the type writes no RMSSD and still advances the cursor. A
/// revoked grant re-arms it: nights exported while denied carry no RMSSD, so
/// the next grant must replay again. Only 'denied' re-arms; a failed status
/// read must not cost a full replay.
Future<void> ensureHealthRmssdBackfill({
  required Future<String?> Function(String name) getCursor,
  required Future<void> Function(String name, String value) setCursor,
  required Future<String> Function() status,
}) async {
  final done = await getCursor(kHealthRmssdBackfillCursor) == '1';
  final s = await status();
  if (s == 'denied' && done) await setCursor(kHealthRmssdBackfillCursor, '');
  if (s != 'authorized' || done) return;
  await setCursor('health_export_through', '');
  await setCursor('health_export_retry_state', '');
  await setCursor(kHealthRmssdBackfillCursor, '1');
}

class HealthKitRmssdWriter {
  HealthKitRmssdWriter({
    this.channel = const MethodChannel('openstrap/healthkit_rmssd'),
  });

  final MethodChannel channel;

  /// The native answer, or 'unsupported' where no native writer is
  /// registered (a non-iOS host), or 'failed' on an error or a call that
  /// never answers. A timed-out replace can still land later: the native
  /// side holds each replace until HealthKit answers (up to 60 s) before
  /// starting the next, so the retry's replace runs after it and wins.
  /// A null [timeout] waits for the answer: for the permission sheet, which
  /// is paced by the user and always answered.
  Future<String> _call(
    String method, {
    Map<String, Object>? args,
    Duration? timeout = const Duration(seconds: 30),
  }) async {
    try {
      final answer = channel.invokeMethod<String>(method, args);
      return await (timeout == null ? answer : answer.timeout(timeout)) ??
          'failed';
    } on MissingPluginException {
      return 'unsupported';
    } catch (e) {
      debugPrint('[health] rmssd $method: $e');
      return 'failed';
    }
  }

  /// Delete our RMSSD samples in [start, end), then write [valueMs] at [at]
  /// when it is present. A null value only clears: a night that re-derived
  /// to no RMSSD must not keep the old one.
  ///
  /// False only when the store failed. iOS < 27 ('unsupported') and a type
  /// the user did not allow ('notAuthorized') are no-ops, not failures: a
  /// day must not stay pending over a grant the user never gave.
  Future<bool> replace({
    required DateTime start,
    required DateTime end,
    required DateTime at,
    num? valueMs,
  }) async =>
      await replaceReply(start: start, end: end, at: at, valueMs: valueMs) !=
      'failed';

  /// [replace] with the raw native answer, for the caller that must tell a
  /// refused write ('notAuthorized') from a landed one.
  Future<String> replaceReply({
    required DateTime start,
    required DateTime end,
    required DateTime at,
    num? valueMs,
  }) =>
      _call('replace', args: {
        'cleanupStartTime': start.millisecondsSinceEpoch,
        'cleanupEndTime': end.millisecondsSinceEpoch,
        'time': at.millisecondsSinceEpoch,
        if (valueMs != null && valueMs > 0) 'valueMs': valueMs.toDouble(),
      });

  /// The write grant as HealthKit reports it: 'authorized', 'denied',
  /// 'notDetermined', or 'unsupported'. Never prompts.
  Future<String> status() => _call('status');

  /// Shows the HealthKit sheet while the type is undecided, and completes
  /// when the user answers. User gesture or foreground only.
  Future<void> requestAuthorization() =>
      _call('requestAuthorization', timeout: null);
}
