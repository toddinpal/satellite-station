import 'dart:math' as math;

import 'package:flutter/gestures.dart'
    show GestureBinding, PointerScrollEvent, PointerSignalEvent;
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'amsat_status.dart';
import 'basic_map_labels.dart';
import 'city_lights_texture.dart';
import 'map_display_options.dart';
import 'map_view.dart';
import 'round_world_map.dart';
import 'satellite_tooltip.dart';
import 'world_map_chrome.dart';
import 'world_map_layers.dart';

export 'map_view.dart';
export 'world_map_layers.dart' show MapLayer;

const _tileUrl = String.fromEnvironment(
  'SATELLITE_MAP_TILES',
  defaultValue: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
);

class WorldPlot extends StatefulWidget {
  const WorldPlot({
    super.key,
    required this.name,
    this.comment,
    required this.latitude,
    required this.longitude,
    this.observerLatitude,
    this.observerLongitude,
    this.heightKm,
    this.track = const [],
    this.sun,
    this.moon,
    required this.layers,
    required this.basemap,
    required this.view,
    required this.onDisplayChanged,
    this.touch = false,
    this.fillHeight = false,
  });

  final String? name;
  final AmsatCatalogComment? comment;
  final num? latitude;
  final num? longitude;
  final num? observerLatitude;
  final num? observerLongitude;
  final num? heightKm;
  final List<dynamic> track;
  final List<dynamic>? sun;
  final List<dynamic>? moon;
  final Set<MapLayer> layers;
  final Basemap basemap;
  final MapView view;
  final void Function(MapView, Set<MapLayer>, Basemap?) onDisplayChanged;
  final bool touch;
  final bool fillHeight;

  @override
  State<WorldPlot> createState() => _WorldPlotState();
}

class _WorldPlotState extends State<WorldPlot> {
  final _map = MapController();

  void _panRectangularMap(Offset offset) {
    final camera = _map.camera;
    final point = camera.projectAtZoom(camera.center) + offset;
    final worldWidth = camera.getWorldWidthAtZoom();
    _map.move(
      camera.unprojectAtZoom(Offset(point.dx % worldWidth, point.dy)),
      camera.zoom,
    );
  }

  void _onRectangularMapScroll(PointerSignalEvent event) {
    if (event is PointerScrollEvent &&
        event.scrollDelta.dx != 0 &&
        event.scrollDelta.dy == 0) {
      GestureBinding.instance.pointerSignalResolver.register(
        event,
        (_) => _panRectangularMap(event.scrollDelta),
      );
    }
  }

