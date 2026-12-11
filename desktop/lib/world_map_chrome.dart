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
            message: 'Scroll to zoom · Drag to pan',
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
