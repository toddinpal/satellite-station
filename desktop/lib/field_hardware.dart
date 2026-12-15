import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'bridge.dart';

class FieldHardware extends ChangeNotifier {
  FieldHardware({
    this.channel = const MethodChannel('satellite_station/field'),
  });

  final MethodChannel channel;
  StationMessage? radio;
  ({int azimuth, int elevation})? position;
  int? cableRotation;
  bool listening = false;
  String? radioError;
  String? voiceError;
  String? rotatorError;
  Timer? _voiceHeartbeat;
  int _voiceSequence = 0;
  int? _voicePress;
  Future<void>? _voiceRelease;
  bool voiceSending = false;
  Timer? _monitor;
  bool _polling = false;
  bool _closed = false;
  bool _moving = false;
  bool _planned = false;
  var _moveGeneration = 0;
  ({int azimuth, int elevation})? _commanded;
  int? _plannedAzimuth;
  DateTime? _positionAt;

  bool get radioConnected => radio != null;
  bool get voiceHeld => _voicePress != null;
  bool get voiceReady => _voiceRelease == null && radio?['voiceReady'] == true;
  bool get homing => _moving;
  bool get canPoint =>
      cableRotation != null && position != null && rotatorError == null;

  Future<void> connectRadio(int baud) async {
    radio = null;
    radioError = null;
    notifyListeners();
    try {
      radio = await _read('connectRadio', baud);
      voiceError = null;
      _startMonitoring();
    } on PlatformException catch (error) {
      radioError = error.message ?? 'Could not open the FT‑991A.';
    }
    if (!_closed) notifyListeners();
  }

  Future<List<StationMessage>> pairedRotators() async {
    final devices =
        await channel.invokeListMethod<Map>('pairedBluetooth') ?? [];
    return devices.map((device) => device.cast<String, dynamic>()).toList();
  }

  Future<void> connectRotator(String address) async {
    position = null;
    cableRotation = null;
    rotatorError = null;
    notifyListeners();
    try {
      _observe(await _read('connectRotator', address));
      _startMonitoring();
    } on PlatformException catch (error) {
      rotatorError = error.message ?? 'Could not open the RC2500.';
    }
    if (!_closed) notifyListeners();
  }

  Future<void> listen() async {
    try {
      final active = await channel.invokeMethod<bool>(
        listening ? 'stopAudio' : 'startAudio',
      );
      listening = active == true;
      radioError = null;
      _startMonitoring();
    } on PlatformException catch (error) {
      listening = false;
      radioError = error.message ?? 'Could not play USB audio.';
    }
    if (!_closed) notifyListeners();
  }

  void _startMonitoring() {
    if (_closed) return;
    _monitor ??= Timer.periodic(
      const Duration(seconds: 3),
      (_) => unawaited(_poll()),
    );
  }

  Future<void> _poll() async {
    if (_closed || _polling) return;
    _polling = true;
    try {
      if (radio != null) {
        try {
          radio = await _read('radioStatus');
        } on PlatformException catch (error) {
          radio = null;
          radioError = error.message;
        }
      }
      if (position != null && _commanded == null && !_moving) {
        try {
          _observe(await _read('rotatorPosition'));
        } catch (error) {
          position = null;
          cableRotation = null;
          rotatorError = error is PlatformException ? error.message : '$error';
        }
      }
      listening = await channel.invokeMethod<bool>('audioActive') == true;
    } on PlatformException {
      listening = false;
    } finally {
      _polling = false;
      if (!_closed) notifyListeners();
    }
  }

  Future<StationMessage> _read(String method, [Object? args]) async =>
      (await channel.invokeMapMethod<String, dynamic>(method, args))!;

  Future<int?> linkedReceiveFrequency() async {
    if (!radioConnected || voiceHeld) return null;
    final current = await _read('radioStatus');
    return current['transmitting'] == false && current['splitVerified'] == true
        ? current['vfoA'] as int?
        : null;
  }

  Future<bool> confirmReceiving() async {
    if (!radioConnected || voiceHeld) return false;
    final status = await _read('radioStatus');
    return !voiceHeld && status['transmitting'] == false;
  }

