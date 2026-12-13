import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/notify/battery_usage.dart';
import 'package:openstrap_edge/ui2/profile/battery_usage.dart';
import 'support/pair_ui_support.dart';

void main() {
  // why: freshness and continuity boundaries must discriminate inclusive coverage from one unsupported second.
  test(
    'freshness and gap limits include the boundary and exclude the next second',
    () {
      final now = DateTime.utc(2026, 12, 13, 18);
      final n = now.millisecondsSinceEpoch ~/ 1000;
      List<Map<String, dynamic>> rows(int age, int gap) => [
        for (var i = 0; i < 5; i++)
          {
            'ts': n - age - i * gap,
            'battery_pct': 72.0 + i * 2,
            'charging': 0,
            'physical_band_id': 'BANDA17',
            'firmware_version': '50.1.3',
          },
      ];
      for (final (age, gap, usable) in [
        (1800, 3600, true),
        (1801, 3600, false),
        (0, 7200, true),
        (0, 7201, false),
      ]) {
        expect(
          forecastBatteryUsage(
            rows: rows(age, gap),
            physicalBandId: 'BANDA17',
            now: now,
          ).isUsable,
          usable,
          reason: 'age=$age gap=$gap',
        );
      }
    },
  );
  // why: extra test prevents obsolete physical-band/range requests showing another band's battery or overwriting retry state.
  testWidgets(
    'actual reader owner rejects obsolete band and range completions',
    (t) async {
      final pending =
          <(BatteryUsageQuery, Completer<List<Map<String, dynamic>>>)>[];
      Future<List<Map<String, dynamic>>> read(BatteryUsageQuery q) {
        final c = Completer<List<Map<String, dynamic>>>();
        pending.add((q, c));
        return c.future;
      }

      String band = 'BANDA17';
      late StateSetter update;
      await pumpPair(
        t,
        StatefulBuilder(
          builder: (c, set) {
            update = set;
            return BatteryUsageScreen(physicalBandId: band, read: read);
          },
        ),
        settle: false,
      );
      expect(pending.single.$1.band, 'BANDA17');
      update(() => band = 'BANDB29');
      await t.pump();
      expect(pending.last.$1.band, 'BANDB29');
      final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      pending.last.$2.complete([
        {
          'ts': ts,
          'battery_pct': 37.0,
          'charging': null,
          'physical_band_id': 'BANDB29',
        },
      ]);
      await t.pumpAndSettle();
      expect(find.text('37%'), findsOneWidget);
      pending.first.$2.complete([
        {
          'ts': ts,
          'battery_pct': 91.0,
          'charging': 0,
          'physical_band_id': 'BANDA17',
        },
      ]);
      await t.pumpAndSettle();
      expect(find.text('37%'), findsOneWidget);
      expect(find.text('91%'), findsNothing);
      await t.scrollUntilVisible(
        find.byType(DropdownButton<int>),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await t.pumpAndSettle();
      await t.tap(find.byType(DropdownButton<int>));
      await t.pumpAndSettle();
      await t.tap(find.text('Last 7 days').last);
      await t.pumpAndSettle();
      expect(pending.last.$1.to - pending.last.$1.from, 7 * 86400);
      pending.last.$2.completeError(StateError('read refused'));
      await t.pumpAndSettle();
      await t.scrollUntilVisible(
        find.text('Retry'),
        -300,
        scrollable: find.byType(Scrollable).first,
      );
      await t.pumpAndSettle();
      await Scrollable.ensureVisible(
        t.element(find.text('Retry')),
        alignment: 0.5,
      );
      await t.pumpAndSettle();
      expect(find.text('Retry'), findsOneWidget);
      expect(t.getCenter(find.text('Retry')).dy, greaterThan(60));
      expect(find.text('37%'), findsNothing);
      await t.tap(find.text('Retry'));
      await t.pump();
      expect(pending, hasLength(4));
      pending.last.$2.complete([]);
      await t.pumpAndSettle();
      expect(find.text('No recent reading'), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );
  // why: extra test prevents unsupported firmware associations; unknown evidence must remain inspectable without becoming comparison coverage.
  test(
    'firmware comparison excludes unknown periods and starts at the observed boundary',
    () {
      final now = DateTime.utc(2026, 12, 13, 18).millisecondsSinceEpoch ~/ 1000;
      final rows = <Map<String, dynamic>>[
        for (var h = 14; h >= 0; h--)
          {
            'ts': now - h * 3600,
            'battery_pct': 72.0 + h * 2,
            'charging': 0,
            'physical_band_id': 'BANDA17',
            'source': 'accepted_event',
            'timestamp_domain': 'strap_utc',
            'firmware_version': h >= 10
                ? '50.1.3'
                : h >= 5
                ? '50.99.7'
                : '50.2.4',
            'firmware_observed_at': h >= 10
                ? now - 15 * 3600
                : h >= 5
                ? null
                : now - 4 * 3600 + 1,
          },
      ];
      final windows = firmwareBatteryUsage(
        rows: rows,
        physicalBandId: 'BANDA17',
      );
      expect(
        rows.where((r) => r['firmware_version'] == '50.99.7'),
        hasLength(5),
      );
      expect(windows.map((w) => w.firmware).toList(), ['50.2.4', '50.1.3']);
      expect(windows.first.forecast.samplesUsed, 4);
      expect(windows.first.forecast.spanUsed, const Duration(hours: 3));
      expect(windows.first.forecast.drainPctPerHour, 2.0);
      expect(windows.last.forecast.samplesUsed, 5);
      expect(windows.last.forecast.spanUsed, const Duration(hours: 4));
      expect(windows.last.forecast.drainPctPerHour, 2.0);
    },
  );
  // why: extra test witnesses actual expiry refresh; a page left open cannot retain a current estimate indefinitely.
  testWidgets(
    'freshness expiry invokes the real reader owner again and disposal cancels it',
    (t) async {
      var reads = 0;
      await pumpPair(
        t,
        BatteryUsageScreen(
          physicalBandId: 'BANDA17',
          read: (_) async {
            reads++;
            return [
              {
                'ts': DateTime.now().millisecondsSinceEpoch ~/ 1000,
                'battery_pct': 47.0,
                'charging': 0,
                'physical_band_id': 'BANDA17',
                'source': 'accepted_poll',
              },
            ];
          },
        ),
      );
      expect(reads, 1);
      await t.pump(const Duration(minutes: 30, seconds: 1));
      await t.pumpAndSettle();
      expect(reads, 2);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(hours: 1));
      expect(reads, 2);
    },
  );
  // why: extra test keeps an all-zero pairing serial from becoming focused-report identity through the read owner.
  testWidgets(
    'unusable pairing serial queries explicitly unattributed history',
    (t) async {
      BatteryUsageQuery? query;
      await pumpPair(
        t,
        BatteryUsageScreen(
          physicalBandId: '0000000000',
          read: (q) async {
            query = q;
            return [];
          },
        ),
      );
      expect(query, isNotNull);
      expect(query!.band, isNull);
      expect(find.text('Unattributed history'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );
}