  @override
  void dispose() {
    _map.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final satellite = worldPoint([widget.latitude, widget.longitude]);
    final observer = worldPoint([
      widget.observerLatitude,
      widget.observerLongitude,
    ]);
    final sun = worldPoint(widget.sun);
    final moon = worldPoint(widget.moon);
    final round = widget.view.projection.isRound;
    final terrain = !round && widget.basemap == Basemap.terrain;
    final bundled = round || widget.basemap != Basemap.openStreetMap;
    final showCityLights = widget.layers.contains(MapLayer.cityLights);
    final location = satellite == null
        ? 'Waiting for a satellite position'
        : '${widget.name ?? 'Satellite'} · ${worldCoordinates(satellite)}';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 5,
          runSpacing: 3,
          children: [
            PopupMenuButton<MapProjection>(
              tooltip: 'Map projection',
              initialValue: widget.view.projection,
              onSelected: (projection) => widget.onDisplayChanged(
                widget.view.copyWith(projection: projection),
                widget.layers,
                null,
              ),
              itemBuilder: (context) => [
                for (final projection in MapProjection.values)
                  CheckedPopupMenuItem(
                    value: projection,
                    checked: widget.view.projection == projection,
                    child: Text(projection.label),
                  ),
              ],
              child: _MapMenuLabel(
                widget.view.projection.label,
                touch: widget.touch,
              ),
            ),
            Tooltip(
              message:
                  'Choose the basemap and overlays such as footprint, Maidenhead grid, and day/night shading.',
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  visualDensity: widget.touch
                      ? VisualDensity.standard
                      : VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 7),
                  minimumSize: Size(0, widget.touch ? 48 : 32),
                  tapTargetSize: widget.touch
                      ? MaterialTapTargetSize.padded
                      : MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () async {
                  final options = await showMapDisplayOptions(
                    context,
                    widget.view,
                    widget.layers,
                    widget.basemap,
                  );
                  if (mounted && options != null) {
                    if (options.basemap == Basemap.terrain &&
                        !widget.view.projection.isRound &&
                        observer != null) {
                      final camera = _map.camera;
                      _map.move(
                        _latLng(observer),
                        (camera.minZoom ?? 0) + 1.23,
                      );
                    }
                    widget.onDisplayChanged(
                      options.view,
                      options.layers,
                      options.basemap,
                    );
                  }
                },
                icon: const Icon(Icons.tune, size: 16),
                label: const Text('Map options'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        _viewport(
          round: round,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: CityLightsTexture(
              enabled: showCityLights,
              round: round,
              builder: (cityLights) => Stack(
                fit: StackFit.expand,
                children: [
                  if (round)
                    if (observer == null)
                      const Center(
                        child: Text(
                          'Set an observer location to center the map',
                        ),
                      )
                    else
                      RoundWorldMap(
                        view: widget.view,
                        layers: widget.layers,
                        observer: observer,
                        satellite: satellite,
                        name: widget.name,
                        comment: widget.comment,
                        heightKm: widget.heightKm,
                        sun: sun,
                        moon: moon,
                        track: widget.track,
                        cityLights: cityLights,
                        touch: widget.touch,
                      )
                  else
                    LayoutBuilder(
                      builder: (context, constraints) {
                        final overview =
                            math.log(constraints.maxWidth / 256) / math.ln2 +
                            1e-8;
                        final maximum = overview + math.log(12) / math.ln2;
                        final map = FlutterMap(
                          mapController: _map,
                          options: MapOptions(
                            initialCenter: terrain && observer != null
                                ? _latLng(observer)
                                : const LatLng(0, 0),
                            initialZoom: terrain && observer != null
                                ? overview + 1.23
                                : overview,
                            minZoom: overview,
                            maxZoom: maximum,
                            backgroundColor: const Color(0xFF24364A),
                            cameraConstraint:
                                const CameraConstraint.containLatitude(
                                  -mercatorLimit,
                                  mercatorLimit,
                                ),
                            interactionOptions: const InteractionOptions(
                              flags:
                                  InteractiveFlag.all & ~InteractiveFlag.rotate,
                            ),
                          ),
                          children: [
                            _WorldBasemap(
                              asset: switch (widget.basemap) {
                                Basemap.terrain => 'assets/terrain-world.jpg',
                                Basemap.basic => 'assets/basic-world.png',
                                Basemap.openStreetMap =>
                                  'assets/political-world-mercator.png',
                              },
                            ),
                            if (bundled) ...[
                              if (widget.view.details.contains(
                                MapDetail.labels,
                              ))
                                Builder(
                                  builder: (context) {
                                    final camera = MapCamera.of(context);
                                    final worldWidth = camera
                                        .getWorldWidthAtZoom();
                                    return BasicMapLabels(
                                      zoom: camera.zoom,
                                      project: (point) {
                                        final pixel = camera
                                            .getOffsetFromOrigin(point);
                                        return Offset(
                                          pixel.dx % worldWidth,
                                          pixel.dy,
                                        );
                                      },
                                    );
                                  },
                                ),
                            ] else
                              const _OpenStreetMapTiles(),
                            Builder(
                              builder: (context) {
                                final camera = MapCamera.of(context);
                                return SizedBox.expand(
                                  child: IgnorePointer(
                                    child: Semantics(
                                      container: true,
                                      label: 'Satellite ground track',
                                      child: CustomPaint(
                                        painter: WorldMapLayers(
                                          layers: widget.layers,
                                          satellite: satellite,
                                          heightKm: widget.heightKm,
                                          sun: sun,
                                          track: widget.track,
                                          view: widget.view,
                                          terrain: terrain,
                                          cityLights: cityLights,
                                          worldWidth: camera.crs.scale(
                                            camera.zoom,
                                          ),
                                          visible:
                                              camera.pixelOrigin & camera.size,
                                        ),
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                            MarkerLayer(
                              markers: [
                                if (sun != null &&
                                    widget.layers.contains(MapLayer.sun))
                                  _marker(
                                    sun,
                                    'Sun',
                                    Icons.wb_sunny_outlined,
                                    const Color(0xFFFFD462),
                                  ),
                                if (moon != null &&
                                    widget.layers.contains(MapLayer.moon))
                                  _marker(
                                    moon,
                                    'Moon',
                                    Icons.nightlight_round,
                                    const Color(0xFFDCE4FF),
                                  ),
                                if (satellite != null)
                                  _marker(
                                    satellite,
                                    widget.name ?? 'Satellite',
                                    Icons.adjust,
                                    Colors.white,
                                    comment: widget.comment,
                                  ),
                                if (observer != null)
                                  _marker(
                                    observer,
                                    'Observer',
                                    Icons.place,
                                    const Color(0xFF79E5D5),
                                  ),
                              ],
                            ),
                            Positioned(
                              left: widget.touch ? 5 : null,
                              right: 5,
                              top: 5,
                              child: Align(
                                alignment: Alignment.topRight,
                                child: Builder(
                                  builder: (context) {
                                    final camera = MapCamera.of(context);
                                    // Keep the centering controls useful from the world view.
                                    final centeredZoom = math.max(
                                      camera.zoom,
                                      overview + math.log(2.5) / math.ln2,
                                    );
                                    return WorldMapControls(
                                      touch: widget.touch,
                                      scale: math
                                          .pow(2, camera.zoom - overview)
                                          .toDouble(),
                                      onZoomIn: () => _map.move(
                                        camera.center,
                                        math.min(maximum, camera.zoom + .678),
                                      ),
                                      onZoomOut: () => _map.move(
                                        camera.center,
                                        math.max(overview, camera.zoom - .678),
                                      ),
                                      onCenter: satellite == null
                                          ? null
                                          : () => _map.move(
                                              _latLng(satellite),
                                              centeredZoom,
                                            ),
                                      onCenterObserver: observer == null
                                          ? null
                                          : () => _map.move(
                                              _latLng(observer),
                                              centeredZoom,
                                            ),
                                      onReset: () => _map.move(
                                        const LatLng(0, 0),
                                        overview,
                                      ),
                                      onPan: _panRectangularMap,
                                    );
                                  },
                                ),
                              ),
                            ),
                          ],
                        );
                        return Listener(
                          onPointerSignal: _onRectangularMapScroll,
                          child: map,
                        );
                      },
                    ),
                  Positioned(
                    left: 5,
                    bottom: 5,
                    right: 5,
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      spacing: 5,
                      runSpacing: 3,
                      children: [
                        if (satellite != null && widget.comment != null)
                          SatelliteTooltip(
                            comment: widget.comment,
                            child: _MapLabel(location),
                          )
                        else
                          IgnorePointer(child: _MapLabel(location)),
                        Wrap(
                          spacing: 3,
                          runSpacing: 3,
                          children: [
                            const IgnorePointer(
                              child: _MapLabel('geoBoundaries · CC BY 4.0'),
                            ),
                            if (bundled)
                              if (terrain)
                                const IgnorePointer(
                                  child: _MapLabel(
                                    'Terrain and labels: Natural Earth',
                                  ),
                                )
                              else
                                const IgnorePointer(
                                  child: _MapLabel('Labels: Natural Earth'),
                                )
                            else
                              Semantics(
                                link: true,
                                child: InkWell(
                                  onTap: () => launchUrl(
                                    Uri.https(
                                      'www.openstreetmap.org',
                                      '/copyright',
                                    ),
                                    mode: LaunchMode.externalApplication,
                                  ),
                                  child: const _MapLabel(
                                    '© OpenStreetMap contributors',
                                    underline: true,
                                  ),
                                ),
                              ),
                            if (showCityLights)
                              Semantics(
                                link: true,
                                child: InkWell(
                                  onTap: () => launchUrl(
                                    Uri.https(
                                      'science.nasa.gov',
                                      '/earth/earth-observatory/earth-at-night/maps/',
                                    ),
                                    mode: LaunchMode.externalApplication,
                                  ),
                                  child: const _MapLabel(
                                    'NASA Black Marble 2016',
                                    underline: true,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _viewport({required bool round, required Widget child}) => Expanded(
    flex: widget.fillHeight ? 1 : 0,
    child: AspectRatio(aspectRatio: round ? 1.75 : 2, child: child),
  );

  Marker _marker(
    WorldPoint point,
    String name,
    IconData icon,
    Color color, {
    AmsatCatalogComment? comment,
  }) => Marker(
    point: _latLng(point),
    width: 19,
    height: 19,
    child: WorldPositionIcon(
      point: point,
      name: name,
      icon: icon,
      color: color,
      comment: comment,
    ),
  );
}

class _WorldBasemap extends StatelessWidget {
  const _WorldBasemap({required this.asset});

  final String asset;

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    final width = camera.getWorldWidthAtZoom();
    final origin = camera.pixelOrigin;
    return IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          for (final left in visibleWorldOffsets(origin & camera.size, width))
            Positioned(
              left: left - origin.dx,
              top: -origin.dy,
              width: width,
              height: width,
              child: Image.asset(asset, fit: BoxFit.fill),
            ),
        ],
      ),
    );
  }
}

class _MapMenuLabel extends StatelessWidget {
  const _MapMenuLabel(this.label, {required this.touch});
  final String label;
  final bool touch;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: BoxConstraints(minHeight: touch ? 48 : 0),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [Text(label), const Icon(Icons.arrow_drop_down, size: 18)],
      ),
    ),
  );
}

class _OpenStreetMapTiles extends StatefulWidget {
  const _OpenStreetMapTiles();

  @override
  State<_OpenStreetMapTiles> createState() => _OpenStreetMapTilesState();
}

class _OpenStreetMapTilesState extends State<_OpenStreetMapTiles> {
  final _tiles = NetworkTileProvider(
    headers: {
      'User-Agent':
          'SatelliteStation/0.3 (+https://github.com/toddinpal/satellite-station)',
    },
    silenceExceptions: true,
    attemptDecodeOfHttpErrorResponses: false,
  );

  @override
  Widget build(BuildContext context) => TileLayer(
    urlTemplate: _tileUrl,
    userAgentPackageName: 'net.satellitestation.satellite_station',
    tileProvider: _tiles,
    panBuffer: 0,
    tileDisplay: const TileDisplay.instantaneous(),
  );
}

LatLng _latLng(WorldPoint point) =>
    LatLng(point.lat.clamp(-mercatorLimit, mercatorLimit), point.lon);

class _MapLabel extends StatelessWidget {
  const _MapLabel(this.text, {this.underline = false});
  final String text;
  final bool underline;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: const Color(0xE0101820),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      child: Text(
        text,
        style: TextStyle(
          color: Colors.white,
          fontSize: 10,
          decoration: underline ? TextDecoration.underline : null,
        ),
      ),
    ),
  );
}
