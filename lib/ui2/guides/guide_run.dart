// GUIDE RUN (live mode): the in-memory state machine of one guide being walked
// on the user's REAL screens. No widgets, no navigation, no storage.
//
//   AtStep(i)  --the next step's anchor resolves-->  AtStep(i+1)
//   AtStep(i)  --no anchor resolves-->               OffPath(last = i)
//   OffPath    --an anchor resolves again-->         AtStep(j)
//   AtStep(last) --the user taps the target-->       Finished
//   any        --exit()-->                           exited (terminal)
//
// CLAIM(run-memory-only): a run keeps its state in this object and writes
// nothing, anywhere (no database, no preferences, no files)
// [live_guide_run_test 'a run writes nothing'].
// CLAIM(run-match-furthest): after a frame the step shown is the HIGHEST index
// whose progress requirement is met and anchor resolves on the current page (steps can share a screen;
// the later anchor only appears once the user has done step 1)
// [live_guide_run_test 'matchStep takes the furthest step'].
//
// Mating parts: [GuideRunner] (guide_runner.dart) owns the run and the
// navigation around it; [LiveGuideOverlay] (live_guide_overlay.dart) feeds it
// the top page after every frame and draws its state.

import 'package:flutter/foundation.dart' show ChangeNotifier, visibleForTesting;
import 'package:flutter/widgets.dart' show Axis, Element, IndexedStack, Scrollable, ScrollPosition;

import '../../l10n/app_localizations.dart';
import '../app_shell.dart' show AppShell;
import 'tree_geometry.dart';
import 'guide.dart';
import 'guide_navigation.dart';
import 'guide_target.dart';

sealed class GuideRunState {
  const GuideRunState();
}

/// The user is on the screen of step [index] (0-based).
final class GuideAtStep extends GuideRunState {
  final int index;
  const GuideAtStep(this.index);
}

/// The top page matches no step. [lastIndex] is the last step that did match
/// (what "Back to the guide" returns to); null when none ever has.
final class GuideOffPath extends GuideRunState {
  final int? lastIndex;
  const GuideOffPath(this.lastIndex);
}

/// The last step's target was tapped; the Done card shows.
final class GuideFinished extends GuideRunState {
  const GuideFinished();
}

class GuideRun extends ChangeNotifier {
  final Guide guide;

  /// The variant picked for the user's band; its steps are the run's steps.
  final GuideVariant variant;

  GuideRun({required this.guide, required this.variant});

  /// Starts at step 0 ([GuideAtStep]) until the first frame says otherwise.
  GuideRunState _state = const GuideAtStep(0);
  int? _lastIndex;
  final _tappedSteps = <int>{};
  bool _lastActionDone = false;
  // Where the last [observe] found the user (null: a page with no node), for a
  // success that lands later. [_observed] is false until the first page.
  GuideNode? _location;
  bool _observed = false;
  final _matchedPages = <Element, int>{};
  @visibleForTesting
  int get rememberedPageCount => _matchedPages.length;

  bool _exited = false;
  GuideRunState get state => _state;

  /// True after [exit]; an exited run ignores every later call.
  bool get isExited => _exited;

  /// The step shown now, or null when off the path / finished / exited.
  GuideStep? get currentStep => !_exited && _state is GuideAtStep
      ? variant.steps[(_state as GuideAtStep).index] : null;

  /// On either side of a divider, scrolling itself chooses the active step.
  bool get followsViewport {
    if (_state case GuideAtStep(:final index)) {
      final steps = variant.steps;
      return steps[index].enterBelow != null ||
          (index + 1 < steps.length && steps[index + 1].enterBelow != null);
    }
    return false;
  }

  /// The index of the HIGHEST step of [variant] whose anchor resolves
  /// ([TargetFound]) under [root] and whose tap requirement is met; null when none does.
  /// ↳ CLAIM(run-match-furthest)
  static int? matchStep(GuideVariant variant, Element root, AppLocalizations l, {Set<int> tappedSteps = const {}}) {
    // Shell labels name destinations even when those tabs are not selected.
    // Match the visible content, so a Sleep title cannot match the tab button
    // on every other screen (or become ambiguous with that button).
    final content = _contentOf(root);
    return [for (var i = 0; i < variant.steps.length; i++)
      if (_eligible(variant, i, tappedSteps, content, l) &&
          _anchorMatches(variant.steps[i].anchor.resolve(content, l))) i].lastOrNull;
  }

