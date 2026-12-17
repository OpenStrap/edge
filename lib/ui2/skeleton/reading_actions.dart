import 'package:flutter/material.dart';
import '../../l10n/app_localizations.dart';
import '../theme.dart';

/// One stable page action slot, shared by return navigation and read retry.
class ReadingActions extends StatelessWidget {
  const ReadingActions({
    super.key,
    required this.failed,
    required this.showBack,
    required this.accent,
    required this.backLabel,
    required this.onBack,
    required this.onRetry,
  });
  final bool failed, showBack;
  final Color accent;
  final String backLabel;
  final VoidCallback onBack, onRetry;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 48,
    child: Align(
      alignment: AlignmentDirectional.centerStart,
      child: failed || showBack
          ? TextButton(
              style: TextButton.styleFrom(
                foregroundColor: P.of(context).on(failed ? C.red : accent),
              ),
              onPressed: failed ? onRetry : onBack,
              child: Text(
                failed
                    ? AppLocalizations.of(context)?.homeTryAgain ?? 'Try again'
                    : backLabel,
              ),
            )
          : const SizedBox.shrink(),
    ),
  );
}
