import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

enum _PlaceKind { country, city, ocean }

typedef _PlaceLabel = ({
  String name,
  LatLng location,
  double zoom,
  _PlaceKind kind,
});

class BasicMapLabels extends StatefulWidget {
  const BasicMapLabels({
    super.key,
    required this.zoom,
    required this.project,
    this.scale = 1,
    this.visible,
  });

  final double zoom;
  final Offset? Function(LatLng) project;
  final double scale;
  final Rect? visible;

  @override
  State<BasicMapLabels> createState() => _BasicMapLabelsState();
}

class _BasicMapLabelsState extends State<BasicMapLabels> {
  final _places = rootBundle.loadString('assets/basic-places.json').then((
    json,
  ) {
    final data = jsonDecode(json) as Map<String, dynamic>;
    return [
      for (final kind in _PlaceKind.values)
        for (final row in data[kind.name] as List<dynamic>)
          if (row case [
            final String name,
            final num lat,
            final num lon,
            final num zoom,
          ])
            (
              name: name,
              location: LatLng(lat.toDouble(), lon.toDouble()),
              zoom: zoom.toDouble(),
              kind: kind,
            ),
    ];
  });

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<_PlaceLabel>>(
      future: _places,
      builder: (context, snapshot) {
        return SizedBox.expand(
          child: IgnorePointer(
            child: CustomPaint(
              painter: _PlacePainter(
                project: widget.project,
                zoom: widget.zoom,
                scale: widget.scale,
                visible: widget.visible,
                labels: snapshot.data ?? const [],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PlacePainter extends CustomPainter {
  const _PlacePainter({
    required this.project,
    required this.zoom,
    required this.scale,
    required this.visible,
    required this.labels,
  });

  final Offset? Function(LatLng) project;
  final double zoom;
  final double scale;
  final Rect? visible;
  final List<_PlaceLabel> labels;

  @override
  void paint(Canvas canvas, Size size) {
    final occupied = <Rect>[];
    final viewport = visible ?? (Offset.zero & size);
    final painter = TextPainter(textDirection: TextDirection.ltr, maxLines: 1);
    final dot = Paint()..color = const Color(0xFF516470);
    const halo = Shadow(color: Color(0xFFF9FAF7), blurRadius: 2);

    for (final label in labels) {
      if (zoom < label.zoom) continue;
      final anchor = project(label.location);
      if (anchor == null || !viewport.contains(anchor)) continue;

      final isCity = label.kind == _PlaceKind.city;
      final isOcean = label.kind == _PlaceKind.ocean;
      final center = isCity ? anchor - Offset(0, 9 / scale) : anchor;
      painter.text = TextSpan(
        text: label.name,
        style: TextStyle(
          color: isOcean ? const Color(0xFF365B74) : const Color(0xFF424C50),
          fontSize: (isCity ? 10 : 11) / scale,
          fontStyle: isOcean ? FontStyle.italic : FontStyle.normal,
          fontWeight: label.kind == _PlaceKind.country
              ? FontWeight.w600
              : FontWeight.w500,
          shadows: const [halo],
        ),
      );
      painter.layout();
      final textBounds = Rect.fromCenter(
        center: center,
        width: painter.width,
        height: painter.height,
      );
      final bounds = textBounds.inflate(4 / scale);
      if (!viewport.contains(bounds.topLeft) ||
          !viewport.contains(bounds.bottomRight) ||
          occupied.any(bounds.overlaps)) {
        continue;
      }

      occupied.add(bounds);
      painter.paint(canvas, textBounds.topLeft);
      if (isCity) canvas.drawCircle(anchor, 1.7 / scale, dot);
    }
    painter.dispose();
  }

  @override
  bool shouldRepaint(_PlacePainter oldDelegate) =>
      oldDelegate.project != project ||
      oldDelegate.zoom != zoom ||
      oldDelegate.scale != scale ||
      oldDelegate.visible != visible ||
      oldDelegate.labels != labels;
}
