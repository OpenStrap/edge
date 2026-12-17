// refreshSensors after dispose must not re-subscribe to the static
// deviceRowChanged stream.

import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';

import 'support/app_state_derive_harness.dart';

const _db = 'openstrap_app_state_refresh_sensors_disposed.db';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() => deriveDbSetUp(_db));
  tearDownAll(() => deriveDbTearDown(_db));
  setUp(deriveDbReset);

  test('refreshSensors after dispose leaves no listener', () async {
    final before = LocalDb.deviceRowChanged.hasListener;
    final app = AppState.forTesting();
    app.dispose();
    await app.refreshSensors();
    expect(LocalDb.deviceRowChanged.hasListener, before);
  });
}
