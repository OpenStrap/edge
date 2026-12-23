// Quit tracker: a day count since stopping smoking, vaping or drinking, and the
// person's own nights before that date next to their last week. It states
// numbers only: no praise, no warning, no cause.

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../compute/quit_compare.dart';
import '../../data/day_label.dart';
import '../../data/db.dart';
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/display_text.dart';
import '../../state/prefs.dart';
import '../ui2.dart';
import 'detail_load.dart';
import 'home_screen.dart' show hm;
import 'metric_detail.dart' show detailScaffold;

const String kQuitKind = 'quit.kind';
const String kQuitDate = 'quit.date';

const _kinds = ['smoking', 'vaping', 'alcohol'];
const _seriesKeys = ['rhr', 'rmssd', 'tst_min'];

/// The stored tracker, or null when none is set. A restored value that is not
/// a known kind and a real calendar date counts as none.
({String kind, String date})? readQuit() {
  final kind = Prefs.getString(kQuitKind, '');
  final date = Prefs.getString(kQuitDate, '');
  if (!_kinds.contains(kind) || dayLabelBefore(date, 0) != date) return null;
  return (kind: kind, date: date);
}

typedef QuitNights = ({
  Map<String, Map<String, double>> series,
  Set<String> imported,
});

/// Every nightly value from the start of the "before" window on.
Future<QuitNights> loadQuitNights(String quitDate) async {
  final from = dayLabelBefore(quitDate, kQuitBeforeDays);
  return (
    imported: await LocalDb.importedDates(),
    series: {
      for (final key in _seriesKeys)
        key: {
          for (final r in await LocalDb.metricSeries(key, from: from))
            if (r['date'] is String && r['value'] is num)
              r['date'] as String: (r['value'] as num).toDouble(),
        },
    },
  );
}

class QuitTracker extends StatefulWidget {
  /// Non-null skips the database, and [today] fixes the date, for tests.
  final QuitNights? nights;
  final String? today;

  const QuitTracker({super.key, this.nights, this.today});

  @override
  State<QuitTracker> createState() => _QuitTrackerState();
}

class _QuitTrackerState extends DetailState<QuitTracker, QuitNights> {
  _QuitTrackerState() : super('quit-tracker');

  String _kind = _kinds.first;

  /// Null means today, worked out when Start is tapped.
  String? _picked;
  bool _saveFailed = false;

  String get _today => widget.today ?? todayLabel();

  @override
  QuitNights? get handed => widget.nights;

  @override
  List<Object> get filters => [readQuit()?.date ?? ''];

  @override
  QuitNights shape(QuitNights? last) => (series: const {}, imported: const {});

