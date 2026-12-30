import 'package:flutter/widgets.dart';

import '../../data/local_repository.dart';
import '../../state/vitals_only.dart';
import '../skeleton/async_section.dart' show SilentLoading;
import '../skeleton/shown.dart';
import 'home_screen.dart' show repoOf, unitsOf;

export '../skeleton/shown.dart';

/// How one [DetailLoad.refresh] call ended. Code after the await acts only
/// on the outcome it needs: a superseded read published nothing.
sealed class RefreshOutcome {
  const RefreshOutcome();
}

/// This read published its value.
final class RefreshLoaded extends RefreshOutcome {
  const RefreshLoaded();
}

/// A newer request replaced this one, or the model was disposed. Nothing
/// from this read was published.
final class RefreshSuperseded extends RefreshOutcome {
  const RefreshSuperseded();
}

/// This read failed and published the failure.
final class RefreshFailed extends RefreshOutcome {
  const RefreshFailed();
}

/// Owns a single detail read. The stepper still needs the last list of dates
/// while a new day loads. Only [Shown] decides which figures can be drawn.
class DetailLoad<T> extends ChangeNotifier implements SectionSource {
  DetailLoad(this.key);

  final String key;
  SectionState<T>? _state;
  SectionValue<T>? _last;
  bool _disposed = false;
  T? get last => _last?.data;
  String? get lastDay => _last?.about.day;
  About? get lastAbout => _last?.about;

  @override
  SectionState<T>? section(Object key) => key == this.key ? _state : null;

  void accept(About about, LoadCause cause, T data) {
    _state = _last = SectionValue(about, cause, data);
    notifyListeners();
  }

  Future<RefreshOutcome> refresh(
    About about,
    LoadCause cause,
    Future<T> Function() read,
    About Function(T) resolved,
  ) async {
    // A screen can be closed while the write that asked for this read runs.
    if (_disposed) return const RefreshSuperseded();
    final request = SectionUnread<T>(about, cause);
    _state = request;
    notifyListeners();
    final T data;
    final About identity;
    try {
      data = await read();
      if (_disposed || !identical(request, _state)) {
        return const RefreshSuperseded();
      }
      // A malformed day stamp cannot be published under the requested date.
      identity = resolved(data);
    } catch (_) {
      if (_disposed || !identical(request, _state)) {
        return const RefreshSuperseded();
      }
      _state = SectionFailed<T>(about, cause);
      notifyListeners();
      return const RefreshFailed();
    }
    accept(identity, cause, data);
    return const RefreshLoaded();
  }

  @override
  void dispose() {
    _disposed = true;
    _state = null;
    super.dispose();
  }
}

/// Shared lifecycle for details whose panels all come from the same read.
abstract class DetailState<W extends StatefulWidget, T> extends State<W> {
  DetailState(String section) : model = DetailLoad<T>(section);

  final DetailLoad<T> model;
  T? get handed => null;
  String? get initialDay => null;
  String? resolvedDay(T data) => null;
  List<Object> get filters => const [];
  Future<T> read(LocalRepository repo);
  Widget detail(BuildContext c, T? value);

  /// A value with this screen's usual cards and none of its own readings.
  /// While a read is held the display builds the region from it under the
  /// placeholder mask, so the placeholder is the layout the reading will fill,
  /// and none of it is ever painted, announced or activated. [last] is the
  /// last accepted value, about any day: take counts from it, never readings,
  /// and keep decoration-drawn amounts (bar lengths, fills) at zero.
  T shape(T? last);

  late String? _openedDay = initialDay;
  late String? requestedDay = _openedDay;
  late List<Object> _displaySettings;
  T? _provided;
  List<Object> get settings => [...filters, ..._displaySettings];

  About _identity(String? day) => day == null
      ? About.undated(model.key, settings)
      : About.day(model.key, day, settings);

