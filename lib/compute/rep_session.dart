// Turns the live accelerometer stream into finished sets, using analytics'
// countRepSets (an ESTIMATE; see its header). No Flutter imports.

import 'package:openstrap_analytics/onehz.dart' show RepSet, countRepSets;

/// One counting window: from [reset] until the set is logged or the exercise
/// changes. Samples go in as they arrive; each finished set comes out once.
class RepSession {
  RepSession({this.hz = 100});

  /// Nominal sample rate of the stream.
  final double hz;

  static const _keepS = 180; // rolling buffer
  static const _quietS = 4.5; // past the counter's merge gap: the set is over
  static const _gapMs = 3000; // a longer silence means samples are missing

  final _x = <double>[], _y = <double>[], _z = <double>[];
  int _dropped = 0; // samples trimmed off the front of the buffer
  int _sinceRun = 0;
  int? _lastMs;
  double _reportedEndS = 0; // on the stream clock, since reset

  void reset() {
    _x.clear();
    _y.clear();
    _z.clear();
    _dropped = 0;
    _sinceRun = 0;
    _lastMs = null;
    _reportedEndS = 0;
  }

  /// Feed samples in g. [nowMs] (arrival time) lets a dropout discard the
  /// half-received set. Returns a set the first time it is seen finished.
  RepSet? add(List<double> x, List<double> y, List<double> z, {int? nowMs}) {
    if (nowMs != null) {
      if (_lastMs != null && nowMs - _lastMs! > _gapMs) reset();
      _lastMs = nowMs;
    }
    if (y.length != x.length || z.length != x.length) return null;
    _x.addAll(x);
    _y.addAll(y);
    _z.addAll(z);
    final over = _x.length - (_keepS * hz).round();
    if (over > 0) {
      _x.removeRange(0, over);
      _y.removeRange(0, over);
      _z.removeRange(0, over);
      _dropped += over;
    }
    _sinceRun += x.length;
    if (_sinceRun < hz) return null; // at most about once a second
    _sinceRun = 0;

    final startS = _dropped / hz, nowS = startS + _x.length / hz;
    RepSet? found;
    for (final s in countRepSets(_x, _y, _z, hz: hz)) {
      // A set cut off by the buffer's front would count short.
      if (_dropped > 0 && s.startS < 1) continue;
      final from = startS + s.startS, to = startS + s.endS;
      if (from >= _reportedEndS && to + _quietS <= nowS) {
        _reportedEndS = to;
        found = s;
      }
    }
    return found;
  }
}
