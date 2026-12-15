import 'package:flutter_test/flutter_test.dart';
import 'package:satellite_station/observer_geometry.dart';
import 'package:satellite_station/station_dde.dart';

void main() {
  test('publishes WiSP-compatible telemetry only for in-range satellites', () {
    final sample = {
      'azimuthDeg': 91.7,
      'elevationDeg': 1.9,
      'txHz': 435132865,
      'rxHz': 145962393,
      'uplinkMode': 'LSB',
      'downlinkMode': 'USB',
      'orbitPhase': 209.5,
      'rangeRateKmS': -4.915472,
    };
    expect(
      stationDdeText('AO-73', sample),
      'SNAO-73 AZ91.7 EL1.9 UP435132865 UMLSB DN145962393 DMUSB MA209.5 RR-4.915472',
    );
    expect(
      stationDdeText('AO-73', {...sample, 'elevationDeg': -1}),
      '** No Satellite **',
    );
  });

  test(
    'a satellite above a second observer is overhead and has zero nadir squint',
    () {
      final site = gridCenter('DM79MR')!;
      final geometry = observerGeometry(
        {
          'satelliteLatitudeDeg': site.latitude,
          'satelliteLongitudeDeg': site.longitude,
          'satelliteHeightKm': 450,
        },
        site.latitude,
        site.longitude,
      )!;
      expect(geometry['elevationDeg'], closeTo(90, 1e-4));
      expect(geometry['rangeKm'], closeTo(450, 1e-6));
      expect(geometry['nadirSquintDeg'], lessThan(0.3));
    },
  );
}
