// The "what's new" sheet must appear exactly once per update, never on a fresh
// install, and never for a version with no notes. whatsNewToShow is that gate.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/whats_new.dart'
    show maybeShowWhatsNew, whatsNewToShow;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('fresh install (no seen version, not onboarded) never shows', () {
    expect(
      whatsNewToShow(
          seen: '', current: '0.13.0', haveNotes: true, existingInstall: false),
      isNull,
    );
  });

  test('existing install upgrading into this feature (no marker) shows', () {
    expect(
      whatsNewToShow(
          seen: '', current: '0.13.0', haveNotes: true, existingInstall: true),
      '0.13.0',
    );
  });

  test('same version already acknowledged does not show again', () {
    expect(
      whatsNewToShow(seen: '0.13.0', current: '0.13.0', haveNotes: true, existingInstall: true),
      isNull,
    );
  });

  test('an update with notes shows the current version', () {
    expect(
      whatsNewToShow(seen: '0.12.4', current: '0.13.0', haveNotes: true, existingInstall: true),
      '0.13.0',
    );
  });

  test('an update with no notes for that version stays silent', () {
    expect(
      whatsNewToShow(seen: '0.12.4', current: '0.13.0', haveNotes: false, existingInstall: true),
      isNull,
    );
  });

  testWidgets('a nightly leaves the acknowledged release alone', (tester) async {
    SharedPreferences.setMockInitialValues({Prefs.whatsNewSeenVersion: '0.15.0'});
    await Prefs.reload();
    PackageInfo.setMockInitialValues(
      appName: 'OpenStrap',
      packageName: 'x',
      version: '0.15.0-20270101.g7f96f37',
      buildNumber: '88',
      buildSignature: '',
    );
    await tester.pumpWidget(const SizedBox());
    await maybeShowWhatsNew(tester.element(find.byType(SizedBox)),
        existingInstall: true);
    expect(Prefs.getString(Prefs.whatsNewSeenVersion, ''), '0.15.0');
  });
}
