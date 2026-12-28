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

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    // The label JournalCompose() uses when it is given no date.
    final day = logDayLabel(
      (widget.now ?? DateTime.now)(),
      Prefs.logDayRollover,
    );
    try {
      final logged = await dayLogged(day);
      if (mounted) setState(() => _logged = logged);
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
