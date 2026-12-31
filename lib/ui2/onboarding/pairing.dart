// Pairing.
//
// The failure states are the screen. A hardware app that says "Couldn't pair"
// and offers a Retry button has told the user nothing and given them nowhere
// to go — the audit found exactly that here: a refused bond and a dismissed
// picker fell through to the same dead end. They are different problems with
// different fixes, and neither of them is the user's fault.
//
// There is also always a way out. Someone whose band is flat, or who is
// installing this before the hardware arrives, must be able to reach the app.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../ble/adapters/_registry.dart' show BandEntry, ResetKind;
import '../../ble/band_status_l10n.dart' show localizedBandStatus;
import '../../ble/ble_state.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/display_text.dart' show localizedText;
import '../../state/app_state.dart';
import '../../state/prefs.dart';
import '../pairing/pair_help.dart';
import '../pairing/pair_text.dart';
import '../pairing/pair_widgets.dart';
import '../pairing/reset_steps_view.dart';
import '../ui2.dart';
import '../pairing/whoop_firmware_warning.dart';

/// Onboarding steps the user deliberately walked past.
///
/// [AppState.route] is derived purely from device + profile state, so a user
/// who skips pairing (band flat, hardware not arrived) or who leaves an
/// optional profile field blank would be bounced back to the same step
/// forever. The bypass is the user's answer to that, and it is theirs to
/// give — so it is recorded here rather than by weakening the conditions
/// AppState uses for everything else.
class OnboardingBypass {
  OnboardingBypass._();

  static const kPairing = 'onboard.skipped_pairing';
  static const kProfile = 'onboard.saw_profile_setup';

  /// Bumped on every skip so the gate — which selects on the AppState route,
  /// not on SharedPreferences — rebuilds.
  static final revision = ValueNotifier<int>(0);

  static bool get pairingSkipped => Prefs.getBool(kPairing, false);
  static bool get profileSeen => Prefs.getBool(kProfile, false);

  static void mark(String key) {
    Prefs.setBool(key, true);
    revision.value++;
  }

  // No `clear`. Un-skipping cannot walk the gate back to pairing: the shell
  // latches `onboarded` on its first frame and the gate sends pairing/profile
  // straight to the shell from then on. "Pair a band" pushes `RePair` instead
  // — see `profile/devices.dart`.
}

enum PairPhase {
  /// Nothing tried yet.
  idle,
  scanning,

  /// The phone's own Bluetooth stack refused us — permission, radio off, or no
  /// BLE at all. Nothing about the band is known yet, and every band-side
  /// instruction ("wake it, hold it close") is a wasted walk around the house.
  bluetoothBlocked,

  /// The scan completed and found nothing in range.
  notFound,

  /// The link came up but the band refused to bond. Distinct because the fix
  /// is in the phone's own Bluetooth settings, not in this app.
  bondRefused,

  /// The system picker was dismissed. Not an error — do not shout.
  cancelled,

  /// Anything else, with the real message attached.
  failed,
  paired,
}

/// The phone-side blocker behind a thrown pairing error, or null when the
/// failure is genuinely about the band.
///
/// [BleUnavailableException] is checked before the string matcher because it
/// carries the verdict already: its `adapterOff` case does not contain any of
/// the phrases the matcher looks for, so classifying it by text alone would
/// silently demote a radio-off to a band fault.
BleBlocker? pairBlocker(Object error) => error is BleUnavailableException
    ? error.blocker
    : classifyBleBlocker(error: error);

/// Classify a thrown pairing error. Pure — this is the whole reason the
/// distinct states exist rather than one "Couldn't pair".
PairPhase classifyPairError(Object error, {int bondRefusals = 0}) {
  // First, because this is the one failure that is not about the band at all.
  // It used to fall through to `failed` (or, via a null scan, to "No band in
  // range"), which sends someone who revoked a permission looking for hardware.
  if (pairBlocker(error) != null) return PairPhase.bluetoothBlocked;
  final s = error.toString().toLowerCase();
  if (s.contains('cancel') || s.contains('dismiss')) return PairPhase.cancelled;
  if (bondRefusals > 0 || s.contains('bond') || s.contains('encrypt')) {
    return PairPhase.bondRefused;
  }
  return PairPhase.failed;
}

