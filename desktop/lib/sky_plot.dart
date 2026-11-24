import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

class SkyPoint {
  const SkyPoint(this.azimuth, this.elevation);
  final double azimuth;
  final double elevation;
}

class SkyMarker {
  const SkyMarker({
    required this.name,
    required this.point,
    required this.label,
    this.comment,
    this.selected = false,
    this.onSelect,
  });

  final String name;
  final SkyPoint point;
  final String label;
  final String? comment;
  final bool selected;
  final VoidCallback? onSelect;
}

class SkyPlot extends StatelessWidget {
  const SkyPlot({
    super.key,
    required this.trail,
    required this.target,
    this.markers = const [],
  });

  final List<SkyPoint> trail;
  final SkyPoint? target;
  final List<SkyMarker> markers;

  @override
  Widget build(BuildContext context) {
    final plot = CustomPaint(
      painter: _SkyPainter(trail, target),
      size: Size.infinite,
    );
    return Semantics(
      label: 'Polar sky plot. North at the top. The center is the zenith.',
      child: markers.isEmpty
          ? plot
          : LayoutBuilder(
              builder: (context, constraints) {
                final size = constraints.biggest;
                final radius = _plotRadius(size);
                if (radius == 0) return plot;
                const hitSize = 24.0;
                final spots = [
                  for (final marker in markers)
                    (
                      marker: marker,
                      position: _project(
                        size.center(Offset.zero),
                        radius,
                        marker.point,
                      ),
                    ),
                ];
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    plot,
                    for (final spot in spots)
                      Positioned(
                        left: spot.position.dx - hitSize / 2,
                        top: spot.position.dy - hitSize / 2,
                        child: _SkyMarkerButton(
                          size: hitSize,
                          choices: [
                            spot.marker,
                            for (final other in spots)
                              if (other.marker != spot.marker &&
                                  (other.position.dx - spot.position.dx).abs() <
                                      hitSize / 2 &&
                                  (other.position.dy - spot.position.dy).abs() <
                                      hitSize / 2)
                                other.marker,
                          ],
                        ),
                      ),
                  ],
                );
              },
            ),
    );
  }
}

class _SkyMarkerButton extends StatelessWidget {
  const _SkyMarkerButton({required this.size, required this.choices});

  final double size;
  final List<SkyMarker> choices;

  @override
  Widget build(BuildContext context) {
    final marker = choices.first;
    final dot = SizedBox.square(
      dimension: size,
      child: Center(
        child: Container(
          width: marker.selected ? 11 : 8,
          height: marker.selected ? 11 : 8,
          decoration: BoxDecoration(
            color: Color(marker.selected ? 0xFF8BF8E1 : 0xFF7FC9F0),
            shape: BoxShape.circle,
            border: Border.all(color: const Color(0xFF101D2A)),
          ),
        ),
      ),
    );
    return Tooltip(
      message: choices
          .map(
            (item) => [
              item.label,
              if (item.comment case final comment?) comment,
            ].join('\n'),
          )
          .join('\n\n'),
      child: Semantics(
        selected: marker.selected,
        child: Material(
          type: MaterialType.transparency,
          child: choices.length == 1
              ? InkResponse(
                  onTap: marker.onSelect,
                  radius: size / 2,
                  child: dot,
                )
              : PopupMenuButton<SkyMarker>(
                  enabled: marker.onSelect != null,
                  tooltip: '',
                  padding: EdgeInsets.zero,
                  onSelected: (item) => item.onSelect?.call(),
                  itemBuilder: (context) => [
                    for (final item in choices)
                      PopupMenuItem(
                        value: item,
                        child: switch (item.comment) {
                          final String comment => Tooltip(
                            message: comment,
                            child: Text(item.name),
                          ),
                          null => Text(item.name),
                        },
                      ),
                  ],
                  child: dot,
                ),
        ),
      ),
    );
  }
}

class _SkyPainter extends CustomPainter {
  const _SkyPainter(this.trail, this.target);
  final List<SkyPoint> trail;
  final SkyPoint? target;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = _plotRadius(size);
    if (radius == 0) return;
    final ring = Paint()
      ..color = const Color(0xFF304657)
      ..style = PaintingStyle.stroke;
    final grid = Paint()
      ..color = const Color(0xFF344E63)
      ..strokeWidth = 1;
    canvas.drawCircle(center, radius, Paint()..color = const Color(0xFF101D2A));
    for (final level in [1.0, 2 / 3, 1 / 3]) {
      canvas.drawCircle(center, radius * level, ring);
    }
    canvas.drawLine(
      center - Offset(radius, 0),
      center + Offset(radius, 0),
      grid,
    );
    canvas.drawLine(
      center - Offset(0, radius),
      center + Offset(0, radius),
      grid,
    );
    canvas.drawCircle(center, 2, grid);

    for (final (label, unit) in [
      ('N', const Offset(0, -1)),
      ('E', const Offset(1, 0)),
      ('S', const Offset(0, 1)),
      ('W', const Offset(-1, 0)),
    ]) {
      _label(
        canvas,
        label,
        center + unit * (radius + 14),
        const Color(0xFFBBCBDA),
      );
    }
    for (final degree in [30, 60]) {
      _label(
        canvas,
        '$degree°',
        center + Offset(14, -radius * (90 - degree) / 90),
        const Color(0xFF8FA6B9),
        size: 10,
      );
    }

    if (trail.length > 1) {
      final path = Path();
      final first = _project(center, radius, trail.first);
      path.moveTo(first.dx, first.dy);
      for (final sample in trail.skip(1)) {
        final point = _project(center, radius, sample);
        path.lineTo(point.dx, point.dy);
      }
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 2
          ..color = const Color(0xFF54BDE0),
      );
    }
    if (target case final point?) {
      final marker = _project(center, radius, point);
      canvas.drawCircle(marker, 12, Paint()..color = const Color(0x446AE3DA));
      canvas.drawCircle(marker, 5.5, Paint()..color = const Color(0xFF8BF8E1));
    }
  }

  void _label(
    Canvas canvas,
    String text,
    Offset center,
    Color color, {
    double size = 13,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: size,
          fontWeight: FontWeight.w600,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(
      canvas,
      center - Offset(painter.width / 2, painter.height / 2),
    );
    painter.dispose();
  }

  @override
  bool shouldRepaint(_SkyPainter oldDelegate) =>
      oldDelegate.target != target || oldDelegate.trail != trail;
}

double _plotRadius(Size size) =>
    math.max(0.0, math.min(size.width, size.height) / 2 - 23);

Offset _project(Offset center, double radius, SkyPoint point) {
  final angle = point.azimuth * math.pi / 180;
  final distance = radius * (90 - point.elevation.clamp(0, 90)) / 90;
  return center +
      Offset(math.sin(angle) * distance, -math.cos(angle) * distance);
}
