import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// A voice-host request that failed in a way the caller should treat as
/// "could not download": bad status, redirect, too large.
class VoiceHttpException implements Exception {
  final String message;
  VoiceHttpException(this.message);
  @override
  String toString() => 'VoiceHttpException: $message';
}

/// GET that never follows a redirect, so a response from the voice host
/// cannot send the phone to another host. Anything but 200 throws.
Future<http.StreamedResponse> voiceGet(http.Client c, Uri u, Duration timeout) async {
  if (u.scheme != 'https') throw VoiceHttpException('not https');
  final req = http.Request('GET', u)..followRedirects = false;
  final res = await c.send(req).timeout(timeout);
  if (res.statusCode != 200) {
    unawaited(res.stream.drain<void>().catchError((_) {}));
    throw VoiceHttpException(res.isRedirect || (res.statusCode >= 300 && res.statusCode < 400)
        ? 'redirect refused'
        : 'status ${res.statusCode}');
  }
  return res;
}

/// [s] with a per-read timeout and an overall deadline: a host that drips a
/// byte every few seconds passes the first and still hits the second.
Stream<List<int>> voiceBounded(Stream<List<int>> s, Duration perRead, Duration overall,
    [Stopwatch? clock]) async* {
  final sw = clock ?? (Stopwatch()..start());
  final it = StreamIterator(s);
  try {
    while (true) {
      final left = overall - sw.elapsed;
      if (left <= Duration.zero) throw TimeoutException('overall deadline', overall);
      if (!await it.moveNext().timeout(left < perRead ? left : perRead)) break;
      yield it.current;
    }
  } finally {
    unawaited(it.cancel().catchError((_) {}));
  }
}

/// Body of [u], read with a hard cap: stops as soon as [maxBytes] is passed or
/// [overall] has elapsed for the whole request, headers and body together.
Future<Uint8List> voiceGetBytes(http.Client c, Uri u,
    {required int maxBytes,
    required Duration timeout,
    Duration overall = const Duration(seconds: 60)}) async {
  final sw = Stopwatch()..start();
  final res = await voiceGet(c, u, timeout < overall ? timeout : overall);
  final len = res.contentLength;
  if (len != null && len > maxBytes) throw VoiceHttpException('response too large');
  final out = BytesBuilder(copy: false);
  await for (final chunk in voiceBounded(res.stream, timeout, overall, sw)) {
    out.add(chunk);
    if (out.length > maxBytes) throw VoiceHttpException('response too large');
  }
  return out.takeBytes();
}
