// Daytime stress for days derived before the app stored `daytime_beats`.
//
// A version bump re-derives only the days whose 1 Hz rows are still live (about
// `rawRetentionDays`), so without this a wearer with months of history would
// open the stress screen to nothing. Their older beats are in
// `substrate_archive`: read them back, work out the same 5-min sums the derive
// stores, and add that ONE key to the row each day already has. No other number
// on the day is touched and its version stays, so nothing else counts the day
// as re-derived.
//
// Newest first, a few days per pass. A day is looked at until it is filled or
// turns out unreadable; one whose rows are still live stays open, its derive or
// its archiving comes later. Only as far back as the stress screen and its
// baseline look.

import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../data/day_label.dart';
import '../data/db.dart';
import '../data/series_codec.dart';
import '../data/substrate_archive.dart';
import '../data/substrate_archive_codec.dart';
import 'derivation_engine.dart' show DerivationEngine;
import 'derive_prepare.dart' show substrateFromDecodedPage;
import 'stress_day.dart' show kStressBaselineDays, kStressScreenDays;

/// Adds daytime beats to archived days until [budget] is spent or [shouldStop]
/// says so. Returns how many days got them. [LocalDb.kStressArchiveKey] holds
/// the days that are done. A call while another runs does nothing.
Future<int> fillStressFromArchive({
  required Duration budget,
  bool Function()? shouldStop,
}) async {
  if (_running) return 0;
  _running = true;
  try {
    return await _fill(budget, shouldStop);
  } finally {
    _running = false;
  }
}

bool _running = false;

Future<int> _fill(Duration budget, bool Function()? shouldStop) async {
  final restores = LocalDb.dayRestores;
  final state = _map(
      (await LocalDb.computeFreshness(LocalDb.kStressArchiveKey))?['payload_json']);
  final t = DateTime.now();
  final oldest = dayLabelOf(DateTime(
      t.year, t.month, t.day - kStressScreenDays - kStressBaselineDays + 1));
  final db = await LocalDb.instance;
  final done = {
    for (final d in state?['done'] as List? ?? const [])
      if (d is String && d.compareTo(oldest) >= 0) d,
  };
  final days = [
    for (final r in await db.rawQuery(
        'SELECT DISTINCT day_id FROM day_result WHERE day_id >= ? '
        'ORDER BY day_id DESC',
        [oldest]))
      if (!done.contains(r['day_id'])) r['day_id'] as String,
  ];
  final clock = Stopwatch()..start();
  var filled = 0;
  for (final day in days) {
    if (clock.elapsed > budget || (shouldStop?.call() ?? false)) break;
    final got = await _fillDay(day);
    if (got == null) continue;
    if (got) filled++;
    done.add(day);
    await LocalDb.putComputeFreshness(
        LocalDb.kStressArchiveKey, jsonEncode({'done': [...done]}),
        ifRestores: restores);
  }
  return filled;
}

/// True when the day got its beats, false when it never will, null to ask again.
Future<bool?> _fillDay(String day) async {
  final d = DateTime.parse(day); // local midnight
  final from = d.millisecondsSinceEpoch ~/ 1000;
  final to = DateTime(d.year, d.month, d.day + 1).millisecondsSinceEpoch ~/ 1000;
  final db = await LocalDb.instance;
  if ((await db.query('decoded_onehz',
          columns: ['ts_ms'],
          where: 'device_id = ? AND ts_ms >= ? AND ts_ms < ?',
          whereArgs: [LocalDb.kPrimaryDeviceId, from * 1000, to * 1000],
          limit: 1))
      .isNotEmpty) {
    return null;
  }
  final archived = await db.query(SubstrateArchive.table,
      columns: ['utc_day', 'codec'],
      where: 'device_id = ? AND utc_day BETWEEN ? AND ?',
      whereArgs: [LocalDb.kPrimaryDeviceId, from ~/ 86400, (to - 1) ~/ 86400],
      orderBy: 'utc_day');
  if (archived.isEmpty) return false;

  // The day, the one before for a nap that ran past midnight, and the one after
  // for the night that starts tonight.
  Future<List<Map<String, dynamic>?>> rows(DatabaseExecutor? x) async => [
        for (final i in [0, -1, 1])
          await LocalDb.dayResult(
              dayLabelOf(DateTime(d.year, d.month, d.day + i)),
              executor: x),
      ];
  final read = await rows(null);
  final payload = _map(read.first?['payload_json']);
  if (payload == null || !_wants(payload)) return false;

  final blobs = <(Uint8List, int)>[];
  for (final r in archived) {
    final blob = await SubstrateArchive.readBlob(
        db, LocalDb.kPrimaryDeviceId, (r['utc_day'] as num).toInt());
    if (blob != null) blobs.add((blob, (r['codec'] as num).toInt()));
  }
  if (blobs.isEmpty) return false;

  final asleep = [
    for (final r in read) ...[
      if (DerivationEngine.storedWindowSpan(r?['window_json']) case final w?)
        (w.startSec, w.endSec),
      ...DerivationEngine.storedNapSpans(r?['payload_json']),
    ],
  ];

  final beats = await _read(blobs, from, to, asleep, payload['device_family']);
  if (beats == null) return false;

  return db.transaction<bool?>((txn) async {
    // Read again inside the write: a derive or a sleep edit may have landed.
    final now = await rows(txn);
    for (final (i, r) in now.indexed) {
      if (r?['payload_json'] != read[i]?['payload_json'] ||
          r?['window_json'] != read[i]?['window_json']) {
        return null;
      }
    }
    final p = {...payload, 'daytime_beats': beats};
    await txn.update(
      'day_result',
      {'payload_json': SeriesCodec.encodePayloadJson(jsonEncode(p))},
      where: 'day_id = ? AND algo_version = ?',
      whereArgs: [day, now.first!['algo_version']],
    );
    return true;
  });
}

/// Ours, derived, and without beats yet. A day that holds the key with a null
/// was derived on a strap this cannot read.
bool _wants(Map<String, dynamic> p) =>
    p['imported'] != true && p['scalars'] is Map && !p.containsKey('daytime_beats');

Future<Map<String, dynamic>?> _read(List<(Uint8List, int)> blobs, int from,
        int to, List<(int, int)> away, Object? family) =>
    Isolate.run(() {
      final frames = <Map<String, dynamic>>[], beats = <Map<String, dynamic>>[];
      for (final (blob, codec) in blobs) {
        final b = SubstrateArchiveCodec.decode(blob, codec: codec);
        if (b == null) return null;
        for (final (t, out) in [(b.onehz, frames), (b.rr, beats)]) {
          for (var i = 0; i < t.rowCount; i++) {
            final ts = t.valueAt('rec_ts', i);
            if (ts is num && ts >= from && ts < to) out.add(t.rowAt(i));
          }
        }
      }
      if (frames.isEmpty) return null;
      final sub = substrateFromDecodedPage(frames, beats);
      // The day was measured by something else, or by two straps.
      if (family != null && family != sub.deviceFamily) return null;
      return DerivationEngine.archivedDaytimeBeats(sub, away);
    });

Map<String, dynamic>? _map(Object? json) {
  if (json is! String) return null;
  try {
    final v = jsonDecode(json);
    return v is Map ? v.cast<String, dynamic>() : null;
  } catch (_) {
    return null;
  }
}
