import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

void main() {
  testWidgets('a null onTap draws a disabled button', (t) async {
    Future<void> show(VoidCallback? onTap) => t.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Column(children: [
              BigButton('Next', onTap: onTap),
              ActionCard('Title', 'Meta', 'Go', Icons.add, C.green,
                  onTap: onTap),
            ]),
          ),
        ));
    double dim() => t
        .widget<Opacity>(find.descendant(
            of: find.byType(BigButton), matching: find.byType(Opacity)))
        .opacity;
    Color? cta() => t.widget<Text>(find.text('Go')).style?.color;

    await show(() {});
    expect(dim(), 1);
    final live = cta();

    await show(null);
    expect(dim(), 0.4);
    expect(cta(), isNot(live));
  });
}
