import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import 'map_view.dart';

enum MapLayer { footprint, grid, sun, moon, daylight, cityLights }

typedef WorldPoint = ({double lat, double lon});

const mercatorLimit = 85.0511287798066;

WorldPoint? worldPoint(Object? value) => switch (value) {
  [final num lat, final num lon] => (lat: lat.toDouble(), lon: lon.toDouble()),
  _ => null,
};

Offset projectWorld(WorldPoint point, Size size) => Offset(
  (point.lon + 180) / 360 * size.width,
  _worldY(point.lat) * size.height,
);

Iterable<double> visibleWorldOffsets(Rect visible, double worldWidth) sync* {
  final first = (visible.left / worldWidth).floor();
  final end = (visible.right / worldWidth).ceil();
  for (var world = first; world < end; world++) {
    yield world * worldWidth;
  }
}

double _worldY(double latitude) {
  final sine = math.sin(
    _radians(latitude.clamp(-mercatorLimit, mercatorLimit)),
  );
  return 0.5 - math.log((1 + sine) / (1 - sine)) / (4 * math.pi);
}

double _latitudeAtY(double fraction) {
  final exponent = math.pi * (1 - 2 * fraction.clamp(0.0, 1.0));
  return math.atan((math.exp(exponent) - math.exp(-exponent)) / 2);
}

class WorldMapLayers extends CustomPainter {
  const WorldMapLayers({
    required this.layers,
    required this.satellite,
    required this.heightKm,
    required this.sun,
    required this.track,
    required this.worldWidth,
    required this.visible,
    required this.view,
    this.terrain = false,
    this.cityLights,
  });

  final Set<MapLayer> layers;
  final WorldPoint? satellite;
  final num? heightKm;
  final WorldPoint? sun;
  final List<dynamic> track;
  final double worldWidth;
  final Rect visible;
  final MapView view;
  final bool terrain;
  final ui.Image? cityLights;

  @override
  void paint(Canvas canvas, Size viewportSize) {
    canvas.save();
    canvas.clipRect(Offset.zero & viewportSize);
    final size = Size.square(worldWidth);
    final bounds = Offset.zero & size;
    for (final left in visibleWorldOffsets(visible, worldWidth)) {
      final worldVisible = visible.shift(Offset(-left, 0)).intersect(bounds);
      canvas.save();
      canvas.translate(left - visible.left, -visible.top);
      canvas.clipRect(bounds, doAntiAlias: false);
      _paintWorld(canvas, size, worldVisible);
      canvas.restore();
    }
    canvas.restore();
  }

