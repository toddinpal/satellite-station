import 'dart:async';
import 'dart:ui' show AppExitResponse, FontFeature;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'amsat_status.dart';
import 'bridge.dart';
import 'sky_plot.dart';
import 'station_settings.dart';
import 'world_plot.dart';

const _background = Color(0xFF101820);
const _surface = Color(0xFF17232E);
const _line = Color(0xFF314351);
const _accent = Color(0xFF82E9D8);
const _muted = Color(0xFFA4B6C7);
const _appTitle = 'Satellite Station';
const _windowChannel = MethodChannel('satellite_station/window');

void main(List<String> arguments) {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    StationApp(
      connection: ProcessStationConnection(
        projectDirectory: arguments.isEmpty ? null : arguments.first,
      ),
    ),
  );
}

class StationApp extends StatelessWidget {
  const StationApp({super.key, required this.connection, this.remoteActions});

  final StationConnection connection;
  final Widget? remoteActions;

  @override
  Widget build(BuildContext context) {
    final scheme =
        ColorScheme.fromSeed(
          seedColor: _accent,
          brightness: Brightness.dark,
        ).copyWith(
          primary: _accent,
          onPrimary: _background,
          surface: _surface,
          onSurface: const Color(0xFFF1F6FA),
          outline: _line,
          onSurfaceVariant: _muted,
        );
    return MaterialApp(
      title: _appTitle,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: scheme,
        scaffoldBackgroundColor: _background,
        dividerColor: _line,
        inputDecorationTheme: const InputDecorationTheme(
          border: OutlineInputBorder(),
          isDense: true,
          contentPadding: EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        ),
      ),
      home: StationScreen(connection: connection, remoteActions: remoteActions),
    );
  }
}

enum _Catalog { saved, visible, upcoming }

class SatelliteGroup {
  const SatelliteGroup(this.id, this.name, [this.savedIds]);

  final String id;
  final String name;
  final Set<int>? savedIds;
}

class Satellite {
  const Satellite(
    this.id,
    this.name,
    this.downlink,
    this.uplink,
    this.elevation,
    this.aos,
    this.azimuth,
    this.los,
    this.losBeyondWindow,
    this.peakElevation,
    this.peakElevationIsLowerBound,
    this.peakAt,
    this.durationSeconds,
    this.downlinkMode,
    this.uplinkMode, [
    this.alternatives = const [],
  ]);
  factory Satellite.fromJson(StationMessage json) => Satellite(
    json['noradId'] as int,
    json['name'] as String,
    json['downlinkHz'] as num?,
    json['uplinkHz'] as num?,
    json['elevationDeg'] as num?,
    json['startsAt'] as String?,
    json['azimuthDeg'] as num?,
    json['endsAt'] as String?,
    json['losBeyondWindow'] == true,
    json['peakElevationDeg'] as num?,
    json['peakElevationIsLowerBound'] == true,
    json['peakAt'] as String?,
    json['durationSeconds'] as num?,
    json['downlinkMode'] as String?,
    json['uplinkMode'] as String?,
    (json['alternatives'] as List?)?.cast<StationMessage>() ?? const [],
  );

  final int id;
  final String name;
  final num? downlink;
  final num? uplink;
  final num? elevation;
  final String? aos;
  final num? azimuth;
  final String? los;
  final bool losBeyondWindow;
  final num? peakElevation;
  final bool peakElevationIsLowerBound;
  final String? peakAt;
  final num? durationSeconds;
  final String? downlinkMode;
  final String? uplinkMode;
  final List<StationMessage> alternatives;
}

class StationScreen extends StatefulWidget {
  const StationScreen({
    super.key,
    required this.connection,
    this.remoteActions,
  });

  final StationConnection connection;
  final Widget? remoteActions;

  @override
  State<StationScreen> createState() => _StationScreenState();
}

class _StationScreenState extends State<StationScreen> {
  late final StreamSubscription<StationMessage> _subscription;
  late final AppLifecycleListener _lifecycle;
  final _downlink = TextEditingController();
  final _passClock = ValueNotifier(DateTime.now());
  Timer? _passTimer;
  List<SatelliteGroup> _groups = const [SatelliteGroup('all', 'All amateur')];
  String _group = 'all';
  List<Satellite> _saved = const [];
  String? _operatingPreset;
  List<Satellite> _visible = const [];
  List<Satellite> _upcoming = const [];
  Satellite? _selected;
  Satellite? _runningSatellite;
  bool _selectionChangedDuringPass = false;
  StationMessage? _sample;
  StationMessage? _preview;
  String? _previewError;
  String? _catalogError;
  int? _previewRequest;
  int _previewSequence = 0;
  List<SkyPoint> _trail = const [];
  String? _error;
  String? _notice;
  String? _name;
  StationMessage? _activePass;
  bool _replayPass = false;
  String? _visibleAt;
  String? _stationLocation;
  ({num latitude, num longitude})? _observerPosition;
  StationMessage _stationSettings = const {};
  final _daemonStatus = <String, String>{};
  final _daemonErrors = <String, String>{};
  bool _savingSettings = false;
  String _plot = 'sky';
  Set<MapLayer> _mapLayers = {MapLayer.footprint};
  bool _heardOnly = false;
  int _heardHours = 24;
  bool _homing = false;
  AmsatStatusFeed? _amsat;
  AmsatCatalogComments _amsatComments = const AmsatCatalogComments();
  ({num azimuth, num elevation})? _antennaPosition;
  bool _antennaAtHome = false;
  bool _offeredSavedCable = false;
  String? _antennaError;
  StationMessage? _cableWrap;
  int _rotatorRequest = 0;
  String? _windowTitle;
  num? _upcomingMinimum;
  int _unavailable = 0;
  String _phase = 'idle';
  String _source = 'amsat';
  String _radio = '127.0.0.1:4532';
  String _rotator = '127.0.0.1:4533';
  String _vfo = 'VFOA';
  double _minimumElevation = 5;
  bool _ready = false;
  bool _busy = false;
  bool _scanning = false;
  bool _catalogPending = false;
  int _catalogRequest = 0;
  DateTime? _catalogRefreshAt;
  _Catalog _catalogTab = _Catalog.saved;
  bool _useRadio = false;
  String _catMode = 'receive';
  bool get _splitCat => _catMode == 'split';
  bool get _singleCat => _catMode == 'single';
  String? get _splitTransmitVfo => const {
    'VFOA': 'VFOB',
    'VFOB': 'VFOA',
    'Main': 'Sub',
    'Sub': 'Main',
  }[_vfo];
  String _vfoLabel(String vfo) =>
      vfo.startsWith('VFO') && vfo.length == 4 ? 'VFO ${vfo[3]}' : vfo;
  int _txUpdateSeconds = 15;
  bool _useRotator = false;

