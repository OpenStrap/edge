import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../../support/issue_report.dart';
import '../profile/report_issue.dart';
import '../theme.dart';

/// The Help and report links at the foot of Help, settings sections, the
/// Double-tap screen and the pairing Trouble connecting card. The report link
/// opens the full issue form on purpose: one form keeps one attachment
/// disclosure and one transport.
class HelpReportFooter extends StatelessWidget {
  const HelpReportFooter({
    super.key,
    this.onHelp,
    this.reportCategory = ReportCategory.other,
  });

  /// The category the report form opens with.
  final ReportCategory reportCategory;
  final VoidCallback? onHelp;

  // The same quiet link as HelpEntry on the tabs.
  ButtonStyle _style(BuildContext context) => TextButton.styleFrom(
    foregroundColor: P.of(context).ink3,
    minimumSize: const Size(0, 48),
    textStyle: F.cap,
  );

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: S.x4),
    child: Wrap(
      alignment: WrapAlignment.center,
      children: [
        if (onHelp != null)
          TextButton(
            style: _style(context),
            onPressed: onHelp,
            child: Text(
              AppLocalizations.of(context)?.helpLookingForSomething ??
                  'Looking for something?',
            ),
          ),
        TextButton(
          style: _style(context),
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) =>
                  ReportIssueScreen(initialCategory: reportCategory),
            ),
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