  /// Step [i] applies on this page ([GuideStep.onlyWhen] / [GuideStep.unlessShown]).
  static bool _applies(GuideStep step, Element content, AppLocalizations l) =>
      (step.onlyWhen == null || _anchorMatches(step.onlyWhen!.resolve(content, l))) &&
      (step.unlessShown == null || !_anchorMatches(step.unlessShown!.resolve(content, l)));

  /// Step [i]'s tap requirement is met: the step before it was tapped, or it is
  /// a branch that does not apply here and ITS requirement is met.
  static bool _ready(GuideVariant variant, int i, Set<int> tapped, Element content, AppLocalizations l) {
    if (!variant.steps[i].requiresPreviousTap) return true;
    final prev = i - 1;
    if (prev < 0) return false;
    final before = variant.steps[prev];
    final applies = !before.isBranch || _applies(before, content, l);
    // A tap on a branch that no longer applies (OpenRouter's sign-in, then
    // the provider switched to OpenAI) is stale: it must not stand in for the
    // branch now on screen, so look past it like any branch not shown.
    // The tap counts only while its own chain still holds: OpenRouter's taps
    // down to Model must not carry Save past OpenAI's untapped key step.
    // A [GuideStep.doneWhenGone] step still on the page is not done, tapped
    // or not: ChatGPT's sign-in can be cancelled or refuse plan usage.
    if (applies) {
      return !before.doneWhenGone && tapped.contains(prev) && _ready(variant, prev, tapped, content, l);
    }
    return _ready(variant, prev, tapped, content, l);
  }

  static bool _eligible(GuideVariant variant, int i, Set<int> tapped, Element content, AppLocalizations l) =>
      _applies(variant.steps[i], content, l) && _ready(variant, i, tapped, content, l);

  static bool _anchorMatches(TargetResolution resolution) =>
      resolution is TargetFound || resolution is TargetBehindAccordion;

  /// The app shell's tab stack under [root] (what the user is looking at), else [root].
  static Element _contentOf(Element root) {
    Element content = root;
    for (final e in onstageElements(root)) {
      if (e.widget is AppShell) {
        for (final child in onstageElements(e)) {
          if (child.widget is IndexedStack) content = child;
        }
      }
    }
    return content;
  }

  /// What a page is remembered by. The app shell is ONE page for every tab, so a tab
  /// is remembered by its own element: another tab that happens to print the same
  /// words as the target (Today has an "Alarm" tile) must not revive a step that
  /// was matched on the Sleep tab.
  static Element _memoryKey(Element root) {
    final content = _contentOf(root);
    if (identical(content, root)) return root;
    // Pre-order: the IndexedStack, its raw stack, then the one current tab.
    return onstageElements(content).skip(2).firstOrNull ?? root;
  }

  ScrollPosition? _dividerScroll;
  double? _heldAtPixels;

  int? _stepAtDivider(List<int> exact, Element root, AppLocalizations l) {
    for (final index in exact) {
      final divider = variant.steps[index].enterBelow;
      if (divider == null || !exact.contains(index - 1)) continue;
      final box = laidOutBox(root);
      if (box == null) return null;
      final location = divider.resolve(root, l);
      if (location is! TargetFound) return index - 1;

      final element = location.element;
      final scroll = element == null ? null : Scrollable.maybeOf(element, axis: Axis.vertical)?.position;
      if (!identical(scroll, _dividerScroll)) {
        _dividerScroll = scroll;
        _heldAtPixels = null;
      }
      if (location.rect.top <= box.size.height / 2) {
        _heldAtPixels = null;
        return index;
      }
      // A tap advances immediately. An upward scroll can still undo it
      // before the divider reaches the middle of the screen.
      final pixels = scroll?.pixels;
      if (_heldAtPixels case final previous? when pixels != null && pixels >= previous) {
        _heldAtPixels = pixels;
        return index;
      }
      _heldAtPixels = null;
      return index - 1;
    }
    return null;
  }

