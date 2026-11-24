import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import 'world_map_layers.dart';

export 'world_map_layers.dart' show MapLayer;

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
    required this.onLayerChanged,
  });

  final String? name;
  final String? comment;
  final num? latitude;
  final num? longitude;
  final num? observerLatitude;
  final num? observerLongitude;
  final num? heightKm;
  final List<dynamic> track;
  final List<dynamic>? sun;
  final List<dynamic>? moon;
  final Set<MapLayer> layers;
  final ValueChanged<MapLayer> onLayerChanged;

  @override
  State<WorldPlot> createState() => _WorldPlotState();
}

class _WorldPlotState extends State<WorldPlot> {
  final _viewport = TransformationController();
  bool _dragging = false;

  @override
  void dispose() {
    _viewport.dispose();
    super.dispose();
  }

  void _place(Size size, double scale, Offset anchor) {
    final center = size.center(Offset.zero);
    final dx = (center.dx - anchor.dx * scale).clamp(
      size.width * (1 - scale),
      0.0,
    );
    final dy = (center.dy - anchor.dy * scale).clamp(
      size.height * (1 - scale),
      0.0,
    );
    _viewport.value = Matrix4.diagonal3Values(scale, scale, 1)
      ..setTranslationRaw(dx, dy, 0);
  }

  void _zoom(Size size, double factor) => _place(
    size,
    (_viewport.value.getMaxScaleOnAxis() * factor).clamp(1.0, 12.0),
    _viewport.toScene(size.center(Offset.zero)),
  );