  @override
  void initState() {
    super.initState();
    _passTimer = Timer.periodic(const Duration(seconds: 1), _catalogTick);
    _subscription = widget.connection.events.listen(_receive);
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        try {
          await widget.connection.close();
          return AppExitResponse.exit;
        } on TimeoutException {
          return AppExitResponse.cancel;
        }
      },
    );
    unawaited(widget.connection.start());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    unawaited(_subscription.cancel());
    unawaited(widget.connection.close().catchError((Object _) {}));
    _passTimer?.cancel();
    _passClock.dispose();
    _downlink.dispose();
    super.dispose();
  }

  void _receive(StationMessage event) {
    if (!mounted) return;
    StationMessage? homeRecovery;
    StationMessage? savedCable;
    var refreshPreview = false;
    var refreshRotator = false;
    var startAmsat = false;
    setState(() {
      switch (event['type']) {
        case 'ready':
          startAmsat = !_ready;
          _ready = true;
          _saved = _satellites(event);
          _cableWrap = event['cableWrap'] as StationMessage?;
          _setStationLocation(event['location']);
          if (event['settings'] case final StationMessage settings
              when widget.remoteActions == null) {
            _applyStationSettings(settings, initial: true);
          }
          if (event['groups'] case final List<dynamic> groups
              when groups.isNotEmpty) {
            _groups = groups
                .cast<StationMessage>()
                .map(
                  (group) => SatelliteGroup(
                    group['id'] as String,
                    group['name'] as String,
                    (group['savedIds'] as List).cast<int>().toSet(),
                  ),
                )
                .toList();
          }
          final saved = _savedInGroup;
          if (saved.isNotEmpty) _selected = saved.first;
          refreshPreview = _selected != null;
          refreshRotator = true;
        case 'stationSettings':
          _savingSettings = false;
          _setStationLocation(event['location']);
          _cableWrap = event['cableWrap'] as StationMessage?;
          final previousRotator = _rotator;
          _applyStationSettings(event['settings'] as StationMessage);
          _preview = null;
          _previewError = null;
          refreshPreview = _selected != null;
          refreshRotator =
              previousRotator != _rotator || event['rotatorChanged'] == true;
          if (refreshRotator) {
            _antennaPosition = null;
            _antennaAtHome = false;
            _antennaError = null;
          }
        case 'hamlibStartup':
          final daemon = event['daemon'] as String;
          switch (event['status']) {
            case 'started':
              _daemonStatus[daemon] = 'Started on ${event['address']}';
            case 'existing':
              _daemonStatus[daemon] =
                  'Port already in use at ${event['address']}';
            default:
              final error = event['message'] as String? ?? 'Startup failed';
              _daemonStatus[daemon] = error;
              _daemonErrors[daemon] = '$daemon startup: $error';
          }
        case 'amsatStatus':
          _amsat = AmsatStatusFeed.fromJson(event);
        case 'amsatComments':
          _amsatComments = AmsatCatalogComments.fromJson(
            event['comments'] as List,
          );
        case 'cableWrap':
          _cableWrap = event['cableWrap'] as StationMessage?;
        case 'rotatorHome':
          _homing = false;
          _antennaAtHome = event['atHome'] == true;
          _cableWrap = event['cableWrap'] as StationMessage?;
          if (event['position'] case {
            'azimuthDeg': final num az,
            'elevationDeg': final num el,
          }) {
            _antennaPosition = (azimuth: az, elevation: el);
          } else if (event['recovery'] case final StationMessage recovery) {
            homeRecovery = recovery;
          } else {
            _error = event['message'] as String?;
          }
        case 'rotatorPosition':
          if (event['requestId'] != _rotatorRequest) break;
          _antennaAtHome = event['atHome'] == true;
          _cableWrap = event['cableWrap'] as StationMessage?;
          if (event case {
            'azimuthDeg': final num azimuth,
            'elevationDeg': final num elevation,
          }) {
            _antennaPosition = (azimuth: azimuth, elevation: elevation);
            _antennaError = null;
            if (!_offeredSavedCable &&
                widget.remoteActions == null &&
                event['savedCable'] is StationMessage) {
              _offeredSavedCable = true;
              savedCable = event['savedCable'] as StationMessage;
            }
          } else {
            _antennaPosition = null;
            _antennaError = event['message'] as String?;
          }
        case 'visible':
          if (!_matchesCatalog(event, _Catalog.visible)) break;
          _visible = _satellites(event);
          _visibleAt = event['at'] as String?;
          _catalogFinished(DateTime.now().add(const Duration(seconds: 2)));
        case 'upcoming':
          if (!_matchesCatalog(event, _Catalog.upcoming)) break;
          _upcoming = _satellites(event);
          _upcomingMinimum = event['minimumElevation'] as num;
          _unavailable = event['unavailable'] as int;
          final nextUpdate = DateTime.now().add(const Duration(minutes: 1));
          final nextRise = _upcoming.isEmpty
              ? null
              : DateTime.tryParse(_upcoming.first.aos ?? '');
          _catalogFinished(
            nextRise != null && nextRise.isBefore(nextUpdate)
                ? nextRise
                : nextUpdate,
          );
        case 'phase':
          _phase = event['phase'] as String;
          _name = (event['name'] as String?) ?? _name;
          if (event['pass'] case final StationMessage pass) _activePass = pass;
        case 'sample':
          _preview = null;
          _previewRequest = null;
          _previewError = null;
          _sample = event;
          if (event['beforeAos'] != true) {
            final point = SkyPoint(
              (event['azimuthDeg'] as num).toDouble(),
              (event['elevationDeg'] as num).toDouble(),
            );
            _trail = [..._trail.skip(_trail.length >= 1000 ? 1 : 0), point];
          }
        case 'preview':
          if (_previewRequest != null &&
              event['requestId'] == _previewRequest) {
            _preview = event;
          }
        case 'previewError':
          if (_previewRequest != null &&
              event['requestId'] == _previewRequest) {
            _preview = null;
            _previewRequest = null;
            _previewError = event['message'] as String?;
          }
        case 'notice':
          _notice = event['message'] as String?;
        case 'done':
          _busy = false;
          _runningSatellite = null;
          if (_selectionChangedDuringPass) {
            _selectionChangedDuringPass = false;
            _name = null;
            _sample = null;
            _preview = null;
            _trail = const [];
            _activePass = null;
            _replayPass = false;
          }
          if (!_replayPass) _activePass = null;
          refreshPreview = _selected != null;
          _phase = _error != null
              ? 'error'
              : event['stopped'] == true
              ? 'stopped'
              : 'complete';
        case 'error':
          final operation = event['operation'];
          if (operation == 'saveStationSettings') _savingSettings = false;
          if (operation == 'rotatorHome' || operation == 'startup')
            _homing = false;
          if (operation == 'visible' || operation == 'upcoming') {
            final tab = operation == 'visible'
                ? _Catalog.visible
                : _Catalog.upcoming;
            if (!_matchesCatalog(event, tab)) break;
            final requested = _scanning;
            _catalogFinished(DateTime.now().add(const Duration(seconds: 30)));
            if (requested) _catalogError = event['message'] as String?;
            break;
          }
          _error = event['message'] as String?;
          if (operation == 'startup') {
            _ready = false;
            _busy = false;
            _scanning = false;
            _catalogPending = false;
            _previewRequest = null;
            _antennaPosition = null;
            _antennaError = 'The tracking engine is unavailable.';
            _amsat = AmsatStatusFeed(
              observations: _amsat?.observations ?? const [],
              failed: true,
              lastHeard: _amsat?.lastHeard,
              heardFailed: true,
            );
            _phase = 'error';
          }
      }
    });
    if (refreshPreview) _loadPreview(_selected);
    if (refreshRotator) _monitorRotator();
    if (homeRecovery case final recovery?)
      unawaited(_confirmHomeRecovery(recovery));
    if (savedCable case final checkpoint?) {
      unawaited(_confirmSavedCable(checkpoint));
    }
    if (event['type'] == 'stationSettings' && _catalogTab != _Catalog.saved) {
      _openCatalog(_catalogTab);
    }
    if (startAmsat) widget.connection.send({'command': 'monitorAmsatStatus'});
  }

  void _setStationLocation(Object? value) {
    if (value case {
      'latitudeDeg': final num latitude,
      'longitudeDeg': final num longitude,
      'grid': final String grid,
    }) {
      _observerPosition = (latitude: latitude, longitude: longitude);
      _stationLocation =
          '${_coordinate(latitude, 'N', 'S')}, '
          '${_coordinate(longitude, 'E', 'W')} · Grid $grid';
    }
  }

  void _monitorRotator() {
    widget.connection.send({
      'command': 'monitorRotator',
      'requestId': ++_rotatorRequest,
      'rotator': _rotator,
    });
  }

  bool get _rotatorCanMove =>
      _cableWrap == null || _cableWrap?['cableOffsetDeg'] is num;

  Future<void> _confirmSavedCable(StationMessage checkpoint) async {
    final azimuth = _degrees(checkpoint['azimuthDeg'] as num?);
    final elevation = _degrees(checkpoint['elevationDeg'] as num?);
    final offset = checkpoint['cableOffsetDeg'] as num;
    final direction = offset < 0 ? 'counterclockwise' : 'clockwise';
    final rotation = offset == 0
        ? 'untwisted'
        : '${_degrees(offset.abs())} $direction from untwisted';
    final rotator = _rotator;
    final useSaved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('Confirm the saved antenna position'),
        content: Text(
          'The controller matches the saved position of $azimuth azimuth and $elevation elevation. '
          'The saved cable position is $rotation.\n\n'
          'Has the antenna stayed in this position since Satellite Station last closed?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('It moved or I’m unsure'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Use saved position'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    widget.connection.send({
      'command': 'restoreCablePosition',
      'rotator': rotator,
      'accept': useSaved == true,
    });
  }

  void _returnHome({StationMessage? confirmation}) {
    if (_homing) {
      widget.connection.send({'command': 'stopRotatorHome'});
      return;
    }
    if (_busy ||
        _savingSettings ||
        _antennaPosition == null ||
        _antennaAtHome) {
      return;
    }
    setState(() {
      _homing = true;
      _notice = null;
      _error = null;
    });
    widget.connection.send({'command': 'rotatorHome', ...?confirmation});
  }

  Future<void> _confirmHomeRecovery(StationMessage recovery) async {
    final position = recovery['position'] as StationMessage;
    final neutral = recovery['neutralAzimuthDeg'] as num;
    final routes = (recovery['routes'] as List).cast<StationMessage>();
    String direction(num angle) => angle < 0 ? 'counterclockwise' : 'clockwise';
    final offset = await showDialog<num>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Confirm the cable position'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'The antenna reports ${_degrees(position['azimuthDeg'] as num?)} azimuth. '
                'Its untwisted heading is ${_degrees(neutral)}.',
              ),
              const SizedBox(height: 8),
              const Text(
                'Check the coax at the mount or use a known movement history to confirm its actual rotation. '
                'If you’re unsure, cancel and use the controller locally while watching the cables.',
              ),
              const SizedBox(height: 10),
              for (final route in routes)
                Builder(
                  builder: (context) {
                    final offset = route['offsetDeg'] as num;
                    final move = route['moveDeg'] as num;
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        offset == 0
                            ? 'Confirm coax is untwisted'
                            : 'Confirm ${_degrees(offset.abs())} ${direction(offset)} from untwisted',
                      ),
                      subtitle: Text(
                        move == 0
                            ? 'Lower elevation to 0°'
                            : 'Return Home by turning ${_degrees(move.abs())} ${direction(move)}',
                      ),
                      trailing: const Icon(Icons.arrow_forward),
                      onTap: () => Navigator.pop(context, offset),
                    );
                  },
                ),
            ],
          ),
        ),
        scrollable: true,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
    if (offset == null || !mounted || _busy || _homing) return;
    _returnHome(
      confirmation: {'recoveryId': recovery['id'], 'offsetDeg': offset},
    );
  }

  Future<void> _confirmCableReference(num neutral) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Confirm the untwisted heading'),
        content: Text(
          'Confirm at the mount that the antenna is at ${_degrees(neutral)} '
          'azimuth and the coax is relaxed and untwisted.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Confirm reference'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted && !_busy && !_homing) {
      setState(() => _error = null);
      widget.connection.send({
        'command': 'calibrateCableWrap',
        'rotator': _rotator,
      });
    }
  }

  List<Satellite> _satellites(StationMessage event) =>
      (event['satellites'] as List)
          .cast<StationMessage>()
          .map(Satellite.fromJson)
          .toList();

  bool _matchesCatalog(StationMessage event, _Catalog tab) =>
      tab == _catalogTab &&
      (event['group'] ?? _group) == _group &&
      (event['requestId'] == null || event['requestId'] == _catalogRequest);

  void _catalogFinished(DateTime nextRefresh) {
    _catalogPending = false;
    _scanning = false;
    _catalogRefreshAt = nextRefresh;
  }

  List<Satellite> get _savedInGroup {
    final ids = _groups.firstWhere((group) => group.id == _group).savedIds;
    return ids == null
        ? _saved
        : _saved.where((item) => ids.contains(item.id)).toList();
  }

  void _changeGroup(String? group) {
    if (group == null || group == _group) return;
    setState(() {
      _group = group;
      _visible = const [];
      _upcoming = const [];
      _visibleAt = null;
      _upcomingMinimum = null;
      _unavailable = 0;
    });
    _select(null);
    _openCatalog(_catalogTab);
  }

  void _openCatalog(_Catalog tab) {
    _passClock.value = DateTime.now();
    setState(() {
      _catalogTab = tab;
      _scanning = tab != _Catalog.saved;
      _catalogError = null;
      if (!_busy) _error = null;
      _catalogPending = false;
      _catalogRefreshAt = null;
    });
    if (tab == _Catalog.saved) return;
    _requestCatalog();
  }

  void _catalogTick(Timer timer) {
    final now = DateTime.now();
    final previous = _passClock.value;
    _passClock.value = now;
    if (_heardOnly &&
        _amsat?.heardReports(_heardHours).any((report) {
              final expires = report.at.add(Duration(hours: _heardHours));
              return expires.isAfter(previous) && !expires.isAfter(now);
            }) ==
            true) {
      setState(() {});
    }
    final nextRefresh = _catalogRefreshAt;
    if (_ready &&
        !_catalogPending &&
        nextRefresh != null &&
        !now.isBefore(nextRefresh)) {
      _requestCatalog();
    }
  }

  void _requestCatalog() {
    _catalogPending = true;
    widget.connection.send({
      'command': _catalogTab.name,
      'requestId': ++_catalogRequest,
      'group': _group,
      'source': _source,
      'minimumElevation': _minimumElevation,
      'useRotator': _useRotator,
    });
  }

  void _select(Satellite? satellite) {
    if (_busy) {
      setState(() {
        if (_selected?.id != satellite?.id) _operatingPreset = null;
        _selected = satellite;
        _selectionChangedDuringPass = true;
        _downlink.clear();
      });
      return;
    }
    setState(() {
      if (_selected?.id != satellite?.id) _operatingPreset = null;
      _selected = satellite;
      _name = null;
      _activePass = null;
      _replayPass = false;
      _notice = null;
      _sample = null;
      _preview = null;
      _previewError = null;
      _trail = const [];
      _phase = 'idle';
      _downlink.clear();
    });
    _loadPreview(satellite);
  }

  void _loadPreview(Satellite? satellite) {
    if (satellite == null) {
      if (_previewRequest != null) {
        _previewRequest = null;
        widget.connection.send({'command': 'stopPreview'});
      }
      return;
    }
    _previewRequest = ++_previewSequence;
    widget.connection.send({
      'command': 'preview',
      'requestId': _previewRequest,
      'noradId': satellite.id,
      if (_selectedOperatingPreset?['id'] case final String preset)
        'presetId': preset,
      'group': _group,
      'source': _source,
      'minimumElevation': _minimumElevation,
      'useRotator': _useRotator,
      if (satellite.aos case final String startsAt) 'startsAt': startsAt,
    });
  }

  void _start({bool demo = false}) {
    if (_homing) return;
    final satellite = _selected;
    if (!demo && satellite == null) return;
    final entered = _downlink.text.trim();
    if (!demo && _useRadio && (_splitCat || _singleCat)) {
      final label = _splitCat ? 'Split CAT' : 'Single-VFO CAT';
      final preset = _selectedOperatingPreset;
      final uplink = preset == null ? satellite?.uplink : preset['uplinkHz'];
      final downlink = preset == null
          ? satellite?.downlink
          : preset['downlinkHz'];
      if (uplink == null || downlink == null || entered.isNotEmpty) {
        setState(
          () => _error =
              '$label needs saved RX and TX frequencies. Clear the downlink override.',
        );
        return;
      }
      if ((_splitCat && _splitTransmitVfo == null) ||
          (_singleCat && _vfo != 'VFOA' && _vfo != 'VFOB')) {
        setState(
          () => _error =
              'Select a paired receive VFO in Station settings for $label.',
        );
        return;
      }
    }
    final mhz = double.tryParse(entered);
    if (!demo &&
        entered.isNotEmpty &&
        (mhz == null || !mhz.isFinite || mhz <= 0)) {
      setState(() => _error = 'Enter a valid downlink frequency in MHz.');
      return;
    }
    setState(() {
      _busy = true;
      _runningSatellite = demo ? null : satellite;
      _selectionChangedDuringPass = false;
      _scanning = false;
      if (_catalogPending) {
        _catalogPending = false;
        _catalogRefreshAt = DateTime.now();
        _catalogRequest++;
      }
      _phase = 'loading';
      _error = null;
      _notice = null;
      _sample = null;
      if (demo) {
        _preview = null;
        _previewError = null;
      }
      _activePass = null;
      _replayPass = demo;
      _trail = const [];
      _name = demo
          ? 'ISS historical demo'
          : _selectedOperatingPreset?['name'] as String? ?? satellite!.name;
    });
    if (demo) {
      _loadPreview(null);
      widget.connection.send({'command': 'replay'});
    } else {
      widget.connection.send({
        'command': 'live',
        'noradId': satellite!.id,
        if (_selectedOperatingPreset?['id'] case final String preset)
          'presetId': preset,
        'group': _group,
        'minimumElevation': _minimumElevation,
        'source': _source,
        if (satellite.aos case final String startsAt) 'startsAt': startsAt,
        if (mhz != null) 'downlinkHz': (mhz * 1e6).round(),
        if (_useRadio) ...{'rig': _radio, 'vfo': _vfo},
        if (_useRadio && _splitCat) ...{
          'splitCat': true,
          'txUpdateIntervalSeconds': _txUpdateSeconds,
        },
        if (_useRadio && _singleCat) 'singleCat': true,
        if (_useRotator && _rotatorCanMove) 'rotator': _rotator,
      });
    }
  }

  void _stop() {
    setState(() => _phase = 'stopping');
    widget.connection.send({'command': 'stop'});
  }

  Future<void> _settings() async {
    final remote = widget.remoteActions != null;
    final saved =
        _stationSettings['preferences'] as StationMessage? ?? const {};
    final applied = await showDialog<StationMessage>(
      context: context,
      builder: (context) => StationSettingsDialog(
        remote: remote,
        connection: widget.connection,
        current: {
          ..._stationSettings,
          'daemonStatus': _daemonStatus,
          'preferences': {
            ...saved,
            'radioAddress': _radio,
            'rotatorAddress': _rotator,
            'vfo': _vfo,
            'splitTxSeconds': _txUpdateSeconds,
            'minimumElevation': _minimumElevation,
            'orbitSource': _source,
            'catMode': _catMode,
          },
        },
      ),
    );
    if (applied == null || !mounted) return;
    if (remote) {
      setState(() {
        _applyStationSettings(applied);
        _preview = null;
        _previewError = null;
      });
      if (_catalogTab != _Catalog.saved) _openCatalog(_catalogTab);
      _loadPreview(_selected);
      return;
    }
    setState(() {
      _savingSettings = true;
      _error = null;
    });
    widget.connection.send({
      'command': 'saveStationSettings',
      'settings': applied,
    });
  }

  void _applyStationSettings(StationMessage settings, {bool initial = false}) {
    final previous = _stationSettings['preferences'] as StationMessage?;
    final values = settings['preferences'] as StationMessage;
    _stationSettings = settings;
    _source = values['orbitSource'] as String;
    _radio = values['radioAddress'] as String;
    _rotator = values['rotatorAddress'] as String;
    _vfo = values['vfo'] as String;
    _txUpdateSeconds = values['splitTxSeconds'] as int;
    _catMode = values['catMode'] as String? ?? _catMode;
    _minimumElevation = (values['minimumElevation'] as num).toDouble();
    final defaultPlot = values['plot'] as String? ?? 'sky';
    if (initial || defaultPlot != (previous?['plot'] ?? 'sky')) {
      _plot = defaultPlot;
    }
    if (values['mapLayers'] case final List<dynamic> layers) {
      _mapLayers = MapLayer.values
          .where((layer) => layers.contains(layer.name))
          .toSet();
    }
    _heardOnly = values['heardOnly'] == true;
    _heardHours = values['heardHours'] as int? ?? 24;
  }

  void _saveDisplayPreferences({
    String? plot,
    Set<MapLayer>? mapLayers,
    bool? heardOnly,
    int? heardHours,
  }) {
    final changes = {
      if (plot != null) 'plot': plot,
      if (mapLayers != null)
        'mapLayers': mapLayers.map((layer) => layer.name).toList(),
      if (heardOnly != null) 'heardOnly': heardOnly,
      if (heardHours != null) 'heardHours': heardHours,
    };
    setState(() {
      if (plot != null) _plot = plot;
      if (mapLayers != null) _mapLayers = mapLayers;
      if (heardOnly != null) _heardOnly = heardOnly;
      if (heardHours != null) _heardHours = heardHours;
      _stationSettings = {
        ..._stationSettings,
        'preferences': {
          ...?(_stationSettings['preferences'] as StationMessage?),
          ...changes,
        },
      };
    });
    if (widget.remoteActions == null && _ready) {
      widget.connection.send({'command': 'saveDisplayPreferences', ...changes});
    }
  }

  void _updateWindowTitle() {
    final name = _busy ? _name : _selected?.name;
    final displayed = (_busy ? _sample : null) ?? _preview;
    final title = [
      _appTitle,
      if (_stationLocation case final location?) location,
      if (name != null) ...[
        name,
        'RX ${_frequency(displayed?['rxHz'] as num?)}',
        'TX ${_frequency(displayed?['txHz'] as num?)}',
      ],
    ].join(' · ');
    if (title == _windowTitle) return;
    _windowTitle = title;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || _windowTitle != title) return;
      try {
        await _windowChannel.invokeMethod<void>('setTitle', title);
      } on MissingPluginException {
        // The window title channel is provided by the desktop runners.
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    _updateWindowTitle();
    final theme = Theme.of(context);
    final sample = _sample;
    final error =
        _error ??
        (_daemonErrors.isEmpty ? null : _daemonErrors.values.join('\n'));
    return Scaffold(
      body: SafeArea(
        minimum: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.satellite_alt_outlined,
                  color: _accent,
                  size: 30,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _appTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                _Status(label: _status),
                const SizedBox(width: 12),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Station settings',
                  onPressed: !_ready || _busy || _savingSettings || _homing
                      ? null
                      : _settings,
                  icon: const Icon(Icons.settings_outlined),
                ),
              ],
            ),
            if (widget.remoteActions case final actions?) actions,
            const SizedBox(height: 7),
            if (error case final message?)
              Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: _ErrorStrip(
                  text: message,
                  dismiss: () => setState(() {
                    if (_error != null) {
                      _error = null;
                    } else {
                      _daemonErrors.clear();
                    }
                  }),
                ),
              ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final width = constraints.maxWidth;
                  final operations = _dashboard(sample);
                  if (width < 760) {
                    return ListView(
                      children: [
                        SizedBox(height: 250, child: _catalog()),
                        const SizedBox(height: 8),
                        operations,
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: width > 1100 ? 284 : 256,
                        child: _catalog(),
                      ),
                      const SizedBox(width: 10),
                      Expanded(child: SingleChildScrollView(child: operations)),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  String get _status => switch (_phase) {
    'loading' => 'Loading orbit',
    'waiting' => 'Waiting for rise',
    'acquiring' => 'Acquiring',
    'tracking' => 'Live tracking',
    'replaying' => 'Replay',
    'stopping' => 'Stopping',
    'stopped' => 'Stopped',
    'complete' => 'Pass complete',
    'error' => 'Check station',
    _ => _ready ? 'Ready' : 'Connecting',
  };

  List<Satellite> _heardFilter(List<Satellite> satellites) {
    if (!_heardOnly) return satellites;
    final feed = _amsat;
    if (feed == null) return const [];
    final now = _passClock.value;
    return satellites
        .where(
          (satellite) =>
              feed.heardWithin(satellite.id, satellite.name, now, _heardHours),
        )
        .toList();
  }

  Future<void> _editHeardFilter() async {
    final form = GlobalKey<FormState>();
    var hours = _heardHours;
    final choice = await showDialog<int>(
      context: context,
      builder: (context) {
        void apply() {
          if (form.currentState!.validate()) Navigator.pop(context, hours);
        }

        return AlertDialog(
          title: const Text('Last heard filter'),
          content: Form(
            key: form,
            child: TextFormField(
              autofocus: true,
              initialValue: '$_heardHours',
              decoration: const InputDecoration(
                labelText: 'Last heard in the last',
                suffixText: 'hours',
              ),
              keyboardType: TextInputType.number,
              validator: (value) {
                final number = int.tryParse(value?.trim() ?? '');
                if (number == null ||
                    number < 1 ||
                    number > AmsatStatusFeed.maxHeardHours) {
                  return 'Enter 1–${AmsatStatusFeed.maxHeardHours} hours.';
                }
                hours = number;
                return null;
              },
              onFieldSubmitted: (_) => apply(),
            ),
          ),
          actions: [
            if (_heardOnly)
              TextButton(
                onPressed: () => Navigator.pop(context, 0),
                child: const Text('Show all'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(onPressed: apply, child: const Text('Apply')),
          ],
        );
      },
    );
    if (choice == null || !mounted) return;
    _saveDisplayPreferences(
      heardOnly: choice > 0,
      heardHours: choice > 0 ? choice : null,
    );
  }

  String _emptyCatalogMessage(bool hadEntries) {
    if (_scanning) return 'Loading orbital elements…';
    if (_heardOnly && _group == 'noaa') {
      return 'AMSAT status does not cover NOAA satellites.';
    }
    if (_heardOnly && hadEntries) {
      final feed = _amsat;
      if (feed == null) return 'Checking AMSAT reports…';
      if (feed.lastHeard == null &&
          _heardHours > AmsatStatusFeed.reportWindow.inHours) {
        return feed.heardFailed
            ? 'AMSAT heard history unavailable.'
            : 'Checking AMSAT heard history…';
      }
      if (feed.heardFailed || (feed.lastHeard == null && feed.failed)) {
        return 'No matching cached AMSAT reports.';
      }
      return 'No satellites reported heard in the last $_heardHours h.';
    }
    return switch (_catalogTab) {
      _Catalog.saved => 'No saved satellites in this group.',
      _Catalog.visible => 'No satellites above the elevation limit.',
      _Catalog.upcoming => 'No upcoming passes in the next 24 hours.',
    };
  }

  Widget _catalog() {
    final unfiltered = switch (_catalogTab) {
      _Catalog.saved => _savedInGroup,
      _Catalog.visible => _visible,
      _Catalog.upcoming => _upcoming,
    };
    final list = _heardFilter(unfiltered);
    return _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(child: _Heading('Satellites')),
              Tooltip(
                message: 'Filter by the latest AMSAT Heard report',
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.filter_list, size: 17),
                  label: Text(
                    _heardOnly ? 'Heard · $_heardHours h' : 'Last heard',
                  ),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: _ready ? _editHeardFilter : null,
                ),
              ),
            ],
          ),
          if (_groups.length > 1) ...[
            const SizedBox(height: 5),
            DropdownButtonFormField<String>(
              initialValue: _group,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Satellite group',
                isDense: true,
              ),
              items: [
                for (final group in _groups)
                  DropdownMenuItem(value: group.id, child: Text(group.name)),
              ],
              onChanged: !_ready ? null : _changeGroup,
            ),
          ],
          const SizedBox(height: 6),
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<_Catalog>(
              showSelectedIcon: false,
              style: SegmentedButton.styleFrom(
                textStyle: const TextStyle(fontSize: 11.5),
                padding: const EdgeInsets.symmetric(horizontal: 5),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
              ),
              segments: const [
                ButtonSegment(value: _Catalog.saved, label: Text('Saved')),
                ButtonSegment(
                  value: _Catalog.visible,
                  label: Text('Visible now'),
                ),
                ButtonSegment(
                  value: _Catalog.upcoming,
                  label: Text('Upcoming AOS'),
                ),
              ],
              selected: {_catalogTab},
              onSelectionChanged: !_ready
                  ? null
                  : (selection) => _openCatalog(selection.single),
            ),
          ),
          if (_catalogTab != _Catalog.saved) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _catalogError ??
                        switch ((_catalogTab, _scanning)) {
                          (_Catalog.upcoming, true) =>
                            'Predicting acquisition times…',
                          (_Catalog.upcoming, false) =>
                            'Local time · ${_upcomingMinimum ?? _minimumElevation}° minimum'
                                '${_unavailable == 0 ? '' : '\n$_unavailable without current orbital elements'}',
                          (_, true) => 'Checking visibility…',
                          _ =>
                            _visibleAt == null
                                ? '$_minimumElevation° minimum'
                                : 'Updated ${_utcLabel(_visibleAt)}',
                        },
                    style: const TextStyle(color: _muted, fontSize: 11),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.refresh, size: 19),
                  visualDensity: VisualDensity.compact,
                  tooltip: _catalogTab == _Catalog.upcoming
                      ? 'Refresh upcoming passes'
                      : 'Refresh visible satellites',
                  onPressed: _scanning ? null : () => _openCatalog(_catalogTab),
                ),
              ],
            ),
          ] else
            const SizedBox(height: 5),
          if (_busy && _selectionChangedDuringPass && _selected != null)
            _satelliteTooltip(
              _selected!.name,
              Text(
                'Next selection · ${_selected!.name}',
                style: const TextStyle(color: _accent, fontSize: 11),
              ),
            ),
          if (_group != 'noaa')
            const Padding(
              padding: EdgeInsets.only(bottom: 3),
              child: Text(
                amsatAttribution,
                style: TextStyle(color: _muted, fontSize: 11),
              ),
            ),
          Expanded(
            child: list.isEmpty
                ? Center(
                    child: Text(
                      _emptyCatalogMessage(unfiltered.isNotEmpty),
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: _muted),
                    ),
                  )
                : ListView.separated(
                    itemCount: list.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final satellite = list[index];
                      final isSelected =
                          _selected?.id == satellite.id &&
                          (_catalogTab != _Catalog.upcoming ||
                              _selected?.aos == satellite.aos);
                      return ListTile(
                        dense: true,
                        isThreeLine: satellite.peakElevation != null,
                        visualDensity: VisualDensity.compact,
                        minVerticalPadding: 3,
                        selected: isSelected,
                        selectedTileColor: _accent.withValues(alpha: .08),
                        selectedColor: _accent,
                        title: _satelliteTooltip(
                          satellite.name,
                          Text(
                            satellite.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _catalogSubtitle(satellite),
                            if (_catalogTab == _Catalog.upcoming &&
                                satellite.id == 25544)
                              _issModes()
                            else if (_group != 'noaa' && !_isNoaa(satellite))
                              _amsatStatus(satellite, compact: true),
                          ],
                        ),
                        trailing: satellite.elevation == null
                            ? null
                            : Text(_degrees(satellite.elevation)),
                        onTap: () => _select(satellite),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _satelliteTooltip(String? name, Widget child, {String? fallback}) {
    final comment = _amsatComments.forName(name, fallback: fallback);
    return comment == null ? child : Tooltip(message: comment, child: child);
  }

  Widget _catalogSubtitle(Satellite satellite) {
    final aos = satellite.aos;
    final label = aos == null
        ? '${satellite.id} · ${_frequency(satellite.downlink)}'
        : 'AOS ${_localTimestamp(context, aos)}';
    final time = aos ?? satellite.los;
    if (time == null && !satellite.losBeyondWindow)
      return Text(label, maxLines: 1, overflow: TextOverflow.ellipsis);
    final times = Wrap(
      spacing: 8,
      runSpacing: 2,
      children: [
        Text(label),
        if (time == null)
          const Text('LOS beyond 24 h', style: TextStyle(color: _accent))
        else
          ValueListenableBuilder(
            valueListenable: _passClock,
            builder: (context, now, child) => Text(
              _passCountdown(time, now, isLos: aos == null),
              style: const TextStyle(
                color: _accent,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
      ],
    );
    final peak = satellite.peakElevation;
    final duration = satellite.durationSeconds;
    if (peak == null) return times;
    final isPartial =
        satellite.peakElevationIsLowerBound || satellite.losBeyondWindow;
    final prefix = isPartial ? '≥' : '';
    final peakText = _degrees(isPartial ? (peak * 10).floor() / 10 : peak);
    final durationText = aos == null || duration == null
        ? ''
        : ' · Duration $prefix${_durationLabel(isPartial ? duration.floor() : duration.round())}';
    final peakAt = isPartial ? null : DateTime.tryParse(satellite.peakAt ?? '');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        times,
        const SizedBox(height: 2),
        ValueListenableBuilder(
          valueListenable: _passClock,
          builder: (context, now, _) => Text.rich(
            TextSpan(
              style: const TextStyle(color: _muted),
              children: [
                TextSpan(
                  text:
                      'Max elevation $prefix$peakText'
                      '${peakAt == null ? '' : ' · ${_localTime(context, peakAt, includeSeconds: true)}'}',
                  style: TextStyle(
                    color: peakAt != null && now.isBefore(peakAt)
                        ? const Color(0xFF80D987)
                        : _muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                TextSpan(text: durationText),
              ],
            ),
          ),
        ),
      ],
    );
  }

  bool _isNoaa(Satellite satellite) =>
      RegExp(r'^NOAA\b', caseSensitive: false).hasMatch(satellite.name);

  Widget _issModes() {
    return ValueListenableBuilder<DateTime>(
      valueListenable: _passClock,
      builder: (context, now, _) {
        final feed = _amsat;
        final modes = feed?.issModes(now) ?? const [];
        final cached = feed?.failed == true && modes.isNotEmpty;
        final source = cached ? 'cached AMSAT' : 'AMSAT';
        final prefix = 'ISS modes ($source) · ';
        const style = TextStyle(color: _muted);
        if (modes.isEmpty) {
          final message = feed == null
              ? 'Checking for reports…'
              : feed.failed
              ? 'Status unavailable'
              : 'No reports in 24 h';
          return Text('$prefix$message', style: style);
        }
        final labels = modes.map(
          (mode) => '${mode.mode} ${mode.status.toLowerCase()}',
        );
        return Tooltip(
          message: [
            'Latest reports by service',
            for (final mode in modes)
              '${mode.mode} · ${mode.status} · '
                  '${_localTimestamp(context, mode.at.toIso8601String(), includeTimeZone: true)}',
          ].join('\n'),
          child: Text('$prefix${labels.join(' · ')}', style: style),
        );
      },
    );
  }

  Widget _amsatStatus(
    Satellite satellite, {
    bool compact = false,
    String? name,
  }) {
    return ValueListenableBuilder(
      valueListenable: _passClock,
      builder: (context, now, _) {
        final feed = _amsat;
        final reports =
            feed?.forSatellite(
              noradId: satellite.id,
              name: name ?? satellite.name,
              now: now,
            ) ??
            const [];
        final cached = feed?.failed == true && reports.isNotEmpty;
        final prefix = cached ? 'AMSAT (cached) · ' : 'AMSAT · ';
        final style = TextStyle(
          color: !cached && reports.any((report) => report.status == 'Heard')
              ? _accent
              : _muted,
        );
        if (reports.isEmpty) {
          final label = feed == null
              ? 'Checking for reports…'
              : feed.failed
              ? 'Status unavailable'
              : 'No report in 24 h';
          return Text('$prefix$label', style: style);
        }
        String detail(AmsatObservation report) =>
            '${report.displayName} · ${report.status} · '
            'reported ${_localTimestamp(context, report.at.toIso8601String(), includeTimeZone: true)}';
        if (compact) {
          final summary = reports.length == 1
              ? reports.single.status
              : '${reports.length} recent reports';
          return Tooltip(
            message: reports.map(detail).join('\n'),
            child: Text('$prefix$summary', style: style),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final report in reports)
              Text('$prefix${detail(report)}', style: style),
          ],
        );
      },
    );
  }

  Widget _passSummary() {
    const style = TextStyle(color: _muted);
    final satellite = _busy ? _runningSatellite : _selected;
    final forecast = _activePass ?? _preview?['pass'] as StationMessage?;
    if (satellite == null && forecast == null) {
      return const Text('Choose a satellite to begin.', style: style);
    }
    final unavailable =
        forecast == null && _preview?.containsKey('pass') == true;
    final aos = forecast == null
        ? satellite?.aos
        : forecast['aosAt'] as String?;
    final los = forecast == null
        ? satellite?.los
        : forecast['losAt'] as String?;
    final beyondWindow = forecast == null
        ? satellite?.losBeyondWindow == true
        : forecast['losBeyondWindow'] == true;
    final duration = aos != null && los != null
        ? DateTime.parse(los).difference(DateTime.parse(aos))
        : null;
    if (unavailable || (aos == null && los == null && !beyondWindow)) {
      return Text(
        unavailable
            ? 'No AOS or LOS predicted within 24 hours.'
            : _previewError != null
            ? 'AOS and LOS unavailable.'
            : 'Calculating AOS and LOS…',
        style: style,
      );
    }
    return ValueListenableBuilder<DateTime>(
      valueListenable: _passClock,
      builder: (context, now, child) {
        String label(String event, String? time, String fallback) {
          if (time == null) return '$event $fallback';
          return '$event ${_localTimestamp(context, time, includeSeconds: true, includeTimeZone: true)}';
        }

        final untilAos = !_replayPass && aos != null
            ? _timeRemaining(aos, now)
            : null;
        final untilLos = !_replayPass && los != null && untilAos == null
            ? _timeRemaining(los, now)
            : null;
        return Wrap(
          spacing: 18,
          runSpacing: 3,
          children: [
            Text(label('AOS', aos, 'already reached'), style: style),
            Text(
              label('LOS', los, beyondWindow ? 'beyond 24 h' : 'pending'),
              style: style,
            ),
            if (untilAos != null) Text('AOS in $untilAos', style: style),
            if (untilLos != null) Text('LOS in $untilLos', style: style),
            if (duration != null && duration > Duration.zero)
              Text(
                'Duration ${_durationLabel((duration.inMilliseconds / 1000).round())}',
                style: style,
              ),
          ],
        );
      },
    );
  }

  Widget _dashboard(StationMessage? sample) {
    final preview = sample == null ? _preview : null;
    final displayed = sample ?? preview;
    final displayedSatellite = _busy ? _runningSatellite : _selected;
    final operatingPreset = _busy ? null : _selectedOperatingPreset;
    final displayedName =
        _name ??
        operatingPreset?['name'] as String? ??
        displayedSatellite?.name;
    final receiveMode =
        displayed?['downlinkMode'] as String? ??
        operatingPreset?['downlinkMode'] as String? ??
        displayedSatellite?.downlinkMode;
    final transmitMode =
        displayed?['uplinkMode'] as String? ??
        operatingPreset?['uplinkMode'] as String? ??
        displayedSatellite?.uplinkMode;
    final previewAz = preview?['azimuthDeg'] as num?;
    final previewEl = preview?['elevationDeg'] as num?;
    final shift = preview?['rxDopplerHz'] as num?;
    final point = _trail.isNotEmpty
        ? _trail.last
        : previewAz != null && previewEl != null && previewEl >= 0
        ? SkyPoint(previewAz.toDouble(), previewEl.toDouble())
        : null;
    final mount = sample?['mount'] as Map<String, dynamic>?;
    final antenna = _antennaPosition;
    final previewTime = _catalogTab == _Catalog.visible ? _visibleAt : null;
    final markers = <SkyMarker>[];
    if (_catalogTab == _Catalog.visible) {
      for (final satellite in _heardFilter(_visible)) {
        final azimuth = satellite.azimuth;
        final elevation = satellite.elevation;
        if (azimuth == null || elevation == null) continue;
        final selected = satellite.id == _selected?.id;
        final displayedTarget = satellite.id == displayedSatellite?.id;
        final position =
            displayedTarget &&
                (_phase == 'tracking' || preview != null) &&
                point != null
            ? point
            : SkyPoint(azimuth.toDouble(), elevation.toDouble());
        markers.add(
          SkyMarker(
            name: satellite.name,
            point: position,
            label:
                '${satellite.name}\nAzimuth ${_degrees(position.azimuth)} · Elevation ${_degrees(position.elevation)}',
            comment: _amsatComments.forName(satellite.name),
            selected: selected,
            onSelect: () => _select(satellite),
          ),
        );
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _satelliteTooltip(
                displayedName,
                Text(
                  displayedName ?? 'Select a satellite',
                  style: Theme.of(
                    context,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
                fallback: displayedSatellite?.name,
              ),
              const SizedBox(height: 4),
              _passSummary(),
              if (displayedSatellite?.id == 25544) ...[
                const SizedBox(height: 2),
                _issModes(),
              ] else if (displayedSatellite case final Satellite satellite
                  when !_isNoaa(satellite)) ...[
                const SizedBox(height: 2),
                _amsatStatus(
                  satellite,
                  name: _busy ? _name : operatingPreset?['name'] as String?,
                ),
              ],
              if (_ready || _stationLocation != null) ...[
                const SizedBox(height: 2),
                Wrap(
                  spacing: 18,
                  runSpacing: 1,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (_stationLocation case final location?)
                      Text(
                        'Observer · $location',
                        style: const TextStyle(color: _muted),
                      ),
                    if (antenna != null)
                      Text(
                        'Antenna position · ${_degrees(antenna.azimuth)} az, ${_degrees(antenna.elevation)} el'
                        '${_antennaAtHome ? ' · Home' : ''}',
                        style: const TextStyle(color: _accent),
                      )
                    else if (_antennaError case final error?)
                      Tooltip(
                        message: error,
                        child: const Text(
                          'Antenna position unavailable',
                          style: TextStyle(color: _muted),
                        ),
                      )
                    else
                      const Text(
                        'Reading antenna position…',
                        style: TextStyle(color: _muted),
                      ),
                    if (widget.remoteActions == null)
                      TextButton(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          minimumSize: const Size(0, 28),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed:
                            _busy ||
                                _savingSettings ||
                                ((antenna == null || _antennaAtHome) &&
                                    !_homing)
                            ? null
                            : _returnHome,
                        child: Text(_homing ? 'Stop homing' : 'Return Home'),
                      ),
                  ],
                ),
              ],
              if (_cableWrap case final cable?) ...[
                const SizedBox(height: 2),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 10,
                  children: [
                    if (cable['cableOffsetDeg'] case final num offset)
                      Text(
                        'Cable rotation estimate · ${_degrees(offset.abs())} '
                        '${offset < 0 ? 'CCW' : 'CW'} from untwisted',
                        style: const TextStyle(color: _accent),
                      )
                    else
                      Text(
                        cable['message'] as String? ??
                            'Cable position unavailable.',
                        style: const TextStyle(color: _muted),
                      ),
                    if (cable['neutralAzimuthDeg'] case final num neutral
                        when cable['clockwiseDeg'] is num &&
                            cable['counterclockwiseDeg'] is num &&
                            cable['cableOffsetDeg'] == null)
                      TextButton(
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 28),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: _busy || _homing || antenna == null
                            ? null
                            : () => _confirmCableReference(neutral),
                        child: const Text('Confirm untwisted heading'),
                      ),
                  ],
                ),
              ],
              if (preview != null ||
                  _previewRequest != null ||
                  _previewError != null) ...[
                const SizedBox(height: 2),
                Text(switch ((preview, _previewError)) {
                  (_, final String error) =>
                    'Position preview unavailable. $error',
                  (final StationMessage _, _) =>
                    'Current position preview'
                        '${previewEl != null && previewEl < 0 ? ' · Below horizon' : ''}'
                        '${shift == null ? '' : ' · RX Doppler ${shift >= 0 ? '+' : ''}${shift.toStringAsFixed(0)} Hz'}',
                  _ => 'Calculating current position…',
                }, style: const TextStyle(color: _accent)),
              ],
              if (_notice != null) ...[
                const SizedBox(height: 2),
                Text(_notice!, style: const TextStyle(color: _accent)),
              ],
            ],
          ),
        ),
        const SizedBox(height: 7),
        LayoutBuilder(
          builder: (context, constraints) {
            final metrics = [
              _Metric('Azimuth', _degrees(displayed?['azimuthDeg'] as num?)),
              _Metric(
                'Elevation',
                _degrees(displayed?['elevationDeg'] as num?),
              ),
              _Metric(
                receiveMode == null
                    ? 'RX frequency'
                    : 'RX frequency · $receiveMode',
                _frequency(displayed?['rxHz'] as num?),
              ),
              _Metric(
                transmitMode == null
                    ? 'TX estimate'
                    : 'TX estimate · $transmitMode',
                _frequency(displayed?['txHz'] as num?),
              ),
            ];
            final count = constraints.maxWidth >= 595 ? 4 : 2;
            final width = (constraints.maxWidth - (count - 1) * 9) / count;
            return Wrap(
              spacing: 9,
              runSpacing: 6,
              children: [
                for (final metric in metrics)
                  SizedBox(width: width, child: metric),
              ],
            );
          },
        ),
        const SizedBox(height: 7),
        LayoutBuilder(
          builder: (context, constraints) {
            final chart = _Panel(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 6,
                    children: [
                      SegmentedButton<String>(
                        showSelectedIcon: false,
                        style: SegmentedButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          visualDensity: VisualDensity.compact,
                        ),
                        segments: const [
                          ButtonSegment(value: 'sky', label: Text('Sky plot')),
                          ButtonSegment(
                            value: 'world',
                            label: Text('World map'),
                          ),
                        ],
                        selected: {_plot},
                        onSelectionChanged: (selected) =>
                            _saveDisplayPreferences(plot: selected.single),
                      ),
                      if ((displayed?['at'] ?? previewTime)
                          case final String time)
                        Text(
                          _utcLabel(time),
                          style: const TextStyle(color: _muted, fontSize: 11),
                        ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  if (_plot == 'world')
                    WorldPlot(
                      name: displayedSatellite?.name ?? _name,
                      comment: _amsatComments.forName(
                        displayedName,
                        fallback: displayedSatellite?.name,
                      ),
                      latitude: displayed?['satelliteLatitudeDeg'] as num?,
                      longitude: displayed?['satelliteLongitudeDeg'] as num?,
                      observerLatitude: _observerPosition?.latitude,
                      observerLongitude: _observerPosition?.longitude,
                      heightKm: displayed?['satelliteHeightKm'] as num?,
                      track: displayed?['groundTrack'] as List? ?? const [],
                      sun: displayed?['sun'] as List?,
                      moon: displayed?['moon'] as List?,
                      layers: _mapLayers,
                      onLayerChanged: (layer) => _saveDisplayPreferences(
                        mapLayers: {
                          for (final active in _mapLayers)
                            if (active != layer) active,
                          if (!_mapLayers.contains(layer)) layer,
                        },
                      ),
                    )
                  else
                    SizedBox(
                      height: 245,
                      width: double.infinity,
                      child: SkyPlot(
                        trail: _trail,
                        target: point,
                        markers: markers,
                      ),
                    ),
                ],
              ),
            );
            final controls = _controls(mount, sample);
            if (constraints.maxWidth < 610) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [controls, const SizedBox(height: 7), chart],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: chart),
                const SizedBox(width: 9),
                SizedBox(width: 224, child: controls),
              ],
            );
          },
        ),
      ],
    );
  }

  Satellite? get _savedSelection =>
      _saved.where((satellite) => satellite.id == _selected?.id).firstOrNull;

  StationMessage? get _selectedOperatingPreset => _savedSelection?.alternatives
      .where((preset) => preset['id'] == _operatingPreset)
      .firstOrNull;

  Widget _controls(Map<String, dynamic>? mount, StationMessage? sample) {
    final cat = sample?['cat'] as num?;
    final catTx = sample?['catTx'] as num?;
    final paused = sample?['catPaused'] == true;
    final single = sample?['singleCatState'] as String?;
    final saved = _savedSelection;
    final presetDownlink = _selectedOperatingPreset?['downlinkHz'] as num?;
    final downlink = presetDownlink ?? _selected?.downlink;
    final uplink =
        _selectedOperatingPreset?['uplinkHz'] as num? ?? _selected?.uplink;
    final txVfo = _splitTransmitVfo;
    return _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _Heading('Pass controls'),
          const SizedBox(height: 6),
          if (saved != null && saved.alternatives.isNotEmpty)
            DropdownButtonFormField<String>(
              key: ValueKey((saved.id, _operatingPreset)),
              initialValue: _selectedOperatingPreset?['id'] as String? ?? '',
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Operating preset'),
              items: [
                DropdownMenuItem(
                  value: '',
                  child: _satelliteTooltip(saved.name, Text(saved.name)),
                ),
                for (final preset in saved.alternatives)
                  DropdownMenuItem(
                    value: preset['id'] as String,
                    child: _satelliteTooltip(
                      preset['name'] as String,
                      Text(preset['name'] as String),
                      fallback: saved.name,
                    ),
                  ),
              ],
              onChanged: !_ready || _busy
                  ? null
                  : (id) {
                      setState(
                        () =>
                            _operatingPreset = id?.isEmpty == true ? null : id,
                      );
                      _select(_selected);
                    },
            ),
          TextField(
            controller: _downlink,
            enabled: _ready && !_busy,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: 'Downlink (MHz)',
              hintText: downlink == null
                  ? 'Optional'
                  : (downlink / 1e6).toStringAsFixed(6),
            ),
          ),
          const SizedBox(height: 3),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            dense: true,
            visualDensity: VisualDensity.compact,
            title: const Text('Receive CAT'),
            subtitle: cat != null
                ? Text(_frequency(cat))
                : _useRadio && _phase == 'waiting'
                ? const Text('Waiting for AOS')
                : null,
            value: _useRadio,
            onChanged: !_ready || _busy
                ? null
                : (on) => setState(() => _useRadio = on),
          ),
          if (_useRadio && _singleCat) ...[
            const Text('Single VFO (FT-817ND)'),
            if (single case final String state) ...[
              Text(switch (state) {
                'prepared' => 'TX frequency confirmed. Use microphone PTT.',
                'transmitting' =>
                  'Transmitting · RX resumes when PTT is released',
                'earlyPtt' => 'Release PTT. Prepare TX before transmitting.',
                _ => 'Prepare the uplink before pressing microphone PTT.',
              }),
              if (state == 'receive' || state == 'prepared')
                OutlinedButton(
                  onPressed: () => widget.connection.send({
                    'command': 'singleCatTx',
                    'armed': state == 'receive',
                  }),
                  child: Text(
                    state == 'receive' ? 'Prepare TX' : 'Return to RX',
                  ),
                ),
            ],
          ],
          if (_useRadio && !_singleCat)
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              dense: true,
              visualDensity: VisualDensity.compact,
              title: const Text('Split CAT'),
              subtitle: Text(
                paused
                    ? 'Paused while transmitting'
                    : catTx != null
                    ? 'TX ${_frequency(catTx)}'
                    : uplink == null
                    ? 'Saved uplink required'
                    : txVfo == null
                    ? 'Select a paired receive VFO'
                    : 'RX ${_vfoLabel(_vfo)} · TX ${_vfoLabel(txVfo)}',
              ),
              value: _splitCat,
              onChanged: !_ready || _busy
                  ? null
                  : (on) => setState(() => _catMode = on ? 'split' : 'receive'),
            ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            dense: true,
            visualDensity: VisualDensity.compact,
            title: const Text('Rotator'),
            subtitle: mount == null
                ? null
                : Text(
                    'Target ${_degrees(mount['azimuthDeg'] as num?)} / ${_degrees(mount['elevationDeg'] as num?)}',
                  ),
            value: _useRotator && _rotatorCanMove,
            onChanged: !_ready || _busy || !_rotatorCanMove
                ? null
                : (on) {
                    setState(() {
                      _useRotator = on;
                      _preview = null;
                      _previewError = null;
                    });
                    _loadPreview(_selected);
                    if (_catalogTab != _Catalog.saved)
                      _openCatalog(_catalogTab);
                  },
          ),
          const SizedBox(height: 4),
          FilledButton.icon(
            icon: Icon(_busy ? Icons.stop_rounded : Icons.play_arrow_rounded),
            onPressed: _busy
                ? (_phase == 'stopping' ? null : _stop)
                : !_ready || _savingSettings || _homing || _selected == null
                ? null
                : () => _start(),
            label: Text(_busy ? 'Stop pass' : 'Track live'),
          ),
          const SizedBox(height: 3),
          OutlinedButton.icon(
            onPressed: !_ready || _busy || _savingSettings || _homing
                ? null
                : () => _start(demo: true),
            icon: const Icon(Icons.replay, size: 19),
            label: const Text('Demo replay'),
          ),
        ],
      ),
    );
  }
}

