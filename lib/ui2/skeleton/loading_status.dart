import 'package:flutter/widgets.dart';
import '../../l10n/app_localizations.dart';

class LoadingStatus extends StatefulWidget {
  const LoadingStatus({
    super.key,
    required this.pending,
    required this.label,
    required this.child,
    this.query,
    this.userInitiated = false,
    this.failed = false,
  });
  final bool pending, userInitiated, failed;
  final String label;
  final Object? query;
  final Widget child;
  @override
  State<LoadingStatus> createState() => _LoadingStatusState();
}

class _LoadingStatusState extends State<LoadingStatus> {
  bool _completed = false;
  @override
  void didUpdateWidget(LoadingStatus old) {
    super.didUpdateWidget(old);
    _completed =
        old.pending &&
        !widget.pending &&
        old.query == widget.query &&
        old.userInitiated &&
        widget.userInitiated &&
        !widget.failed;
    if (_completed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _completed) setState(() => _completed = false);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (context
            .dependOnInheritedWidgetOfExactType<_LoadingStatusScope>()
            ?.label ==
        widget.label) {
      return widget.child;
    }
    final l = AppLocalizations.of(context);
    final label = widget.pending
        ? (l?.loadingNamed(widget.label) ?? 'Loading, ${widget.label}')
        : _completed
        ? (l?.loadedNamed(widget.label) ?? 'Loaded, ${widget.label}')
        : null;
    return _LoadingStatusScope(
      label: widget.label,
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        label: label,
        liveRegion: _completed,
        child: widget.child,
      ),
    );
  }
}

class _LoadingStatusScope extends InheritedWidget {
  const _LoadingStatusScope({required this.label, required super.child});
  final String label;
  @override
  bool updateShouldNotify(_LoadingStatusScope oldWidget) =>
      label != oldWidget.label;
}
