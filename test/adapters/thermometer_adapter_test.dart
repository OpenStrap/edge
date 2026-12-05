// The Health Thermometer session over a [ReplayBandLink]: what it writes to
// the thermometer, and that a reading survives the session window cancelling
// the generator before the thermometer goes quiet.

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/adapter.dart';
import 'package:openstrap_edge/ble/adapters/thermometer.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';

/// 36.52 °C, flags 0x00 (Celsius, no stamp, no site).
const List<int> kReading = <int>[0x00, 0x44, 0x0E, 0x00, 0xFE];

Future<void> _settle([int turns = 20]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test('writes the clock only, never a Measurement Interval', () async {
    final link = ReplayBandLink();
    final adapter = ThermometerAdapter(
      nowSeconds: () => 1_800_000_000,
      firstWait: const Duration(milliseconds: 50),
    );
    await adapter.run(link).toList();
    expect(link.writes.map((w) => w.$1), [kCurrentTimeChar]);
  });

  test(
    'a reading is yielded on arrival, before the thermometer goes quiet',
    () async {
      final link = ReplayBandLink();
      final adapter = ThermometerAdapter(
        nowSeconds: () => 1_800_000_000,
        quiet: const Duration(minutes: 1),
      );
      final events = <BandEvent>[];
      final sub = adapter.run(link).listen(events.add);
      await _settle();
      link.feed(kHtpTemperatureMeasurement, kReading, atSec: 1_800_000_000);
      await _settle();
      // Already delivered, long before `quiet` elapses: the session window can
      // end the run here and the reading is still the host's.
      final rows = [
        for (final e in events.whereType<VendorScalars>()) ...e.rows,
      ];
      expect(rows.single.value, 36.52);
      expect(events.whereType<SampleBatch>().single.raw, hasLength(1));
      // The host's teardown: close the link, then cancel.
      await link.close();
      await sub.cancel();
    },
  );

  // flags 0x02 (stamp present), 36.52 C, then year/month/day/h/m/s.
  List<int> stamped(List<int> ts) => [0x02, 0x44, 0x0E, 0x00, 0xFE, ...ts];
  const y2000 = [0xD0, 0x07, 1, 1, 0, 0, 0];
  const y2040 = [0x08, 0x08, 1, 1, 0, 0, 0];
  const y2026 = [0xEA, 0x07, 12, 1, 12, 0, 0];

  Future<List<BandEvent>> runAll(bool writeOk, List<int> frame) async {
    final link = ReplayBandLink()..writeSucceeds = writeOk;
    final adapter = ThermometerAdapter(
      nowSeconds: () => 1_800_000_000,
      quiet: const Duration(minutes: 1),
    );
    final events = <BandEvent>[];
    final sub = adapter.run(link).listen(events.add);
    await _settle();
    link.feed(kHtpTemperatureMeasurement, frame, atSec: 1_800_000_000);
    await _settle();
    await link.close();
    await sub.cancel();
    return events;
  }

  Future<List<VendorScalars>> run(bool writeOk, List<int> frame) async =>
      (await runAll(writeOk, frame)).whereType<VendorScalars>().toList();

  test(
    'a stored reading stamped before the clock was set is dropped',
    () async {
      expect(await run(true, stamped(y2000)), isEmpty);
    },
  );

  test('a zeroed stamp is dropped when the clock is set', () async {
    expect(await run(true, stamped(List.filled(7, 0))), isEmpty);
  });

  test('a failed clock write keeps the arrival fallback', () async {
    final rows = await run(false, stamped(y2000));
    expect(
      rows.single.rows.single.at.millisecondsSinceEpoch ~/ 1000,
      1_800_000_000,
    );
  });

  test('a plausible stamp is kept at that stamp', () async {
    final rows = await run(true, stamped(y2026));
    expect(rows.single.rows.single.at, DateTime(2026, 12, 1, 12));
  });

  test('a stamp over a day ahead is dropped when the clock is set', () async {
    expect(await run(true, stamped(y2040)), isEmpty);
  });

  test('an unstamped reading keeps arrival time with the clock set', () async {
    final rows = await run(true, kReading);
    expect(
      rows.single.rows.single.at.millisecondsSinceEpoch ~/ 1000,
      1_800_000_000,
    );
  });

  test('a dropped reading still emits its raw frame', () async {
    final events = await runAll(true, stamped(y2000));
    expect(events.whereType<VendorScalars>(), isEmpty);
    expect(events.whereType<SampleBatch>().single.raw, hasLength(1));
  });
}
