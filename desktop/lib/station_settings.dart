import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'bridge.dart';
import 'keplerian_sources.dart';
import 'observer_geometry.dart';
import 'software_updates.dart';

Future<Position> _readDeviceLocation() async {
  if (!await Geolocator.isLocationServiceEnabled()) {
    if (defaultTargetPlatform == TargetPlatform.windows) {
      throw StateError(
        'Windows Location Services is off or the Geolocation Service is unavailable.',
      );
    }
    throw StateError('Turn on Location Services in your device settings.');
  }
  var permission = defaultTargetPlatform == TargetPlatform.windows
      ? await Geolocator.requestPermission()
      : await Geolocator.checkPermission();
  if (permission == LocationPermission.denied &&
      defaultTargetPlatform != TargetPlatform.windows) {
    permission = await Geolocator.requestPermission();
  }
  if (permission == LocationPermission.deniedForever ||
      permission == LocationPermission.denied) {
    throw StateError(
      'Allow location access in your device settings, then try again.',
    );
  }
  return Geolocator.getCurrentPosition(
    locationSettings: const LocationSettings(timeLimit: Duration(seconds: 20)),
  );
}

class StationSettingsDialog extends StatefulWidget {
  const StationSettingsDialog({
    super.key,
    required this.current,
    required this.remote,
    required this.connection,
    this.configureDaemon,
    this.remoteHardware = false,
    this.remoteObserver = false,
    this.standalone = false,
    this.canRestartHamlib = false,
    this.packageInfo,
  });

  final StationMessage current;
  final bool remote;
  final StationConnection connection;
  final String? configureDaemon;
  final bool remoteHardware;
  final bool remoteObserver;
  final bool standalone;
  final bool canRestartHamlib;
  final PackageInfo? packageInfo;

  @override
  State<StationSettingsDialog> createState() => _StationSettingsDialogState();
}

class _StationSettingsDialogState extends State<StationSettingsDialog> {
  static const _minimumAltitudeM = -500.0;
  static const _maximumAltitudeM = 9000.0;
  final _forms = List.generate(4, (_) => GlobalKey<FormState>());
  final _rigctldHeading = GlobalKey();
  final _rotctldHeading = GlobalKey();
  late final _preferences = _copy(widget.current, 'preferences');
  late final _observer = _copy(widget.current, 'observer');
  late final _rotator = _copy(widget.current, 'rotator');
  late final _wrap = _copy(_rotator, 'cableWrap');
  late final _rig = _copy(_preferences, 'rigctld');
  late final _mount = _copy(_preferences, 'rotctld');
  int _section = 0;
  bool _gridEntry = false;
  bool _locating = false;
  int _locationRevision = 0;
  String? _locationMessage;
  String? _locationError;
  StreamSubscription<StationMessage>? _events;
  StationMessage _choices = const {};
  final _tests = <String, String>{};
  final _testing = <String>{};
  final _starting = <String>{};
  final _starts = <String, String>{};

