import 'package:flutter/foundation.dart';

import '../../state/sync_controller.dart' show DeriveSaveTimeout;
import '../../data/day_label.dart';
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../state/vitals_only.dart';
import '../profile/wearable_numbers.dart'
    show WearableDisplay, WearableReading, readWearableCells;
import '../skeleton/load_memory.dart';
import '../skeleton/shown.dart';
import 'home_screen.dart';

/// Home's sections that are not a ring. Each ring is its own section, keyed
/// by its [HomeRingKind].
enum HomeSection { core, plan, wearable, sync }

/// Home's reads, in one place: one load model per screen.
/// Event handlers call [showDay] and [refresh], so the cause is named where a
/// read starts. It publishes each section separately to [ShownScope].
///
/// Reused, not copied: [HomeData.load] and [HomeData.loadForDay] with their
/// staged publish (`pendingRings`, `planPending`), [homeSwitcherDay], and the
/// newest-read-wins token Home already used (now one int here instead of
/// RevisionReload's `beginRead(#home)`).
///
/// Loader limit, not a display limit: HomeData.load is still one combined
/// read with staged callbacks. Sections here are completions of that read, so
/// a ring finishes when the stage that fills it lands, and the plan, glance
/// and greeting share the first stage ([HomeSection.core]).
///
/// Owner: this model owns Home's request state (day, days, token, sections).
class HomeLoad extends ChangeNotifier implements SyncingSource {
  HomeLoad({required this.repo, required this.l10n, required this.now,
      required this.settings, HomeData? handed}) {
    if (handed == null) {
      WearableDisplay.instance.addListener(_wearableChanged);
    } else {
      // Handed its data (golden, gallery): every section is that value.
      _loading = false;
      _publish(_about(), LoadCause.initial, handed);
    }
  }

  final LocalRepository? Function() repo;
  final AppLocalizations? Function() l10n;
  final DateTime? Function() now;

  /// Display settings that change a figure's text (units, locale).
  final List<Object> Function() settings;

  static const _keys = <Object>[
    HomeSection.core, HomeSection.plan, ...HomeRingKind.values,
  ];
  final _sections = <Object, SectionState<Object?>>{};
  WearableReading? _wearableShape;

  /// The last read card's geometry with every cell unavailable. Whether it
  /// may be drawn is the display's decision, not this model's.
  WearableReading? get wearableShape => _wearableShape;

  String? _day;
  List<String> _days = const [];
  bool _loading = true, _failed = false, _disposed = false;
  LoadCause _cause = LoadCause.initial;
  int _token = 0;

  /// The switcher's day, or null for today.
  String? get day => _day;
  List<String> get days => _days;
  bool get loading => _loading;
  bool get failed => _failed;
  LoadCause get cause => _cause;

  // What a Home figure is about: the day shown, and every setting that
  // changes the text drawn for it. Vitals only swaps recovery and strain for
  // resting HR and HRV, so it changes what a ring means.
  About _about() => About.day('home', _day ?? todayLabel(now()), [
        VitalsOnlyMode.instance.on ? 'vitals-only' : 'scores',
        ...settings(),
      ]);

  @override
  SectionState<Object?>? section(Object key) {
    if (key == HomeSection.sync) return _sync;
    if (key == HomeSection.wearable) return _sections[key];
    if (!_keys.contains(key)) return null;
    return _sections[key] ?? SectionUnread<HomeData?>(_about(), _cause);
  }

  /// Another day (null: today), requested by the wearer unless [cause] says
  /// otherwise (coming back from the background is not a request).
  Future<void> showDay(String? day, [LoadCause cause = LoadCause.day]) {
    _day = day == null ? null : homeSwitcherDay(day, now: now());
    return refresh(cause);
  }

  // The sync belongs to the device. Switching days or re-reading the saved
  // results must not clear a pending request or turn its failure into success.
  SectionState<Object?>? _sync;

  @override
  bool get syncing => _sync is SectionUnread;

  final _awaitingSync = <Object>{};

  // Every sync still out, oldest first. One tapped during another can return at
  // once, and Home is syncing until the first is done too.
  final _syncs = <SectionState<Object?>>[];

  Future<void> whileSyncing(Future<void> Function() sync) async {
    final about = About.undated('home-sync');
    _awaitingSync.addAll([..._keys, HomeSection.wearable]);
    final pending = SectionUnread<Object?>(about, LoadCause.sync);
    _sync = pending;
    _syncs.add(pending);
    notifyListeners();
    try {
      await sync();
      _syncs.remove(pending);
      if (identical(_sync, pending)) _sync = _syncs.lastOrNull;
    } catch (error) {
      _syncs.remove(pending);
      if (identical(_sync, pending) && _syncs.isNotEmpty) {
        _sync = _syncs.last;
      } else if (identical(_sync, pending)) {
        final failed = _sync = SectionFailed<Object?>(about, LoadCause.sync);
        if (error is DeriveSaveTimeout) {
          error.saved.then((saved) {
            if (!saved || _disposed || !identical(_sync, failed)) return;
            _sync = null;
            notifyListeners();
          });
        }
      }
      rethrow;
    } finally {
      if (!_disposed) notifyListeners();
    }
  }

