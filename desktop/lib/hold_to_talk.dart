import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'mobile_connection.dart';
import 'ptt_button.dart';

class HoldToTalk extends StatefulWidget {
  const HoldToTalk({
    super.key,
    required this.station,
    required this.enabled,
    required this.disabledReason,
    required this.pauseListening,
    required this.resumeListening,
  });

  final MobileStationConnection station;
  final bool enabled;
  final String disabledReason;
  final bool Function() pauseListening;
  final void Function(bool resume) resumeListening;

  @override
  State<HoldToTalk> createState() => _HoldToTalkState();
}

class _VoicePress {
  _VoicePress(this.id, this.client);

  final int id;
  final HttpClient client;
  bool held = true;
  bool sentAudio = false;
  bool? resume;
  Future<void>? release;
}

class _HoldToTalkState extends State<HoldToTalk> {
  static const _mic = MethodChannel('satellite_station/voice_microphone');
  late final AppLifecycleListener _lifecycle;
  _VoicePress? _press;
  bool _keyed = false;
  bool _disposing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onInactive: _release);
  }

  @override
  void didUpdateWidget(covariant HoldToTalk oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) _release();
  }

  void _begin() {
    if (_press != null || !widget.enabled || !widget.station.connected) return;
    final press = _VoicePress(
      widget.station.nextVoicePress(),
      widget.station.pairing.openClient(),
    );
    setState(() {
      _press = press;
      _error = null;
    });
    unawaited(_speak(press));
  }

  Future<void> _speak(_VoicePress press) async {
    try {
      final allowed = await _mic.invokeMethod<bool>('permission');
      if (!mounted || !press.held) return;
      if (allowed != true) {
        setState(
          () => _error = 'Allow microphone access, then hold PTT again.',
        );
        return;
      }
      press.resume = widget.pauseListening();
      await _mic.invokeMethod<void>('start');
      while (mounted && press.held) {
        final frame = await _mic.invokeMethod<Uint8List>('read');
        if (!mounted || !press.held) break;
        if (frame == null || frame.length != 4800) {
          throw const FormatException(
            'The microphone audio frame was incomplete.',
          );
        }
        press.sentAudio = true;
        await widget.station.voiceFrame(press.client, press.id, frame);
        if (mounted && press.held && !_keyed) {
          setState(() => _keyed = true);
        }
      }
    } on Object catch (error) {
      if (mounted && press.held) setState(() => _error = error.toString());
    } finally {
      await _finish(press);
    }
  }

  void _release() {
    if (_press case final press?) unawaited(_finish(press));
  }

  Future<void> _finish(_VoicePress press) {
    press.held = false;
    return press.release ??= _stop(press);
  }

  Future<void> _stop(_VoicePress press) async {
    press.client.close(force: true);
    if (mounted && !_disposing && _keyed) setState(() => _keyed = false);
    if (press.sentAudio) {
      final releaseClient = widget.station.pairing.openClient();
      try {
        await widget.station.voiceFrame(releaseClient, press.id, null);
      } on Object catch (error) {
        if (mounted)
          setState(() => _error = 'PTT release was not confirmed. $error');
        await Future<void>.delayed(const Duration(milliseconds: 1800));
      } finally {
        releaseClient.close(force: true);
      }
    }
    if (press.resume case final resume?) {
      try {
        await _mic.invokeMethod<void>('stop');
      } on Object catch (_) {
        // A microphone failure leaves the radio unkeyed through the gateway.
      }
      if (mounted) widget.resumeListening(resume);
    }
    if (mounted) setState(() => _press = null);
  }

  @override
  void dispose() {
    _disposing = true;
    _lifecycle.dispose();
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        PttButton(
          enabled: widget.enabled,
          transmitting: _keyed,
          disabledReason: widget.disabledReason,
          onHold: _begin,
          onRelease: _release,
        ),
        if (_error case final error?)
          Semantics(
            liveRegion: true,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 230),
              child: Text(error, style: TextStyle(color: colors.error)),
            ),
          ),
      ],
    );
  }
}
