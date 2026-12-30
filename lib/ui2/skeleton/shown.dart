import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import 'async_section.dart';
import 'load_memory.dart';

export 'load_cause.dart';

// THE APP'S DISPLAY LAYER FOR LOADED VALUES.
//
// Loading and display are separate. Each screen owns one load model: it runs
// that screen's reads, however they are best optimised, and publishes one
// [SectionState] per section, tagged with what the value is about ([About])
// and why it was read ([LoadCause]). That state type is the only shared
// contract between loading and display.
//
// The screen hands its model to [ShownScope] once, at the top. Everything
// about showing a value is decided here: placeholders only for requested
// reads, a 250 + 250 ms fade only when the formatted text changes, the last
// accepted value kept per section and identity (never shown under another
// identity), exact early row counts and remembered row geometry. Leaf widgets
// ([Slow], [Figure], [ReservedRows]) take a section key and their text.
//
// Owner: ShownScope's State owns the accepted values; the load model owns
// requests. Neither reads the other's private state.

/// What a value is about: the section, the local day when the value belongs
/// to one, and every display setting that changes the value's text. Two
/// values may replace each other in place, with a fade, only when equal.
@immutable
final class About {
  /// A value about one local day ([day] is a `YYYY-MM-DD` label).
  About.day(String section, String day, [List<Object> settings = const []])
      : this._(section, day, settings);

  /// A value about no particular day (a review queue, a settings list).
  About.undated(String section, [List<Object> settings = const []])
      : this._(section, null, settings);

  About._(this.section, this.day, List<Object> settings)
      : settings = List.unmodifiable(settings) {
    // A value nobody can name could be shown under the wrong day; refuse it.
    if (section.trim().isEmpty) {
      throw ArgumentError.value(section, 'section', 'must name the section');
    }
    if (day != null && !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(day!)) {
      throw ArgumentError.value(day, 'day', 'must be a YYYY-MM-DD day label');
    }
  }

  final String section;
  final String? day;
  final List<Object> settings;

  @override
  bool operator ==(Object other) => other is About &&
      other.section == section && other.day == day &&
      listEquals(other.settings, settings);
  @override
  int get hashCode => Object.hash(section, day, Object.hashAll(settings));
  @override
  String toString() => 'About($section, $day, $settings)';
}

/// One section's state, as its load model publishes it.
sealed class SectionState<T> {
  const SectionState(this.about, this.cause);
  final About about;
  final LoadCause cause;
}

/// A read is running and this section has not arrived. [rows] is an exact
/// count read ahead of the rows, when the model has one.
final class SectionUnread<T> extends SectionState<T> {
  const SectionUnread(super.about, super.cause, {this.rows});
  final int? rows;
}

final class SectionValue<T> extends SectionState<T> {
  const SectionValue(super.about, super.cause, this.data);
  final T data;
}

final class SectionFailed<T> extends SectionState<T> {
  const SectionFailed(super.about, super.cause);
}

/// A screen's load model, as the display sees it.
abstract interface class SectionSource implements Listenable {
  /// Null for a key this screen does not load: such a region is not slow.
  SectionState<Object?>? section(Object key);
}

/// A source that runs Syncs. One can last long before it has anything to read,
/// and bring new values for any section in several steps.
abstract interface class SyncingSource implements SectionSource {
  bool get syncing;
}

/// What the display decided for one section, for this frame.
@immutable
class _Decision {
  const _Decision({required this.about, required this.data,
      required this.hasData, required this.placeholder, required this.dash,
      required this.failed, required this.rows, this.syncing = false});
  final About about;
  final Object? data;
  final bool hasData, placeholder, dash, failed;

  /// A Sync may still replace the value that is on screen.
  final bool syncing;

  final int? rows;

  /// The region has nothing current to show: dependent actions stay off.
  bool get waiting => placeholder || dash;

  @override
  bool operator ==(Object other) => other is _Decision &&
      other.about == about && identical(other.data, data) &&
      other.hasData == hasData && other.placeholder == placeholder &&
      other.dash == dash && other.failed == failed && other.rows == rows &&
      other.syncing == syncing;
  @override
  int get hashCode => Object.hash(
      about, data, hasData, placeholder, dash, failed, rows, syncing);
}

/// Hands a screen's load model to the display layer and rebuilds [builder]
/// whenever the model publishes.
class ShownScope extends StatefulWidget {
  const ShownScope({super.key, required this.source, required this.builder});
  final SectionSource source;
  final WidgetBuilder builder;
  @override
  State<ShownScope> createState() => _ShownScopeState();
}