String _degrees(num? value) =>
    value == null ? '—' : '${value.toStringAsFixed(1)}°';
String _frequency(num? value) =>
    value == null ? '—' : '${(value / 1e6).toStringAsFixed(6)} MHz';
String _coordinate(num value, String positive, String negative) =>
    '${value.abs().toStringAsFixed(4)}° ${value < 0 ? negative : positive}';

String _utcLabel(String? value, {bool includeDate = false}) {
  final time = DateTime.tryParse(value ?? '')?.toUtc();
  if (time == null) return '—';
  return '${time.toIso8601String().substring(includeDate ? 0 : 11, 19).replaceAll('T', ' ')} UTC';
}

String _localTimestamp(
  BuildContext context,
  String value, {
  bool includeSeconds = false,
  bool includeTimeZone = false,
}) {
  final time = DateTime.parse(value).toLocal();
  final date = MaterialLocalizations.of(context).formatShortDate(time);
  final clock = _localTime(context, time, includeSeconds: includeSeconds);
  if (!includeTimeZone) return '$date $clock';

  final name = time.timeZoneName.trim();
  final words = name.replaceFirst(RegExp(r'^US '), '').split(RegExp(r'\s+'));
  final zone = words.length == 1 ? name : words.map((word) => word[0]).join();
  return '$date $clock $zone';
}

