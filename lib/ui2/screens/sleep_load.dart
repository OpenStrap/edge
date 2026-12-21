import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../data/day_label.dart';
import '../../data/local_repository.dart';
import '../../state/app_state.dart';
import '../skeleton/load_memory.dart';
import '../skeleton/shown.dart';
import 'rough_night.dart';
import 'sleep_detail.dart';

enum SleepSection { dates, night, signals, history, observation }

/// Owns Sleep's request and correction permissions. The latest night can be
/// held over, so the resolved date replaces the requested one before any
/// reading is published.
class SleepLoad extends ChangeNotifier implements SectionSource {
  SleepLoad({
    required this.repo,
    required this.app,
    required this.settings,
    required this.observation,
    required String? day,
    SleepData? handed,
  }) : _day = day {
    if (handed != null) {
      _loading = false;
      _dates = handed;
      final about = _about(handed.day);
      for (final key in SleepSection.values) {
        _sections[key] = SectionValue(
          about,
          _cause,
          key == SleepSection.observation ? null : handed,
        );
      }
    }
  }

  final LocalRepository? Function() repo;
  final AppState? Function() app;
  final List<Object> Function() settings;
  final Future<RoughNight?> Function(LocalRepository, String) observation;

  final _sections = <SleepSection, SectionState<Object?>>{};
  String? _day;
  SleepData _dates = const SleepData();
  int _token = 0;
  bool _loading = true, _failed = false, _disposed = false;
  // The rough-night read failed. Apart from `_failed` on purpose: that one
  // gates corrections and the plan footer, which this read does not touch.
  bool _observationFailed = false;

  // Set once the night and the permission probe are in and only the
  // rough-night read is left. Corrections need the first two, not the third.
  bool _observationPhase = false;

  /// A refresh is still reading what a correction depends on. False once only
  /// the rough-night read remains, which a correction does not wait for.
  bool get correctionPending => _loading && !_observationPhase;
  LoadCause _cause = LoadCause.initial;

  String? get day => _day;
  SleepData get dates => _dates;
  bool get loading => _loading;
  bool get failed => _failed;
  bool get observationFailed => _observationFailed;
  LoadCause get cause => _cause;
  int get request => _token;
  SleepData? get night => switch (_sections[SleepSection.night]) {
    SectionValue(:final data) => data as SleepData?,
    _ => null,
  };

  bool _correctable = false, _recordingsPruned = false;
  bool _wholeNightKept = false, _confirmable = false;
  bool get correctable => _correctable;
  bool get recordingsPruned => _recordingsPruned;
  bool get wholeNightKept => _wholeNightKept;
  bool get confirmable => _confirmable;

  About _about(String? day) =>
      About.day('sleep', day ?? todayLabel(), settings());

  @override
  SectionState<Object?>? section(Object key) => key is SleepSection
      ? _sections[key] ?? SectionUnread(_about(_day), _cause)
      : null;

  Future<void> showDay(String day) {
    _day = sleepStepperDay(day, _dates.latestDay);
    return refresh(LoadCause.day);
  }

  // Rejecting the latest night can change which one Home serves. Keep the
  // edited day pinned through a failed read so retry checks the same edit.
  Future<void> afterOverride(String edited) async {
    if (_day == null && _dates.day == edited) _day = edited;
    // Not awaited to its end: the rough-night read at the tail of a refresh is
    // not something the edit waits for. `refresh` sets its state before its
    // first await, so [correctionPending] is already true here.
    unawaited(refresh(LoadCause.background));
    // A newer read can overtake this one. The edit is judged on the night the
    // latest read lands, never on the stale one still on screen.
    while (correctionPending && !_disposed) {
      await _settled();
    }
    if (!_disposed && !_failed && !correctionPending) {
      _day = sleepDayAfterOverride(_day, edited, _dates.latestDay);
      notifyListeners();
    }
  }

  Completer<void>? _idle;
  Future<void> _settled() => !correctionPending || _disposed
      ? Future.value()
      : (_idle ??= Completer<void>()).future;

  void _release() {
    _idle?.complete();
    _idle = null;
  }

  final Set<String> _dismissedObservations = {};

  void dismissObservation() {
    final key = SleepSection.observation;
    final day = _dates.day ?? _day;
    if (day != null) _dismissedObservations.add(day);
    _observationFailed = false;
    _sections[key] = SectionValue(section(key)!.about, _cause, null);
    notifyListeners();
  }

