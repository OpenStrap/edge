// A nap edit is confirmed by the read that follows it. When a settings
// change replaced that read with one of its own, the edit lost its
// confirmation: the "not re-analysed" warning was skipped even though the
// day had not changed.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _day = '2026-10-01';
final _start = DateTime.parse('${_day}T14:00:00').millisecondsSinceEpoch ~/ 1000;

/// One detected nap that no edit removes: the re-analysis did nothing.
class _NapRepo extends LocalRepository {
  final gates = <Completer<void>>[];
  int held = 0;

  /// Reads that have returned.
  int finished = 0;

  @override
  Future<List<String>> availableDays() async => const [_day];

  @override
  Future<Map<String, dynamic>> getDayNaps(String date) async {
    if (gates.isNotEmpty) {
      final g = gates.removeAt(0);
      held++;
      await g.future;
    }
    finished++;
    return {
      'naps': [
        {'start': _start, 'end': _start + 1800, 'source': 'auto', 'duration_min': 28},
      ],
      'nap_min': 28,
    };
  }
}

class _IdleApp extends AppState {
  _IdleApp() : super.forTesting();
  @override
  Future<void> reanalyzeForNapEdit() async {}
}

Future<void> _real(WidgetTester t, bool Function() done) async {
  for (final sw = Stopwatch()..start();
      sw.elapsed < const Duration(seconds: 10);) {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 50));
    if (done()) return;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() => SharedPreferences.setMockInitialValues({}));

  // why: CodeRabbit on #1214: a units or locale change during the read after
  // an edit replaced it, and the warning was skipped.
  // catches: treating a superseded post-edit read as no confirmation.
  testWidgets('a settings change during the post-edit read keeps the warning',
      (t) async {
    const warning = 'The day was not re-analysed — another analysis was '
        'already running. Your edit is saved and will apply next time.';
    t.view.physicalSize = const Size(390 * 3, 844 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final repo = _NapRepo();
    final app = _IdleApp()..repo = repo;
    addTearDown(app.dispose);
    final units = UnitsController.seed(UnitSystem.metric);
    await t.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<UnitsController>.value(value: units),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const NapsScreen(day: _day),
      ),
    ));
    await _real(t, () => find.text('Not a nap').evaluate().isNotEmpty);
    expect(find.text('Not a nap'), findsOneWidget);
    await t.pump(const Duration(milliseconds: 600));

    final edit = Completer<void>(), settings = Completer<void>();
    repo.gates.addAll([edit, settings]);
    await t.tap(find.text('Not a nap'));
    await _real(t, () => repo.held == 1);
    expect(repo.held, 1, reason: 'the read after the edit is running');

    // The units change replaces that read with one of its own.
    await units.setSystem(UnitSystem.imperial);
    await _real(t, () => repo.held == 2);
    expect(repo.held, 2);

    // The edit's read lands while the replacing read is still out, and the
    // screen reads once more: the third read to return.
    edit.complete();
    await _real(t, () => repo.finished == 3);
    settings.complete();
    await _real(t, () => find.text(warning).evaluate().isNotEmpty);
    expect(find.text(warning), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
