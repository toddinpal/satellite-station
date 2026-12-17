import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'bridge.dart';
import 'field_hardware.dart';

class FieldHardwarePanel extends StatefulWidget {
  const FieldHardwarePanel({
    super.key,
    required this.hardware,
    required this.passActive,
    required this.orientation,
  });

  final FieldHardware hardware;
  final bool passActive;
  final Widget orientation;

  @override
  State<FieldHardwarePanel> createState() => _FieldHardwarePanelState();
}

class _FieldHardwarePanelState extends State<FieldHardwarePanel> {
  int _baud = 38400;
  bool _working = false;
  String? _error;

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted)
        setState(
          () => _error = switch (error) {
            PlatformException(:final message) => message,
            StateError(:final message) => '$message',
            _ => '$error',
          },
        );
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _selectRotator() async {
    final devices = await widget.hardware.pairedRotators();
    if (!mounted) return;
    if (devices.isEmpty)
      throw StateError('Pair RC2500-SPP in Android Bluetooth settings first.');
    final device = await showDialog<StationMessage>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Select paired rotator'),
        children: [
          for (final device in devices)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, device),
              child: Text(device['name'] as String),
            ),
        ],
      ),
    );
    if (device != null && mounted)
      await widget.hardware.connectRotator(device['address'] as String);
  }

  @override
  Widget build(BuildContext context) {
    final hardware = widget.hardware;
    final enabled = !_working && !widget.passActive;
    final rig = hardware.radio;
    final position = hardware.position;
    final home =
        position != null && position.azimuth == 0 && position.elevation == 0;
    final rotation = hardware.cableRotation;
    final theme = Theme.of(context);
    final errorStyle = TextStyle(color: theme.colorScheme.error);
    String mhz(Object? hz) =>
        hz is num ? '${(hz / 1e6).toStringAsFixed(6)} MHz' : '—';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.passActive)
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text('Stop the pass to change hardware connections.'),
          )
        else if (_working)
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text('Checking hardware connection…'),
          ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('FT-991A · USB CAT', style: theme.textTheme.titleMedium),
                if (rig != null) ...[
                  Text('VFO A · ${mhz(rig['vfoA'])} · ${rig['mode']}'),
                  Text('VFO B · ${mhz(rig['vfoB'])}'),
                  if (rig['splitVerified'] == true)
                    const Text('Split confirmed · TX VFO B'),
                ] else
                  const Text(
                    'Plug the radio into the phone with a USB-C host adapter.',
                  ),
                if (hardware.radioError case final message?)
                  Text(message, style: errorStyle),
                Wrap(
                  spacing: 10,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    DropdownButton<int>(
                      value: _baud,
                      items: [
                        for (final baud in [4800, 9600, 19200, 38400])
                          DropdownMenuItem(
                            value: baud,
                            child: Text('$baud baud'),
                          ),
                      ],
                      onChanged: enabled
                          ? (baud) => setState(() => _baud = baud!)
                          : null,
                    ),
                    OutlinedButton(
                      onPressed: enabled
                          ? () => _run(() => hardware.connectRadio(_baud))
                          : null,
                      child: Text(
                        rig == null ? 'Connect FT-991A' : 'Reconnect FT-991A',
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('RC2500 · Bluetooth', style: theme.textTheme.titleMedium),
                if (position != null)
                  Text('${position.azimuth}° az · ${position.elevation}° el'),
                widget.orientation,
                if (rotation != null)
                  Text(
                    'Cable rotation · ${rotation.abs()}° ${rotation < 0 ? 'CCW' : 'CW'} from 0°',
                  ),
                if (hardware.rotatorError case final message?)
                  Text(message, style: errorStyle),
                if (_error case final message?)
                  Text(message, style: errorStyle),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    OutlinedButton(
                      onPressed: enabled ? () => _run(_selectRotator) : null,
                      child: Text(
                        position == null
                            ? 'Connect RC2500'
                            : 'Change connection',
                      ),
                    ),
                    if (position != null && rotation == null)
                      OutlinedButton(
                        onPressed: enabled
                            ? () => _run(_confirmUntwisted)
                            : null,
                        child: const Text('Confirm untwisted at 0°'),
                      ),
                    if (position != null && rotation != null)
                      OutlinedButton(
                        onPressed: hardware.homing
                            ? hardware.stopTracking
                            : enabled && !home
                            ? () => _run(hardware.home)
                            : null,
                        child: Text(
                          hardware.homing ? 'Stop pointing' : 'Return Home',
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _confirmUntwisted() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Confirm cable position'),
        content: const Text(
          'Check that the antenna is physically at the untwisted 0° heading and that the cables are slack throughout the measured travel of 180° each way.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Confirm'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) await widget.hardware.calibrate();
  }
}
