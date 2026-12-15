import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show AppExitResponse, FontFeature;

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, mapEquals, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import 'amsat_status.dart';
import 'bridge.dart';
import 'catalog_sync_panel.dart';
import 'field_hardware_panel.dart';
import 'field_transponder_dialog.dart';
import 'keplerian_sources.dart';
import 'local_station_connection.dart';
import 'operator_reports.dart';
import 'pass_announcements.dart';
import 'pass_path_dialog.dart';
import 'satellite_tooltip.dart';
import 'sky_plot.dart';
import 'software_updates.dart';
import 'station_settings.dart';
import 'station_dde.dart';
import 'station_theme.dart';
import 'world_plot.dart';

const _background = stationBackground;
const _surface = stationSurface;
const _accent = stationAccent;
const _muted = stationMuted;
const _warning = Color(0xFFFFD766);
const _hardwareError = Color(0xFFFF8A88);
const _aosColor = Color(0xFF8BE3A2);
const _losColor = _warning;
const stationAppName = 'Satellite Station';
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

const stationBackgroundChannel = MethodChannel('satellite_station/background');

class StationApp extends StatelessWidget {
  const StationApp({
    super.key,
    required this.connection,
    this.remoteActions,
    this.androidBackground = false,
  });

  final StationConnection connection;
  final Widget? remoteActions;
  final bool androidBackground;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: stationAppName,
    debugShowCheckedModeBanner: false,
    theme: stationTheme(),
    highContrastTheme: stationTheme(highContrast: true),
    home: StationScreen(
      connection: connection,
      remoteActions: remoteActions,
      androidBackground: androidBackground,
    ),
  );
}

enum _Catalog { saved, visible, upcoming }

enum _MobileTab { pass, satellites, map, station }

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
    this.satnogsId,
    this.uplinkToneHz,
    this.linearTuning,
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
    json['satnogsId'] as String?,
    json['uplinkToneHz'] as num?,
    json['linearTuning'] as StationMessage?,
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
  final String? satnogsId;
  final num? uplinkToneHz;
  final StationMessage? linearTuning;
}

class StationScreen extends StatefulWidget {
  const StationScreen({
    super.key,
    required this.connection,
    this.remoteActions,
    this.androidBackground = false,
  });

  final StationConnection connection;
  final Widget? remoteActions;
  final bool androidBackground;

  @override
  State<StationScreen> createState() => _StationScreenState();
}

class _StationScreenState extends State<StationScreen> {
  LocalStationConnection? get _field => switch (widget.connection) {
    final LocalStationConnection connection => connection,
    _ => null,
  };
  _MobileTab _mobileTab = _MobileTab.pass;
  bool _narrowCatalogOpen = false;
  bool _settingsDialogOpen = false;
  late final StreamSubscription<StationMessage> _subscription;
  late final AppLifecycleListener _lifecycle;
  bool _backgroundRequested = false;
  bool _trackingInBackground = false;
  final _downlink = TextEditingController();
  final _passClock = ValueNotifier(DateTime.now());
  Timer? _passTimer;
  Timer? _previewDeadline;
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
  int? _addingSatelliteId;
  String? _notice;
  String? _rotatorNotice;
  String? _name;
  StationMessage? _activePass;
  bool _replayPass = false;
  String? _celestialBody;
  List<int> _satellitePriority = const [];
  bool _priorityRunning = false;
  bool _priorityOwnsPass = false;
  int? _priorityRequest;
  DateTime? _priorityRefreshAt;
  DateTime? _lastPriorityHandoff;
  List<StationMessage> _priorityPasses = const [];
  bool _ddeEnabled = false;
  bool _trimRequested = false;
  String? _livePresetId;
  ({int id, String? preset, int hz})? _calibrationToSave;
  String? _visibleAt;
  String? _stationLocation;
  ({num latitude, num longitude})? _observerPosition;
  StationMessage _stationSettings = const {};
  StationMessage? _phoneObserver;
  final _daemonStatus = <String, String>{};
  final _daemonErrors = <String, ({String message, String? logPath})>{};
  bool _savingSettings = false;
  String _plot = 'sky';
  Set<MapLayer> _mapLayers = {MapLayer.footprint};
  Basemap _basemap = Basemap.openStreetMap;
  MapView _mapView = const MapView();
  bool _heardOnly = false;
  int _heardHours = 24;
  bool _homing = false;
  AmsatStatusFeed? _amsat;
  AmsatCatalogComments _amsatComments = const AmsatCatalogComments();
  ({num azimuth, num elevation})? _antennaPosition;
  ({String model, int? id})? _rotatorIdentity;
  bool _antennaAtHome = false;
  bool _offeredSavedCable = false;
  String? _antennaError;
  StationMessage? _cableWrap;
  int _rotatorRequest = 0;
  int _rigctldRequest = 0;
  bool? _rigctldConnected;
  StationMessage? _radioStatus;
  String? _radioError;
  String? _windowTitle;
  PackageInfo? _packageInfo;
  num? _upcomingMinimum;
  int _unavailable = 0;
  String _phase = 'idle';
  bool get _remoteOffline =>
      _phase == 'reconnecting' || _phase == 'disconnected';
  List<String> _keplerianSources = ['amsat'];
  List<StationMessage> _customKeplerianSources = [];
  Object get _source => _keplerianSources.length == 1
      ? _keplerianSources.single
      : _keplerianSources;
  String _radio = '127.0.0.1:4532';
  String _rotator = '127.0.0.1:4533';
  String _vfo = 'VFOA';
  double _minimumElevation = 5;
  bool _ready = false;
  bool _viewOnlyBrowseReady = false;
  bool get _canBrowse => _ready || _viewOnlyBrowseReady;
  bool _stationControlAllowed = true;
  bool _stationControlManaged = false;
  bool _canRestartHamlib = false;
  bool _busy = false;
  bool _scanning = false;
  bool _catalogPending = false;
  _Catalog? _requestedCatalog;
  bool _showVisibleInUpcoming = false;
  DateTime? _includedVisibilityRefreshAt;
  int _catalogRequest = 0;
  DateTime? _catalogRefreshAt;
  _Catalog _catalogTab = _Catalog.saved;
  final _kepsTimes = <String, ({String? downloadedAt, String? refreshAt})>{};
  final _kepsRetries = <String, String>{};
  int _kepsRequest = 0;
  String? _kepsRefreshProvider;
  String? _kepsError;
  String get _kepsProvider {
    final names = keplerianSourceNames(_customKeplerianSources);
    if (_field != null) {
      return {
        if (_group == 'noaa') 'CelesTrak',
        for (final source in _keplerianSources) names[source] ?? source,
      }.join(' + ');
    }
    if (_group == 'noaa' && _source == 'amsat') return 'SatNOGS';
    return [
      if (_group == 'noaa') 'SatNOGS',
      for (final source in _keplerianSources) names[source] ?? source,
    ].join(' + ');
  }

