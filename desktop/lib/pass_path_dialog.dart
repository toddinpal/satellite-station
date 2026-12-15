import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'bridge.dart';
import 'sky_plot.dart';
import 'world_plot.dart';

class PassPathDialog extends StatefulWidget {
  const PassPathDialog({
    super.key,
    required this.connection,
    required this.request,
    required this.name,
    required this.observerLatitude,
    required this.observerLongitude,
    required this.basemap,
    required this.view,
    required this.layers,
    required this.timeLabel,
    required this.touch,
  });

  final StationConnection connection;
  final StationMessage request;
  final String name;
  final num? observerLatitude;
  final num? observerLongitude;
  final Basemap basemap;
  final MapView view;
  final Set<MapLayer> layers;
  final String Function(String) timeLabel;
  final bool touch;

  @override
  State<PassPathDialog> createState() => _PassPathDialogState();
}

class _PassPathDialogState extends State<PassPathDialog> {
  late final StreamSubscription<StationMessage> _subscription;
  late final Timer _deadline;
  late var _view = widget.view;
  late var _layers = widget.layers;
  late var _basemap = widget.basemap;
  StationMessage? _result;
  bool _world = false;

  @override
  void initState() {
    super.initState();
    _subscription = widget.connection.events.listen((event) {
      final response =
          event['type'] == 'previewPath' ||
          event['type'] == 'error' && event['operation'] == 'previewPath';
      if (!response || event['requestId'] != widget.request['requestId']) {
        return;
      }
      _deadline.cancel();
      setState(() => _result = event);
    });
    _deadline = Timer(const Duration(seconds: 30), () {
      setState(() => _result = {'message': 'The path request timed out.'});
    });
    widget.connection.send(widget.request);
  }

  @override
  void dispose() {
    _deadline.cancel();
    unawaited(_subscription.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final pass = result?['pass'] as StationMessage?;
    final points = (result?['points'] as List?)?.cast<List>() ?? const [];
    final aos = pass?['aosAt'] as String?;
    final los = pass?['losAt'] as String?;
    final trail = [
      for (final p in points)
        SkyPoint((p[0] as num).toDouble(), (p[1] as num).toDouble()),
    ];
    return AlertDialog(
      title: Text('${widget.name} · Pass path'),
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      content: SizedBox(
        width: 600,
        child: result == null
            ? const Center(child: LinearProgressIndicator())
            : points.isEmpty
            ? Text(result['message'] as String? ?? 'No pass path available.')
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (aos != null) Text('AOS ${widget.timeLabel(aos)}'),
                  Text(
                    los == null
                        ? 'LOS beyond the prediction window'
                        : 'LOS ${widget.timeLabel(los)}',
                  ),
                  const SizedBox(height: 8),
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: false, label: Text('Sky plot')),
                      ButtonSegment(value: true, label: Text('World map')),
                    ],
                    selected: {_world},
                    onSelectionChanged: (choice) =>
                        setState(() => _world = choice.single),
                  ),
                  const SizedBox(height: 8),
                  if (_world)
                    WorldPlot(
                      name: widget.name,
                      latitude: null,
                      longitude: null,
                      observerLatitude: widget.observerLatitude,
                      observerLongitude: widget.observerLongitude,
                      track: [
                        for (final p in points) [p[2], p[3]],
                      ],
                      layers: _layers,
                      basemap: _basemap,
                      view: _view,
                      touch: widget.touch,
                      onDisplayChanged: (view, layers, basemap) => setState(() {
                        _view = view;
                        _layers = layers;
                        _basemap = basemap ?? _basemap;
                      }),
                    )
                  else
                    SizedBox(
                      height: 260,
                      child: SkyPlot(trail: trail, target: trail.first),
                    ),
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
