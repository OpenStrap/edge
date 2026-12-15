import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../ui2.dart';
import 'guide_catalogue.dart';
import 'help_screen.dart';

export 'guide_catalogue.dart' show GuideTopic;
export 'help_report_footer.dart';

/// Help for the paired band, built in one place so every entry point (Profile,
/// tab footers, settings, Double-tap) shows the same band's guides.
HelpScreen helpScreenFor(BuildContext context, {GuideTopic? topic}) =>
    HelpScreen(topic: topic, band: bandGenerationOf(context.read<AppState>().paired));

void openHelp(BuildContext context, {GuideTopic? topic}) {
  final screen = helpScreenFor(context, topic: topic);
  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen));
}

/// The last item in a tab's scroll content, so Help never covers a card.
class HelpEntry extends StatelessWidget {
  final GuideTopic topic;
  const HelpEntry({super.key, required this.topic});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: S.x4),
    child: SizedBox(
      width: double.infinity,
      child: TextButton(
        style: TextButton.styleFrom(
          foregroundColor: P.of(context).ink3,
          minimumSize: const Size(0, 48),
          textStyle: F.cap,
        ),
        onPressed: () => openHelp(context, topic: topic),
        child: Text(
          (AppLocalizations.of(context) ??
                  lookupAppLocalizations(const Locale('en')))
              .helpLookingForSomething,
        ),
      ),
    ),
  );
}
