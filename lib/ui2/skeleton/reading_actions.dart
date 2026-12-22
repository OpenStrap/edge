import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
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
  Widget build(BuildContext context) {
    final p = P.of(context);
    // The tab's accent marks the way home; a failed read turns the same pill
    // red with a refresh icon, so the slot never moves between the two.
    final ink = p.on(failed ? C.red : accent);
    // The slot is 48 dp while a pill shows and collapses to nothing when there
    // is none, so today carries no blank band under the day bar. Back and retry
    // share the same height, so swapping one for the other never moves content.
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      alignment: Alignment.topCenter,
      child: failed || showBack
          ? SizedBox(
              height: 48,
              child: Center(
                child: TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: ink,
                    backgroundColor: p.card2,
                    minimumSize: const Size(0, 48),
                    // Horizontal only: the slot is a fixed 48 dp, and vertical
                    // padding inside it clips the label at large text sizes.
                    padding: const EdgeInsets.symmetric(horizontal: S.x4),
                    shape: StadiumBorder(side: BorderSide(color: p.line)),
                    textStyle: F.cap,
                  ),
                  onPressed: failed ? onRetry : onBack,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        failed
                            ? LucideIcons.refreshCw
                            : LucideIcons.calendarDays,
                        size: 16,
                        color: ink,
                      ),
                      const SizedBox(width: S.x2),
                      Flexible(
                        child: Text(
                          failed
                              ? AppLocalizations.of(context)?.homeTryAgain ??
                                    'Try again'
                              : backLabel,
                          style: F.cap.copyWith(color: ink),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            )
          : const SizedBox(width: double.infinity),
    );
  }
}
