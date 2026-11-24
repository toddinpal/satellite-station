import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

enum MapLayer { footprint, grid, sun, moon, daylight }

typedef WorldPoint = ({double lat, double lon});

WorldPoint? worldPoint(Object? value) => switch (value) {
  [final num lat, final num lon] => (lat: lat.toDouble(), lon: lon.toDouble()),
  _ => null,
};

Offset projectWorld(WorldPoint point, Size size) => Offset(
  (point.lon + 180) / 360 * size.width,
  (90 - point.lat) / 180 * size.height,
);

class WorldMapLayers extends CustomPainter {
  const WorldMapLayers({
    required this.layers,
    required this.satellite,
    required this.heightKm,
    required this.sun,
    required this.track,
    required this.zoom,
    required this.visible,
  });

  final Set<MapLayer> layers;
  final WorldPoint? satellite;
  final num? heightKm;
  final WorldPoint? sun;
  final List<dynamic> track;
  final double zoom;
  final Rect visible;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    if (sun case final WorldPoint day when layers.contains(MapLayer.daylight)) {
      final night = (lat: -day.lat, lon: _longitude(day.lon + 180));
      _drawCap(
        canvas,
        size,
        night,
        math.pi / 2,
        const Color(0x8F101729),
        const Color(0xAAFFDA8E),
      );
    }
    if (layers.contains(MapLayer.grid)) _drawGrid(canvas, size);
    if (layers.contains(MapLayer.footprint) &&
        satellite != null &&
        heightKm != null &&
        heightKm! > 0) {
      const earthRadiusKm = 6371.0;
      final radius = math.acos(earthRadiusKm / (earthRadiusKm + heightKm!));
      _drawCap(
        canvas,
        size,
        satellite!,
        radius,
        const Color(0x3355E4D8),
        const Color(0xFF67EFDF),
      );
    }
    _drawGroundTrack(canvas, size);
    canvas.restore();
  }

  void _drawCap(
    Canvas canvas,
    Size size,
    WorldPoint center,
    double radius,
    Color fill,
    Color outline,
  ) {
    final centerLat = _radians(center.lat);
    final centerLon = _radians(center.lon);
    final cosLat = math.cos(centerLat);
    final sinLat = math.sin(centerLat);
    final cosRadius = math.cos(radius);
    final sinRadius = math.sin(radius);
    final path = Path();
    final step = 1 / zoom;
    final top = math.max(0, visible.top).toDouble();
    final bottom = math.min(size.height, visible.bottom);
    for (var y = top; y < bottom; y += step) {
      final latitude = math.pi * (0.5 - (y + step * 0.5) / size.height);
      final projection = math.cos(latitude) * cosLat;
      final bound = cosRadius - math.sin(latitude) * sinLat;
      if (bound >= projection) continue;
      if (bound <= -projection) {
        path.addRect(Rect.fromLTWH(0, y, size.width, step));
        continue;
      }
      final halfWidth =
          size.width *
          math.acos((bound / projection).clamp(-1.0, 1.0)) /
          (2 * math.pi);
      final x = (center.lon + 180) / 360 * size.width;
      final rect = Rect.fromLTRB(x - halfWidth, y, x + halfWidth, y + step);
      path.addRect(rect);
      if (rect.left < 0) path.addRect(rect.shift(Offset(size.width, 0)));
      if (rect.right > size.width)
        path.addRect(rect.shift(Offset(-size.width, 0)));
    }
    canvas.drawPath(path, Paint()..color = fill);

    final border = Paint()
      ..color = outline
      ..strokeWidth = 1.2 / zoom
      ..strokeCap = StrokeCap.round;
    Offset? previous;
    for (var angle = 0; angle <= 360; angle += 2) {
      final bearing = _radians(angle);
      final latitude = math.asin(
        (sinLat * cosRadius + cosLat * sinRadius * math.cos(bearing)).clamp(
          -1.0,
          1.0,
        ),
      );
      final longitude =
          centerLon +
          math.atan2(
            math.sin(bearing) * sinRadius * cosLat,
            cosRadius - sinLat * math.sin(latitude),
          );
      final pixel = projectWorld((
        lat: _degrees(latitude),
        lon: _longitude(_degrees(longitude)),
      ), size);
      if (previous case final start?) {
        _wrapLine(
          size.width,
          start,
          pixel,
          (from, to) => canvas.drawLine(from, to, border),
        );
      }
      previous = pixel;
    }
  }

  void _drawGroundTrack(Canvas canvas, Size size) {
    final edge = Paint()
      ..color = const Color(0xFF172536)
      ..strokeWidth = 4 / zoom
      ..strokeCap = StrokeCap.round;
    final line = Paint()
      ..color = const Color(0xFFFFB452)
      ..strokeWidth = 2 / zoom
      ..strokeCap = StrokeCap.round;
    var remaining = 23 / zoom;
    Offset? previous;
    for (final point in track) {
      final coordinate = worldPoint(point);
      if (coordinate == null) {
        previous = null;
        remaining = 23 / zoom;
        continue;
      }
      final pixel = projectWorld(coordinate, size);
      if (previous case final start?) {
        _wrapLine(size.width, start, pixel, (from, to) {
          canvas.drawLine(from, to, edge);
          canvas.drawLine(from, to, line);
        });
      }
      previous = pixel;
    }
    previous = null;
    for (final point in track) {
      final coordinate = worldPoint(point);
      if (coordinate == null) {
        previous = null;
        remaining = 23 / zoom;
        continue;
      }
      final pixel = projectWorld(coordinate, size);
      if (previous case final start?) {
        final delta = Offset(
          _wrapDelta(pixel.dx - start.dx, size.width),
          pixel.dy - start.dy,
        );
        final length = delta.distance;
        while (length >= remaining && length > 0) {
          final tip = start + delta * (remaining / length);
          final center = Offset(tip.dx % size.width, tip.dy);
          final forward = delta / length * (5 / zoom);
          final wing = Offset(-forward.dy, forward.dx) * 0.65;
          for (final shift in [-size.width, 0.0, size.width]) {
            final mark = center + Offset(shift, 0);
            final arrow = Path()
              ..moveTo((mark - forward + wing).dx, (mark - forward + wing).dy)
              ..lineTo(mark.dx, mark.dy)
              ..lineTo((mark - forward - wing).dx, (mark - forward - wing).dy);
            edge.style = PaintingStyle.stroke;
            line.style = PaintingStyle.stroke;
            canvas.drawPath(arrow, edge);
            canvas.drawPath(arrow, line);
          }
          remaining += 42 / zoom;
        }
        remaining -= length;
      }
      previous = pixel;
    }
  }

  void _drawGrid(Canvas canvas, Size size) {
    const alphabet = 'ABCDEFGHIJKLMNOPQR';
    final field = zoom < 5;
    final divisions = field ? 18 : 180;
    final cell = Size(size.width / divisions, size.height / divisions);
    final startX = (visible.left / cell.width).floor().clamp(0, divisions);
    final endX = (visible.right / cell.width).ceil().clamp(0, divisions);
    final startY = (visible.top / cell.height).floor().clamp(0, divisions);
    final endY = (visible.bottom / cell.height).ceil().clamp(0, divisions);
    final grid = Paint()
      ..color = const Color(0x807FC4FF)
      ..strokeWidth = 0.7 / zoom;
    for (var x = startX; x <= endX; x++) {
      canvas.drawLine(
        Offset(x * cell.width, visible.top),
        Offset(x * cell.width, visible.bottom),
        grid,
      );
    }
    for (var y = startY; y <= endY; y++) {
      canvas.drawLine(
        Offset(visible.left, y * cell.height),
        Offset(visible.right, y * cell.height),
        grid,
      );
    }
    if (cell.height * zoom < 10 || cell.width * zoom < (field ? 16 : 23))
      return;
    final label = TextPainter(textDirection: TextDirection.ltr);
    for (var row = startY; row < endY; row++) {
      final latitude = divisions - 1 - row;
      for (var col = startX; col < endX; col++) {
        final value = field
            ? '${alphabet[col]}${alphabet[latitude]}'
            : '${alphabet[col ~/ 10]}${alphabet[latitude ~/ 10]}${col % 10}${latitude % 10}';
        label.text = TextSpan(
          text: value,
          style: TextStyle(
            color: const Color(0xFFEAF4FF),
            fontSize: 8 / zoom,
            fontWeight: FontWeight.w600,
            shadows: const [Shadow(color: Colors.black, blurRadius: 3)],
          ),
        );
        label.layout();
        label.paint(
          canvas,
          Offset(col * cell.width + 2 / zoom, row * cell.height + 1 / zoom),
        );
      }
    }
    label.dispose();
  }

  double _wrapDelta(double delta, double width) =>
      delta.abs() > width / 2 ? delta - delta.sign * width : delta;

  void _wrapLine(
    double width,
    Offset start,
    Offset end,
    void Function(Offset, Offset) draw,
  ) {
    final dx = end.dx - start.dx;
    final shift = dx - _wrapDelta(dx, width);
    final offset = Offset(shift, 0);
    draw(start, end - offset);
    if (shift != 0) draw(start + offset, end);
  }

  @override
  bool shouldRepaint(covariant WorldMapLayers old) =>
      old.layers != layers ||
      old.satellite != satellite ||
      old.heightKm != heightKm ||
      old.sun != sun ||
      old.zoom != zoom ||
      old.visible != visible ||
      old.track != track;
}

double _longitude(double value) => (value + 180) % 360 - 180;
double _radians(num value) => value * math.pi / 180;
double _degrees(double value) => value * 180 / math.pi;
