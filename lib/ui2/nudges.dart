// Soft, dismissible community asks — never a blocking dialog, never sticky.
// Two independent nudges (join Discord / support the project on GitHub
// Sponsors), each shown at most once per cooldown and never again once the
// user says so, via the same `Prefs` facade every other one-time UI flag
// uses. Both can be up at once, stacked — each is dismissed on its own.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../l10n/app_localizations.dart';
import 'package:provider/provider.dart';

import '../state/app_state.dart';
import '../state/prefs.dart';
import 'ui2.dart';

enum _Ask { discord, donate }

/// Home renders one of these per eligible ask, right under the rings.
class CommunityNudge extends StatefulWidget {
  const CommunityNudge({super.key});

  // Decided once per launch: Home's ListView drops and rebuilds this card on
  // scroll, and a rebuild would find the cooldown it just started.
  static List<_Ask>? _session;

  /// Fires when an ask is taken down, by this card or by one it replaced.
  static final _hides = ValueNotifier(0);

  /// "Reset all data" starts the asks over with everything else.
  static void resetSession() => _session = null;

  @override
  State<CommunityNudge> createState() => _CommunityNudgeState();
}

class _CommunityNudgeState extends State<CommunityNudge> {
  // Two weeks between reappearances of a snoozed ask — long enough that it
  // never reads as nagging, short enough it is not gone for good on a tap
  // that was just a slip.
  static const _cooldownMs = 14 * 24 * 60 * 60 * 1000;

  static String _dismissedKey(_Ask a) => 'nudge.${a.name}.dismissed';
  static String _lastShownKey(_Ask a) => 'nudge.${a.name}.last_shown_ms';

  static bool _eligible(_Ask a) {
    // Developer mode is someone deliberately testing the app, not a real
    // reader being nagged — silencing or a cooldown here would just make
    // this unreachable on every build after the first tap.
    if (Prefs.getBool(Prefs.devMode, false)) return true;
    if (Prefs.getBool(_dismissedKey(a), false)) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = Prefs.getInt(_lastShownKey(a), 0);
    if (last == 0) {
      Prefs.setInt(_lastShownKey(a), now); // first launch: start the clock
      return false;
    }
    return now - last > _cooldownMs;
  }

  // Discord above the sponsor ask when both are due — joining a community
  // is a smaller thing to ask for than money.
  late List<_Ask> _asks;

  @override
  void initState() {
    super.initState();
    CommunityNudge._hides.addListener(_onHide);
    final dev = Prefs.getBool(Prefs.devMode, false);
    List<_Ask> due() => [for (final a in _Ask.values) if (_eligible(a)) a];
    // Developer mode shows every ask, so its list is never the session's.
    // A dismissal can also arrive from a restored backup.
    _asks = dev
        ? due()
        : ((CommunityNudge._session ??= due())
          ..removeWhere((a) => Prefs.getBool(_dismissedKey(a), false)));
    // Mark each shown ask as seen NOW, not only on snooze/silence — otherwise
    // the cooldown never actually starts and leaving Home without tapping
    // anything shows the same ask again on the very next rebuild.
    for (final a in _asks) {
      Prefs.setInt(_lastShownKey(a), DateTime.now().millisecondsSinceEpoch);
    }
  }

  // In dev mode, re-read eligibility each time Home comes back into view so a
  // dismissed ask returns and can be tested again. Off dev mode a dismissal or
  // snooze stays down until the next launch, as before.
  bool _visible = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = Visibility.of(context);
    if (visible && !_visible && Prefs.getBool(Prefs.devMode, false)) {
      _asks = [for (final a in _Ask.values) if (_eligible(a)) a];
    }
    _visible = visible;
  }

  void _snooze(_Ask a) {
    Prefs.setInt(_lastShownKey(a), DateTime.now().millisecondsSinceEpoch);
    _hide(a);
  }

  void _silence(_Ask a) {
    Prefs.setBool(_dismissedKey(a), true);
    _hide(a);
  }

  void _hide(_Ask a) {
    // The card's CTA awaits open3rdPartyLink before calling this, so this
    // state can be gone by now: the session's list and the listener reach
    // whichever card is up instead.
    CommunityNudge._session?.remove(a);
    // Always take the card down on tap. Dev mode still ignores the saved
    // dismissal/cooldown (see _eligible), so it comes back the next time
    // Home is shown (see didChangeDependencies).
    _asks.remove(a);
    CommunityNudge._hides.value++;
  }

  void _onHide() => setState(() {});

  @override
  void dispose() {
    CommunityNudge._hides.removeListener(_onHide);
    super.dispose();
  }

  @override
  Widget build(BuildContext c) => Column(
      children: [for (final a in _asks) _AskCard(a, onSnooze: _snooze, onSilence: _silence)]);
}

class _AskCard extends StatelessWidget {
  final _Ask ask;
  final void Function(_Ask) onSnooze, onSilence;

