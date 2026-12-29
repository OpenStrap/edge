// The athlete type emblem as a widget: loads the packed file, keeps the
// finished still, and turns it under a finger where asked. The data is in
// emblem_model.dart and the drawing in emblem_painter.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart' show rootBundle;

import '../../compute/athlete_type.dart';
import '../skeleton/guide_plot.dart' show GuideDecoration;
import '../theme.dart';
import 'emblem_model.dart';
import 'emblem_painter.dart';

/// The packed files, each read and unpacked once. A failed read is forgotten,
/// so the next emblem tries again.
class AthleteEmblems {
  AthleteEmblems._();

  static Future<EmblemSpec>? _spec;
  static final _models = <AthleteType, Future<EmblemModel>>{};

  /// What has been unpacked. Answered from here and not from the finished
  /// future, which only answers in the zone that started it.
  static final _ready = <AthleteType, EmblemModel>{};

  static EmblemSpec? _loaded;

  /// The shared file once it has been read, for a caller that cannot wait.
  static EmblemSpec? get specNow => _loaded;

  static Future<EmblemSpec> spec() async {
    if (_loaded case final s?) return s;
    try {
      return await (_spec ??= _readSpec());
    } catch (_) {
      _spec = null;
      rethrow;
    }
  }

  static Future<EmblemSpec> _readSpec() async {
    final data = await rootBundle.load('assets/athlete/athlete_emblems.json');
    return _loaded =
        EmblemSpec.parse(utf8.decode(data.buffer.asUint8List(
            data.offsetInBytes, data.lengthInBytes)));
  }

  static Future<EmblemModel> model(AthleteType t) async {
    if (_ready[t] case final m?) return m;
    try {
      return _ready[t] = await (_models[t] ??= _readModel(t));
    } catch (_) {
      _models.remove(t);
      rethrow;
    }
  }

  static Future<EmblemModel> _readModel(AthleteType t) async {
    final sp = await spec();
    final data = await rootBundle.load('assets/athlete/${t.name}.osat');
    final bytes =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    // Up to 39,000 points with a normal each: not on the UI isolate.
    return Isolate.run(() => EmblemModel.decode(bytes, sp));
  }

  /// A finished emblem, [width] device pixels wide over [emblemWindow].
  static Future<EmblemArt> art(AthleteType t, EmblemSize Function(EmblemSpec) size,
      {required double width,
      required bool light,
      required bool turns}) async {
    final sp = await spec();
    return EmblemArt.make(
        model: await model(t),
        type: sp.types[t.name]!,
        size: size(sp),
        width: width,
        light: light,
        turns: turns);
  }
}

/// The emblem of [type], its plate [size] pt wide. Under 48 pt it is the solid
/// shape. With [turns] it follows a horizontal drag and springs back; reduced
/// motion keeps it still. Until it is ready, and if its file cannot be read,
/// nothing is drawn.
class AthleteEmblem extends StatefulWidget {
  final AthleteType type;
  final double size;
  final bool turns;
  const AthleteEmblem(this.type,
      {super.key, required this.size, this.turns = false});

  @override
  State<AthleteEmblem> createState() => _AthleteEmblemState();
}

class _AthleteEmblemState extends State<AthleteEmblem>
    with SingleTickerProviderStateMixin {
  EmblemSpec? _sp;
  EmblemArt? _art;
  bool _failed = false;

  /// What the current art was asked for, and a count that drops late answers.
  (AthleteType, double, double, bool, bool)? _wanted;
  int _load = 0;

  late final _Turn _turn;

  @override
  void initState() {
    super.initState();
    _turn = _Turn(createTicker);
  }

  /// [emblemWindow] in points, for a plate [AthleteEmblem.size] wide.
  double get _windowWidth =>
      widget.size * emblemWindow.width / emblemBox.width;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ensure();
    if (!Motion.enabled(context)) _turn.stop();
  }

  @override
  void didUpdateWidget(AthleteEmblem old) {
    super.didUpdateWidget(old);
    _ensure();
    if (old.type != widget.type || !widget.turns) _turn.stop();
  }

  void _ensure() {
    final want = (
      widget.type,
      widget.size,
      MediaQuery.devicePixelRatioOf(context),
      Theme.of(context).brightness == Brightness.light,
      widget.turns,
    );
    if (want == _wanted) return;
    if (_wanted != null && _wanted!.$1 != want.$1) {
      // Another type: its name must not stand beside the old emblem.
      _art?.dispose();
      _art = null;
      _failed = false;
    }
    _wanted = want;
    _read(want, ++_load);
  }

  Future<void> _read(
      (AthleteType, double, double, bool, bool) want, int load) async {
    final (type, size, ratio, light, turns) = want;
    try {
      final sp = await AthleteEmblems.spec();
      final art = sp.sizeFor(size).pitch == null
          ? null
          : await AthleteEmblems.art(type, (sp) => sp.sizeFor(size),
              width: size * emblemWindow.width / emblemBox.width * ratio,
              light: light,
              turns: turns);
      if (!mounted || load != _load) {
        art?.dispose();
        return;
      }
      setState(() {
        _sp = sp;
        _art?.dispose();
        _art = art;
        _failed = false;
      });
    } catch (e) {
      debugPrint('athlete emblem ${type.name} not drawn: $e');
      if (mounted && load == _load) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    _turn.dispose();
    _art?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext c) {
    if (_failed) return const SizedBox.shrink();
    final sp = _sp, art = _art;
    final box = Size(widget.size, widget.size * emblemBox.height / emblemBox.width);
    if (sp == null) return SizedBox.fromSize(size: box);
    final size = sp.sizeFor(widget.size);
    final drawing = RepaintBoundary(
      child: CustomPaint(
        size: box,
        painter: size.pitch == null
            ? _SolidPainter(sp, widget.type, size)
            : art == null
                ? null
                : _ArtPainter(art, _turn, _windowWidth),
      ),
    );
    if (!widget.turns || art == null || !Motion.enabled(c)) return drawing;
    final perPoint = sp.motion.dragRadPerWidth / math.max(150, _windowWidth);
    // Horizontal only, so a vertical drag still scrolls the page.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onHorizontalDragStart: (e) => _turn.grab(sp.motion, e.globalPosition),
      onHorizontalDragUpdate: (e) => _turn.drag(e.globalPosition, perPoint),
      onHorizontalDragEnd: (_) => _turn.release(),
      onHorizontalDragCancel: _turn.release,
      child: drawing,
    );
  }
}

