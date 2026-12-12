import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'amsat_status.dart';
import 'satellite_tooltip.dart';
import 'world_map_layers.dart';

String worldCoordinates(WorldPoint point) =>
    '${point.lat.abs().toStringAsFixed(2)}° ${point.lat < 0 ? 'S' : 'N'}, '
    '${point.lon.abs().toStringAsFixed(2)}° ${point.lon < 0 ? 'W' : 'E'}';

class WorldMapControls extends StatelessWidget {
  const WorldMapControls({
    required this.onZoomIn,
    required this.onZoomOut,
    required this.scale,
    this.onCenter,
    this.onCenterObserver,
    this.touch = false,
    this.onPan,
    required this.onReset,
  });

  final VoidCallback onZoomIn;
  final VoidCallback onZoomOut;
  final double scale;
  final VoidCallback? onCenter;
  final VoidCallback? onCenterObserver;
  final VoidCallback onReset;
  final bool touch;
  final ValueChanged<Offset>? onPan;

  @override
  Widget build(BuildContext context) {
    final target = touch ? 48.0 : 34.0;
    final controls = DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xE0101820),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 6, right: 2),
            child: Tooltip(
              message: 'Scroll to zoom · Drag to pan',
              child: Text(
                '${(scale * 100).round()}%',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12,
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
              constraints: BoxConstraints.tightFor(
                width: target,
                height: target,
              ),
              padding: EdgeInsets.zero,
              iconSize: touch ? 21 : 18,
              color: Colors.white,
              tooltip: label,
              onPressed: action,
              icon: Icon(icon),
            ),
        ],
      ),
    );
    return CallbackShortcuts(
      bindings: {
        if (scale < 11.999)
          const SingleActivator(LogicalKeyboardKey.equal): onZoomIn,
        if (scale > 1.001)
          const SingleActivator(LogicalKeyboardKey.minus): onZoomOut,
        const SingleActivator(LogicalKeyboardKey.home): onReset,
        if (onPan case final pan?) ...{
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
              pan(const Offset(-48, 0)),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
              pan(const Offset(48, 0)),
          const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
              pan(const Offset(0, -48)),
          const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
              pan(const Offset(0, 48)),
        },
      },
      child: Semantics(container: true, label: 'Map controls', child: controls),
    );
  }
}

class WorldPositionIcon extends StatelessWidget {
  const WorldPositionIcon({
    super.key,
    required this.point,
    required this.name,
    required this.icon,
    required this.color,
    this.comment,
    this.size = 19,
  });

  final WorldPoint point;
  final String name;
  final IconData icon;
  final Color color;
  final AmsatCatalogComment? comment;
  final double size;

  @override
  Widget build(BuildContext context) => SatelliteTooltip(
    label: '$name · ${worldCoordinates(point)}',
    comment: comment,
    child: Icon(
      icon,
      color: color,
      size: size,
      shadows: const [Shadow(color: Colors.black, blurRadius: 5)],
    ),
  );
}
