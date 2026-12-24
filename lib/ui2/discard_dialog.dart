import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import 'theme.dart';

/// The question asked before a back gesture throws typed input away. True only
/// when the user chose to discard.
Future<bool> confirmDiscard(BuildContext c, String title) async {
  final l = AppLocalizations.of(c);
  return await showDialog<bool>(
        context: c,
        animationStyle: sheetMotion(c),
        builder: (dc) => AlertDialog(
          title: Text(title),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dc, false),
              child: Text(l?.actionCancel ?? 'Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dc, true),
              child: Text(l?.activityDiscard ?? 'Discard'),
            ),
          ],
        ),
      ) ??
      false;
}
