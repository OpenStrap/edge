// The BOM is now part of the string handed to utf8.encode instead of a
// spread of the encoded bytes. Same bytes, one typed buffer.

import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';

List<int> _old(String csv) => [0xEF, 0xBB, 0xBF, ...utf8.encode(csv)];
List<int> _new(String csv) => utf8.encode('\uFEFF$csv');

void main() {
  test('bom + body bytes match the old spread', () {
    final cases = <String>[
      '',
      'a',
      'a,b\r\n1,2\r\n',
      'naïve, café, 日本語, 😀',
      '\uD800', // lone high surrogate
      '\uDC00x', // lone low surrogate
      '\uFEFFalready',
      'NaN,Infinity,-1\r\n',
    ];
    final rnd = Random(7);
    for (var i = 0; i < 300; i++) {
      cases.add(String.fromCharCodes(
          List.generate(rnd.nextInt(40), (_) => rnd.nextInt(0x10000))));
    }
    for (final c in cases) {
      expect(_new(c), _old(c));
    }
  });
}
