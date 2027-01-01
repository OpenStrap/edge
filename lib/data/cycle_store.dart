// What is stored about her cycle, as the engine's [CycleLog], and back.
//
// Periods and bleeding are rows (`cycle_log`, `cycle_symptom`). What applies to
// her, a pause and the small answers live in the profile, which never leaves
// the phone in an export.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:openstrap_analytics/onehz.dart';

import '../compute/derivation_engine.dart' show skinTempAdmittedDates;
import '../sync/reset_gate.dart';
import 'cycle_symptoms.dart' show kCycleBled;
import 'db.dart';

/// Bumped on every save, so Home, Health and Cycle agree.
final cycleChanged = ValueNotifier<int>(0);

@immutable
class CycleRecord {
  const CycleRecord(this.log,
      {this.symptoms = const {}, this.nights = const {}, this.homeDoneOn});
  final CycleLog log;
  final Map<int, List<String>> symptoms;
  final CycleNights nights;

  /// Last day she answered on Home. One answer a day.
  final int? homeDoneOn;

  CycleRecord withLog(CycleLog log, {int? homeDoneOn}) => CycleRecord(log,
      symptoms: symptoms,
      nights: nights,
      homeDoneOn: homeDoneOn ?? this.homeDoneOn);

  /// Back to [was], except her symptoms: those are not part of what is undone.
  CycleRecord undoneTo(CycleRecord was) => CycleRecord(was.log,
      symptoms: symptoms, nights: nights, homeDoneOn: was.homeDoneOn);

  CycleView view(int today) => CycleView(log, today, nights: nights);
}

const _modes = {
  'cycling': CycleMode.natural,
  'contraception': CycleMode.hormonal,
  'none': CycleMode.none,
};
String? _modeKey(CycleMode m) =>
    _modes.entries.where((e) => e.value == m).firstOrNull?.key;

int? _day(Object? label) =>
    label is String && RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(label) &&
            DateTime.tryParse(label) != null
        ? cycleDayOf(label)
        : null;
String? _label(int? day) => day == null ? null : cycleDayLabel(day);

