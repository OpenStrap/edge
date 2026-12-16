import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/activity/zones.dart';
import 'package:openstrap_edge/ui2/screens/beats.dart';
import 'package:openstrap_edge/ui2/screens/circadian_detail.dart';
import 'package:openstrap_edge/ui2/screens/day_steps.dart';
import 'package:openstrap_edge/ui2/screens/investigate.dart';
import 'package:openstrap_edge/ui2/screens/metric_detail.dart';
import 'package:openstrap_edge/ui2/screens/naps.dart';
import 'package:openstrap_edge/ui2/screens/readiness_detail.dart';
import 'package:openstrap_edge/ui2/screens/what_changed.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Held extends LocalRepository {
  final gate = Completer<void>();
  int reads = 0;

  Future<Never> _read() async {
    reads++;
    await gate.future;
    throw StateError('database locked');
  }

  @override
  Future<List<String>> availableDays() => _read();

  @override
  Future<Map<String, dynamic>> getToday() => _read();

  @override
  Future<Map<String, dynamic>> getZones() => _read();

  @override
  Future<Map<String, dynamic>> getInsights() => _read();

  @override
  Future<Map<String, dynamic>> getChart(
    String metric, {
    int? from,
    int? to,
    Set<String> signals = const {},
  }) => _read();
}

void main() {
  for (final screen in const <Widget>[
    Beats(),
    DayStepsDetail(),
    Investigate('hrv'),
    WhatChangedScreen(),
    ReadinessDetail(),
    CircadianDetail(),
    ZonesDetail(),
    MetricDetail('hrv'),
    NapsScreen(),
  ]) {
    // why: an unread history must not announce absence or offer a retry.
    // catches: skipping the mask or leaving it over a failed read.
    testWidgets(
      '${screen.runtimeType} announces loading until retry is possible',
      (t) async {
        SharedPreferences.setMockInitialValues({});
        final repo = _Held();
        final app = AppState.forTesting()..repo = repo;
        addTearDown(app.dispose);
        await t.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.light),
            home: ChangeNotifierProvider<AppState>.value(
              value: app,
              child: screen,
            ),
          ),
        );
        await t.pump(const Duration(seconds: 1));
        expect(repo.reads, 1);
        expect(find.bySemanticsLabel('Loading'), findsOneWidget);
        expect(find.text('Try again'), findsNothing);
        repo.gate.complete();
        await t.pumpAndSettle();
        expect(find.bySemanticsLabel('Loading'), findsNothing);
        expect(find.text('Try again').hitTestable(), findsOneWidget);
      },
    );
  }
}
