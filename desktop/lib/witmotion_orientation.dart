import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ChangeNotifier;
import 'package:universal_ble/universal_ble.dart';

typedef WitMotionOrientation = ({double heading, double elevation});

double wrapAzimuth(double degrees) => degrees % 360;

/// The antenna's boresight follows the sensor's +Y axis. Project that axis
/// through the documented Z-Y-X rotation, then express it as azimuth/elevation.
/// Heading is clockwise from the sensor's yaw reference until aligned in-app.
WitMotionOrientation? decodeWitMotionOrientation(Uint8List packet) {
  // WT9011DCL-BT5.0 datasheet, section 6.1.1 (one 20-byte BLE notification).
  if (packet.length != 20 || packet[0] != 0x55 || packet[1] != 0x61) {
    return null;
  }
  final bytes = ByteData.sublistView(packet);
  double angle(int offset) =>
      bytes.getInt16(offset, Endian.little) * (math.pi / 32768);
  final roll = angle(14);
  final pitch = angle(16);
  final yaw = angle(18);
  final x = math.sin(pitch) * math.sin(roll);
  final y = math.cos(roll);
  final z = math.cos(pitch) * math.sin(roll);
  return (
    heading: wrapAzimuth((math.atan2(x, y) - yaw) * 180 / math.pi),
    elevation: math.atan2(z, math.sqrt(x * x + y * y)) * 180 / math.pi,
  );
}

/// An independent monitor. The only sensor operation after discovery is a
/// subscription to the default angle notification characteristic.
class WitMotionSensor extends ChangeNotifier {
  static const _timeout = Duration(seconds: 8);
  static const _scanDuration = Duration(seconds: 4);

  bool _disposed = false;
  bool _working = false;
  BleDevice? _device;
  StreamSubscription<bool>? _connection;
  StreamSubscription<Uint8List>? _notifications;
  Timer? _update;
  final _packetAge = Stopwatch();
  WitMotionOrientation? _latest;
  WitMotionOrientation? _reading;
  double? _headingOffset;
  String? _message;

  bool get working => _working;
  bool get connected => _device != null && _update != null;
  String? get message => _message;
  WitMotionOrientation? get reading => _reading;
  bool get canAlign => (_reading?.elevation.abs() ?? 90) < 88;
  bool get headingAligned => _headingOffset != null;
  double? get azimuth => !canAlign || _headingOffset == null
      ? null
      : wrapAzimuth(_reading!.heading + _headingOffset!);

  static bool _matches(String uuid, String shortId) =>
      uuid.toLowerCase() == '0000$shortId-0000-1000-8000-00805f9a34fb' ||
      BleUuidParser.stringOrNull(uuid) == BleUuidParser.string(shortId);