class _ShownScopeState extends State<ShownScope> {
  // The last value accepted per section, with what it was about.
  final _accepted = <Object, SectionValue<Object?>>{};
  final _memory = <Object, String>{};
  bool _everAccepted = false;
  int _version = 0;

  @override
  void initState() {
    super.initState();
    widget.source.addListener(_published);
  }

  @override
  void didUpdateWidget(ShownScope old) {
    super.didUpdateWidget(old);
    if (!identical(old.source, widget.source)) {
      old.source.removeListener(_published);
      widget.source.addListener(_published);
    }
  }

  @override
  void dispose() {
    widget.source.removeListener(_published);
    super.dispose();
  }

  void _published() {
    if (mounted) setState(() => _version++);
  }

  _Decision? decide(Object key) {
    final s = widget.source.section(key);
    if (s == null) return null;
    final kept = _accepted[key];
    final same = kept != null && kept.about == s.about;
    final syncing =
        switch (widget.source) { final SyncingSource w => w.syncing, _ => false };
    switch (s) {
      case SectionValue<Object?>():
        if (!identical(kept, s)) {
          _accepted[key] = s;
          _everAccepted = true;
          final memory = _memory[key];
          if (memory != null && s.data is List) {
            LoadMemory.local.recordRows(memory, (s.data as List).length);
          }
        }
        return _Decision(about: s.about, data: s.data, hasData: true,
            placeholder: false, dash: false, failed: false, rows: null,
            syncing: syncing);
      case SectionUnread<Object?>(:final rows):
        final mask = LoadingPolicy.mask(cause: s.cause, shown: same,
            quiet: LoadingPolicy.quietAfterFirstLoad && _everAccepted);
        final memory = _memory[key];
        return _Decision(about: s.about, data: same ? kept.data : null,
            hasData: same, placeholder: mask, dash: !mask && !same,
            failed: false,
            // The last read of a Sync can answer after the Sync has ended.
            syncing: same && (syncing || s.cause == LoadCause.sync),
            rows: rows ?? (memory == null ? null : LoadMemory.local.rows(memory)));
      case SectionFailed<Object?>():
        return _Decision(about: s.about, data: same ? kept.data : null,
            hasData: same, placeholder: false, dash: false, failed: true,
            rows: null, syncing: same && syncing);
    }
  }

  @override
  Widget build(BuildContext context) => _ShownInherited(
        state: this,
        version: _version,
        child: Builder(builder: widget.builder),
      );
}

class _ShownInherited extends InheritedWidget {
  const _ShownInherited({required this.state, required this.version,
      required super.child});
  final _ShownScopeState state;
  final int version;
  @override
  bool updateShouldNotify(_ShownInherited old) => old.version != version;
}

/// Reads the display's decision for a section, from below a [ShownScope].
abstract final class Shown {
  static _Decision? _of(BuildContext c, Object? key) => key == null
      ? null
      : c.dependOnInheritedWidgetOfExactType<_ShownInherited>()?.state
          .decide(key);

  static bool _scoped(BuildContext c) =>
      c.getInheritedWidgetOfExactType<_ShownInherited>() != null &&
      c.getInheritedWidgetOfExactType<Fast>() == null;

  // Without a key the display cannot decide, and the region would never mask.
  static String _unkeyed(BuildContext c) =>
      '${c.widget.runtimeType} under a ShownScope has no section and no '
      'enclosing Slow to take one from. Pass section: with the key its load '
      'model publishes, or wrap a value not read by that model in Fast. '
      'Built by: ${(c as Element).debugGetCreatorChain(24)}';

  /// The display decides this section: its text changes with a fade, and motion
  /// beside it keeps that time. False outside a [ShownScope].
  static bool decides(BuildContext c, Object key) => _of(c, key) != null;

  /// The section's value to draw: this read's, or the last accepted one about
  /// the same thing. Null when there is none.
  static T? data<T>(BuildContext c, Object key) => _of(c, key)?.data as T?;

  /// Something about the section's current identity can be drawn (this
  /// read's value or the last accepted one about the same thing).
  static bool has(BuildContext c, Object key) => _of(c, key)?.hasData ?? true;

  /// The display draws placeholders over the section.
  static bool placeholder(BuildContext c, Object key) =>
      _of(c, key)?.placeholder ?? false;

  /// Nothing current is drawn for the section: actions that need it stay off.
  static bool waiting(BuildContext c, Object key) =>
      _of(c, key)?.waiting ?? false;

  /// A Sync may still replace the value the section shows. Only a ring says so.
  static bool syncing(BuildContext c, Object key) =>
      _of(c, key)?.syncing ?? false;

  /// The read that would have filled the section failed.
  static bool failed(BuildContext c, Object key) =>
      _of(c, key)?.failed ?? false;
}

