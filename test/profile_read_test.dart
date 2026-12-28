import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

class _Repo extends LocalRepository {}

class _App extends AppState {
  _App() : super.forTesting();
  final read = Completer<int>();
  @override
  Future<int> dataFileBytes() => read.future;
}

void main() {
  // why: the profile's stored byte count may be slow, but settings routes
  // and their labels must stay visible and tappable meanwhile.
  testWidgets('profile masks only its held storage value and keeps routes', (
    t,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    final app = _App()..repo = _Repo();
    try {
      await t.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: app,
          child: MaterialApp(
            theme: buildTheme(Brightness.dark),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const ProfileHome(),
          ),
        ),
      );
      await t.pump();
      expect(find.text('App settings'), findsOneWidget);
      final row = find.byWidgetPredicate(
        (w) => w is SetRow && w.title == 'Data & storage',
      );
      expect(t.widget<SetRow>(row).onTap, isNotNull);
      final value = find.descendant(
        of: row,
        matching: find.byType(PendingContent),
      );
      expect(value, findsOneWidget);
      expect(t.widget<PendingContent>(value).pending, isTrue);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      app.read.complete(2048);
      await t.pump();
      await t.pump(const Duration(milliseconds: 200));
      await t.pump(const Duration(milliseconds: 250));
      await t.pump(const Duration(milliseconds: 250));
      expect(t.widget<PendingContent>(value).pending, isFalse);
      expect(
        find.descendant(of: row, matching: find.text('2.0 KB')),
        findsOneWidget,
      );
      expect(t.widget<SetRow>(row).onTap, isNotNull);
    } finally {
      if (!app.read.isCompleted) app.read.complete(2048);
      await t.pumpWidget(const SizedBox.shrink());
      app.dispose();
    }
  });
}
