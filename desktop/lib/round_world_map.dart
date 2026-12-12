import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:material_ui/material_ui.dart';

import 'basic_map_labels.dart';
import 'city_lights_texture.dart';
import 'map_view.dart';
import 'amsat_status.dart';
import 'world_map_chrome.dart';
import 'world_map_layers.dart';

const _earthRadiusKm = 6371.0;
const _maxZoom = 12.0;

double _rad(double degrees) => degrees * math.pi / 180;

class AzimuthalProjection {
  const AzimuthalProjection(this.observer, this.type);

  final WorldPoint observer;
  final MapProjection type;

  double radiusForAngle(double radians) => type == MapProjection.equalArea
      ? math.sin(radians / 2)
      : radians / math.pi;

  // One unit is the disk radius. North is up and east is right.
  Offset? project(WorldPoint point) {
    final latitude = _rad(point.lat);
    final origin = _rad(observer.lat);
    final delta = _rad(point.lon - observer.lon);
    final sinLat = math.sin(latitude);
    final cosLat = math.cos(latitude);
    final north =
        math.cos(origin) * sinLat - math.sin(origin) * cosLat * math.cos(delta);
    final east = cosLat * math.sin(delta);
    final along =
        math.sin(origin) * sinLat + math.cos(origin) * cosLat * math.cos(delta);
    final tangent = math.sqrt(north * north + east * east);
    if (tangent < 1e-12) return along < 0 ? null : Offset.zero;
    final radius = radiusForAngle(math.atan2(tangent, along));
    return Offset(east, -north) * (radius / tangent);
  }
}

class RoundWorldMap extends StatefulWidget {
  const RoundWorldMap({
    super.key,
    required this.view,
    required this.layers,
    required this.observer,
    required this.satellite,
    required this.name,
    required this.comment,
    required this.heightKm,
    required this.sun,
    required this.moon,
    required this.track,
    this.cityLights,
    this.touch = false,
  });

  final MapView view;
  final Set<MapLayer> layers;
  final WorldPoint observer;
  final WorldPoint? satellite;
  final String? name;
  final AmsatCatalogComment? comment;
  final num? heightKm;
  final WorldPoint? sun;
  final WorldPoint? moon;
  final List<dynamic> track;
  final ui.Image? cityLights;
  final bool touch;

  @override
  State<RoundWorldMap> createState() => _RoundWorldMapState();
}

