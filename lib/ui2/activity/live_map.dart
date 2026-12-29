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
import 'tiles.dart' show kTileUserAgent, mapTileFilter;

const _tileUrl =
    'https://{s}.basemaps.cartocdn.com/light_all/{z}/{x}/{y}{r}.png';

/// Closest the camera zooms in by itself: a few blocks of context. A tight box
/// early in a run would otherwise fit to rooftops.
const _maxAutoZoom = 17.0;

/// The source serves nothing deeper; past it tiles are scaled, never missing.
const _maxNativeZoom = 19;

bool _finite(LatLng p) => p.latitude.isFinite && p.longitude.isFinite;

/// A route that crosses the antimeridian has longitudes near both -180 and
/// 180, which reads as a world-wide extent and a line straight across the map.
/// For those, western longitudes are moved past 180 so the route is contiguous;
/// the tile layer repeats horizontally, so the map looks the same. Any other
/// route is returned unchanged.
@visibleForTesting
LatLng Function(LatLng) unrollDateline(Iterable<LatLng> pts) {
  var lo = 180.0, hi = -180.0;
  for (final p in pts) {
    if (p.longitude < lo) lo = p.longitude;
    if (p.longitude > hi) hi = p.longitude;
  }
  if (hi - lo <= 180) return (p) => p;
  return (p) => p.longitude < 0 ? LatLng(p.latitude, p.longitude + 360) : p;
}

/// Coordinates, not a [LatLngBounds]: its constructor refuses a longitude past
/// 180, which is exactly what an unrolled dateline route has.
bool _hasArea(List<LatLng> pts) {
  var s = 90.0, n = -90.0, w = 360.0, e = -360.0;
  for (final p in pts) {
    if (p.latitude < s) s = p.latitude;
    if (p.latitude > n) n = p.latitude;
    if (p.longitude < w) w = p.longitude;
    if (p.longitude > e) e = p.longitude;
  }
  return n - s > 1e-7 || e - w > 1e-7;
}

