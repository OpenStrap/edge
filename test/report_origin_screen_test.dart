import 'dart:io';
// The report screen reached from a "Something went wrong?" link: v11's layout
// over the existing report service, with copy that says what is really sent
// (pilot-15 Q-7). Without an origin it is today's full form.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/support/issue_report.dart';
import 'package:openstrap_edge/ui2/profile/report_issue.dart';
import 'package:openstrap_edge/ui2/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<List<(ReportDraft, bool)>> _pump(
  WidgetTester t, {
  String? origin = 'Device lab · WHOOP MG',
  String? lastBuzzTest,
}) async {
  SharedPreferences.setMockInitialValues({});
  final sent = <(ReportDraft, bool)>[];
  await t.binding.setSurfaceSize(const Size(411, 891));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: ReportIssueScreen(
        // A new screen per pump: the last buzz test is looked up once.
        key: ValueKey('$origin $lastBuzzTest'),
        origin: origin,
        lastBuzzTest: () async => lastBuzzTest,
        submitForTest: (draft, {required upload}) async =>
            sent.add((draft, upload)),
      ),
    ),
  );
  await t.pumpAndSettle();
  return sent;
}

late String buzzPath;
void main() {
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('report-origin');
    addTearDown(() => dir.delete(recursive: true));
    buzzPath = '${dir.path}/result.jsonl';
    await File(buzzPath).writeAsString('{"test":"buzz"}\n');
  });
  testWidgets('origin shows From …', (t) async {
    await _pump(t);
    expect(find.text('Something went wrong?'), findsOneWidget);
    expect(find.text('From Device lab · WHOOP MG'), findsOneWidget);
    expect(
      find.text('What happened, and what did you expect?'),
      findsOneWidget,
    );
    expect(find.text('Attach the app log'), findsOneWidget);
    expect(
      find.text("The app's recent sync log and errors. No health database."),
      findsOneWidget,
    );
    expect(
      find.text(
        'App and device snapshots are always included. When you send a report, '
        'your text and basic report details travel unencrypted; attachments '
        'are encrypted on this phone. Sharing as a file creates an '
        'unencrypted ZIP. You can delete a sent ticket later.',
      ),
      findsOneWidget,
    );
    // The full form's fields are not there.
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('Sent encrypted to OpenStrap.'), findsNothing);
  });

  testWidgets('empty text keeps Send inert', (t) async {
    final sent = await _pump(t);
    await t.tap(find.text('Send report'));
    await t.pumpAndSettle();
    expect(sent, isEmpty);
    expect(find.text('Say what happened first.'), findsOneWidget);
    await t.enterText(find.byType(TextField), '   ');
    await t.tap(find.text('Send report'));
    await t.pumpAndSettle();
    expect(sent, isEmpty);
  });

  testWidgets('the title is the first line, cut at 120 characters', (t) async {
    final sent = await _pump(t);
    final first = 'x' * 130;
    await t.enterText(find.byType(TextField), '$first\nand then more');
    await t.tap(find.text('Send report'));
    await t.pumpAndSettle();
    final (draft, upload) = sent.single;
    expect(upload, isTrue);
    expect(draft.title, 'x' * 120);
    expect(draft.description, '$first\nand then more');
    expect(draft.category, ReportCategory.other);
  });

  testWidgets('buzz-test row only with a result', (t) async {
    await _pump(t);
    expect(find.text('Attach the last buzz test'), findsNothing);
    await _pump(t, lastBuzzTest: buzzPath);
    expect(find.text('Attach the last buzz test'), findsOneWidget);
    expect(find.text('if you ran one'), findsOneWidget);
  });

  testWidgets('a ticked buzz test rides along, an unticked one does not', (
    t,
  ) async {
    final sent = await _pump(t, lastBuzzTest: buzzPath);
    await t.enterText(find.byType(TextField), 'The band buzzed twice');
    await t.tap(find.text('Send report'));
    await t.pumpAndSettle();
    expect(sent.last.$1.buzzTestPath, buzzPath);
    await t.tap(find.text('Attach the last buzz test'));
    await t.pump();
    await t.tap(find.text('Send report'));
    await t.pumpAndSettle();
    expect(sent.last.$1.buzzTestPath, isNull);
  });

  testWidgets('unticked log leaves the log files out of reportPaths', (
    t,
  ) async {
    final sent = await _pump(t);
    await t.enterText(find.byType(TextField), 'Sync stopped');
    await t.tap(find.text('Attach the app log'));
    await t.pump();
    await t.tap(find.text('Share as a file'));
    await t.pumpAndSettle();
    final (draft, upload) = sent.single;
    expect(upload, isFalse);
    expect(draft.includeLogs, isFalse);
    final paths = reportPaths(logs: draft.includeLogs);
    expect(paths, isNot(contains('logs/sync.log')));
    expect(paths, isNot(contains('logs/telemetry.json')));
    expect(
      reportPaths(),
      containsAll(['logs/sync.log', 'logs/telemetry.json']),
    );
  });

  testWidgets('no origin shows today\'s full form', (t) async {
    await _pump(t, origin: null);
    expect(find.text('Report an issue'), findsOneWidget);
    expect(find.text('Attach the app log'), findsNothing);
    expect(find.byType(TextField), findsNWidgets(3));
  });
  // why: deleted or stale result paths must not offer an unavailable attachment.
  testWidgets('missing buzz file is omitted and empty sharing refuses export', (t) async {
    final sent = await _pump(t, lastBuzzTest: '$buzzPath.missing');
    expect(find.text('Attach the last buzz test'), findsNothing);
    await t.tap(find.text('Share as a file'));
    await t.pumpAndSettle();
    expect(sent, isEmpty);
    expect(find.text('Say what happened first.'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'The vibration stopped');
    await t.tap(find.text('Share as a file'));
    await t.pumpAndSettle();
    expect(sent.single.$2, isFalse);
    expect(sent.single.$1.title, 'The vibration stopped');
    expect(sent.single.$1.buzzTestPath, isNull);
  });

}
