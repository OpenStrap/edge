// A durable revision must replace even a tab's unfinished first read.
// Letting that read finish last exposes a refresh that checked only for
// previously loaded data or allowed the older request to publish.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _day = '2026-08-16';

/// The Vitals read, with a hand on its clock.
///
/// The calls `VitalsData.load` makes, plus the Overview's own reads so that
/// load succeeds: a failed Overview read is reported there too.
class _Repo extends LocalRepository {
  /// The respiratory rate the database holds. Changing it is "an import
  /// landed".
  double resp = 11;

  /// Parks the NEXT lungs read until completed. One-shot.
  Completer<void>? hold;

  @override
  Future<Map<String, dynamic>> getToday() async => const {
        'status': {'today_day': _day}
      };

  @override
  Future<List<String>> availableDays() async => const [_day, '2026-08-15'];

  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) async =>
      {'date': date};

  @override
  Future<Map<String, dynamic>> getDayLungs(String date) async {
    // Read the value BEFORE parking: a read that started before the import
    // saw the pre-import database, whenever it happens to be resumed.
    final v = resp;
    final h = hold;
    if (h != null) {
      hold = null;
      await h.future;
    }
    return {
      'resp': {'value': v}
    };
  }

  @override
  Future<Map<String, dynamic>> getDayWear(String date) async => const {};

  @override
  Future<Map<String, dynamic>> getDayHrv(String date) async => const {};

  @override
  Future<Map<String, dynamic>> getInsights() async => const {};

  @override
  Future<Map<String, dynamic>> getProfile() async => const {};

  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async =>
      const {};
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 20; i++) {
    await t.pump();
  }
}

void main() {
  testWidgets('a read in flight when the revision lands does not win',
      (t) async {
    t.view.physicalSize = const Size(800 * 3, 2400 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);

    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final repo = _Repo();
    app.repo = repo;

    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: ChangeNotifierProvider<AppState>.value(
        value: app,
        child: const Scaffold(body: HealthScreen()),
      ),
    ));
    await _settle(t);

    // The user steps back to an earlier day. Its read parks mid-flight.
    final parked = Completer<void>();
    // The first step is the newest stored day, which today's read already has.
    await t.tap(find.bySemanticsLabel('Previous day'));
    await _settle(t);
    repo.hold = parked;
    await t.tap(find.bySemanticsLabel('Previous day'));
    await _settle(t);
    expect(find.bySemanticsLabel(RegExp(r'^(Loading|Updating)$')), findsOneWidget,
        reason: 'the day should still be loading — nothing to race yet');

    final before = t.state(find.byType(HealthScreen));

    // An import lands while that read is parked. Its cache is still null.
    repo.resp = 17;
    app.bumpInsights();
    await _settle(t);

    // …and only NOW does the pre-import read come back.
    parked.complete();
    await _settle(t);

    expect(find.text('17.0'), findsOneWidget,
        reason: 'the post-revision read must be what is on screen');
    expect(find.text('11.0'), findsNothing,
        reason: 'a read that started before the revision committed after it');
    expect(identical(t.state(find.byType(HealthScreen)), before), isTrue,
        reason: 'the screen was remounted — that is the workaround, not the fix');
  });
}
