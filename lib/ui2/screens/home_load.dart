import 'package:flutter/foundation.dart';

import '../../data/day_label.dart';
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../state/vitals_only.dart';
import '../skeleton/load_memory.dart';
import '../skeleton/shown.dart';
import 'home_screen.dart';

/// Home's sections that are not a ring. Each ring is its own section, keyed
/// by its [HomeRingKind].
enum HomeSection { core, plan }

/// Home's reads, in one place (owner, 2026-12-16): one load model per screen.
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
class HomeLoad extends ChangeNotifier implements SectionSource {
  HomeLoad({required this.repo, required this.l10n, required this.now,
      required this.settings, HomeData? handed}) {
    if (handed != null) {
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

  static final _keys = <Object>[...HomeSection.values, ...HomeRingKind.values];
  final _sections = <Object, SectionState<HomeData?>>{};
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
  SectionState<Object?>? section(Object key) => !_keys.contains(key)
      ? null
      : _sections[key] ?? SectionUnread<HomeData?>(_about(), _cause);

  /// Another day (null: today), requested by the wearer unless [cause] says
  /// otherwise (coming back from the background is not a request).
  Future<void> showDay(String? day, [LoadCause cause = LoadCause.day]) {
    _day = day == null ? null : homeSwitcherDay(day, now: now());
    return refresh(cause);
  }

  // Explicit Syncs the wearer started that have not ended yet.
  int _syncs = 0;

  /// Runs an explicit Sync the wearer asked for. A saved-data revision it
  /// fires lands as a background [refresh]; while the Sync runs, that read is
  /// what the wearer is waiting for, so it is a requested one ([LoadCause.sync]).
  Future<void> whileSyncing(Future<void> Function() sync) async {
    _syncs++;
    try {
      await sync();
    } finally {
      _syncs--;
    }
  }

  Future<void> refresh(LoadCause cause) async {
    if (cause == LoadCause.background && _syncs > 0) cause = LoadCause.sync;
    final repo = this.repo();
    final about = _about();
    final day = _day;
    final l = l10n();
    final token = ++_token;
    final elapsed = Stopwatch()..start();
    _cause = cause;
    _failed = false;
    if (repo == null) {
      _loading = false;
      for (final k in _keys) {
        _sections[k] = SectionValue<HomeData?>(about, cause, null);
      }
      notifyListeners();
      return;
    }
    _loading = true;
    for (final k in _keys) {
      // A read that takes over before a requested one arrived still answers
      // that request: the wearer is waiting on this section either way. Per
      // section, so a section that already arrived is not held back.
      final asked = switch (_sections[k]) {
        SectionUnread(cause: final c, about: final a)
            when c.requested && a == about && !cause.requested => c,
        _ => cause,
      };
      _sections[k] = SectionUnread<HomeData?>(about, asked);
    }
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
          _sections[k] = SectionFailed<HomeData?>(about, cause);
        }
      }
      notifyListeners();
    }
  }

  // A ring is its own section: it completes when its stage lands, so one slow
  // ring never holds a finished neighbour.
  void _publish(About about, LoadCause cause, HomeData d) {
    _sections[HomeSection.core] = SectionValue<HomeData?>(about, cause, d);
    for (final k in HomeRingKind.values) {
      if (!d.pendingRings.contains(k)) {
        _sections[k] = SectionValue<HomeData?>(about, cause, d);
      }
    }
    if (!d.planPending) {
      _sections[HomeSection.plan] = SectionValue<HomeData?>(about, cause, d);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
