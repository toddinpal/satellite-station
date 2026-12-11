enum Basemap {
  openStreetMap('OpenStreetMap'),
  basic('Basic'),
  terrain('Terrain');

  const Basemap(this.label);
  final String label;
}

enum MapProjection {
  mercator('Rectangular'),
  equidistant('Round · Equidistant'),
  equalArea('Round · Equal area');

  const MapProjection(this.label);
  final String label;

  bool get isRound => this != mercator;
}

enum MapDetail { track, arrows, labels, rings }

class MapView {
  const MapView({
    this.projection = MapProjection.mercator,
    this.details = const {MapDetail.track, MapDetail.arrows, MapDetail.labels},
    this.nightOpacity = 0.56,
    this.cityLightIntensity = 0.75,
  });

  factory MapView.fromMessage(Object? value) {
    if (value is! Map<String, dynamic>) return const MapView();
    final rawDetails = value['details'];
    return MapView(
      projection: MapProjection.values.firstWhere(
        (projection) => projection.name == value['projection'],
        orElse: () => MapProjection.mercator,
      ),
      details: rawDetails is List
          ? MapDetail.values
                .where((detail) => rawDetails.contains(detail.name))
                .toSet()
          : const MapView().details,
      nightOpacity: (value['nightOpacity'] as num? ?? 0.56).toDouble().clamp(
        0,
        0.85,
      ),
      cityLightIntensity: (value['cityLightIntensity'] as num? ?? 0.75)
          .toDouble()
          .clamp(0, 1),
    );
  }

  final MapProjection projection;
  final Set<MapDetail> details;
  final double nightOpacity;
  final double cityLightIntensity;

  MapView copyWith({
    MapProjection? projection,
    Set<MapDetail>? details,
    double? nightOpacity,
    double? cityLightIntensity,
  }) => MapView(
    projection: projection ?? this.projection,
    details: details ?? this.details,
    nightOpacity: nightOpacity ?? this.nightOpacity,
    cityLightIntensity: cityLightIntensity ?? this.cityLightIntensity,
  );

  Map<String, dynamic> toMessage() => {
    'projection': projection.name,
    'details': [
      for (final detail in MapDetail.values)
        if (details.contains(detail)) detail.name,
    ],
    'nightOpacity': nightOpacity,
    'cityLightIntensity': cityLightIntensity,
  };
}