String _localTime(
  BuildContext context,
  DateTime instant, {
  bool includeSeconds = false,
}) {
  final time = instant.toLocal();
  final localizations = MaterialLocalizations.of(context);
  final hour = localizations.formatTimeOfDay(
    TimeOfDay.fromDateTime(time),
    alwaysUse24HourFormat: true,
  );
  return '$hour${includeSeconds ? ':${time.second.toString().padLeft(2, '0')}' : ''}';
}

String _passCountdown(String time, DateTime now, {required bool isLos}) {
  final remaining = _timeRemaining(time, now);
  if (remaining == null) return isLos ? 'LOS reached' : 'AOS reached';
  return '${isLos ? 'LOS ' : ''}in $remaining';
}

String? _timeRemaining(String time, DateTime now) {
  final remaining = DateTime.parse(time).difference(now).inMilliseconds;
  return remaining <= 0 ? null : _durationLabel((remaining + 999) ~/ 1000);
}

String _durationLabel(int seconds) {
  final hours = seconds ~/ 3600;
  final minutes = (seconds ~/ 60) % 60;
  return [
    if (hours > 0) '${hours}h',
    if (hours > 0 || minutes > 0) '${minutes}m',
    '${seconds % 60}s',
  ].join(' ');
}

class _Panel extends StatelessWidget {
  const _Panel({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    color: _surface,
    clipBehavior: Clip.antiAlias,
    shape: RoundedRectangleBorder(
      side: const BorderSide(color: _line),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      child: child,
    ),
  );
}

class _Heading extends StatelessWidget {
  const _Heading(this.title);
  final String title;

