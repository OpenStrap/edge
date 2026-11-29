import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final yml = File('.github/workflows/build.yml').readAsStringSync();

  test('suffixed tags are prereleases on both the draft and the publish', () {
    final n = RegExp(r"prerelease: \$\{\{ contains\(github\.ref_name, '-'\) \}\}")
        .allMatches(yml)
        .length;
    expect(n, 2);
  });

  test('latest is only promoted for the newest plain-version tag', () {
    expect(yml, contains('make_latest: \${{ steps.newest.outputs.latest }}'));
    expect(yml, contains(r"grep -E '^v[0-9]+(\.[0-9]+)*$'"));
  });
}