  Future<void> tune(
    StationMessage sample, {
    required bool Function() enabled,
    bool split = false,
    num? uplinkToneHz,
    int? txIntervalSeconds,
    int voiceWindowMs = 0,
    bool dialMoved = false,
  }) async {
    if (!radioConnected || !enabled() || sample['rxHz'] is! int) return;
    try {
      radio = await _read('tuneRadio', {
        'rxHz': sample['rxHz'],
        'mode': sample['downlinkMode'],
        if (split) ...{
          'txHz': sample['txHz'],
          'txMode': sample['uplinkMode'],
          if (uplinkToneHz != null) 'toneTenthsHz': (uplinkToneHz * 10).round(),
          'txIntervalSeconds': txIntervalSeconds,
          'voiceWindowMs': voiceWindowMs,
          if (dialMoved) 'dialMoved': true,
        },
      });
      radioError = null;
    } on PlatformException catch (error) {
      radioError = error.message;
      radio = null;
      await stopVoice();
    }
    if (!_closed) notifyListeners();
  }

  Future<void> startVoice() async {
    if (_closed || !voiceReady || voiceHeld) return;
    final id = ++_voiceSequence;
    _voicePress = id;
    voiceError = null;
    _voiceHeartbeat = Timer.periodic(const Duration(milliseconds: 300), (_) {
      unawaited(_keepVoice(id));
    });
    notifyListeners();
    try {
      final keyed = await channel.invokeMethod<bool>('startVoice', id);
      if (_closed || _voicePress != id) return;
      if (keyed == true) {
        voiceSending = true;
        listening = false;
        notifyListeners();
      } else {
        await stopVoice();
      }
    } on PlatformException catch (error) {
      if (_voicePress != id) return;
      voiceError = error.message ?? 'Phone PTT could not start.';
      await stopVoice();
    }
  }

  Future<void> _keepVoice(int id) async {
    if (_voicePress != id) return;
    try {
      if (await channel.invokeMethod<bool>('keepVoice', id) == true) return;
      if (_voicePress == id) {
        voiceError = 'Phone PTT ended. Hold again after checking the radio.';
        await stopVoice();
      }
    } on PlatformException catch (error) {
      if (_voicePress == id) {
        voiceError = error.message;
        await stopVoice();
      }
    }
  }

  Future<void> stopVoice() {
    final id = _voicePress;
    if (id == null) return _voiceRelease ?? Future.value();
    _voicePress = null;
    _voiceHeartbeat?.cancel();
    voiceSending = false;
    return _voiceRelease = _releaseVoice(id).whenComplete(() {
      _voiceRelease = null;
      if (!_closed) notifyListeners();
    });
  }

  Future<void> _releaseVoice(int id) async {
    try {
      await channel.invokeMethod<void>('stopVoice', id);
    } on PlatformException catch (error) {
      voiceError =
          error.message ?? 'Check the radio. PTT release was not confirmed.';
    }
  }

  Future<void> stopRadioTracking() async {
    await stopVoice();
    if (radio case final current?)
      radio = {...current, 'voiceReady': false, 'splitVerified': false};
    try {
      await channel.invokeMethod<void>('stopRadioTracking');
    } on MissingPluginException {
      // Component tests can run the tracking engine without an Android radio.
    } on PlatformException catch (error) {
      radioError = error.message;
    }
    if (!_closed) notifyListeners();
  }

  Future<void> calibrate() async {
    final reading = await _read('rotatorPosition');
    final az = reading['azimuth'] as int;
    if (signedDifference(0, az).abs() > 1) {
      throw StateError(
        'Bring the antenna to its physically untwisted 0° heading first.',
      );
    }
    position = (azimuth: az, elevation: reading['elevation'] as int);
    _positionAt = DateTime.now();
    cableRotation = signedDifference(0, az);
    rotatorError = null;
    if (!_closed) notifyListeners();
  }

  // The controller reports compass headings. Keep the continuous cable rotation
  // separately and stay five degrees inside the measured limits in field mode.
  static int signedDifference(int from, int to) =>
      (to - from + 180) % 360 - 180;

