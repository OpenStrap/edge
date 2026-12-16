// Seam between the battery-forecast oracle (test/battery_forecast_oracle_test.dart)
// and the production API. The oracle only speaks the spec's row model [R];
// this file is the single place that maps it onto `BatterySample` /
// `BatteryForecaster.forecast`.
//
// The spec's intended API has: a band id per row and on the call, a firmware
// version per row, nullable `charging`, nullable `resolutionPct`, the public
// constants `batteryUsageMaxGap` / `maxReadingAge`, and the abstention note
// `unknown_band`. Today's declarations (BatterySample: tsSec, pct, charging,
// resolutionPct = 1.0) cannot express most of that. Each capability below is
// `false` while the API cannot carry it; the oracle skips (marks
// compile-blocked) exactly the checks that need it. When the restructure adds a
// field, the implementer flips the flag and maps the field HERE — the oracle
// test file itself is not edited.
import 'package:openstrap_edge/notify/battery_forecast.dart';

/// One stored row in the spec's vocabulary.
class R {
  const R(this.ts, this.pct,
      {this.charging = false, this.step = 1.0, this.band = kBand, this.fw});

  final int ts;
  final double pct;

  /// null = unknown (spec statement 4). Not expressible today.
  final bool? charging;

  /// Stored gauge step in percentage points; null = legacy row (statement 11).
  final double? step;

  /// Physical band id of the row; null = no band recorded (statement 5).
  final String? band;

  /// Firmware version; null counts as its own value (statement 5).
  final String? fw;

  R copyWith(
          {int? ts,
          double? pct,
          Object? charging = _keep,
          Object? step = _keep,
          Object? band = _keep,
          Object? fw = _keep}) =>
      R(ts ?? this.ts, pct ?? this.pct,
          charging: identical(charging, _keep) ? this.charging : charging as bool?,
          step: identical(step, _keep) ? this.step : step as double?,
          band: identical(band, _keep) ? this.band : band as String?,
          fw: identical(fw, _keep) ? this.fw : fw as String?);

  bool get tenths => step != null && step! < 1.0;

  @override
  String toString() =>
      'R(ts=$ts, pct=$pct, chg=$charging, step=$step, band=$band, fw=$fw)';
}

const Object _keep = Object();

/// The band every generated row belongs to.
const String kBand = 'band-A';

// ---- capabilities of today's API (flip as the restructure lands) ----------
const bool capCharging3State = true; // charging: true / false / null
const bool capBandAndFirmware = true; // band + firmware per row, band on call
const bool capNullResolution = true; // resolutionPct nullable
const bool capUnknownBandNote = true; // `unknown_band` abstention
const bool capSourceString = false; // rows carry a `source` string

/// Spec constants. If the implementation exposes them publicly, point these at
/// the public names; the values are the spec's.
const Duration kBatteryUsageMaxGap = BatteryForecaster.batteryUsageMaxGap;
const Duration kMaxReadingAge = BatteryForecaster.maxReadingAge;

/// Raised when a row/call cannot be expressed in today's API.
class Inexpressible implements Exception {
  Inexpressible(this.what);
  final String what;
  @override
  String toString() => 'Inexpressible($what)';
}

/// Result in the spec's vocabulary.
class Out {
  Out(this.raw);
  final BatteryForecast raw;
  int get samplesUsed => raw.samplesUsed;
  Duration get spanUsed => raw.spanUsed;
  double? get drain => raw.drainPctPerHour;
  double? get current => raw.currentPct;
  double? get atWake => raw.predictedPctAtWake;
  DateTime? get emptyAt => raw.predictedEmptyAt;
  String? get note => raw.note;
  bool get usable =>
      drain != null && current != null && atWake != null && emptyAt != null;
  bool get abstained =>
      drain == null &&
      current == null &&
      atWake == null &&
      emptyAt == null &&
      note != null;
  @override
  String toString() => usable
      ? 'usable(n=$samplesUsed, span=${spanUsed.inSeconds}s, drain=$drain, '
          'current=$current, atWake=$atWake, emptyAt=$emptyAt, note=$note)'
      : 'result(n=$samplesUsed, span=${spanUsed.inSeconds}s, drain=$drain, '
          'current=$current, atWake=$atWake, emptyAt=$emptyAt, note=$note)';
}

/// Runs the production forecaster over [rows].
///
/// [band] is the requested physicalBandId; only [kBand] is expressible today.
/// Throws [Inexpressible] for rows or calls today's API cannot carry.
Out runForecast(
  List<R> rows, {
  required DateTime now,
  required DateTime wakeAt,
  String? band = kBand,
  BatteryForecaster forecaster = const BatteryForecaster(),
}) {
  if (!capBandAndFirmware && band != kBand) {
    throw Inexpressible('band argument $band');
  }
  final samples = <BatterySample>[];
  for (final r in rows) {
    if (!capCharging3State && r.charging == null) {
      throw Inexpressible('null charging');
    }
    if (!capNullResolution && r.step == null) {
      throw Inexpressible('null resolution');
    }
    if (!capBandAndFirmware && (r.band != kBand || r.fw != null)) {
      throw Inexpressible('band/firmware on row');
    }
    samples.add(BatterySample(
      tsSec: r.ts,
      pct: r.pct,
      charging: r.charging,
      physicalBandId: r.band,
      firmwareVersion: r.fw,
      resolutionPct: r.step,
    ));
  }
  return Out(forecaster.forecast(physicalBandId: band, samples: samples, now: now, wakeAt: wakeAt));
}

bool willNotSurvive(Out o, {BatteryForecaster forecaster = const BatteryForecaster()}) =>
    forecaster.willNotSurvive(o.raw);