  const _AskCard(this.ask, {required this.onSnooze, required this.onSilence});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final (glyph, color, title, body, cta, url) = switch (ask) {
      _Ask.discord => (
          brandGlyph('assets/icons/discord.svg'),
          C.indigo,
          l?.nudgeDiscordTitle ?? 'Come say hi',
          l?.nudgeDiscordBody ??
              'Other OpenStrap users hang out on Discord — bugs, ideas, and '
                  'people running the same band as you.',
          l?.nudgeDiscordCta ?? 'Join Discord',
          kDiscordUrl,
        ),
      _Ask.donate => (
          (Color tint) =>
              Icon(LucideIcons.heartHandshake, size: 16, color: tint),
          C.pink,
          l?.nudgeDonateTitle ?? 'Enjoying OpenStrap?',
          l?.nudgeDonateBody ??
              'It is a free, open-source project with no subscription. '
                  'Sponsoring keeps it maintained.',
          l?.nudgeDonateCta ?? 'Support the project',
          kSponsorUrl,
        ),
    };

    return Padding(
      padding: const EdgeInsets.only(top: S.x5),
      child: Surface(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              width: 32,
              height: 32,
              alignment: Alignment.center,
              decoration:
                  BoxDecoration(color: p.wash(color), borderRadius: R.rSm),
              child: glyph(p.on(color)),
            ),
            const SizedBox(width: S.x3),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: F.body.copyWith(
                            color: p.ink, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(body, style: F.over.copyWith(color: p.ink3)),
                  ]),
            ),
            const SizedBox(width: S.x2),
            Pressable(
              onTap: () => onSnooze(ask),
              semanticLabel: l?.nudgeNotNow ?? 'Not now',
              child: Icon(LucideIcons.x, size: 16, color: p.ink3),
            ),
          ]),
          const SizedBox(height: S.x3),
          BigButton(cta,
              icon: LucideIcons.externalLink,
              color: color,
              soft: true,
              onTap: () async {
                // Only silence permanently once the link actually opened —
                // a failed launch (no app registered, no browser default)
                // should not look "acted on".
                if (await open3rdPartyLink(url)) onSilence(ask);
              }),
          const SizedBox(height: S.x2),
          Center(
            child: Pressable(
              onTap: () => onSilence(ask),
              semanticLabel: l?.nudgeDontShowAgain ?? "Don't show this again",
              child: Text(l?.nudgeDontShowAgain ?? "Don't show this again",
                  style: F.over.copyWith(
                      color: p.ink3, decoration: TextDecoration.underline)),
            ),
          ),
        ]),
      ),
    );
  }
}

/// One-time notice that anonymous diagnostics are on by default. Shown once per
/// install while diagnostics are still on; "Got it" or "Turn off" ends it.
class TelemetryNotice extends StatefulWidget {
  /// Gallery only: render regardless of consent and dismissal.
  final bool always;
  const TelemetryNotice({super.key, this.always = false});

  @override
  State<TelemetryNotice> createState() => _TelemetryNoticeState();
}

class _TelemetryNoticeState extends State<TelemetryNotice> {
  static const _seenKey = 'nudge.telemetry.dismissed';
  bool _seen = Prefs.getBool(_seenKey, false);
  bool _saveFailed = false; // keeps the card (and its retry) up after a failed save

  // No AppState above (tests, previews) means nothing to disclose.
  static bool _consentOn(BuildContext c) {
    try {
      return c.select<AppState, bool>((a) => a.telemetryConsent);
    } on ProviderNotFoundException {
      return false;
    }
  }

  void _done() {
    Prefs.setBool(_seenKey, true);
    setState(() => _seen = true);
  }

  @override
  Widget build(BuildContext c) {
    // consent back on (Settings) means the failed opt-out no longer applies
    if (_saveFailed && _consentOn(c)) _saveFailed = false;
    if (!widget.always && (_seen || (!_saveFailed && !_consentOn(c)))) {
      return const SizedBox.shrink();
    }
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return Padding(
      padding: const EdgeInsets.only(top: S.x5, bottom: S.x3),
      child: Surface(
        color: p.wash(C.indigo),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(l?.nudgeTelemetryTitle ?? 'Diagnostics are on',
              style:
                  F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600)),
          const SizedBox(height: 2),
          Text(
              l?.nudgeTelemetryBody ??
                  'Anonymous crash reports and usage counts are on. Turn them '
                      'off anytime in Settings.',
              style: F.over.copyWith(color: p.ink3)),
          if (_saveFailed) ...[
            const SizedBox(height: S.x2),
            Text(
                l?.nudgeTelemetrySaveFailed ??
                    "Couldn't save that. Diagnostics are off for now; tap Turn "
                        'off to try again.',
                style: F.over.copyWith(color: p.ink)),
          ],
          const SizedBox(height: S.x3),
          BigButton(l?.nudgeTelemetryGotIt ?? 'Got it', color: C.indigo, onTap: _done),
          const SizedBox(height: S.x2),
          Center(
            child: Pressable(
              onTap: () async {
                final app = c.read<AppState>();
                try {
                  await app.setTelemetryConsent(false);
                } catch (_) {
                  // Collection is already off for this session; keep the card
                  // up so the save can be retried.
                  if (mounted) setState(() => _saveFailed = true);
                  return;
                }
                if (mounted) _done();
              },
              semanticLabel:
                  l?.nudgeTelemetryTurnOffSemantics ?? 'Turn off diagnostics',
              child: Text(l?.nudgeTelemetryTurnOff ?? 'Turn off',
                  style: F.over.copyWith(
                      color: p.ink3, decoration: TextDecoration.underline)),
            ),
          ),
        ]),
      ),
    );
  }
}
