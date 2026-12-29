import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/skeleton.dart';

void main() {
  testWidgets('paragraph bars are reused until the text changes', (t) async {
    Future<List<SkeletonShape>> shapes(String text) async {
      await t.pumpWidget(Directionality(
          textDirection: TextDirection.ltr, child: Center(child: Text(text))));
      return skeletonOfParagraph(
          t.renderObject<RenderParagraph>(find.byType(RichText)), Colors.white);
    }

    final first = await shapes('12');
    expect(identical(await shapes('12'), first), isTrue);
    final longer = await shapes('12345');
    expect(longer.single.rect.width, greaterThan(first.single.rect.width));
  });
}
