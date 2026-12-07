// The "what's new" sheet must appear exactly once per update, never on a fresh
// install, and never for a version with no notes. whatsNewToShow is that gate.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/whats_new.dart' show whatsNewToShow;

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
}