  About get _about => _identity(requestedDay);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _displaySettings = [
      unitsOf(context)?.system.name ?? 'metric',
      Localizations.maybeLocaleOf(context)?.toLanguageTag() ?? '',
    ];
    _bind();
  }

  @override
  void didUpdateWidget(W oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_openedDay != initialDay) {
      _openedDay = initialDay;
      requestedDay = _openedDay;
    }
    _bind();
  }

  void _bind() {
    final active = model.section(model.key);
    final data = handed;
    final changed = data != _provided;
    _provided = data;
    if (active?.about == _about && !changed) return;
    final cause = active == null ? LoadCause.initial : LoadCause.dependencies;
    if (data != null) {
      model.accept(_resolved(data), cause, data);
    } else {
      load(cause);
    }
  }

  // A request for the latest night or an unavailable day can resolve to a
  // different day. Only the winning read may move the stepper there.
  About _resolved(T data) {
    final identity = _identity(resolvedDay(data) ?? requestedDay);
    requestedDay = identity.day;
    return identity;
  }

  Future<RefreshOutcome> load(LoadCause cause) async {
    if (!mounted) return const RefreshSuperseded();
    return model.refresh(_about, cause, () {
      final repo = repoOf(context);
      if (repo == null) throw StateError('No repository');
      return read(repo);
    }, _resolved);
  }

  void showDay(String next) {
    requestedDay = next;
    load(LoadCause.day);
  }

  @override
  Widget build(BuildContext context) => ShownScope(
    source: model,
    builder: (c) => detail(c, Shown.data<T>(c, model.key)),
  );

  /// Keep the stepper and retry outside the slow region. [children] builds
  /// the region from this read's value, or from [shape] while it is held.
  ///
  /// The region is one placeholder, except around an [OwnLoading] child: that one
  /// stands outside it, between the parts before and after.
  Widget detailBody(BuildContext c, List<Widget> Function(T value) children) {
    Widget column(List<Widget> of, {Key? key}) => Column(key: key,
        crossAxisAlignment: CrossAxisAlignment.stretch, children: of);
    final from = Shown.placeholder(c, model.key)
        ? shape(model.last)
        : Shown.data<T>(c, model.key);
    if (from == null) return _slowRegion(c, model.key, null);
    final parts = <Widget>[], run = <Widget>[];
    var own = 0, spoken = false;
    void close() {
      if (run.isEmpty) return;
      final region = _slowRegion(c, model.key, column([...run]), part: own);
      parts.add(spoken
          ? SilentLoading(key: ValueKey(('part', own)), child: region)
          : region);
      spoken = true;
      run.clear();
    }

    for (final child in children(from)) {
      if (child is! OwnLoading) {
        run.add(child);
        continue;
      }
      close();
      // Keyed by order, so an open editor or a moving ring in the card survives
      // the parts around it changing with the reading.
      parts.add(SilentLoading(key: ValueKey(('own', own++)), child: child));
    }
    close();
    // Keyed as the single region is: a screen may add a row above the body when
    // the value lands, and the regions must not start over then.
    return own == 0 ? parts.single : column(parts, key: ValueKey((model.key, 'body')));
  }

  @override
  void dispose() {
    model.dispose();
    super.dispose();
  }
}

/// A screen can read several panels independently. Keep each panel's
/// request and its accepted value separate even when they finish out of order.
class DetailSections extends ChangeNotifier implements SectionSource {
  DetailSections(List<DetailLoad<Object?>> sections)
    : _sections = {for (final section in sections) section.key: section} {
    for (final section in sections) {
      section.addListener(notifyListeners);
    }
  }

  final Map<String, DetailLoad<Object?>> _sections;

  @override
  SectionState<Object?>? section(Object key) => _sections[key]?.section(key);

  @override
  void dispose() {
    for (final section in _sections.values) {
      section.dispose();
    }
    super.dispose();
  }
}

/// A card in a [DetailState.detailBody] that runs its own loading: it holds a
/// [RingDial], whose boundary cannot sit under another. Every figure in it needs a
/// [Slow] of its own, or it would show unmasked. The region beside it announces
/// the read for both.
class OwnLoading extends StatelessWidget {
  const OwnLoading({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext c) => child;
}

/// A section's slow region, built from [value], or from [shape] while the
/// display masks the region. The shape is built only here, under the mask, so
/// it never reaches text outside the region (AGENTS.md §3.3). There is no
/// generic stand-in: the placeholder is always the screen's own cards.
Widget detailRegion<T>(
  BuildContext c,
  String section, {
  required T? value,
  required T Function() shape,
  required Widget Function(T value) body,
  bool rememberSize = true,
}) {
  // Masked: the shape, even when a value about this same thing is still held.
  // A retained reading would draw under the mask, and the painter keeps icons,
  // so a reading-dependent icon would show.
  final from = Shown.placeholder(c, section) ? shape() : value;
  return _slowRegion(c, section, from == null ? null : body(from),
      rememberSize: rememberSize);
}

/// [part] tells apart the regions one section is split into.
Widget _slowRegion(BuildContext c, String section, Widget? child,
    {bool rememberSize = true, int part = 0}) {
  return Slow(
    // These settings can reformat stored values without issuing a new query.
    // Retire transitions as soon as their labels or units change.
    key: ValueKey((
      section,
      part,
      Localizations.maybeLocaleOf(c),
      unitsOf(c)?.system,
      VitalsOnlyMode.instance.on,
    )),
    section: section,
    memoryId: !rememberSize
        ? null
        : part == 0
        ? 'read:$section'
        : 'read:$section:$part',
    // Nothing current and nothing masked (a failed read with no kept value,
    // or quiet loading): the honest absent marker, never a shape.
    child: child ?? const Center(child: Figure(Figure.absent)),
  );
}
