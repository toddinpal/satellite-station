import 'package:flutter/services.dart';

import 'bridge.dart';

const _channel = MethodChannel('satellite_station/dde');

Future<void> stopStationDde() => _channel.invokeMethod<void>('stop');

Future<void> publishStationDde(String? name, StationMessage? position) =>
    _channel.invokeMethod<void>('publish', stationDdeText(name, position));

String stationDdeText(String? name, StationMessage? position) {
  final elevation = position?['elevationDeg'];
  final azimuth = position?['azimuthDeg'];
  if (name == null ||
      elevation is! num ||
      azimuth is! num ||
      elevation <= 0 ||
      position?['celestialBody'] != null) {
    return '** No Satellite **';
  }
  String token(Object? value) =>
      (value?.toString() ?? '').replaceAll(RegExp('[^A-Za-z0-9_.+/-]'), '-');
  String number(String key, int decimals) =>
      (position?[key] as num? ?? 0).toStringAsFixed(decimals);
  return 'SN${token(name)} AZ${azimuth.toStringAsFixed(1)} EL${elevation.toStringAsFixed(1)} '
      'UP${number('txHz', 0)} UM${token(position?['uplinkMode'])} '
      'DN${number('rxHz', 0)} DM${token(position?['downlinkMode'])} '
      'MA${number('orbitPhase', 1)} RR${number('rangeRateKmS', 6)}';
}
