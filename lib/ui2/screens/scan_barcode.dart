// The camera, for exactly as long as it takes to read one barcode.
//
// It opens on a tap, it closes on the first code, and it has no other job.
// Nothing is recorded, nothing is written, and the picture never leaves the
// widget — [BarcodeCapture.image] is not requested, so there is no frame to
// leak in the first place.
//
// Product formats only. A QR code is not a food, and reading one here would
// send whatever a stranger's sticker says to openfoodfacts.org.

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart' show Geolocator;
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../../scan/barcode_reader.dart';
import '../ui2.dart';

/// Read one barcode. Resolves the digits, or null if the sheet was closed,
/// the camera was refused, or there is no camera at all.
Future<String?> scanBarcode(BuildContext c) => showModalBottomSheet<String>(
      context: c,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(c),
      backgroundColor: P.of(c).card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
      ),
      builder: (_) => const _ScanSheet(),
    );

class _ScanSheet extends StatelessWidget {
  const _ScanSheet();

  /// The formats printed on packaged food. `all` would also read QR codes,
  /// which are not products.
  static const _formats = [
    BarcodeFormat.ean13,
    BarcodeFormat.ean8,
    BarcodeFormat.upcA,
    BarcodeFormat.upcE,
    BarcodeFormat.dataBar,
    BarcodeFormat.dataBarExpanded,
  ];

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return SafeArea(
      // the square preview is taller than a landscape screen
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(S.x5, S.x4, S.x5, S.x6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(l?.scanBarcodeTitle ?? 'Scan the barcode',
                      style: F.t2.copyWith(color: p.ink)),
                ),
                Pressable(
                  semanticLabel: l?.scanBarcodeClose ?? 'Close',
                  onTap: () => Navigator.of(c).pop(),
                  child: Icon(LucideIcons.x, size: 20, color: p.ink3),
                ),
              ],
            ),
            const SizedBox(height: S.x4),
            ClipRRect(
              borderRadius: R.rLg,
              child: AspectRatio(
                aspectRatio: 1,
                child: BarcodeReaderWidget(
                  formats: _formats,
                  onDetect: (code) => Navigator.of(c).pop(code),
                  errorBuilder: (_, e) => _CameraProblem(e),
                ),
              ),
            ),
            const SizedBox(height: S.x4),
            Text(
              l?.scanBarcodeInstructions ??
                  'Hold the barcode inside the frame. Nothing is recorded — '
                      'the digits are all this reads.',
              style: F.cap.copyWith(color: p.ink3, height: 1.45),
            ),
          ],
        ),
      ),
    );
  }
}

/// No camera, or no permission. The card says which one happened.
class _CameraProblem extends StatelessWidget {
  const _CameraProblem(this.error);
  final BarcodeReaderError error;

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final denied = error.permissionDenied;
    return Center(
      // the card can be taller than the preview square it sits in
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(S.x4),
        child: StatusCard(
          denied
              ? (l?.scanBarcodeNoAccessTitle ?? 'No camera access')
              : (l?.scanBarcodeCameraFailedTitle ?? 'The camera did not start'),
          denied
              ? (l?.scanBarcodeNoAccessBody ??
                  'Scanning needs the camera, and this app has not been '
                      'given it.')
              : (l?.scanBarcodeCameraFailedBody ??
                  'This device would not open its camera for the scanner.'),
          // Refused once, the system never asks again: only settings can
          // grant it. The sheet's X still closes it for typing.
          fix: denied
              ? (l?.activityLiveOpenSettings ?? 'Open Settings')
              : (l?.scanBarcodeTypeInstead ?? 'Type the numbers instead'),
          icon: LucideIcons.cameraOff,
          onFix: () async {
            Navigator.of(c).pop();
            if (denied) await Geolocator.openAppSettings();
          },
        ),
      ),
    );
  }
}