class PairingScreen extends StatefulWidget {
  /// Walk past pairing and open the app anyway. Supplied by the router.
  final VoidCallback? onSkip;

  /// The band the user chose on the list; its reset steps show when pairing
  /// does not finish. With [modelKnown], a WHOOP advertising the other
  /// generation is passed over. Null shows the plain failure cards.
  final BandEntry? entry;

  /// False for the shared WHOOP category, whose representative supplies help
  /// but does not establish the generation of the band being sought.
  final bool modelKnown;

  /// The one band the user tapped in a scan, by remote id; null pairs the
  /// first matching band in range. Android's scan honours it; the iOS
  /// accessory picker chooses on its own sheet.
  final String? remoteId;

  /// Keep the existing pairing until the new bootstrap succeeds.
  final bool replacing;

  const PairingScreen({super.key, this.onSkip, this.entry, this.remoteId, this.replacing = false, this.modelKnown = true});

  @override
  State<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends State<PairingScreen> {
  PairPhase _phase = PairPhase.idle;
  String _detail = '';
  BleBlocker? _blocker;
  bool _usedAccessoryPicker = false;

  /// Handed to the app: leaving no longer stops it, so Back is not offered.
  bool _committing = false;

  @override
  void initState() {
    super.initState();
    // A tapped WHOOP of a known model: its sheet already showed the
    // pairing-mode steps, so a second "Find my band" tap asks nothing new.
    if (widget.remoteId != null && widget.entry != null && widget.modelKnown) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _pair();
      });
    }
  }

  Future<void> _pair() async {
    final app = context.read<AppState>();
    // The count outlives an attempt; only this one's refusals describe it.
    final refusedBefore = app.device.bondRefusals;
    setState(() {
      _phase = PairPhase.scanning;
      _detail = '';
      _blocker = null;
    });
    try {
      final accessorySetup = await app.accessorySetupSupported();
      if (!mounted) return;
      _usedAccessoryPicker = accessorySetup;
      if (accessorySetup) {
        setState(() => _committing = true);
        if (widget.replacing) {
          await app.replaceViaAccessorySetup();
        } else {
          await app.pairViaAccessorySetup();
        }
      } else {
        final found = await app.scanForBand(
            remoteId: widget.remoteId, generation: widget.modelKnown ? widget.entry?.id : null);
        if (!mounted) return;
        if (found == null) {
          if (mounted) setState(() => _phase = PairPhase.notFound);
          return;
        }
        setState(() => _committing = true);
        if (widget.replacing) {
          await app.replaceWith(found);
        } else {
          await app.pairWith(found);
        }
      }
      if (!mounted) return;
      setState(() => _phase = PairPhase.paired);
      // Pushed from the device picker, nothing under this route reacts to
      // `isPaired` — the onboarding gate swaps `home` beneath it — and the
      // only button on "Paired" re-runs the scan. Close it, unless something
      // (RePair) already has.
      final route = ModalRoute.of(context);
      if (route != null && route.isCurrent && !route.isFirst) {
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (!mounted) return;
      // Replacing shares the counter with the old band, before the attempt and
      // again after its rollback, so there only the error itself says it.
      final refused =
          widget.replacing ? refusedBefore : app.device.bondRefusals;
      setState(() {
        _blocker = pairBlocker(e);
        _phase = classifyPairError(e,
            bondRefusals: refused == refusedBefore ? 0 : refused);
        _detail = '$e';
      });
    } finally {
      if (mounted) setState(() => _committing = false);
    }
  }

  @override
  Widget build(BuildContext c) => PopScope(
        canPop: !_committing,
        child: PairingView(
          phase: _phase,
          detail: _detail,
          blocker: _blocker,
          onPair: _pair,
          onSkip: widget.onSkip,
          resetEntry: widget.modelKnown && !_usedAccessoryPicker ? widget.entry : null,
          onPickDifferent: !_committing && Navigator.of(c).canPop()
              ? () => Navigator.of(c).maybePop()
              : null,
        ),
      );
}