  @override
  void initState() {
    super.initState();
    if (!widget.remote || widget.remoteHardware) {
      _events = widget.connection.events.listen(_receive);
    }
    if (widget.configureDaemon case final daemon?) {
      if (!widget.remote) _section = 2;
      final key = daemon == 'rotctld' ? _rotctldHeading : _rigctldHeading;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (key.currentContext case final BuildContext heading when mounted) {
          unawaited(Scrollable.ensureVisible(heading));
        }
      });
    }
    if (!widget.remote) {
      widget.connection.send({'command': 'hamlibChoices'});
    }
  }

  @override
  void dispose() {
    unawaited(_events?.cancel());
    super.dispose();
  }

  void _receive(StationMessage event) {
    if (!mounted) return;
    if (event['type'] == 'hamlibChoices') setState(() => _choices = event);
    if (event case {
      'type': 'hamlibStartup',
      'daemon': final String daemon,
    } when _starting.contains(daemon)) {
      setState(() {
        _starting.remove(daemon);
        _starts[daemon] = switch (event['status']) {
          'started' => 'Started on ${event['address']}',
          'restarted' => 'Restarted on ${event['address']}',
          'existing' => 'Already listening on ${event['address']}',
          _ => event['message'] as String? ?? 'Startup failed',
        };
      });
    }
    if (event['type'] == 'error' &&
        (event['operation'] == 'startHamlib' ||
            event['operation'] == 'restartHamlib')) {
      setState(() {
        for (final daemon in _starting) {
          _starts[daemon] = event['message'] as String? ?? 'Startup failed';
        }
        _starting.clear();
      });
    }
    if (event['type'] != 'hamlibTest') return;
    final daemon = event['daemon'] as String;
    if (!_testing.contains(daemon)) return;
    setState(() {
      _testing.remove(daemon);
      _tests[daemon] = switch (event) {
        {'error': final String error} => error,
        {'model': final String model, 'frequencyHz': final num hz} =>
          'Connected to $model · ${(hz / 1e6).toStringAsFixed(6)} MHz',
        {
          'model': final String model,
          'azimuthDeg': final num az,
          'elevationDeg': final num el,
        } =>
          'Connected to $model · Az ${az.toStringAsFixed(1)}° · El ${el.toStringAsFixed(1)}°',
        _ => 'Connected to ${event['model']}',
      };
      if (event['pttType'] case final String type) {
        _tests[daemon] = '${_tests[daemon]} · PTT $type';
      }
    });
  }

  Widget _startButton(String daemon, {bool restart = false}) => Tooltip(
    message: restart
        ? 'Restart the verified $daemon process with its existing arguments.'
        : 'Launch $daemon using the saved station configuration.',
    child: OutlinedButton(
      onPressed: _starting.contains(daemon)
          ? null
          : () {
              setState(() {
                _starting.add(daemon);
                _starts[daemon] =
                    '${restart ? 'Restarting' : 'Starting'} $daemon…';
              });
              widget.connection.send({
                'command': restart ? 'restartHamlib' : 'startHamlib',
                'daemon': daemon,
              });
            },
      child: Text('${restart ? 'Restart' : 'Start'} $daemon'),
    ),
  );

  StationMessage _copy(StationMessage map, String key) =>
      Map<String, dynamic>.of(map[key] as StationMessage? ?? const {});

  String? get _observerGrid {
    final latitude = _observer['latitudeDeg'] as num?;
    final longitude = _observer['longitudeDeg'] as num?;
    if (latitude == null ||
        longitude == null ||
        !latitude.isFinite ||
        !longitude.isFinite ||
        latitude.abs() > 90 ||
        longitude.abs() > 180) {
      return null;
    }
    const letters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ';
    // Use the same subsquare boundaries as the station engine.
    final east = math.min(4319, ((longitude + 180) * 12).floor());
    final north = math.min(4319, ((latitude + 90) * 24).floor());
    return '${letters[east ~/ 240]}${letters[north ~/ 240]}'
        '${east ~/ 24 % 10}${north ~/ 24 % 10}'
        '${letters[east % 24]}${letters[north % 24]}';
  }

  void _editCoordinate(String key, String input) {
    setState(() => _observer[key] = double.tryParse(input.trim()));
  }

  Future<void> _useDeviceLocation() async {
    setState(() {
      _locating = true;
      _locationMessage = null;
      _locationError = null;
    });
    try {
      final position = await _readDeviceLocation();
      final latitude = position.latitude;
      final longitude = position.longitude;
      final altitude = position.altitude;
      final hasAltitude =
          position.hasAltitude &&
          altitude.isFinite &&
          altitude >= _minimumAltitudeM &&
          altitude <= _maximumAltitudeM;
      if (!latitude.isFinite ||
          !longitude.isFinite ||
          latitude.abs() > 90 ||
          longitude.abs() > 180) {
        throw StateError('The device returned invalid coordinates.');
      }
      if (!mounted) return;
      setState(() {
        _observer['latitudeDeg'] = double.parse(latitude.toStringAsFixed(6));
        _observer['longitudeDeg'] = double.parse(longitude.toStringAsFixed(6));
        if (hasAltitude) _observer['heightM'] = altitude.round();
        _locationRevision++;
        _gridEntry = false;
        final accuracy = position.accuracy;
        final coordinates = accuracy.isFinite && accuracy >= 1
            ? 'Device location · ±${accuracy.round()} m'
            : 'Device location received';
        final verticalAccuracy = position.altitudeAccuracy;
        final altitudeLabel =
            position.hasAltitudeAccuracy &&
                verticalAccuracy.isFinite &&
                verticalAccuracy >= 1
            ? 'Device altitude · ±${verticalAccuracy.round()} m'
            : 'Device altitude received';
        _locationMessage = hasAltitude
            ? '$coordinates\n$altitudeLabel'
            : coordinates;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _locationError = switch (error) {
          StateError(:final message) => message.toString(),
          PlatformException()
              when defaultTargetPlatform == TargetPlatform.windows =>
            'Windows location is unavailable. Check Location Services and the Geolocation Service.',
          TimeoutException() =>
            'Location timed out. Try again or enter coordinates manually.',
          _ =>
            'Could not get a device location. Check Location Services or enter coordinates manually.',
        };
      });
    } finally {
      if (mounted) setState(() => _locating = false);
    }
  }

  Future<void> _openWindowsLocationSettings() async {
    try {
      if (await Geolocator.openLocationSettings()) return;
    } on PlatformException {
      // Keep the manual path available if Windows cannot open Settings.
    }
    if (mounted) {
      setState(
        () => _locationError =
            'Open Windows Settings → Privacy & security → Location.',
      );
    }
  }

  void _apply() {
    final count = widget.remote
        ? (widget.remoteObserver ? 2 : 1)
        : _forms.length;
    for (var index = 0; index < count; index++) {
      if (_forms[index].currentState!.validate()) continue;
      setState(() => _section = index);
      return;
    }
    for (final key in _forms.take(count)) {
      key.currentState!.save();
    }
    if (!widget.remote) {
      _preferences['rigctld'] = _rig;
      _preferences['rotctld'] = _mount;
      if (_wrap.isNotEmpty) _rotator['cableWrap'] = _wrap;
    }
    if (!_gridEntry) _observer.remove('grid');
    final previousObserver = _copy(widget.current, 'observer');
    if (_observer['secondGrid'] case final String grid) {
      if (grid.isEmpty && !previousObserver.containsKey('secondGrid')) {
        _observer.remove('secondGrid');
      } else {
        _observer['secondGrid'] = grid.toUpperCase();
      }
    }
    final sendObserver =
        !widget.remote ||
        widget.standalone ||
        (widget.remoteObserver && !mapEquals(_observer, previousObserver));
    Navigator.pop(context, <String, dynamic>{
      'preferences': _preferences,
      if (sendObserver && _observer.isNotEmpty) 'observer': _observer,
      if (!widget.remote) 'rotator': _rotator,
    });
  }

  Widget _number(
    StationMessage values,
    String key,
    String label,
    num? fallback,
    num min,
    num max, {
    String? unit,
    bool whole = false,
    bool optional = false,
    Key? fieldKey,
    ValueChanged<String>? onChanged,
  }) {
    return TextFormField(
      key: fieldKey,
      initialValue: (values[key] ?? fallback)?.toString(),
      decoration: InputDecoration(labelText: label, suffixText: unit),
      keyboardType: TextInputType.numberWithOptions(
        decimal: !whole,
        signed: min < 0,
      ),
      onChanged: onChanged,
      validator: (value) {
        final input = value?.trim() ?? '';
        if (optional && input.isEmpty) return null;
        final number = whole ? int.tryParse(input) : double.tryParse(input);
        if (number == null ||
            !number.isFinite ||
            number < min ||
            number > max) {
          return 'Enter ${whole ? 'a whole number from' : 'a value from'} $min to $max';
        }
        return null;
      },
      onSaved: (value) {
        final input = value!.trim();
        values[key] = whole ? int.tryParse(input) : double.tryParse(input);
        if (values[key] == null) values.remove(key);
      },
    );
  }

  Widget _text(
    StationMessage values,
    String key,
    String label,
    String fallback, {
    String? helper,
    String? Function(String)? validate,
  }) => TextFormField(
    initialValue: values[key] as String? ?? fallback,
    decoration: InputDecoration(labelText: label, helperText: helper),
    validator: (value) => validate?.call(value?.trim() ?? ''),
    onChanged: (value) => values[key] = value.trim(),
    onSaved: (value) => values[key] = value!.trim(),
  );

  Widget _choice(
    String key,
    String label,
    String fallback,
    Map<String, String> labels,
  ) => DropdownButtonFormField<String>(
    initialValue: _preferences[key] as String? ?? fallback,
    isExpanded: true,
    decoration: InputDecoration(labelText: label),
    items: [
      for (final entry in labels.entries)
        DropdownMenuItem(
          value: entry.key,
          child: Text(entry.value, overflow: TextOverflow.ellipsis),
        ),
    ],
    onChanged: (value) => setState(() => _preferences[key] = value),
  );

  Widget _daemonDropdown<T>(
    StationMessage values,
    String key,
    String label,
    T current,
    Map<T, String> choices, {
    String? Function(T)? validate,
  }) => DropdownMenuFormField<T>(
    initialSelection: current,
    expandedInsets: EdgeInsets.zero,
    menuHeight: 300,
    label: Text(label),
    requestFocusOnTap: true,
    enableFilter: true,
    dropdownMenuEntries: [
      for (final item in choices.entries)
        DropdownMenuEntry(value: item.key, label: item.value),
    ],
    validator: (value) =>
        value == null ? 'Choose a value' : validate?.call(value),
    onSelected: (value) => values[key] = value,
    onSaved: (value) => values[key] = value,
  );

  Widget _panel(int index, List<Widget> fields) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(3, 6, 7, 5),
    child: Form(
      key: _forms[index],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final field in fields)
            Padding(padding: const EdgeInsets.only(bottom: 6), child: field),
        ],
      ),
    ),
  );

  String? _addressError(String input, bool autoStart) {
    final match = RegExp(
      r'^(\[[\da-f:.]+\]|[\da-z.-]+):(\d+)$',
      caseSensitive: false,
    ).firstMatch(input);
    final port = match == null ? 0 : int.tryParse(match.group(2)!) ?? 0;
    if (port < 1 || port > 65535) return 'Enter a host and port';
    if (autoStart &&
        ![
          '127.0.0.1',
          'localhost',
          '[::1]',
        ].contains(match!.group(1)!.toLowerCase())) {
      return 'Automatic startup requires a local address';
    }
    return null;
  }

  List<Widget> _daemon({required bool radio}) {
    final values = radio ? _rig : _mount;
    final name = radio ? 'rigctld' : 'rotctld';
    final addressKey = radio ? 'radioAddress' : 'rotatorAddress';
    final defaultAddress = radio ? '127.0.0.1:4532' : '127.0.0.1:4533';
    final autoStart = values['autoStart'] == true;
    final status =
        (widget.current['daemonStatus'] as Map<String, String>? ??
        const {})[name];
    final model = (values['model'] as num?)?.toInt() ?? (radio ? 1020 : 603);
    final baud = (values['baud'] as num?)?.toInt() ?? (radio ? 38400 : 115200);
    final serial = values['serial'] as String? ?? '';
    final models = <int, String>{
      1020: 'Yaesu FT-817 / FT-817ND · 1020',
      603: 'Yaesu GS-232B · 603',
    };
    models.remove(radio ? 603 : 1020);
    for (final item in _choices[name] as List? ?? const []) {
      final id = item['id'] as int;
      models.putIfAbsent(id, () => "${item['label']} · $id");
    }
    models.putIfAbsent(model, () => 'Configured model · $model');
    final rates = {
      1200,
      2400,
      4800,
      9600,
      14400,
      19200,
      38400,
      57600,
      115200,
      230400,
      460800,
      921600,
      baud,
    }.toList()..sort();
    final devices = <String>{
      for (final port in _choices['serial'] as List? ?? const [])
        port as String,
      if (serial.isNotEmpty) serial,
    };
    return [
      Wrap(
        key: radio ? _rigctldHeading : _rotctldHeading,
        spacing: 12,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(name, style: Theme.of(context).textTheme.titleMedium),
          _startButton(name),
          if (widget.canRestartHamlib) _startButton(name, restart: true),
          Tooltip(
            message: 'Check whether the configured $name endpoint responds.',
            child: OutlinedButton(
              onPressed: _testing.contains(name)
                  ? null
                  : () {
                      final address =
                          _preferences[addressKey] as String? ?? defaultAddress;
                      final problem = _addressError(address, false);
                      setState(() {
                        if (problem == null) _testing.add(name);
                        _tests[name] = problem ?? 'Checking $address…';
                      });
                      if (problem == null) {
                        widget.connection.send({
                          'command': 'testHamlib',
                          'daemon': name,
                          'address': address,
                          'model': values['model'] ?? model,
                        });
                      }
                    },
              child: Text('Test $name connection'),
            ),
          ),
        ],
      ),
      if (_tests[name] case final result?) Text(result, semanticsLabel: result),
      if (_starts[name] case final result?) Text(result),
      _text(
        _preferences,
        addressKey,
        radio ? 'Radio address' : 'Rotator address',
        defaultAddress,
        validate: (value) => _addressError(value, autoStart),
      ),
      Tooltip(
        message:
            'Check the saved endpoint at startup and launch $name if it is idle and unavailable.',
        child: SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text('Start $name automatically'),
          subtitle: Text(
            status ?? 'Check the port when Satellite Station opens',
          ),
          value: autoStart,
          onChanged: (value) => setState(() => values['autoStart'] = value),
        ),
      ),
      _text(
        values,
        'executable',
        '$name executable',
        '',
        helper: 'Blank uses bundled Hamlib or searches PATH',
      ),
      _daemonDropdown(values, 'model', '$name Hamlib model ID', model, models),
      _daemonDropdown(
        values,
        'serial',
        '$name serial device',
        serial,
        {
          '': 'Select a serial device',
          for (final device in devices) device: device,
        },
        validate: (value) =>
            autoStart && (value.isEmpty || value.startsWith('-'))
            ? 'Enter the local serial device'
            : null,
      ),
      _daemonDropdown(values, 'baud', '$name baud rate', baud, {
        for (final rate in rates) rate: rate.toString(),
      }),
      if (radio)
        Tooltip(
          message:
              'Allow software to key the transmitter through a newly started local rigctld.',
          child: SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('Enable CAT PTT'),
            subtitle: const Text(
              'Applies when Satellite Station starts a new local rigctld',
            ),
            value: values['catPtt'] == true,
            onChanged: (enabled) => setState(() => values['catPtt'] = enabled),
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final remote = widget.remote;
    return AlertDialog(
      title: const Text('Station settings'),
      titlePadding: const EdgeInsets.fromLTRB(20, 14, 20, 5),
      contentPadding: const EdgeInsets.fromLTRB(20, 5, 20, 0),
      actionsPadding: const EdgeInsets.fromLTRB(18, 5, 18, 10),
      content: SizedBox(
        width: 470,
        height: 360,
        child: Column(
          children: [
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final (index, title) in [
                    'Tracking',
                    if (!remote || widget.remoteObserver) 'Observer',
                    if (!remote) ...['Hamlib', 'Rotator'],
                    'Updates',
                  ].indexed)
                    Padding(
                      padding: const EdgeInsets.only(right: 5),
                      child: ChoiceChip(
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        label: Text(title),
                        selected: _section == index,
                        onSelected: (_) => setState(() => _section = index),
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: IndexedStack(
                index: _section,
                sizing: StackFit.expand,
                children: [
                  _panel(0, [
                    if (!remote)
                      _choice(
                        'catMode',
                        'CAT operating mode',
                        'receive',
                        const {
                          'receive': 'Receive only',
                          'split': 'Split VFOs',
                          'single': 'Single VFO with Prepare TX (FT-817ND)',
                        },
                      ),
                    if (!widget.standalone)
                      _choice('vfo', 'Receive VFO', 'VFOA', {
                        for (final vfo in ['VFOA', 'VFOB', 'RX', 'Main', 'Sub'])
                          vfo: vfo,
                      }),
                    if (remote || _preferences['catMode'] == 'split')
                      _number(
                        _preferences,
                        'splitTxSeconds',
                        'Split CAT TX update interval',
                        15,
                        5,
                        120,
                        unit: 'seconds',
                        whole: true,
                      ),
                    _number(
                      _preferences,
                      'minimumElevation',
                      'Minimum elevation',
                      5,
                      0,
                      89.9,
                      unit: '°',
                    ),
                    if (widget.standalone)
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Return Home after LOS'),
                        value: _preferences['homeAfterPass'] == true,
                        onChanged: (on) =>
                            setState(() => _preferences['homeAfterPass'] = on),
                      ),
                    KeplerianSourcesEditor(
                      preferences: _preferences,
                      allowEditing: !remote || widget.standalone,
                      onChanged: () => setState(() {}),
                    ),
                    _choice('plot', 'Default plot', 'sky', const {
                      'sky': 'Sky plot',
                      'world': 'World map',
                    }),
                    if (remote && widget.remoteHardware) ...[
                      const Divider(),
                      Text(
                        'Hamlib',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      for (final daemon in ['rigctld', 'rotctld']) ...[
                        Wrap(
                          key: daemon == 'rigctld'
                              ? _rigctldHeading
                              : _rotctldHeading,
                          spacing: 6,
                          children: [
                            _startButton(daemon),
                            if (widget.canRestartHamlib)
                              _startButton(daemon, restart: true),
                          ],
                        ),
                        if (_starts[daemon] case final result?) Text(result),
                      ],
                    ],
                  ]),
                  if (!remote || widget.remoteObserver)
                    _panel(1, [
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: Tooltip(
                          message:
                              'Fill the observer coordinates and altitude from this device when available.',
                          child: OutlinedButton.icon(
                            onPressed: _locating ? null : _useDeviceLocation,
                            icon: _locating
                                ? const SizedBox.square(
                                    dimension: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.my_location),
                            label: Text(
                              _locating
                                  ? 'Getting location…'
                                  : 'Use device location',
                            ),
                          ),
                        ),
                      ),
                      if (_locationMessage case final message?)
                        Semantics(liveRegion: true, child: Text(message)),
                      if (_locationError case final error?)
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            error,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                      if (_locationError != null &&
                          defaultTargetPlatform == TargetPlatform.windows) ...[
                        const Text(
                          'In Windows Settings → Privacy & security → Location, turn on Location services. '
                          'If the toggle is unavailable or the error persists, open Services as an administrator, '
                          'set Geolocation Service to Manual, and select Start. Then try again.',
                        ),
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: TextButton(
                            onPressed: _openWindowsLocationSettings,
                            child: const Text('Open Windows location settings'),
                          ),
                        ),
                      ],
                      SegmentedButton<bool>(
                        segments: const [
                          ButtonSegment(
                            value: false,
                            label: Text('Coordinates'),
                            tooltip:
                                'Enter latitude and longitude in decimal degrees.',
                          ),
                          ButtonSegment(
                            value: true,
                            label: Text('Maidenhead grid'),
                            tooltip:
                                'Use the center of an amateur radio grid locator.',
                          ),
                        ],
                        selected: {_gridEntry},
                        onSelectionChanged: (selected) =>
                            setState(() => _gridEntry = selected.single),
                      ),
                      if (_gridEntry) ...[
                        _text(
                          _observer,
                          'grid',
                          'Grid locator',
                          '',
                          helper: 'Uses the center of the entered grid',
                          validate: (value) =>
                              RegExp(
                                r'^[A-R]{2}\d{2}(?:[A-X]{2}(?:\d{2})?)?$',
                                caseSensitive: false,
                              ).hasMatch(value)
                              ? null
                              : 'Enter a 4-, 6-, or 8-character locator',
                        ),
                      ] else ...[
                        const Text(
                          'Use decimal degrees. South and west are negative.',
                        ),
                        Text('Maidenhead grid · ${_observerGrid ?? '—'}'),
                        _number(
                          _observer,
                          'latitudeDeg',
                          'Latitude',
                          null,
                          -90,
                          90,
                          unit: '°',
                          onChanged: (value) =>
                              _editCoordinate('latitudeDeg', value),
                          fieldKey: ValueKey((
                            'latitudeDeg',
                            _locationRevision,
                          )),
                        ),
                        _number(
                          _observer,
                          'longitudeDeg',
                          'Longitude',
                          null,
                          -180,
                          180,
                          unit: '°',
                          onChanged: (value) =>
                              _editCoordinate('longitudeDeg', value),
                          fieldKey: ValueKey((
                            'longitudeDeg',
                            _locationRevision,
                          )),
                        ),
                      ],
                      _number(
                        _observer,
                        'heightM',
                        'Observer altitude',
                        null,
                        _minimumAltitudeM,
                        _maximumAltitudeM,
                        unit: 'm',
                        fieldKey: ValueKey(('heightM', _locationRevision)),
                      ),
                      const Divider(),
                      _text(
                        _observer,
                        'secondGrid',
                        'Second observer grid (optional)',
                        '',
                        helper: 'Used for shared visibility and look angles',
                        validate: (value) =>
                            value.isEmpty || gridCenter(value) != null
                            ? null
                            : 'Enter a 4-, 6-, or 8-character Maidenhead grid.',
                      ),
                    ]),
                  if (!remote) ...[
                    _panel(2, [
                      const Text(
                        'Start uses the saved settings for each daemon.',
                      ),
                      if (widget.canRestartHamlib)
                        const Text(
                          'Restart keeps the arguments of the running daemon.',
                        ),
                      ..._daemon(radio: true),
                      const Divider(),
                      ..._daemon(radio: false),
                    ]),
                    _panel(3, [
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Return Home after a pass'),
                        subtitle: const Text(
                          'After LOS when the rotator followed the pass',
                        ),
                        value: _preferences['homeAfterPass'] == true,
                        onChanged: (enabled) => setState(
                          () => _preferences['homeAfterPass'] = enabled,
                        ),
                      ),
                      _number(
                        _rotator,
                        'minAzimuthDeg',
                        'Minimum azimuth',
                        0,
                        -720,
                        720,
                        unit: '°',
                      ),
                      _number(
                        _rotator,
                        'maxAzimuthDeg',
                        'Maximum azimuth',
                        360,
                        -720,
                        720,
                        unit: '°',
                      ),
                      _number(
                        _rotator,
                        'minElevationDeg',
                        'Minimum rotator elevation',
                        0,
                        -90,
                        180,
                        unit: '°',
                      ),
                      _number(
                        _rotator,
                        'maxElevationDeg',
                        'Maximum rotator elevation',
                        90,
                        -90,
                        180,
                        unit: '°',
                      ),
                      _number(
                        _rotator,
                        'minMoveDeg',
                        'Minimum movement',
                        .5,
                        0,
                        10,
                        unit: '°',
                      ),
                      if (_wrap.isNotEmpty) ...[
                        const Text('Cable wrap'),
                        _number(
                          _wrap,
                          'neutralAzimuthDeg',
                          'Untwisted azimuth',
                          0,
                          0,
                          359.999,
                          unit: '°',
                        ),
                        _number(
                          _wrap,
                          'counterclockwiseDeg',
                          'Measured counterclockwise travel',
                          null,
                          5,
                          720,
                          unit: '°',
                          optional: true,
                        ),
                        _number(
                          _wrap,
                          'clockwiseDeg',
                          'Measured clockwise travel',
                          null,
                          5,
                          720,
                          unit: '°',
                          optional: true,
                        ),
                      ],
                    ]),
                  ],
                  SoftwareUpdates(installed: widget.packageInfo),
                ],
              ),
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
          onPressed: _locating ? null : _apply,
          child: const Text('Apply'),
        ),
      ],
    );
  }
}
