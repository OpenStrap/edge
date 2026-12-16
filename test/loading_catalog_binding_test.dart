import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // why: owner Q-3 requires the signed catalog to be consumed by the build
  // and a test. Line-number ids cannot silently become a catch-all slow mask.
  // catches: ship screen masks without binding every signed fast element.
  test('every signed fast element has a production field binding', () {
    final signed =
        jsonDecode(
              File(
                Platform.environment['SIGNED_LANE_INVENTORY'] ??
          '${Directory.current.parent.parent.path}/edge.research/upstream-ux/lane-map/inventory.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    final required = <String>{
      for (final screen in signed['screens'] as List)
        for (final item in screen['items'] as List)
          if (item['lane'] == 'fast') '${screen['id']}|${item['id']}',
    };
    expect(required.length, greaterThan(1600));
    final artifact = File('lib/ui2/skeleton/lane_bindings.json');
    expect(
      artifact.existsSync(),
      isTrue,
      reason: 'missing production mapping from signed ids to semantic fields',
    );
    final bindings =
        jsonDecode(artifact.readAsStringSync()) as Map<String, dynamic>;
    expect(
      required.difference(bindings.keys.toSet()),
      isEmpty,
      reason: 'each fast element needs a runtime renderer witness before green',
    );
  });
}
