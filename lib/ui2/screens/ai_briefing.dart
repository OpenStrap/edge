import 'coach_text.dart';
// THE DATA BOUNDARY — the daily briefing, and exactly what left the device to
// produce it.
//
// `Briefing.inputs` is the compact metric snapshot the prompt was built from,
// stored beside every briefing since the engine was written. Nothing ever read
// it. That map IS the payload — `buildBriefingUserPrompt` writes one `key: value`
// line per entry, a duration as `sleep: 8h 32m` here too — so this screen can
// state, exactly and without hedging, what a third party received.
//
// For an app whose whole argument is that the data stays on the phone, this is
// not a nicety. It is the thing that makes choosing a cloud key a decision
// rather than a leap, and it is why the local presets come first in setup.

import '../../l10n/display_text.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../ai/ai_prefs.dart';
import '../../ai/briefing.dart';
import '../../ai/briefing_engine.dart';
import '../../coach/coach_config.dart';
import '../../state/app_state.dart';
import '../../data/day_label.dart';
import '../../coach/coach_engine.dart' show CoachException;
import '../../l10n/app_localizations.dart';
import '../ui2.dart';
import 'coach.dart' show CoachSetup, kCoachAccent;
import 'home_screen.dart' show go, pad, prettyDay, repoOf;

class AiBriefingScreen extends StatefulWidget {
  final BriefingPeriod period;
  const AiBriefingScreen({super.key, required this.period});

  @override
  State<AiBriefingScreen> createState() => _AiBriefingScreenState();
}

class _AiBriefingScreenState extends State<AiBriefingScreen> {
  Briefing? _b;
  // The moment this screen is about: null (now) for the morning briefing,
  // last night for an evening sweep opened before the evening window.
  DateTime? _at;
  bool _busy = false;
  String? _error;
  // Opt-in: journal-derived reasons in the morning "why". Null until loaded.
  bool? _journalReasons;

  @override
  void initState() {
    super.initState();
    _at = _sweepAt();
    final at = _at;
    _b = BriefingStore.read(
      widget.period,
      day: at == null ? null : todayLabel(at),
    );
    if (widget.period == BriefingPeriod.evening) _resolveSlot();
    if (widget.period == BriefingPeriod.morning) {
      AiPrefs.load()
          .then((a) {
            if (mounted) setState(() => _journalReasons = a.journalReasons);
          })
          .catchError((_) {});
    }
  }

  // Latest request wins: a slower earlier write must not repaint the switch.
  int _jrSeq = 0;

  Future<void> _setJournalReasons(bool on) async {
    final seq = ++_jrSeq;
    final configured = context.read<CoachConfig>().configured;
    final ok = await AiPrefs.setJournalReasons(on);
    if (!mounted || seq != _jrSeq) return;
    final now = AiPrefs.journalReasonsNow();
    final had = _b != null;
    setState(() {
      _journalReasons = ok ? on : now;
      _error = ok
          ? null
          : AppLocalizations.of(context)?.aiBriefingJournalReasonsSaveFailed ??
                "Couldn't save that setting. Try again.";
      // Turn-off only: a note written with reasons on must go. On opt-in the
      // old note stays until _generate replaces it.
      if (configured && !on) {
        _b = BriefingStore.read(
          widget.period,
          day: _at == null ? null : todayLabel(_at!),
        );
      }
    });
    context.read<AppState>().briefingUpdated();
    // The dropped note is rewritten now, not at the next foreground.
    if (ok && had && configured && !_busy) _generate();
  }

  // Refine with the user's real (possibly pre-17:00) slot once it is known.
  Future<void> _resolveSlot() async {
    final at = await _sweepAtResolved();
    if (!mounted || at == null) return;
    setState(() {
      _at = at;
      _b = BriefingStore.read(widget.period, day: todayLabel(at));
    });
  }

  Future<DateTime?> _sweepAtResolved() async {
    if (widget.period != BriefingPeriod.evening) return null;
    int? slot;
    try {
      slot = await context.read<AppState>().eveningSlotMin();
    } catch (_) {}
    return eveningSweepMoment(
      DateTime.now(),
      todayCached: BriefingStore.read(BriefingPeriod.evening) != null,
      eveningMin: slot ?? 17 * 60,
    );
  }

  // Re-resolved on every generate, so a screen left open past the evening
  // slot does not write yesterday's sweep over today's.
  DateTime? _sweepAt() => widget.period == BriefingPeriod.evening
      ? eveningSweepMoment(
          DateTime.now(),
          todayCached: BriefingStore.read(BriefingPeriod.evening) != null,
        )
      : null;

