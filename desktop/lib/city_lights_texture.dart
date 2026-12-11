import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

Future<ui.Image> loadMapTexture(String asset) async {
  final buffer = await ui.ImmutableBuffer.fromAsset(asset);
  final codec = await ui.instantiateImageCodecFromBuffer(buffer);
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
  }
}

class CityLightsTexture extends StatelessWidget {
  const CityLightsTexture({
    super.key,
    required this.enabled,
    required this.round,
    required this.builder,
  });

  final bool enabled;
  final bool round;
  final Widget Function(ui.Image?) builder;

  static final _geographic = loadMapTexture(
    'assets/black-marble-geographic.png',
  );
  static final _mercator = loadMapTexture('assets/black-marble-mercator.png');

  @override
  Widget build(BuildContext context) => FutureBuilder<ui.Image>(
    future: enabled ? (round ? _geographic : _mercator) : null,
    builder: (context, snapshot) => builder(
      enabled && snapshot.connectionState == ConnectionState.done
          ? snapshot.data
          : null,
    ),
  );
}