  /// Called after every frame with the top PAGE's element, or null while a
  /// dialog / sheet / picker is on top (the run holds its state then: the
  /// user is acting on the step, not leaving it). Notifies only on change.
  void observe(Element? topPage, AppLocalizations l) {
    _matchedPages.removeWhere((page, _) => !page.mounted);
    if (_exited || _state is GuideFinished || topPage == null) return;
    final location = GuideNavigation.location(topPage);
    _location = location;
    _observed = true;
    final lastIndex = variant.steps.length - 1;
    final lastStep = variant.steps[lastIndex];
    if (lastStep.finishOnLeave &&
        _lastActionDone &&
        _tappedSteps.contains(lastIndex) &&
        location != lastStep.node) {
      _finish();
      return;
    }
    int? index;
    if (variant.steps.every((s) => s.node != null)) {
      final content = _contentOf(topPage);
      final exact = [
        for (var i = 0; i < variant.steps.length; i++)
          if (variant.steps[i].node == location && _eligible(variant, i, _tappedSteps, content, l)) i,
      ];
      if (exact.isNotEmpty) {
        final anchored = exact.where(
          (i) => _anchorMatches(variant.steps[i].anchor.resolve(content, l)),
        );
        index =
            _stepAtDivider(exact, _contentOf(topPage), l) ??
            anchored.lastOrNull ??
            (exact.contains(_lastIndex) ? _lastIndex : exact.first);
      } else {
        final pending = _lastIndex ?? 0;
        final node = variant.steps[pending].node!;
        if (location != null && GuideNavigation.onPath(location, node)) {
          index = pending;
        }
      }
    } else {
      index = matchStep(variant, topPage, l, tappedSteps: _tappedSteps);
    }
    // Returning to an earlier branch cannot rewind the pending action. An
    // ancestor is still on the way to it; a sibling requires a route back. A
    // pending step with no node of its own has no path to be on, so it counts
    // as off it (a variant may mix node-backed and node-less steps).
    bool rewindRejected(int candidate) {
      final last = _lastIndex;
      if (last == null || candidate >= last) return false;
      final to = variant.steps[candidate].node;
      final from = variant.steps[last].node;
      if (to == null || to == from) return false;
      return from == null || location == null || !GuideNavigation.onPath(location, from);
    }
    if (index != null && rewindRejected(index)) index = null;
    // A reveal may dispose the anchor in a lazy list. Only restore a step
    // whose anchor was already observed on THIS page, with its action still
    // found. This also works when Back returns from a later step's route.
    final key = _memoryKey(topPage);
    final remembered = _matchedPages[key];
    if (index == null && remembered != null && !rewindRejected(remembered) &&
        _anchorMatches(variant.steps[remembered].target.resolve(topPage, l))) {
      index = remembered;
    }
    if (index != null) {
      _lastIndex = index;
      _matchedPages[key] = index;
      if (variant.steps[index].enterBelow == null) _heldAtPixels = null;
      if (_state case GuideAtStep(index: final old) when old == index) return;
      _state = GuideAtStep(index);
    } else {
      if (_state is GuideOffPath) return;
      _heldAtPixels = null;
      _dividerScroll = null;
      _state = GuideOffPath(_lastIndex);
    }
    notifyListeners();
  }

  /// The user tapped the highlighted target. On the last step: [GuideFinished],
  /// unless it is [GuideStep.finishOnLeave] ([observe] finishes it then).
  /// On any other step: no change (the next frame decides).
  void targetTapped() {
    if (_exited) return;
    if (_state case GuideAtStep(:final index)) {
      _tappedSteps.add(index);
      final next = index + 1;
      if (next < variant.steps.length && variant.steps[next].enterBelow != null) {
        _lastIndex = next;
        _heldAtPixels = _dividerScroll?.pixels;
        _state = GuideAtStep(next);
        notifyListeners();
        return;
      }
    }
    if (_state case GuideAtStep(:final index)
        when index == variant.steps.length - 1 && !variant.steps[index].finishOnLeave) {
      _finish();
    }
  }

  /// The screen of a [GuideStep.finishOnLeave] last step reports that its
  /// action went through (the coach form saved). Only then does leaving the
  /// screen finish the guide: Back after a refused save does not. Keyed on the
  /// last step's tap, not on the run's state: a save that lands after Back
  /// already moved the run off that step still counts, and finishes the guide
  /// at once (no later frame need re-observe an unchanged screen).
  void lastActionSucceeded() {
    final last = variant.steps.length - 1;
    if (_exited || _state is GuideFinished || !_tappedSteps.contains(last)) return;
    _lastActionDone = true;
    if (_observed && _location != variant.steps[last].node) _finish();
  }

  void _finish() {
    _matchedPages.clear();
    _dividerScroll = null;
    _heldAtPixels = null;
    _state = const GuideFinished();
    notifyListeners();
  }

  /// Ends the run for good.
  void exit() {
    if (_exited) return;
    _exited = true;
    _dividerScroll = null;
    _heldAtPixels = null;
    _matchedPages.clear();
    notifyListeners();
  }
}
