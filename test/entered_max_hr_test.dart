// Strain, zones, calories and workout detection sat on 208 − 0.7·age, which is
// about 10 bpm out either way, and a user who knows their own maximum had no way
// to say so. `max_hr` on the profile now replaces the age line everywhere.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/hr_max.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart' show zonesWhy;
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

const _dayId = '2025-06-16';
final _start = DateTime(2025, 6, 16, 6).millisecondsSinceEpoch ~/ 1000;

Profile _profile([int? maxHr]) => Profile.fromMap({
      'age': 30,
      'weight_kg': 75,
      'height_cm': 178,
      'sex': 'm',
      'resting_hr': 55,
      'max_hr': ?maxHr,
    });

Future<Map> _derive(Profile profile) async {
  await DerivationEngine().runDays(profile, {_dayId}, force: true);
  final row = await LocalDb.dayResult(_dayId);
  return jsonDecode(row!['payload_json'] as String) as Map;
}

void main() {
  group('the ceiling', () {
    test('an entered maximum beats the age line, and needs no age', () {
      expect(estimatedMaxHr(30, 'gen4'), 187);
      expect(estimatedMaxHr(30, 'gen4', entered: 172), 172);
      expect(estimatedMaxHr(null, 'gen4', entered: 201), 201);
    });

    test('a typo is not a maximum', () {
      for (final bad in [0, 60, 99, 99.6, 220.4, 221, 1990]) {
        expect(enteredMaxHrFromProfile({'max_hr': bad}), isNull, reason: '$bad');
        expect(estimatedMaxHr(30, 'gen4', entered: bad), 187, reason: '$bad');
      }
      expect(enteredMaxHrFromProfile({'max_hr': '180'}), isNull);
    });

    test('zones say where they came from', () {
      final z = trainingZones(age: 30, deviceFamily: 'gen4', enteredMaxHr: 200)!;
      expect(z.source, 'entered');
      expect(z.zones.last.lower, closeTo(180, 0.01));
      expect(zonesWhy(z.source, z.maxHr), contains('you entered (200 bpm)'));
    });

    test('a higher measured heart rate still wins, a lower one does not', () {
      expect(
          trainingZones(
                  age: 30,
                  deviceFamily: 'gen4',
                  enteredMaxHr: 180,
                  observedCeilingBpm: 186)!
              .maxHr,
          186);
      expect(
          trainingZones(
                  age: 30,
                  deviceFamily: 'gen4',
                  enteredMaxHr: 180,
                  observedCeilingBpm: 170)!
              .maxHr,
          180);
    });

    test('the profile carries it to the derive isolate and back', () {
      expect(Profile.fromMap(_profile(201).toMap()).enteredMaxHr, 201);
      expect(_profile().toMap().containsKey('max_hr'), isFalse);
    });
  });

  group('a stored day', () {
    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      LocalDb.dbName = 'entered_max_hr_test.db';
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
      final batch = (await LocalDb.instance).batch();
      // 14 waking hours at 75, moving, with 40 min at 118 from the fourth.
      for (var i = 0; i < 14 * 3600; i++) {
        final rad = (i % 9) * 10.0 * math.pi / 180.0;
        batch.insert('decoded_onehz', {
          'device_id': LocalDb.kPrimaryDeviceId,
          'ts_ms': (_start + i) * 1000,
          'rec_ts': _start + i,
          'counter': i,
          'hr': i >= 4 * 3600 && i < 4 * 3600 + 2400 ? 118 : 75,
          'ax': math.cos(rad),
          'ay': 0.0,
          'az': math.sin(rad),
          'device_family': 'gen5',
        });
      }
      await batch.commit(noResult: true);
      // Strain is priced over the user's own quiet level, from prior days.
      for (var d = 1; d <= 14; d++) {
        await LocalDb.putMetricSeriesValue(
            '2025-06-${d.toString().padLeft(2, '0')}', 'quiet_hrr', 0.12);
      }
    });

    tearDownAll(() async {
      await LocalDb.close();
      final dir = await databaseFactory.getDatabasesPath();
      await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
    });

    test('the intensity chart says why it is empty', () async {
      final zones = await LocalRepositoryImpl(
          getProfileMap: () => {'age': 30, 'max_hr': 200}).getZones();
      expect(zones['source'], 'entered');
      expect(((zones['absent'] as Map)['distribution'] as Map)['note'],
          contains('entered_max_hr'));
    });

    test('strain, zones and detection move with it', () async {
      final byAge = await _derive(_profile());
      expect(byAge['max_hr_used'], 187);
      expect(byAge.containsKey('max_hr_source'), isFalse);
      expect(byAge['zone_source'], 'tanaka');
      // The gate is 55 + 45 % of the reserve: 114 at 187, 120 at 200.
      expect(byAge['workout_suggestions'], hasLength(1));

      final entered = await _derive(_profile(200));
      expect(entered['max_hr_used'], 200);
      expect(entered['max_hr_source'], 'entered');
      expect(entered['zone_source'], 'entered');
      expect(entered['workout_suggestions'], isEmpty);
      final rates = entered['strain_basis']['rates'] as List;
      expect(rates.map((row) => row['bpm']), [130, 150, 170]);

      num strain(Map b) => (b['scalars'] as Map)['strain'] as num;
      expect(strain(entered), lessThan(strain(byAge)));
    });

    test('a finished workout keeps the edges its minutes were cut at',
        () async {
      final db = await LocalDb.instance;
      const from = 4 * 3600, to = from + 2400;
      await db.insert('sessions', {
        'id': 'run',
        'start_ts': _start + from,
        'end_ts': _start + to,
        'type': 'running',
        'status': 'done',
        'source': 'manual',
        'device_family': 'gen5',
        'created_at': _start,
      });
      Future<Map> open([int? maxHr]) => LocalRepositoryImpl(
          getProfileMap: () => _profile(maxHr).toMap()).getWorkout('run');
      Object? source(Map w) => ((w['zone_bands'] as List).last as Map)['source'];

      expect(source(await open()), 'tanaka');
      final entered = await open(200);
      expect(source(entered), 'entered');
      // The recording ages out; what was stored is all there is.
      await db.delete('decoded_onehz',
          where: 'rec_ts BETWEEN ? AND ?',
          whereArgs: [_start + from, _start + to]);
      final later = await open(200);
      expect(source(later), 'entered');
      expect(later['zone_min'], entered['zone_min']);
    });
  });

  group('Edit profile', () {
    Future<void> pump(WidgetTester t, Widget w) async {
      t.view.physicalSize = const Size(1200, 3600);
      t.view.devicePixelRatio = 2;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(theme: buildTheme(Brightness.light), home: w));
      await t.pumpAndSettle();
    }

    testWidgets('reaches the stored profile, and so does clearing it',
        (t) async {
      SharedPreferences.setMockInitialValues({});
      final app = AppState.forTesting();
      addTearDown(app.dispose);
      app.user = {'sex': 'm', 'age': 34, 'max_hr': 191};
      Widget screen() => MultiProvider(providers: [
            ChangeNotifierProvider<AppState>.value(value: app),
            ChangeNotifierProvider<UnitsController>.value(
                value: UnitsController.seed(UnitSystem.metric)),
          ], child: EditProfile(key: UniqueKey()));
      await pump(t, screen());
      await t.enterText(find.widgetWithText(TextField, '191'), '186');
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      expect(app.user!['max_hr'], 186);

      await pump(t, screen());
      await t.enterText(find.widgetWithText(TextField, '186'), '');
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      expect(app.user!['max_hr'], isNull);
    });

    testWidgets('saves it, and clearing the field removes it', (t) async {
      Map<String, dynamic>? saved;
      await pump(
          t,
          EditProfileView(
              initial: const {'sex': 'm', 'age': 34, 'max_hr': 191},
              onSave: (f) async => saved = f));
      await t.enterText(find.widgetWithText(TextField, '191'), '186');
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      expect(saved?['max_hr'], 186);

      await t.enterText(find.widgetWithText(TextField, '186'), '');
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      expect(saved!.containsKey('max_hr'), isTrue);
      expect(saved!['max_hr'], isNull);
    });

    testWidgets('refuses an impossible one', (t) async {
      Map<String, dynamic>? saved;
      await pump(
          t,
          EditProfileView(
              initial: const {'sex': 'm', 'age': 34, 'max_hr': 191},
              onSave: (f) async => saved = f));
      await t.enterText(find.widgetWithText(TextField, '191'), '1910');
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      expect(saved, isNull);
      expect(find.textContaining('out of range'), findsOneWidget);
    });
  });
}