  Future<List<BleDevice>> scan() async {
    if (_disposed || _working || _device != null) return [];
    _working = true;
    _message = 'Scanning for WitMotion sensors…';
    notifyListeners();
    final found = <String, BleDevice>{};
    StreamSubscription<BleDevice>? results;
    var scanning = false;
    try {
      await UniversalBle.requestPermissions(withAndroidFineLocation: false);
      if (_disposed) return [];
      final availability = await UniversalBle.getBluetoothAvailabilityState();
      if (availability != AvailabilityState.poweredOn) {
        throw StateError('Bluetooth is unavailable. Check Bluetooth settings.');
      }
      if (_disposed) return [];
      results = UniversalBle.scanStream.listen((device) {
        final name = device.name?.toLowerCase() ?? '';
        if (name.startsWith('wt901') ||
            name.contains('witmotion') ||
            device.services.any((uuid) => _matches(uuid, 'ffe5'))) {
          found[device.deviceId] = device;
        }
      });
      await UniversalBle.startScan(
        platformConfig: PlatformConfig(
          android: AndroidOptions(
            legacy: true,
            requestLocationPermission: false,
          ),
        ),
      );
      scanning = true;
      await Future<void>.delayed(_scanDuration);
      _message = found.isEmpty
          ? 'No WitMotion sensor found. Turn it on and bring it within range.'
          : null;
      return found.values.toList();
    } on Exception catch (error) {
      _message = 'Sensor scan failed. $error';
      return [];
    } on StateError catch (error) {
      _message = error.message;
      return [];
    } finally {
      await results?.cancel();
      if (scanning) {
        await UniversalBle.stopScan().catchError((Object _) {});
      }
      _working = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> connect(BleDevice device) async {
    if (_disposed || _working || _device != null) return;
    _device = device;
    _working = true;
    _message = 'Connecting to ${device.name ?? 'WitMotion'}…';
    notifyListeners();
    final id = device.deviceId;
    try {
      await UniversalBle.connect(id, timeout: _timeout);
      if (_disposed) return;
      _connection = UniversalBle.connectionStream(id).listen((connected) {
        if (!connected && !_working) {
          unawaited(disconnect(message: 'WitMotion sensor disconnected.'));
        }
      });
      final services = await UniversalBle.discoverServices(
        id,
        timeout: _timeout,
      );
      if (_disposed) return;
      final channels = [
        for (final service in services)
          if (_matches(service.uuid, 'ffe5'))
            for (final characteristic in service.characteristics)
              if (_matches(characteristic.uuid, 'ffe4') &&
                  characteristic.properties.contains(
                    CharacteristicProperty.notify,
                  ))
                (service: service.uuid, characteristic: characteristic.uuid),
      ];
      if (channels.isEmpty) {
        await _closeConnection();
        _message = 'This device does not expose WitMotion angle notifications.';
        return;
      }
      final channel = channels.first;
      _notifications =
          UniversalBle.characteristicValueStream(
            id,
            channel.characteristic,
          ).listen((packet) {
            if (decodeWitMotionOrientation(packet) case final reading?) {
              _latest = reading;
              _packetAge.reset();
            }
          });
      _packetAge
        ..reset()
        ..start();
      await UniversalBle.subscribeNotifications(
        id,
        channel.service,
        channel.characteristic,
        timeout: _timeout,
      );
      if (_disposed) return;
      _message = 'Waiting for orientation readings…';
      _update = Timer.periodic(const Duration(milliseconds: 250), (_) {
        final stale = _packetAge.elapsed >= _timeout;
        final reading = stale ? null : _latest;
        final message = stale
            ? 'No recent orientation readings. Check the sensor connection.'
            : reading != null
            ? null
            : _message;
        if (reading == _reading && message == _message) return;
        _reading = reading;
        _message = message;
        notifyListeners();
      });
    } on Exception catch (error) {
      await _closeConnection();
      _message = 'WitMotion connection failed. $error';
    } finally {
      _working = false;
      if (_disposed) {
        // A connection can finish after its screen has already closed.
        await UniversalBle.disconnect(
          id,
          timeout: _timeout,
        ).catchError((Object _) {});
      } else {
        notifyListeners();
      }
    }
  }

  void alignAzimuth(double trueAzimuth) {
    if (!canAlign || !trueAzimuth.isFinite) return;
    _headingOffset = trueAzimuth - _reading!.heading;
    notifyListeners();
  }

  Future<void> disconnect({String? message}) async {
    if (_disposed || _working) return;
    _working = true;
    _message = message;
    final closed = _closeConnection();
    notifyListeners();
    await closed;
    _working = false;
    if (!_disposed) notifyListeners();
  }

  Future<void> _closeConnection() async {
    final device = _device;
    _device = null;
    _update?.cancel();
    _update = null;
    _latest = null;
    _reading = null;
    _headingOffset = null;
    _packetAge.stop();
    final notifications = _notifications;
    final connection = _connection;
    _notifications = null;
    _connection = null;
    await notifications?.cancel();
    await connection?.cancel();
    if (device != null) {
      await UniversalBle.disconnect(
        device.deviceId,
        timeout: _timeout,
      ).catchError((Object _) {});
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_closeConnection());
    super.dispose();
  }
}
