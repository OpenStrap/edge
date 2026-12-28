// The shipped emblem files, unpacked and sampled, against the numbers the
// design's reference renderer gives for the same files: points, dots, sums of
// x, y and radius, and how many dots cut the rim. They do not depend on
// anti-aliasing, so a difference is a difference in the port.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/athlete_type.dart';
import 'package:openstrap_edge/ui2/athlete/emblem_model.dart';

typedef _Row = (bool large, double yaw, int dots, double x, double y, double r,
    int cutsRim);

const _golden = <String, (int points, List<_Row> rows)>{
  'gladiator': (
    27580,
    [
      (true, 0.0, 2982, 1484700.7, 1300449.8, 9275.6, 0),
      (true, 0.5, 2746, 1429600.7, 1204362.1, 8939.7, 0),
      (true, -0.5, 2606, 1244780.7, 1140101.6, 7431.3, 0),
      (false, 0.0, 1068, 531512.9, 467808.2, 6472.4, 0),
      (false, 0.5, 978, 508922.8, 430118.0, 6115.4, 0),
      (false, -0.5, 932, 444239.5, 410395.2, 5369.8, 0),
    ]
  ),
  'raider': (
    17734,
    [
      (true, 0.0, 1949, 872286.1, 931622.3, 5762.8, 115),
      (true, 0.5, 1797, 843351.6, 856164.3, 5529.7, 108),
      (true, -0.5, 1706, 749105.0, 821015.4, 4638.0, 104),
      (false, 0.0, 722, 323174.5, 346191.6, 4122.5, 47),
      (false, 0.5, 669, 314173.3, 320260.0, 3910.3, 43),
      (false, -0.5, 630, 276733.3, 304105.6, 3435.9, 38),
    ]
  ),
  'knight': (
    30839,
    [
      (true, 0.0, 2564, 1249286.3, 1213681.3, 7275.9, 0),
      (true, 0.5, 2537, 1300037.5, 1209268.3, 7576.4, 0),
      (true, -0.5, 2316, 1083680.5, 1123020.2, 5761.8, 0),
      (false, 0.0, 945, 457869.3, 448677.9, 5274.5, 0),
      (false, 0.5, 924, 472951.7, 440788.1, 5353.2, 0),
      (false, -0.5, 837, 389029.2, 405380.2, 4323.1, 0),
    ]
  ),
  'berserker': (
    21455,
    [
      (true, 0.0, 2254, 1194731.9, 1033639.3, 6197.2, 265),
      (true, 0.5, 2032, 1125680.0, 935717.5, 5908.0, 230),
      (true, -0.5, 2103, 1055496.6, 962813.5, 5229.3, 249),
      (false, 0.0, 840, 446665.8, 384020.4, 4540.9, 96),
      (false, 0.5, 768, 427348.3, 352463.8, 4266.5, 90),
      (false, -0.5, 792, 398225.7, 365557.8, 3973.9, 91),
    ]
  ),
  'ranger': (
    23158,
    [
      (true, 0.0, 2428, 1153425.4, 1140807.8, 7006.1, 260),
      (true, 0.5, 2333, 1149676.1, 1106722.5, 7116.8, 261),
      (true, -0.5, 2184, 1019773.8, 1016125.0, 5699.2, 258),
      (false, 0.0, 924, 439436.3, 433023.6, 5177.6, 97),
      (false, 0.5, 877, 432769.3, 415189.6, 5122.3, 102),
      (false, -0.5, 834, 388607.3, 386337.7, 4359.4, 103),
    ]
  ),
  'ninja': (
    20686,
    [
      (true, 0.0, 2113, 970016.9, 879976.6, 5914.2, 0),
      (true, 0.5, 1969, 963697.2, 824293.4, 5903.7, 0),
      (true, -0.5, 1904, 823780.0, 797973.7, 4830.3, 0),
      (false, 0.0, 812, 372980.6, 339517.0, 4414.2, 0),
      (false, 0.5, 768, 375871.7, 322078.1, 4351.5, 0),
      (false, -0.5, 734, 318793.7, 308967.0, 3722.1, 0),
    ]
  ),
  'guardian': (
    39163,
    [
      (true, 0.0, 3597, 1597248.0, 1660173.7, 9901.4, 214),
      (true, 0.5, 3479, 1603923.7, 1637991.8, 10245.0, 240),
      (true, -0.5, 3054, 1360727.1, 1398897.3, 7620.3, 236),
      (false, 0.0, 1366, 607454.9, 632332.8, 7399.0, 90),
      (false, 0.5, 1309, 605205.5, 616961.2, 7481.5, 95),
      (false, -0.5, 1170, 522158.7, 537047.7, 5906.3, 91),
    ]
  ),
  'adventurer': (
    30502,
    [
      (true, 0.0, 3021, 1477711.2, 1511323.6, 9404.0, 0),
      (true, 0.5, 3032, 1554728.1, 1498270.4, 9907.3, 0),
      (true, -0.5, 2549, 1216500.9, 1281090.1, 7072.5, 0),
      (false, 0.0, 1140, 558037.0, 568001.4, 6788.7, 0),
      (false, 0.5, 1127, 578105.8, 555344.8, 6931.3, 0),
      (false, -0.5, 966, 461092.6, 483348.0, 5370.9, 0),
    ]
  ),
};

void main() {
  final spec = EmblemSpec.parse(
      File('assets/athlete/athlete_emblems.json').readAsStringSync());

  test('there is one emblem per type and nothing else in the folder', () {
    final names = {for (final t in AthleteType.values) t.name};
    expect(spec.types.keys.toSet(), names);
    expect(_golden.keys.toSet(), names);
    expect({
      for (final f in Directory('assets/athlete').listSync())
        f.uri.pathSegments.last,
    }, {
      'athlete_emblems.json',
      for (final n in names) '$n.osat',
    });
  });

  test('size rows by width', () {
    expect(spec.sizeFor(200), same(spec.large));
    expect(spec.sizeFor(140), same(spec.large));
    expect(spec.sizeFor(72), same(spec.medium));
    expect(spec.sizeFor(40), same(spec.small));
    expect(spec.sizeFor(24), same(spec.tiny));
  });

  for (final MapEntry(key: name, value: (points, rows)) in _golden.entries) {
    test('$name matches the reference', () {
      final model = EmblemModel.decode(
          File('assets/athlete/$name.osat').readAsBytesSync(), spec);
      expect(model.length, points);
      for (final (large, yaw, dots, x, y, r, cuts) in rows) {
        final why = '$name ${large ? 'large' : 'medium'} yaw $yaw';
        final d = EmblemSampler(model, large ? spec.large : spec.medium)
            .dots(yaw, 0);
        double sum(int k) {
          var s = 0.0;
          for (var i = 0; i < d.length; i++) {
            s += d.xyr[i * 3 + k];
          }
          return s;
        }

        // Half a percent: the reference works in 32 bits.
        expect(d.length, closeTo(dots, dots * .005), reason: why);
        expect(sum(0), closeTo(x, x * .005), reason: '$why, x');
        expect(sum(1), closeTo(y, y * .005), reason: '$why, y');
        expect(sum(2), closeTo(r, r * .005), reason: '$why, r');
        final cut = d.cutsRim.take(d.length).where((c) => c == 1).length;
        expect(cut, closeTo(cuts, 2), reason: '$why, rim');
      }
    });
  }

  test('a file that is not an emblem is refused', () {
    expect(() => EmblemModel.decode(
            Uint8List.fromList(zlib.encode([1, 2, 3, 4, 5, 6, 7, 8])), spec),
        throwsFormatException);
  });
}
