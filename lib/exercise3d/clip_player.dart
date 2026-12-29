// Plays one exercise clip in a loop while the figure slowly turns.
//
// An isolate reads the files, poses and draws; this widget only shows the
// finished picture. A new picture is asked for when the last one is up, so a
// slow phone shows fewer of them at the right speed.

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../ui2/theme.dart' show Motion;
import 'clip_model.dart';
import 'clip_raster.dart';

/// Side of the body picture handed to the renderer.
const _skinSize = 1024;

/// The clips are recorded at 30 a second; more pictures would only cost battery.
const _framePace = Duration(milliseconds: 32);

/// One turn a minute.
const _turnPerSecond = 2 * math.pi / 60;

/// Above this a picture is drawn smaller, down to [_minHeight] pixels.
const _slowMs = 45;
const _minHeight = 320;

typedef _Job = ({
  SendPort to,
  String dir,
  String clip,
  List<double> shares,
  TransferableTypedData skin,
  int width,
  int height,
});
typedef _Picture = ({TransferableTypedData rgba, int width, int height});

void _serve(_Job job) {
  final model = ClipModel.load(job.dir, job.clip, job.shares);
  final skin = job.skin.materialize().asUint8List();
  var size = (job.width, job.height);
  var scale = 1.0;
  ClipRaster fitted() {
    final (width, height) = size;
    final h = math.max(math.min(_minHeight, height), (height * scale).round());
    return ClipRaster(model, skin, _skinSize, math.max(1, (width * h / height).round()), h);
  }

  var raster = fitted();
  var slow = 0;
  final asks = ReceivePort();
  job.to.send(asks.sendPort);
  final clock = Stopwatch();
  asks.listen((ask) {
    final (time, yaw, wanted) = ask as (double, double, (int, int));
    if (wanted != size) {
      size = wanted;
      raster = fitted();
    }
    clock
      ..reset()
      ..start();
    model.pose(time);
    final rgba = raster.draw(yaw);
    final _Picture picture =
        (rgba: TransferableTypedData.fromList([rgba]), width: raster.width, height: raster.height);
    job.to.send(picture);
    slow = clock.elapsedMilliseconds > _slowMs ? slow + 1 : 0;
    if (slow > 4 && raster.height > _minHeight) {
      slow = 0;
      scale *= .75;
      raster = fitted();
    }
  });
}

/// Decorative, like the drawing it replaces. Empty until the first picture is
/// up, and [fallback] when the files do not play.
class ClipPlayer extends StatefulWidget {
  const ClipPlayer({
    super.key,
    required this.dir,
    required this.clip,
    required this.shares,
    required this.height,
    required this.fallback,
  });

  /// Folder of the clip store.
  final String dir;

  /// Clip name with the body, like `barbell-squat-male`.
  final String clip;

  /// How hard each muscle group works, 0 to 1.
  final List<double> shares;

  final double height;
  final Widget fallback;

  @override
  State<ClipPlayer> createState() => _ClipPlayerState();
}

