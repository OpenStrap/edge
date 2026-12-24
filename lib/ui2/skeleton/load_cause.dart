/// Why a screen's load model started a read. Event handlers call the model,
/// and the model names the cause where the read starts.
enum LoadCause {
  initial, day, range, filter, retry, pullToRefresh, sync,
  background, lifecycle, timer, dependencies;

  /// The wearer asked for this read, so it may show placeholders. A Sync
  /// only brings new data in, so it reads like a background read and leaves
  /// the values on screen.
  bool get requested => switch (this) {
    day || range || filter || retry || pullToRefresh => true,
    _ => false,
  };
}

abstract final class LoadingPolicy {
  /// Quiet after the first load: once a section has an accepted value, no
  /// read shows placeholders over it. Off by default.
  static const quietAfterFirstLoad = bool.fromEnvironment('quietAfterFirstLoad');

  /// The single masking rule. A read may draw placeholders only when nothing
  /// about the same thing is on screen, or the wearer asked for it.
  static bool mask({required LoadCause cause, required bool shown,
      bool quiet = false}) =>
    !quiet && (!shown || cause.requested);
}