  bool _useRadio = false;
  bool _fieldVoice = false;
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
    unawaited(_loadPackageInfo());
    _passTimer = Timer.periodic(const Duration(seconds: 1), _catalogTick);
    _subscription = widget.connection.events.listen(_receive);
    _field?.hardware.addListener(_fieldChanged);
    if (widget.remoteActions == null) {
      _windowChannel.setMethodCallHandler((call) async {
        if (call.method != 'openSettings') throw MissingPluginException();
        _openSettingsFromShortcut();
      });
    }
    _lifecycle = AppLifecycleListener(
      onPause: () {
        if (_field != null && _busy && !_trackingInBackground) _stop();
      },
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

  Future<void> _loadPackageInfo() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (mounted && info.version.isNotEmpty)
        setState(() => _packageInfo = info);
    } on Exception {
      // Station controls can still run when native package metadata is unavailable.
    }
  }

  @override
  void dispose() {
    if (_backgroundRequested) unawaited(_setBackgroundTracking(false));
    _field?.hardware.removeListener(_fieldChanged);
    if (widget.remoteActions == null) {
      _windowChannel.setMethodCallHandler(null);
    }
    _lifecycle.dispose();
    unawaited(_subscription.cancel());
    unawaited(widget.connection.close().catchError((Object _) {}));
    _passTimer?.cancel();
    _previewDeadline?.cancel();
    _passClock.dispose();
    _downlink.dispose();
    super.dispose();
  }

  void _fieldChanged() {
    if (!mounted) return;
    setState(() {
      if (!_busy && _field?.hardware.canPoint == false) _useRotator = false;
      if (!_busy && _field?.hardware.radioConnected == false) _useRadio = false;
    });
  }

  void _syncBackgroundTracking() {
    if (!widget.androidBackground) return;
    final active = (_busy && !_replayPass) || _priorityRunning;
    if (active != _backgroundRequested) {
      _backgroundRequested = active;
      unawaited(_setBackgroundTracking(active));
    }
  }

  Future<void> _setBackgroundTracking(bool active) async {
    if (!active) _trackingInBackground = false;
    try {
      await stationBackgroundChannel.invokeMethod<void>('tracking', active);
      if (mounted && _backgroundRequested == active) {
        _trackingInBackground = active;
      }
    } on Exception {
      if (mounted && active && _backgroundRequested) {
        setState(() => _notice = 'Background tracking is unavailable.');
      }
    }
  }

  void _receive(StationMessage event) {
    if (!mounted) return;
    if (_priorityRequest != null &&
        event['requestId'] == _priorityRequest &&
        (event['type'] == 'operatorReport' ||
            (event['type'] == 'error' &&
                event['operation'] == 'operatorReport'))) {
      setState(() {
        _priorityRequest = null;
        _priorityRefreshAt = DateTime.now().add(const Duration(minutes: 5));
        if (event['type'] == 'operatorReport') {
          _priorityPasses = (event['rows'] as List).cast<StationMessage>();
        } else if (_priorityRunning) {
          _notice = 'Priority schedule unavailable. ${event['message']}';
        }
      });
      return;
    }
    if (event['type'] == 'passBoundary') {
      final name = _name;
      if (_busy && !_replayPass && _phase != 'stopping' && name != null) {
        final announcement = switch (event['boundary']) {
          'aos' => '$name. Acquisition of signal.',
          'los' => '$name. Loss of signal.',
          _ => null,
        };
        if (announcement != null) unawaited(announcePass(announcement));
      }
      return;
    }
    StationMessage? homeRecovery;
    StationMessage? savedCable;
    var refreshPreview = false;
    var refreshRotator = false;
    var refreshRadio = false;
    var readKepsStatus = false;
    var refreshCatalog = false;
    var startAmsat = false;
    setState(() {
      switch (event['type']) {
        case 'stationControl':
          _stationControlManaged = true;
          _stationControlAllowed = event['allowed'] == true;
          if (!_stationControlAllowed) {
            _priorityRunning = false;
            _ready = false;
            _addingSatelliteId = null;
            _busy = false;
            _homing = false;
            _savingSettings = false;
            if (!_viewOnlyBrowseReady) {
              _scanning = false;
              _catalogPending = false;
            }
          }
        case 'ready':
          if (_remoteOffline) {
            _phase = 'idle';
            _error = null;
          }
          _canRestartHamlib = event['canRestartHamlib'] == true;
          startAmsat = !_ready && _stationControlAllowed;
          _ready = _stationControlAllowed;
          _viewOnlyBrowseReady =
              widget.remoteActions != null && event['viewOnlyBrowsing'] == true;
          _saved = _satellites(event);
          _cableWrap = event['cableWrap'] as StationMessage?;
          _setStationLocation(event['location']);
          _phoneObserver = event['observer'] as StationMessage?;
          if (event['settings'] case final StationMessage settings
              when widget.remoteActions == null || _field != null) {
            _applyStationSettings(settings, initial: true);
          } else if (event['orbitPreferences']
              case final StationMessage preferences
              when widget.remoteActions != null) {
            _applyKeplerianPreferences(preferences);
          }
          _updateGroups(event);
          final saved = _savedInGroup;
          _selected ??= saved.firstOrNull;
          refreshPreview = _canBrowse && _selected != null;
          refreshRotator = _ready;
          refreshRadio = _ready;
          readKepsStatus = _canBrowse;
          refreshCatalog = _canBrowse && _catalogTab != _Catalog.saved;
        case 'savedSatellites':
          final selectedId = _selected?.id;
          final previouslySaved = _saved.any((item) => item.id == selectedId);
          _saved = _satellites(event);
          _updateGroups(event);
          if (!_busy &&
              selectedId != null &&
              (event['catalogChanged'] == true ||
                  event['updatedId'] == selectedId)) {
            final replacement = _savedSelection;
            if (_selected?.aos == null) {
              _selected =
                  replacement ??
                  (previouslySaved ? _saved.firstOrNull : _selected);
            }
            if (_selectedOperatingPreset == null) _operatingPreset = null;
            _preview = null;
            _previewError = null;
            refreshPreview = _canBrowse;
          }
        case 'stationSettings':
          _savingSettings = false;
          final previousObserver =
              _stationSettings['observer'] as StationMessage?;
          _setStationLocation(event['location']);
          _cableWrap = event['cableWrap'] as StationMessage?;
          final previousRotator = _rotator;
          final previousRadio = _radio;
          final previousProvider = _kepsProvider;
          _applyStationSettings(event['settings'] as StationMessage);
          if (!mapEquals(
            previousObserver,
            _stationSettings['observer'] as StationMessage?,
          )) {
            _resetObserverPredictions();
          }
          readKepsStatus = true;
          if (previousProvider == _kepsProvider &&
              _customKeplerianSources.isNotEmpty) {
            _kepsTimes.remove(_kepsProvider);
          }
          _preview = null;
          _previewError = null;
          refreshPreview = _selected != null;
          refreshRotator =
              previousRotator != _rotator || event['rotatorChanged'] == true;
          refreshRadio = previousRadio != _radio;
          if (refreshRadio) {
            _rigctldConnected = null;
            _radioStatus = null;
            _radioError = null;
          }
          if (refreshRotator) {
            _antennaPosition = null;
            _rotatorIdentity = null;
            _antennaAtHome = false;
            _antennaError = null;
            _rotatorNotice = null;
          }
        case 'stationObserver':
          _savingSettings = false;
          final observer = event['observer'] as StationMessage?;
          if (!mapEquals(_phoneObserver, observer)) {
            _phoneObserver = observer;
            _setStationLocation(event['location']);
            _resetObserverPredictions();
            refreshPreview = _canBrowse && _selected != null;
            refreshCatalog = _canBrowse && _catalogTab != _Catalog.saved;
          }
        case 'rigctldStatus':
          if (event['requestId'] == _rigctldRequest) {
            _rigctldConnected = event['connected'] == true;
            if (_rigctldConnected == false) {
              _radioStatus = null;
              _radioError = null;
            }
          }
        case 'radioStatus':
          if (event['requestId'] == _rigctldRequest) {
            _radioStatus = event['status'] as StationMessage?;
            _radioError = event['message'] as String?;
          }
        case 'hamlibStartup':
          final daemon = event['daemon'] as String;
          switch (event['status']) {
            case 'started':
              _daemonStatus[daemon] = 'Started on ${event['address']}';
              _daemonErrors.remove(daemon);
            case 'restarted':
              _daemonStatus[daemon] = 'Restarted on ${event['address']}';
              _daemonErrors.remove(daemon);
            case 'existing':
              _daemonStatus[daemon] =
                  'Port already in use at ${event['address']}';
              _daemonErrors.remove(daemon);
            default:
              final error = event['message'] as String? ?? 'Startup failed';
              _daemonStatus[daemon] = error;
              _daemonErrors[daemon] = (
                message: error,
                logPath: event['logPath'] as String?,
              );
          }
        case 'amsatStatus':
          _amsat = AmsatStatusFeed.fromJson(event);
        case 'orbitStatus':
          if (event['provider'] case final String provider) {
            final downloadedAt = event['downloadedAt'] as String?;
            final current = _kepsTimes[provider];
            if (current == null ||
                (downloadedAt != null &&
                    (current.downloadedAt == null ||
                        downloadedAt.compareTo(current.downloadedAt!) >= 0))) {
              _kepsTimes[provider] = (
                downloadedAt: downloadedAt,
                refreshAt: event['refreshAt'] as String?,
              );
              if (downloadedAt != null) {
                _kepsRetries.remove(provider);
                if (provider == _kepsProvider) _kepsError = null;
              }
            }
          }
        case 'kepsRefresh':
          if (event['requestId'] != _kepsRequest) break;
          final provider = _kepsRefreshProvider;
          _kepsRefreshProvider = null;
          final message = event['message'] as String?;
          if (provider != null) {
            if (message == null) {
              _kepsRetries.remove(provider);
            } else {
              _scheduleKepsRetry(provider, event['retryAt'] as String?);
            }
          }
          if (provider != _kepsProvider) break;
          _kepsError = message;
          if (_kepsError == null) {
            refreshPreview = !_busy && _selected != null;
            refreshCatalog = _catalogTab != _Catalog.saved;
          }
        case 'amsatComments':
          _amsatComments = AmsatCatalogComments.fromJson(
            event['comments'] as List,
          );
        case 'cableWrap':
          _cableWrap = event['cableWrap'] as StationMessage?;
        case 'rotatorHoming':
          _homing = true;
          _rotatorNotice = null;
          _phase = 'homing';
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
            _rotatorIdentity = switch (event['model']) {
              final String model => (
                model: model,
                id: event['modelId'] as int?,
              ),
              _ => null,
            };
            if (!_offeredSavedCable &&
                widget.remoteActions == null &&
                event['savedCable'] is StationMessage) {
              _offeredSavedCable = true;
              savedCable = event['savedCable'] as StationMessage;
            }
          } else {
            _antennaPosition = null;
            _rotatorIdentity = null;
            _antennaError = event['message'] as String?;
          }
        case 'visible':
          if (!_matchesCatalog(event, _Catalog.visible)) break;
          _visible = _satellites(event);
          _visibleAt = event['at'] as String?;
          _catalogFinished(
            _Catalog.visible,
            DateTime.now().add(const Duration(seconds: 2)),
          );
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
            _Catalog.upcoming,
            nextRise != null && nextRise.isBefore(nextUpdate)
                ? nextRise
                : nextUpdate,
          );
        case 'phase':
          _phase = event['phase'] as String;
          _name = (event['name'] as String?) ?? _name;
          if (event['pass'] case final StationMessage pass) _activePass = pass;
        case 'priorityHandoff':
          if (_busy && event['approved'] == true) _phase = 'stopping';
        case 'sample':
          _previewDeadline?.cancel();
          _preview = null;
          _previewRequest = null;
          _previewError = null;
          _sample = event;
          if (_runningSatellite case final satellite? when _trimRequested) {
            if (event['uplinkCalibrationHz'] case final num trim) {
              _calibrationToSave = (
                id: satellite.id,
                preset: _livePresetId,
                hz: trim.round(),
              );
            }
          }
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
            _previewDeadline?.cancel();
            _previewError = null;
            _preview = event;
          }
        case 'previewError':
          if (_previewRequest != null &&
              event['requestId'] == _previewRequest) {
            _previewDeadline?.cancel();
            _preview = null;
            _previewRequest = null;
            _previewError = event['message'] as String?;
          }
        case 'notice':
          if (event['device'] == 'rotator') {
            _rotatorNotice = event['message'] as String?;
          } else {
            _notice = event['message'] as String?;
          }
        case 'done':
          _busy = false;
          _priorityOwnsPass = false;
          _celestialBody = null;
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
          if (!_replayPass) {
            _activePass = null;
            _sample = null;
            _trail = const [];
            refreshPreview = _selected != null;
          }
          _phase = _error != null
              ? 'error'
              : event['stopped'] == true
              ? 'stopped'
              : 'complete';
        case 'remoteConnectionLost':
        case 'error':
          final remoteLoss = event['type'] == 'remoteConnectionLost';
          final operation = remoteLoss ? 'startup' : event['operation'];
          if (operation == 'preview') {
            if (_previewRequest != null &&
                event['requestId'] == _previewRequest) {
              _previewDeadline?.cancel();
              _preview = null;
              _previewRequest = null;
              _previewError = event['message'] as String?;
            }
            break;
          }
          if (operation == 'orbitStatus') break;
          if (operation == 'operatorReport') break;
          if (operation == 'refreshKeps') {
            if (_kepsRefreshProvider case final String provider
                when event['requestId'] == _kepsRequest) {
              _scheduleKepsRetry(provider, event['retryAt'] as String?);
              if (provider == _kepsProvider) {
                _kepsError = event['message'] as String?;
              }
              _kepsRefreshProvider = null;
            }
            break;
          }
          if (operation == 'saveStationSettings' ||
              operation == 'saveObserver') {
            _savingSettings = false;
          }
          if (operation == 'addSatellite' || operation == 'startup') {
            _addingSatelliteId = null;
          }
          if (operation == 'rotatorHome' || operation == 'startup')
            _homing = false;
          if (operation == 'visible' || operation == 'upcoming') {
            final tab = operation == 'visible'
                ? _Catalog.visible
                : _Catalog.upcoming;
            if (!_matchesCatalog(event, tab)) break;
            final requested = _scanning && tab == _catalogTab;
            _catalogFinished(
              tab,
              DateTime.now().add(const Duration(seconds: 30)),
            );
            if (requested) _catalogError = event['message'] as String?;
            break;
          }
          _error = event['message'] as String?;
          if (operation == 'live' || operation == 'replay') {
            _busy = false;
            _priorityRunning = false;
          }
          if (operation == 'startup') {
            _ready = false;
            _viewOnlyBrowseReady = false;
            _savingSettings = false;
            _busy = false;
            _scanning = false;
            _catalogPending = false;
            _kepsRefreshProvider = null;
            _previewDeadline?.cancel();
            _previewRequest = null;
            _antennaPosition = null;
            _antennaError = remoteLoss
                ? 'The station connection is unavailable.'
                : 'The tracking engine is unavailable.';
            _rigctldConnected = false;
            _amsat = AmsatStatusFeed(
              observations: _amsat?.observations ?? const [],
              failed: true,
              lastHeard: _amsat?.lastHeard,
              heardFailed: true,
            );
            _phase = remoteLoss
                ? event['retrying'] == true
                      ? 'reconnecting'
                      : 'disconnected'
                : 'error';
            if (remoteLoss) {
              if (_stationControlManaged) _stationControlAllowed = false;
              _priorityRunning = false;
              _sample = null;
              _activePass = null;
              _replayPass = false;
              _preview = null;
              _previewError = null;
              _trail = const [];
              _name = null;
            }
          }
      }
    });
    _syncBackgroundTracking();
    if (event['type'] == 'savedSatellites' &&
        _addingSatelliteId != null &&
        event['addedId'] == _addingSatelliteId) {
      _satelliteAdded(event['addedPresetId'] as String?);
    }
    if (_ddeEnabled &&
        const {
          'phase',
          'sample',
          'preview',
          'done',
          'error',
        }.contains(event['type'])) {
      unawaited(_updateDde());
    }
    if (readKepsStatus) _requestKepsStatus();
    if (refreshPreview) _loadPreview(_selected);
    if (refreshRotator && _field == null) _monitorRotator();
    if (refreshRadio && _field == null) {
      widget.connection.send({
        'command': 'monitorRigctld',
        'requestId': ++_rigctldRequest,
        'rig': _radio,
      });
    }
    if (homeRecovery case final recovery?)
      unawaited(_confirmHomeRecovery(recovery));
    if (savedCable case final checkpoint?) {
      unawaited(_confirmSavedCable(checkpoint));
    }
    if (refreshCatalog ||
        (event['type'] == 'stationSettings' && _catalogTab != _Catalog.saved)) {
      _openCatalog(_catalogTab);
    } else if (_includeVisible &&
        _catalogRefreshAt != null &&
        _includedVisibilityRefreshAt == null &&
        !_catalogPending) {
      _requestCatalog(_Catalog.visible);
    }
    if (startAmsat) widget.connection.send({'command': 'monitorAmsatStatus'});
  }

  void _updateGroups(StationMessage event) {
    if (event['groups'] case final List<dynamic> groups
        when groups.isNotEmpty) {
      _groups = [
        for (final group in groups.cast<StationMessage>())
          SatelliteGroup(
            group['id'] as String,
            group['name'] as String,
            (group['savedIds'] as List).cast<int>().toSet(),
          ),
      ];
    }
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

  void _resetObserverPredictions() {
    _visible = const [];
    _upcoming = const [];
    _visibleAt = null;
    _upcomingMinimum = null;
    _unavailable = 0;
    _preview = null;
    _previewError = null;
    _sample = null;
    _trail = const [];
    _activePass = null;
    _name = null;
    if (_selected case final satellite?) {
      _selected = Satellite.fromJson({
        'noradId': satellite.id,
        'name': satellite.name,
        'downlinkHz': satellite.downlink,
        'uplinkHz': satellite.uplink,
        'downlinkMode': satellite.downlinkMode,
        'uplinkMode': satellite.uplinkMode,
        'alternatives': satellite.alternatives,
      });
    }
  }

  void _monitorRotator() {
    widget.connection.send({
      'command': 'monitorRotator',
      'requestId': ++_rotatorRequest,
      'rotator': _rotator,
      'includeModel': true,
    });
  }

  bool get _rotatorCanMove =>
      _field?.hardware.canPoint ??
      (_cableWrap == null || _cableWrap?['cableOffsetDeg'] is num);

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
          'Has the antenna stayed in this position since $stationAppName last closed?',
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
    if (!_ready) return;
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
      _rotatorNotice = null;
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
      (tab == _catalogTab || (tab == _Catalog.visible && _includeVisible)) &&
      (event['group'] ?? _group) == _group &&
      (event['requestId'] == null && tab == _catalogTab ||
          (event['requestId'] == _catalogRequest && tab == _requestedCatalog));

  bool get _includeVisible =>
      _catalogTab == _Catalog.upcoming && _showVisibleInUpcoming;

  void _catalogFinished(_Catalog tab, DateTime nextRefresh) {
    _catalogPending = false;
    if (tab == _catalogTab) {
      _scanning = false;
      _catalogRefreshAt = nextRefresh;
    } else {
      _includedVisibilityRefreshAt = nextRefresh;
    }
  }

  List<Satellite> get _savedInGroup {
    final ids = _groups.firstWhere((group) => group.id == _group).savedIds;
    return ids == null
        ? _saved
        : _saved.where((item) => ids.contains(item.id)).toList();
  }

  void _changeGroup(String? group) {
    if (group == null || group == _group) return;
    final previousProvider = _kepsProvider;
    setState(() {
      _group = group;
      _visible = const [];
      _upcoming = const [];
      _visibleAt = null;
      _upcomingMinimum = null;
      _unavailable = 0;
    });
    if (previousProvider != _kepsProvider) _requestKepsStatus();
    _select(null);
    _openCatalog(_catalogTab);
  }

  void _requestKepsStatus() {
    if (!_canBrowse) return;
    if (_kepsError != null) setState(() => _kepsError = null);
    widget.connection.send({
      'command': 'orbitStatus',
      'source': _source,
      'group': _group,
    });
  }

  void _scheduleKepsRetry(String provider, String? retryAt) {
    _kepsRetries[provider] =
        retryAt ??
        DateTime.now()
            .toUtc()
            .add(const Duration(minutes: 5))
            .toIso8601String();
  }

  String? get _nextKepsRefresh {
    final due = _kepsTimes[_kepsProvider]?.refreshAt;
    final retry = _kepsRetries[_kepsProvider];
    if (due == null || retry == null) return due ?? retry;
    return DateTime.parse(retry).isAfter(DateTime.parse(due)) ? retry : due;
  }

  void _refreshKeps({bool automatic = false}) {
    setState(() {
      _kepsRefreshProvider = _kepsProvider;
      _kepsError = null;
    });
    widget.connection.send({
      'command': 'refreshKeps',
      'requestId': ++_kepsRequest,
      'source': _source,
      'group': _group,
      if (automatic) 'automatic': true,
    });
  }

  void _openCatalog(_Catalog tab) {
    if (!_canBrowse) return;
    _passClock.value = DateTime.now();
    setState(() {
      _catalogTab = tab;
      _scanning = tab != _Catalog.saved;
      _catalogError = null;
      if (!_busy) _error = null;
      _catalogPending = false;
      _catalogRefreshAt = null;
      _includedVisibilityRefreshAt = null;
    });
    if (tab == _Catalog.saved) return;
    _requestCatalog();
  }

  void _catalogTick(Timer timer) {
    final now = DateTime.now();
    final previous = _passClock.value;
    _passClock.value = now;
    if (_priorityRunning) _priorityTick(now);
    final keps = _kepsTimes[_kepsProvider];
    if (_ready && _kepsRefreshProvider == null && keps != null) {
      final refreshAt = DateTime.tryParse(_nextKepsRefresh ?? '');
      if (refreshAt == null
          ? keps.downloadedAt == null
          : !now.isBefore(refreshAt)) {
        _refreshKeps(automatic: true);
      }
    }
    if (_heardOnly &&
        _amsat?.heardReports(_heardHours).any((report) {
              final expires = report.at.add(Duration(hours: _heardHours));
              return expires.isAfter(previous) && !expires.isAfter(now);
            }) ==
            true) {
      setState(() {});
    }
    final nextRefresh = _catalogRefreshAt;
    final visibleRefresh = _includedVisibilityRefreshAt;
    if (_canBrowse && _kepsRefreshProvider == null && !_catalogPending) {
      if (nextRefresh != null && !now.isBefore(nextRefresh)) {
        _requestCatalog();
      } else if (_includeVisible &&
          visibleRefresh != null &&
          !now.isBefore(visibleRefresh)) {
        _requestCatalog(_Catalog.visible);
      }
    }
  }

  void _requestCatalog([_Catalog? requested]) {
    final tab = requested ?? _catalogTab;
    _requestedCatalog = tab;
    _catalogPending = true;
    widget.connection.send({
      'command': tab.name,
      'requestId': ++_catalogRequest,
      'group': _group,
      'source': _source,
      'minimumElevation': _minimumElevation,
      'useRotator': _useRotator,
    });
  }

  void _select(Satellite? satellite, {String? presetId}) {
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
      if (presetId != null || _selected?.id != satellite?.id) {
        _operatingPreset = presetId;
      }
      _selected = satellite;
      _name = null;
      _activePass = null;
      _replayPass = false;
      _notice = null;
      _sample = null;
      _preview = null;
      _previewError = null;
      _trail = const [];
      if (!_remoteOffline) _phase = 'idle';
      _downlink.clear();
    });
    _loadPreview(satellite);
  }

  void _loadPreview(Satellite? satellite) {
    _previewDeadline?.cancel();
    if (!_canBrowse) return;
    if (satellite == null) {
      if (_previewRequest != null) {
        _previewRequest = null;
        widget.connection.send({'command': 'stopPreview'});
      }
      return;
    }
    _previewRequest = ++_previewSequence;
    _previewDeadline = Timer(const Duration(seconds: 30), () {
      if (mounted) {
        setState(() => _previewError = 'The position request timed out.');
      }
    });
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

  void _showPassPath(Satellite satellite) {
    final request = {
      'command': 'previewPath',
      'requestId': ++_previewSequence,
      'noradId': satellite.id,
      'group': _group,
      'source': _source,
      'minimumElevation': _minimumElevation,
      'useRotator': _useRotator,
      if (satellite.aos case final String startsAt) 'startsAt': startsAt,
    };
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => PassPathDialog(
          connection: widget.connection,
          request: request,
          name: satellite.name,
          observerLatitude: _observerPosition?.latitude,
          observerLongitude: _observerPosition?.longitude,
          basemap: _basemap,
          view: _mapView,
          layers: _mapLayers,
          touch: widget.remoteActions != null,
          timeLabel: (time) =>
              _localTimestamp(context, time, includeTimeZone: true),
        ),
      ),
    );
  }

  void _start({bool demo = false, bool priority = false, String? priorityAos}) {
    if (!_ready || _homing || _field?.hardware.homing == true) return;
    final satellite = _selected;
    if (!demo && satellite == null) return;
    final entered = _downlink.text.trim();
    if (!demo && _useRadio && (_splitCat || _singleCat)) {
      final label = _splitCat ? 'Split CAT' : 'Single-VFO CAT';
      final preset = _selectedOperatingPreset;
      final configured = _field == null
          ? satellite
          : _savedSelection ?? satellite;
      final uplink = preset == null ? configured?.uplink : preset['uplinkHz'];
      final downlink = preset == null
          ? configured?.downlink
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
      _trimRequested = false;
      _livePresetId = demo ? null : _selectedOperatingPreset?['id'] as String?;
      _priorityOwnsPass = priority;
      if (!priority) _priorityRunning = false;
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
      _rotatorNotice = null;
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
    _syncBackgroundTracking();
    if (demo) {
      _loadPreview(null);
      widget.connection.send({'command': 'replay'});
    } else {
      widget.connection.send({
        'command': 'live',
        'noradId': satellite!.id,
        if (_selectedOperatingPreset?['id'] case final String preset)
          'presetId': preset,
        'group': priority ? (_isNoaa(satellite) ? 'noaa' : 'all') : _group,
        'minimumElevation': _minimumElevation,
        'source': _source,
        if ((priority ? priorityAos : satellite.aos) case final String startsAt)
          'startsAt': startsAt,
        if (mhz != null) 'downlinkHz': (mhz * 1e6).round(),
        if (_useRadio) ...{'rig': _radio, 'vfo': _vfo},
        if (_useRadio && _splitCat) ...{
          'splitCat': true,
          'txUpdateIntervalSeconds': _txUpdateSeconds,
          if (_field != null) 'fieldVoice': _fieldVoice,
        },
        if (_useRadio && _singleCat) 'singleCat': true,
        if (_useRotator && _rotatorCanMove) 'rotator': _rotator,
      });
    }
  }

  void _stop() {
    setState(() {
      _phase = 'stopping';
      _priorityRunning = false;
    });
    widget.connection.send({'command': 'stop'});
  }

  void _priorityTick(DateTime now) {
    if (!_ready || !_stationControlAllowed || _homing || _savingSettings)
      return;
    if (_priorityRequest == null &&
        (_priorityRefreshAt == null || !now.isBefore(_priorityRefreshAt!))) {
      _priorityRequest = now.microsecondsSinceEpoch;
      widget.connection.send({
        'command': 'operatorReport',
        'requestId': _priorityRequest,
        'kind': 'passes',
        'priorityIds': _satellitePriority,
        'group': 'all',
        'source': _source,
        'minimumElevation': _minimumElevation,
        'hours': 12,
      });
    }
    final nowUtc = now.toUtc();
    final choices = _priorityPasses.where((row) {
      final aos = DateTime.tryParse(row['sortAt'] as String? ?? '');
      final los = DateTime.tryParse(row['los'] as String? ?? '');
      return aos != null &&
          los != null &&
          nowUtc.isBefore(los) &&
          !aos.isAfter(nowUtc.add(Duration(seconds: _busy ? 0 : 180))) &&
          _satellitePriority.contains(row['noradId']);
    }).toList();
    if (choices.isEmpty) return;
    choices.sort((a, b) {
      final nowA = DateTime.parse(a['sortAt'] as String).isAfter(nowUtc);
      final nowB = DateTime.parse(b['sortAt'] as String).isAfter(nowUtc);
      if (nowA != nowB) return nowA ? 1 : -1;
      if (nowA) return (a['sortAt'] as String).compareTo(b['sortAt'] as String);
      return _satellitePriority
          .indexOf(a['noradId'] as int)
          .compareTo(_satellitePriority.indexOf(b['noradId'] as int));
    });
    final choice = choices.first;
    final satellite = _saved
        .where((row) => row.id == choice['noradId'])
        .firstOrNull;
    if (satellite == null) return;
    if (_busy) {
      final current = _runningSatellite?.id;
      if (_phase != 'stopping' &&
          _priorityOwnsPass &&
          current != null &&
          _satellitePriority.indexOf(satellite.id) <
              _satellitePriority.indexOf(current) &&
          (_lastPriorityHandoff == null ||
              now.difference(_lastPriorityHandoff!) >=
                  const Duration(seconds: 5))) {
        _lastPriorityHandoff = now;
        widget.connection.send({'command': 'priorityHandoff'});
      }
      return;
    }
    _select(satellite);
    _start(priority: true, priorityAos: choice['aos'] as String?);
    if (!_busy) setState(() => _priorityRunning = false);
  }

  Future<void> _configurePriority() async {
    final ids = _satellitePriority
        .where((id) => _saved.any((row) => row.id == id))
        .toList();
    final selected = await showDialog<List<int>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, refresh) => AlertDialog(
          title: const Text('Satellite priorities'),
          content: SizedBox(
            width: 420,
            height: 320,
            child: Column(
              children: [
                DropdownButtonFormField<int>(
                  key: ValueKey(ids.length),
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Add saved satellite',
                  ),
                  items: [
                    for (final satellite in _saved.where(
                      (row) => !ids.contains(row.id),
                    ))
                      DropdownMenuItem(
                        value: satellite.id,
                        child: Text(
                          satellite.name,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: ids.length >= 30
                      ? null
                      : (id) => refresh(() => ids.add(id!)),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Drag the highest priority to the top. Handoffs wait for the radio to return to receive.',
                ),
                Expanded(
                  child: ReorderableListView.builder(
                    itemCount: ids.length,
                    onReorderItem: (oldIndex, newIndex) => refresh(() {
                      ids.insert(newIndex, ids.removeAt(oldIndex));
                    }),
                    itemBuilder: (context, index) {
                      final id = ids[index];
                      return ListTile(
                        key: ValueKey(id),
                        dense: true,
                        title: Text(
                          '${index + 1}. ${_saved.firstWhere((row) => row.id == id).name}',
                        ),
                        leading: IconButton(
                          tooltip: 'Remove priority',
                          icon: const Icon(Icons.remove_circle_outline),
                          onPressed: () => refresh(() => ids.removeAt(index)),
                        ),
                      );
                    },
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
              onPressed: () => Navigator.pop(context, ids),
              child: const Text('Save order'),
            ),
          ],
        ),
      ),
    );
    if (mounted && selected != null)
      _saveDisplayPreferences(satellitePriority: selected);
  }

  Widget _operatorMenu() => PopupMenuButton<String>(
    tooltip: 'Operator tools',
    icon: const Icon(Icons.tune_outlined),
    onSelected: (action) {
      if (action == 'reports') {
        showDialog<void>(
          context: context,
          builder: (context) => OperatorReports(
            connection: widget.connection,
            satellite: _selected?.name,
            preview: _sample ?? _preview,
            celestial: _field == null,
            secondGrid: _configuredObserver?['secondGrid'] as String?,
            station: {
              'group': _group,
              'source': _source,
              'minimumElevation': _minimumElevation,
              if (_selected case final satellite?) 'noradId': satellite.id,
              if (_selectedOperatingPreset?['id'] case final String id)
                'presetId': id,
            },
          ),
        );
      } else if (action == 'priority') {
        unawaited(_configurePriority());
      } else if (action == 'followPriority') {
        setState(() {
          _priorityRunning = !_priorityRunning;
          _priorityRefreshAt = null;
          _priorityPasses = const [];
        });
        _syncBackgroundTracking();
        if (_priorityRunning) _priorityTick(DateTime.now());
      } else if (action == 'dde') {
        setState(() => _ddeEnabled = !_ddeEnabled);
        unawaited(_updateDde());
      } else if (action == 'saveCalibration') {
        _saveUplinkCalibration();
      } else if (action == 'Sun' || action == 'Moon') {
        unawaited(_trackCelestial(action));
      }
    },
    itemBuilder: (context) => [
      PopupMenuItem(
        value: 'reports',
        enabled: _ready && (!_stationControlManaged || _stationControlAllowed),
        child: const Text('Pass reports and ephemerides'),
      ),
      PopupMenuItem(
        value: 'priority',
        enabled: _canEditSettings && !_priorityRunning,
        child: const Text('Satellite priorities'),
      ),
      PopupMenuItem(
        value: 'followPriority',
        enabled:
            _priorityRunning ||
            (_canEditSettings && _satellitePriority.isNotEmpty),
        child: Text(
          _priorityRunning
              ? 'Stop automatic handoff'
              : 'Start priority tracking',
        ),
      ),
      if (_field == null)
        for (final body in ['Sun', 'Moon'])
          PopupMenuItem(
            value: body,
            enabled:
                _canEditSettings &&
                _rotatorCanMove &&
                (!_stationControlManaged || _stationControlAllowed),
            child: Text('Point at the $body'),
          ),
      if (defaultTargetPlatform == TargetPlatform.windows &&
          widget.remoteActions == null)
        CheckedPopupMenuItem(
          value: 'dde',
          checked: _ddeEnabled,
          child: const Text('Publish SatPC32-compatible DDE'),
        ),
      if (_calibrationToSave != null)
        PopupMenuItem(
          value: 'saveCalibration',
          enabled: _canEditSettings,
          child: const Text('Save uplink calibration to preset'),
        ),
    ],
  );

  Future<void> _updateDde() async {
    try {
      if (_ddeEnabled) {
        await publishStationDde(
          _busy ? _name : _selected?.name,
          _busy ? _sample : _preview,
        );
      } else {
        await stopStationDde();
      }
    } on PlatformException catch (error) {
      if (mounted)
        setState(() {
          _ddeEnabled = false;
          _notice = error.message ?? 'The Windows DDE server could not start.';
        });
    } on MissingPluginException {
      if (mounted)
        setState(() {
          _ddeEnabled = false;
          _notice = 'DDE requires the Windows desktop build.';
        });
    }
  }

  void _saveUplinkCalibration() {
    final adjustment = _calibrationToSave;
    if (adjustment == null || !_canEditSettings) return;
    final saved = _saved.where((item) => item.id == adjustment.id).firstOrNull;
    if (saved == null) return;
    final preset = saved.alternatives
        .where((entry) => entry['id'] == adjustment.preset)
        .firstOrNull;
    if (adjustment.preset != null && preset == null) return;
    final linear =
        (preset?['linearTuning'] as StationMessage?) ?? saved.linearTuning;
    final downlink = preset?['downlinkHz'] ?? saved.downlink;
    if (linear == null || downlink == null) return;
    widget.connection.send({
      'command': 'saveTransponder',
      'noradId': adjustment.id,
      'presetId': adjustment.preset,
      'transponder': {
        'downlinkHz': downlink,
        'linearTuning': {...linear, 'uplinkCalibrationHz': adjustment.hz},
      },
    });
    setState(() => _calibrationToSave = null);
  }

  Future<void> _trackCelestial(String body) async {
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Follow the $body'),
        content: Text(
          'The rotator will follow the $body while it is within the station’s pointing limits.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Start pointing'),
          ),
        ],
      ),
    );
    if (!mounted ||
        approved != true ||
        !_canEditSettings ||
        !_rotatorCanMove ||
        (_stationControlManaged && !_stationControlAllowed))
      return;
    setState(() {
      _busy = true;
      _priorityRunning = false;
      _runningSatellite = null;
      _celestialBody = body;
      _replayPass = false;
      _name = body;
      _phase = 'loading';
      _sample = null;
      _preview = null;
      _previewRequest = null;
      _activePass = null;
      _error = null;
      _notice = null;
      _rotatorNotice = null;
      _trail = const [];
    });
    _syncBackgroundTracking();
    widget.connection.send({
      'command': 'live',
      'body': body,
      'minimumElevation': _minimumElevation,
      'rotator': _rotator,
    });
  }

  bool get _canEditSettings => _ready && !_busy && !_savingSettings && !_homing;

  Future<void> _openHamlibLog(String path) async {
    try {
      if (await launchUrl(
        Uri.file(path),
        mode: LaunchMode.externalApplication,
      )) {
        return;
      }
    } catch (_) {
      // The operating system may have no application associated with .log.
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open the log at $path')),
      );
    }
  }

  void _openSettingsFromShortcut() {
    if (_settingsDialogOpen) return;
    if (_canEditSettings) {
      unawaited(_settings());
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Station settings are available when the station is ready and idle.',
          ),
        ),
      );
    }
  }

  Future<void> _settings({String? configureDaemon}) async {
    if (_settingsDialogOpen) return;
    _settingsDialogOpen = true;
    final remote = widget.remoteActions != null;
    final saved =
        _stationSettings['preferences'] as StationMessage? ?? const {};
    final applied = await showDialog<StationMessage>(
      context: context,
      builder: (context) => StationSettingsDialog(
        remote: remote,
        standalone: _field != null,
        remoteHardware: remote && _stationControlManaged,
        remoteObserver: _field != null || (remote && _phoneObserver != null),
        canRestartHamlib: _canRestartHamlib,
        connection: widget.connection,
        packageInfo: _packageInfo,
        configureDaemon: configureDaemon,
        current: {
          ..._stationSettings,
          if (_phoneObserver case final observer? when remote)
            'observer': observer,
          'daemonStatus': _daemonStatus,
          'preferences': {
            ...saved,
            'radioAddress': _radio,
            'rotatorAddress': _rotator,
            'vfo': _vfo,
            'splitTxSeconds': _txUpdateSeconds,
            'minimumElevation': _minimumElevation,
            'orbitSource': _keplerianSources.first,
            'orbitSources': _keplerianSources,
            'customOrbitSources': _customKeplerianSources,
            'catMode': _catMode,
          },
        },
      ),
    ).whenComplete(() => _settingsDialogOpen = false);
    if (applied == null || !mounted || !_canEditSettings) return;
    if (remote && _field == null) {
      final previousProvider = _kepsProvider;
      setState(() {
        _applyStationSettings(applied);
        _preview = null;
        _previewError = null;
      });
      if (previousProvider != _kepsProvider) _requestKepsStatus();
      if (applied['observer'] case final StationMessage observer) {
        setState(() {
          _savingSettings = true;
          _error = null;
        });
        widget.connection.send({'command': 'saveObserver', ...observer});
        return;
      }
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

  StationMessage? get _configuredObserver =>
      widget.remoteActions != null && _field == null
      ? _phoneObserver
      : _stationSettings['observer'] as StationMessage?;

  void _showPairing(ProcessStationConnection connection) {
    final pairing = connection.readPairingCode();
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => FutureBuilder<String?>(
          future: pairing,
          builder: (context, snapshot) {
            final code = snapshot.data;
            return AlertDialog(
              title: const Text('Phone pairing'),
              content: SizedBox(
                width: 370,
                child: code == null
                    ? Text(
                        snapshot.hasError
                            ? 'Could not read the station pairing code.'
                            : snapshot.connectionState == ConnectionState.done
                            ? 'Set up the station gateway to create a pairing code.'
                            : 'Reading the station pairing code…',
                      )
                    : SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text(
                              'Open Satellite Station on Android and tap Scan QR code.',
                            ),
                            const SizedBox(height: 12),
                            QrImageView(
                              data: code,
                              size: 224,
                              backgroundColor: Colors.white,
                            ),
                            const SizedBox(height: 12),
                            SelectableText(code),
                          ],
                        ),
                      ),
              ),
              actions: [
                if (code != null)
                  TextButton(
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: code));
                      if (context.mounted) Navigator.pop(context);
                    },
                    child: const Text('Copy code'),
                  ),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Close'),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  void _applyKeplerianPreferences(StationMessage values) {
    _keplerianSources = selectedKeplerianSources(values);
    _customKeplerianSources = customKeplerianSources(values);
  }

  void _applyStationSettings(StationMessage settings, {bool initial = false}) {
    final previous = _stationSettings['preferences'] as StationMessage?;
    final values = settings['preferences'] as StationMessage;
    _stationSettings = settings;
    _applyKeplerianPreferences(values);
    _radio = values['radioAddress'] as String;
    _rotator = values['rotatorAddress'] as String;
    _vfo = values['vfo'] as String;
    _txUpdateSeconds = values['splitTxSeconds'] as int;
    _catMode = values['catMode'] as String? ?? _catMode;
    _minimumElevation = (values['minimumElevation'] as num).toDouble();
    if (initial) _useRotator = values['useRotator'] == true;
    final defaultPlot = values['plot'] as String? ?? 'sky';
    if (initial || defaultPlot != (previous?['plot'] ?? 'sky')) {
      _plot = defaultPlot;
    }
    if (values['mapLayers'] case final List<dynamic> layers) {
      _mapLayers = MapLayer.values
          .where((layer) => layers.contains(layer.name))
          .toSet();
    }
    _basemap = Basemap.values.firstWhere(
      (basemap) => basemap.name == values['basemap'],
      orElse: () => Basemap.openStreetMap,
    );
    _mapView = MapView.fromMessage(values['mapView']);
    _heardOnly = values['heardOnly'] == true;
    _heardHours = values['heardHours'] as int? ?? 24;
    _satellitePriority =
        (values['satellitePriority'] as List?)?.cast<int>() ??
        _satellitePriority;
  }

  void _setUseRotator(bool enabled) {
    setState(() {
      _useRotator = enabled;
      _preview = null;
      _previewError = null;
      _stationSettings = {
        ..._stationSettings,
        'preferences': {
          ...?(_stationSettings['preferences'] as StationMessage?),
          'useRotator': enabled,
        },
      };
    });
    if (widget.remoteActions == null) {
      widget.connection.send({
        'command': 'saveRotatorPreference',
        'useRotator': enabled,
      });
    }
    _loadPreview(_selected);
    if (_catalogTab != _Catalog.saved) _openCatalog(_catalogTab);
  }

  void _saveDisplayPreferences({
    String? plot,
    Set<MapLayer>? mapLayers,
    Basemap? basemap,
    MapView? mapView,
    bool? heardOnly,
    int? heardHours,
    List<int>? satellitePriority,
  }) {
    final changes = {
      if (plot != null) 'plot': plot,
      if (mapLayers != null)
        'mapLayers': mapLayers.map((layer) => layer.name).toList(),
      if (basemap != null) 'basemap': basemap.name,
      if (mapView != null) 'mapView': mapView.toMessage(),
      if (heardOnly != null) 'heardOnly': heardOnly,
      if (heardHours != null) 'heardHours': heardHours,
      if (satellitePriority != null) 'satellitePriority': satellitePriority,
    };
    setState(() {
      if (plot != null) _plot = plot;
      if (mapLayers != null) _mapLayers = mapLayers;
      if (basemap != null) _basemap = basemap;
      if (mapView != null) _mapView = mapView;
      if (heardOnly != null) _heardOnly = heardOnly;
      if (heardHours != null) _heardHours = heardHours;
      if (satellitePriority != null) _satellitePriority = satellitePriority;
      _stationSettings = {
        ..._stationSettings,
        'preferences': {
          ...?(_stationSettings['preferences'] as StationMessage?),
          ...changes,
        },
      };
    });
    if ((widget.remoteActions == null || _field != null) && _ready) {
      widget.connection.send({'command': 'saveDisplayPreferences', ...changes});
    }
  }

  void _updateWindowTitle() {
    if (widget.remoteActions != null) return;
    final showingPass = _busy || _replayPass;
    final name = showingPass ? _name : _selected?.name;
    final displayed = (showingPass ? _sample : null) ?? _preview;
    final title = [
      if (_packageInfo case final info?)
        '$stationAppName ${info.version}'
      else
        stationAppName,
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
    final dashboard = Scaffold(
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
                    stationAppName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                _Status(label: _status),
                const SizedBox(width: 12),
                if (widget.connection case final ProcessStationConnection local)
                  FilledButton.tonalIcon(
                    onPressed: () => _showPairing(local),
                    icon: const Icon(Icons.qr_code_2_rounded),
                    label: const Text('Phone pairing'),
                  ),
                if (widget.remoteActions == null) _operatorMenu(),
                if (widget.remoteActions == null)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: 'Station settings',
                    onPressed: _canEditSettings ? _settings : null,
                    icon: const Icon(Icons.settings_outlined),
                  ),
              ],
            ),
            if (widget.remoteActions case final actions?) actions,
            const SizedBox(height: 7),
            if (_error case final message?)
              Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: _ErrorStrip(
                  text: message,
                  dismiss: () => setState(() => _error = null),
                ),
              )
            else
              for (final MapEntry(key: daemon, value: failure)
                  in _daemonErrors.entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 7),
                  child: _ErrorStrip(
                    text: failure.message.startsWith(daemon)
                        ? failure.message
                        : '$daemon startup failed. ${failure.message}',
                    dismiss: () => setState(() => _daemonErrors.remove(daemon)),
                    actions: [
                      if (failure.logPath case final path?)
                        Tooltip(
                          message: path,
                          child: TextButton(
                            onPressed: () => _openHamlibLog(path),
                            child: const Text('Open log'),
                          ),
                        ),
                      if (daemon == 'rotctld' && widget.remoteActions == null)
                        TextButton(
                          onPressed: _canEditSettings
                              ? () => _settings(configureDaemon: 'rotctld')
                              : null,
                          child: const Text('Configure rotctld'),
                        ),
                    ],
                  ),
                ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  if (widget.remoteActions != null) {
                    return _dashboard(sample, mobileConstraints: constraints);
                  }
                  final width = constraints.maxWidth;
                  final operations = _dashboard(sample);
                  if (width < 760) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        OutlinedButton.icon(
                          key: const ValueKey('narrow-catalog-toggle'),
                          onPressed: () => setState(
                            () => _narrowCatalogOpen = !_narrowCatalogOpen,
                          ),
                          icon: Icon(
                            _narrowCatalogOpen
                                ? Icons.close
                                : Icons.satellite_alt_outlined,
                          ),
                          label: Text(
                            _narrowCatalogOpen
                                ? 'Hide satellites'
                                : 'Show satellites',
                          ),
                        ),
                        const SizedBox(height: 6),
                        Expanded(
                          child: _narrowCatalogOpen
                              ? _catalog(scrollHeader: true)
                              : SingleChildScrollView(
                                  key: const PageStorageKey(
                                    'narrow-desktop-pass',
                                  ),
                                  child: operations,
                                ),
                        ),
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: width > 1100 ? 284 : 256,
                        child: _catalog(
                          scrollHeader:
                              constraints.maxHeight < 540 ||
                              MediaQuery.textScalerOf(context).scale(12) > 15,
                        ),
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
    if (widget.remoteActions != null) return dashboard;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.comma, control: true):
            _openSettingsFromShortcut,
      },
      child: Focus(autofocus: true, child: dashboard),
    );
  }

  String get _status => switch (_phase) {
    'reconnecting' => 'Reconnecting',
    'disconnected' => 'Disconnected',
    _ when _stationControlManaged && !_stationControlAllowed => 'View only',
    'loading' => 'Loading orbit',
    'waiting' => 'Waiting for rise',
    'acquiring' => 'Acquiring',
    'tracking' => 'Live tracking',
    'homing' => 'Returning home',
    'replaying' => 'Replay',
    'stopping' => 'Stopping',
    'stopped' => 'Stopped',
    'complete' => 'Pass complete',
    'error' => 'Check station',
    _ =>
      _priorityRunning
          ? 'Priority tracking armed'
          : _ready
          ? 'Ready'
          : 'Connecting',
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

  Widget _catalog({bool mobile = false, bool scrollHeader = false}) {
    final unfiltered = switch (_catalogTab) {
      _Catalog.saved => _savedInGroup,
      _Catalog.visible => _visible,
      _Catalog.upcoming => [if (_includeVisible) ..._visible, ..._upcoming],
    };
    final list = _heardFilter(unfiltered);
    final visibleCount = _includeVisible ? _heardFilter(_visible).length : 0;
    final keps = _kepsTimes[_kepsProvider];
    final kepsDownload = keps?.downloadedAt;
    final kepsRefresh = _nextKepsRefresh;
    const kepsStyle = TextStyle(color: _muted, fontSize: 11);
    Widget row(BuildContext context, int index) {
      final satellite = list[index];
      final visible = _catalogTab == _Catalog.visible || index < visibleCount;
      final isSelected =
          _selected?.id == satellite.id &&
          (_catalogTab != _Catalog.upcoming || _selected?.aos == satellite.aos);
      final tile = ListTile(
        dense: !mobile,
        isThreeLine: satellite.peakElevation != null,
        visualDensity: mobile ? VisualDensity.standard : VisualDensity.compact,
        minVerticalPadding: 3,
        selected: isSelected,
        selectedTileColor: _accent.withValues(alpha: .08),
        selectedColor: _accent,
        title: _satelliteTooltip(
          satellite.name,
          Text(satellite.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _catalogSubtitle(satellite, visible: visible),
            if (_catalogTab == _Catalog.upcoming && satellite.id == 25544)
              _issModes()
            else if (_group != 'noaa' && !_isNoaa(satellite))
              _amsatStatus(satellite, compact: true),
          ],
        ),
        trailing: satellite.elevation == null
            ? null
            : Text(_degrees(satellite.elevation)),
        onTap: () {
          _select(satellite);
          if (mobile && !_busy) setState(() => _mobileTab = _MobileTab.pass);
          if (!mobile && _narrowCatalogOpen && !_busy) {
            setState(() => _narrowCatalogOpen = false);
          }
        },
      );
      if (visibleCount == 0 || (index != 0 && index != visibleCount)) {
        return tile;
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 1),
            child: Text(
              index == 0 ? 'Visible now' : 'Future passes',
              style: const TextStyle(
                color: _muted,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          tile,
        ],
      );
    }

    final header = <Widget>[
      LayoutBuilder(
        builder: (context, constraints) {
          final filter = _group != 'noaa'
              ? Tooltip(
                  message: 'Filter by the latest AMSAT Heard report',
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.filter_list, size: 17),
                    label: Text(
                      _heardOnly ? 'Heard · $_heardHours h' : 'Last heard',
                    ),
                    style: OutlinedButton.styleFrom(
                      visualDensity: mobile
                          ? VisualDensity.standard
                          : VisualDensity.compact,
                      tapTargetSize: mobile
                          ? MaterialTapTargetSize.padded
                          : MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: _canBrowse ? _editHeardFilter : null,
                  ),
                )
              : null;
          final wrapFilter =
              constraints.maxWidth <
              MediaQuery.textScalerOf(context).scale(245);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Expanded(child: _Heading('Satellites')),
                  IconButton(
                    tooltip: 'Add satellite',
                    onPressed: _ready && _addingSatelliteId == null
                        ? _addSatellite
                        : null,
                    icon: const Icon(Icons.add),
                  ),
                  if (!wrapFilter && filter != null) filter,
                ],
              ),
              if (wrapFilter && filter != null) filter,
            ],
          );
        },
      ),
      if (_field case final field?) CatalogSyncPanel(catalog: field.catalog),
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
          onChanged: !_canBrowse ? null : _changeGroup,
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
            tapTargetSize: mobile
                ? MaterialTapTargetSize.padded
                : MaterialTapTargetSize.shrinkWrap,
            visualDensity: mobile
                ? VisualDensity.standard
                : VisualDensity.compact,
          ),
          segments: const [
            ButtonSegment(value: _Catalog.saved, label: Text('Saved')),
            ButtonSegment(value: _Catalog.visible, label: Text('Visible now')),
            ButtonSegment(
              value: _Catalog.upcoming,
              label: Text('Upcoming AOS'),
            ),
          ],
          selected: {_catalogTab},
          onSelectionChanged: !_canBrowse
              ? null
              : (selection) => _openCatalog(selection.single),
        ),
      ),
      Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Keps · $_kepsProvider\n'
                  '${kepsDownload == null ? 'No download recorded' : 'Updated ${_localTimestamp(context, kepsDownload, includeSeconds: true, includeTimeZone: true)}'}',
                  style: kepsStyle,
                ),
                if (kepsRefresh != null)
                  ValueListenableBuilder(
                    valueListenable: _passClock,
                    builder: (context, now, _) {
                      final remaining = _timeRemaining(kepsRefresh, now);
                      final time = _localTimestamp(
                        context,
                        kepsRefresh,
                        includeDate: !DateUtils.isSameDay(
                          DateTime.parse(kepsRefresh).toLocal(),
                          now,
                        ),
                        includeSeconds: true,
                        includeTimeZone: true,
                      );
                      return Tooltip(
                        message:
                            'The catalog refreshes automatically when due.',
                        child: Text(
                          'Next $time · ${remaining == null ? 'due' : 'in $remaining'}',
                          style: kepsStyle,
                        ),
                      );
                    },
                  ),
              ],
            ),
          ),
          IconButton(
            icon: _kepsRefreshProvider == _kepsProvider
                ? const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.downloading, size: 19),
            visualDensity: mobile
                ? VisualDensity.standard
                : VisualDensity.compact,
            constraints: BoxConstraints(
              minWidth: mobile ? 48 : 36,
              minHeight: mobile ? 48 : 36,
            ),
            tooltip: 'Refresh Keps',
            onPressed: !_ready || _kepsRefreshProvider != null
                ? null
                : _refreshKeps,
          ),
        ],
      ),
      if (_catalogTab == _Catalog.upcoming)
        CheckboxListTile(
          dense: true,
          controlAffinity: ListTileControlAffinity.leading,
          contentPadding: EdgeInsets.zero,
          title: const Text('Show visible satellites'),
          value: _showVisibleInUpcoming,
          onChanged: !_canBrowse
              ? null
              : (value) {
                  setState(() => _showVisibleInUpcoming = value == true);
                  _openCatalog(_Catalog.upcoming);
                },
        ),
      if (_kepsError case final message?)
        Tooltip(
          message: message,
          child: const Text(
            'Keps refresh failed',
            style: TextStyle(color: _muted, fontSize: 11),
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
              visualDensity: mobile
                  ? VisualDensity.standard
                  : VisualDensity.compact,
              tooltip: _catalogTab == _Catalog.upcoming
                  ? 'Refresh upcoming passes'
                  : 'Refresh visible satellites',
              onPressed: !_canBrowse || _scanning
                  ? null
                  : () => _openCatalog(_catalogTab),
            ),
          ],
        ),
      ] else
        const SizedBox(height: 5),
      if (_queuedSatellite case final satellite? when mobile || scrollHeader)
        _queuedSatelliteNotice(satellite),
      if (_group != 'noaa')
        const Padding(
          padding: EdgeInsets.only(bottom: 3),
          child: Text(
            amsatAttribution,
            style: TextStyle(color: _muted, fontSize: 11),
          ),
        ),
    ];
    final empty = Center(
      child: Text(
        _emptyCatalogMessage(unfiltered.isNotEmpty),
        textAlign: TextAlign.center,
        style: const TextStyle(color: _muted),
      ),
    );
    return _Panel(
      child: mobile || scrollHeader
          ? CustomScrollView(
              key: PageStorageKey(
                mobile ? 'mobile-satellites' : 'desktop-satellites',
              ),
              slivers: [
                SliverList.list(children: header),
                if (list.isEmpty)
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    sliver: SliverToBoxAdapter(child: empty),
                  )
                else
                  SliverList.separated(
                    itemCount: list.length,
                    itemBuilder: row,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                  ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ...header,
                Expanded(
                  child: list.isEmpty
                      ? empty
                      : ListView.separated(
                          itemCount: list.length,
                          itemBuilder: row,
                          separatorBuilder: (_, _) => const Divider(height: 1),
                        ),
                ),
              ],
            ),
    );
  }

  Widget _satelliteTooltip(String? name, Widget child, {String? fallback}) {
    final comment = _amsatComments.forName(name, fallback: fallback);
    return comment == null
        ? child
        : SatelliteTooltip(comment: comment, child: child);
  }

  Satellite? get _queuedSatellite =>
      _busy && _selectionChangedDuringPass ? _selected : null;

  Widget _queuedSatelliteNotice(Satellite satellite) => Semantics(
    liveRegion: true,
    child: _satelliteTooltip(
      satellite.name,
      Text(
        'After this pass · ${satellite.name}',
        style: const TextStyle(color: _accent, fontSize: 11),
      ),
    ),
  );

  Widget _catalogSubtitle(Satellite satellite, {required bool visible}) {
    final aos = visible ? null : satellite.aos;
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
          const Text('LOS beyond 24 h', style: TextStyle(color: _losColor))
        else
          ValueListenableBuilder(
            valueListenable: _passClock,
            builder: (context, now, child) => Text(
              _passCountdown(time, now, isLos: aos == null),
              style: TextStyle(
                color: aos == null ? _losColor : _accent,
                fontFeatures: const [FontFeature.tabularFigures()],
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

  Color _amsatStatusColor(String status) => switch (status.toLowerCase()) {
    'heard' => _aosColor,
    'not heard' => _hardwareError,
    _ => _muted,
  };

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
        return Tooltip(
          message: [
            'Latest reports by service',
            for (final mode in modes)
              '${mode.mode} · ${mode.status} · '
                  '${_localTimestamp(context, mode.at.toIso8601String(), includeTimeZone: true)}',
          ].join('\n'),
          child: Text.rich(
            TextSpan(
              text: prefix,
              children: [
                for (final (index, mode) in modes.indexed) ...[
                  if (index > 0) const TextSpan(text: ' · '),
                  TextSpan(
                    text: '${mode.mode} ${mode.status.toLowerCase()}',
                    style: TextStyle(color: _amsatStatusColor(mode.status)),
                  ),
                ],
              ],
            ),
            style: style,
          ),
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
              Text(
                '$prefix${detail(report)}',
                style: TextStyle(color: _amsatStatusColor(report.status)),
              ),
          ],
        );
      },
    );
  }

  Widget _passSummary({bool prominent = false}) {
    const style = TextStyle(color: _muted);
    if (_remoteOffline) {
      return const Text('AOS and LOS unavailable while offline.', style: style);
    }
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
            : !_canBrowse &&
                  _stationControlManaged &&
                  !_stationControlAllowed &&
                  _phase != 'error'
            ? 'Take control to load predictions with this gateway.'
            : _previewError != null || _previewRequest == null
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
        final countdown = untilAos != null
            ? 'AOS in $untilAos'
            : untilLos != null
            ? 'LOS in $untilLos'
            : null;
        final countdownColor = untilAos != null ? _aosColor : _losColor;
        return Wrap(
          spacing: 18,
          runSpacing: 3,
          children: [
            if (countdown != null)
              Text(
                countdown,
                style: prominent
                    ? Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: countdownColor,
                        fontWeight: FontWeight.w700,
                      )
                    : TextStyle(color: countdownColor),
              ),
            if (duration != null && duration > Duration.zero)
              Text(
                'Duration ${_durationLabel((duration.inMilliseconds / 1000).round())}',
                style: style,
              ),
            Text(
              label('AOS', aos, 'already reached'),
              style: const TextStyle(color: _aosColor),
            ),
            Text(
              label('LOS', los, beyondWindow ? 'beyond 24 h' : 'pending'),
              style: const TextStyle(color: _losColor),
            ),
          ],
        );
      },
    );
  }

  Widget _dashboard(
    StationMessage? sample, {
    BoxConstraints? mobileConstraints,
  }) {
    final preview = sample == null ? _preview : null;
    final displayed = sample ?? preview;
    final plannedElements = _activePass?['elements'];
    final elements = (_busy ? plannedElements : null) ?? preview?['elements'];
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
    final mobile = mobileConstraints != null;
    final skyHeight = mobileConstraints == null
        ? 245.0
        : math
              .min(
                (mobileConstraints.maxWidth - 28).clamp(200.0, 520.0),
                (mobileConstraints.maxHeight - 100).clamp(180.0, 520.0),
              )
              .toDouble();
    final metrics = LayoutBuilder(
      builder: (context, constraints) {
        final position = [
          _Metric(
            'Azimuth',
            _degrees(displayed?['azimuthDeg'] as num?),
            wrap: mobile,
          ),
          _Metric(
            'Elevation',
            _degrees(displayed?['elevationDeg'] as num?),
            wrap: mobile,
          ),
          Tooltip(
            message: 'Distance from the observer to the satellite',
            child: _Metric(
              'Distance',
              _distance(displayed?['rangeKm'] as num?),
              wrap: mobile,
            ),
          ),
        ];
        final frequencies = [
          _Metric(
            receiveMode == null
                ? 'RX frequency'
                : 'RX frequency · $receiveMode',
            _frequency(displayed?['rxHz'] as num?),
            offline: _rigctldConnected == false,
            wrap: mobile,
          ),
          _Metric(
            transmitMode == null
                ? 'TX estimate'
                : 'TX estimate · $transmitMode',
            _frequency(displayed?['txHz'] as num?),
            offline: _rigctldConnected == false,
            wrap: mobile,
          ),
        ];
        Widget row(List<Widget> metrics) => Row(
          children: [
            for (final (index, metric) in metrics.indexed) ...[
              if (index > 0) const SizedBox(width: 9),
              Expanded(child: metric),
            ],
          ],
        );
        return constraints.maxWidth >= 760
            ? row([...position, ...frequencies])
            : Column(
                children: [
                  row(position),
                  const SizedBox(height: 6),
                  row(frequencies),
                ],
              );
      },
    );
    final summary = _Panel(
      key: const ValueKey('selected-satellite-panel'),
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
          if (_celestialBody == null) _passSummary(prominent: mobile),
          if (_queuedSatellite case final satellite?) ...[
            const SizedBox(height: 3),
            _queuedSatelliteNotice(satellite),
          ],
          if (mobile) ...[
            const SizedBox(height: 10),
            metrics,
            const SizedBox(height: 6),
          ],
          if (_selected case final satellite? when _field != null && !_busy)
            Align(
              alignment: Alignment.centerRight,
              child: IconButton(
                tooltip: _saved.any((saved) => saved.id == satellite.id)
                    ? 'Remove from saved satellites'
                    : 'Save satellite',
                icon: Icon(
                  _saved.any((saved) => saved.id == satellite.id)
                      ? Icons.bookmark
                      : Icons.bookmark_border,
                ),
                onPressed: () => widget.connection.send({
                  'command': 'toggleSavedSatellite',
                  'target': {'noradId': satellite.id, 'name': satellite.name},
                }),
              ),
            ),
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
          if (_stationLocation case final location? when !mobile) ...[
            const SizedBox(height: 2),
            Text('Observer · $location', style: const TextStyle(color: _muted)),
          ],
          if (elements case {
            'source': final String source,
            'epoch': final String epoch,
          }) ...[
            const SizedBox(height: 2),
            Text(
              'Keps · $source · Epoch ${_utcLabel(epoch, includeDate: true)}',
              style: const TextStyle(color: _muted),
            ),
          ],
          if (preview != null ||
              _previewRequest != null ||
              _previewError != null) ...[
            const SizedBox(height: 2),
            Text(switch ((preview, _previewError)) {
              (_, final String error) => 'Position preview unavailable. $error',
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
          if (_rotatorNotice case final notice? when _field != null)
            Text(notice, style: const TextStyle(color: _warning)),
          if (!mobile) ...[const SizedBox(height: 8), metrics],
        ],
      ),
    );
    final hardware = LayoutBuilder(
      builder: (context, constraints) {
        final rotator = _rotatorPanel(mount);
        final radio = _radioPanel(sample);
        if (constraints.maxWidth < 430) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [rotator, const SizedBox(height: 7), radio],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: rotator),
            const SizedBox(width: 7),
            Expanded(child: radio),
          ],
        );
      },
    );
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
                  tapTargetSize: mobileConstraints == null
                      ? MaterialTapTargetSize.shrinkWrap
                      : MaterialTapTargetSize.padded,
                  visualDensity: mobileConstraints == null
                      ? VisualDensity.compact
                      : VisualDensity.standard,
                ),
                segments: const [
                  ButtonSegment(value: 'sky', label: Text('Sky plot')),
                  ButtonSegment(value: 'world', label: Text('World map')),
                ],
                selected: {_plot},
                onSelectionChanged: (selected) =>
                    _saveDisplayPreferences(plot: selected.single),
              ),
              if (mobile && _plot == 'sky')
                TextButton.icon(
                  onPressed: _canBrowse
                      ? () {
                          _openCatalog(_Catalog.visible);
                          setState(() => _mobileTab = _MobileTab.satellites);
                        }
                      : null,
                  icon: const Icon(Icons.list),
                  label: const Text('Visible satellites'),
                ),
              if ((displayed?['at'] ?? previewTime) case final String time)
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
              basemap: _basemap,
              view: _mapView,
              touch: mobile,
              onDisplayChanged: (view, layers, basemap) =>
                  _saveDisplayPreferences(
                    mapView: view,
                    mapLayers: layers,
                    basemap: basemap,
                  ),
            )
          else
            SizedBox(
              height: skyHeight,
              width: double.infinity,
              child: SkyPlot(
                trail: _trail,
                target: point,
                markers: markers,
                markerTargetSize: mobile ? 48 : 24,
              ),
            ),
        ],
      ),
    );
    final controls = _controls(sample);
    if (mobileConstraints != null) {
      return _mobileWorkspace(
        mobileConstraints,
        summary: summary,
        controls: controls,
        chart: chart,
        hardware: switch (_field) {
          final field? => FieldHardwarePanel(
            hardware: field.hardware,
            passActive: _busy,
          ),
          null => hardware,
        },
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        summary,
        if (_ready || _stationLocation != null || _antennaError != null) ...[
          const SizedBox(height: 7),
          hardware,
        ],
        const SizedBox(height: 7),
        LayoutBuilder(
          builder: (context, constraints) {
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

  Widget _mobileWorkspace(
    BoxConstraints constraints, {
    required Widget summary,
    required Widget controls,
    required Widget chart,
    required Widget hardware,
  }) {
    const destinations = [
      (Icons.schedule, 'Pass'),
      (Icons.satellite_alt_outlined, 'Satellites'),
      (Icons.map_outlined, 'Map'),
      (Icons.settings_input_antenna, 'Station'),
    ];
    void navigate(int index) {
      FocusScope.of(context).unfocus();
      setState(() => _mobileTab = _MobileTab.values[index]);
    }

    final pages = [
      ListView(
        key: const PageStorageKey('mobile-pass'),
        children: [summary, const SizedBox(height: 8), controls],
      ),
      _catalog(mobile: true),
      ListView(key: const PageStorageKey('mobile-map'), children: [chart]),
      ListView(
        key: const PageStorageKey('mobile-station'),
        children: [
          if (_stationLocation case final location?)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
              child: Text(
                'Observer · $location',
                style: const TextStyle(color: _muted),
              ),
            ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: StationUpdatesButton(installed: _packageInfo),
          ),
          const SizedBox(height: 8),
          hardware,
          Align(alignment: Alignment.centerRight, child: _operatorMenu()),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
            onPressed: _canEditSettings ? _settings : null,
            icon: const Icon(Icons.settings_outlined),
            label: const Text('Station settings'),
          ),
        ],
      ),
    ];
    final content = IndexedStack(
      index: _mobileTab.index,
      sizing: StackFit.expand,
      children: [
        for (final (index, page) in pages.indexed)
          TickerMode(
            enabled: index == _mobileTab.index,
            child: ExcludeFocus(
              excluding: index != _mobileTab.index,
              child: page,
            ),
          ),
      ],
    );
    if (constraints.maxWidth >= 680 ||
        (constraints.maxWidth >= 540 && constraints.maxHeight < 420)) {
      return Row(
        children: [
          NavigationRail(
            groupAlignment: -1,
            scrollable: true,
            backgroundColor: _background,
            labelType: NavigationRailLabelType.all,
            selectedIndex: _mobileTab.index,
            onDestinationSelected: navigate,
            destinations: [
              for (final (icon, label) in destinations)
                NavigationRailDestination(icon: Icon(icon), label: Text(label)),
            ],
          ),
          const SizedBox(width: 10),
          Expanded(child: content),
        ],
      );
    }
    return Column(
      children: [
        Expanded(child: content),
        NavigationBar(
          backgroundColor: _surface,
          selectedIndex: _mobileTab.index,
          onDestinationSelected: navigate,
          labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
          destinations: [
            for (final (icon, label) in destinations)
              NavigationDestination(icon: Icon(icon), label: label),
          ],
        ),
      ],
    );
  }

  Widget _rotatorPanel(StationMessage? target) {
    final antenna = _antennaPosition;
    final mobile = widget.remoteActions != null;
    final viewOnly = mobile && !_stationControlAllowed;
    final canReturnHome =
        _ready &&
        (_homing ||
            (!_busy && !_savingSettings && antenna != null && !_antennaAtHome));
    final buttonStyle = TextButton.styleFrom(
      visualDensity: mobile ? VisualDensity.standard : VisualDensity.compact,
      minimumSize: Size(0, mobile ? 48 : 28),
      tapTargetSize: mobile
          ? MaterialTapTargetSize.padded
          : MaterialTapTargetSize.shrinkWrap,
    );
    return _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Expanded(child: _Heading('Antenna rotator')),
              if (widget.remoteActions == null)
                TextButton(
                  style: buttonStyle,
                  onPressed: canReturnHome ? _returnHome : null,
                  child: Text(_homing ? 'Stop homing' : 'Return Home'),
                ),
            ],
          ),
          if (_rotatorIdentity case (model: final name, id: final id))
            _configureHardware('rotctld', model: name, modelId: id),
          if (antenna != null)
            Text(
              'Antenna position · ${_degrees(antenna.azimuth)} az, ${_degrees(antenna.elevation)} el'
              '${_antennaAtHome ? ' · Home' : ''}',
              style: const TextStyle(color: _accent),
            )
          else if (mobile && _antennaError != null)
            Text(
              'Antenna position unavailable. $_antennaError',
              style: const TextStyle(color: _hardwareError),
            )
          else if (_antennaError case final error?)
            Tooltip(
              message: error,
              child: const Text(
                'Antenna position unavailable',
                style: TextStyle(color: _hardwareError),
              ),
            )
          else if (viewOnly)
            const Text(
              'Take control to read the antenna position.',
              style: TextStyle(color: _muted),
            )
          else
            const Text(
              'Reading antenna position…',
              style: TextStyle(color: _muted),
            ),
          if (_antennaError != null) _configureHardware('rotctld'),
          if (target != null && _busy && !_homing)
            Text(
              'Target · ${_degrees(target['azimuthDeg'] as num?)} az, ${_degrees(target['elevationDeg'] as num?)} el',
              style: const TextStyle(color: _muted),
            ),
          if (_cableWrap case final cable?) ...[
            const SizedBox(height: 2),
            if (cable['cableOffsetDeg'] case final num offset)
              Text(
                'Cable rotation estimate · ${_degrees(offset.abs())} '
                '${offset < 0 ? 'CCW' : 'CW'} from untwisted',
                style: const TextStyle(color: _accent),
              )
            else
              Text(
                cable['message'] as String? ?? 'Cable position unavailable.',
                style: const TextStyle(color: _muted),
              ),
            if (cable['neutralAzimuthDeg'] case final num neutral
                when cable['clockwiseDeg'] is num &&
                    cable['counterclockwiseDeg'] is num &&
                    cable['cableOffsetDeg'] == null) ...[
              if (mobile)
                if (viewOnly)
                  const Text('Take control to confirm the cable reference.')
                else if (antenna == null)
                  const Text(
                    'A position reading is required before confirmation.',
                  )
                else if (_busy || _homing)
                  const Text(
                    'Confirmation is available when the antenna is idle.',
                  ),
              TextButton(
                style: buttonStyle,
                onPressed: !_ready || _busy || _homing || antenna == null
                    ? null
                    : () => _confirmCableReference(neutral),
                child: const Text('Confirm untwisted heading'),
              ),
            ],
          ],
          if (_rotatorNotice case final notice?) ...[
            const SizedBox(height: 2),
            Text(notice, style: const TextStyle(color: _accent)),
          ],
        ],
      ),
    );
  }

  Widget _configureHardware(String daemon, {String? model, int? modelId}) {
    void openSettings() {
      Tooltip.dismissAllToolTips();
      _settings(configureDaemon: daemon);
    }

    final button = TextButton(
      style: TextButton.styleFrom(
        visualDensity: widget.remoteActions == null
            ? VisualDensity.compact
            : VisualDensity.standard,
        minimumSize: Size(0, widget.remoteActions == null ? 28 : 48),
        padding: EdgeInsets.zero,
        tapTargetSize: widget.remoteActions == null
            ? MaterialTapTargetSize.shrinkWrap
            : MaterialTapTargetSize.padded,
      ),
      onPressed: _canEditSettings ? openSettings : null,
      child: Text(
        model == null
            ? 'Configure $daemon'
            : modelId == null
            ? model
            : '$model · Model $modelId',
      ),
    );
    if (!_canEditSettings) return button;
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      richMessage: WidgetSpan(
        child: TextButton(
          onPressed: openSettings,
          child: Text('Open $daemon settings'),
        ),
      ),
      ignorePointer: false,
      enableTapToDismiss: false,
      exitDuration: const Duration(milliseconds: 400),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(6),
      ),
      child: button,
    );
  }

  Widget _radioPanel(StationMessage? sample) {
    final mobile = widget.remoteActions != null;
    final status = _radioStatus;
    final liveSample = _busy ? sample : null;
    final vfos = <String, StationMessage>{
      for (final vfo
          in (status?['vfos'] as List? ?? const []).whereType<StationMessage>())
        vfo['vfo'] as String: vfo,
    };
    final receiving =
        liveSample?['catVfo'] as String? ?? status?['activeVfo'] as String?;
    final transmit =
        liveSample?['catTxVfo'] as String? ?? status?['txVfo'] as String?;
    if (liveSample?['cat'] case final num hz when receiving != null) {
      vfos[receiving] = {
        'frequencyHz': hz,
        'mode': liveSample?['downlinkMode'],
      };
    }
    if (liveSample?['catTx'] case final num hz when transmit != null) {
      vfos[transmit] = {'frequencyHz': hz, 'mode': liveSample?['uplinkMode']};
    }
    final portUnavailable = _rigctldConnected == false;
    final error = portUnavailable ? 'rigctld unavailable' : _radioError;
    final split = liveSample?['catTxVfo'] != null && transmit != receiving
        ? true
        : status?['split'] as bool?;
    String label(String name) => switch (name) {
      'VFOA' => 'VFO A',
      'VFOB' => 'VFO B',
      _ => name,
    };
    String modeLabel(String name) => switch (vfos[name]?['mode']) {
      final String mode => ' · $mode',
      _ => '',
    };
    return _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const _Heading('Radio'),
          if (error != null) ...[
            if (mobile)
              Text(error, style: const TextStyle(color: _hardwareError))
            else
              Tooltip(
                message: error,
                child: Text(
                  portUnavailable ? error : 'Radio CAT not responding',
                  style: const TextStyle(color: _hardwareError),
                ),
              ),
            _configureHardware('rigctld'),
          ] else if (vfos.isEmpty)
            Text(
              mobile && !_stationControlAllowed
                  ? 'Take control to read radio settings.'
                  : 'Reading radio settings…',
              style: const TextStyle(color: _muted),
            )
          else ...[
            if (status?['model'] case final String model)
              _configureHardware(
                'rigctld',
                model: model,
                modelId: status?['modelId'] as int?,
              ),
            for (final name in [...vfos.keys]..sort())
              Text(
                '${label(name)} · ${_frequency(vfos[name]?['frequencyHz'] as num?)}'
                '${modeLabel(name)}'
                '${receiving == name ? ' · RX' : ''}'
                '${split == true && transmit == name ? ' · TX' : ''}',
              ),
            if (split != null)
              Text(
                'Split · ${split ? 'On' : 'Off'}',
                style: const TextStyle(color: _muted),
              ),
            if (!_busy && status?['transmitting'] == true)
              const Text(
                'Transmitting',
                style: TextStyle(color: _hardwareError),
              ),
          ],
        ],
      ),
    );
  }

  Satellite? get _savedSelection =>
      _saved.where((satellite) => satellite.id == _selected?.id).firstOrNull;

  StationMessage? get _selectedOperatingPreset => _savedSelection?.alternatives
      .where((preset) => preset['id'] == _operatingPreset)
      .firstOrNull;

  Future<void> _editTransponder(Satellite satellite) async {
    final presetId = _selectedOperatingPreset?['id'] as String?;
    final saved = _savedSelection ?? satellite;
    final target =
        _field?.transponder(satellite.id, presetId) ??
        _selectedOperatingPreset ??
        {
          'name': saved.name,
          'downlinkHz': saved.downlink,
          'uplinkHz': saved.uplink,
          'downlinkMode': saved.downlinkMode,
          'uplinkMode': saved.uplinkMode,
          'uplinkToneHz': saved.uplinkToneHz,
          'linearTuning': saved.linearTuning,
        };
    final changes = await editFieldTransponder(
      context,
      target['name'] as String? ?? satellite.name,
      target,
    );
    if (!mounted || changes == null || _busy) return;
    _downlink.clear();
    widget.connection.send({
      'command': 'saveTransponder',
      'noradId': satellite.id,
      'name': satellite.name,
      'presetId': presetId,
      'transponder': changes,
    });
  }

  Future<void> _addSatellite() async {
    final target = await addSatellite(
      context,
      _saved.map((row) => row.id).toSet(),
    );
    if (!mounted || !_ready || target == null) return;
    setState(() {
      _error = null;
      _addingSatelliteId = target['noradId'] as int;
    });
    widget.connection.send({'command': 'addSatellite', 'target': target});
  }

  void _satelliteAdded(String? presetId) {
    final satellite = _saved.firstWhere((row) => row.id == _addingSatelliteId);
    setState(() => _addingSatelliteId = null);
    if (!_busy) {
      _openCatalog(_Catalog.saved);
      if (!_savedInGroup.any((row) => row.id == satellite.id)) {
        _changeGroup(_isNoaa(satellite) ? 'noaa' : 'all');
      }
      _select(satellite, presetId: presetId);
    }
    final hidden = _heardFilter([satellite]).isEmpty;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          presetId != null
              ? 'Operating preset added to ${satellite.name}.'
              : hidden
              ? '${satellite.name} saved. Clear Last heard to show it in the list.'
              : '${satellite.name} saved.',
        ),
      ),
    );
  }

  Widget _controls(StationMessage? sample) {
    final cat = sample?['cat'] as num?;
    final catTx = sample?['catTx'] as num?;
    final paused = sample?['catPaused'] == true;
    final single = sample?['singleCatState'] as String?;
    final saved = _savedSelection;
    final presetDownlink = _selectedOperatingPreset?['downlinkHz'] as num?;
    final downlink =
        presetDownlink ??
        (_field == null ? _selected : saved ?? _selected)?.downlink;
    final uplink =
        _selectedOperatingPreset?['uplinkHz'] as num? ??
        (_field == null ? _selected : saved ?? _selected)?.uplink;
    final txVfo = _splitTransmitVfo;
    return _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _Heading('Pass controls'),
          if (sample?['linearDialOffsetHz'] case final num offset)
            Text('Linked dial · ${offset >= 0 ? '+' : ''}${offset.round()} Hz'),
          if (_busy &&
              _phase == 'tracking' &&
              _useRadio &&
              _splitCat &&
              sample?['uplinkCalibrationHz'] is num)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('Uplink trim ${sample!['uplinkCalibrationHz']} Hz'),
                for (final delta in [-100, -10, 10, 100])
                  TextButton(
                    onPressed: () {
                      _trimRequested = true;
                      widget.connection.send({
                        'command': 'adjustLinearUplink',
                        'deltaHz': delta,
                      });
                    },
                    child: Text(delta > 0 ? '+$delta' : '$delta'),
                  ),
              ],
            ),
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
              suffixIcon: _field == null && saved != null
                  ? IconButton(
                      tooltip: 'Edit saved transponder',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.tune, size: 18),
                      onPressed: !_ready || _busy
                          ? null
                          : () => _editTransponder(saved),
                    )
                  : null,
            ),
          ),
          if ((_selectedOperatingPreset == null
                  ? saved?.satnogsId
                  : _selectedOperatingPreset?['satnogsId']) !=
              null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () =>
                    launchUrl(Uri.https('db.satnogs.org', '/transmitters/')),
                child: const Text('SatNOGS DB · CC BY-SA 4.0'),
              ),
            ),
          const SizedBox(height: 3),
          if (_selected case final satellite? when _field != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: !_ready || _busy
                    ? null
                    : () => _editTransponder(satellite),
                icon: const Icon(Icons.tune),
                label: const Text('Edit transponder'),
              ),
            ),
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
            onChanged:
                !_ready || _busy || _field?.hardware.radioConnected == false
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
          if (_field != null && _useRadio && _splitCat)
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('Phone PTT'),
              subtitle: const Text(
                'Use the phone microphone during FM or SSB passes',
              ),
              value: _fieldVoice,
              onChanged: !_ready || _busy
                  ? null
                  : (on) => setState(() => _fieldVoice = on),
            ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            dense: true,
            visualDensity: VisualDensity.compact,
            title: const Text('Rotator'),
            subtitle: _useRotator && !_rotatorCanMove
                ? const Text('Confirm cable position before tracking')
                : null,
            value: _useRotator,
            onChanged:
                !_ready ||
                    _busy ||
                    _savingSettings ||
                    (!_rotatorCanMove && !_useRotator)
                ? null
                : _setUseRotator,
          ),
          const SizedBox(height: 4),
          FilledButton.icon(
            icon: Icon(_busy ? Icons.stop_rounded : Icons.play_arrow_rounded),
            onPressed: _busy
                ? (_phase == 'stopping' ? null : _stop)
                : !_ready ||
                      _savingSettings ||
                      _homing ||
                      _field?.hardware.homing == true ||
                      _selected == null ||
                      (_useRotator && !_rotatorCanMove)
                ? null
                : () => _start(),
            label: Text(_busy ? 'Stop pass' : 'Track live'),
          ),
          const SizedBox(height: 3),
          OutlinedButton.icon(
            onPressed: _canBrowse && _selected != null
                ? () => _showPassPath(_selected!)
                : null,
            icon: const Icon(Icons.timeline, size: 19),
            label: const Text('Preview path'),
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
String _distance(num? value) =>
    value == null || !value.isFinite ? '—' : '${value.round()} km';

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
  bool includeDate = true,
  bool includeSeconds = false,
  bool includeTimeZone = false,
}) {
  final time = DateTime.parse(value).toLocal();
  final clock = _localTime(context, time, includeSeconds: includeSeconds);
  final timestamp = includeDate
      ? '${MaterialLocalizations.of(context).formatShortDate(time)} $clock'
      : clock;
  if (!includeTimeZone) return timestamp;

  final name = time.timeZoneName.trim();
  final words = name.replaceFirst(RegExp(r'^US '), '').split(RegExp(r'\s+'));
  final zone = words.length == 1 ? name : words.map((word) => word[0]).join();
  return '$timestamp $zone';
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
  const _Panel({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    color: _surface,
    clipBehavior: Clip.antiAlias,
    shape: RoundedRectangleBorder(
      side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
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
  Widget build(BuildContext context) => Semantics(
    header: true,
    child: Text(title, style: Theme.of(context).textTheme.titleMedium),
  );
}

class _Status extends StatelessWidget {
  const _Status({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
    decoration: BoxDecoration(
      border: Border.all(color: Theme.of(context).colorScheme.outline),
      borderRadius: BorderRadius.circular(18),
    ),
    child: Text(
      label,
      style: Theme.of(context).textTheme.labelMedium?.copyWith(
        color: Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}

class _Metric extends StatelessWidget {
  const _Metric(
    this.label,
    this.value, {
    this.offline = false,
    this.wrap = false,
  });
  final String label;
  final String value;
  final bool offline;
  final bool wrap;

  @override
  Widget build(BuildContext context) {
    final reading = Text(
      value,
      style: TextStyle(
        color: offline ? _warning : null,
        fontSize: 19,
        fontWeight: FontWeight.w600,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
    final panel = _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(color: _muted, fontSize: 12)),
          const SizedBox(height: 3),
          if (wrap)
            reading
          else
            FittedBox(fit: BoxFit.scaleDown, child: reading),
        ],
      ),
    );
    return offline
        ? Tooltip(message: 'rigctld is unreachable', child: panel)
        : panel;
  }
}

class _ErrorStrip extends StatelessWidget {
  const _ErrorStrip({
    required this.text,
    required this.dismiss,
    this.actions = const [],
  });
  final String text;
  final VoidCallback dismiss;
  final List<Widget> actions;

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
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(text, maxLines: 3, overflow: TextOverflow.ellipsis),
                if (actions.isNotEmpty) Wrap(spacing: 6, children: actions),
              ],
            ),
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