/// A subtree whose values the enclosing [ShownScope]'s load model does not
/// read (a card drawn from app state, such as the alarm). Its regions keep the
/// legacy path; saying so here is what keeps a forgotten key loud elsewhere.
class Fast extends InheritedWidget {
  const Fast({super.key, required super.child});
  @override
  bool updateShouldNotify(Fast old) => false;
}

class _SlowScope extends InheritedWidget {
  const _SlowScope({required this.section, required super.child});
  final Object section;
  @override
  bool updateShouldNotify(_SlowScope old) => old.section != section;
}

/// A slow region: values that arrive with their section. With a [section]
/// below a [ShownScope], the display decides; a Slow without one inside
/// another Slow is part of it, and anywhere else below a [ShownScope] asserts.
/// Outside any [ShownScope] it is the legacy [PendingContent] driven by
/// [pending], [refreshing] and [query].
class Slow extends StatelessWidget {
  const Slow({super.key, required this.child, this.section,
      this.memoryId, this.label, this.knownShape = true,
      this.pending = false, this.refreshing = false, this.query});
  final Widget child;
  final Object? section;
  final String? memoryId, label;
  final bool pending, refreshing, knownShape;
  final Object? query;

  @override
  Widget build(BuildContext c) {
    // A Slow inside a keyed Slow belongs to it: the outer one already masks.
    if (section == null &&
        c.dependOnInheritedWidgetOfExactType<_SlowScope>() != null) {
      // The outer section's boundary draws this region; a motion here would be dropped.
      assert(!LoadMotionRegion.of(child).ownsMask,
          'A ring loading motion needs its own section.');
      return child;
    }
    assert(section != null || !Shown._scoped(c), Shown._unkeyed(c));
    final d = Shown._of(c, section);
    if (d == null) {
      return PendingContent(pending: pending, refreshing: refreshing,
          query: query, memoryId: memoryId, knownShape: knownShape,
          pendingLabel: label, child: child);
    }
    return _SlowScope(
      section: section!,
      child: PendingContent(pending: d.placeholder, query: d.about,
          memoryId: memoryId, knownShape: knownShape,
          pendingLabel: label, child: child),
    );
  }
}

/// One slow formatted field. Compared after formatting: unchanged text never
/// animates; changed text fades 250 ms out and 250 ms in, only when it changed
/// in place (no placeholder, same identity). Unread under the quiet flag it
/// says "—". Its section defaults to the enclosing [Slow]'s.
class Figure extends StatelessWidget {
  const Figure(this.text, {super.key, this.section, this.style,
      this.textAlign, this.maxLines, this.overflow, this.semanticsLabel});
  final String text;
  final Object? section;
  final TextStyle? style;
  final TextAlign? textAlign;
  final int? maxLines;
  final TextOverflow? overflow;
  final String? semanticsLabel;

  /// The honest absent marker (AGENTS.md §3.3).
  static const absent = '—';

  @override
  Widget build(BuildContext c) {
    final key = section ??
        c.dependOnInheritedWidgetOfExactType<_SlowScope>()?.section;
    assert(key != null || !Shown._scoped(c), Shown._unkeyed(c));
    final d = Shown._of(c, key);
    if (d == null) {
      return Text(text, style: style, textAlign: textAlign, maxLines: maxLines,
          overflow: overflow, semanticsLabel: semanticsLabel);
    }
    return AcceptedText(
      text: d.dash ? absent : text,
      semanticsLabel: d.dash ? null : semanticsLabel,
      query: d.about,
      // The first text after a placeholder or "—" settles; only an in-place
      // change of accepted text fades.
      animate: !d.waiting,
      style: style, textAlign: textAlign, maxLines: maxLines,
      overflow: overflow,
    );
  }
}

/// Reserves the rows of a list section that has not arrived: the exact count
/// its model read ahead of the rows, else remembered geometry under [memory]
/// (geometry only, never shown as a number), else [unknown].
class ReservedRows extends StatelessWidget {
  const ReservedRows({super.key, required this.section, required this.extent,
      this.memory, this.unknown});
  final Object section;
  final double extent;
  final String? memory;
  final Widget? unknown;

  @override
  Widget build(BuildContext c) {
    final scope = c.dependOnInheritedWidgetOfExactType<_ShownInherited>();
    if (memory != null) scope?.state._memory[section] = memory!;
    final d = scope?.state.decide(section);
    if (d == null || d.hasData || d.failed) return const SizedBox.shrink();
    final rows = d.rows;
    if (rows == null) return unknown ?? const SizedBox.shrink();
    return Slow(section: section, child: SizedBox(height: rows * extent));
  }
}