  Future<void> _generate() async {
    _at = await _sweepAtResolved();
    if (!mounted) return;
    final repo = repoOf(context);
    if (repo == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final b = await BriefingEngine(
        config: context.read<CoachConfig>(),
        repo: repo,
      ).generate(widget.period, now: _at, wallNow: DateTime.now());
      if (mounted) setState(() => _b = b);
    } catch (e) {
      if (mounted) {
        final l = AppLocalizations.of(context);
        setState(
          () => _error = e is CoachException
              ? e.message
              : (l?.aiBriefingFailedGeneric('$e') ?? 'It failed: $e'),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final cfg = c.watch<CoachConfig>();
    final b = _b;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              child: NavBar(
                uiText(c, widget.period.title),
                sub: b == null
                    ? ''
                    : (l?.aiBriefingForDay(prettyDay(b.day, l)) ??
                        'For ${prettyDay(b.day)}'),
              ),
            ),
            Expanded(
              child: ListView(
                padding: pad,
                children: [
                  const SizedBox(height: S.x2),
                  if (!cfg.configured)
                    StatusCard(
                      l?.aiBriefingNoModelTitle ?? 'No model is set up',
                      l?.aiBriefingNoModelBody ??
                          'A briefing is written by a model you choose. Until you '
                              'pick one there is nothing to generate and nothing '
                              'has been sent anywhere.',
                      fix: l?.aiBriefingChooseModel ?? 'Choose a model',
                      icon: LucideIcons.sparkles,
                      onFix: () => go(c, const CoachSetup()),
                    )
                  else if (b == null)
                    StatusCard(
                      l?.aiBriefingNothingTitle ?? 'Nothing written for today',
                      l?.aiBriefingNothingBody ??
                          'Briefings are generated on a schedule, or on demand '
                              'here.',
                      fix: _busy
                          ? (l?.aiBriefingWriting ?? 'Writing…')
                          : (l?.aiBriefingWriteNow ?? 'Write one now'),
                      icon: LucideIcons.sun,
                      onFix: _busy ? null : _generate,
                    )
                  else ...[
                    Surface(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            b.oneLiner == 'Nothing stood out tonight.'
                                ? uiText(c, b.oneLiner)
                                : b.oneLiner,
                            style: F.body.copyWith(color: p.ink, height: 1.5),
                          ),
                          if (b.breakdownMd.isNotEmpty) ...[
                            const SizedBox(height: S.x3),
                            Text(
                              b.breakdownMd,
                              style: F.cap.copyWith(color: p.ink2, height: 1.6),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: S.x3),
                    BigButton(
                      _busy
                          ? (l?.aiBriefingWriting ?? 'Writing…')
                          : (l?.aiBriefingWriteAgain ?? 'Write it again'),
                      icon: LucideIcons.refreshCw,
                      color: kCoachAccent,
                      soft: true,
                      onTap: _busy ? null : _generate,
                    ),
                  ],
                  if (_journalReasons != null) ...[
                    const SizedBox(height: S.x3),
                    Surface(
                      child: MergeSemantics(child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  l?.aiBriefingJournalReasonsTitle ??
                                      'Include journal in the why',
                                  style: F.head.copyWith(color: p.ink),
                                ),
                                Text(
                                  l?.aiBriefingJournalReasonsBody ??
                                      'Lets the briefing mention what you logged yesterday, such as alcohol, when it explains your recovery. Off: yesterday\'s journal is not added to the briefing.',
                                  style: F.cap.copyWith(color: p.ink2),
                                ),
                              ],
                            ),
                          ),
                          Switch.adaptive(
                            value: _journalReasons!,
                            onChanged: _setJournalReasons,
                          ),
                        ],
                      )),
                    ),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: S.x3),
                    StatusCard(
                      l?.aiBriefingFailedTitle ?? 'That did not go through',
                      coachPresentationText(l, _error!),
                      icon: LucideIcons.triangleAlert,
                    ),
                  ],
                  if (b != null)
                    SentPayload(
                      inputs: b.inputs,
                      endpoint: b.endpoint,
                      model: b.model,
                      asked: b.calledModel,
                      durationsAsHm: b.sentDurationsAsHm,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// What was sent, in full. Not a summary of it — the same map, every key.
///
/// A screen that showed "12 metrics" would be worse than nothing: it asks to be
/// trusted about the exact question it exists to answer.
class SentPayload extends StatelessWidget {
  final Map<String, dynamic> inputs;

  /// The endpoint and model recorded on the briefing ([Briefing.endpoint]).
  /// A null endpoint is a note saved before it was recorded: the banner then
  /// says it cannot tell, rather than reading today's settings, which may be
  /// a different provider (or Apple's on-device model) than the one it went to.
  final String? endpoint;
  final String? model;

  /// Whether a model was called at all — [Briefing.calledModel]. False for a
  /// nightly sweep that found nothing: there was no request, so the banner may
  /// not describe one.
  final bool asked;

  /// Whether durations went out as hours and minutes ([Briefing.sentDurationsAsHm]).
  /// A note from before that change was sent as raw minutes, and says so here.
  final bool durationsAsHm;

  const SentPayload({
    super.key,
    required this.inputs,
    required this.endpoint,
    this.model,
    this.asked = true,
    this.durationsAsHm = true,
  });

  /// True when the endpoint is on this machine, in which case nothing left it.
  static bool isLocal(String base) {
    // Apple's on-device model: the request never leaves the phone.
    if (base == kAppleOnDeviceBase) return true;
    final h = Uri.tryParse(base)?.host.toLowerCase() ?? '';
    return h == 'localhost' || h == '127.0.0.1' || h == '::1';
  }

  static String _label(String key) {
    final s = key.replaceAll('_', ' ');
    return s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}';
  }

  /// Verbatim, because this is a preview of a payload and not a metric card.
  /// [buildBriefingUserPrompt] writes `$v` for every entry, so a null reaches
  /// the model as the word `null` and this has to say the same — an em dash
  /// here would read as "withheld" for a value that was in fact sent, empty.
  /// (`_put` drops absent metrics before they get this far, so this is the
  /// belt and not the trousers.) A duration is shown as [promptHmEntry] sends
  /// it.
  static String _value(String k, dynamic v, bool hm) =>
      (hm ? promptHmEntry(k, v)?.$2 : null) ??
      (v is List ? v.join('\n') : '$v');

  /// A duration row is named as sent (`sleep`, not `sleep_min`), in the
  /// stage's own translated name: the existing labels say "(min)".
  static String _rowLabel(BuildContext c, String k, dynamic v, bool hm) {
    final d = hm ? promptHmEntry(k, v) : null;
    if (d == null) return uiText(c, _label(k));
    final l = AppLocalizations.of(c);
    return switch (d.$1) {
          'sleep' => l?.healthRowSleep,
          'sleep_debt' => l?.wearableRowSleepDebt,
          'deep' => l?.sleepDetailDeep,
          'rem' => l?.sleepDetailStageRem,
          'awake' => l?.sleepDetailStageAwake,
          _ => null,
        } ??
        _label(d.$1);
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final base = endpoint;
    final unknown = base == null;
    final host = base == null
        ? ''
        : base == kAppleOnDeviceBase
        ? kAppleOnDeviceModel
        : (Uri.tryParse(base)?.host ?? base);
    final local = base != null && isLocal(base);
    final modelName = model ?? '';
    final keys = inputs.keys.toList()..sort();
    // An empty payload is not "we sent an empty payload". The nightly sweep
    // calls no model at all on a day with no finding, so the banner must not go
    // on describing a request that never happened.
    final none = !asked;
    return Section(
      none || !local
          ? (l?.aiBriefingSentSection ?? 'What was sent')
          : (l?.aiBriefingReadSection ?? 'What was read'),
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Surface(
            elevation: 0,
            color: p.wash(none || local ? C.green : C.orange),
            child: Row(
              children: [
                Icon(
                  none || local ? LucideIcons.house : LucideIcons.cloudUpload,
                  size: 17,
                  color: p.on(none || local ? C.green : C.orange),
                ),
                const SizedBox(width: S.x3),
                Expanded(
                  child: Text(
                    none
                        ? (l?.aiBriefingNoneBody ??
                              'Nothing. There was no request — the note above was '
                                  'written on this phone.')
                        : unknown
                        ? (l?.aiBriefingUnknownBody ??
                              'This note was saved before the app recorded where briefings go, so it can’t say where these numbers were sent.')
                        : local
                        ? (l?.aiBriefingLocalBody(host) ??
                              'These numbers went to $host, on this machine. '
                                  'Nothing left it.')
                        : (l?.aiBriefingCloudBody(host, modelName) ??
                              'Only the rows below were sent to '
                                  '$host as $modelName. No raw '
                                  'recordings, no name, no identifier.'),
                    style: F.cap.copyWith(color: p.ink, height: 1.5),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: S.x3),
          if (none)
            StatusCard(
              l?.aiBriefingNoneCardTitle ??
                  'Nothing stood out, so nothing was asked',
              l?.aiBriefingNoneCardBody ??
                  'The sweep runs on this phone. It only calls a model when it has '
                      'a finding to hand it, and today it had none.',
              icon: LucideIcons.circleSlash,
            )
          else if (keys.isEmpty)
            StatusCard(
              l?.aiBriefingEmptyCardTitle ?? 'Nothing was available to send',
              l?.aiBriefingEmptyCardBody ??
                  'No metric had a value when this was written, so the prompt '
                      'carried none.',
              icon: LucideIcons.circleSlash,
            )
          else
            Surface(
              pad: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x2),
              child: Column(
                children: [
                  for (final k in keys)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: S.x2),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text(
                              _rowLabel(c, k, inputs[k], durationsAsHm),
                              style: F.cap.copyWith(color: p.ink3),
                            ),
                          ),
                          const SizedBox(width: S.x3),
                          Flexible(
                            child: Text(
                              _value(k, inputs[k], durationsAsHm),
                              textAlign: TextAlign.right,
                              style: F.cap.copyWith(color: p.ink),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
