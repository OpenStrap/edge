/// Why a screen's load model started a read. Event handlers call the model,
/// and the model names the cause where the read starts.
enum LoadCause {
  initial, day, range, filter, retry, pullToRefresh, sync,
  background, lifecycle, timer, dependencies;

  /// The wearer asked for this read (Q-1): it may show placeholders.
  bool get requested => switch (this) {
    day || range || filter || retry || pullToRefresh || sync => true,
    _ => false,
  };
}

abstract final class LoadingPolicy {
  /// Section loading: placeholders only for requested reads, quiet unchanged
  /// text, per-figure fades. Off by default upstream; off, screens converted
  /// to ShownScope keep the legacy whole-region refresh.
  static const enabled = bool.fromEnvironment('sectionLoading');

  /// Everything-quiet experiment (Q-1): after the first accepted value, no
  /// read shows placeholders. Off by default; an owner comparison decides.
  static const quietAfterFirstLoad = bool.fromEnvironment('quietAfterFirstLoad');

  /// The single masking rule. A read may draw placeholders only when nothing
  /// about the same thing is on screen, or the wearer asked for it.
  static bool mask({required LoadCause cause, required bool shown,
      bool quiet = false}) =>
    !quiet && (!shown || cause.requested);
}
