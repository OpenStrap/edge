import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/ed2a_recalc_fixture.dart';

void main() {
  setUpAll(edInit);
  setUp(() => edFresh('hr_gate_prune_guard.db'));
  tearDown(() async {
    await edDrop();
    databaseFactory = databaseFactoryFfi;
  });

  test('a prune cut plus a rejected tail is not read as a pre-bounds trace',
      () async {
    final s = edStart;
    await LocalDb.putSession({
      'id': 'cut',
      'start_ts': s,
      'end_ts': s + 600,
      'type': 'run',
      'status': 'done',
      'duration_min': 10,
      'source': 'manual',
      'avg_hr': 150,
      'max_hr': 170,
      'strain': 10.0,
      'trace_json': '{"hr":[],"trace_seconds":500}',
      'trace_samples': 500,
      'created_at': s * 1000,
    });
    // post-bounds trace of 500 plausible seconds; the prune took the first 100
    // and 100 rejected seconds sit at the end of the window
    await edRows(s + 100, s + 500, id: 'b', hr: 120);
    await edRows(s + 500, s + 600, id: 'b', hr: 240);
    final repo = LocalRepositoryImpl(getProfileMap: () => {'age': 30});
    await repo.getWorkout('cut');
    final r = (await LocalDb.session('cut'))!;
    expect(r['trace_json'], contains('"trace_seconds":500'));
    expect(r['strain'], 10.0);
  });
}