class _ClipPlayerState extends State<ClipPlayer> with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);
  ReceivePort? _port;
  Isolate? _isolate;
  SendPort? _ask;
  ui.Image? _image;
  bool _failed = false, _waiting = false, _started = false, _moving = true;
  Duration _last = Duration.zero, _asked = Duration.zero;
  double _time = 0;

  /// Pixels of the picture to ask for, and of the one last asked for.
  (int, int)? _size, _askedSize;

  /// The last one [_fit] was given.
  (int, int)? _view;
  Timer? _resize;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _moving = Motion.enabled(context);
    _run();
  }

  @override
  void didUpdateWidget(ClipPlayer old) {
    super.didUpdateWidget(old);
    if (old.clip == widget.clip && old.dir == widget.dir) return;
    _stop();
    _started = _failed = false;
    _time = 0;
  }

  @override
  void dispose() {
    _stop();
    _ticker.dispose();
    super.dispose();
  }

  void _stop() {
    _resize?.cancel();
    _ticker.stop();
    _isolate?.kill(priority: Isolate.immediate);
    _port?.close();
    _isolate = null;
    _port = null;
    _ask = null;
    _waiting = false;
    _image?.dispose();
    _image = null;
  }

  void _fail() {
    if (!mounted) return;
    _stop();
    setState(() => _failed = true);
  }

  Future<void> _start() async {
    final (width, height) = _size!;
    final port = _port = ReceivePort();
    // Another clip took over, or the page is gone.
    bool gone() => !mounted || !identical(port, _port);
    port.listen((message) {
      if (gone()) return;
      switch (message) {
        case final SendPort ask:
          _ask = ask;
          _request();
          _run();
        case final _Picture picture:
          unawaited(_show(picture, gone));
        default:
          _fail(); // an error, or the isolate ended
      }
    });
    try {
      final sex = widget.clip.endsWith('-female') ? 'female' : 'male';
      final codec = await ui.instantiateImageCodec(
          await File('${widget.dir}/skins/$sex.jpg').readAsBytes(),
          targetWidth: _skinSize,
          targetHeight: _skinSize);
      final skin = (await codec.getNextFrame()).image;
      codec.dispose();
      final bytes = await skin.toByteData();
      skin.dispose();
      if (gone()) return;
      final _Job job = (
        to: port.sendPort,
        dir: widget.dir,
        clip: widget.clip,
        shares: widget.shares,
        skin: TransferableTypedData.fromList([bytes!]),
        width: width,
        height: height,
      );
      final isolate = await Isolate.spawn(_serve, job,
          onError: port.sendPort, onExit: port.sendPort, debugName: 'clip');
      if (gone()) {
        isolate.kill(priority: Isolate.immediate);
      } else {
        _isolate = isolate;
      }
    } catch (_) {
      if (!gone()) _fail();
    }
  }

  void _run() {
    final run = _moving && _ask != null;
    if (run && !_ticker.isActive) {
      _last = _asked = Duration.zero;
      unawaited(_ticker.start());
    } else if (!run && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _tick(Duration now) {
    // A page that was covered goes on where it stopped.
    final step = math.min((now - _last).inMicroseconds / 1e6, 1 / 12);
    _last = now;
    _time += step;
    if (_waiting || now - _asked < _framePace) return;
    _asked = now;
    _request();
  }

  void _request() {
    if (_waiting) return;
    final ask = _ask;
    if (ask == null) return;
    _waiting = true;
    _askedSize = _size;
    ask.send((_time, _time * _turnPerSecond, _size!));
  }

  Future<void> _show(_Picture picture, bool Function() gone) async {
    try {
      final Uint8List rgba = picture.rgba.materialize().asUint8List();
      final buffer = await ui.ImmutableBuffer.fromUint8List(rgba);
      final raw = ui.ImageDescriptor.raw(buffer,
          width: picture.width, height: picture.height, pixelFormat: ui.PixelFormat.rgba8888);
      final codec = await raw.instantiateCodec();
      final image = (await codec.getNextFrame()).image;
      codec.dispose();
      raw.dispose();
      buffer.dispose();
      if (gone()) return image.dispose();
      final old = _image;
      setState(() => _image = image);
      old?.dispose();
      _waiting = false;
      // A figure that stands still asks for nothing more by itself.
      if (_askedSize != _size) _request();
    } catch (_) {
      if (!gone()) _fail();
    }
  }

  /// The view has this many pixels. It can change on every frame of an
  /// animation, and a new size is slow to set up, so it waits for the last one.
  void _fit(int width, int height) {
    if (width < 1 || height < 1) return;
    final size = (width, height);
    if (!_started) {
      _started = true;
      _size = _view = size;
      unawaited(_start());
      return;
    }
    // Every new picture lays this out again.
    if (size == _view) return;
    _view = size;
    _resize?.cancel();
    _resize = Timer(const Duration(milliseconds: 150), () {
      _size = size;
      _request();
    });
  }

  @override
  Widget build(BuildContext context) => SizedBox(
        height: widget.height,
        child: _failed
            ? Center(child: widget.fallback)
            : LayoutBuilder(builder: (c, box) {
                // Three pixels a point on every phone: the screen smooths the
                // edges where it has fewer.
                if (box.maxWidth.isFinite) {
                  _fit((box.maxWidth * 3).round(), (widget.height * 3).round());
                }
                return RepaintBoundary(
                  child: SizedBox.expand(
                    child: RawImage(image: _image, fit: BoxFit.contain, filterQuality: FilterQuality.medium),
                  ),
                );
              }),
      );
}
