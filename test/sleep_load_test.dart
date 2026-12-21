import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/ui2/screens/rough_night.dart';
import 'package:openstrap_edge/ui2/screens/sleep_load.dart';
import 'package:openstrap_edge/ui2/skeleton/shown.dart';

import 'support/loading_tabs_repo.dart';

SleepLoad _model(
  LoadingTabsRepo repo, {
  String? day,
  Future<RoughNight?> Function(LocalRepository, String)? observation,
}) => SleepLoad(
  repo: () => repo,
  app: () => null,
  settings: () => const [],
  observation: observation ?? (r, d) async => null,
  day: day,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // why: CodeRabbit on #1213 and #1214: the empty night is ready once the
  // permission check is done; the unrelated observation read must not hold
  // it back.
  // catches: storing the empty night without telling the screen.
  test('an empty night is published before the observation read', () async {
    final repo = LoadingTabsRepo()..empty = true;
    final gate = Completer<RoughNight?>();
    final model = _model(repo, observation: (r, d) => gate.future);
    addTearDown(model.dispose);
    var shownNight = false;
    model.addListener(() =>
        shownNight = model.section(SleepSection.night) is SectionValue);
    final read = model.refresh(LoadCause.initial);
    await pumpEventQueue();
    expect(model.loading, isTrue, reason: 'the observation read is held');
    expect(shownNight, isTrue);
    gate.complete(null);
    await read;
  });

  // why: CodeRabbit on #1211: a dismissal during a refresh must not be
  // undone by the read that was already in flight.
  // catches: publishing the rough night after it was dismissed.
  test('a night dismissed while its read is pending stays dismissed', () async {
    final repo = LoadingTabsRepo()..empty = true;
    final gate = Completer<RoughNight?>();
    final model = _model(repo, observation: (r, d) => gate.future);
    addTearDown(model.dispose);
    final read = model.refresh(LoadCause.initial);
    await pumpEventQueue();
    expect(model.loading, isTrue, reason: 'the observation read is held');
    model.dismissObservation();
    gate.complete(const RoughNight(
      day: '2026-12-19',
      signs: 3,
      descriptor: 'A rough night',
      moved: ['resting heart rate'],
      knows: [],
    ));
    await read;
    final shown = model.section(SleepSection.observation);
    expect(shown, isA<SectionValue>());
    expect((shown as SectionValue).data, isNull);
  });

  // why: CodeRabbit on #1211: a failed observation read must reach the
  // screen's retry, and must not bring back a card the reader dismissed.
  // catches: the failure staying invisible; a dismissed card returning.
  test('a failed observation read has its own failure flag', () async {
    final repo = LoadingTabsRepo()..empty = true;
    final model = _model(repo, observation: (r, d) async => throw StateError('db'));
    addTearDown(model.dispose);
    await model.refresh(LoadCause.initial);
    // Its own flag: the aggregate one gates corrections and the plan footer.
    expect(model.observationFailed, isTrue);
    expect(model.failed, isFalse);
    expect(model.section(SleepSection.observation), isA<SectionFailed>());
  });

  test('a dismissed night stays hidden when its read then fails', () async {
    final repo = LoadingTabsRepo()..empty = true;
    final gate = Completer<RoughNight?>();
    final model = _model(repo, observation: (r, d) => gate.future);
    addTearDown(model.dispose);
    final read = model.refresh(LoadCause.initial);
    await pumpEventQueue();
    model.dismissObservation();
    gate.completeError(StateError('db'));
    await read;
    final shown = model.section(SleepSection.observation);
    expect(shown, isA<SectionValue>());
    expect((shown as SectionValue).data, isNull);
    expect(model.observationFailed, isFalse);
    expect(model.failed, isFalse);
  });

  // why: CodeRabbit on #1211: a correction needs the night and the permission
  // probe, not the rough-night read behind them. A read that never settled
  // held every correction control and afterOverride.
  // catches: correctionPending following the whole refresh.
  test('corrections stop waiting once only the rough-night read is left',
      () async {
    final repo = LoadingTabsRepo()..empty = true;
    final gate = Completer<RoughNight?>();
    final model = _model(repo, observation: (r, d) => gate.future);
    addTearDown(model.dispose);
    final read = model.refresh(LoadCause.initial);
    await pumpEventQueue();
    expect(model.loading, isTrue, reason: 'the observation read is held');
    expect(model.correctionPending, isFalse);
    gate.complete(null);
    await read;
  });

  test('afterOverride settles on the night, not on the rough-night read',
      () async {
    final repo = LoadingTabsRepo()..empty = true;
    final gate = Completer<RoughNight?>();
    final model = _model(repo, observation: (r, d) => gate.future);
    addTearDown(model.dispose);
    final done = model.afterOverride('2026-12-19');
    await done.timeout(const Duration(seconds: 3));
    expect(model.loading, isTrue);
    gate.complete(null);
  });
}