  void _keepScrollOnMap(PointerSignalEvent event) {
    if (event is PointerScrollEvent && event.scrollDelta != Offset.zero) {
      // The viewer handles the signal. Claim it before the dashboard scroll view does.
      GestureBinding.instance.pointerSignalResolver.register(event, (_) {});
    }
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
    final location = satellite == null
        ? 'Waiting for a satellite position'
        : '${widget.name ?? 'Satellite'} · ${_coordinates(satellite)}';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 5,
          runSpacing: 3,
          children: [
            for (final (layer, name, description) in const [
              (
                MapLayer.footprint,
                'Footprint',
                'Geometric radio horizon at 0° elevation',
              ),
              (
                MapLayer.grid,
                'Maidenhead',
                'Maidenhead fields and grid squares',
              ),
              (MapLayer.sun, 'Sun', 'Subsolar point'),
              (MapLayer.moon, 'Moon', 'Sublunar point'),
              (MapLayer.daylight, 'Day/night', 'Shade the night side of Earth'),
            ])
              Tooltip(
                message: description,
                child: FilterChip(
                  label: Text(name),
                  selected: widget.layers.contains(layer),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onSelected: (_) => widget.onLayerChanged(layer),
                ),
              ),
          ],
        ),
        const SizedBox(height: 4),
        AspectRatio(
          aspectRatio: 2,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: LayoutBuilder(
              builder: (context, bounds) {
                final size = bounds.biggest;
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
                        maxScale: 12,
                        onInteractionUpdate: (details) {
                          if (!_dragging &&
                              details.focalPointDelta != Offset.zero) {
                            setState(() => _dragging = true);
                          }
                        },
                        onInteractionEnd: (_) {
                          if (_dragging) setState(() => _dragging = false);
                        },
                        child: Listener(
                          behavior: HitTestBehavior.opaque,
                          onPointerSignal: _keepScrollOnMap,
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              const Image(
                                image: AssetImage('assets/political-world.png'),
                                fit: BoxFit.fill,
                                excludeFromSemantics: true,
                              ),
                              ValueListenableBuilder<Matrix4>(
                                valueListenable: _viewport,
                                builder: (context, transform, _) {
                                  final zoom = transform.getMaxScaleOnAxis();
                                  final visible = Rect.fromPoints(
                                    _viewport.toScene(Offset.zero),
                                    _viewport.toScene(
                                      Offset(size.width, size.height),
                                    ),
                                  );
                                  return Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      Semantics(
                                        label: 'Satellite ground track',
                                        child: CustomPaint(
                                          painter: WorldMapLayers(
                                            layers: widget.layers,
                                            satellite: satellite,
                                            heightKm: widget.heightKm,
                                            sun: sun,
                                            track: widget.track,
                                            zoom: zoom,
                                            visible: visible,
                                          ),
                                        ),
                                      ),
                                      if (sun != null &&
                                          widget.layers.contains(MapLayer.sun))
                                        _marker(
                                          size,
                                          sun,
                                          zoom,
                                          'Sun',
                                          Icons.wb_sunny_outlined,
                                          const Color(0xFFFFD462),
                                        ),
                                      if (moon != null &&
                                          widget.layers.contains(MapLayer.moon))
                                        _marker(
                                          size,
                                          moon,
                                          zoom,
                                          'Moon',
                                          Icons.nightlight_round,
                                          const Color(0xFFDCE4FF),
                                        ),
                                      if (satellite != null)
                                        _marker(
                                          size,
                                          satellite,
                                          zoom,
                                          widget.name ?? 'Satellite',
                                          Icons.adjust,
                                          Colors.white,
                                          comment: widget.comment,
                                        ),
                                      if (observer != null)
                                        _marker(
                                          size,
                                          observer,
                                          zoom,
                                          'Observer',
                                          Icons.place,
                                          const Color(0xFF79E5D5),
                                        ),
                                    ],
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      right: 5,
                      top: 5,
                      child: ValueListenableBuilder<Matrix4>(
                        valueListenable: _viewport,
                        builder: (context, matrix, _) => _MapControls(
                          scale: matrix.getMaxScaleOnAxis(),
                          onZoomIn: () => _zoom(size, 1.6),
                          onZoomOut: () => _zoom(size, 1 / 1.6),
                          onCenter: satellite == null
                              ? null
                              : () => _place(
                                  size,
                                  matrix.getMaxScaleOnAxis().clamp(2.5, 12.0),
                                  projectWorld(satellite, size),
                                ),
                          onCenterObserver: observer == null
                              ? null
                              : () => _place(
                                  size,
                                  matrix.getMaxScaleOnAxis().clamp(2.5, 12.0),
                                  projectWorld(observer, size),
                                ),
                          onReset: () => _viewport.value = Matrix4.identity(),
                        ),
                      ),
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
                            Tooltip(
                              message: widget.comment!,
                              child: _MapLabel(location),
                            )
                          else
                            IgnorePointer(child: _MapLabel(location)),
                          const IgnorePointer(
                            child: _MapLabel('geoBoundaries · CC BY 4.0'),
                          ),
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _marker(
    Size size,
    WorldPoint point,
    double zoom,
    String name,
    IconData icon,
    Color color, {
    String? comment,
  }) {
    final offset = projectWorld(point, size);
    final diameter = 19 / zoom;
    return Positioned(
      left: (offset.dx - diameter / 2).clamp(
        0.0,
        (size.width - diameter).clamp(0.0, double.infinity),
      ),
      top: (offset.dy - diameter / 2).clamp(
        0.0,
        (size.height - diameter).clamp(0.0, double.infinity),
      ),
      child: Tooltip(
        message:
            '$name · ${_coordinates(point)}${comment == null ? '' : '\n$comment'}',
        child: Icon(
          icon,
          color: color,
          size: diameter,
          shadows: const [Shadow(color: Colors.black, blurRadius: 5)],
        ),
      ),
    );
  }
}

String _coordinates(WorldPoint point) =>
    '${point.lat.abs().toStringAsFixed(2)}° ${point.lat < 0 ? 'S' : 'N'}, '
    '${point.lon.abs().toStringAsFixed(2)}° ${point.lon < 0 ? 'W' : 'E'}';

class _MapControls extends StatelessWidget {
  const _MapControls({
    required this.onZoomIn,
    required this.onZoomOut,
    required this.scale,
    this.onCenter,
    this.onCenterObserver,
    required this.onReset,
  });

  final VoidCallback onZoomIn;
  final VoidCallback onZoomOut;
  final double scale;
  final VoidCallback? onCenter;
  final VoidCallback? onCenterObserver;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: const Color(0xE0101820),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 6, right: 2),
          child: Tooltip(
            message: 'Scroll to zoom · Drag to pan when zoomed',
            child: Text(
              '${(scale * 100).round()}%',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 10,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        for (final (icon, label, action) in [
          (Icons.remove, 'Zoom out', scale > 1.001 ? onZoomOut : null),
          (Icons.add, 'Zoom in', scale < 11.999 ? onZoomIn : null),
          (Icons.my_location, 'Center on satellite', onCenter),
          (Icons.place, 'Center on observer', onCenterObserver),
          (Icons.public, 'Reset world map', onReset),
        ])
          IconButton(
            constraints: const BoxConstraints.tightFor(width: 30, height: 29),
            padding: EdgeInsets.zero,
            iconSize: 16,
            color: Colors.white,
            tooltip: label,
            onPressed: action,
            icon: Icon(icon),
          ),
      ],
    ),
  );
}

class _MapLabel extends StatelessWidget {
  const _MapLabel(this.text);
  final String text;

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
        style: const TextStyle(color: Colors.white, fontSize: 10),
      ),
    ),
  );
}