class _SolidPainter extends CustomPainter implements GuideDecoration {
  final EmblemSpec sp;
  final AthleteType type;
  final EmblemSize size;
  const _SolidPainter(this.sp, this.type, this.size);

  @override
  void paint(Canvas canvas, Size s) => paintSolidEmblem(
      canvas, Offset.zero & s, sp, sp.types[type.name]!, size);

  @override
  bool shouldRepaint(_SolidPainter old) =>
      old.type != type || !identical(old.size, size) || !identical(old.sp, sp);
}

class _ArtPainter extends CustomPainter implements GuideDecoration {
  final EmblemArt art;
  final _Turn turn;
  final double windowWidth;
  _ArtPainter(this.art, this.turn, this.windowWidth) : super(repaint: turn);

  @override
  void paint(Canvas canvas, Size s) {
    // The window is larger than the box the emblem is laid out in.
    final k = windowWidth / emblemWindow.width;
    art.paint(
        canvas,
        Rect.fromLTWH(
            (emblemWindow.left - emblemBox.left) * k,
            (emblemWindow.top - emblemBox.top) * k,
            emblemWindow.width * k,
            emblemWindow.height * k),
        turn.yaw,
        turn.pitch);
  }

  @override
  bool shouldRepaint(_ArtPainter old) =>
      !identical(old.art, art) || old.windowWidth != windowWidth;
}

/// Drag, inertia and spring-back. Its constants come from the design hand-off
/// ([EmblemMotion]); the few here are from the same reference. It notifies only
/// while something moves.
class _Turn extends ChangeNotifier {
  _Turn(Ticker Function(void Function(Duration)) ticker) {
    _ticker = ticker(_tick);
  }

  /// A finger that rested this long before lifting throws nothing.
  static const _restMs = 90;
  static const _maxThrow = 9.0; // rad/s
  static const _pitchPerYaw = .6;
  static const _pitchDecay = 3.0;

  late final Ticker _ticker;
  final _sinceMove = Stopwatch();
  EmblemMotion? _m;
  double _yaw = 0, _pitch = 0, _speed = 0, _free = 0;
  bool _held = false;
  Offset _at = Offset.zero;
  double _last = 0;

  double get yaw => _m?.limit(_yaw) ?? 0;
  double get pitch => _pitch;

  void _go() {
    if (_ticker.isActive) return;
    _last = 0;
    _ticker.start();
  }

  void grab(EmblemMotion m, Offset at) {
    _m = m;
    _held = true;
    _speed = 0;
    _at = at;
    _sinceMove
      ..reset()
      ..start();
    _go();
  }

  void drag(Offset at, double perPoint) {
    final m = _m;
    if (!_held || m == null) return;
    final turn = (at.dx - _at.dx) * perPoint;
    final dt = math.max(8, _sinceMove.elapsedMilliseconds) / 1000;
    _pitch = (_pitch + (at.dy - _at.dy) * perPoint * _pitchPerYaw)
        .clamp(-m.pitchRad, m.pitchRad);
    _yaw += turn;
    _speed = _speed * .6 + (turn / dt).clamp(-_maxThrow, _maxThrow) * .4;
    _at = at;
    _sinceMove.reset();
    _go();
  }

  void release() {
    if (!_held) return;
    _held = false;
    _free = 0;
    if (_sinceMove.elapsedMilliseconds > _restMs) _speed = 0;
    _sinceMove.stop();
    _go();
  }

  /// Back to rest at once.
  void stop() {
    _ticker.stop();
    final moved = _yaw != 0 || _pitch != 0;
    _held = false;
    _yaw = _pitch = _speed = 0;
    if (moved) notifyListeners();
  }

  void _tick(Duration elapsed) {
    final now = elapsed.inMicroseconds / 1e6;
    final dt = (now - _last).clamp(.001, .04);
    _last = now;
    final m = _m!;
    if (!_held) {
      _free += dt;
      if (_free < m.holdSec) {
        _yaw += _speed * dt;
        _speed *= math.exp(-m.inertiaDecay * dt);
      } else {
        _yaw = m.limit(_yaw);
        _speed = (_speed + (-m.spring * _yaw - m.damping * _speed) * dt)
            .clamp(-m.maxRadPerSec, m.maxRadPerSec);
        _yaw += _speed * dt;
        if (_yaw.abs() + _speed.abs() + _pitch.abs() <= .002) {
          stop();
          return;
        }
      }
      _pitch *= math.exp(-_pitchDecay * dt);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }
}
