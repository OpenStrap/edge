import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:openstrap_edge/cloud/companion_client.dart';

class _HangingClient extends http.BaseClient {
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      Completer<http.StreamedResponse>().future;

  @override
  void close() => closed = true;
}

void main() {
  setUp(() => CompanionClient.overrideUrl = 'https://example.com');
  tearDown(() => CompanionClient.overrideUrl = null);

  test('a large database gets longer than a minute, then is really aborted', () {
    final client = _HangingClient();
    bool? ok;
    fakeAsync((async) {
      http.runWithClient(() {
        CompanionClient.uploadHealthDb(
          deviceId: 'd',
          gzBytes: Uint8List(10 * 1024 * 1024),
        ).then((v) => ok = v);
      }, () => client);
      async.elapse(const Duration(minutes: 3));
      expect(ok, isNull);
      expect(client.closed, isFalse);
      async.elapse(const Duration(minutes: 5));
      expect(ok, isFalse);
      expect(client.closed, isTrue);
    });
  });
}
