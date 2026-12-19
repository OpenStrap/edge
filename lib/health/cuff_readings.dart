// Blood-pressure readings from a cuff, as the health app handed them over.
//
// The import stores each half of a reading (systolic, diastolic) as its own
// `imported_measurement` row. This file puts the halves of one reading back
// together and summarises them PER SOURCE, for display only.
//
// The rules of health_measurement_import.dart apply here unchanged: these are
// someone else's measurements. They are shown with the source's name, never
// blended across sources or with anything this app measures, and nothing
// derived takes them as an input.

import '../data/db.dart';
import 'health_measurement_import.dart' show kKindDiastolic, kKindSystolic;

/// One cuff reading: the time it was taken, its two halves (either can be
/// missing when the health app only had one), and the app it came from.
class CuffReading {
  const CuffReading({
    required this.at,
    required this.source,
    this.systolic,
    this.diastolic,
  });

  final DateTime at;
  final String source;

  /// mmHg.
  final double? systolic, diastolic;

  /// `128/82`, with `–` for a missing half.
  String get label =>
      '${systolic?.round().toString() ?? '–'}/${diastolic?.round().toString() ?? '–'}';
}

/// What one source's readings in a window look like. Each figure is over that
/// source's readings only.
class CuffSummary {
  const CuffSummary({
    required this.source,
    required this.count,
    required this.first,
    required this.last,
    this.meanSystolic,
    this.meanDiastolic,
    this.minSystolic,
    this.maxSystolic,
    this.minDiastolic,
    this.maxDiastolic,
  });

  final String source;
  final int count;
  final DateTime first, last;
  final double? meanSystolic, meanDiastolic;
  final double? minSystolic, maxSystolic, minDiastolic, maxDiastolic;
}

/// Puts the systolic and diastolic rows of one reading back together, newest
/// first. Halves belong together when they share the time and the source
/// (Apple Health gives each half its own id; Health Connect stores the
/// diastolic half under `<systolic id>:bp_diastolic`, with the same time and
/// source). Rows of any other kind are ignored.
List<CuffReading> pairCuffReadings(Iterable<Map<String, dynamic>> rows) {
  final open = <String, List<_Half>>{};
  final order = <String>[];
  for (final r in rows) {
    final kind = r['kind'];
    if (kind != kKindSystolic && kind != kKindDiastolic) continue;
    final ts = (r['ts'] as num?)?.toInt();
    final value = (r['value'] as num?)?.toDouble();
    final source = r['source'];
    if (ts == null || value == null || source is! String) continue;
    final key = '$ts|$source';
    if (!open.containsKey(key)) order.add(key);
    open.putIfAbsent(key, () => []).add(_Half(kind == kKindSystolic, value));
  }
  final out = <CuffReading>[];
  for (final key in order) {
    final bar = key.indexOf('|');
    final at = DateTime.fromMillisecondsSinceEpoch(
      int.parse(key.substring(0, bar)) * 1000,
    );
    final source = key.substring(bar + 1);
    final sys = [
      for (final h in open[key]!)
        if (h.systolic) h.value,
    ];
    final dia = [
      for (final h in open[key]!)
        if (!h.systolic) h.value,
    ];
    // Normally one of each. More than one at the same second from the same
    // app is unusual; they pair in the order stored, and a leftover half is
    // shown alone rather than dropped.
    final n = sys.length > dia.length ? sys.length : dia.length;
    for (var i = 0; i < n; i++) {
      out.add(
        CuffReading(
          at: at,
          source: source,
          systolic: i < sys.length ? sys[i] : null,
          diastolic: i < dia.length ? dia[i] : null,
        ),
      );
    }
  }
  out.sort((a, b) => b.at.compareTo(a.at));
  return out;
}

class _Half {
  const _Half(this.systolic, this.value);
  final bool systolic;
  final double value;
}

/// One [CuffSummary] per source, the source with the most readings first.
List<CuffSummary> summarizeCuffReadings(List<CuffReading> readings) {
  final bySource = <String, List<CuffReading>>{};
  for (final r in readings) {
    bySource.putIfAbsent(r.source, () => []).add(r);
  }
  double? mean(Iterable<double> v) =>
      v.isEmpty ? null : v.reduce((a, b) => a + b) / v.length;
  double? lo(Iterable<double> v) =>
      v.isEmpty ? null : v.reduce((a, b) => a < b ? a : b);
  double? hi(Iterable<double> v) =>
      v.isEmpty ? null : v.reduce((a, b) => a > b ? a : b);
  final out = <CuffSummary>[
    for (final e in bySource.entries)
      () {
        final sys = [
          for (final r in e.value)
            if (r.systolic != null) r.systolic!,
        ];
        final dia = [
          for (final r in e.value)
            if (r.diastolic != null) r.diastolic!,
        ];
        final times = [for (final r in e.value) r.at]..sort();
        return CuffSummary(
          source: e.key,
          count: e.value.length,
          first: times.first,
          last: times.last,
          meanSystolic: mean(sys),
          meanDiastolic: mean(dia),
          minSystolic: lo(sys),
          maxSystolic: hi(sys),
          minDiastolic: lo(dia),
          maxDiastolic: hi(dia),
        );
      }(),
  ];
  out.sort((a, b) => b.count.compareTo(a.count));
  return out;
}

/// The cuff readings taken at or after [from], newest first.
Future<List<CuffReading>> loadCuffReadings({required DateTime from}) async {
  final fromSec = from.millisecondsSinceEpoch ~/ 1000;
  final rows = [
    for (final kind in const [kKindSystolic, kKindDiastolic])
      for (final r in await LocalDb.importedMeasurements(kind, limit: 5000))
        if (((r['ts'] as num?)?.toInt() ?? 0) >= fromSec) r,
  ];
  return pairCuffReadings(rows);
}
