// Blood-work markers you can enter by hand — the vocabulary, not the storage.
//
// WHY REFERENCE RANGES ARE HERE AT ALL, AND WHAT THEY ARE NOT.
// A number like "ferritin 42" means nothing on its own, so a tracker that
// stores bare numbers is a spreadsheet with extra steps. The ranges below let
// a value render as in or out of range and let a chart draw a band.
//
// They are NOT a diagnosis and NOT this app's opinion of your health. Every
// laboratory publishes its own reference interval, derived from its own assay
// and its own local population, and those differ enough that a value inside
// one lab's range can sit outside another's. **The range printed on your own
// report is the one that applies to you.** So each entry here is marked with
// where the interval came from, a value outside it is styled as "outside the
// typical range" rather than "high"/"abnormal", and nothing in the app ever
// tells you what to do about it.
//
// Units are a fixed list per marker rather than free-form: the catalogue's own,
// plus the others labs print that have a published conversion. A result keeps
// the unit it was entered in and the INTERVAL is converted to it, never the
// result. Anything in a unit not listed is a marker of the user's own.

import 'package:flutter/foundation.dart';

enum LabCategory {
  blood,
  iron,
  metabolic,
  lipids,
  hormones,
  vitamins,
  inflammation,
  organ,
}

/// Which reference interval applies. Several markers genuinely differ by sex,
/// and collapsing them to one range would mark a large share of normal results
/// as out of range — which is exactly the kind of false alarm that makes a
/// feature like this harmful rather than useful.
enum LabRefScope { any, male, female }

@immutable
class LabRefRange {
  const LabRefRange({
    required this.low,
    required this.high,
    this.scope = LabRefScope.any,
  });

  final double low;
  final double high;
  final LabRefScope scope;

  bool appliesTo(String? sex) => switch (scope) {
    LabRefScope.any => true,
    LabRefScope.male => sex == 'm' || sex == 'male',
    LabRefScope.female => sex == 'f' || sex == 'female',
  };

  bool contains(double v) => v >= low && v <= high;
}

/// Another unit labs print a marker in, as `value * factor + offset` from the
/// marker's own unit.
///
/// Factors: Merck Manual, conventional to SI units
/// (https://www.merckmanuals.com/medical-calculators/SI_chem-ja.htm), except
/// vitamin B12 and haemoglobin (https://pmc.ncbi.nlm.nih.gov/articles/PMC10911431/)
/// and free T4 (https://mayocliniclabs.com/order-tests/si-unit-conversion.html).
/// Powers of ten are only a change of prefix or volume.
@immutable
class LabUnit {
  const LabUnit(this.unit, this.factor, {this.offset = 0, required this.decimals});

  final String unit;
  final double factor;
  final double offset;

  /// Digits the converted interval is rounded to, as labs print it.
  final int decimals;

  double convert(double v) =>
      double.parse((v * factor + offset).toStringAsFixed(decimals));
}

@immutable
class LabMarker {
  const LabMarker({
    required this.key,
    required this.label,
    required this.unit,
    required this.category,
    this.ranges = const [],
    this.otherUnits = const [],
    this.decimals = 1,
    this.note,
    this.custom = false,
  });

  /// Stable storage key. Labels can change; this cannot, or history orphans.
  final String key;
  final String label;
  final String unit;
  final LabCategory category;

  /// Typical adult reference intervals. Empty means the app shows the value
  /// with no band at all rather than inventing one.
  final List<LabRefRange> ranges;

  /// The units besides [unit] a result can be entered and judged in.
  final List<LabUnit> otherUnits;
  final int decimals;

  /// Shown under the value when there is something the number alone hides.
  final String? note;
  final bool custom;

  /// The interval that applies to [sex], or null when none is defined for
  /// them. Sex-specific entries win over an `any` entry.
  LabRefRange? rangeFor(String? sex) {
    LabRefRange? fallback;
    for (final r in ranges) {
      if (r.scope == LabRefScope.any) {
        fallback ??= r;
      } else if (r.appliesTo(sex)) {
        return r;
      }
    }
    return fallback;
  }

  /// Whether [value] sits inside the applicable interval. Null when there is
  /// no interval to judge against — which must render as "no opinion", never
  /// as "fine".
  bool? inRange(double value, {String? sex}) => rangeFor(sex)?.contains(value);

  /// The interval for a result stored under [stored], in that same unit, or
  /// null when there is none. A CSV import keeps whatever unit the row carried,
  /// so 5.4 mmol/L glucose can sit next to a 70–99 mg/dL interval; comparing
  /// the two as they are would paint a normal value as out of range. Only a
  /// unit in [otherUnits] is converted. Any other gets no interval, since
  /// converting it would be a guess.
  LabRefRange? rangeIn(Object? stored, {String? sex}) {
    final range = rangeFor(sex);
    if (range == null || judgesUnit(stored)) return range;
    final u = stored.toString().trim();
    for (final o in otherUnits) {
      if (o.unit == u) {
        return LabRefRange(
            low: o.convert(range.low),
            high: o.convert(range.high),
            scope: range.scope);
      }
    }
    return null;
  }

