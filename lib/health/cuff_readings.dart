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
/// first. Rows of any other kind are ignored.
///
/// Halves pair only when it is certain they are one measurement, never by
/// guesswork:
/// - Health Connect stores a reading's diastolic half under
///   `<systolic uuid>:bp_diastolic`, so those pair by id;
/// - otherwise two halves pair when they are the only systolic and the only
///   diastolic row with that time and source (how Apple Health hands over one
///   reading: two ids, same time, same app), unless the diastolic half names
///   a systolic id that is not there.
/// Anything left (say two readings in the same second from one app with no
/// shared id) is shown as separate halves, rather than combined into a
/// reading that was never measured.
List<CuffReading> pairCuffReadings(Iterable<Map<String, dynamic>> rows) {
  final groups = <String, ({List<_Half> sys, List<_Half> dia})>{};
  for (final r in rows) {
    final kind = r['kind'];
    if (kind != kKindSystolic && kind != kKindDiastolic) continue;
    final ts = (r['ts'] as num?)?.toInt();
    final value = (r['value'] as num?)?.toDouble();
    final source = r['source'];
    if (ts == null || value == null || source is! String) continue;
    final uuid = r['uuid'];
    final g = groups.putIfAbsent('$ts|$source', () => (sys: [], dia: []));
    (kind == kKindSystolic ? g.sys : g.dia).add(
      _Half(ts, source, value, uuid is String ? uuid : null),
    );
  }
  final out = <CuffReading>[];
  CuffReading reading(_Half h, {double? sys, double? dia}) => CuffReading(
    at: DateTime.fromMillisecondsSinceEpoch(h.ts * 1000),
    source: h.source,
    systolic: sys,
    diastolic: dia,
  );
  for (final g in groups.values) {
    final sys = [...g.sys], dia = [...g.dia];
    // By id first.
    for (final d in [...dia]) {
      final id = d.uuid;
      if (id == null || !id.endsWith(':$kKindDiastolic')) continue;
      final sysId = id.substring(0, id.length - kKindDiastolic.length - 1);
      final i = sys.indexWhere((x) => x.uuid == sysId);
      if (i < 0) continue;
      out.add(reading(d, sys: sys.removeAt(i).value, dia: d.value));
      dia.remove(d);
    }
    // Then the one unambiguous case without an id. A diastolic half that
    // names its systolic (Health Connect) and did not find it belongs to
    // another reading, so it is never paired by time.
    if (sys.length == 1 &&
        dia.length == 1 &&
        !(dia.first.uuid?.endsWith(':$kKindDiastolic') ?? false)) {
      out.add(reading(sys.first, sys: sys.first.value, dia: dia.first.value));
      continue;
    }
    for (final h in sys) {
      out.add(reading(h, sys: h.value));
    }
    for (final h in dia) {
      out.add(reading(h, dia: h.value));
    }
  }
  out.sort((a, b) => b.at.compareTo(a.at));
  return out;
}

class _Half {
  const _Half(this.ts, this.source, this.value, this.uuid);
  final int ts;
  final String source;
  final double value;
  final String? uuid;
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
  // Both halves in one query, filtered by time with no row limit: a cap
  // applied before the window would drop readings inside it, and two
  // separate reads could straddle an import and see half a reading.
  final rows = await LocalDb.importedMeasurementsOfKinds(const [
    kKindSystolic,
    kKindDiastolic,
  ], fromTs: from.millisecondsSinceEpoch ~/ 1000);
  return pairCuffReadings(rows);
}
