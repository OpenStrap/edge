// The live route during a run/ride/walk.
//
// Until now the live screen drew nothing while you moved — the route only
// appeared in the summary after you finished (the "Route so far" card's data
// was never populated for a live session). This shows it live: with basemap
// tiles turned on it is an interactive, self-following street map; with them
// off it is the same tile-free painted route the summary uses, plus a one-tap
// control to turn the map on.
//
// PRIVACY. Fetching a map tile is the app's ONE outbound-location path (see
// `tiles.dart`): a tile's z/x/y tells the tile server roughly where you are.
// So the interactive map is gated behind the SAME [mapTilesAllowed] consent
// the share card uses, OFF by default. With consent off nothing is fetched —
// the painted route needs no network. Tiles come from CARTO (the source the
// pubspec blesses for on-demand app traffic, which OpenStreetMap's own tile
// policy does not permit), credited on the map as the licence requires.

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../gps/route_math.dart' show latLngsToUnitBox;
import '../../l10n/app_localizations.dart';
import '../paint_activity.dart' show RouteMap;
import '../theme.dart';
import 'tiles.dart' show mapTilesAllowed, setMapTilesAllowed;

/// CARTO raster basemap, OSM data. `{s}` spreads load over CARTO's subdomains;
/// the style is chosen per theme so a dark app does not get a white slab.
String _cartoUrl(Brightness b) =>
    'https://{s}.basemaps.cartocdn.com/'
    '${b == Brightness.dark ? 'dark_all' : 'light_all'}/{z}/{x}/{y}.png';

const _cartoSubdomains = ['a', 'b', 'c', 'd'];

class LiveRouteView extends StatefulWidget {
  /// The live geographic path (newest last). Empty for callers that have no
  /// live fixes (the summary/replay, goldens) — they pass [fallback] instead.
  final List<LatLng> path;

  /// A pre-projected 0…1 route for when [path] is empty, so existing callers
  /// that already hold normalised offsets keep drawing exactly as before.
  final List<Offset> fallback;

  /// The current position, marked and followed on the map. Null while the fix
  /// is stale (never guess a position the tracker is not sure of).
  final LatLng? current;

  final Color line, pinStart, pinEnd, pinInk;

  const LiveRouteView({
    super.key,
    required this.path,
    this.fallback = const [],
    this.current,
    required this.line,
    required this.pinStart,
    required this.pinEnd,
    required this.pinInk,
  });

  @override
  State<LiveRouteView> createState() => _LiveRouteViewState();
}

class _LiveRouteViewState extends State<LiveRouteView> {
  final MapController _controller = MapController();

  /// The camera tracks the newest fix until the user pans/zooms; a recenter
  /// control turns it back on. Auto-centring over a manual pan would make the
  /// map impossible to read while moving.
  bool _follow = true;

  @override
  void didUpdateWidget(LiveRouteView old) {
    super.didUpdateWidget(old);
    final c = widget.current;
    if (_follow && c != null && c != old.current) {
      // Keep the user's own zoom; only recentre.
      _controller.move(c, _controller.camera.zoom);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hasPath = widget.path.length > 1;
    if (mapTilesAllowed && hasPath) return _map(context);

    // No consent (or no live path): paint the route with no network at all.
    final offsets = hasPath ? latLngsToUnitBox(widget.path) : widget.fallback;
    if (offsets.length < 2) return const SizedBox.shrink();
    final painted = CustomPaint(
      size: Size.infinite,
      painter: RouteMap(offsets,
          slow: widget.line,
          fast: widget.line,
          pinStart: widget.pinStart,
          pinEnd: widget.pinEnd,
          pinInk: widget.pinInk),
    );
    // Only offer the map when there is a live path to put on it.
    if (!hasPath) return painted;
    return Stack(children: [Positioned.fill(child: painted), _enableMapChip(context)]);
  }

  Widget _map(BuildContext context) {
    final p = P.of(context);
    final center = widget.current ?? widget.path.last;
    return Stack(children: [
      FlutterMap(
        mapController: _controller,
        options: MapOptions(
          initialCenter: center,
          initialZoom: 16,
          minZoom: 3,
          maxZoom: 18,
          // North-up; a rotating live map is disorienting and the route shape
          // would no longer match the summary's.
          interactionOptions: const InteractionOptions(
              flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
          onPositionChanged: (_, hasGesture) {
            if (hasGesture && _follow) setState(() => _follow = false);
          },
        ),
        children: [
          TileLayer(
            urlTemplate: _cartoUrl(Theme.of(context).brightness),
            subdomains: _cartoSubdomains,
            userAgentPackageName: 'wtf.openstrap.openstrap_edge',
          ),
          PolylineLayer(polylines: [
            Polyline(points: widget.path, strokeWidth: 4, color: widget.line),
          ]),
          if (widget.current != null)
            MarkerLayer(markers: [
              Marker(
                point: widget.current!,
                width: 18,
                height: 18,
                child: _dot(widget.line, widget.pinInk),
              ),
            ]),
          // Licence: the tile credit must be reachable wherever the basemap
          // is. A compact always-present control (not a full-width bar that
          // overflows a narrow card); the names are proper nouns, not
          // translated.
          const RichAttributionWidget(
            alignment: AttributionAlignment.bottomRight,
            showFlutterMapAttribution: false,
            attributions: [
              TextSourceAttribution('OpenStreetMap contributors'),
              TextSourceAttribution('CARTO'),
            ],
          ),
        ],
      ),
      if (!_follow)
        Positioned(
          right: 8,
          bottom: 8,
          child: Material(
            color: p.card,
            shape: const CircleBorder(),
            elevation: 2,
            child: IconButton(
              iconSize: 18,
              icon: Icon(LucideIcons.locateFixed, color: p.ink),
              tooltip:
                  AppLocalizations.of(context)?.mapRecenter ?? 'Recentre',
              onPressed: () {
                _controller.move(
                    widget.current ?? widget.path.last, _controller.camera.zoom);
                setState(() => _follow = true);
              },
            ),
          ),
        ),
    ]);
  }

  Widget _dot(Color fill, Color ring) => DecoratedBox(
        decoration: BoxDecoration(
          color: fill,
          shape: BoxShape.circle,
          border: Border.all(color: ring, width: 3),
        ),
      );

  /// The one-tap control that turns the basemap on. Worded so the outbound
  /// fetch is explicit — this is a consent flip, not a cosmetic toggle.
  Widget _enableMapChip(BuildContext context) {
    final p = P.of(context);
    final l = AppLocalizations.of(context);
    return Positioned(
      left: 8,
      bottom: 8,
      child: Material(
        color: p.card.withValues(alpha: 0.92),
        borderRadius: R.rSm,
        child: InkWell(
          borderRadius: R.rSm,
          onTap: () => setState(() => setMapTilesAllowed(true)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(LucideIcons.map, size: 14, color: p.ink2),
              const SizedBox(width: 6),
              Text(l?.mapShowStreets ?? 'Show streets map',
                  style: F.cap.copyWith(color: p.ink)),
            ]),
          ),
        ),
      ),
    );
  }
}