class PairingView extends StatelessWidget {
  final PairPhase phase;
  final String detail;
  final VoidCallback onPair;
  final VoidCallback? onSkip;

  /// Which phone-side blocker, when [phase] is `bluetoothBlocked`.
  final BleBlocker? blocker;

  /// The band being paired. When set, a pairing that could not finish
  /// (not found, refused, failed) shows this device's reset steps and a way
  /// to ask for help instead of the generic advice card.
  final BandEntry? resetEntry;

  /// "Pick a different band". Null hides the link.
  final VoidCallback? onPickDifferent;

  /// How the "Trouble connecting?" card and the maker's-page row open a link.
  final PairLinkOpener openLink;

  const PairingView({
    super.key,
    required this.phase,
    required this.onPair,
    this.detail = '',
    this.blocker,
    this.onSkip,
    this.resetEntry,
    this.onPickDifferent,
    this.openLink = const SystemLinkOpener(),
  });

  static const _resetPhases = {
    PairPhase.notFound,
    PairPhase.bondRefused,
    PairPhase.failed,
  };

  /// The failure screen with a device's reset steps.
  Widget _resetScaffold(BuildContext c, BandEntry entry) {
    final p = P.of(c);
    final l = pairL10n(c);
    final label = localizedText(AppLocalizations.of(c), entry.label);
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(S.x4, S.x6, S.x4, S.x8),
          children: [
            if (onPickDifferent != null) NavBar('', onBack: onPickDifferent),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: Container(
                width: 56,
                height: 56,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                    color: p.wash(C.orange), borderRadius: R.rMd),
                child: Icon(LucideIcons.triangleAlert,
                    size: 28, color: p.on(C.orange)),
              ),
            ),
            const SizedBox(height: S.x4),
            Semantics(
                liveRegion: true,
                child: Text(resetTitle(l, entry),
                    style: F.t1.copyWith(color: p.ink))),
            const SizedBox(height: S.x2),
            Text(l.pairResetBody(label), style: F.body.copyWith(color: p.ink2)),
            const SizedBox(height: S.x4),
            ResetStepsView(
                entry: entry,
                openLink: openLink,
                bondRefused: phase == PairPhase.bondRefused),
            if (phase == PairPhase.failed && detail.isNotEmpty) ...[
              const SizedBox(height: S.x3),
              _Detail(detail),
            ],
            const SizedBox(height: S.x4),
            BigButton(_cta(c, phase),
                icon: LucideIcons.refreshCw, color: C.green, onTap: onPair),
            const SizedBox(height: S.x4),
            // The maker's page sits in the steps above when they are general
            // ones; the card does not offer it twice.
            TroubleConnectingCard(
                entries: [
                  if (entry.resetSteps?.kind != ResetKind.unverified) entry,
                ],
                openLink: openLink,
                showSteps: false),
            if (onPickDifferent != null)
              TextLinkButton(l.pairPickDifferentBand, onTap: onPickDifferent),
            ..._skip(c),
          ],
        ),
      ),
    );
  }

  /// "Skip for now" and its note; nothing when there is no way to skip.
  List<Widget> _skip(BuildContext c) {
    final p = P.of(c);
    if (onSkip == null || phase == PairPhase.paired) return const [];
    return [
      const SizedBox(height: S.x3),
      // Never disabled, not even mid-scan: waiting out a scan you
      // already know will fail is exactly the trap this exists for.
      BigButton(AppLocalizations.of(c)?.pairingSkipForNow ?? 'Skip for now',
          color: C.blue, soft: true, onTap: onSkip),
      const SizedBox(height: S.x2),
      Text(
        AppLocalizations.of(c)?.pairingSkipNote ??
            'The app opens without a band. Nothing is measured until one is '
                'paired.',
        style: F.cap.copyWith(color: p.ink3),
      ),
    ];
  }

  @override
  Widget build(BuildContext c) {
    final reset = resetEntry;
    if (reset != null && _resetPhases.contains(phase)) {
      return _resetScaffold(c, reset);
    }
    final p = P.of(c);
    final busy = phase == PairPhase.scanning;
    // The copy for this one lives in the BLE layer, so this screen and the
    // Devices screen cannot drift into two different accounts of one state.
    final blocked = phase == PairPhase.bluetoothBlocked
        ? localizedBandStatus(
            c, bandStatusFor(connection: 'disconnected', blocker: blocker))
        : null;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(S.x4, S.x8, S.x4, S.x8),
          children: [
            if (onPickDifferent != null) NavBar('', onBack: onPickDifferent),
            const WhoopFirmwareWarning(),
            const SizedBox(height: S.x5),
            Icon(
                blocked == null
                    ? LucideIcons.bluetooth
                    : LucideIcons.bluetoothOff,
                size: 36,
                color: p.on(C.blue)),
            const SizedBox(height: S.x5),
            Semantics(
                liveRegion: true,
                child: Text(_title(c, phase, blocker),
                    style: F.t1.copyWith(color: p.ink))),
            const SizedBox(height: S.x3),
            Text(_body(c, phase, blocker), style: F.body.copyWith(color: p.ink2)),
            if (blocked?.fix != null) ...[
              const SizedBox(height: S.x3),
              Text(blocked!.fix!,
                  style: F.body.copyWith(
                      color: p.on(C.blue), fontWeight: FontWeight.w600)),
            ],
            if (busy) ...[
              const SizedBox(height: S.x8),
              Center(child: CircularProgressIndicator(
                  color: p.on(C.blue),
                  semanticsLabel: _title(c, phase, blocker))),
            ],
            ..._advice(c, phase, detail),
            const SizedBox(height: S.x8),
            BigButton(_cta(c, phase),
                icon: LucideIcons.radio,
                color: C.blue,
                onTap: busy ? null : onPair),
            // A failure with no reset steps (the iOS accessory picker, an
            // unknown model) still needs Discord and the report form. No
            // entry reaches this screen, so there is no maker's page.
            if (_resetPhases.contains(phase)) ...[
              const SizedBox(height: S.x4),
              TroubleConnectingCard(
                  entries: const [], openLink: openLink, showSteps: false),
            ],
            ..._skip(c),
          ],
        ),
      ),
    );
  }

  static String _title(BuildContext c, PairPhase phase, [BleBlocker? blocker]) {
    final l = AppLocalizations.of(c);
    return switch (phase) {
      PairPhase.bluetoothBlocked => localizedBandStatus(
          c, bandStatusFor(connection: 'disconnected', blocker: blocker))
        .title,
      PairPhase.idle => l?.pairingIdleTitle ?? 'Put your band in pairing mode',
      PairPhase.scanning => l?.pairingScanningTitle ?? 'Looking for your band',
      PairPhase.notFound => l?.pairingNotFoundTitle ?? 'No band in range',
      PairPhase.bondRefused =>
        l?.pairingBondRefusedTitle ?? 'The band refused the pairing',
      PairPhase.cancelled => l?.pairingCancelledTitle ?? 'Pairing was cancelled',
      PairPhase.failed => l?.pairingFailedTitle ?? 'Pairing did not complete',
      PairPhase.paired => l?.pairingPairedTitle ?? 'Paired',
    };
  }

  static String _body(BuildContext c, PairPhase phase, [BleBlocker? blocker]) {
    final l = AppLocalizations.of(c);
    return switch (phase) {
      PairPhase.bluetoothBlocked => localizedBandStatus(
          c, bandStatusFor(connection: 'disconnected', blocker: blocker))
        .reason,
      PairPhase.idle => l?.pairingIdleBody ??
          'Take the band off your wrist and tap the top firmly until it '
              'flashes blue. Keep your phone nearby.',
      PairPhase.scanning => l?.pairingScanningBody ??
          'A band that has just come off the charger can take up to half a '
              'minute to start advertising.',
      PairPhase.notFound => l?.pairingNotFoundBody ??
          'Nothing answered the scan. The band advertises only when it is '
              'awake and not already connected to another phone.',
      PairPhase.bondRefused => l?.pairingBondRefusedBody ??
          'The band connected but refused the encryption key. That usually means an old pairing record on this phone, not a fault in the band.',
      PairPhase.cancelled => l?.pairingCancelledBody ??
          'The system picker was dismissed before a band was chosen.',
      PairPhase.failed => l?.pairingFailedBody ??
          'Pairing stopped before it finished.',
      PairPhase.paired => l?.pairingPairedBody ?? 'Setting up the first sync.',
    };
  }

  static String _cta(BuildContext c, PairPhase phase) {
    final l = AppLocalizations.of(c);
    return switch (phase) {
      PairPhase.idle => l?.pairingFindMyBand ?? 'Find my band',
      PairPhase.scanning => l?.pairingSearching ?? 'Searching…',
      PairPhase.cancelled => l?.pairingOpenPickerAgain ?? 'Open the picker again',
      PairPhase.paired => l?.actionContinue ?? 'Continue',
      _ => l?.pairingTryAgain ?? 'Try again',
    };
  }

  /// The fix, spelled out, for the states that have one.
  List<Widget> _advice(BuildContext c, PairPhase phase, String detail) {
    final l = AppLocalizations.of(c);
    return switch (phase) {
      PairPhase.notFound => [
          const SizedBox(height: S.x6),
          StatusCard(
            l?.pairingNotFoundAdviceTitle ??
                'Three things stop a band answering',
            l?.pairingNotFoundAdviceBody ??
                'It is still on the charger; it is out of range; or it is '
                    'still connected to another phone or to the vendor app.',
            fix: l?.pairingNotFoundAdviceFix ??
                'Force-quit the other app, then scan again',
            icon: LucideIcons.searchX,
          ),
        ],
      PairPhase.bondRefused => [
          const SizedBox(height: S.x6),
          StatusCard(
            l?.pairingBondRefusedAdviceTitle ??
                'Forget the band in Bluetooth settings first',
            l?.pairingBondRefusedAdviceBody ??
                'In the phone’s Bluetooth settings, forget the band, then scan again here. Only the system can clear the old pairing record.',
            // Advice, not a link: there is no public way to open the
            // Bluetooth pane on iOS, and a blue "Open Bluetooth settings" with
            // nothing behind it was a dead tap on the screen meant to unstick.
            fix: l?.pairingBondRefusedAdviceFix ??
                'Then come back and tap Try again',
            icon: LucideIcons.unlink,
          ),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: S.x3),
            _Detail(detail),
          ],
        ],
      PairPhase.failed => [
          const SizedBox(height: S.x6),
          StatusCard(
            l?.pairingFailedAdviceTitle ??
                'Put the band in pairing mode',
            l?.pairingFailedAdviceBody ??
                'It should flash blue. Then tap Try again.',
            icon: LucideIcons.triangleAlert,
          ),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: S.x3),
            _Detail(detail),
          ],
        ],
      _ => const [],
    };
  }
}

/// The raw error, kept but demoted. It is useless to most people and the only
/// thing that helps in a bug report.
class _Detail extends StatelessWidget {
  final String text;
  const _Detail(this.text);

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Surface(
      elevation: 0,
      color: p.card2,
      child: Text(text, style: F.cap.copyWith(color: p.ink3)),
    );
  }
}
