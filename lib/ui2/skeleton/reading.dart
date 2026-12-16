import 'package:flutter/widgets.dart';

import 'async_section.dart';
import 'load_memory.dart';

export 'load_cause.dart';

// THE APP'S ONE LOADING INTERFACE (trial, Home only).
//
// A screen owns one [Reading] per section that can finish on its own, asks it
// to [Reading.load] with a query and a cause, draws [Reading.value], and wraps
// the section in [Reading.scope]. Everything else is the callee's: request
// generations, which cause may show placeholders, which staged parts are
// surfaced, accepted values per query, failure, early counts and remembered
// row geometry. Inside the scope, [Slow] marks a slow region and [Figure] a
// slow formatted field; the grammar primitives use both, so a screen that
// builds from grammar writes no loading code beyond the three calls above.
//
// Owner: each Reading owns its section's request state; the host State owns
// the Readings and retires them on dispose.

/// Gives a State its readings and retires them with it.
mixin ReadingHost<W extends StatefulWidget> on State<W> {
  final _retire = <VoidCallback>[];

  /// [memory] and [rows] remember the accepted row count for the next cold
  /// read's geometry (Q-20: geometry only, never shown as a number).
  Reading<T> reading<T>({String? memory, int Function(T value)? rows}) {
    final r = Reading<T>._(() {
      if (mounted) setState(() {});
    }, memory, rows);
    _retire.add(() => r._retired = true);
    return r;
  }

  @override
  void dispose() {
    for (final retire in _retire) {
      retire();
    }
    super.dispose();
  }
}

/// One section's reads: newest generation wins, values belong to a query.
final class Reading<T> {
  Reading._(this._changed, this._memory, this._rowsOf);
  final VoidCallback _changed;
  final String? _memory;
  final int Function(T)? _rowsOf;
  bool _retired = false;

  Object? _query, _acceptedQuery;
  T? _accepted, _stage;
  int? _count;
  int _generation = 0;
  // A section starts with its first read owed: placeholders, not an empty
  // state, until [load] or [accept] settles it.
  bool _inFlight = true, _failed = false, _masking = true;
  bool _everAccepted = false;
  LoadCause _cause = LoadCause.initial;

  /// What to draw for the current query: its newest staged or accepted value.
  /// Never another query's value, so a new day cannot wear yesterday's figure.
  T? get value => _stage ?? (_acceptedQuery == _query ? _accepted : null);

  /// Nothing of the current query is on screen yet and a read is running.
  bool get unread => _inFlight && value == null;
  bool get failed => _failed;
  bool get loading => _inFlight;

  /// Reads [query]. [fetch] may hand partial values to its stage callback; they
  /// are drawn only when this read may show placeholders or nothing is shown,
  /// so a background read swaps the accepted value once, at completion.
  /// [count] is a cheap read issued, and awaited, before [fetch] starts.
  Future<void> load(Object query, LoadCause cause,
      Future<T> Function(void Function(T partial) stage) fetch,
      {Future<int> Function()? count}) async {
    if (_retired) return;
    final generation = ++_generation;
    bool live() => !_retired && generation == _generation;
    if (query != _query) {
      _query = query;
      _count = null;
    }
    _stage = null;
    _failed = false;
    _inFlight = true;
    _cause = cause;
    _masking = LoadingPolicy.mask(cause: cause, shown: value != null,
        quiet: LoadingPolicy.quietAfterFirstLoad && _everAccepted);
    final surface = _masking || value == null;
    _changed();
    try {
      if (count != null) {
        int? n;
        try {
          n = await count();
        } catch (_) {
          n = null; // A failed count is unknown, never zero.
        }
        if (!live()) return;
        _count = n;
        _changed();
      }
      final result = await fetch((partial) {
        if (!live() || !surface) return;
        _stage = partial;
        _changed();
      });
      if (!live()) return;
      _accepted = result;
      _acceptedQuery = query;
      _everAccepted = true;
      if (_memory != null && _rowsOf != null) {
        LoadMemory.local.recordRows(_memory, _rowsOf(result));
      }
    } catch (_) {
      if (!live()) return;
      _failed = true;
    }
    _stage = null;
    _inFlight = false;
    _changed();
  }

  /// A value handed to the section (golden, gallery) is accepted as read.
  void accept(Object query, T value) {
    ++_generation;
    _query = _acceptedQuery = query;
    _accepted = value;
    _stage = null;
    _inFlight = _failed = false;
    _everAccepted = true;
  }

  /// Hands this read's state to the [Slow] regions and [Figure]s below.
  /// [status] names the section for the screen reader's loading announcement.
  Widget scope(Widget child, {String? status}) {
    final scoped = _scope(child);
    return status == null ? scoped : LoadingStatus(pending: _inFlight,
        failed: _failed, query: _query, label: status,
        userInitiated: _cause.requested, child: scoped);
  }

