import 'package:material_ui/material_ui.dart';
import 'package:universal_ble/universal_ble.dart' show BleDevice;

import 'witmotion_orientation.dart';

class WitMotionPanel extends StatelessWidget {
  const WitMotionPanel({super.key, required this.sensor, this.compact = false});

  final WitMotionSensor sensor;
  final bool compact;

  Future<void> _chooseSensor(BuildContext context) async {
    final devices = await sensor.scan();
    if (devices.isEmpty || !context.mounted) return;
    final selected = await showDialog<BleDevice>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Select a WitMotion sensor'),
        children: [
          for (final device in devices)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, device),
              child: Text('${device.name ?? 'WitMotion'} · ${device.deviceId}'),
            ),
        ],
      ),
    );
    if (selected != null && context.mounted) await sensor.connect(selected);
  }

  Future<void> _align(BuildContext context) async {
    var entered = '';
    final form = GlobalKey<FormState>();
    final azimuth = await showDialog<double>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Align sensor azimuth'),
        content: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'With the antenna stopped and near level, enter its known '
                'bearing clockwise from true north. The alignment lasts until '
                'you disconnect the sensor.',
              ),
              TextFormField(
                decoration: const InputDecoration(
                  labelText: 'True azimuth (°)',
                ),
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                onChanged: (value) => entered = value,
                validator: (value) {
                  final degrees = double.tryParse(value ?? '');
                  if (degrees == null ||
                      !degrees.isFinite ||
                      degrees < 0 ||
                      degrees >= 360) {
                    return 'Enter a bearing from 0° up to 360°.';
                  }
                  return null;
                },
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) {
                Navigator.pop(context, double.parse(entered));
              }
            },
            child: const Text('Align'),
          ),
        ],
      ),
    );
    if (azimuth != null && context.mounted) sensor.alignAzimuth(azimuth);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: sensor,
    builder: (context, _) {
      final position = sensor.reading;
      final azimuth = sensor.azimuth;
      final theme = Theme.of(context);
      final style = TextStyle(color: theme.colorScheme.onSurfaceVariant);
      final buttonStyle = compact
          ? TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            )
          : null;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (position != null)
            Text(
              'WitMotion measured · '
              '${azimuth == null ? '—' : '${azimuth.toStringAsFixed(1)}°'} az, '
              '${position.elevation.toStringAsFixed(1)}° el',
            ),
          if (position != null && azimuth == null)
            Text(
              sensor.headingAligned
                  ? 'Azimuth unavailable near vertical.'
                  : 'Align to a known bearing to show azimuth.',
              style: style,
            ),
          if (sensor.message case final message?) Text(message, style: style),
          Wrap(
            spacing: 8,
            children: [
              if (sensor.connected)
                TextButton(
                  style: buttonStyle,
                  onPressed: sensor.canAlign ? () => _align(context) : null,
                  child: const Text('Align sensor azimuth'),
                ),
              TextButton.icon(
                style: buttonStyle,
                onPressed: sensor.working
                    ? null
                    : sensor.connected
                    ? () => sensor.disconnect()
                    : () => _chooseSensor(context),
                icon: const Icon(Icons.bluetooth, size: 16),
                label: Text(
                  sensor.connected ? 'Disconnect sensor' : 'Connect WitMotion',
                ),
              ),
            ],
          ),
        ],
      );
    },
  );
}
