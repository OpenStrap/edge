// wrap_entry.dart: the way in to the year wrap from Home, in the last days of
// December and in January.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../state/prefs.dart';
import '../screens/home_screen.dart' show repoOf;
import '../ui2.dart';
import 'wrap_screen.dart';
import 'wrap_year.dart';

class YearWrapCard extends StatefulWidget {
  /// For tests.
  final DateTime Function() now;
  final LocalRepository? repo;
  const YearWrapCard({super.key, this.now = DateTime.now, this.repo});

  @override
  State<YearWrapCard> createState() => _YearWrapCardState();
}

class _YearWrapCardState extends State<YearWrapCard> with RevisionReload {
  WrapSource? _wrap;

  /// The card comes and goes by the date, which can pass with the app away.
  late final AppLifecycleListener _life;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: reload);
    reload();
  }

  @override
  void dispose() {
    _life.dispose();
    super.dispose();
  }

  @override
  Future<void> reload() async {
    final now = widget.now();
    final window = yearWindowOf(now);
    final token = beginRead(#year);
    final wrap = window == null || _watched(window)
        ? null
        : await loadWrap(widget.repo ?? repoOf(context), window, now: now);
    if (stillNewest(#year, token)) setState(() => _wrap = wrap);
  }

  /// A finished year leaves Home once it has been watched. Before New Year the
  /// card stays, the story still changes.
  bool _watched(YearWindow w) =>
      !w.open && Prefs.getInt(Prefs.yearWrapWatched, 0) == w.year;

  Future<void> _open(WrapSource wrap) async {
    if (!wrap.year.window.open) {
      Prefs.setInt(Prefs.yearWrapWatched, wrap.year.window.year);
    }
    await openWrap(context, wrap);
    if (mounted && _watched(wrap.year.window)) setState(() => _wrap = null);
  }

  @override
  Widget build(BuildContext c) {
    final wrap = _wrap;
    final l = AppLocalizations.of(c);
    // Left open past New Year or into February, or watched while a read was
    // out: today decides, not the read.
    if (wrap == null ||
        l == null ||
        wrap.year.window != yearWindowOf(widget.now()) ||
        _watched(wrap.year.window)) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x3),
      child: ActionCard(
        l.wrapTitle('${wrap.year.year}'),
        l.wrapBody('${wrap.year.year}'),
        l.wrapWatch,
        LucideIcons.calendar,
        C.domHome,
        onTap: () => _open(wrap),
      ),
    );
  }
}