  @override
  Future<QuitNights> read(LocalRepository repo) async {
    final quit = readQuit();
    return quit == null ? shape(null) : loadQuitNights(quit.date);
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime.parse(_picked ?? _today),
      firstDate: DateTime(1950),
      lastDate: DateTime.parse(_today),
    );
    if (picked == null || !mounted) return;
    setState(() => _picked = dayLabelOf(picked));
  }

  Future<void> _start() async {
    final date = _picked ?? _today;
    final ok = await Prefs.setStringAcked(kQuitKind, _kind) &&
        await Prefs.setStringAcked(kQuitDate, date);
    if (!mounted) return;
    setState(() => _saveFailed = !ok);
    if (ok && widget.nights == null) load(LoadCause.filter);
  }

  Future<void> _reset(AppLocalizations? l) async {
    final sure = await confirmRemove(
      context,
      title: l?.quitResetTitle ?? 'Stop tracking?',
      body: l?.quitResetBody ??
          'The day count and the quit date are removed. Your recorded nights stay.',
    );
    if (!sure || !mounted) return;
    var ok = false;
    try {
      final sp = await SharedPreferences.getInstance();
      ok = await sp.remove(kQuitDate) && await sp.remove(kQuitKind);
    } catch (_) {/* said on screen below */}
    if (!mounted) return;
    setState(() {
      _saveFailed = !ok;
      _picked = null;
    });
  }

  String _kindText(AppLocalizations? l, String kind) => switch (kind) {
        'smoking' => l?.quitSmoking ?? 'Smoking',
        'vaping' => l?.quitVaping ?? 'Vaping',
        _ => l?.presentationAlcohol ?? 'Alcohol',
      };

  String _dateText(AppLocalizations? l, String date) =>
      DateFormat.yMMMd(l?.localeName).format(DateTime.parse(date));

  @override
  Widget detail(BuildContext c, QuitNights? value) {
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final quit = readQuit();
    return detailScaffold(c, l?.quitTitle ?? 'Quit tracker', [
      if (quit == null) ..._setup(l) else ..._running(c, l, quit, value),
      if (_saveFailed) ...[
        const SizedBox(height: S.x3),
        Text(l?.logWorkoutCouldNotSave ?? 'Could not save that. Try again.',
            style: F.cap.copyWith(color: p.ink2)),
      ],
    ]);
  }

  List<Widget> _setup(AppLocalizations? l) => [
        Section(
          l?.quitWhat ?? 'What did you stop?',
          ChoiceTiles<String>(
            options: [for (final k in _kinds) (k, _kindText(l, k))],
            selected: _kind,
            onPick: (k) => setState(() => _kind = k),
          ),
        ),
        const SizedBox(height: S.x4),
        Surface(
          child: MetricRow(LucideIcons.calendarDays, C.domMind,
              l?.quitDateLabel ?? 'Quit date', _dateText(l, _picked ?? _today),
              status: '', onTap: _pickDate),
        ),
        const SizedBox(height: S.x6),
        BigButton(l?.focusTimerStart ?? 'Start', onTap: _start),
      ];

  List<Widget> _running(BuildContext c, AppLocalizations? l,
      ({String kind, String date}) quit, QuitNights? value) {
    final p = P.of(c);
    final day = quitDayNumber(quit.date, _today);
    final what = _kindText(l, quit.kind);
    final date = _dateText(l, quit.date);
    return [
      const SizedBox(height: S.x5),
      Text(l?.quitDay(day) ?? 'Day $day',
          textAlign: TextAlign.center,
          style: F.display.copyWith(color: p.ink)),
      const SizedBox(height: S.x2),
      Text(l?.quitSince(what, date) ?? '$what, quit $date',
          textAlign: TextAlign.center,
          style: F.body.copyWith(color: p.ink2)),
      const SizedBox(height: S.x3),
      if (Shown.failed(c, model.key))
        StatusCard(
          l?.wellnessLoadFailedTitle ?? 'This could not be read',
          l?.wellnessLoadFailedBody ??
              'Reading your stored data failed. Nothing was deleted, this is '
                  'a read that went wrong, not missing data.',
          fix: l?.homeTryAgain ?? 'Try again',
          icon: LucideIcons.databaseZap,
          onFix: () => load(LoadCause.retry),
        )
      else ...[
        Section(
          l?.quitNights ?? 'Before and now',
          detailRegion<QuitNights>(c, model.key,
              value: value,
              shape: () => shape(model.last),
              body: (d) => _rows(c, l, quit.date, d)),
        ),
        const SizedBox(height: S.x3),
        Text(
          l?.quitFootnote ??
              'Your own nights before and after. Other things change these '
                  'numbers too.',
          style: F.cap.copyWith(color: p.ink2),
        ),
      ],
      const SizedBox(height: S.x6),
      BigButton(l?.quitReset ?? 'Stop tracking',
          soft: true, onTap: () => _reset(l)),
    ];
  }

  Widget _rows(
      BuildContext c, AppLocalizations? l, String quitDate, QuitNights d) {
    final held = Shown.placeholder(c, model.key);
    Widget row(String key, IconData icon, Color color, String name,
        [String unit = '']) {
      final r = quitCompare(d.series[key] ?? const {},
          quitDate: quitDate, today: _today, imported: d.imported);
      // The difference is taken between the rounded figures on the row, so the
      // three numbers always add up.
      final before = r.before?.round(), now = r.now?.round();
      String amount(int v) => unit.isEmpty ? hm(v) : '$v';
      String text(int v) =>
          unit.isEmpty ? hm(v) : '$v ${uiText(c, unit)}';
      final diff = before == null || now == null ? null : now - before;
      final sign = diff == null || diff == 0 ? '' : (diff < 0 ? '−' : '+');
      return MetricRow(
        icon,
        color,
        name,
        diff == null ? '' : '$sign${amount(diff.abs())}',
        unit: diff == null ? '' : unit,
        // Held, the row has no claim on it yet.
        sub: held ? ' ' : _sub(l, r, before, now, text),
        status: '',
      );
    }

    return Surface(
      child: Column(children: [
        row('rhr', LucideIcons.heart, C.red,
            l?.healthRowRestingHr ?? 'Resting heart rate', 'bpm'),
        row('rmssd', LucideIcons.activity, C.green, l?.healthRowHrv ?? 'HRV',
            'ms'),
        row('tst_min', LucideIcons.moon, C.blue, l?.healthRowSleep ?? 'Sleep'),
      ]),
    );
  }

  /// The nights before the quit date are in the past and will not grow, so
  /// only the "now" side is ever said to need more nights.
  String _sub(AppLocalizations? l, QuitCompare r, int? before, int? now,
      String Function(int) text) {
    if (before != null && now != null) {
      return l?.quitBeforeNow(text(before), text(now)) ??
          'Before ${text(before)}, now ${text(now)}';
    }
    if (before != null) {
      final n = kQuitMinNow - r.nowNights;
      return l?.quitNeedsMore(n) ??
          'Needs $n more ${n == 1 ? 'night' : 'nights'}';
    }
    return [
      if (r.beforeNights == 0)
        l?.quitNoBefore ?? 'No data from the 14 days before you quit'
      else
        l?.quitFewBefore(r.beforeNights, kQuitMinBefore) ??
            'Too few nights from before you quit: ${r.beforeNights} of '
                '$kQuitMinBefore needed',
      if (now != null) l?.quitNowOnly(text(now)) ?? 'Now ${text(now)}',
    ].join('\n');
  }
}