  Future<void> refresh(LoadCause cause) async {
    if (_disposed) return;
    final token = ++_token;
    bool newest() => !_disposed && token == _token;
    final elapsed = Stopwatch()..start();
    final repository = repo();
    final state = app();
    final want = _day;
    var about = _about(want ?? _dates.latestDay);
    _cause = cause;
    _loading = true;
    _failed = false;
    _observationFailed = false;
    _observationPhase = false;
    // A retained reading is no assurance the underlying recording still exists.
    _correctable = _recordingsPruned = _wholeNightKept = _confirmable = false;

    void unread() {
      for (final key in SleepSection.values) {
        final asked = switch (_sections[key]) {
          SectionUnread(cause: final c, about: final a)
              when c.requested && a == about && !cause.requested =>
            c,
          _ => cause,
        };
        _sections[key] = SectionUnread(about, asked);
      }
    }

    unread();
    notifyListeners();
    Future<void>? permission;
    void publish(SleepSection key, SleepData data) {
      if (!newest()) return;
      if (key == SleepSection.dates) {
        // A removed day can make pickDay fall back to a different night.
        // Its readings must be dated by the answer, including on retry.
        if (want != null && want != data.day) _day = data.day;
        _dates = data;
        about = _about(data.day);
        unread();
      } else {
        // Only a visible night can be edited while the charts load. For
        // an empty night a failed timeline must not start a database probe.
        if (data.hasNight || key == SleepSection.history) {
          permission ??= _authorize(state, data, newest);
        }
        // Later stages enrich the night with device tracks and recorded gaps.
        if (data.hasNight) {
          _sections[SleepSection.night] = SectionValue(about, cause, data);
        }
      }
      if (key != SleepSection.night) {
        _sections[key] = SectionValue(about, cause, data);
      }
      notifyListeners();
    }

    final failedSections = <SleepSection>{};
    void failSection(SleepSection key) {
      if (!newest()) return;
      failedSections.add(key);
      _sections[key] = SectionFailed(about, cause);
      notifyListeners();
    }

    try {
      final data = repository == null
          ? const SleepData()
          : await SleepData.load(
              repository,
              want: want,
              onSection: publish,
              onSectionFailed: failSection,
            );
      if (!newest()) return;
      if (data.day == null) {
        publish(SleepSection.dates, data);
        publish(SleepSection.night, data);
        publish(SleepSection.signals, data);
      }
      if (!failedSections.contains(SleepSection.history)) {
        publish(SleepSection.history, data);
      }
      await permission;
      if (!newest()) return;
      if (failedSections.isNotEmpty) _failed = true;
      // The empty state offers corrections. Wait for the permission probe
      // before saying there is nothing recorded or offering an edit.
      if (!data.hasNight) {
        if (failedSections.isNotEmpty) {
          _sections[SleepSection.night] = SectionFailed(about, cause);
        } else {
          _sections[SleepSection.night] = SectionValue(about, cause, data);
        }
        // Ready once the permission probe is done; the rough-night read
        // below is unrelated to it.
        notifyListeners();
      }
      // Only the rough-night read is left: corrections stop waiting here.
      _observationPhase = true;
      _release();
      notifyListeners();
      Object? rough;
      var obsFailed = false;
      if (repository != null &&
          data.day == todayLabel() &&
          !_dismissedObservations.contains(data.day)) {
        try {
          rough = await observation(repository, data.day!);
        } catch (_) {
          obsFailed = true;
        }
      }
      if (!newest()) return;
      final hidden = _dismissedObservations.contains(data.day);
      if (obsFailed && !hidden) {
        // The screen offers a retry for it, and nothing else waits on it.
        _observationFailed = true;
        _sections[SleepSection.observation] = SectionFailed(about, cause);
      } else {
        // A dismissed card stays gone, even when the read behind it failed.
        _sections[SleepSection.observation] =
            SectionValue(about, cause, hidden ? null : rough);
      }
      LoadMemory.local.record(
        'sleep:duration',
        elapsed.elapsedMilliseconds.toDouble(),
      );
    } catch (_) {
      if (!newest()) return;
      _failed = true;
      for (final key in SleepSection.values) {
        if (_sections[key] is SectionUnread) {
          _sections[key] = SectionFailed(about, cause);
        }
      }
    }
    _loading = false;
    _release();
    notifyListeners();
  }

  Future<void> _authorize(
    AppState? app,
    SleepData data,
    bool Function() newest,
  ) async {
    final day = data.day;
    if (app == null || day == null) return;
    try {
      final correctable = await app.sleepCorrectable(
        day,
        sleepSource: 'rejected',
      );
      final pruned = !correctable && await app.sleepRecordingsPruned(day);
      final whole = correctable && await app.sleepCorrectable(day);
      final onset = (data.night['onset_ts'] as num?)?.toInt();
      final confirmable =
          whole ||
          (correctable &&
              onset != null &&
              await app.sleepCorrectable(
                day,
                sleepSource: 'confirmed',
                onsetSec: onset,
              ));
      if (!newest()) return;
      _correctable = correctable;
      _recordingsPruned = pruned;
      _wholeNightKept = whole;
      _confirmable = confirmable;
      notifyListeners();
    } catch (e) {
      debugPrint('sleep detail: correctability read failed: $e');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _release();
    super.dispose();
  }
}
