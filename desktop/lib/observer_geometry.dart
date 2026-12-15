import 'dart:math' as math;

import 'bridge.dart';

({double latitude, double longitude})? gridCenter(String locator) {
  final grid = locator.trim().toUpperCase();
  if (!RegExp(r'^[A-R]{2}\d{2}(?:[A-X]{2}(?:\d{2})?)?$').hasMatch(grid))
    return null;
  double center(int axis) {
    var degrees =
        (grid.codeUnitAt(axis) - 65) * 10.0 + int.parse(grid[axis + 2]);
    var size = 1.0;
    if (grid.length >= 6) {
      size /= 24;
      degrees += (grid.codeUnitAt(axis + 4) - 65) * size;
    }
    if (grid.length == 8) {
      size /= 10;
      degrees += int.parse(grid[axis + 6]) * size;
    }
    return degrees + size / 2 - 90;
  }

  return (latitude: center(1), longitude: center(0) * 2);
}

StationMessage? observerGeometry(
  StationMessage? satellite,
  double latitude,
  double longitude, {
  double observerHeightKm = 0,
}) {
  if (satellite case {
    'satelliteLatitudeDeg': final num satLat,
    'satelliteLongitudeDeg': final num satLon,
    'satelliteHeightKm': final num height,
  }) {
    const radians = math.pi / 180;
    const eccentricitySquared = 0.00669437999014;
    ({double x, double y, double z}) earthFixed(num lat, num lon, num km) {
      final sinLat = math.sin(lat * radians);
      final cosLat = math.cos(lat * radians);
      final radius =
          6378.137 / math.sqrt(1 - eccentricitySquared * sinLat * sinLat);
      return (
        x: (radius + km) * cosLat * math.cos(lon * radians),
        y: (radius + km) * cosLat * math.sin(lon * radians),
        z: (radius * (1 - eccentricitySquared) + km) * sinLat,
      );
    }

    final site = earthFixed(latitude, longitude, observerHeightKm);
    final sat = earthFixed(satLat, satLon, height);
    final dx = sat.x - site.x;
    final dy = sat.y - site.y;
    final dz = sat.z - site.z;
    final sinLat = math.sin(latitude * radians);
    final cosLat = math.cos(latitude * radians);
    final sinLon = math.sin(longitude * radians);
    final cosLon = math.cos(longitude * radians);
    final east = -sinLon * dx + cosLon * dy;
    final north = -sinLat * cosLon * dx - sinLat * sinLon * dy + cosLat * dz;
    final up = cosLat * cosLon * dx + cosLat * sinLon * dy + sinLat * dz;
    final range = math.sqrt(dx * dx + dy * dy + dz * dz);
    if (!range.isFinite || range == 0) return null;
    final radius = math.sqrt(sat.x * sat.x + sat.y * sat.y + sat.z * sat.z);
    final nadir = (sat.x * dx + sat.y * dy + sat.z * dz) / (radius * range);
    return {
      'azimuthDeg': (math.atan2(east, north) / radians + 360) % 360,
      'elevationDeg': math.asin((up / range).clamp(-1.0, 1.0)) / radians,
      'rangeKm': range,
      'nadirSquintDeg': math.acos(nadir.clamp(-1.0, 1.0)) / radians,
    };
  }
  return null;
}
