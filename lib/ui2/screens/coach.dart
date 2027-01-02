import 'dart:async';
import 'coach_text.dart';
// COACH — the door onto the agentic AI that was already built.
//
// `lib/coach` has had a working tool-calling loop for months: read-only SQL over
// the derived views, figures the app draws natively, and confirmation-gated
// writes. It had no screen, so none of it could run. This is the screen.
//
// Three rules this file keeps:
//
//   1. LOCAL FIRST. The app is zero-egress by design, so the setup screen offers
//      Ollama and LM Studio before it offers anyone's cloud. A cloud key is a
//      deliberate choice, and the screen says what leaving the device means.
//   2. EVERY WRITE IS CONFIRMED. `confirm` is wired to a real dialog carrying
//      the tool's own human-readable summary. There is no path from a tool call
//      to a write that does not pass through it, and a destructive action gets
//      its own wording rather than the same "Confirm" as an add.
//   3. NO SECOND DESIGN SYSTEM. Figures are `CoachFigure` (the app's own
//      painters); everything else is grammar.dart. The one thing that is not is
//      the markdown body, because there is no house widget for prose.

import '../../data/db.dart';
import '../../l10n/display_text.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import '../../coach/coach_actions.dart' show coachWorkoutType;
import '../../coach/coach_apple.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../ai/briefing.dart' show currentBriefingPeriod;
import 'package:url_launcher/url_launcher.dart';
import '../../coach/coach_chatgpt.dart';
import '../../coach/coach_config.dart';
import '../../coach/coach_engine.dart';
import '../../coach/coach_prompt.dart' show kCoachNotesMaxChars;
import '../../state/prefs.dart';
import '../../state/app_state.dart';
import '../ui2.dart';
import 'ai_briefing.dart';
import '../../integrations/oauth_loopback.dart';
import '../../integrations/openrouter.dart';
import '../guides/guide_runner.dart' show GuideRunner;
import '../../state/vitals_only.dart';
import '../../theme/theme_switcher.dart' show themedRoute;
import 'coach_figures.dart';
import 'detail_load.dart';
import 'home_screen.dart' show go, pad, repoOf;
import 'metric_detail.dart' show detailLinkRow;
import 'journal_compose.dart' show OsTextField;

/// The coach's accent. Not a domain colour: the coach reads across all five.
const Color kCoachAccent = C.purple;

/// Whether the coach has a model behind it — false when there is no
/// [CoachConfig] above us, which is every golden.
///
/// The header button shows either way: with no model it opens the setup, so a
/// new user can find out there is a coach. [keyUnreadable] counts as configured: the key IS saved, this
/// process just could not read it through a locked keychain, and hiding the
/// button there would tell a configured user their coach had vanished.
bool coachReady(BuildContext c) {
  try {
    final cfg = c.watch<CoachConfig>();
    return cfg.configured || cfg.keyUnreadable;
  } catch (_) {
    return false;
  }
}

/// [coachReady] for an event handler, which must not listen.
///
/// `watch` outside `build` trips a provider assert, and the catch above turns
/// that into a plain "not configured" — so a tap handler asking [coachReady]
/// sends a fully configured user to the setup form every time.
bool coachReadyNow(BuildContext c) {
  try {
    final cfg = c.read<CoachConfig>();
    return cfg.configured || cfg.keyUnreadable;
  } catch (_) {
    return false;
  }
}

/// Opens the coach, asking [ask] straight away when there is one. With no model
/// behind it yet, the setup opens instead.
void openCoach(BuildContext c, {String? ask}) => go(
    c,
    coachReadyNow(c)
        ? CoachScreen(initialMessage: ask, startNewSession: ask != null)
        : CoachSetup(ask: ask));

/// The coach's place in every tab's header, beside the avatar.
class CoachButton extends StatelessWidget {
  const CoachButton({super.key});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final ink = p.on(kCoachAccent);
    return Pressable(
      semanticLabel: coachReady(c)
          ? (l?.homeAskCoach ?? 'Ask the coach')
          : (l?.homeCoachSetUpChip ?? 'Set up the coach'),
      onTap: () => openCoach(c),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: S.x3, vertical: S.x2),
        decoration: BoxDecoration(color: p.card, borderRadius: R.rPill),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(LucideIcons.sparkles, size: 16, color: ink),
          const SizedBox(width: S.x2),
          Flexible(
            // Spoken once, by the label above.
            child: ExcludeSemantics(
              child: Text(l?.coachNavTitle ?? 'Coach',
                  style:
                      F.cap.copyWith(color: ink, fontWeight: FontWeight.w600)),
            ),
          ),
        ]),
      ),
    );
  }
}

/// A question about the screen it sits on, sent to the coach on tap.
class AskCoachRow extends StatelessWidget {
  final String question;
  const AskCoachRow(this.question, {super.key});

  @override
  Widget build(BuildContext c) => Padding(
        padding: const EdgeInsets.only(top: S.x3),
        child: detailLinkRow(
            c,
            LucideIcons.sparkles,
            AppLocalizations.of(c)?.homeAskCoach ?? 'Ask the coach',
            question,
            () => openCoach(c, ask: question)),
      );
}

/// What the Profile row should say under "AI coach", or null when there is no
/// [CoachConfig] above this context at all.
///
/// Same try/catch as [coachReady] and for the same reason: the golden harness
/// mounts screens without the app's providers, and a throw there is a red test
/// about the harness rather than about the screen. Null and "Not set up" are
/// deliberately the same sentence to the reader — from the row's point of view
/// an unreadable config and an unset one both mean the setup form is what the
/// tap should open.
String? coachSubtitle(BuildContext c) {
  try {
    final cfg = c.watch<CoachConfig>();
    return cfg.configured
        ? cfg.model
        : (AppLocalizations.of(c)?.coachNotSetUp ?? 'Not set up');
  } catch (_) {
    return null;
  }
}

class CoachScreen extends StatefulWidget {
  /// A message to send the moment the engine is up — visibly, as the user's
  /// own turn, so the model runs its tools on it like any other question
  /// (nothing is injected as trusted prose). [startNewSession] opens a fresh
  /// conversation for it first.
  final String? initialMessage;
  final bool startNewSession;

  const CoachScreen({
    super.key,
    this.initialMessage,
    this.startNewSession = false,
  });

  @override
  State<CoachScreen> createState() => _CoachScreenState();
}

class _CoachScreenState extends State<CoachScreen> {
  final _restore = DetailLoad<CoachEngine?>('coach-transcript');
  final _sessions = DetailLoad<List<CoachSessionMeta>>('coach-sessions');
  CoachEngine? get _engine => _restore.last;
  final List<CoachItem> _items = [];
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _busy = false;
  String? _status;
  // One widget per transcript item, so status ticks do not re-parse old bubbles.
  final Map<CoachItem, Widget> _bubbles = Map.identity();

  static List<String> _starters(BuildContext c) {
    final l = AppLocalizations.of(c);
    // Apple's on-device model answers from the last two weeks and cannot
    // chart or log, so it is offered only the questions it can answer.
    // Settings › Vitals only: the opener asks after the readings, not a score
    // the model would then have to refuse.
    final first = VitalsOnlyMode.instance.on
        ? (l?.coachStarterVitals ??
            'How do my resting HR and HRV compare with my usual?')
        : (l?.coachStarterRecovery ?? 'How recovered am I today, and why?');
    if (c.watch<CoachConfig>().usesApple) {
      return [
        first,
        l?.coachStarterSleep ?? 'How has my sleep been this week?',
      ];
    }
    return [
      first,
      l?.coachStarterHrvChart ?? 'Chart my HRV over the last month',
      l?.coachStarterSleep ?? 'How has my sleep been this week?',
      l?.coachStarterAteYesterday ?? 'What did I eat yesterday?',
      l?.coachStarterLogWater ?? 'Log 500 ml of water for today',
      l?.coachStarterLogRun ?? 'I ran for 40 minutes this morning — log it',
    ];
  }

  @override
  void initState() {
    super.initState();
    _initEngine(LoadCause.initial);
  }

  Future<void> _initEngine(LoadCause cause) async {
    final repo = repoOf(context);
    final storageKey = (repo == null ? null : context.read<AppState>().user?['id'])
        ?.toString() ?? 'local';
    final about = About.undated(_restore.key, [storageKey]);
    final outcome = await _restore.refresh(about, cause, () async {
      if (repo == null) return null;
      unawaited(LocalDb.bumpUsageCounter('coach_open'));
      final app = context.read<AppState>();
      final engine = CoachEngine(
        config: context.read<CoachConfig>(),
        api: repo,
        storageKey: storageKey,
        startLiveWorkout: (type) {
          final running = app.activeWorkout?.workoutId;
          if (running != null) return (id: running, started: false);
          app.startWorkout(type: coachWorkoutType(type));
          return (id: app.activeWorkout!.workoutId!, started: true);
        },
        stopLiveWorkout: (id) async {
          if (app.activeWorkout?.workoutId != id) return null;
          await app.stopWorkout();
          // No row: dropped as a mis-tap, or deleted while the stop ran.
          final saved = await LocalDb.session(id) != null;
          return {'workout_id': id, 'ended': true, if (!saved) 'saved': false};
        },
      );
      try {
        await engine.restore();
        if (!mounted) {
          engine.dispose();
          return null;
        }
        if (widget.startNewSession) engine.newSession();
        return engine;
      } catch (_) {
        engine.dispose();
        rethrow;
      }
    }, (_) => about);
    // A newer restore does this work for itself.
    final engine = _engine;
    if (outcome is! RefreshLoaded || !mounted || engine == null) return;
    _items.addAll(engine.transcript);
    _scrollDown();
    final first = widget.initialMessage;
    if (first != null && first.trim().isNotEmpty && !_sentInitial) {
      _sentInitial = true;
      await _send(first);
    }
  }