  Widget _scope(Widget child) => _ReadScope(
        view: _ReadView(
          query: _query,
          inFlight: _inFlight,
          masking: _inFlight && _masking,
          core: _inFlight && _stage == null && (value == null || _masking),
          rows: _count ??
              (_memory == null ? null : LoadMemory.local.rows(_memory)),
          exactRows: _count != null,
        ),
        child: child,
      );
}

@immutable
class _ReadView {
  const _ReadView({required this.query, required this.inFlight,
      required this.masking, required this.core, required this.rows,
      required this.exactRows});
  final Object? query;
  final bool inFlight, masking, core, exactRows;
  final int? rows;

  /// A region is unread while the read runs and no part of it has arrived.
  bool unread(bool partPending) => inFlight && (core || partPending);

  @override
  bool operator ==(Object other) => other is _ReadView &&
      other.query == query && other.inFlight == inFlight &&
      other.masking == masking && other.core == core &&
      other.rows == rows && other.exactRows == exactRows;
  @override
  int get hashCode =>
      Object.hash(query, inFlight, masking, core, rows, exactRows);
}

class _ReadScope extends InheritedWidget {
  const _ReadScope({required this.view, required super.child});
  final _ReadView view;
  static _ReadView? of(BuildContext c) =>
      c.dependOnInheritedWidgetOfExactType<_ReadScope>()?.view;
  @override
  bool updateShouldNotify(_ReadScope old) => old.view != view;
}

// What the nearest Slow decided, for the Figures inside it.
class _SlowScope extends InheritedWidget {
  const _SlowScope({required this.unread, required super.child});
  final bool unread;
  @override
  bool updateShouldNotify(_SlowScope old) => old.unread != unread;
}

/// A slow region: real values that arrive with the read. Under a [Reading]
/// scope it masks only when the read may show placeholders and this region
/// has not arrived; [pending] adds "this part of a staged value is not here
/// yet". Without a scope it is the legacy [PendingContent] with the caller's
/// [pending], [refreshing] and [query].
class Slow extends StatelessWidget {
  const Slow({super.key, required this.child, this.pending = false,
      this.memoryId, this.label, this.refreshing = false, this.query});
  final Widget child;
  final bool pending, refreshing;
  final String? memoryId, label;
  final Object? query;

  /// Whether a slow region here has not arrived; actions that need its data
  /// stay disabled until it has.
  static bool waiting(BuildContext c, bool pending) =>
      _ReadScope.of(c)?.unread(pending) ?? pending;

  @override
  Widget build(BuildContext c) {
    final view = _ReadScope.of(c);
    if (view == null) {
      return PendingContent(pending: pending, refreshing: refreshing,
          query: query, memoryId: memoryId, pendingLabel: label, child: child);
    }
    final unread = view.unread(pending);
    return _SlowScope(
      // Quiet reads draw no placeholder; their unread figures say "—".
      unread: unread && !view.masking,
      child: PendingContent(pending: unread && view.masking, query: view.query,
          memoryId: memoryId, pendingLabel: label, child: child),
    );
  }
}

/// One slow formatted field. Compared after formatting: an unchanged string
/// never animates; a changed one fades 250 ms out and 250 ms in, but only when
/// it changed without placeholders (a background read). Without a scope it is
/// a plain [Text].
class Figure extends StatelessWidget {
  const Figure(this.text, {super.key, this.style, this.textAlign,
      this.maxLines, this.overflow, this.semanticsLabel});
  final String text;
  final TextStyle? style;
  final TextAlign? textAlign;
  final int? maxLines;
  final TextOverflow? overflow;
  final String? semanticsLabel;

  /// The honest absent marker (AGENTS.md §3.3).
  static const absent = '—';

  @override
  Widget build(BuildContext c) {
    final view = _ReadScope.of(c);
    if (view == null) {
      return Text(text, style: style, textAlign: textAlign, maxLines: maxLines,
          overflow: overflow, semanticsLabel: semanticsLabel);
    }
    final slow = c.dependOnInheritedWidgetOfExactType<_SlowScope>();
    final unread = slow?.unread ?? (view.unread(false) && !view.masking);
    return AcceptedText(
      text: unread ? absent : text,
      semanticsLabel: unread ? null : semanticsLabel,
      query: view.query ?? '',
      animate: !view.masking,
      style: style, textAlign: textAlign, maxLines: maxLines,
      overflow: overflow,
    );
  }
}

/// Reserves the rows of a list whose read has not arrived: an exact cheap
/// count when the read had one, else remembered geometry (Q-20), else
/// [unknown]. Draws nothing once the read has a value.
class ReservedRows extends StatelessWidget {
  const ReservedRows({super.key, required this.extent, this.unknown});
  final double extent;
  final Widget? unknown;

  @override
  Widget build(BuildContext c) {
    final view = _ReadScope.of(c);
    if (view == null || !view.unread(false)) return const SizedBox.shrink();
    final rows = view.rows;
    if (rows == null) return unknown ?? const SizedBox.shrink();
    return Slow(child: SizedBox(height: rows * extent));
  }
}