  /// Whether [stored] is the unit [ranges] are written in. No stored unit
  /// means the result was entered in the catalogue's own unit. The match is
  /// exact on purpose: a mismatch only costs the verdict, a false match
  /// costs a wrong one.
  bool judgesUnit(Object? stored) {
    final u = stored?.toString().trim() ?? '';
    return u.isEmpty || u == unit;
  }

  String format(double v) => v.toStringAsFixed(decimals);
  String formatWithUnit(double v) => '${format(v)} $unit';
}

/// Common adult panels. Intervals are widely published typical adult ranges;
/// they are a display aid, and the interval on your own report wins.
const kLabMarkers = <LabMarker>[
  // ── Blood count ──────────────────────────────────────────────────────────
  LabMarker(
    key: 'hemoglobin',
    label: 'Haemoglobin',
    unit: 'g/dL',
    otherUnits: [LabUnit('g/L', 10, decimals: 0)],
    category: LabCategory.blood,
    ranges: [
      LabRefRange(low: 13.5, high: 17.5, scope: LabRefScope.male),
      LabRefRange(low: 12.0, high: 15.5, scope: LabRefScope.female),
    ],
  ),
  LabMarker(
    key: 'hematocrit',
    label: 'Haematocrit',
    unit: '%',
    otherUnits: [LabUnit('L/L', 0.01, decimals: 2)],
    category: LabCategory.blood,
    ranges: [
      LabRefRange(low: 38.8, high: 50.0, scope: LabRefScope.male),
      LabRefRange(low: 34.9, high: 44.5, scope: LabRefScope.female),
    ],
  ),
  // MCV and RDW: https://www.statpearls.com/AdultLabNormals.html
  // White cells and lymphocytes: MedlinePlus,
  // https://medlineplus.gov/ency/article/003643.htm and 003657.htm
  LabMarker(
    key: 'mcv',
    label: 'MCV',
    unit: 'fL',
    category: LabCategory.blood,
    ranges: [LabRefRange(low: 80, high: 100)],
  ),
  LabMarker(
    key: 'rdw',
    label: 'RDW',
    unit: '%',
    category: LabCategory.blood,
    ranges: [LabRefRange(low: 11.5, high: 14.5)],
  ),
  LabMarker(
    key: 'wbc',
    label: 'White blood cells',
    unit: '10⁹/L',
    otherUnits: [
      LabUnit('10³/µL', 1, decimals: 1),
      LabUnit('/µL', 1000, decimals: 0),
    ],
    category: LabCategory.blood,
    ranges: [LabRefRange(low: 4.5, high: 11.0)],
  ),
  // The share of white cells, not the absolute count.
  LabMarker(
    key: 'lymphocytes_pct',
    label: 'Lymphocytes',
    unit: '%',
    category: LabCategory.blood,
    ranges: [LabRefRange(low: 20, high: 40)],
  ),
  // ── Iron ─────────────────────────────────────────────────────────────────
  LabMarker(
    key: 'ferritin',
    label: 'Ferritin',
    unit: 'ng/mL',
    otherUnits: [LabUnit('µg/L', 1, decimals: 0)],
    category: LabCategory.iron,
    decimals: 0,
    ranges: [
      LabRefRange(low: 30, high: 400, scope: LabRefScope.male),
      LabRefRange(low: 15, high: 200, scope: LabRefScope.female),
    ],
    note: 'Rises with inflammation, so a normal value does not by itself rule '
        'out low iron stores.',
  ),
  LabMarker(
    key: 'transferrin_saturation',
    label: 'Transferrin saturation',
    unit: '%',
    category: LabCategory.iron,
    decimals: 0,
    ranges: [LabRefRange(low: 20, high: 50)],
  ),
  // ── Metabolic ────────────────────────────────────────────────────────────
  LabMarker(
    key: 'hba1c',
    label: 'HbA1c',
    unit: '%',
    // NGSP = 0.09148 × IFCC + 2.152, solved for IFCC.
    // https://ngsp.org/ifccngsp.asp
    otherUnits: [
      LabUnit('mmol/mol', 1 / 0.09148, offset: -2.152 / 0.09148, decimals: 0),
    ],
    category: LabCategory.metabolic,
    ranges: [LabRefRange(low: 4.0, high: 5.6)],
    note: 'Reflects roughly the last three months, not today.',
  ),
  LabMarker(
    key: 'glucose_fasting',
    label: 'Fasting glucose',
    unit: 'mg/dL',
    otherUnits: [LabUnit('mmol/L', 0.05551, decimals: 1)],
    category: LabCategory.metabolic,
    decimals: 0,
    ranges: [LabRefRange(low: 70, high: 99)],
  ),
  LabMarker(
    key: 'insulin_fasting',
    label: 'Fasting insulin',
    unit: 'µIU/mL',
    otherUnits: [LabUnit('mIU/L', 1, decimals: 1)],
    category: LabCategory.metabolic,
    ranges: [LabRefRange(low: 2.6, high: 24.9)],
  ),
  // ── Lipids ───────────────────────────────────────────────────────────────
  LabMarker(
    key: 'cholesterol_total',
    label: 'Total cholesterol',
    unit: 'mg/dL',
    otherUnits: [LabUnit('mmol/L', 0.02586, decimals: 1)],
    category: LabCategory.lipids,
    decimals: 0,
    ranges: [LabRefRange(low: 0, high: 200)],
  ),
  LabMarker(
    key: 'ldl',
    label: 'LDL cholesterol',
    unit: 'mg/dL',
    otherUnits: [LabUnit('mmol/L', 0.02586, decimals: 1)],
    category: LabCategory.lipids,
    decimals: 0,
    ranges: [LabRefRange(low: 0, high: 100)],
  ),
  LabMarker(
    key: 'hdl',
    label: 'HDL cholesterol',
    unit: 'mg/dL',
    otherUnits: [LabUnit('mmol/L', 0.02586, decimals: 1)],
    category: LabCategory.lipids,
    decimals: 0,
    ranges: [
      LabRefRange(low: 40, high: 200, scope: LabRefScope.male),
      LabRefRange(low: 50, high: 200, scope: LabRefScope.female),
    ],
  ),
  LabMarker(
    key: 'triglycerides',
    label: 'Triglycerides',
    unit: 'mg/dL',
    otherUnits: [LabUnit('mmol/L', 0.0113, decimals: 1)],
    category: LabCategory.lipids,
    decimals: 0,
    ranges: [LabRefRange(low: 0, high: 150)],
  ),
  LabMarker(
    key: 'apob',
    label: 'ApoB',
    unit: 'mg/dL',
    otherUnits: [LabUnit('g/L', 0.01, decimals: 2)],
    category: LabCategory.lipids,
    decimals: 0,
    ranges: [LabRefRange(low: 0, high: 90)],
  ),
  // ── Hormones ─────────────────────────────────────────────────────────────
  LabMarker(
    key: 'tsh',
    label: 'TSH',
    unit: 'mIU/L',
    otherUnits: [LabUnit('µIU/mL', 1, decimals: 2)],
    decimals: 2,
    category: LabCategory.hormones,
    ranges: [LabRefRange(low: 0.4, high: 4.0)],
  ),
  LabMarker(
    key: 'free_t4',
    label: 'Free T4',
    unit: 'ng/dL',
    otherUnits: [
      LabUnit('pmol/L', 12.87, decimals: 1),
      LabUnit('pg/mL', 10, decimals: 1),
    ],
    decimals: 2,
    category: LabCategory.hormones,
    ranges: [LabRefRange(low: 0.8, high: 1.8)],
  ),
  LabMarker(
    key: 'testosterone_total',
    label: 'Total testosterone',
    unit: 'ng/dL',
    otherUnits: [
      LabUnit('nmol/L', 0.0347, decimals: 1),
      LabUnit('ng/mL', 0.01, decimals: 2),
    ],
    decimals: 0,
    category: LabCategory.hormones,
    ranges: [
      LabRefRange(low: 300, high: 1000, scope: LabRefScope.male),
      LabRefRange(low: 15, high: 70, scope: LabRefScope.female),
    ],
    note: 'Varies through the day — morning draws are the comparable ones.',
  ),
  LabMarker(
    key: 'cortisol_am',
    label: 'Morning cortisol',
    unit: 'µg/dL',
    otherUnits: [LabUnit('nmol/L', 27.59, decimals: 0)],
    category: LabCategory.hormones,
    ranges: [LabRefRange(low: 6, high: 23)],
  ),
  // ── Vitamins & minerals ──────────────────────────────────────────────────
  LabMarker(
    key: 'vitamin_d',
    label: 'Vitamin D (25-OH)',
    unit: 'ng/mL',
    otherUnits: [
      LabUnit('nmol/L', 2.496, decimals: 0),
      LabUnit('µg/L', 1, decimals: 0),
    ],
    decimals: 0,
    category: LabCategory.vitamins,
    ranges: [LabRefRange(low: 30, high: 100)],
  ),
  LabMarker(
    key: 'vitamin_b12',
    label: 'Vitamin B12',
    unit: 'pg/mL',
    otherUnits: [
      LabUnit('pmol/L', 0.738, decimals: 0),
      LabUnit('ng/L', 1, decimals: 0),
    ],
    decimals: 0,
    category: LabCategory.vitamins,
    ranges: [LabRefRange(low: 200, high: 900)],
  ),
  LabMarker(
    key: 'folate',
    label: 'Folate',
    unit: 'ng/mL',
    otherUnits: [
      LabUnit('nmol/L', 2.266, decimals: 1),
      LabUnit('µg/L', 1, decimals: 1),
    ],
    category: LabCategory.vitamins,
    ranges: [LabRefRange(low: 3.0, high: 20.0)],
  ),
  LabMarker(
    key: 'magnesium',
    label: 'Magnesium',
    unit: 'mg/dL',
    otherUnits: [LabUnit('mmol/L', 0.411, decimals: 2)],
    decimals: 2,
    category: LabCategory.vitamins,
    ranges: [LabRefRange(low: 1.7, high: 2.2)],
  ),
  // ── Inflammation ─────────────────────────────────────────────────────────
  LabMarker(
    key: 'crp_hs',
    label: 'hs-CRP',
    unit: 'mg/L',
    otherUnits: [LabUnit('mg/dL', 0.1, decimals: 2)],
    decimals: 2,
    category: LabCategory.inflammation,
    ranges: [LabRefRange(low: 0, high: 3.0)],
    note: 'Any recent infection or hard training block can lift this.',
  ),
  // ── Liver & kidney ───────────────────────────────────────────────────────
  LabMarker(
    key: 'alt',
    label: 'ALT',
    unit: 'U/L',
    decimals: 0,
    category: LabCategory.organ,
    ranges: [
      LabRefRange(low: 7, high: 55, scope: LabRefScope.male),
      LabRefRange(low: 7, high: 45, scope: LabRefScope.female),
    ],
  ),
  LabMarker(
    key: 'ast',
    label: 'AST',
    unit: 'U/L',
    decimals: 0,
    category: LabCategory.organ,
    ranges: [LabRefRange(low: 8, high: 48)],
  ),
  // ALP and albumin: MedlinePlus,
  // https://medlineplus.gov/ency/article/003470.htm and 003480.htm
  LabMarker(
    key: 'alp',
    label: 'Alkaline phosphatase',
    unit: 'U/L',
    decimals: 0,
    category: LabCategory.organ,
    ranges: [LabRefRange(low: 40, high: 129)],
  ),
  LabMarker(
    key: 'albumin',
    label: 'Albumin',
    unit: 'g/dL',
    otherUnits: [LabUnit('g/L', 10, decimals: 0)],
    category: LabCategory.organ,
    ranges: [LabRefRange(low: 3.4, high: 5.4)],
  ),
  LabMarker(
    key: 'creatinine',
    label: 'Creatinine',
    unit: 'mg/dL',
    otherUnits: [LabUnit('µmol/L', 88.4, decimals: 0)],
    decimals: 2,
    category: LabCategory.organ,
    ranges: [
      LabRefRange(low: 0.74, high: 1.35, scope: LabRefScope.male),
      LabRefRange(low: 0.59, high: 1.04, scope: LabRefScope.female),
    ],
    note: 'Muscle mass lifts this, so it reads high in some athletes without '
        'anything being wrong.',
  ),
  LabMarker(
    key: 'egfr',
    label: 'eGFR',
    unit: 'mL/min/1.73m²',
    decimals: 0,
    category: LabCategory.organ,
    ranges: [LabRefRange(low: 90, high: 200)],
  ),
];

final Map<String, LabMarker> kLabMarkersByKey = {
  for (final m in kLabMarkers) m.key: m,
};

/// Resolve a stored key, preferring the shipped catalogue so a future built-in
/// always wins over a same-named custom (otherwise one key would mean two
/// different things on two installs).
LabMarker? labMarker(String key, {List<LabMarker> custom = const []}) {
  final builtIn = kLabMarkersByKey[key];
  if (builtIn != null) return builtIn;
  for (final c in custom) {
    if (c.key == key) return c;
  }
  return null;
}

/// Storage key for a user-defined marker. Prefixed so it can never collide
/// with a catalogue key added in a later release.
String customLabMarkerKey(String label) {
  final slug = label
      .toLowerCase()
      // Letters of any script: a name in Cyrillic or Thai must not come out
      // empty, or every such marker would share one key.
      .replaceAll(RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true), '_')
      .replaceAll(RegExp(r'^_+|_+$'), '');
  return 'custom_$slug';
}
