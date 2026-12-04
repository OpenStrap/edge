// live_map.dart — the interactive basemap behind the live Route card.
//
// Tiles come from CARTO's free "Positron" raster basemap, not from
// tile.openstreetmap.org: the OSM tile policy does not permit app traffic and
// an app that ignores that gets blank tiles with no error. The route (coloured
// by HR zone) and the position dot are drawn by us on top, so a tile that
// fails to load leaves the route on a plain card, never a crash or a hole.
// Both credits are on the map.
//
// Route points stay on the phone. A tile request only tells CARTO which area
// is on screen.

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../gps/route_models.dart' show RouteVertex;
import '../../l10n/app_localizations.dart';
import '../charts.dart' show ZoneRows;
import '../grammar.dart';
import '../theme.dart';
import 'tiles.dart' show mapTileFilter;

const _tileUrl =
    'https://{s}.basemaps.cartocdn.com/light_all/{z}/{x}/{y}{r}.png';

/// Closest the camera zooms in by itself: a few blocks of context. A tight box
/// early in a run would otherwise fit to rooftops.
const _maxAutoZoom = 17.0;

/// The source serves nothing deeper; past it tiles are scaled, never missing.
const _maxNativeZoom = 19;

bool _finite(LatLng p) => p.latitude.isFinite && p.longitude.isFinite;

class LiveRouteMap extends StatefulWidget {
  const LiveRouteMap({super.key, required this.vertices, this.current});

  /// The path so far. The tracker publishes a NEW list when it grows, which is
  /// what the line cache keys on.
  final List<RouteVertex> vertices;

  /// The latest fix, null while the stream is stalled.
  final LatLng? current;

  @override
  State<LiveRouteMap> createState() => _LiveRouteMapState();
}

class _LiveRouteMapState extends State<LiveRouteMap> {
  final MapController _map = MapController();
  bool _userPanned = false;
  int _followed = 0;

  List<RouteVertex>? _builtFrom;
  bool? _builtDark;
  List<Polyline> _lines = const [];

  // The tile layer disposes its provider when it leaves the tree, so a fresh
  // one is made on each mount. `silenceExceptions` turns a failed fetch into a
  // transparent tile instead of an error in the zone handler.
  NetworkTileProvider? _tiles;

  @override
  void dispose() {
    _map.dispose();
    super.dispose();
  }

  /// Same-zone runs become one line each, and a recording gap breaks the line
  /// instead of drawing a straight edge across it.
  List<Polyline> _build(List<RouteVertex> v, P p) {
    final cols = ZoneRows.cols(p);
    Color colour(int? z) => z == null || z < 1 || z > 5 ? p.ink3 : cols[z - 1];
    final out = <Polyline>[];
    var i = 0;
    while (i < v.length - 1) {
      if (v[i + 1].gapBefore || !_finite(v[i].pos) || !_finite(v[i + 1].pos)) {
        i++;
        continue;
      }
      final c = colour(v[i + 1].zone);
      final pts = <LatLng>[v[i].pos];
      var j = i;
      while (j < v.length - 1 &&
          colour(v[j + 1].zone) == c &&
          !v[j + 1].gapBefore &&
          _finite(v[j + 1].pos)) {
        pts.add(v[j + 1].pos);
        j++;
      }
      out.add(
        Polyline(
          points: pts,
          color: c,
          strokeWidth: 4.5,
          strokeCap: StrokeCap.round,
          strokeJoin: StrokeJoin.round,
        ),
      );
      i = j;
    }
    return out;
  }

