import '../../ble/band_identity.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/display_text.dart' show localizedText;

/// The sentence for a failed or refused pairing, in the user's language; null
/// when the device was saved. [l] is null only where no localizations are
/// mounted (a bare test widget), which falls back to English.
String? pairOutcomeText(AppLocalizations? l, PairOutcome o) {
  final b = o.isBand;
  if (b != null) {
    final label = o.modelCertain ? localizedText(l, b.label) : 'WHOOP';
    return l?.pairBandNotSensor(label) ??
        'That device is a $label, a band, not a plain sensor. '
            'Nothing was saved.';
  }
  final error = o.error;
  return error == null ? null : pairErrorText(l, error);
}

/// The pairing links report a failure as an English sentence. The common ones
/// are translated here, where they are shown; anything else passes through.
/// The sentences must match lib/ble/*_link.dart exactly.
String pairErrorText(AppLocalizations? l, String error) {
  if (l == null) return error;
  final fixed = switch (error) {
    'That sensor disconnected before it could be set up. Nothing was saved.' =>
      l.pairErrDisconnected,
    'That sensor did not answer. It may have gone back to sleep, or it may '
            'already be connected to another phone or app.' =>
      l.pairErrNoAnswer,
    'That device did not accept Bluetooth pairing. Nothing was saved.' =>
      l.pairErrNoBond,
    'That sensor could not be saved. Nothing was saved.' => l.pairErrNotSaved,
    'Bluetooth is off. Turn it on and try again.' => l.pairErrBluetoothOff,
    'The phone’s keychain is locked. Unlock the phone and try again.' =>
      l.pairErrKeychainLocked,
    'That is not a strap key: it must be exactly 32 hex characters.' =>
      l.pairErrStrapKeyFormat,
    'The strap rejected this key. Double-check it and try again.' =>
      l.pairErrStrapKeyRejected,
    'The strap didn’t answer. Make sure it’s close by and try again.' =>
      l.pairErrStrapNoAnswer,
    'Another sensor is using this phone’s Bluetooth right now. Try pairing '
            'again in a moment.' =>
      l.pairErrBluetoothBusy,
    'Could not connect to that ring.' => l.pairErrRingConnect,
    'That device does not expose the ring service this app speaks.' =>
      l.pairErrRingService,
    'The phone could not pair with the ring. Accept the Bluetooth pairing '
            'request on the phone and try again.' =>
      l.pairErrRingBond,
    _ => null,
  };
  if (fixed != null) return fixed;
  String? arg(String pattern) =>
      RegExp('^$pattern\$', dotAll: true).firstMatch(error)?.group(1);
  String name(String label) => localizedText(l, label);
  var v = arg(r'That device answered, but it is not a (.+)\. Nothing was saved\.');
  if (v != null) return l.pairErrWrongDevice(name(v));
  v = arg(r'This Polar sensor does not stream PPI over PMD; pair it as a (.+) '
      r'instead\. Nothing was saved\.');
  if (v != null) return l.pairErrNoPpi(name(v));
  // With or without the list of missing characteristics.
  v = arg(r'That device answered, but it does not expose the (.+?) data this '
      r'needs(?: \(missing [^)]*\))?\. Nothing was saved\.');
  if (v != null) return l.pairErrMissingData(name(v));
  v = arg(r'Could not connect: (.*)');
  if (v != null) return l.pairErrConnect(v);
  v = arg(r'Could not save the pairing: (.*)');
  if (v != null) return l.pairErrSavePairing(v);
  return error;
}
