import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ai/briefing_engine.dart' show kSweepMetrics;
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart'
    show kHomeWearableRows, kHealthWearableRows;
import 'package:openstrap_edge/ui2/screens/month_grid.dart' show kGridMetrics;
import 'package:shared_preferences/shared_preferences.dart';

// Settings › Vitals only hides a score wherever its key appears. These pin
// the one shared list against each key space that lists metrics, so a
// renamed or new score key fails here instead of leaking onto a screen.
void main() {
  test('scores are scores, vitals are not', () {
    for (final k in ['readiness', 'recovery', 'strain', 'trimp', 'stress',
        'recovery_indicator', 'ans_status', 'ans_rate']) {
      expect(isScoreKey(k), isTrue, reason: k);
    }
    for (final k in ['rhr', 'resting_hr', 'rmssd', 'hrv', 'tst_min', 'sleep',
        'steps', 'spo2', 'skin_temp', 'resp_rate', 'nightly_rmssd_ms']) {
      expect(isScoreKey(k), isFalse, reason: k);
    }
  });

  test('each key space keeps its vitals and loses only its scores', () {
    final spaces = {
      'sweep': kSweepMetrics.keys.toList(),
      'grid': kGridMetrics,
      'home wearable': kHomeWearableRows,
      'health wearable': kHealthWearableRows,
    };
    for (final MapEntry(key: name, value: keys) in spaces.entries) {
      final kept = keys.where((k) => !isScoreKey(k)).toList();
      expect(kept, isNotEmpty, reason: '$name would be empty');
    }
    expect(kSweepMetrics.keys.where(isScoreKey), ['recovery', 'strain']);
    expect(kGridMetrics.where(isScoreKey), ['readiness', 'strain']);
    expect(kHomeWearableRows.where(isScoreKey), ['readiness', 'strain']);
    expect(kHealthWearableRows.where(isScoreKey), ['stress']);
  });

  test('no surface widens the score check with its own key', () {
    // `isScoreKey(k) || k == 'recommended_bedtime'` and
    // `k.startsWith('recovery') || isScoreKey(k)` both shipped: a key the
    // shared set missed, patched where it leaked. The key goes in
    // [VitalsOnlyMode.scoreKeys] so every other surface hides it too.
    final local = RegExp(r"""(==|!=)\s*'|startsWith\(\s*'""");
    final hits = [
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File && f.path.endsWith('.dart'))
          for (final (i, line) in f.readAsLinesSync().indexed)
            if ((line.contains('isScoreKey') || line.contains('.hides(')) &&
                local.hasMatch(line))
              '${f.path}:${i + 1}: ${line.trim()}',
    ];
    expect(hits, isEmpty);
  });

  test('background code reads the store, not the Prefs cache', () {
    // Derive, notifications, sync, integrations and the widget push run
    // headless or off the UI isolate, where the [Prefs] cache was never
    // loaded: `.on` (and `.hides`, built on it) reads "off" there and the
    // scores leak. They read [VitalsOnlyMode.stored].
    final uiOnly = RegExp(r'VitalsOnlyMode\.instance\.(on|hides|visible)\b');
    final hits = [
      for (final dir in ['compute', 'notify', 'sync', 'integrations', 'widget'])
        for (final f in Directory('lib/$dir').listSync(recursive: true))
          if (f is File && f.path.endsWith('.dart'))
            for (final (i, line) in f.readAsLinesSync().indexed)
              if (uiOnly.hasMatch(line)) '${f.path}:${i + 1}: ${line.trim()}',
    ];
    expect(hits, isEmpty);
  });

  test('hides/visible follow the setting', () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    final m = VitalsOnlyMode.instance;
    m.set(false);
    expect(m.hides('strain'), isFalse);
    expect(m.visible(['readiness', 'resting_hr']), ['readiness', 'resting_hr']);
    m.set(true);
    expect(m.hides('strain'), isTrue);
    expect(m.hides('resting_hr'), isFalse);
    expect(m.visible(['readiness', 'resting_hr']), ['resting_hr']);
    expect(await VitalsOnlyMode.stored(), isTrue);
    m.set(false);
  });
}