  /// Keep the whole route in view as it grows, until the user pans.
  void _follow() {
    final n = widget.vertices.length;
    if (_userPanned || n < 2 || n == _followed) return;
    _followed = n;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _userPanned) return;
      // Read now, not captured: a later fix must not be undone by an earlier
      // frame's callback.
      final pts = [
        for (final v in widget.vertices)
          if (_finite(v.pos)) v.pos,
      ];
      if (pts.length < 2) return;
      // fitCamera on a zero-sized viewport yields a NaN zoom that only crashes
      // a frame later, so wait for layout instead of catching it.
      final size = _map.camera.nonRotatedSize;
      if (size.x <= 0 || size.y <= 0) return;
      final b = LatLngBounds.fromPoints(pts);
      if ((b.north - b.south).abs() < 1e-7 && (b.east - b.west).abs() < 1e-7) {
        return;
      }
      try {
        _map.fitCamera(
          CameraFit.bounds(
            bounds: b,
            padding: const EdgeInsets.all(28),
            maxZoom: _maxAutoZoom,
          ),
        );
      } catch (_) {
        /* the next fix retries */
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = P.of(context);
    final l = AppLocalizations.of(context);
    final pts = [
      for (final v in widget.vertices)
        if (_finite(v.pos)) v.pos,
    ];
    // A NaN coordinate crashes the tile layer at build, so it never gets one.
    if (pts.length < 2) {
      _tiles = null;
      return const SizedBox.shrink();
    }
    if (!identical(_builtFrom, widget.vertices) || _builtDark != p.dark) {
      _builtFrom = widget.vertices;
      _builtDark = p.dark;
      _lines = _build(widget.vertices, p);
    }
    _follow();
    final tiles = _tiles ??= NetworkTileProvider(silenceExceptions: true);
    final b = LatLngBounds.fromPoints(pts);
    final area =
        (b.north - b.south).abs() > 1e-7 || (b.east - b.west).abs() > 1e-7;
    final cur = widget.current;
    Widget layer = TileLayer(
      urlTemplate: _tileUrl,
      subdomains: const ['a', 'b', 'c', 'd'],
      userAgentPackageName: 'wtf.openstrap.edge',
      tileProvider: tiles,
      maxNativeZoom: _maxNativeZoom,
      retinaMode: RetinaMode.isHighDensity(context),
    );
    if (p.dark) {
      layer = ColorFiltered(
        colorFilter: mapTileFilter(C.mapFloor, C.mapCeil),
        child: layer,
      );
    }
    return Stack(
      children: [
        FlutterMap(
          mapController: _map,
          options: MapOptions(
            initialCameraFit: area
                ? CameraFit.bounds(
                    bounds: b,
                    padding: const EdgeInsets.all(28),
                    maxZoom: _maxAutoZoom,
                  )
                : null,
            initialCenter: pts.first,
            initialZoom: 15,
            minZoom: 3,
            interactionOptions: const InteractionOptions(
              flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
            ),
            onPositionChanged: (_, gesture) {
              if (gesture && !_userPanned) setState(() => _userPanned = true);
            },
          ),
          children: [
            layer,
            PolylineLayer(polylines: _lines),
            if (cur != null && _finite(cur))
              MarkerLayer(
                markers: [
                  Marker(
                    point: cur,
                    width: 22,
                    height: 22,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: C.red,
                        border: Border.all(color: p.card, width: 3),
                      ),
                    ),
                  ),
                ],
              ),
          ],
        ),
        Positioned(
          right: 6,
          bottom: 4,
          child: Pressable(
            semanticLabel: '© OpenStreetMap · CARTO',
            onTap: () => launchUrl(
              Uri.parse('https://www.openstreetmap.org/copyright'),
              mode: LaunchMode.externalApplication,
            ),
            child: Text(
              '© OpenStreetMap · CARTO',
              style: F.over.copyWith(color: p.ink3),
            ),
          ),
        ),
        if (_userPanned)
          Positioned(
            right: 8,
            top: 8,
            child: Pressable(
              semanticLabel:
                  l?.activityLiveMapRecentre ?? 'Show the whole route',
              onTap: () {
                setState(() {
                  _userPanned = false;
                  _followed = 0;
                });
              },
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: p.card,
                  shape: BoxShape.circle,
                ),
                child: Icon(LucideIcons.locateFixed, size: 18, color: p.ink),
              ),
            ),
          ),
      ],
    );
  }
}