/// At least two vertices with real coordinates, the least the map can draw.
/// The card picks the map or the painted route on this, so a path of NaN
/// fixes falls back to the painter instead of an empty box.
bool hasMappableRoute(List<RouteVertex> v) =>
    v.where((x) => _finite(x.pos)).skip(1).isNotEmpty;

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
  // The layer itself, not just its lines: flutter_map drops its projected and
  // simplified points whenever it gets a new PolylineLayer widget.
  Widget _lines = const SizedBox.shrink();
  // Unrolled points, cached on the same identity as _lines: the 1 Hz parent
  // rebuild must not re-walk the whole route when no fix arrived.
  List<RouteVertex>? _ptsFrom;
  LatLng Function(LatLng) _w = (p) => p;
  List<LatLng> _pts = const [];
  bool _area = false;

  // The tile layer disposes its provider when it leaves the tree, so a fresh
  // one is made on each mount. `silenceExceptions` turns a failed fetch into a
  // transparent tile instead of an error in the zone handler.
  NetworkTileProvider? _tiles;

  // The whole map, kept while nothing it draws changed. The parent rebuilds at
  // 1 Hz, and new MapOptions make flutter_map rebuild every layer, tiles too.
  Widget? _mapW;
  (List<RouteVertex>, LatLng?, bool, bool)? _mapKey;

  @override
  void dispose() {
    _map.dispose();
    super.dispose();
  }

  /// Same-zone runs become one line each, and a recording gap breaks the line
  /// instead of drawing a straight edge across it.
  List<Polyline> _build(List<RouteVertex> v, P p, LatLng Function(LatLng) w) {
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
      final pts = <LatLng>[w(v[i].pos)];
      var j = i;
      while (j < v.length - 1 &&
          colour(v[j + 1].zone) == c &&
          !v[j + 1].gapBefore &&
          _finite(v[j + 1].pos)) {
        pts.add(w(v[j + 1].pos));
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
      final raw = [
        for (final v in widget.vertices)
          if (_finite(v.pos)) v.pos,
      ];
      final pts = raw.map(unrollDateline(raw)).toList();
      if (pts.length < 2) return;
      // fitCamera on a zero-sized viewport yields a NaN zoom that only crashes
      // a frame later, so wait for layout instead of catching it.
      final size = _map.camera.nonRotatedSize;
      if (size.x <= 0 || size.y <= 0) {
        // not laid out yet: forget this count and rebuild so it is retried
        _followed = 0;
        setState(() {});
        return;
      }
      if (!_hasArea(pts)) {
        // coincident fixes: nothing to fit, so just bring the spot into view
        _map.move(pts.first, _map.camera.zoom);
        return;
      }
      try {
        _map.fitCamera(
          CameraFit.coordinates(
            coordinates: pts,
            padding: const EdgeInsets.all(28),
            maxZoom: _maxAutoZoom,
          ),
        );
        // The fit unprojects its centre, which clamps longitude to 180, so a
        // route past the dateline would sit off-centre. Re-centre in the
        // unrolled space the line and marker are drawn in.
        var w = double.infinity, e = -double.infinity;
        for (final q in pts) {
          if (q.longitude < w) w = q.longitude;
          if (q.longitude > e) e = q.longitude;
        }
        final mid = (w + e) / 2;
        final cam = _map.camera;
        if ((cam.center.longitude - mid).abs() > 1e-9) {
          _map.move(LatLng(cam.center.latitude, mid), cam.zoom);
        }
      } catch (_) {
        /* the next fix retries */
      }
    });
  }

  Widget _buildMap(P p, bool retina) {
    final w = _w, pts = _pts;
    final tiles = _tiles ??= NetworkTileProvider(
      silenceExceptions: true,
      headers: {'User-Agent': kTileUserAgent},
    );
    final area = _area;
    final cur = widget.current == null ? null : w(widget.current!);
    Widget layer = TileLayer(
      urlTemplate: _tileUrl,
      subdomains: const ['a', 'b', 'c', 'd'],
      userAgentPackageName: 'wtf.openstrap.openstrap_edge',
      tileProvider: tiles,
      maxNativeZoom: _maxNativeZoom,
      retinaMode: retina,
    );
    if (p.dark) {
      layer = ColorFiltered(
        colorFilter: mapTileFilter(C.mapFloor, C.mapCeil),
        child: layer,
      );
    }
    return FlutterMap(
      mapController: _map,
      options: MapOptions(
        initialCameraFit: area
            ? CameraFit.coordinates(
                coordinates: pts,
                padding: const EdgeInsets.all(28),
                maxZoom: _maxAutoZoom,
              )
            : null,
        initialCenter: pts.first,
        initialZoom: 15,
        minZoom: 3,
        interactionOptions: const InteractionOptions(
          // Two fingers only: a one-finger swipe scrolls the page, not the map.
          flags: InteractiveFlag.pinchZoom | InteractiveFlag.pinchMove,
        ),
        onPositionChanged: (_, gesture) {
          if (gesture && !_userPanned) setState(() => _userPanned = true);
        },
      ),
      children: [
        layer,
        _lines,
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
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = P.of(context);
    final l = AppLocalizations.of(context);
    if (!identical(_ptsFrom, widget.vertices)) {
      final raw = [
        for (final v in widget.vertices)
          if (_finite(v.pos)) v.pos,
      ];
      _w = unrollDateline(raw);
      _pts = raw.map(_w).toList();
      _area = _hasArea(_pts);
      _ptsFrom = widget.vertices;
    }
    // A NaN coordinate crashes the tile layer at build, so it never gets one.
    if (_pts.length < 2) {
      _tiles = null;
      _mapW = null;
      return const SizedBox.shrink();
    }
    // A theme flip remounts the TileLayer (ColorFiltered wrap), which disposes
    // its provider and closes its client, so the next mount needs a fresh one.
    if (_builtDark != null && _builtDark != p.dark) _tiles = null;
    if (!identical(_builtFrom, widget.vertices) || _builtDark != p.dark) {
      _builtFrom = widget.vertices;
      _builtDark = p.dark;
      // unrolled longitudes pass 180, which default culling would drop
      _lines = PolylineLayer(
        polylines: _build(widget.vertices, p, _w),
        cullingMargin: null,
      );
    }
    _follow();
    final retina = RetinaMode.isHighDensity(context);
    final key = (widget.vertices, widget.current, p.dark, retina);
    if (_mapW == null || _mapKey != key) {
      _mapKey = key;
      _mapW = _buildMap(p, retina);
    }
    return Stack(
      children: [
        _mapW!,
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
