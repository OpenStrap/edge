import 'dart:convert';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Platform fake is a transitive plugin dependency; no product dependency is added.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';

const cacheKey = 'ui.load_memory.v1';
const boundary = ValueKey('remembered-boundary');

Future<void> memoryFrame(
  WidgetTester t, {
  bool pending = false,
  double height = 180,
  double width = 300,
  double scale = 1,
  String locale = 'en',
  String user = 'profile-A',
  String id = 'summary',
  bool known = false,
  Object query = 'record-private-913',
}) async {
  await t.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Localizations.override(
          context: context,
          locale: Locale(locale),
          child: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: PendingContent(
                    key: boundary,
                    pending: pending,
                    query: query,
                    memoryId: id,
                    memoryScope: user,
                    knownShape: known,
                    child: SizedBox(
                      height: height,
                      child: const Text('private reading 913'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await t.pump();
}

Future<void> memoryMount(WidgetTester t) async {
  PendingContent.resetMemoryForTesting();
  SharedPreferences.setMockInitialValues({});
  await Prefs.reload();
  await t.pumpWidget(const MaterialApp(home: SizedBox()));
}

Future<void> forgetWidget(WidgetTester t) async {
  await t.pumpWidget(const MaterialApp(home: SizedBox()));
  await t.pump();
}

// No mounted boundary can contribute fresh measurements during reconstruction.
Future<void> reconstructMemory(
  WidgetTester t, {
  Map<String, Object>? captured,
}) async {
  await forgetWidget(t);
  final snapshot =
      captured ?? await SharedPreferencesStorePlatform.instance.getAll();
  PendingContent.resetMemoryForTesting();
  SharedPreferences.setMockInitialValues(snapshot);
  await Prefs.reload();
}

Future<double> restoredHeight(WidgetTester t, String id) async {
  await memoryFrame(t, pending: true, height: 20, id: id);
  final height = t.getSize(find.byKey(boundary)).height;
  await forgetWidget(t);
  return height;
}

Future<void> observeSize(WidgetTester t, String id, double height) async {
  await forgetWidget(t);
  await memoryFrame(t, id: id, height: height);
  expect(t.getSize(find.byKey(boundary)).height, height);
}

// SharedPreferences.getString is optimistic, even after a refused platform write.
// Only the fake platform's accepted map is a persistence oracle.
Future<String> serialized() async =>
    (await SharedPreferencesStorePlatform.instance
            .getAll())['flutter.$cacheKey']
        as String? ??
    '';

class RecordingStore extends InMemorySharedPreferencesStore {
  RecordingStore() : super.empty();
  final writes = <String>[];
  bool refuseCache = false;
  Completer<void>? heldWrite;
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    writes.add(key);
    if (refuseCache && key == 'flutter.$cacheKey') return false;
    if (key == 'flutter.$cacheKey' && heldWrite != null) {
      final held = heldWrite!;
      heldWrite = null;
      await held.future;
    }
    return super.setValue(type, key, value);
  }
}

void main() {
  // why: only a shipped boundary learning through Prefs proves durable parity.
  // catches: M-301 skip-geometry-observation
  // reaches: real180px layout unmounts before a fresh20px pending layout.
  testWidgets('mounted boundary restores compatible anonymous geometry', (
    t,
  ) async {
    await memoryMount(t);
    await memoryFrame(t);
    expect(t.getSize(find.byKey(boundary)).height, 180);
    final persisted180 = await SharedPreferencesStorePlatform.instance.getAll();
    expect(persisted180['flutter.$cacheKey'], isNotEmpty);
    // Poison the live owner with a distinct observation. A no-op reset and
    // RAM-only restoration now disagree with the captured durable180 payload.
    await observeSize(t, 'summary', 324);
    await reconstructMemory(t, captured: persisted180);
    await memoryFrame(
      t,
      pending: true,
      height: 20,
      query: 'another-private-row',
    );
    final restored = t.getSize(find.byKey(boundary)).height;
    await forgetWidget(t);
    expect(restored, 180);
    expect(await serialized(), isNotEmpty);
    for (final (height, width, scale, unknown, settled) in [
      (216.0, 352.0, 1.3, 32.0, 216.0),
      (132.0, 300.0, 1.0, 28.0, 372.0),
    ]) {
      await memoryMount(t);
      await memoryFrame(t, height: height, width: width, scale: scale);
      expect(t.getSize(find.byKey(boundary)).height, height);
      await reconstructMemory(t);
      await memoryFrame(
        t,
        pending: true,
        height: unknown,
        width: width,
        scale: scale,
      );
      expect(t.getSize(find.byKey(boundary)).height, height);
      await forgetWidget(t);
      await memoryFrame(t, height: settled, width: width, scale: scale);
      expect(t.getSize(find.byKey(boundary)).height, settled);
      await forgetWidget(t);
    }
  });

  // why: cross-layout/profile estimates must not reshape unrelated screens.
  // catches: M-302 ignore-layout-or-user-scope
  // reaches: each case learns180 at300px/1x/en/A before reconstruction.
  testWidgets('width scale locale and user each gate compatible estimates', (
    t,
  ) async {
    final heights = <double>[];
    for (final variant in ['same', 'width', 'scale', 'locale', 'user']) {
      await memoryMount(t);
      await memoryFrame(t);
      await forgetWidget(t);
      await memoryFrame(
        t,
        pending: true,
        height: 20,
        width: variant == 'width' ? 420 : 300,
        scale: variant == 'scale' ? 1.6 : 1,
        locale: variant == 'locale' ? 'de' : 'en',
        user: variant == 'user' ? 'profile-B' : 'profile-A',
      );
      heights.add(t.getSize(find.byKey(boundary)).height);
      await forgetWidget(t);
    }
    expect(heights, [180, 20, 20, 20, 20]);
  });

  // why: known rows and natural settled size outrank statistical presentation.
  // catches: M-303 clip-natural-content-to-estimate
  // reaches: learn180 then supply three literal56px known rows and a324px real card.
  testWidgets('known shape and taller natural content outrank an estimate', (
    t,
  ) async {
    await memoryMount(t);
    final semantics = t.ensureSemantics();
    var actions = 0;
    Future<void> rows(bool pending, double height) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              key: boundary,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final label in ['Evening', 'Morning', 'Afternoon'])
                  Row(
                    key: ValueKey(label),
                    children: [
                      Text(label),
                      Expanded(
                        child: PendingContent(
                          pending: pending,
                          query: 'current-day',
                          knownShape: true,
                          memoryId: 'row-$label',
                          memoryScope: 'profile-A',
                          child: SizedBox(
                            height: height,
                            child: TextButton(
                              onPressed: () => actions++,
                              child: Text('reading-$label-913'),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      );
      await t.pump();
    }

    try {
      await rows(false, 60);
      expect(t.getSize(find.byKey(boundary)).height, 180);
      expect(find.bySemanticsLabel('reading-Evening-913'), findsOneWidget);
      await t.tap(find.text('reading-Evening-913'));
      expect(actions, 1);
      await reconstructMemory(t);
      await rows(true, 56);
      expect(t.getSize(find.byKey(boundary)).height, 168);
      final positions = <double>[];
      for (final label in ['Evening', 'Morning', 'Afternoon']) {
        expect(find.bySemanticsLabel(label), findsOneWidget);
        final rect = t.getRect(find.byKey(ValueKey(label)));
        expect(rect.height, 56);
        positions.add(rect.top);
        expect(find.bySemanticsLabel('reading-$label-913'), findsNothing);
      }
      expect(positions, [
        positions.first,
        positions.first + 56,
        positions.first + 112,
      ]);
      expect(find.byType(Row), findsNWidgets(3));
      await t.tap(find.text('reading-Evening-913'), warnIfMissed: false);
      expect(actions, 1);
      // Unknown next-query content supplies no previous row identity/count.
      await forgetWidget(t);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PendingContent(
              pending: true,
              query: 'unknown-next-day',
              knownShape: false,
              memoryId: 'row-Evening',
              memoryScope: 'profile-A',
              child: TextButton(
                onPressed: () => actions++,
                child: const Text('old-record-913'),
              ),
            ),
          ),
        ),
      );
      await t.pump();
      for (final label in ['Evening', 'Morning', 'Afternoon']) {
        expect(find.bySemanticsLabel(label), findsNothing);
      }
      expect(find.bySemanticsLabel('old-record-913'), findsNothing);
      await t.tap(find.text('old-record-913'), warnIfMissed: false);
      expect(actions, 1);
      await forgetWidget(t);
      await memoryFrame(t, height: 324);
      expect(t.getSize(find.byKey(boundary)).height, 324);
      await forgetWidget(t);
      expect(await serialized(), isNotEmpty);
    } finally {
      await forgetWidget(t);
      semantics.dispose();
    }
  });

  // why: serialized shape history is bounded and never contains source/query identity.
  // catches: M-304 serialize-query-or-unbounded-observations
  // reaches:100 distinct structural slots each settle ten actual sizes.
  testWidgets('literal durable payload is anonymous and bounded96 by8', (
    t,
  ) async {
    await memoryMount(t);
    await observeSize(t, 'outlier', 100);
    await observeSize(t, 'outlier', 500);
    await observeSize(t, 'separate', 72);
    await reconstructMemory(t);
    // .2*(500-100)=80, capped at .05*100=5; not last-sample 500.
    expect(await restoredHeight(t, 'outlier'), 105);
    expect(await restoredHeight(t, 'separate'), 72);
    for (var i = 0; i < 3; i++) {
      await observeSize(t, 'outlier', 160);
    }
    await reconstructMemory(t);
    expect(await restoredHeight(t, 'outlier'), 160);
    final clustered = (jsonDecode(await serialized()) as Map).values
        .cast<Map>();
    expect(
      clustered.map((e) => e['samples']),
      contains(equals([100, 500, 160, 160, 160])),
    );
    for (var i = 0; i < 100; i++) {
      for (var sample = 0; sample < 10; sample++) {
        await memoryFrame(t, id: 'slot-$i', height: 80.0 + i + sample);
      }
      await forgetWidget(t);
    }
    await reconstructMemory(t);
    expect(await restoredHeight(t, 'slot-99'), inInclusiveRange(179, 188));
    final encoded = await serialized();
    expect(encoded, isNotEmpty);
    expect(encoded, isNot(contains('private')));
    expect(encoded, isNot(contains('913')));
    expect(encoded, isNot(contains('profile-A')));
    final decoded = jsonDecode(encoded) as Map;
    expect(decoded.length, inInclusiveRange(1, 96));
    expect(
      decoded.values.cast<Map>().any(
        (e) =>
            (e['samples'] as List).length == 8 &&
            (e['samples'] as List).first == 181 &&
            (e['samples'] as List).last == 188,
      ),
      true,
    );
    for (final entry in decoded.values.cast<Map>()) {
      final samples = entry['samples'] as List;
      expect(samples.length, inInclusiveRange(1, 8));
      expect(
        samples,
        everyElement(isA<num>().having((n) => n.isFinite, 'finite', true)),
      );
    }
  });

  // why: damaged presentation storage must lose estimates rather than loaded UI.
  // catches: M-305 trust-corrupt-or-oversized-storage
  // reaches: malformed and nonfinite-shaped cache inputs precede real content.
  testWidgets('corrupt cache falls back then accepts a valid observation', (
    t,
  ) async {
    await memoryMount(t);
    final store = RecordingStore();
    SharedPreferencesStorePlatform.instance = store;
    await Prefs.reload();
    final sp = await SharedPreferences.getInstance();
    expect(await sp.setInt('ordinary-control', 7), true);
    expect(sp.getInt('ordinary-control'), 7);
    final beforeRefusal = await store.getAll();
    expect(beforeRefusal['flutter.ordinary-control'], 7);
    expect(beforeRefusal.containsKey('flutter.$cacheKey'), false);
    store.refuseCache = true;
    await memoryFrame(t, height: 264);
    expect(t.getSize(find.byKey(boundary)).height, 264);
    await forgetWidget(t);
    final refusedAttempts = store.writes
        .where((k) => k == 'flutter.$cacheKey')
        .length;
    expect(await store.getAll(), equals(beforeRefusal));
    // Reload the actual durable platform into the facade; never promote its
    // optimistic getString value into a fabricated replacement platform.
    PendingContent.resetMemoryForTesting();
    await sp.reload();
    await Prefs.reload();
    await memoryFrame(t, pending: true, height: 20);
    expect(t.getSize(find.byKey(boundary)).height, 20);
    await forgetWidget(t);
    store.refuseCache = false;
    await memoryFrame(t, height: 288);
    await forgetWidget(t);
    final valid = await serialized();
    expect(
      valid,
      isNotEmpty,
      reason: 'accepted platform write is the positive control',
    );
    final before = store.writes.where((k) => k == 'flutter.$cacheKey').length;
    Future<void> pair(bool pending) async {
      await t.pumpWidget(
        MaterialApp(
          home: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final entry in {'first': 72.0, 'second': 144.0}.entries)
                PendingContent(
                  key: ValueKey(entry.key),
                  pending: pending,
                  memoryId: entry.key,
                  memoryScope: 'A',
                  knownShape: false,
                  child: SizedBox(height: pending ? 20 : entry.value),
                ),
            ],
          ),
        ),
      );
      await t.pump();
    }

    await pair(false);
    final coalesced =
        store.writes.where((k) => k == 'flutter.$cacheKey').length - before;
    await forgetWidget(t);
    final atDispose = store.writes.length;
    await t.pump(const Duration(milliseconds: 600));
    expect(
      store.writes.length,
      atDispose,
      reason: 'no callbacks write after disposal',
    );
    final committed = await serialized();
    expect(committed, isNotEmpty);
    final durable = (jsonDecode(committed) as Map).values.cast<Map>();
    expect(durable.any((e) => (e['samples'] as List).contains(72)), true);
    expect(durable.any((e) => (e['samples'] as List).contains(144)), true);
    await reconstructMemory(t);
    await pair(true);
    expect(t.getSize(find.byKey(const ValueKey('first'))).height, 72);
    expect(t.getSize(find.byKey(const ValueKey('second'))).height, 144);
    await forgetWidget(t);
    final recovered = <bool>[];
    for (final raw in [
      '{broken',
      '{"x":{"samples":[-1,1e999]}}',
      jsonEncode({
        for (var i = 0; i < 200; i++)
          '$i': {
            'samples': [180],
          },
      }),
    ]) {
      await memoryMount(t);
      await (await SharedPreferences.getInstance()).setString(cacheKey, raw);
      await Prefs.reload();
      await memoryFrame(t, height: 264);
      expect(t.getSize(find.byKey(boundary)).height, 264);
      expect(find.text('private reading 913'), findsOneWidget);
      await forgetWidget(t);
      recovered.add(await serialized() != raw);
    }
    expect(
      coalesced,
      1,
      reason:
          'two real boundaries settling in one frame share one durable write',
    );
    expect(refusedAttempts, greaterThan(0));
    expect(valid, isNotEmpty);
    expect(recovered, [true, true, true]);
    await memoryMount(t);
    final blocked = RecordingStore();
    SharedPreferencesStorePlatform.instance = blocked;
    await Prefs.reload();
    final released = Completer<void>();
    blocked.heldWrite = released;
    await memoryFrame(t, height: 216);
    await memoryFrame(t, height: 360);
    expect(await blocked.getAll(), isEmpty);
    released.complete();
    await t.pump();
    final afterWrite = (jsonDecode(await serialized()) as Map).values
        .cast<Map>();
    expect(
      afterWrite.any(
        (e) =>
            (e['samples'] as List).contains(216) &&
            (e['samples'] as List).contains(360),
      ),
      true,
    );
    await forgetWidget(t);
  });
}
