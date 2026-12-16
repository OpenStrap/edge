import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../profile/report_issue.dart';
import '../theme.dart';

/// The Help and report links at the foot of Help, settings sections and the
/// Double-tap screen. The report link opens the full issue form on
/// purpose: one form keeps one attachment disclosure and one transport
/// (a separate short form was dropped in 9fd1da604).
class HelpReportFooter extends StatelessWidget {
  const HelpReportFooter({super.key, this.onHelp});
  final VoidCallback? onHelp;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: S.x4),
    child: Wrap(
      alignment: WrapAlignment.center,
      children: [
        if (onHelp != null)
          TextButton(
            onPressed: onHelp,
            child: Text(
              AppLocalizations.of(context)?.helpLookingForSomething ??
                  'Looking for something?',
            ),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const ReportIssueScreen()),
          ),
          child: Text(
            AppLocalizations.of(context)?.helpSomethingWentWrong ??
                'Something went wrong?',
          ),
        ),
      ],
    ),
  );
}
