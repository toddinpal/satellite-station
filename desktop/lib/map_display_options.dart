import 'package:material_ui/material_ui.dart';

import 'map_view.dart';
import 'world_map_layers.dart';

Future<({MapView view, Set<MapLayer> layers, Basemap? basemap})?>
showMapDisplayOptions(
  BuildContext context,
  MapView current,
  Set<MapLayer> activeLayers,
  Basemap currentBasemap,
) {
  var view = current;
  final layers = {...activeLayers};
  Basemap? basemap;
  return showDialog<({MapView view, Set<MapLayer> layers, Basemap? basemap})>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, refresh) {
        return AlertDialog(
          title: const Text('Map options'),
          scrollable: true,
          content: SizedBox(
            width: 370,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!view.projection.isRound)
                  InputDecorator(
                    decoration: const InputDecoration(labelText: 'Basemap'),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<Basemap>(
                        key: const ValueKey('map-options-basemap'),
                        value: basemap ?? currentBasemap,
                        isExpanded: true,
                        isDense: true,
                        onChanged: (selected) =>
                            refresh(() => basemap = selected),
                        items: [
                          for (final option in Basemap.values)
                            DropdownMenuItem(
                              value: option,
                              child: Text(option.label),
                            ),
                        ],
                      ),
                    ),
                  ),
                if (!view.projection.isRound) const SizedBox(height: 6),
                Tooltip(
                  message:
                      'Use a rectangular terrain map with grid locators, place labels, and night shading.',
                  child: OutlinedButton.icon(
                    onPressed: () => refresh(() {
                      basemap = Basemap.terrain;
                      view = view.copyWith(
                        projection: MapProjection.mercator,
                        details: {...view.details, MapDetail.labels},
                        nightOpacity: 0.62,
                      );
                      layers.addAll({MapLayer.grid, MapLayer.daylight});
                    }),
                    icon: const Icon(Icons.terrain_outlined),
                    label: const Text('Terrain + Maidenhead'),
                  ),
                ),
                for (final (detail, label, help) in const [
                  (
                    MapDetail.track,
                    'Ground track',
                    'Draw the satellite’s path over Earth.',
                  ),
                  (
                    MapDetail.arrows,
                    'Track direction arrows',
                    'Mark the direction of motion along the ground track.',
                  ),
                  (
                    MapDetail.labels,
                    'Place labels',
                    'Label places on basemaps that support this overlay.',
                  ),
                  (
                    MapDetail.rings,
                    'Observer distance rings',
                    'Mark distances from your station on round maps.',
                  ),
                ])
                  Tooltip(
                    message: help,
                    child: CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(label),
                      subtitle: switch (detail) {
                        MapDetail.labels
                            when !view.projection.isRound &&
                                (basemap ?? currentBasemap) ==
                                    Basemap.openStreetMap =>
                          const Text(
                            'OpenStreetMap tiles have their own labels',
                          ),
                        MapDetail.rings when !view.projection.isRound =>
                          const Text('Shown on round maps'),
                        _ => null,
                      },
                      value: view.details.contains(detail),
                      onChanged:
                          detail == MapDetail.arrows &&
                              !view.details.contains(MapDetail.track)
                          ? null
                          : (on) => refresh(
                              () => view = view.copyWith(
                                details: {
                                  for (final active in view.details)
                                    if (active != detail) active,
                                  if (on == true) detail,
                                },
                              ),
                            ),
                    ),
                  ),
                for (final (layer, label, help) in const [
                  (
                    MapLayer.footprint,
                    'Satellite footprint',
                    'Outline the area where the satellite is above the horizon.',
                  ),
                  (
                    MapLayer.grid,
                    'Maidenhead grid',
                    'Overlay the grid locators used by amateur stations.',
                  ),
                  (
                    MapLayer.sun,
                    'Sun marker',
                    'Mark where the Sun is directly overhead.',
                  ),
                  (
                    MapLayer.moon,
                    'Moon marker',
                    'Mark where the Moon is directly overhead.',
                  ),
                  (
                    MapLayer.daylight,
                    'Day/night terminator',
                    'Shade the night side of Earth.',
                  ),
                  (
                    MapLayer.cityLights,
                    'City lights',
                    'Show the city lights overlay on the night side.',
                  ),
                ])
                  Tooltip(
                    message: help,
                    child: CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(label),
                      value: layers.contains(layer),
                      onChanged: (on) => refresh(() {
                        if (on == true) {
                          layers.add(layer);
                        } else {
                          layers.remove(layer);
                        }
                      }),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Row(
                    children: [
                      const Text('Night shading'),
                      const Spacer(),
                      Text('${(view.nightOpacity * 100).round()}%'),
                    ],
                  ),
                ),
                Tooltip(
                  message: 'Adjust the darkness of the night overlay.',
                  child: Slider(
                    min: 0,
                    max: 0.85,
                    divisions: 17,
                    value: view.nightOpacity,
                    semanticFormatterCallback: (value) =>
                        '${(value * 100).round()}%',
                    onChanged: layers.contains(MapLayer.daylight)
                        ? (value) => refresh(
                            () => view = view.copyWith(nightOpacity: value),
                          )
                        : null,
                  ),
                ),
                Row(
                  children: [
                    const Text('City lights brightness'),
                    const Spacer(),
                    Text('${(view.cityLightIntensity * 100).round()}%'),
                  ],
                ),
                Tooltip(
                  message: 'Adjust the intensity of the city lights overlay.',
                  child: Slider(
                    key: const ValueKey('city-lights-brightness'),
                    divisions: 20,
                    value: view.cityLightIntensity,
                    semanticFormatterCallback: (value) =>
                        'City lights brightness ${(value * 100).round()}%',
                    onChanged: layers.contains(MapLayer.cityLights)
                        ? (value) => refresh(
                            () =>
                                view = view.copyWith(cityLightIntensity: value),
                          )
                        : null,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(
                context,
              ).pop((view: view, layers: layers, basemap: basemap)),
              child: const Text('Apply'),
            ),
          ],
        );
      },
    ),
  );
}
