// Dev tool, not a check: draws each tier's painter at chosen times into a PNG
// contact sheet so it can be compared with the mock's frames. Skipped unless
// AWARD_PNG_DIR is set:
//   AWARD_PNG_DIR=/tmp/award ~/flutter-sdks/flutter/bin/flutter test test/ui2/award_render_test.dart
// AWARD_TIERS=0,1 picks tiers; AWARD_LIGHT=1 renders the light theme;
// AWARD_SHEET=1 renders the unlock sheet (text is the test font's boxes).

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/streak/streak_logic.dart';
import 'package:openstrap_edge/ui2/streak/streak_unlock_sheet.dart';
import 'package:openstrap_edge/ui2/streak/award/award_art.dart';
import 'package:openstrap_edge/ui2/streak/award/award_lock.dart';
import 'package:openstrap_edge/ui2/streak/award/award_registry.dart';
import 'package:openstrap_edge/ui2/streak/award_tier.dart';

const _unlock = <double>[
  100,
  535,
  900,
  1300,
  1560,
  1620,
  1700,
  1800,
  2000,
  2200,
  2600,
  3685,
];
const _idle = <double>[0, 900, 1710, 2400];
// Thunder's own clock starts 1340 ms in, so its unlock ms are shorter.
const _thunder = <double>[
  100,
  300,
  500,
  580,
  620,
  650,
  700,
  780,
  900,
  1200,
  1700,
  2670,
];

Future<void> _sheet(
  String path,
  List<List<double>> rows,
  List<bool> idle,
  AwardTier tier,
  bool light,
) async {
  const cw = 260.0, ch = 290.0, sc = 1.0;
  final cols = rows.map((r) => r.length).reduce((a, b) => a > b ? a : b);
  final rec = ui.PictureRecorder();
  final c = ui.Canvas(rec);
  final art = awardArtOf(tier);
  for (var r = 0; r < rows.length; r++) {
    for (var i = 0; i < rows[r].length; i++) {
      c.save();
      c.translate(i * cw * sc, r * ch * sc);
      c.clipRect(ui.Rect.fromLTWH(0, 0, cw * sc, ch * sc));
      c.drawRect(
        ui.Rect.fromLTWH(0, 0, cw * sc, ch * sc),
        ui.Paint()
          ..color = light
              ? const ui.Color(0xFFFFFFFF)
              : const ui.Color(0xFF151C26),
      );
      c.scale(sc);
      final ms = rows[r][i];
      if (ms < 0) {
        // locked: warmth encoded as -(w*100) - 1
        final w = (-ms - 1) / 100;
        if (w > 0) paintLockGlow(c, light, w, 0);
        c.drawPicture(lockedPicture(art, light, w, 1.0));
      } else {
        art.paint(c, ms, idle: idle[r], env: AwardEnv.of(light));
      }
      c.restore();
    }
  }
  final pic = rec.endRecording();
  final img = await pic.toImage(
    (cols * cw * sc).round(),
    (rows.length * ch * sc).round(),
  );
  final bytes = (await img.toByteData(format: ui.ImageByteFormat.png))!;
  File(path).writeAsBytesSync(Uint8List.view(bytes.buffer));
}

void main() {
  final dir = Platform.environment['AWARD_PNG_DIR'];
  testWidgets('render contact sheets', (tester) async {
    final light = Platform.environment['AWARD_LIGHT'] == '1';
    final tiers = (Platform.environment['AWARD_TIERS'] ?? '0,1,2,3,4')
        .split(',')
        .map(int.parse);
    await tester.runAsync(() async {
      Directory(dir!).createSync(recursive: true);
      for (final t in tiers) {
        final tier = AwardTier.values[t];
        final un = t == 2 ? _thunder : _unlock;
        await _sheet(
          '$dir/${t}_${tier.name}_${light ? 'light' : 'dark'}.png',
          [un.sublist(0, 6), un.sublist(6), _idle],
          [false, false, true],
          tier,
          light,
        );
        await _sheet(
          '$dir/${t}_${tier.name}_locked_${light ? 'light' : 'dark'}.png',
          [
            <double>[-1, -31, -81], // far, warmth .3, warmth .8
          ],
          [false],
          tier,
          light,
        );
      }
    });
  }, skip: dir == null);

  testWidgets(
    'render unlock sheets',
    (tester) async {
      final light = Platform.environment['AWARD_LIGHT'] == '1';
      final tiers = (Platform.environment['AWARD_TIERS'] ?? '0,1,2,3,4')
          .split(',')
          .map(int.parse);
      for (final t in tiers) {
        final tier = AwardTier.values[t];
        final key = GlobalKey();
        final times = t == 2
            ? [0, 300, 500, 600, 650, 700, 900, 1500, 2100, 2500, 2670, 3000]
            : [
                0,
                100,
                535,
                900,
                1400,
                1620,
                1800,
                2000,
                2200,
                2500,
                2900,
                3685,
              ];
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              brightness: light ? Brightness.light : Brightness.dark,
            ),
            home: MediaQuery(
              data: const MediaQueryData(size: Size(390, 844)),
              child: Scaffold(
                body: RepaintBoundary(
                  key: key,
                  child: ColoredBox(
                    color: light
                        ? const Color(0xFFFFFFFF)
                        : const Color(0xFF151C26),
                    child: StreakUnlockSheet(
                      tier: tier,
                      days: tier.days,
                      next: nextTierOf(tier.days),
                      onDone: () {},
                      onShare: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        final frames = <ui.Image>[];
        var prev = 0;
        await tester.runAsync(() async {
          for (final ms in times) {
            await tester.pump(
              Duration(milliseconds: ms - prev + (ms == 0 ? 1 : 0)),
            );
            prev = ms;
            final b =
                key.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            frames.add(await b.toImage(pixelRatio: .75));
          }
        });
        final w = frames.first.width, h = frames.first.height, cols = 6;
        final rec = ui.PictureRecorder();
        final c = ui.Canvas(rec);
        for (var i = 0; i < frames.length; i++) {
          c.drawImage(
            frames[i],
            ui.Offset((i % cols) * w.toDouble(), (i ~/ cols) * h.toDouble()),
            ui.Paint(),
          );
        }
        await tester.runAsync(() async {
          final img = await rec.endRecording().toImage(
            w * cols,
            h * ((frames.length + cols - 1) ~/ cols),
          );
          final bytes = (await img.toByteData(format: ui.ImageByteFormat.png))!;
          File(
            '$dir/sheet_${t}_${tier.name}_${light ? 'light' : 'dark'}.png',
          ).writeAsBytesSync(Uint8List.view(bytes.buffer));
        });
        await tester.pumpWidget(const SizedBox());
      }
    },
    skip: dir == null || Platform.environment['AWARD_SHEET'] != '1',
  );
}