  void _observe(StationMessage reading) {
    final previous = position;
    final newPosition = (
      azimuth: reading['azimuth'] as int,
      elevation: reading['elevation'] as int,
    );
    final lastRead = _positionAt;
    position = newPosition;
    _positionAt = DateTime.now();
    if (previous != null && cableRotation != null) {
      final delta = signedDifference(previous.azimuth, newPosition.azimuth);
      final expected = _commanded == null
          ? 0
          : signedDifference(previous.azimuth, _commanded!.azimuth);
      final unexpected =
          delta.abs() > 2 &&
          (expected.sign != delta.sign || delta.abs() > expected.abs() + 3);
      if (lastRead == null ||
          _positionAt!.difference(lastRead) > const Duration(seconds: 10) ||
          delta.abs() > 35 ||
          unexpected) {
        cableRotation = null;
        throw StateError(
          'Cable rotation is unknown. Confirm the untwisted heading again.',
        );
      }
      cableRotation = cableRotation! + delta;
    }
  }

  Future<void> planPass(List<List<double>> path) async {
    if (!canPoint)
      throw StateError(
        'Confirm the antenna is untwisted at 0° before tracking.',
      );
    _observe(await _read('rotatorPosition'));
    var previous = position!.azimuth;
    var rotation = cableRotation!;
    for (final point in path) {
      final az = point[0].round() % 360;
      rotation += signedDifference(previous, az);
      if (rotation.abs() > 175 || point[1] < 0 || point[1] > 90) {
        throw StateError(
          'This pass crosses the measured cable travel. Automatic pointing is unavailable.',
        );
      }
      previous = az;
    }
    _planned = true;
    _plannedAzimuth = null;
  }

  Future<void> point(
    StationMessage sample, {
    required bool Function() enabled,
  }) async {
    if (!_planned) return;
    final generation = _moveGeneration;
    _observe(await _read('rotatorPosition'));
    if (!enabled() || generation != _moveGeneration) return;
    final current = position!;
    final sky = (sample['azimuthDeg'] as num).round() % 360;
    final rotation = _plannedAzimuth == null
        ? cableRotation! + signedDifference(current.azimuth, sky)
        : _plannedAzimuth! + signedDifference(_plannedAzimuth! % 360, sky);
    _plannedAzimuth = rotation;
    final elevation = (sample['elevationDeg'] as num).round();
    await _step(rotation, elevation, generation);
  }

  Future<void> _step(int targetRotation, int elevation, int generation) async {
    final rotation = cableRotation;
    if (rotation == null ||
        targetRotation.abs() > 175 ||
        elevation < 0 ||
        elevation > 90) {
      throw StateError('Antenna target is outside the verified cable travel.');
    }
    final here = position!;
    if (_commanded case final previous?) {
      // Read back the intermediate waypoint before issuing another command.
      if (signedDifference(here.azimuth, previous.azimuth).abs() > 2 ||
          (here.elevation - previous.elevation).abs() > 2)
        return;
    }
    final delta = (targetRotation - rotation).clamp(-30, 30);
    final azimuth = (here.azimuth + delta) % 360;
    final next = (azimuth: azimuth, elevation: elevation);
    if (next == here ||
        next == _commanded ||
        generation != _moveGeneration ||
        _closed)
      return;
    _commanded = next;
    await channel.invokeMethod<void>('pointRotator', {
      'azimuth': azimuth,
      'elevation': elevation,
    });
    if (!_closed) notifyListeners();
  }

  Future<void> home() async {
    if (!canPoint)
      throw StateError('Confirm the untwisted heading before returning home.');
    _moving = true;
    if (!_closed) notifyListeners();
    final generation = _moveGeneration;
    final deadline = DateTime.now().add(const Duration(minutes: 3));
    try {
      while (!_closed && generation == _moveGeneration) {
        _observe(await _read('rotatorPosition'));
        if (cableRotation!.abs() <= 1 && position!.elevation <= 1) return;
        if (DateTime.now().isAfter(deadline))
          throw StateError('The antenna did not reach Home.');
        await _step(0, 0, generation);
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    } finally {
      await stopTracking();
      _moving = false;
      if (!_closed) notifyListeners();
    }
  }

  Future<void> stopTracking() async {
    _moveGeneration++;
    final sent = _commanded != null;
    _commanded = null;
    _planned = false;
    if (sent) {
      try {
        await channel.invokeMethod<void>('stopRotator');
      } on PlatformException catch (error) {
        cableRotation = null;
        rotatorError = error.message;
      }
    }
    if (!_closed) notifyListeners();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _monitor?.cancel();
    await stopRadioTracking();
    await stopTracking();
    try {
      await channel.invokeMethod<void>('close');
    } on MissingPluginException {
      // Tests may exercise the tracker without Android hardware.
    }
  }
}
