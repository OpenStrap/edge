import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

void main() {
  testWidgets('a hold let go before the first repeat still steps once',
      (t) async {
    var steps = 0;
    var more = true;
    await t.pumpWidget(MaterialApp(
      home: Center(
        child: Pressable(
          onTap: () => steps++,
          onHold: () {
            steps++;
            return more;
          },
          child: const Text('+'),
        ),
      ),
    ));
    Future<void> press(int ms) async {
      final g = await t.startGesture(t.getCenter(find.text('+')));
      await t.pump(const Duration(milliseconds: 100));
      await t.pump(Duration(milliseconds: ms - 100));
      await g.up();
      await t.pump(const Duration(seconds: 1));
    }

    await press(550);
    expect(steps, 1);
    // At the end of the range it does not go on repeating.
    more = false;
    await press(1500);
    expect(steps, 2);
  });

  testWidgets('Pressable activates on Enter and Space when focused', (t) async {
    var taps = 0;
    await t.pumpWidget(MaterialApp(
      home: Center(
        child: Pressable(onTap: () => taps++, child: const Text('go')),
      ),
    ));
    // Tab moves focus onto the control.
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(taps, 1);
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    expect(taps, 2);
  });
}