/// [rows] of `cycle_log`, [symptoms] of `cycle_symptom`, both as stored.
CycleRecord cycleRecordOf(
  List<Map<String, dynamic>> rows,
  List<Map<String, dynamic>> symptoms,
  Map<String, dynamic>? profile,
  int today, {
  CycleNights nights = const {},
}) {
  final periods = <CyclePeriod>[], bleeding = <int, String>{};
  final starts = [
    for (final r in rows)
      if (_day(r['date']) case final d? when d <= today) (d, r)
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  for (final (d, r) in starts) {
    final last = periods.lastOrNull;
    void end(int at) => periods.last =
        CyclePeriod(last!.start, at, afterGap: last.afterGap);
    if (r['kind'] == 'end') {
      if (last != null && last.end == null && d - last.start < 15) end(d);
      continue;
    }
    if (r['kind'] != 'start') continue;
    final told = _day(r['end_date']);
    final stop = told != null && told >= d && told <= today ? told : null;
    // Before periods had an end, some days of one were logged as starts.
    if (last != null && last.end == null && d - last.start < 10) {
      bleeding[d] = '';
      if (stop != null) end(stop);
      continue;
    }
    // Her next start always counts: an end never runs over it.
    if (last != null && (last.end ?? 0) >= d) end(d - 1);
    periods.add(CyclePeriod(d, stop, afterGap: r['after_gap'] == 1));
  }
  final said = <int, List<String>>{};
  for (final r in symptoms) {
    final d = _day(r['date']);
    if (d == null) continue;
    if (r['bleeding'] case final String b) {
      bleeding[d] = b == kCycleBled ? '' : b;
    }
    try {
      said[d] = [
        for (final x in jsonDecode('${r['symptoms_json']}') as List)
          if (x is String) x
      ];
    } catch (_) {/* an unreadable list shows as none */}
  }

  final raw = profile?['cycle_state'];
  final st = raw is Map ? raw : const {};
  final mode = _modes[profile?['repro_state']] ?? CycleMode.unsaid;
  var log = CycleLog(
    periods: periods,
    bleeding: bleeding,
    mode: mode,
    modeBefore: _modes[st['before']] ?? CycleMode.unsaid,
    pausedOn: _day(st['paused_on']),
    closedByPause: st['closed'] == true,
    waitingAfterPause: st['waiting'] == true,
    notYetOn: _day(st['not_yet']),
    stillGoingOn: _day(st['still']),
    tellFertile: st['tell'] == true,
    toldFertileIn: _day(st['told']),
  ).settled(today);
  if (mode == CycleMode.none && log.pausedOn == null) {
    // Chosen before the day was kept: nothing since her last period counts.
    final last = log.periods.lastOrNull;
    log = log.copyWith(
        pausedOn: last == null ? today : (last.end ?? today - 1) + 1);
  }
  return CycleRecord(log,
      symptoms: said, nights: nights, homeDoneOn: _day(st['home']));
}

/// The rows to replace to get from [a] to [b]; see [LocalDb.saveCycle].
List<({String from, String before, Map<String, Object?>? row})> _periodChanges(
    CycleLog a, CycleLog b) {
  (int, int?, bool) key(CyclePeriod p) =>
      (p.start, p.guessedEnd ? null : p.end, p.afterGap);
  final was = {for (final p in a.periods) key(p)},
      now = {for (final p in b.periods) key(p)};
  final gone = [
    for (final (i, p) in a.periods.indexed)
      if (!now.contains(key(p)))
        (
          p.start,
          // With the 'end' row and the extra starts read as part of it.
          [
            math.max(p.start + 15, (p.end ?? 0) + 1),
            if (i + 1 < a.periods.length) a.periods[i + 1].start,
          ].reduce(math.min)
        )
  ];
  final added = [
    for (final p in b.periods)
      if (!was.contains(key(p)))
        {
          'date': cycleDayLabel(p.start),
          'kind': 'start',
          'end_date': p.guessedEnd ? null : _label(p.end),
          'after_gap': p.afterGap ? 1 : 0,
        }
  ];
  return [
    for (var i = 0; i < gone.length || i < added.length; i++)
      (
        from: i < gone.length ? cycleDayLabel(gone[i].$1) : '',
        before: i < gone.length ? cycleDayLabel(gone[i].$2) : '',
        row: i < added.length ? added[i] : null,
      )
  ];
}

Map<String, Object?> _stateOf(CycleRecord r) => {
      'before': _modeKey(r.log.modeBefore),
      'paused_on': _label(r.log.pausedOn),
      'closed': r.log.closedByPause,
      'waiting': r.log.waitingAfterPause,
      'not_yet': _label(r.log.notYetOn),
      'still': _label(r.log.stillGoingOn),
      'tell': r.log.tellFertile,
      'told': _label(r.log.toldFertileIn),
      'home': _label(r.homeDoneOn),
    };

Map<String, String?> _bleedingChanges(CycleLog a, CycleLog b, bool replaced) =>
    {
      for (final d in {...a.bleeding.keys, ...b.bleeding.keys})
        // A day known only from a marker goes with that marker: write it out.
        if (a.bleeding[d] != b.bleeding[d] || replaced && b.bleeding[d] == '')
          cycleDayLabel(d): b.bleeding[d] == '' ? kCycleBled : b.bleeding[d],
    };

Future<void> _saveRows(CycleLog a, CycleLog b) async {
  final periods = _periodChanges(a, b);
  final bled = _bleedingChanges(a, b, periods.isNotEmpty);
  if (periods.isNotEmpty || bled.isNotEmpty) {
    await LocalDb.saveCycle(periods, bled);
  }
}

Future<void> _saving = Future.value();

/// Store what differs between [a] and [b]. [saveProfile] is the profile writer.
/// When it fails the rows go back too, so nothing is left half saved. One save
/// at a time: taking one back must not take a later one with it.
Future<void> saveCycleRecord(
  CycleRecord a,
  CycleRecord b,
  Future<Object?> Function(Map<String, dynamic>)? saveProfile,
) {
  final reset = ResetGate.generation;
  final save = _saving.then((_) => _save(a, b, saveProfile, reset));
  _saving = save.then((_) {}, onError: (_) {});
  return save;
}

Future<void> _save(
  CycleRecord a,
  CycleRecord b,
  Future<Object?> Function(Map<String, dynamic>)? saveProfile,
  int reset,
) async {
  // Everything was deleted since: nothing of hers is written back.
  if (ResetGate.changedSince(reset)) return;
  final patch = <String, dynamic>{
    if (a.log.mode != b.log.mode) 'repro_state': _modeKey(b.log.mode),
    if (!mapEquals(_stateOf(a), _stateOf(b))) 'cycle_state': _stateOf(b),
  };
  if (patch.isNotEmpty && saveProfile == null) {
    throw StateError('no profile to save to');
  }
  await _saveRows(a.log, b.log);
  if (patch.isNotEmpty) {
    try {
      await saveProfile!(patch);
    } catch (_) {
      if (!ResetGate.changedSince(reset)) await _saveRows(b.log, a.log);
      rethrow;
    }
  }
  cycleChanged.value++;
}

/// How far back her nights are read.
// ponytail: about a year keeps a tap under a frame or two; cache past cycles
// if longer histories ever need their nights.
const _kNightsBack = 400;

/// Her nights, keyed by the day she woke up: overnight heart rate, breathing
/// and skin temperature from the device she wears now. One device only: another
/// sits elsewhere and reads differently, which would look like a change in her.
/// Days another app scored are left out.
Future<CycleNights> cycleNights(int today) async {
  final imported =
      await LocalDb.importedDates(executor: await LocalDb.instance);
  // Imported days first out: they must not decide which device she wears.
  final versions = [
    for (final r in await LocalDb.metricSeriesVersions())
      if (!imported.contains(r['date'])) r
  ];
  if (versions.isEmpty) return const {};
  // No stamp: the first band generation, before days carried one.
  String familyOf(Map<String, dynamic> r) =>
      r['device_family'] as String? ?? 'gen4';
  final family = familyOf(versions.last);
  final from = cycleDayLabel(today - _kNightsBack);
  final measured = {
    for (final r in versions)
      if (familyOf(r) == family) '${r['date']}'
  };
  Future<Map<int, double>> read(String key, Set<String> dates,
          [double scale = 1]) async =>
      {
        for (final r in await LocalDb.metricSeries(key, from: from))
          if (dates.contains(r['date']))
            if ((_day(r['date']), r['value']) case (final d?, final num v)
                when d <= today)
              d: v * scale
      };
  // The first generation's sensor gives counts, every other device hundredths
  // of a degree.
  final counts = family == 'gen4';
  final temp = await read(
      'skin_temp_adc',
      skinTempAdmittedDates(measured, imported, const {}, versions),
      counts ? 1 : .01);
  return {
    for (final (k, v) in [
      (counts ? CycleSignal.counts : CycleSignal.celsius, temp),
      (CycleSignal.breathing, await read('resp_rate', measured)),
      (CycleSignal.heartRate, await read('rhr', measured)),
    ])
      if (v.isNotEmpty) k: v
  };
}
