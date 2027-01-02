// The cycle-symptom vocabulary, shared by the cycle screen and the importer
// that checks a cycle sheet against it.

/// What the user may attach to a day. A short, plain, non-diagnostic list —
/// these are observations, not symptoms of anything the app claims to know.
const kCycleSymptoms = <String>[
  'cramps',
  'headache',
  'bloating',
  'fatigue',
  'low mood',
  'acne',
  'tender breasts',
  'nausea',
];

/// How much she bled, lightest first.
const kCycleBleeding = <String>['spotting', 'light', 'medium', 'heavy'];

/// Stored for a day she logged as bleeding without saying how much.
const kCycleBled = 'unknown';
