import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/bundled_fonts.dart';
import 'support/ring_goldens.dart';

void main() {
  group(
    'Linux ring goldens',
    () {
      setUpAll(loadFonts);
      setUp(() => SharedPreferences.setMockInitialValues({}));
      for (final row in ringGoldens) {
        testWidgets('${row.file} golden', (t) async {
          // why: the scenario table pins every resting look and complete animation with real glyphs.
          // production: shared painters and repository-backed Home, Steps and Recovery loading regions.
          // catches: change an arc, band, cap, target, loading boundary or stage clock in any recorded scenario
          // reaches: when each named setup renders its marked clock frames, then the complete exact pixels match its checked-in PNG.
          final capture = await row.setup(t);
          final image = await row.image(t, capture);
          try {
            await expectLater(
              image,
              matchesGoldenFile('goldens/ring_motion/${row.file}.png'),
            );
          } finally {
            image.dispose();
            await capture.after?.call();
            await t.pumpWidget(const SizedBox());
          }
        });
      }
    },
    skip: Platform.isLinux
        ? false
        : 'ring goldens are rendered on Linux, as CI is',
  );
}
