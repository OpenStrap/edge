/// Why a section is reading. Only [Reading.load] records it; screens name it.
enum LoadCause {
  initial, day, range, filter, retry, pullToRefresh, sync,
  background, lifecycle, timer, dependencies, reveal;

  /// The wearer asked for this read (Q-1): it may show placeholders.
  bool get requested => switch (this) {
    day || range || filter || retry || pullToRefresh || sync => true,
    _ => false,
  };
}

abstract final class LoadingPolicy {
  /// Everything-quiet experiment (Q-1): after the first accepted read, no read
  /// shows placeholders. Off by default; an owner comparison decides.
  static const quietAfterFirstLoad = bool.fromEnvironment('quietAfterFirstLoad');

  /// The single masking rule. A read may draw placeholders only when nothing of
  /// its query is on screen, or the wearer asked for it.
  static bool mask({required LoadCause cause, required bool shown,
      bool quiet = false}) =>
    !quiet && (!shown || cause.requested);
}