  @override
  Widget build(BuildContext context) => Text(
    title,
    style: Theme.of(
      context,
    ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
  );
}

class _Status extends StatelessWidget {
  const _Status({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
    decoration: BoxDecoration(
      border: Border.all(color: _line),
      borderRadius: BorderRadius.circular(18),
    ),
    child: Text(
      label,
      style: const TextStyle(
        color: _accent,
        fontWeight: FontWeight.w600,
        fontSize: 12,
      ),
    ),
  );
}

class _Metric extends StatelessWidget {
  const _Metric(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => _Panel(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(color: _muted, fontSize: 12)),
        const SizedBox(height: 3),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            style: const TextStyle(
              fontSize: 19,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    ),
  );
}

class _ErrorStrip extends StatelessWidget {
  const _ErrorStrip({required this.text, required this.dismiss});
  final String text;
  final VoidCallback dismiss;

  @override
  Widget build(BuildContext context) => Material(
    color: const Color(0xFF45292E),
    borderRadius: BorderRadius.circular(9),
    child: Padding(
      padding: const EdgeInsets.only(left: 12),
      child: Row(
        children: [
          const Icon(Icons.error_outline, color: Color(0xFFFFB8B5)),
          const SizedBox(width: 9),
          Expanded(
            child: Text(text, maxLines: 3, overflow: TextOverflow.ellipsis),
          ),
          IconButton(
            tooltip: 'Dismiss',
            onPressed: dismiss,
            icon: const Icon(Icons.close_rounded),
          ),
        ],
      ),
    ),
  );
}