  void _paintWorld(Canvas canvas, Size size, Rect worldVisible) {
    final shadeNight = layers.contains(MapLayer.daylight);
    final lights =
        layers.contains(MapLayer.cityLights) && view.cityLightIntensity > 0
        ? cityLights
        : null;
    if (sun case final WorldPoint day when shadeNight || lights != null) {
      final night = (lat: -day.lat, lon: _longitude(day.lon + 180));
      _drawCap(
        canvas,
        size,
        night,
        math.pi / 2,
        shadeNight
            ? const Color(0xFF101729).withValues(alpha: view.nightOpacity)
            : null,
        shadeNight && !terrain ? const Color(0xAAFFDA8E) : null,
        worldVisible,
        illumination: lights,
      );
    }
    if (layers.contains(MapLayer.grid)) _drawGrid(canvas, size, worldVisible);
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
        worldVisible,
      );
    }
    if (view.details.contains(MapDetail.track)) _drawGroundTrack(canvas, size);
  }

  void _drawCap(
    Canvas canvas,
    Size size,
    WorldPoint center,
    double radius,
    Color? fill,
    Color? outline,
    Rect worldVisible, {
    ui.Image? illumination,
  }) {
    final centerLat = _radians(center.lat);
    final centerLon = _radians(center.lon);
    final cosLat = math.cos(centerLat);
    final sinLat = math.sin(centerLat);
    final cosRadius = math.cos(radius);
    final sinRadius = math.sin(radius);
    final path = Path();
    const step = 1.0;
    final top = worldVisible.top;
    final bottom = worldVisible.bottom;
    for (var y = top; y < bottom; y += step) {
      final latitude = _latitudeAtY((y + step * 0.5) / size.height);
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
    if (fill != null) canvas.drawPath(path, Paint()..color = fill);
    if (illumination != null) {
      canvas.save();
      canvas.clipPath(path);
      canvas.drawImageRect(
        illumination,
        Rect.fromLTWH(
          0,
          0,
          illumination.width.toDouble(),
          illumination.height.toDouble(),
        ),
        Offset.zero & size,
        Paint()
          ..color = Colors.white.withValues(alpha: view.cityLightIntensity)
          ..filterQuality = FilterQuality.medium,
      );
      canvas.restore();
    }

    if (outline == null) return;
    final border = Paint()
      ..color = outline
      ..strokeWidth = 1.2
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
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    final line = Paint()
      ..color = const Color(0xFFFFB452)
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    var remaining = 23.0;
    Offset? previous;
    for (final point in track) {
      final coordinate = worldPoint(point);
      if (coordinate == null) {
        previous = null;
        remaining = 23.0;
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
    if (!view.details.contains(MapDetail.arrows)) return;
    previous = null;
    for (final point in track) {
      final coordinate = worldPoint(point);
      if (coordinate == null) {
        previous = null;
        remaining = 23.0;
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
          final forward = delta / length * 5;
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
          remaining += 42;
        }
        remaining -= length;
      }
      previous = pixel;
    }
  }

  void _drawGrid(Canvas canvas, Size size, Rect worldVisible) {
    const alphabet = 'ABCDEFGHIJKLMNOPQR';
    final field = size.width < 180 * 23;
    final divisions = field ? 18 : 180;
    final cellWidth = size.width / divisions;
    final startX = (worldVisible.left / cellWidth).floor().clamp(0, divisions);
    final endX = (worldVisible.right / cellWidth).ceil().clamp(0, divisions);
    double gridRow(double y) =>
        (90 - _degrees(_latitudeAtY(y / size.height))) * divisions / 180;
    double rowY(int row) => _worldY(90 - row * 180 / divisions) * size.height;
    final startY = gridRow(worldVisible.top).floor().clamp(0, divisions);
    final endY = gridRow(worldVisible.bottom).ceil().clamp(0, divisions);
    final grid = Paint()
      ..color = terrain ? const Color(0xB8323439) : const Color(0x807FC4FF)
      ..strokeWidth = terrain && field ? 1.1 : 0.7;
    for (var x = startX; x <= endX; x++) {
      canvas.drawLine(
        Offset(x * cellWidth, worldVisible.top),
        Offset(x * cellWidth, worldVisible.bottom),
        grid,
      );
    }
    for (var y = startY; y <= endY; y++) {
      canvas.drawLine(
        Offset(worldVisible.left, rowY(y)),
        Offset(worldVisible.right, rowY(y)),
        grid,
      );
    }
    if (cellWidth < (field ? 16 : 23)) return;
    final label = TextPainter(textDirection: TextDirection.ltr);
    final labelSize = terrain && field
        ? (cellWidth * 0.16).clamp(9.0, 15.0).toDouble()
        : 8.0;
    for (var row = startY; row < endY; row++) {
      final top = rowY(row);
      final rowHeight = rowY(row + 1) - top;
      if (rowHeight < labelSize + 2) continue;
      final latitude = divisions - 1 - row;
      for (var col = startX; col < endX; col++) {
        final value = field
            ? '${alphabet[col]}${alphabet[latitude]}'
            : '${alphabet[col ~/ 10]}${alphabet[latitude ~/ 10]}${col % 10}${latitude % 10}';
        label.text = TextSpan(
          text: value,
          style: TextStyle(
            color: terrain ? const Color(0xFF171D29) : const Color(0xFFEAF4FF),
            fontSize: labelSize,
            fontWeight: terrain ? FontWeight.w800 : FontWeight.w600,
            shadows: terrain
                ? const [Shadow(color: Color(0xCBECF4FF), blurRadius: 2)]
                : const [Shadow(color: Colors.black, blurRadius: 3)],
          ),
        );
        label.layout();
        label.paint(
          canvas,
          terrain
              ? Offset(
                  col * cellWidth + (cellWidth - label.width) / 2,
                  top + (rowHeight - label.height) / 2,
                )
              : Offset(col * cellWidth + 2, top + 1),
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
      old.terrain != terrain ||
      old.layers != layers ||
      old.satellite != satellite ||
      old.heightKm != heightKm ||
      old.sun != sun ||
      old.worldWidth != worldWidth ||
      old.visible != visible ||
      old.view != view ||
      old.cityLights != cityLights ||
      old.track != track;
}

double _longitude(double value) => (value + 180) % 360 - 180;
double _radians(num value) => value * math.pi / 180;
double _degrees(double value) => value * 180 / math.pi;
