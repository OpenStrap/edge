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
// Newest first, a few days per pass, resuming where the last pass stopped. Only
// as far back as the stress screen and its baseline look.

import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import '../data/day_label.dart';
import '../data/db.dart';
import '../data/series_codec.dart';
import '../data/substrate_archive.dart';
import '../data/substrate_archive_codec.dart';
import 'derivation_engine.dart' show DerivationEngine;
import 'derive_prepare.dart' show substrateFromDecodedPage;
import 'stress_day.dart' show kStressBaselineDays, kStressScreenDays;

/// Adds daytime beats to archived days until [budget] is spent or [shouldStop]
/// says so. Returns how many days got them. The cursor
/// ([LocalDb.kStressArchiveKey]) is the oldest day already looked at.
Future<int> fillStressFromArchive({
  required Duration budget,
  bool Function()? shouldStop,
}) async {
  final restores = LocalDb.dayRestores;
  final cursor = _map(
      (await LocalDb.computeFreshness(LocalDb.kStressArchiveKey))?['payload_json']);
  final t = DateTime.now();
  final oldest = dayLabelOf(DateTime(
      t.year, t.month, t.day - kStressScreenDays - kStressBaselineDays + 1));
  final db = await LocalDb.instance;
  final days = [
    for (final r in await db.rawQuery(
        'SELECT DISTINCT day_id FROM day_result WHERE day_id >= ? '
        'AND day_id < ? ORDER BY day_id DESC',
        [oldest, cursor?['before'] as String? ?? '9999']))
      r['day_id'] as String,
  ];
  final clock = Stopwatch()..start();
  var filled = 0;
  for (final day in days) {
    if (clock.elapsed > budget || (shouldStop?.call() ?? false)) break;
    if (await _fillDay(day)) filled++;
    await LocalDb.putComputeFreshness(
        LocalDb.kStressArchiveKey, jsonEncode({'before': day}),
        ifRestores: restores);
  }
  return filled;
}

Future<bool> _fillDay(String day) async {
  final row = await LocalDb.dayResult(day);
  final payload = _map(row?['payload_json']);
  if (row == null || payload == null || !_wants(payload)) return false;

  final d = DateTime.parse(day);
  final from = d.millisecondsSinceEpoch ~/ 1000;
  final to = DateTime(d.year, d.month, d.day + 1).millisecondsSinceEpoch ~/ 1000;
  final db = await LocalDb.instance;
  final blobs = <(Uint8List, int)>[];
  for (final r in await db.query(SubstrateArchive.table,
      columns: ['utc_day', 'codec'],
      where: 'device_id = ? AND utc_day BETWEEN ? AND ?',
      whereArgs: [LocalDb.kPrimaryDeviceId, from ~/ 86400, (to - 1) ~/ 86400],
      orderBy: 'utc_day')) {
    final blob = await SubstrateArchive.readBlob(
        db, LocalDb.kPrimaryDeviceId, (r['utc_day'] as num).toInt());
    if (blob != null) blobs.add((blob, (r['codec'] as num).toInt()));
  }
  if (blobs.isEmpty) return false;

  // The night that ended this morning, the one that starts tonight, and naps.
  final next = await LocalDb.dayResult(dayLabelOf(DateTime(d.year, d.month, d.day + 1)));
  final away = DerivationEngine.stressAwaySpans([
    for (final (r, p) in [(row, payload), (next, _map(next?['payload_json']))]) ...[
      if (DerivationEngine.storedWindowSpan(r?['window_json']) case final w?)
        (w.startSec, w.endSec),
      for (final n in p?['sleep_periods'] is Map
          ? ((p!['sleep_periods'] as Map)['periods'] as List? ?? const [])
          : const [])
        if (n is Map && n['onset_ts'] is num && n['wake_ts'] is num)
          ((n['onset_ts'] as num).toInt(), (n['wake_ts'] as num).toInt()),
    ],
  ], await LocalDb.sessionsInRange(from, to - 1), to);

  final beats = await _read(blobs, from, to, away, payload['device_family']);
  if (beats == null) return false;

  return db.transaction((txn) async {
    // Read again inside the write: a derive may have replaced it meanwhile.
    final now = await LocalDb.dayResult(day, executor: txn);
    final p = _map(now?['payload_json']);
    if (p == null || !_wants(p)) return false;
    p['daytime_beats'] = beats;
    await txn.update(
      'day_result',
      {'payload_json': SeriesCodec.encodePayloadJson(jsonEncode(p))},
      where: 'day_id = ? AND algo_version = ?',
      whereArgs: [day, now!['algo_version']],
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