  bool _sentInitial = false;

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    // Not `_engine?.dispose()`: a `send` can still be in flight (a local
    // model's first response can take minutes), and closing the shared HTTP
    // client out from under it aborts the request instead of letting it land.
    // `requestDispose` defers the actual close until `send`'s own `finally`
    // sees it — see coach_engine.dart.
    _engine?.requestDispose();
    _restore.dispose();
    _sessions.dispose();
    super.dispose();
  }

  Future<void> _send(String text) async {
    final t = text.trim();
    final engine = _engine;
    if (t.isEmpty || _busy || engine == null) return;
    _input.clear();
    setState(() => _busy = true);
    // Read before the await: `send` can outlive this screen.
    final app = context.read<AppState>();
    var wrote = false;
    try {
      // `send` can block for up to 120 s, so every callback below can land after
      // the user has popped the screen.
      await engine.send(
        t,
        onItem: (it) {
          if (!mounted) return;
          setState(() => _items.add(it));
          _scrollDown();
        },
        onStatus: (s) {
          if (mounted) setState(() => _status = s);
        },
        confirm: (req) async {
          // screen is gone: nobody to ask. engine reports "not done" and
          // stops the turn, no retries
          if (!mounted) throw CoachScreenClosed();
          final ok = await _confirm(req);
          if (ok) wrote = true;
          return ok;
        },
      );
    } catch (e) {
      if (mounted) {
        // Send is the retry. Not after a confirmed write: it could log twice.
        if (!wrote && _input.text.isEmpty) _input.text = t;
        setState(() {
          _items.add(
            CoachItem.error(
              e is CoachException
                  ? e.message
                  : (AppLocalizations.of(context)?.coachSomethingWrong('$e') ??
                      'Something went wrong: $e'),
            ),
          );
        });
      }
    } finally {
      // Unlocked only once the save is done: the menu's new / open / delete
      // change the engine's open chat, and the save is still reading it.
      try {
        await engine.persist(); // survive reopen
      } finally {
        if (mounted) {
          setState(() {
            _busy = false;
            _status = null;
          });
        }
      }
      // A confirmed write can change what the reminders should say — a dose
      // marked or added, a day rated — and they are armed ahead of time.
      // The screens under this one re-read too, or they keep the old day.
      if (wrote) {
        app.bumpInsights();
        await app.refreshAiReminders();
      }
      _scrollDown();
    }
  }

  /// THE write gate. Every action tool routes through here, and the dialog
  /// carries the tool's own summary rather than a generic "the AI wants to do
  /// something" — a confirmation that does not say what it confirms is a tap
  /// target, not consent.
  Future<bool> _confirm(ActionRequest req) async {
    final destructive = req.tool.startsWith('delete_');
    final p = P.of(context);
    final l = AppLocalizations.of(context);
    final ok = await showDialog<bool>(
      context: context,
      animationStyle: sheetMotion(context),
      builder: (d) => AlertDialog(
        backgroundColor: p.card,
        scrollable: true,
        title: Text(
          uiText(context, req.title),
          style: F.head.copyWith(color: p.ink),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              coachActionSummary(context, req),
              style: F.body.copyWith(color: p.ink2, height: 1.4),
            ),
            const SizedBox(height: S.x3),
            Text(
              destructive
                  ? (l?.coachDestructiveWarning ??
                      'This removes data from this device and cannot be undone.')
                  : (l?.coachSafeWarning ?? 'Nothing is written until you tap below.'),
              style: F.cap.copyWith(color: p.ink3),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(d).pop(false),
            child: Text(l?.actionCancel ?? 'Cancel', style: F.body.copyWith(color: p.ink2)),
          ),
          TextButton(
            onPressed: () => Navigator.of(d).pop(true),
            child: Text(
              destructive ? (l?.coachDeleteIt ?? 'Delete it') : (l?.coachSaveIt ?? 'Save it'),
              style: F.body.copyWith(
                color: p.on(destructive ? C.red : kCoachAccent),
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  // Switching or clearing the session while a reply is in flight would hand
  // the engine's live history and transcript to another chat: `send` keeps
  // appending its tool calls and answer to them, and the `persist()` in
  // `_send`'s finally writes them under whichever session is current then,
  // so the reply lands in the wrong chat and the question is lost.
  void _newChat() {
    if (_busy) return;
    _engine?.newSession();
    setState(() {
      _bubbles.clear();
      _items.clear();
    });
  }

  // Opening or deleting a chat swaps the engine's open chat, so the composer
  // stays locked until that is done, the same way the menu does during a send.
  Future<void> _sessionChange(Future<void> Function() change) async {
    setState(() => _busy = true);
    try {
      await change();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openSession(String id) async {
    if (_busy) return;
    final engine = _engine;
    if (engine == null) return;
    await _sessionChange(() => engine.openSession(id));
    if (!mounted) return;
    setState(() {
      _bubbles.clear();
      _items
        ..clear()
        ..addAll(engine.transcript);
    });
    _scrollDown();
  }

  void _scrollDown() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: motion(context, Motion.slow),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _menu() async {
    final engine = _engine;
    final p = P.of(context);
    final l = AppLocalizations.of(context);
    // While a reply is coming in, the open chat stays put: the running send
    // keeps writing into the engine's working chat, so starting, opening or
    // deleting one under it would put the reply's tail in the wrong chat or
    // save a deleted one back. The sheet doesn't rebuild with this screen, so
    // the rows read this snapshot and stay disabled until it is reopened, even
    // if the reply finishes meanwhile. The handlers re-check `_busy` regardless.
    final locked = _busy || engine == null;
    void readSessions(LoadCause cause) {
      if (engine == null || !mounted) return;
      final about = About.undated(_sessions.key, [engine.storageKey]);
      _sessions.refresh(about, cause, engine.listSessions, (_) => about);
    }
    readSessions(LoadCause.initial);
    await showModalBottomSheet<void>(
      context: context,
      sheetAnimationStyle: sheetMotion(context),
      backgroundColor: p.card,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: ShownScope(
          source: _sessions,
          builder: (sheet) => ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x4),
            children: [
              _MenuRow(
                LucideIcons.plus,
                l?.coachNewChat ?? 'New chat',
                onTap: locked
                    ? null
                    : () {
                        Navigator.of(sheet).pop();
                        _newChat();
                      },
              ),
              // NO "AI settings" ROW. Choosing the model is a setting and
              // settings live in Profile — [CoachSetup] is pushed from there
              // now. Two doors onto one form is how a setting ends up with two
              // different states in a user's head, and this screen is where
              // you talk to the thing, not where you configure it. The only
              // way into the form from here is the not-set-up card in [_body],
              // which is a recovery state rather than a settings entry.
              _MenuRow(
                LucideIcons.fileText,
                l?.coachBriefingMenuTitle ?? 'Briefing, and what was sent',
                sub: l?.coachBriefingNumbersSub ?? 'The numbers each briefing was written from',
                onTap: () {
                  Navigator.of(sheet).pop();
                  go(
                    context,
                    AiBriefingScreen(
                      period: currentBriefingPeriod(DateTime.now()),
                    ),
                  );
                },
              ),
              if (engine != null) ...[
                const SizedBox(height: S.x4),
                Text(
                  l?.coachPastChats ?? 'Past chats',
                  style: F.head.copyWith(color: p.ink),
                ),
                const SizedBox(height: S.x2),
                if (Shown.failed(sheet, _sessions.key))
                  _readFailed(sheet, () => readSessions(LoadCause.retry))
                else
                  // Held, the chats last listed are the placeholder rows.
                  detailRegion<List<CoachSessionMeta>>(sheet, _sessions.key,
                      value: Shown.data<List<CoachSessionMeta>>(
                          sheet, _sessions.key),
                      shape: () => _sessions.last ?? const [],
                      body: (list) => Builder(builder: (c) {
                    if (list.isEmpty) {
                      // Held, nothing has said this is the first conversation.
                      return Text(
                        Shown.placeholder(sheet, _sessions.key)
                            ? ''
                            : l?.coachNoChatsYet ??
                                'Nothing yet — this is your first conversation.',
                        style: F.cap.copyWith(color: p.ink3),
                      );
                    }
                    return CoachChatList(
                      sessions: list, // the store keeps 30
                      locked: locked,
                      onOpen: (id) {
                        if (_busy) return;
                        Navigator.of(sheet).pop();
                        _openSession(id);
                      },
                      onDelete: (id) async {
                        if (_busy) return;
                        final title = list
                            .firstWhere((s) => s.id == id, orElse: () => list.first)
                            .title;
                        final ok = await showDialog<bool>(
                          context: sheet,
                          animationStyle: sheetMotion(sheet),
                          builder: (d) => AlertDialog(
                            backgroundColor: p.card,
                            title: Text(
                              l?.coachDeleteChat(title.isEmpty
                                      ? (l.coachUntitledChat)
                                      : title) ??
                                  'Delete $title',
                              style: F.head.copyWith(color: p.ink),
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.of(d).pop(false),
                                child: Text(l?.actionCancel ?? 'Cancel',
                                    style: F.body.copyWith(color: p.ink2)),
                              ),
                              TextButton(
                                onPressed: () => Navigator.of(d).pop(true),
                                child: Text(l?.coachDeleteIt ?? 'Delete it',
                                    style: F.body.copyWith(color: p.on(C.red))),
                              ),
                            ],
                          ),
                        );
                        if (ok != true || _busy || !mounted) return;
                        final wasOpen = id == engine.sessionId;
                        await _sessionChange(() => engine.deleteSession(id));
                        if (sheet.mounted && mounted) {
                          // Asked for, so it masks the kept list, which still
                          // holds the deleted chat: not drawn or tapped again.
                          readSessions(LoadCause.retry);
                        }
                        if (wasOpen && mounted) {
                          setState(() {
                            _bubbles.clear();
                            _items.clear();
                          });
                        }
                      },
                    );
                  })),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _readFailed(BuildContext c, VoidCallback retry) {
    final l = AppLocalizations.of(c);
    return StatusCard(
      l?.wellnessLoadFailedTitle ?? 'This could not be read',
      l?.wellnessLoadFailedBody ?? 'Nothing was deleted.',
      fix: l?.coachTryAgainFix ?? 'Try again',
      icon: LucideIcons.databaseZap,
      onFix: retry,
    );
  }

  @override
  Widget build(BuildContext c) => ShownScope(source: _restore, builder: _build);

  Widget _build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final cfg = c.watch<CoachConfig>();
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              child: NavBar(
                l?.coachNavTitle ?? 'Coach',
                sub: cfg.configured
                    ? (cfg.usesChatGpt
                        ? '${cfg.model} · ${uiText(c, 'Using ChatGPT plan')}'
                        : cfg.model)
                    : (l?.coachNotSetUp ?? 'Not set up'),
                trailing: Pressable(
                  semanticLabel: l?.coachMenuSemantic ?? 'Chats and AI settings',
                  onTap: _menu,
                  child: Icon(LucideIcons.ellipsis, size: 22, color: p.ink),
                ),
              ),
            ),
            Expanded(
              child: !cfg.configured || cfg.keyUnreadable
                  ? _body(c, p, cfg)
                  : Shown.failed(c, _restore.key)
                  ? Center(child: _readFailed(c, () => _initEngine(LoadCause.retry)))
                  // Until stored chats are read, the conversation's opening
                  // card is the placeholder.
                  : detailRegion<bool>(c, _restore.key,
                      value: Shown.has(c, _restore.key) ? true : null,
                      shape: () => false,
                      body: (read) => read ? _body(c, p, cfg) : _held(p)),
            ),
            if (_status != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(S.x5, S.x2, S.x5, 0),
                child: Row(
                  children: [
                    RepaintBoundary(
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator.adaptive(
                          strokeWidth: 2,
                          valueColor: AlwaysStoppedAnimation<Color>(p.on(kCoachAccent)),
                        ),
                      ),
                    ),
                    const SizedBox(width: S.x3),
                    Expanded(
                      child: Semantics(
                        liveRegion: true,
                        child: Text(
                          coachPresentationText(
                            AppLocalizations.of(context),
                            _status ?? '',
                          ),
                          style: F.cap.copyWith(color: p.ink3),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (cfg.configured && _engine != null) _composer(c, p),
          ],
        ),
      ),
    );
  }

  // While stored chats are read, the conversation's opening card stands in
  // with no claim on it: the read has not said there is no data, or that this
  // is a first conversation.
  Widget _held(P p) => ListView(
        padding: pad,
        children: [
          const SizedBox(height: S.x2),
          Surface(
            color: p.wash(kCoachAccent),
            elevation: 0,
            child: Text('', style: F.body.copyWith(height: 1.45)),
          ),
        ],
      );

  Widget _body(BuildContext c, P p, CoachConfig cfg) {
    final l = AppLocalizations.of(c);
    // The key IS saved, this process just could not read it. Showing the setup
    // wall here would tell the user their key is gone and invite them to paste
    // it again.
    if (cfg.keyUnreadable) {
      return ListView(
        padding: pad,
        children: [
          const SizedBox(height: S.x4),
          StatusCard(
            l?.coachKeyStillSavedTitle ?? 'Your key is still saved',
            l?.coachKeyStillSavedBody ??
                'It could not be read from the keychain this time, which happens '
                    'when the app is woken while the phone is locked.',
            fix: l?.coachTryAgainFix ?? 'Try again',
            icon: LucideIcons.lock,
            onFix: () async {
              await cfg.refreshKeyOnResume();
              if (mounted) setState(() {});
            },
          ),
        ],
      );
    }
    if (!cfg.configured) {
      return ListView(
        padding: pad,
        children: [
          const SizedBox(height: S.x4),
          StatusCard(
            l?.coachNotSetUpTitle ?? 'The coach is not set up',
            l?.coachNotSetUpBody ??
                'Pick a model on your own computer, or any OpenAI-compatible provider with your own key.',
            fix: l?.coachChooseModelFix ?? 'Choose a model',
            icon: LucideIcons.sparkles,
            onFix: () => go(c, const CoachSetup()),
          ),
        ],
      );
    }
    if (_engine == null) {
      return ListView(
        padding: pad,
        children: [
          const SizedBox(height: S.x4),
          StatusCard(
            l?.coachNoDataTitle ?? 'No data to read yet',
            l?.coachNoDataBody ??
                'The coach answers from your scored days, and there are none on this phone yet. Wear the band overnight and sync in the morning.',
            icon: LucideIcons.database,
          ),
        ],
      );
    }
    if (_items.isEmpty) {
      return ListView(
        padding: pad,
        children: [
          const SizedBox(height: S.x2),
          Surface(
            color: p.wash(kCoachAccent),
            elevation: 0,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  cfg.usesApple
                      ? (l?.coachIntroBodyApple ??
                          'Ask about your last two weeks. It can’t log or chart '
                              'anything.')
                      : (l?.coachIntroBody ??
                          'Ask about anything the app measures, and it can log food, '
                              'water, workouts, doses and how you felt — always asking '
                              'first.'),
                  style: F.body.copyWith(color: p.ink, height: 1.45),
                ),
              ],
            ),
          ),
          Section(
            l?.coachTryAsking ?? 'Try asking',
            Surface(
              pad: const EdgeInsets.symmetric(vertical: S.x1),
              child: Column(
                children: [
                  for (final s in _starters(c))
                    Pressable(
                      onTap: () => _send(s),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: S.x4,
                          vertical: S.x3,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                s,
                                style: F.body.copyWith(color: p.ink2),
                              ),
                            ),
                            Icon(
                              LucideIcons.chevronRight,
                              size: 16,
                              color: p.ink3,
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      );
    }
    return ListView.builder(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x4, S.x4),
      itemCount: _items.length,
      itemBuilder: (_, i) =>
          _bubbles.putIfAbsent(_items[i], () => _Bubble(item: _items[i])),
    );
  }

  Widget _composer(BuildContext c, P p) {
    final l = AppLocalizations.of(c);
    return Padding(
    padding: EdgeInsets.fromLTRB(
      S.x4,
      S.x2,
      S.x4,
      S.x3,
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: S.x4,
              vertical: S.x2,
            ),
            decoration: BoxDecoration(
              color: p.card,
              borderRadius: R.rXl,
              border: Border.all(color: p.line),
            ),
            child: Semantics(
              label: l?.coachAskLabel ?? 'Ask the coach',
              textField: true,
              child: TextField(
                controller: _input,
                minLines: 1,
                maxLines: 4,
                enabled: !_busy,
                style: F.body.copyWith(color: p.ink),
                cursorColor: p.on(kCoachAccent),
                textInputAction: TextInputAction.send,
                onSubmitted: _busy ? null : _send,
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  hintText: l?.coachInputHint ?? 'Ask about your health…',
                  hintStyle: F.body.copyWith(color: p.ink3),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: S.x2),
        Pressable(
          semanticLabel: l?.coachSendLabel ?? 'Send',
          onTap: _busy ? null : () => _send(_input.text),
          child: Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: _busy ? p.card2 : p.fill(kCoachAccent),
            ),
            child: Icon(
              LucideIcons.arrowUp,
              size: 20,
              color: _busy ? p.ink3 : p.inkOnFill,
            ),
          ),
        ),
      ],
    ),
  );
  }
}

/// One transcript entry. The user's turn is a soft bubble; the answer is the
/// page (no card chrome — a card around every answer makes a chat read as a
/// feed); figures keep their own frame.
class _Bubble extends StatelessWidget {
  final CoachItem item;
  const _Bubble({required this.item});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    switch (item.kind) {
      case CoachItemKind.user:
        return Align(
          alignment: Alignment.centerRight,
          child: Container(
            margin: const EdgeInsets.only(bottom: S.x3, left: S.x12),
            padding: const EdgeInsets.symmetric(
              horizontal: S.x4,
              vertical: S.x3,
            ),
            decoration: BoxDecoration(
              color: p.wash(kCoachAccent),
              borderRadius: R.rLg,
            ),
            child: Text(
              item.text ?? '',
              style: F.body.copyWith(color: p.ink, height: 1.4),
            ),
          ),
        );
      case CoachItemKind.assistant:
        return Padding(
          padding: const EdgeInsets.only(bottom: S.x4),
          child: CoachAnswerText(
            item.text ?? '',
            style: F.body.copyWith(color: p.ink, height: 1.5),
          ),
        );
      case CoachItemKind.chart:
        return Padding(
          padding: const EdgeInsets.only(bottom: S.x4),
          child: CoachFigure(spec: item.chart!.toJson()),
        );
      case CoachItemKind.render:
        return Padding(
          padding: const EdgeInsets.only(bottom: S.x4),
          child: CoachFigure(spec: item.render!),
        );
      case CoachItemKind.error:
        return Padding(
          padding: const EdgeInsets.only(bottom: S.x4),
          child: Semantics(
            container: true,
            liveRegion: true,
            child: StatusCard(
              AppLocalizations.of(c)?.coachErrorTitle ?? 'That did not go through',
              coachPresentationText(AppLocalizations.of(c), item.text ?? ''),
              icon: LucideIcons.triangleAlert,
            ),
          ),
        );
    }
  }
}

/// The markdown body of a coach answer.
///
/// The text is model output, so it is untrusted: it reflects whatever provider
/// or proxy is configured and anything that was in the model's context. Left to
/// its defaults, GptMarkdown renders `![](url)` with a NetworkImage, which makes
/// the phone GET that URL the moment the bubble paints, and again every time a
/// saved conversation reopens. A reply could carry health values it just read
/// over SQL out in the query string to any host, without a tap. Images are
/// therefore drawn as an inert placeholder and never fetched.
class CoachAnswerText extends StatelessWidget {
  const CoachAnswerText(this.text, {super.key, this.style});

  final String text;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return GptMarkdown(
      text,
      style: style,
      imageBuilder: (context, url, width, height) => Icon(
        LucideIcons.imageOff,
        size: 18,
        color: P.of(context).ink3,
      ),
    );
  }
}

/// The past-chats rows of the coach menu. [locked] while a reply is coming
/// in: the running send writes into the open chat, so neither opening another
/// one nor deleting one may happen under it.
class CoachChatList extends StatelessWidget {
  final List<CoachSessionMeta> sessions;
  final bool locked;
  final void Function(String id) onOpen;
  final Future<void> Function(String id) onDelete;
  const CoachChatList({
    super.key,
    required this.sessions,
    required this.locked,
    required this.onOpen,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    return Column(
      children: [
        for (final s in sessions)
          _MenuRow(
            LucideIcons.messageSquare,
            s.title.isEmpty ? (l?.coachUntitledChat ?? 'Untitled chat') : s.title,
            sub: s.preview,
            onTap: locked ? null : () => onOpen(s.id),
            onRemove: locked ? null : () => onDelete(s.id),
          ),
      ],
    );
  }
}

class _MenuRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String sub;
  final VoidCallback? onTap;
  final VoidCallback? onRemove;
  const _MenuRow(
    this.icon,
    this.title, {
    this.sub = '',
    this.onTap,
    this.onRemove,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Pressable(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x3),
        child: Row(
          children: [
            Icon(icon, size: 17, color: p.ink3),
            const SizedBox(width: S.x3),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: F.body.copyWith(color: p.ink),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (sub.isNotEmpty)
                    Text(
                      sub,
                      style: F.cap.copyWith(color: p.ink3),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
            if (onRemove != null)
              Pressable(
                semanticLabel:
                    AppLocalizations.of(c)?.coachDeleteChat(title) ?? 'Delete $title',
                onTap: onRemove,
                child: Icon(LucideIcons.trash2, size: 16, color: p.ink3),
              ),
          ],
        ),
      ),
    );
  }
}

// ═══════════════════════ setup ═══════════════════════

/// A provider preset. Local ones come first and carry no key, because a model
/// running on the user's own machine is the only configuration where the health
/// data never leaves their control.
class _Preset {
  final String label, sub, baseUrl;
  final bool local;
  const _Preset(this.label, this.sub, this.baseUrl, {this.local = false});
}

List<_Preset> _presets(BuildContext c) {
  final local = AppLocalizations.of(c)?.coachLocalSub ??
      'On this network.';
  return <_Preset>[
    _Preset('Ollama', local, 'http://localhost:11434/v1', local: true),
    _Preset('LM Studio', local, 'http://localhost:1234/v1', local: true),
    _Preset('OpenAI', 'api.openai.com', 'https://api.openai.com/v1'),
    _Preset('Anthropic', 'api.anthropic.com', 'https://api.anthropic.com/v1'),
    _Preset('Google Gemini', 'generativelanguage.googleapis.com', 'https://generativelanguage.googleapis.com/v1beta'),
    _Preset('OpenRouter', 'openrouter.ai', 'https://openrouter.ai/api/v1'),
  ];
}

class CoachSetup extends StatefulWidget {
  static const providerDetailsDivider = ValueKey('coach-provider-details');

  const CoachSetup({super.key, this.ask});

  /// The question that led here: asked once the setup is saved.
  final String? ask;

  /// The fields Help's coach-setup guide points at (guide_coach_setup.dart).
  static const baseUrlKey = ValueKey('coach-setup-base-url');
  static const apiKeyKey = ValueKey('coach-setup-api-key');
  static const modelKey = ValueKey('coach-setup-model');
  /// The note under the API key that the guide's local-address step points to.
  static const localServeNoteKey = ValueKey('coach-setup-local-serve-note');
  static const modelListKey = ValueKey('coach-setup-model-list');
  /// "Continue with ChatGPT", which reads "Cancel sign-in" while the browser
  /// is up: one key for both, so the guide's step holds through the sign-in.
  static const chatgptSignInKey = ValueKey('coach-setup-chatgpt-sign-in');
  /// The person's own note for the coach (see `coachSystemPrompt`).
  static const notesKey = ValueKey('coach-setup-notes');

  @override
  State<CoachSetup> createState() => _CoachSetupState();
}

class _CoachSetupState extends State<CoachSetup> with WidgetsBindingObserver {
  late final TextEditingController _base;
  late final TextEditingController _key;
  LoopbackAuth? _openRouter;
  late final TextEditingController _search;
  late final TextEditingController _timeout;
  late final TextEditingController _notes;
  /// The last write of the note was refused by storage; shown under the
  /// field until a later write lands.
  bool _notesUnsaved = _notesRefused;

  /// The newest note write's answer, kept past this screen. SharedPreferences
  /// keeps a refused value in its cache, so a reopened screen would show the
  /// refused text as saved and, the text being unchanged, never write it again.
  static bool _notesRefused = false;
  static int _notesSeq = 0;
  late CoachApi _api;

  /// "ChatGPT" is chosen instead of a base URL + key. Saved by [_save] only;
  /// signing in alone does not switch how the coach is paid for.
  late bool _chatgpt;

  /// Apple's on-device model is the coach's provider. Saved the moment the
  /// switch moves; while on, the other provider fields are hidden.
  late bool _apple;
  AppleAiStatus? _appleStatus;
  String? _appleMsg;
  late final ChatGptAuth _chatgptAuth; // for dispose, which must not read context
  bool _signingIn = false;
  /// The model Save will store when nothing has been typed: the saved one at
  /// first, then whatever list row was last tapped. Typing in [_search]
  /// clears it (see [_onSearchChanged]) so a typed id is never silently
  /// overridden by a selection the form wasn't showing.
  String _model = '';

  /// True only while [_model] came from tapping a row of [_models]. A saved
  /// id the list happens to name is not a pick, so an API change keeps it.
  bool _modelPicked = false;
  String _lastSearch = '';
  List<String> _models = const [];
  bool _loading = false;
  String? _msg;

  /// The origin whatever key is currently STORED (in the keychain, not just
  /// visible in [_key]) belongs to. Set at init and only ever advanced by
  /// [_onBaseChanged] or a successful [_save] — never by [_key] itself, so
  /// that clearing the field programmatically doesn't erase the record of an
  /// origin change still needing [_pendingKeyDelete] applied.
  late String _keyOrigin;
  late CoachApi _defaultApi;

  /// True once the base URL has moved to a different origin than [_keyOrigin]
  /// and no replacement key has been typed since. [_save] must force-delete
  /// the stored key in this case rather than leaving it untouched — the
  /// field reading empty is NOT proof there is nothing to delete: a key that
  /// exists but could not be read (`CoachConfig.keyUnreadable`) also seeds
  /// [_key] empty, and without this flag that "empty" was indistinguishable
  /// from "no key ever existed", so the old, unreadable key survived the
  /// origin change and was later sent to the new endpoint.
  bool _pendingKeyDelete = false;

  /// A save is running: the config can hold the new key beside the old URL.
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final cfg = context.read<CoachConfig>();
    _base = TextEditingController(text: cfg.baseUrl);
    _key = TextEditingController(text: cfg.apiKey ?? '');
    _search = TextEditingController();
    _timeout = TextEditingController(text: cfg.timeoutSeconds.toString());
    // The note is not part of the provider form: it applies to whichever
    // provider is saved, and is stored as it is typed rather than by Save.
    _notes = TextEditingController(text: Prefs.getString(Prefs.coachNotes, ''));
    // The saved bring-your-own route and model, not the Apple display values:
    // they are what switching Apple off must bring back.
    _chatgpt = cfg.savedUsesChatGpt;
    _api = _chatgpt ? CoachApi.responses : cfg.api;
    _apple = cfg.usesApple;
    _refreshAppleStatus();
    // Apple Intelligence may be turned on in Settings while this is open.
    WidgetsBinding.instance.addObserver(this);
    _chatgptAuth = cfg.chatgpt;
    _model = cfg.savedModel;
    _modelPicked = false;
    _keyOrigin = coachEndpointOrigin(cfg.baseUrl);
    _defaultApi = CoachApi.defaultFor(cfg.baseUrl);
    // The base URL decides which preset is lit and whether a key is needed, and
    // the search box filters the list — both are read during build, so both
    // have to rebuild it (both listeners call setState).
    _base.addListener(_onBaseChanged);
    // Deliberately NOT tracked via a _key listener: an early attempt cleared
    // _pendingKeyDelete as soon as the user typed a replacement, but typing
    // one and then erasing it left the flag cleared with nothing to show for
    // it — coachApiKeyToSave, called from _save with the CURRENT _key.text,
    // already derives "is there a real replacement right now" correctly by
    // checking the trimmed text itself; _pendingKeyDelete only needs to say
    // whether the endpoint changed, not track the field's history.
    _search.addListener(_onSearchChanged);
    _notes.addListener(_onNotesChanged);
  }

  /// Stores the note as it is typed. The controller also notifies on cursor
  /// and selection moves, so only a text change writes, unless the last write
  /// was refused. Only the newest write's answer is shown.
  void _onNotesChanged() {
    final text = _notes.text;
    if (!_notesUnsaved && text == Prefs.getString(Prefs.coachNotes, '')) return;
    final seq = ++_notesSeq;
    Prefs.setStringAcked(Prefs.coachNotes, text).then((ok) {
      if (seq != _notesSeq) return;
      _notesRefused = !ok;
      if (!mounted || _notesUnsaved == !ok) return;
      setState(() => _notesUnsaved = !ok);
    });
  }

  /// The model field is both a filter and a free-text id, and Save prefers
  /// [_model]. Left set, a saved 'gpt-4o' would win over anything typed, so a
  /// retyped id (or a local model typed after pointing the base URL at
  /// Ollama) was dropped while the screen still closed as if it had saved.
  /// Tapping a row after filtering doesn't touch the text, so that pick
  /// survives. Only a real text edit counts — the controller also notifies on
  /// cursor and selection moves.
  void _onSearchChanged() {
    final text = _search.text;
    if (text != _lastSearch) {
      _lastSearch = text;
      _model = '';
      _modelPicked = false;
    }
    if (mounted) setState(() {});
  }

  /// Clears a carried-over key rather than letting Save silently send it to a
  /// DIFFERENT origin than the one it was typed for — switching presets, or
  /// editing the base URL to point somewhere else, must not reuse a cloud key
  /// against a new local/private endpoint (or vice versa) without the user
  /// re-entering it.
  void _onBaseChanged() {
    final origin = coachEndpointOrigin(_base.text);
    final nextDefault = CoachApi.defaultFor(_base.text);
    if (origin != _keyOrigin) {
      _keyOrigin = origin;
      _defaultApi = nextDefault;
      // A row picked from the old list goes with the API it was picked under;
      // a typed or saved id stays, as when the API is changed by hand.
      if (nextDefault != _api) {
        if (_modelPicked) _model = '';
        _modelPicked = false;
      }
      _api = nextDefault;
      // A list fetched from the old endpoint names models the new one may
      // not serve. The selected model itself stays, shown under the Model
      // field, so a same-provider URL edit doesn't force retyping it.
      _models = const [];
      _pendingKeyDelete = true;
      final cfg = context.read<CoachConfig>();
      // A count or error from the old endpoint says nothing about this one.
      _msg = null;
      // Nothing to say when there was never a key.
      if (_key.text.isNotEmpty || cfg.keyUnreadable) {
        _key.clear();
        _msg = 'The API key was cleared because the endpoint changed.';
      }
      // Back on the origin the stored key was saved for: undo the clearing.
      if (!_saving && origin == coachEndpointOrigin(cfg.baseUrl)) {
        _key.text = cfg.apiKey ?? '';
        _pendingKeyDelete = false;
        _msg = null;
      }
    } else if (nextDefault != _defaultApi) {
      // Same origin, but the path crossed a protocol boundary (e.g. Gemini's
      // native `/v1beta` vs OpenAI-compatible `/v1beta/openai`). Keep the API
      // key, and switch the format to match the new path.
      _defaultApi = nextDefault;
      if (nextDefault != _api) {
        if (_modelPicked) _model = '';
        _modelPicked = false;
        _api = nextDefault;
        _models = const [];
        _msg = null;
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshAppleStatus();
  }

  Future<AppleAiStatus> _refreshAppleStatus() async {
    final st = await AppleOnDevice.status();
    if (mounted) setState(() => _appleStatus = st);
    return st;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _openRouter?.cancel();
    if (_signingIn) _chatgptAuth.cancelSignIn();
    _base.dispose();
    _key.dispose();
    _search.dispose();
    _timeout.dispose();
    _notes.dispose();
    super.dispose();
  }

  bool get _isLocal => !_chatgpt && isLocalCoachHost(_base.text.trim());

  Future<void> _fetch() async {
    final chatgpt = _chatgptAuth;
    setState(() {
      _loading = true;
      _msg = null;
    });
    // A reply for an endpoint the user has since edited away from would list
    // models the new one may not serve.
    final asked = _base.text;
    // Switching between ChatGPT and a preset need not change the base URL.
    final askedChatgpt = _chatgpt;
    // The API decides how the list is requested (Messages uses Anthropic's).
    final askedApi = _api;
    bool stale() =>
        _base.text != asked || _chatgpt != askedChatgpt || _api != askedApi;
    try {
      final ids = askedChatgpt
          ? await chatgpt.listModels()
          : await CoachEngine.fetchModels(asked, _key.text, api: askedApi);
      if (!mounted || stale()) return;
      final l = AppLocalizations.of(context);
      setState(() {
        _models = ids;
        _msg = ids.isEmpty
            ? (l?.coachNoModelsListed ??
                'That endpoint listed no models. Type one below instead.')
            : (l?.coachModelsFound(ids.length) ?? '${ids.length} models. Tap one.');
      });
    } catch (e) {
      if (!mounted || stale()) return;
      final l = AppLocalizations.of(context);
      setState(
        () => _msg = e is CoachException || e is ChatGptException
            ? '$e'
            : (l?.coachEndpointUnreachable('$e') ?? 'Could not reach that endpoint: $e'),
      );
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    final chosen = _model.isNotEmpty ? _model : _search.text.trim();
    final l = AppLocalizations.of(context);
    if (chosen.isEmpty) {
      setState(() => _msg = l?.coachPickModelFirst ?? 'Pick or type a model first.');
      return;
    }
    final cfg = context.read<CoachConfig>();
    final nav = Navigator.of(context);
    // A guide on Save finishes once the save went through, not on any leave.
    final guide = context.read<GuideRunner?>()?.activeRun;
    // The field is hidden for a cloud endpoint (it has no effect there — see
    // CoachConfig.requestTimeout), so its stale text must not overwrite the
    // saved local timeout. Garbage or blank input for a local endpoint leaves
    // the existing timeout untouched (CoachConfig also rejects <=0) rather
    // than blocking the rest of the save over one bad field.
    final timeoutSeconds = _isLocal ? int.tryParse(_timeout.text.trim()) : null;
    if (_chatgpt) {
      // Without plan access the coach would be off: keep the saved provider.
      if (!cfg.chatgpt.sharing && !cfg.chatgpt.unreadable) {
        setState(() => _msg = uiText(
            context,
            cfg.chatgpt.signedIn
                ? 'Signed in, but ChatGPT plan usage was not allowed. Continue with ChatGPT again and allow it to use your plan here.'
                : 'Continue with ChatGPT'));
        return;
      }
      // The BYOK fields are left exactly as they were, for switching back.
      await cfg.save(useChatGpt: true, model: chosen);
      guide?.lastActionSucceeded();
      if (mounted) _leave(nav);
      return;
    }
    _saving = true;
    try {
      await cfg.save(
        useChatGpt: false,
        baseUrl: _base.text,
        apiKey: coachApiKeyToSave(
          keyText: _key.text,
          storedKeyReadable: cfg.apiKey != null,
          pendingKeyDelete: _pendingKeyDelete,
        ),
        model: chosen,
        api: _api,
        timeoutSeconds: timeoutSeconds,
      );
    } catch (e) {
      if (mounted) {
        setState(() =>
            _msg = l?.coachKeychainRefused('$e') ?? 'The keychain refused the key: $e');
      }
      return;
    } finally {
      _saving = false;
    }
    _pendingKeyDelete = false;
    // Saved, but a cloud endpoint without a key leaves the coach off: say so
    // here instead of closing as if it worked.
    if (!cfg.configured && !cfg.keyUnreadable) {
      if (mounted) {
        setState(() => _msg = l?.coachAddApiKey ??
            'Add an API key to use this provider.');
      }
      return;
    }
    guide?.lastActionSucceeded();
    if (mounted) _leave(nav);
  }

  void _leave(NavigatorState nav) {
    if (widget.ask case final ask?) {
      nav.pushReplacement(themedRoute(
          (_) => CoachScreen(initialMessage: ask, startNewSession: true),
          name: 'CoachScreen'));
    } else if (nav.canPop()) {
      nav.pop();
    }
  }

  Future<void> _closeBrowser() async {
    try {
      if (await supportsCloseForLaunchMode(LaunchMode.inAppBrowserView)) {
        await closeInAppWebView();
      }
    } catch (_) {}
  }

  /// The redirect lands on a loopback listener inside this app, so the page
  /// opens in an in-app browser (SFSafariViewController / Custom Tab): with
  /// the system browser in front, iOS suspends the app and the listener dies.
  /// Fills the key field with a key the user approves on openrouter.ai, then
  /// lists models; Save stores it like a pasted key.
  Future<void> _signInOpenRouter() async {
    _openRouter?.cancel();
    final auth = _openRouter = LoopbackAuth(host: 'localhost');
    final base = _base.text.trim();
    setState(() => _msg = null);
    try {
      final key = await openRouterSignIn(
          auth, (uri) => launchUrl(uri, mode: LaunchMode.inAppBrowserView));
      // A newer attempt owns the browser now: leave it alone.
      if (!identical(_openRouter, auth)) return;
      await _closeBrowser();
      // The key belongs to OpenRouter: drop it if the provider was changed
      // while the browser was open.
      if (!mounted || !identical(_openRouter, auth) || _base.text.trim() != base) return;
      setState(() => _key.text = key);
      await _fetch();
    } catch (e) {
      if (!identical(_openRouter, auth)) return;
      await _closeBrowser();
      if (mounted && identical(_openRouter, auth)) setState(() => _msg = '$e');
    } finally {
      if (identical(_openRouter, auth)) _openRouter = null;
    }
  }

  Future<void> _signInChatGpt() async {
    final chatgpt = _chatgptAuth;
    if (!await confirmChatGptTerms(context) || !mounted) return;
    setState(() {
      _signingIn = true;
      _msg = null;
    });
    try {
      await chatgpt.signIn(
        (uri) => launchUrl(uri, mode: LaunchMode.inAppBrowserView),
      );
      await _closeBrowser();
      if (!mounted) return;
      setState(() {
        _chatgpt = true;
        _models = const [];
        _model = '';
        _modelPicked = false;
        if (!chatgpt.sharing) {
          _msg = uiText(context,
              'Signed in, but ChatGPT plan usage was not allowed. Continue with ChatGPT again and allow it to use your plan here.');
        }
      });
      if (!chatgpt.sharing) return;
      if (await chatgpt.takeWelcome() && mounted) await _welcome();
      if (mounted) await _fetch();
    } catch (e) {
      await _closeBrowser();
      if (mounted) {
        setState(() => _msg = e is ChatGptException ? e.message : 'ChatGPT sign-in failed: $e');
      }
    } finally {
      if (mounted) setState(() => _signingIn = false);
    }
  }

  /// Leaves the coach set to ChatGPT, now not configured, rather than
  /// quietly falling back to an API key the user may be billed for.
  Future<void> _signOutChatGpt() async {
    final revoked = await _chatgptAuth.signOut();
    if (!mounted) return;
    setState(() {
      _models = const [];
      _msg = revoked
          ? uiText(context, 'Signed out of ChatGPT.')
          : uiText(context,
              'Signed out here, but ChatGPT did not confirm it. You can also disconnect OpenStrap in ChatGPT settings.');
    });
  }

  Future<void> _welcome() => showModalBottomSheet<void>(
        context: context,
        sheetAnimationStyle: sheetMotion(context),
        backgroundColor: P.of(context).card,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
        ),
        builder: (s) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(S.x5),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(uiText(s, 'You’re using your ChatGPT plan'),
                    style: F.head.copyWith(color: P.of(s).ink)),
                const SizedBox(height: S.x2),
                Text(
                  uiText(s,
                      'Eligible usage in this app uses your ChatGPT plan. Manage usage in your ChatGPT settings.'),
                  style: F.cap.copyWith(color: P.of(s).ink2, height: 1.5),
                ),
                const SizedBox(height: S.x5),
                BigButton(
                  uiText(s, 'Got it'),
                  color: kCoachAccent,
                  onTap: () => Navigator.of(s).pop(),
                ),
              ],
            ),
          ),
        ),
      );

  Widget _presetTile(BuildContext c, P p, _Preset preset) {
    final selected = !_chatgpt && _base.text.trim() == preset.baseUrl;
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x2),
      child: Semantics(selected: selected, child: Surface(
        elevation: 0,
        color: selected
            ? p.wash(
                preset.local ? C.green : kCoachAccent,
              )
            : p.card2,
        onTap: () => setState(() {
          // BEFORE assigning _base.text: that assignment
          // fires _onBaseChanged synchronously, which
          // may set _msg to explain a cleared key —
          // clearing _msg after it runs would silently
          // discard that explanation.
          _msg = null;
          // A sign-in still out would otherwise land later and switch the
          // coach back to ChatGPT over this choice.
          if (_signingIn) _chatgptAuth.cancelSignIn();
          _chatgpt = false;
          _base.text = preset.baseUrl;
          _api = CoachApi.defaultFor(preset.baseUrl);
          _models = const [];
          _model = '';
          _modelPicked = false;
        }),
        child: Row(
          children: [
            Icon(
              preset.local
                  ? LucideIcons.house
                  : LucideIcons.cloud,
              size: 17,
              color: p.on(
                preset.local ? C.green : kCoachAccent,
              ),
            ),
            const SizedBox(width: S.x3),
            Expanded(
              child: Column(
                crossAxisAlignment:
                    CrossAxisAlignment.start,
                children: [
                  Text(
                    preset.label,
                    style: F.body.copyWith(
                      color: p.ink,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    preset.sub,
                    style: F.cap.copyWith(color: p.ink3),
                  ),
                ],
              ),
            ),
            if (selected)
              Icon(
                LucideIcons.circleCheck,
                size: 16,
                color: p.on(preset.local ? C.green : kCoachAccent),
              ),
          ],
        ),
      )),
    );
  }

  Widget _chatGptCard(BuildContext c, P p) {
    final chatgpt = c.watch<CoachConfig>().chatgpt;
    final session = chatgpt.session;
    final sub = session == null
        ? uiText(c, 'Use your ChatGPT plan')
        : chatgpt.sharing
            ? '${uiText(c, 'Using your ChatGPT plan')} · ${session.email}'
            : '${uiText(c, 'Plan usage not allowed')} · ${session.email}';
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x2),
      child: Semantics(selected: _chatgpt, child: Surface(
        elevation: 0,
        color: _chatgpt ? p.wash(kCoachAccent) : p.card2,
        onTap: _signingIn
            ? null
            : () {
                // Selected before a sign-in starts too, so its fields (and the
                // "Cancel sign-in" button) show while the browser is up.
                setState(() {
                  _msg = null;
                  _chatgpt = true;
                  _models = const [];
                  _model = '';
                  _modelPicked = false;
                });
                if (!chatgpt.sharing) _signInChatGpt();
              },
        child: Row(
          children: [
            Icon(LucideIcons.sparkles, size: 17, color: p.on(kCoachAccent)),
            const SizedBox(width: S.x3),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('ChatGPT',
                      style: F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600)),
                  Text(sub, style: F.cap.copyWith(color: p.ink3)),
                ],
              ),
            ),
            if (_chatgpt)
              Icon(LucideIcons.circleCheck, size: 16, color: p.on(kCoachAccent)),
          ],
        ),
      )),
    );
  }

  List<Widget> _chatGptFields(BuildContext c, P p) {
    final chatgpt = c.watch<CoachConfig>().chatgpt;
    return [
      const SizedBox(height: S.x2),
      Text(
        uiText(c,
            'Complete eligible AI requests in this app with usage included in your ChatGPT plan or credits balance. OpenStrap never charges for this.'),
        style: F.cap.copyWith(color: p.ink3, height: 1.5),
      ),
      const SizedBox(height: S.x4),
      if (!chatgpt.sharing)
        BigButton(
          key: CoachSetup.chatgptSignInKey,
          _signingIn
              ? uiText(c, 'Cancel sign-in')
              : uiText(c, 'Continue with ChatGPT'),
          icon: _signingIn ? LucideIcons.x : LucideIcons.logIn,
          color: kCoachAccent,
          soft: _signingIn,
          onTap: _signingIn ? _chatgptAuth.cancelSignIn : _signInChatGpt,
        ),
      if (chatgpt.signedIn) ...[
        if (!chatgpt.sharing) const SizedBox(height: S.x3),
        BigButton(
          uiText(c, 'Manage usage'),
          icon: LucideIcons.externalLink,
          color: kCoachAccent,
          soft: true,
          onTap: () => launchUrl(Uri.parse(kChatGptUsageUrl),
              mode: LaunchMode.externalApplication),
        ),
        const SizedBox(height: S.x3),
        BigButton(
          uiText(c, 'Sign out of ChatGPT'),
          icon: LucideIcons.logOut,
          soft: true,
          onTap: _signOutChatGpt,
        ),
      ],
      const SizedBox(height: S.x3),
      Text(
        uiText(c,
            'Your questions and the rows the coach reads are sent to OpenAI under your ChatGPT account, where your ChatGPT data controls, including model training, may apply. Check them in ChatGPT settings.'),
        style: F.cap.copyWith(color: p.ink3, height: 1.5),
      ),
    ];
  }

  /// Apple's on-device model: one switch, and what state the model is in.
  Widget _appleCard(BuildContext c, P p) {
    final st = _appleStatus;
    final ready = st == AppleAiStatus.available;
    return Surface(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        MergeSemantics(child: Row(children: [
          Container(
            width: 36,
            height: 36,
            alignment: Alignment.center,
            decoration:
                BoxDecoration(color: p.wash(C.indigo), borderRadius: R.rSm),
            child: Icon(LucideIcons.sparkles, size: 18, color: p.on(C.indigo)),
          ),
          const SizedBox(width: S.x3),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(uiText(c, 'Apple Intelligence on this iPhone'),
                  style: F.head.copyWith(color: p.ink)),
              Text(uiText(c, 'Needs iOS 26 and Apple Intelligence turned on. No key needed.'),
                  style: F.cap.copyWith(color: p.ink2)),
            ]),
          ),
          Switch.adaptive(
            value: _apple,
            // Off until the first availability check is in: nothing is saved
            // on a guess.
            onChanged: st == null
                ? null
                : (on) async {
                    final cfg = context.read<CoachConfig>();
                    if (on) {
                      // Checked again, not the cached status: the user may
                      // have just turned Apple Intelligence on in Settings.
                      final fresh = await _refreshAppleStatus();
                      if (!mounted) return;
                      if (fresh != AppleAiStatus.available) {
                        setState(() => _appleMsg = fresh.message);
                        return;
                      }
                    }
                    try {
                      await cfg.save(useApple: on);
                    } catch (_) {
                      if (mounted) {
                        setState(() => _appleMsg =
                            AppLocalizations.of(context)
                                    ?.logWorkoutCouldNotSave ??
                                'Could not save that — try again.');
                      }
                      return;
                    }
                    if (mounted) {
                      setState(() {
                        _apple = on;
                        _appleMsg = null;
                        _msg = null;
                        if (!on) {
                          // Back to the saved route and model.
                          _chatgpt = cfg.savedUsesChatGpt;
                          _api = _chatgpt ? CoachApi.responses : cfg.api;
                          _model = cfg.savedModel;
                          _modelPicked = false;
                          // A list fetched under the API that was just left
                          // does not describe the saved one.
                          _models = const [];
                        }
                      });
                    }
                  },
          ),
        ])),
        const SizedBox(height: S.x3),
        Text(
            st == null
                ? uiText(c, 'Checking Apple Intelligence…')
                : uiText(c, st.message),
            style: F.cap.copyWith(color: ready ? p.on(C.green) : p.ink3)),
        if (_apple) ...[
          const SizedBox(height: S.x2),
          Text(
              uiText(c,
                  'The coach, briefings and journal now use Apple’s small on-device model. It answers from your last two weeks and can’t log things for you; switch it off to use a bigger model instead.'),
              style: F.cap.copyWith(color: p.ink3)),
        ],
        if (_appleMsg != null) ...[
          const SizedBox(height: S.x2),
          Text(uiText(c, _appleMsg!), style: F.cap.copyWith(color: p.on(C.red))),
        ],
      ]),
    );
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final q = _search.text.trim().toLowerCase();
    final shown = q.isEmpty
        ? _models
        : [
            for (final m in _models)
              if (m.toLowerCase().contains(q)) m,
          ];
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              child: NavBar(l?.coachSetupNavTitle ?? 'AI settings',
                  sub: l?.coachSetupNavSub ?? 'Bring your own model'),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: pad,
                // Keep the picker/form boundary laid out across fast scrolls.
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Apple's on-device model exists only on iPhone (iOS 26+).
                    if (defaultTargetPlatform == TargetPlatform.iOS) ...[
                      _appleCard(c, p),
                      const SizedBox(height: S.x4),
                    ],
                    if (!_apple) Section(
                      l?.coachWhereModelRuns ?? 'Where the model runs',
                      Column(
                        children: [
                          // After the local presets: they are the only option
                          // where the data never leaves the user's control.
                          for (final preset in _presets(c).where((x) => x.local))
                            _presetTile(c, p, preset),
                          _chatGptCard(c, p),
                          for (final preset in _presets(c).where((x) => !x.local))
                            _presetTile(c, p, preset),
                        ],
                      ),
                    ),
                    const SizedBox(key: CoachSetup.providerDetailsDivider),
                    if (_apple)
                      const SizedBox.shrink()
                    else if (_chatgpt)
                      ..._chatGptFields(c, p)
                    else ...[
                      const SizedBox(height: S.x2),
                      OsTextField(
                        fieldKey: CoachSetup.baseUrlKey,
                        controller: _base,
                        label: l?.coachBaseUrlLabel ?? 'Base URL',
                        hint: 'http://localhost:11434/v1',
                      ),
                      const SizedBox(height: S.x4),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(l?.coachApiFormatLabel ?? 'API',
                              style: F.over.copyWith(color: p.ink3)),
                          const SizedBox(height: S.x2),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: S.x3),
                            decoration: BoxDecoration(
                              color: p.card,
                              borderRadius: R.rMd,
                              border: Border.all(color: p.line),
                            ),
                            child: Semantics(
                              label: l?.coachApiFormatLabel ?? 'API',
                              child: DropdownButtonHideUnderline(
                                child: DropdownButton<CoachApi>(
                                  value: _api,
                                  isExpanded: true,
                                  dropdownColor: p.card,
                                  style: F.body.copyWith(color: p.ink),
                                  items: const [
                                    DropdownMenuItem(
                                      value: CoachApi.responses,
                                      child: Text('Responses'),
                                    ),
                                    DropdownMenuItem(
                                      value: CoachApi.chatCompletions,
                                      child: Text('Chat Completions'),
                                    ),
                                    DropdownMenuItem(
                                      value: CoachApi.messages,
                                      child: Text('Messages (Anthropic)'),
                                    ),
                                    DropdownMenuItem(
                                      value: CoachApi.gemini,
                                      child: Text('Gemini (Google AI)'),
                                    ),
                                  ],
                                  onChanged: (api) {
                                    if (api == null || api == _api) return;
                                    // The API decides how models are listed
                                    // (Messages uses Anthropic's auth), so a
                                    // list fetched under the old one may not
                                    // be servable. The typed model stays.
                                    setState(() {
                                      _api = api;
                                      // A row picked from that list goes with
                                      // it; a typed or saved id stays.
                                      if (_modelPicked) _model = '';
                                      _modelPicked = false;
                                      _models = const [];
                                      _msg = null;
                                    });
                                  },
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: S.x2),
                          Text(
                            l?.coachApiFormatHelp ??
                                'Choose the API your endpoint supports. Responses '
                                    'supports OpenAI reasoning with tools.',
                            style: F.cap.copyWith(color: p.ink3, height: 1.5),
                          ),
                        ],
                      ),
                      const SizedBox(height: S.x4),
                      OsTextField(
                        fieldKey: CoachSetup.apiKeyKey,
                        controller: _key,
                        label: _isLocal
                            ? (l?.coachApiKeyLocalLabel ?? 'API key (not needed locally)')
                            : (l?.coachApiKeyLabel ?? 'API key'),
                        hint: _api == CoachApi.gemini ? 'AIza…' : 'sk-…',
                      ),
                      if (coachEndpointOrigin(_base.text.trim()) == 'https://openrouter.ai') ...[
                        const SizedBox(height: S.x3),
                        BigButton(
                          uiText(c, 'Sign in with OpenRouter'),
                          icon: LucideIcons.logIn,
                          color: kCoachAccent,
                          soft: true,
                          onTap: _loading ? null : _signInOpenRouter,
                        ),
                      ],
                      const SizedBox(height: S.x3),
                      // The one sentence that decides whether a cloud key is a
                      // reasonable choice. It is here, next to the field, and not
                      // in a settings page nobody opens. Private hosts only: a
                      // shared-network address may be used without a key even if another device owns it.
                      Text(
                        isPrivateCoachHost(_base.text.trim())
                            ? (l?.coachLocalDataNote ??
                                'Your questions and the rows the coach reads stay on '
                                    'your own machine, unless Ollama or LM Studio is '
                                    'running a cloud model there.')
                            : (l?.coachCloudSentNote ??
                                'Your questions, your notes and the rows the coach '
                                    'reads are sent to this endpoint.'),
                        style: F.cap.copyWith(color: p.ink3, height: 1.5),
                      ),
                      // The guide's local-address step points here: the computer
                      // must take requests from the Wi-Fi before any address works.
                      if (_isLocal) ...[
                        const SizedBox(height: S.x2),
                        Text(
                          key: CoachSetup.localServeNoteKey,
                          l?.coachLocalServeSteps ??
                              'Out of the box, Ollama and LM Studio only answer the '
                                  'computer they run on. To reach them from this phone, '
                                  'on a network you trust: in LM Studio, start the server '
                                  'and turn on "Serve on Local Network"; for Ollama, set '
                                  'OLLAMA_HOST=0.0.0.0 and restart it. Then replace '
                                  '"localhost" above with that computer’s address on '
                                  'your Wi-Fi, for example 192.168.1.20.',
                          style: F.cap.copyWith(color: p.ink3, height: 1.5),
                        ),
                      ],
                    ],
                    // Apple on-device needs no endpoint, model list or Save.
                    if (!_apple) ...[
                    const SizedBox(height: S.x4),
                    BigButton(
                      _loading ? (l?.coachAsking ?? 'Asking…') : (l?.coachListModels ?? 'List models'),
                      icon: LucideIcons.refreshCw,
                      color: kCoachAccent,
                      soft: true,
                      onTap: _loading ||
                              (_chatgpt &&
                                  !context.watch<CoachConfig>().chatgpt.sharing)
                          ? null
                          : _fetch,
                    ),
                    if (_msg != null) ...[
                      const SizedBox(height: S.x3),
                      Text(coachPresentationText(l, _msg!), style: F.cap.copyWith(color: p.ink3)),
                    ],
                    const SizedBox(height: S.x4),
                    OsTextField(
                      fieldKey: CoachSetup.modelKey,
                      controller: _search,
                      label: l?.coachModelLabel ?? 'Model',
                      hint: l?.coachModelHint ?? 'search, or type an id',
                    ),
                    if (_model.isNotEmpty) ...[
                      const SizedBox(height: S.x2),
                      Text(
                        l?.coachModelSelected(_model) ?? 'Saving model: $_model',
                        style: F.cap.copyWith(color: p.ink3),
                      ),
                    ],
                    const SizedBox(height: S.x1),
                    Builder(
                      builder: (_) => Padding(
                        // Only while it lists something: an empty list is no place to tap.
                        key: shown.isEmpty ? null : CoachSetup.modelListKey,
                        padding: const EdgeInsets.only(top: S.x2),
                        child: Column(
                          children: [
                            for (final m in shown.take(8)) // keeps Save in reach; search narrows
                              Semantics(selected: m == _model, child: Pressable(
                                onTap: () => setState(() {
                                  _model = m;
                                  _modelPicked = true;
                                }),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: S.x3,
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        m == _model
                                            ? LucideIcons.circleCheck
                                            : LucideIcons.circle,
                                        size: 16,
                                        color: m == _model
                                            ? p.on(kCoachAccent)
                                            : p.ink3,
                                      ),
                                      const SizedBox(width: S.x3),
                                      Expanded(
                                        child: Text(
                                          m,
                                          style: F.cap.copyWith(color: p.ink),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              )),
                          ],
                        ),
                      ),
                    ),
                    if (_isLocal) ...[
                      const SizedBox(height: S.x4),
                      OsTextField(
                        controller: _timeout,
                        label: uiText(c, 'Request timeout (seconds)'),
                        hint: '300',
                        keyboard: TextInputType.number,
                      ),
                      const SizedBox(height: S.x3),
                      Text(
                        uiText(
                          c,
                          'A local model can take a while to load before its first reply. Default is 5 minutes (300s). Cloud providers always use 2 minutes.',
                        ),
                        style: F.cap.copyWith(color: p.ink3, height: 1.5),
                      ),
                    ],
                    const SizedBox(height: S.x4),
                    BigButton(
                      l?.actionSave ?? 'Save',
                      icon: LucideIcons.check,
                      color: kCoachAccent,
                      onTap: _save,
                    ),
                    ], // end of the bring-your-own-model fields
                    // Once a provider is saved there is a chat for the note to
                    // go into. Apple's on-device route has its own short rules
                    // and a small window that the data snapshot already fills,
                    // so the note is not sent there and is not offered.
                    if (!_apple && context.watch<CoachConfig>().configured)
                      Section(
                        l?.coachNotesTitle ?? 'About you',
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            OsTextField(
                              fieldKey: CoachSetup.notesKey,
                              controller: _notes,
                              label: l?.coachNotesLabel ?? 'Notes for the coach',
                              hint: l?.coachNotesHint ??
                                  'e.g. Training for a half marathon in April. Keep answers short.',
                              lines: 5,
                              maxLength: kCoachNotesMaxChars,
                            ),
                            const SizedBox(height: S.x2),
                            Text(
                              l?.coachNotesHelp ??
                                  'Sent with every question in the coach chat, to the same model as your data. The coach’s own rules still come first. Saved as you type.',
                              style: F.cap.copyWith(color: p.ink3, height: 1.5),
                            ),
                            if (_notesUnsaved) ...[
                              const SizedBox(height: S.x3),
                              StatusCard(
                                l?.aiBriefingFailedTitle ?? 'That did not go through',
                                l?.coachNotesSaveFailed ??
                                    'The note wasn’t saved. Edit it to try again.',
                                icon: LucideIcons.triangleAlert,
                              ),
                            ],
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Shown before every ChatGPT sign-in. Signing in puts the coach's requests
/// under the user's own OpenAI account, so OpenAI's terms and usage policies
/// apply to them; the sign-in only starts after an explicit Continue.
/// Returns false when the sheet is cancelled or dismissed.
Future<bool> confirmChatGptTerms(BuildContext context) async {
  final ok = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    sheetAnimationStyle: sheetMotion(context),
    backgroundColor: P.of(context).card,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
    ),
    builder: (s) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(S.x5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(uiText(s, 'Before you sign in'),
                style: F.head.copyWith(color: P.of(s).ink)),
            const SizedBox(height: S.x2),
            Text(
              uiText(s,
                  'Signing in uses your own ChatGPT account and plan. Your use of it here is covered by OpenAI’s Terms of Use and Usage Policies, so please read them before you continue.'),
              style: F.cap.copyWith(color: P.of(s).ink2, height: 1.5),
            ),
            const SizedBox(height: S.x4),
            BigButton(
              uiText(s, 'OpenAI Terms of Use'),
              icon: LucideIcons.externalLink,
              color: kCoachAccent,
              soft: true,
              onTap: () => launchUrl(Uri.parse(kOpenAiTermsUrl),
                  mode: LaunchMode.externalApplication),
            ),
            const SizedBox(height: S.x3),
            BigButton(
              uiText(s, 'OpenAI Usage Policies'),
              icon: LucideIcons.externalLink,
              color: kCoachAccent,
              soft: true,
              onTap: () => launchUrl(Uri.parse(kOpenAiUsagePoliciesUrl),
                  mode: LaunchMode.externalApplication),
            ),
            const SizedBox(height: S.x5),
            BigButton(
              uiText(s, 'I’ve read them, continue'),
              color: kCoachAccent,
              onTap: () => Navigator.of(s).pop(true),
            ),
            const SizedBox(height: S.x3),
            BigButton(
              uiText(s, 'Cancel'),
              soft: true,
              onTap: () => Navigator.of(s).pop(false),
            ),
          ],
        ),
      ),
    ),
  );
  return ok ?? false;
}
