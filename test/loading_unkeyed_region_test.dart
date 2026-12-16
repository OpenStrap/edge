import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';

// A region under a ShownScope with no section key used to fall back to the
// unmasked legacy path without a word. The region now infers its key from the
// nearest Slow, and fails loudly in debug only when there is none.

class _Source extends ChangeNotifier implements SectionSource {
  @override
  SectionState<Object?>? section(Object key) => key == #core
      ? SectionUnread<Object?>(About.undated('core'), LoadCause.day)
      : null;
}

Future<Object?> _mount(WidgetTester t, Widget child, {bool scoped = true}) async {
  final source = _Source();
  addTearDown(source.dispose);
  await t.pumpWidget(Directionality(
    textDirection: TextDirection.ltr,
    child: scoped
        ? ShownScope(source: source, builder: (_) => child)
        : child,
  ));
  return t.takeException();
}

void main() {
  testWidgets('a Slow with no section and no enclosing Slow asserts', (t) async {
    final error = await _mount(t, const Slow(child: Text('7h')));
    expect(error, isA<AssertionError>());
    expect('$error', contains('section'));
  });

  testWidgets('a Figure with no section and no enclosing Slow asserts', (t) async {
    final error = await _mount(t, const Figure('42'));
    expect(error, isA<AssertionError>());
    expect('$error', contains('section'));
  });

  testWidgets('a Slow inside a keyed Slow takes its section, one mask only',
      (t) async {
    final error = await _mount(t,
        const Slow(section: #core, child: Slow(child: Figure('42'))));
    expect(error, isNull);
    final masks = find.ancestor(of: find.text('42'),
        matching: find.byWidgetPredicate((w) => w is PendingContent));
    expect(masks, findsOneWidget,
        reason: 'the inner Slow belongs to the outer one, not a second mask');
    expect(t.widget<PendingContent>(masks).pending, isTrue,
        reason: 'a requested read of an unshown section masks');
  });

  testWidgets('a Slow outside any ShownScope keeps the legacy path', (t) async {
    final error = await _mount(t, const Slow(pending: true, child: Text('7h')),
        scoped: false);
    expect(error, isNull);
    expect(t.widget<PendingContent>(find.byType(PendingContent)).pending,
        isTrue);
  });

  testWidgets('a value read outside the model is declared Fast and does not assert',
      (t) async {
    final error = await _mount(t, const Fast(child: Slow(child: Figure('7:00'))));
    expect(error, isNull);
  });
}