  // A backlog can publish many revisions. Only the first answer for each
  // section is requested, even if a later revision overtakes its read.
  LoadCause _requested(Object key, About about, LoadCause cause) {
    final pending = switch (_sections[key]) {
      SectionUnread(cause: final c, about: final a)
          when (c.requested || c == LoadCause.sync) &&
              a == about && !cause.requested => c,
      _ => null,
    };
    if (pending != null) return pending;
    if (cause == LoadCause.background && _sync is SectionUnread &&
        _awaitingSync.contains(key)) {
      return LoadCause.sync;
    }
    return cause;
  }

  void _accept<T>(Object key, About about, LoadCause cause, T data) {
    final acceptedCause = _sections[key]?.cause ?? cause;
    if (acceptedCause == LoadCause.sync) _awaitingSync.remove(key);
    _sections[key] = SectionValue(about, acceptedCause, data);
  }

  // A device toggle can switch the active wearable without a derivation.
  void _wearableChanged() {
    _readWearable(_about(), LoadCause.filter);
    notifyListeners();
  }

  Future<void> _readWearable(About home, LoadCause cause) async {
    const key = HomeSection.wearable;
    final display = WearableDisplay.instance;
    final about = About.day('home-wearable', home.day!, [
      ...home.settings, display.sideBySide, display.showEstimates,
      for (final device in display.devices) if (device.active) device.id,
    ]);
    cause = _requested(key, about, cause);
    final request = _sections[key] = SectionUnread<WearableReading?>(about, cause);
    bool current() => !_disposed && identical(request, _sections[key]);
    try {
      final reading = await readWearableCells(about.day!);
      if (!current()) return;
      _wearableShape = reading == null ? null : (
        device: reading.device,
        cells: {for (final entry in reading.cells.entries)
          entry.key: {'class': 'unavailable'}},
      );
      _accept(key, about, cause, reading);
    } catch (_) {
      if (!current()) return;
      _sections[key] = SectionFailed<WearableReading?>(about, cause);
    }
    notifyListeners();
  }

  Future<void> refresh(LoadCause cause) async {
    final repo = this.repo();
    final about = _about();
    final day = _day;
    final l = l10n();
    final token = ++_token;
    final elapsed = Stopwatch()..start();
    _cause = cause;
    _failed = false;
    final wearable = _readWearable(about, cause);
    if (repo == null) {
      _loading = false;
      for (final k in _keys) {
        _sections[k] = SectionValue<HomeData?>(about, cause, null);
        _awaitingSync.remove(k);
      }
      notifyListeners();
      await wearable;
      return;
    }
    _loading = true;
    for (final k in _keys) {
      _sections[k] = SectionUnread<HomeData?>(about, _requested(k, about, cause));
    }
    _cause = _sections[HomeSection.core]!.cause;
    notifyListeners();
    bool newest() => !_disposed && token == _token;
    try {
      void stage(HomeData d) {
        if (newest()) _publish(about, cause, d);
      }
      final d = day == null || day == todayLabel()
          ? await HomeData.load(repo, l, stage)
          : await HomeData.loadForDay(repo, day, l, stage);
      final days = await repo.availableDays();
      if (!newest()) return;
      _days = days;
      _loading = false;
      LoadMemory.local.record('home:duration',
          elapsed.elapsedMilliseconds.toDouble());
      _publish(about, cause, d);
    } catch (_) {
      if (!newest()) return;
      _loading = false;
      _failed = true;
      for (final k in _keys) {
        if (_sections[k] is! SectionValue) {
          _sections[k] = SectionFailed<HomeData?>(about, _sections[k]!.cause);
        }
      }
      notifyListeners();
    } finally {
      await wearable;
    }
  }

  // A ring is its own section: it completes when its stage lands, so one slow
  // ring never holds a finished neighbour.
  void _publish(About about, LoadCause cause, HomeData d) {
    _accept(HomeSection.core, about, cause, d);
    for (final k in HomeRingKind.values) {
      if (!d.pendingRings.contains(k)) {
        _accept(k, about, cause, d);
      }
    }
    if (!d.planPending) {
      _accept(HomeSection.plan, about, cause, d);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    WearableDisplay.instance.removeListener(_wearableChanged);
    _disposed = true;
    super.dispose();
  }
}