class _RoundWorldMapState extends State<RoundWorldMap> {
  final _viewport = TransformationController();
  ui.FragmentShader? _shader;
  ui.Image? _texture;
  bool _loadFailed = false;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    _loadMap();
  }

  @override
  void didUpdateWidget(RoundWorldMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.observer != widget.observer ||
        oldWidget.view.projection != widget.view.projection) {
      // Reset the view once the new station-centered geometry is on screen.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _viewport.value = Matrix4.identity();
      });
    }
  }

  Future<void> _loadMap() async {
    try {
      final program = await ui.FragmentProgram.fromAsset(
        'shaders/round_world.frag',
      );
      final image = await loadMapTexture('assets/basic-world-geographic.png');
      if (!mounted) {
        image.dispose();
        return;
      }
      setState(() {
        _texture = image;
        _shader = program.fragmentShader();
      });
    } catch (_) {
      if (mounted) setState(() => _loadFailed = true);
    }
  }

  @override
  void dispose() {
    _shader?.dispose();
    _texture?.dispose();
    _viewport.dispose();
    super.dispose();
  }

  void _place(Size size, Offset anchor, double zoom) {
    final center = size.center(Offset.zero);
    final x = (center.dx - anchor.dx * zoom).clamp(
      size.width * (1 - zoom),
      0.0,
    );
    final y = (center.dy - anchor.dy * zoom).clamp(
      size.height * (1 - zoom),
      0.0,
    );
    _viewport.value = Matrix4.diagonal3Values(zoom, zoom, 1)
      ..setTranslationRaw(x, y, 0);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final size = bounds.biggest;
      final center = size.center(Offset.zero);
      final radius = math.max(1.0, size.shortestSide / 2 - 9);
      final disk = Rect.fromCircle(center: center, radius: radius);
      final projection = AzimuthalProjection(
        widget.observer,
        widget.view.projection,
      );
      Offset? project(WorldPoint point) {
        final offset = projection.project(point);
        return offset == null ? null : center + offset * radius;
      }

      return ColoredBox(
        color: const Color(0xFF172737),
        child: ListenableBuilder(
          listenable: _viewport,
          builder: (context, _) {
            final zoom = _viewport.value.getMaxScaleOnAxis();
            final visible = Rect.fromPoints(
              _viewport.toScene(Offset.zero),
              _viewport.toScene(Offset(size.width, size.height)),
            );
            final selected = widget.satellite;
            final target = selected == null ? null : project(selected);
            final showSun = widget.layers.contains(MapLayer.sun);
            final showMoon = widget.layers.contains(MapLayer.moon);
            return Stack(
              fit: StackFit.expand,
              children: [
                MouseRegion(
                  cursor: _dragging
                      ? SystemMouseCursors.grabbing
                      : SystemMouseCursors.grab,
                  child: InteractiveViewer(
                    transformationController: _viewport,
                    minScale: 1,
                    maxScale: _maxZoom,
                    trackpadScrollCausesScale: true,
                    onInteractionStart: (details) {
                      if (details.pointerCount == 1 && zoom > 1) {
                        setState(() => _dragging = true);
                      }
                    },
                    onInteractionEnd: (_) {
                      if (_dragging) setState(() => _dragging = false);
                    },
                    child: Listener(
                      behavior: HitTestBehavior.opaque,
                      onPointerSignal: (event) {
                        if (event is PointerScrollEvent) {
                          GestureBinding.instance.pointerSignalResolver
                              .register(event, (_) {});
                        }
                      },
                      child: ClipPath(
                        clipper: _MapDisk(disk),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            IgnorePointer(
                              child: Semantics(
                                container: true,
                                label: 'Satellite ground track',
                                child: CustomPaint(
                                  painter: _RoundPainter(
                                    projection: projection,
                                    disk: disk,
                                    visible: visible,
                                    zoom: zoom,
                                    shader: _shader,
                                    texture: _texture,
                                    cityLights: widget.cityLights,
                                    layers: widget.layers,
                                    view: widget.view,
                                    track: widget.track,
                                    sun: widget.sun,
                                    satellite: selected,
                                    heightKm: widget.heightKm,
                                  ),
                                ),
                              ),
                            ),
                            if (widget.view.details.contains(MapDetail.labels))
                              BasicMapLabels(
                                zoom: 1.35 + math.log(zoom) / math.ln2,
                                scale: zoom,
                                visible: visible,
                                project: (LatLng point) => project((
                                  lat: point.latitude,
                                  lon: point.longitude,
                                )),
                              ),
                            if (widget.sun case final WorldPoint sun
                                when showSun)
                              _marker(
                                project(sun),
                                sun,
                                'Sun',
                                Icons.wb_sunny_outlined,
                                const Color(0xFFFFD462),
                                zoom,
                              ),
                            if (widget.moon case final WorldPoint moon
                                when showMoon)
                              _marker(
                                project(moon),
                                moon,
                                'Moon',
                                Icons.nightlight_round,
                                const Color(0xFFDCE4FF),
                                zoom,
                              ),
                            if (selected != null)
                              _marker(
                                target,
                                selected,
                                widget.name ?? 'Satellite',
                                Icons.adjust,
                                Colors.white,
                                zoom,
                                comment: widget.comment,
                              ),
                            _marker(
                              center,
                              widget.observer,
                              'Observer',
                              Icons.place,
                              const Color(0xFF79E5D5),
                              zoom,
                            ),
                            if (_loadFailed)
                              const Align(
                                alignment: Alignment(0, 0.55),
                                child: Text('Round basemap could not load'),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: widget.touch ? 5 : null,
                  right: 5,
                  top: 5,
                  child: Align(
                    alignment: Alignment.topRight,
                    child: WorldMapControls(
                      touch: widget.touch,
                      scale: zoom,
                      onZoomIn: () => _place(
                        size,
                        _viewport.toScene(center),
                        math.min(_maxZoom, zoom * 1.6),
                      ),
                      onZoomOut: () => _place(
                        size,
                        _viewport.toScene(center),
                        math.max(1.0, zoom / 1.6),
                      ),
                      onCenter: target == null
                          ? null
                          : () => _place(size, target, math.max(2.5, zoom)),
                      onCenterObserver: () =>
                          _place(size, center, math.max(2.5, zoom)),
                      onReset: () => _viewport.value = Matrix4.identity(),
                      onPan: (offset) => _place(
                        size,
                        _viewport.toScene(center + offset),
                        zoom,
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      );
    },
  );

  Widget _marker(
    Offset? center,
    WorldPoint point,
    String name,
    IconData icon,
    Color color,
    double zoom, {
    AmsatCatalogComment? comment,
  }) {
    if (center == null) return const SizedBox.shrink();
    final diameter = 19 / zoom;
    return Positioned(
      left: center.dx - diameter / 2,
      top: center.dy - diameter / 2,
      width: diameter,
      height: diameter,
      child: WorldPositionIcon(
        point: point,
        name: name,
        icon: icon,
        color: color,
        size: diameter,
        comment: comment,
      ),
    );
  }
}

class _MapDisk extends CustomClipper<Path> {
  const _MapDisk(this.bounds);
  final Rect bounds;

  @override
  Path getClip(Size size) => Path()..addOval(bounds);

  @override
  bool shouldReclip(_MapDisk oldClipper) => oldClipper.bounds != bounds;
}

class _RoundPainter extends CustomPainter {
  const _RoundPainter({
    required this.projection,
    required this.disk,
    required this.visible,
    required this.zoom,
    required this.shader,
    required this.texture,
    required this.cityLights,
    required this.layers,
    required this.view,
    required this.track,
    required this.sun,
    required this.satellite,
    required this.heightKm,
  });

  final AzimuthalProjection projection;
  final Rect disk;
  final Rect visible;
  final double zoom;
  final ui.FragmentShader? shader;
  final ui.Image? texture;
  final ui.Image? cityLights;
  final Set<MapLayer> layers;
  final MapView view;
  final List<dynamic> track;
  final WorldPoint? sun;
  final WorldPoint? satellite;
  final num? heightKm;

  double get radius => disk.width / 2;

  Offset? _project(WorldPoint point) {
    final offset = projection.project(point);
    return offset == null ? null : disk.center + offset * radius;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final background = Paint()..color = const Color(0xFFAECEE1);
    if (shader case final program? when texture != null) {
      final showNight = layers.contains(MapLayer.daylight) && sun != null;
      final lights = layers.contains(MapLayer.cityLights) && sun != null
          ? cityLights
          : null;
      final footprint =
          layers.contains(MapLayer.footprint) && (heightKm ?? 0) > 0
          ? satellite
          : null;
      final values = <double>[
        disk.center.dx,
        disk.center.dy,
        radius,
        projection.type == MapProjection.equalArea ? 1 : 0,
        _rad(projection.observer.lat),
        _rad(projection.observer.lon),
        ..._unit(sun),
        showNight ? view.nightOpacity : -1,
        ..._unit(footprint),
        footprint == null ? 2 : _earthRadiusKm / (_earthRadiusKm + heightKm!),
        1.2 * math.pi / (radius * zoom),
        lights == null ? 0 : view.cityLightIntensity,
      ];
      for (var i = 0; i < values.length; i++) {
        program.setFloat(i, values[i]);
      }
      program.setImageSampler(0, texture!);
      program.setImageSampler(1, lights ?? texture!);
      background.shader = program;
    }
    canvas.drawCircle(disk.center, radius, background);
    if (layers.contains(MapLayer.grid)) _drawGrid(canvas);
    if (view.details.contains(MapDetail.rings)) _drawRanges(canvas);
    if (view.details.contains(MapDetail.track)) _drawTrack(canvas);
    _drawLabel(canvas, 'N', disk.topCenter + Offset(0, 10 / zoom));
  }

  List<double> _unit(WorldPoint? point) {
    if (point == null) return const [0, 0, 0];
    final latitude = _rad(point.lat);
    final longitude = _rad(point.lon);
    return [
      math.cos(latitude) * math.cos(longitude),
      math.cos(latitude) * math.sin(longitude),
      math.sin(latitude),
    ];
  }

  bool _continuous(Offset? previous, Offset? next) =>
      previous != null &&
      next != null &&
      (next - previous).distance < radius / 2;

  void _drawGrid(Canvas canvas) {
    final line = Paint()
      ..color = const Color(0xAA4980A4)
      ..strokeWidth = 0.65 / zoom
      ..style = PaintingStyle.stroke;
    final grid = Path();

    void curve(int start, int stop, WorldPoint Function(double) sample) {
      Offset? last;
      for (var step = start; step <= stop; step += 2) {
        final point = _project(sample(step.toDouble()));
        if (point != null) {
          if (_continuous(last, point)) {
            grid.lineTo(point.dx, point.dy);
          } else {
            grid.moveTo(point.dx, point.dy);
          }
        }
        last = point;
      }
    }

    for (var lat = -80.0; lat <= 80; lat += 10) {
      curve(-180, 180, (lon) => (lat: lat, lon: lon));
    }
    for (var lon = -180.0; lon < 180; lon += 20) {
      curve(-90, 90, (lat) => (lat: lat, lon: lon));
    }
    canvas.drawPath(grid, line);
    if (zoom < 2) return;
    const fields = 'ABCDEFGHIJKLMNOPQR';
    for (var y = 0; y < 18; y++) {
      for (var x = 0; x < 18; x++) {
        final point = _project((lat: -85.0 + y * 10, lon: -170.0 + x * 20));
        if (point != null && visible.contains(point)) {
          _drawLabel(canvas, '${fields[x]}${fields[y]}', point);
        }
      }
    }
  }

  void _drawRanges(Canvas canvas) {
    final line = Paint()
      ..color = const Color(0x9A213A56)
      ..strokeWidth = 0.8 / zoom
      ..style = PaintingStyle.stroke;
    for (final (distance, label) in const [
      (5000, '5,000 km'),
      (10000, '10,000 km'),
      (15000, '15,000 km'),
    ]) {
      final ring =
          projection.radiusForAngle(distance / _earthRadiusKm) * radius;
      canvas.drawCircle(disk.center, ring, line);
      _drawLabel(canvas, label, disk.center - Offset(0, ring + 8 / zoom));
    }
  }

  void _drawTrack(Canvas canvas) {
    final edge = Paint()
      ..color = const Color(0xFF172536)
      ..strokeWidth = 4 / zoom
      ..strokeCap = StrokeCap.round;
    final line = Paint()
      ..color = const Color(0xFFFFB452)
      ..strokeWidth = 2 / zoom
      ..strokeCap = StrokeCap.round;
    final arrows = view.details.contains(MapDetail.arrows);
    Offset? previous;
    var remaining = 23 / zoom;
    for (final item in track) {
      final coordinate = worldPoint(item);
      final next = coordinate == null ? null : _project(coordinate);
      final start = previous;
      previous = next;
      if (start == null || next == null || !_continuous(start, next)) {
        remaining = 23 / zoom;
        continue;
      }
      canvas.drawLine(start, next, edge);
      canvas.drawLine(start, next, line);
      if (!arrows) continue;
      final delta = next - start;
      final length = delta.distance;
      if (length == 0) continue;
      final forward = delta / length * (5 / zoom);
      final wing = Offset(-forward.dy, forward.dx) * 0.65;
      while (length >= remaining) {
        final tip = start + delta * (remaining / length);
        for (final stroke in [edge, line]) {
          canvas.drawLine(tip - forward + wing, tip, stroke);
          canvas.drawLine(tip - forward - wing, tip, stroke);
        }
        remaining += 42 / zoom;
      }
      remaining -= length;
    }
  }

  void _drawLabel(Canvas canvas, String text, Offset center) {
    if (!visible.contains(center)) return;
    final label = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: const Color(0xFF182C40),
          fontSize: 9 / zoom,
          fontWeight: FontWeight.w600,
          shadows: const [Shadow(color: Color(0xFFF7F9FF), blurRadius: 2)],
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    label.paint(canvas, center - Offset(label.width / 2, label.height / 2));
    label.dispose();
  }

  @override
  bool shouldRepaint(_RoundPainter old) =>
      old.projection.observer != projection.observer ||
      old.projection.type != projection.type ||
      old.disk != disk ||
      old.visible != visible ||
      old.zoom != zoom ||
      old.shader != shader ||
      old.texture != texture ||
      old.cityLights != cityLights ||
      old.layers != layers ||
      old.view != view ||
      old.track != track ||
      old.sun != sun ||
      old.satellite != satellite ||
      old.heightKm != heightKm;
}
