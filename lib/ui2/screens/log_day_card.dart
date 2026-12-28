// "Log your day" on Today: a card that opens the Journal until the day has a
// reflection, then a quiet one-line row to go back and edit it.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../data/day_label.dart';
import '../../l10n/app_localizations.dart';
import '../../state/prefs.dart';
import '../daily_log_prompt.dart';
import '../grammar.dart';
import '../theme.dart';
import 'journal_compose.dart';
import 'metric_detail.dart' show detailLinkRow;

class LogDayCard extends StatefulWidget {
  /// Test seam for the clock.
  final DateTime Function()? now;
  const LogDayCard({super.key, this.now});

  @override
  State<LogDayCard> createState() => _LogDayCardState();
}

class _LogDayCardState extends State<LogDayCard> {
  // null until the first check lands: render nothing rather than the wrong state.
  bool? _logged;
  // Home is kept alive across days and tabs, so the state is re-read on
  // resume and when the card is uncovered; a counter drops stale results.
  late final AppLifecycleListener _life;
  bool _visible = true;
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: _check);
    _check();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A covering route pops: TickerMode flips (see workout_screen.dart's
    // streak). A tab switch does NOT flip it, because IndexedStack keeps its
    // children's animations running, so the tab's Visibility is read as well.
    final visible =
        TickerMode.valuesOf(context).enabled && Visibility.of(context);
    if (visible && !_visible) _check();
    _visible = visible;
  }

  @override
  void dispose() {
    _life.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final seq = ++_seq;
    // The label JournalCompose() uses when it is given no date.
    final day = logDayLabel(
      (widget.now ?? DateTime.now)(),
      Prefs.logDayRollover,
    );
    try {
      final logged = await dayLogged(day);
      if (mounted && seq == _seq) setState(() => _logged = logged);
    } catch (_) {
      // A convenience card: if the read fails, keep whatever it showed.
    }
  }

  Future<void> _open() async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => const JournalCompose()));
    if (mounted) await _check();
  }

  @override
  Widget build(BuildContext context) {
    final logged = _logged;
    if (logged == null) return const SizedBox.shrink();
    final l = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x3),
      child: logged
          ? detailLinkRow(
              context,
              LucideIcons.notebookPen,
              l?.homeLoggedToday ?? 'Logged today',
              l?.homeLoggedTodayEdit ?? 'Edit',
              _open,
            )
          : ActionCard(
              l?.homeLogYourDayTitle ?? 'Log your day',
              l?.homeLogYourDaySub ?? 'Mood, caffeine, water and the rest',
              l?.homeLogYourDayOpen ?? 'Open',
              LucideIcons.notebookPen,
              C.blue,
              onTap: _open,
            ),
    );
  }
}
