import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:satellite_station/witmotion_orientation.dart';
import 'package:universal_ble/universal_ble.dart';

class SimulatedWitMotion extends UniversalBlePlatform {
  static const service = '0000ffe5-0000-1000-8000-00805f9a34fb';
  static const angles = '0000ffe4-0000-1000-8000-00805f9a34fb';
  BleConnectionState state = BleConnectionState.disconnected;
  BleInputProperty? subscription;

  @override
  Future<void> connect(
    String deviceId, {
    Duration? connectionTimeout,
    bool autoConnect = false,
    ConnectionPlatformConfig? platformConfig,
  }) async {
    state = BleConnectionState.connected;
    updateConnection(deviceId, true);
  }

  @override
  Future<BleConnectionState> getConnectionState(String deviceId) async => state;

  @override
  Future<void> disconnect(String deviceId) async {
    state = BleConnectionState.disconnected;
    updateConnection(deviceId, false);
  }

  @override
  Future<List<BleService>> discoverServices(
    String deviceId,
    bool withDescriptors,
  ) async => [
    BleService(service, [
      BleCharacteristic(angles, [CharacteristicProperty.notify], []),
    ]),
  ];

  @override
  Future<void> setNotifiable(
    String deviceId,
    String service,
    String characteristic,
    BleInputProperty input,
  ) async {
    expect(service, SimulatedWitMotion.service);
    expect(characteristic, angles);
    subscription = input;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Uint8List packet({double roll = 0, double pitch = 0, double yaw = 0}) {
  final bytes = ByteData(20)
    ..setUint8(0, 0x55)
    ..setUint8(1, 0x61)
    ..setInt16(14, (roll * 32768 / 180).round(), Endian.little)
    ..setInt16(16, (pitch * 32768 / 180).round(), Endian.little)
    ..setInt16(18, (yaw * 32768 / 180).round(), Endian.little);
  return bytes.buffer.asUint8List();
}

void main() {
  test('decodes signed little-endian elevation and clockwise heading', () {
    final sample = decodeWitMotionOrientation(packet(roll: -15, yaw: -120))!;
    expect(sample.elevation, closeTo(-15, 0.01));
    expect(sample.heading, closeTo(120, 0.01));
    expect(wrapAzimuth(-5), 355);
    expect(wrapAzimuth(365), 5);
  });

  test('projects the forward axis for combined roll, pitch and yaw', () {
    final sample = decodeWitMotionOrientation(
      packet(roll: 45, pitch: 30, yaw: 10),
    )!;
    expect(sample.elevation, closeTo(37.761, 0.01));
    expect(sample.heading, closeTo(16.565, 0.01));
    expect(decodeWitMotionOrientation(packet(roll: 90))!.elevation, 90);
  });

  test('ignores truncated packets and unrelated notifications', () {
    expect(decodeWitMotionOrientation(Uint8List(0)), isNull);
    expect(decodeWitMotionOrientation(packet().sublist(0, 19)), isNull);
    expect(decodeWitMotionOrientation(packet()..[0] = 0), isNull);
    expect(decodeWitMotionOrientation(packet()..[1] = 0x71), isNull);
  });

  test(
    'subscribes to the sensor and clears the reference on disconnect',
    () async {
      final ble = SimulatedWitMotion();
      UniversalBle.setInstance(ble);
      final sensor = WitMotionSensor();
      addTearDown(sensor.dispose);
      await sensor.connect(
        BleDevice(deviceId: 'station-sensor', name: 'WT9011DCL'),
      );
      expect(sensor.connected, isTrue);
      expect(ble.subscription, BleInputProperty.notification);
      ble.updateCharacteristicValue(
        'station-sensor',
        SimulatedWitMotion.angles,
        packet(roll: 25, yaw: 45),
        null,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(sensor.reading?.elevation, closeTo(25, 0.01));
      expect(sensor.azimuth, isNull);
      sensor.alignAzimuth(325);
      expect(sensor.azimuth, 325);
      await sensor.disconnect();
      expect(sensor.reading, isNull);
      expect(sensor.headingAligned, isFalse);
    },
  );
}
