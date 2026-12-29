// The note about a changed athlete type: silent the first time, once per
// change, never on a missing axis, and still owed after quiet hours.
//
// No sqlite factory is registered, so FiredKeyStore runs on its preferences
// fallback, as in notification_dedupe_test.dart.
import 'dart:async';

import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/athlete_type.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/athlete_type_text.dart';
import 'package:openstrap_edge/l10n/display_text.dart';
import 'package:openstrap_edge/notify/athlete_type_watch.dart';
import 'package:openstrap_edge/notify/notification_center.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/tap_router.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _man20 = <String, dynamic>{'age': 20, 'sex': 'm'};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final center = NotificationCenter.instance;
  final original = center.presentSink;
  final shown = <NotificationEvent>[];

  Future<void> start([Map<String, Object> prefs = const {}]) async {
    SharedPreferences.setMockInitialValues(
        {'notif_quiet_enabled': false, ...prefs});
    await Prefs.reload();
  }

  setUp(() {
    shown.clear();
    center.presentSink = (e, {bool allowPermissionPrompt = true}) async {
      shown.add(e);
      return true;
    };
  });
  tearDown(() => center.presentSink = original);

  /// One check with the readings a real load would return.
  Future<bool> check({double? hrr = 25, double drift = 2}) =>
      checkAthleteTypeChange(_man20, load: () async {
        final prefs = await SharedPreferences.getInstance();
        return AthleteReadings(
          vo2max: 60,
          hrrBpm: hrr,
          hrrCount: hrr == null ? 0 : 3,
          driftPct: drift,
          driftCount: 3,
          previous:
              AthleteType.fromSides(prefs.getString(kAthleteTypeSidesKey)),
        );
      });

  Future<String?> stored(String key) async =>
      (await SharedPreferences.getInstance()).getString(key);

  test('the first type is stored silently, and the same type stays silent',
      () async {
    await start();
    expect(await check(), isFalse);
    expect(await stored(kAthleteTypeSidesKey), 'HHH');
    expect(await check(), isFalse);
    expect(shown, isEmpty);
  });

  test('a change is told once, with both names and the new line', () async {
    await start();
    await check();
    expect(await check(drift: 9), isTrue);
    expect(await check(drift: 9), isFalse);
    expect(shown, hasLength(1));
    expect(shown.single.title, 'Your athlete type changed');
    expect(
        shown.single.body,
        'Gladiator to Raider. High power and fast regen; endurance has room '
        'to grow.');
    expect(shown.single.route, kRouteAthleteType);
    expect(await stored(kAthleteTypeSidesKey), 'HHL');
  });

  test('a reading inside the margin is not a change', () async {
    await start();
    await check();
    expect(await check(drift: 5.4), isFalse);
    expect(shown, isEmpty);
    expect(await stored(kAthleteTypeSidesKey), 'HHH');
  });

  test('going back and changing again is a new change, on the same day too',
      () async {
    await start();
    await check();
    await check(drift: 9);
    await check();
    await check(drift: 9);
    expect(shown.map((e) => e.body.split('.').first),
        ['Gladiator to Raider', 'Raider to Gladiator', 'Gladiator to Raider']);
  });

  test('a note whose told type was never stored is not shown again', () async {
    await start();
    await check();
    final before = (await stored(kAthleteTypeToldKey))!;
    await check(drift: 9);
    final after = await stored(kAthleteTypeToldKey);
    // As if the write after the note had failed.
    await (await SharedPreferences.getInstance())
        .setString(kAthleteTypeToldKey, before);
    expect(await check(drift: 9), isFalse);
    expect(shown, hasLength(1));
    expect(await stored(kAthleteTypeToldKey), after);
  });

  test('two checks at once: one note', () async {
    await start({kAthleteTypeSidesKey: 'HHH', kAthleteTypeToldKey: 'HHH:1'});
    final both = await Future.wait([check(drift: 9), check(drift: 9)]);
    expect(both, [true, false]);
    await pumpEventQueue(); // the second one's turn
    expect(shown, hasLength(1));
    expect(await check(), isTrue, reason: 'the next check runs again');
  });

  test('a change that lands during a check is told by the one after it',
      () async {
    await start();
    await check();
    final hold = Completer<void>();
    final first = checkAthleteTypeChange(_man20, load: () async {
      await hold.future;
      return const AthleteReadings(
          vo2max: 60, hrrBpm: 25, hrrCount: 3, driftPct: 2, driftCount: 3,
          previous: AthleteType.gladiator);
    });
    // Asked for while the first still waits on what it read earlier.
    expect(await check(drift: 9), isFalse);
    hold.complete();
    expect(await first, isFalse);
    await pumpEventQueue();
    expect(shown.single.body, startsWith('Gladiator to Raider'));
  });

  test('a reset during the check: nothing shown, nothing written', () async {
    await start({kAthleteTypeSidesKey: 'HHH', kAthleteTypeToldKey: 'HHH:1'});
    final fired = await checkAthleteTypeChange(_man20, load: () async {
      ResetGate.enter();
      await (await SharedPreferences.getInstance()).clear();
      ResetGate.leave();
      return const AthleteReadings(
          vo2max: 60, hrrBpm: 25, hrrCount: 3, driftPct: 9, driftCount: 3);
    });
    expect(fired, isFalse);
    expect(shown, isEmpty);
    expect(await stored(kAthleteTypeSidesKey), isNull);
    expect(await stored(kAthleteTypeToldKey), isNull);
  });

  test('a missing axis tells nothing and keeps what is stored', () async {
    await start();
    await check();
    expect(await check(hrr: null, drift: 9), isFalse);
    expect(shown, isEmpty);
    expect(await stored(kAthleteTypeSidesKey), 'HHH');
  });

  test('held back by quiet hours: the type moves on, the note is still owed',
      () async {
    await start({
      'notif_quiet_enabled': true,
      'notif_quiet_start': 0,
      'notif_quiet_end': 1440,
    });
    await check();
    expect(await check(drift: 9), isFalse);
    expect(await stored(kAthleteTypeSidesKey), 'HHL');
    await (await SharedPreferences.getInstance())
        .setBool('notif_quiet_enabled', false);
    expect(await check(drift: 9), isTrue);
    expect(shown.single.body, startsWith('Gladiator to Raider. '));
  });

  test('with the switch off a change is followed and never told later',
      () async {
    await start({'notif_recovery': false});
    await check();
    await check(drift: 9);
    await (await SharedPreferences.getInstance())
        .setBool('notif_recovery', true);
    expect(await check(drift: 9), isFalse);
    expect(shown, isEmpty);
  });

  test('Vitals only does nothing at all', () async {
    await start({Prefs.vitalsOnly: true});
    expect(await check(), isFalse);
    expect(await stored(kAthleteTypeSidesKey), isNull);
  });

  test('Vitals only turned on while the check runs withdraws the note',
      () async {
    await start({kAthleteTypeSidesKey: 'HHH', kAthleteTypeToldKey: 'HHH'});
    final fired = await checkAthleteTypeChange(_man20, load: () async {
      await (await SharedPreferences.getInstance())
          .setBool(Prefs.vitalsOnly, true);
      return const AthleteReadings(
          vo2max: 60, hrrBpm: 25, hrrCount: 3, driftPct: 9, driftCount: 3);
    });
    expect(fired, isFalse);
    expect(shown, isEmpty);
    expect(await stored(kAthleteTypeToldKey), 'HHH');
  });

  test('a failed read is logged, not told', () async {
    await start({kAthleteTypeSidesKey: 'HHH', kAthleteTypeToldKey: 'HHH'});
    final log = <String>[];
    expect(
        await checkAthleteTypeChange(_man20,
            log: log.add, load: () async => throw StateError('no database')),
        isFalse);
    expect(shown, isEmpty);
    expect(log.single, contains('no database'));
  });

  test('the note is allowed out only on its own route, and opens the screen',
      () {
    NotificationEvent e(String route) => NotificationEvent(
        dedupeKey: 'k',
        category: NotifCategory.recovery,
        title: 't',
        body: 'b',
        date: '2026-12-24',
        route: route);
    expect(classOf(e(kRouteAthleteType)), NotifClass.prompt);
    expect(classOf(e('/heart')), isNull);
    expect(resolveTapRoute(kRouteAthleteType).screen, kRouteAthleteType);
  });

  test('every change is translated, title and line included', () {
    for (final code in ['de', 'es', 'fr', 'hi', 'it', 'pt', 'ru', 'th', 'zh']) {
      final l = lookupAppLocalizations(Locale(code));
      expect(localizedNotificationText(l, 'Your athlete type changed'),
          l.atypeChangedTitle);
      for (final to in AthleteType.values) {
        final from =
            to == AthleteType.gladiator ? AthleteType.raider : AthleteType.gladiator;
        expect(
            localizedNotificationText(l, athleteTypeChangeBody(from, to)),
            l.atypeChangedBody(from.label, to.label, athleteTypeLine(l, to)));
      }
    }
  });
}
