import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show AppExitResponse, FontFeature;

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, mapEquals, TargetPlatform;
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'amsat_status.dart';
import 'bridge.dart';
import 'catalog_sync_panel.dart';
import 'desktop_panel.dart';
import 'desktop_workspace.dart';
import 'field_hardware_panel.dart';
import 'field_transponder_dialog.dart';
import 'keplerian_sources.dart';
import 'local_station_connection.dart';
import 'operator_reports.dart';
import 'pass_announcement_dialog.dart';
import 'pass_announcements.dart';
import 'pass_path_dialog.dart';
import 'satellite_browser.dart';
import 'satellite_tooltip.dart';
import 'sky_plot.dart';
import 'software_updates.dart';
import 'station_settings.dart';
import 'station_dde.dart';
import 'station_theme.dart';
import 'world_plot.dart';
import 'witmotion_orientation.dart';
import 'witmotion_panel.dart';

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
  final flags = {
    for (final argument in arguments.where(
      (value) => value.startsWith('--') && value.contains('='),
    ))
      argument.substring(0, argument.indexOf('=')): argument.substring(
        argument.indexOf('=') + 1,
      ),
  };
  final noradId = int.tryParse(flags['--queue-split-cat'] ?? '');
  final navigator = GlobalKey<NavigatorState>();
  runApp(
    StartupUpdateCheck(
      navigator: () => navigator.currentState,
      child: StationApp(
        navigatorKey: navigator,
        connection: ProcessStationConnection(
          projectDirectory: arguments
              .where((value) => !value.startsWith('--'))
              .firstOrNull,
        ),
        desktopCatRequest: noradId == null || noradId <= 0
            ? null
            : (noradId: noradId, logPath: flags['--cat-display-log']),
      ),
    ),
  );
}

const stationBackgroundChannel = MethodChannel('satellite_station/background');
typedef DesktopCatRequest = ({int noradId, String? logPath});

class StationApp extends StatelessWidget {
  const StationApp({
    super.key,
    required this.connection,
    this.navigatorKey,
    this.remoteActions,
    this.androidBackground = false,
    this.desktopCatRequest,
  });

  final StationConnection connection;
  final GlobalKey<NavigatorState>? navigatorKey;
  final Widget? remoteActions;
  final bool androidBackground;
  final DesktopCatRequest? desktopCatRequest;

  @override
  Widget build(BuildContext context) => MaterialApp(
    navigatorKey: navigatorKey,
    title: stationAppName,
    debugShowCheckedModeBanner: false,
    theme: stationTheme(),
    highContrastTheme: stationTheme(highContrast: true),
    home: StationScreen(
      connection: connection,
      remoteActions: remoteActions,
      androidBackground: androidBackground,
      desktopCatRequest: desktopCatRequest,
    ),
  );
}

enum _MobileTab { pass, satellites, map, station }

typedef _RadioReadings = ({
  Map<String, StationMessage> vfos,
  String? receiving,
  String? transmit,
  bool? split,
  String? error,
});

class StationScreen extends StatefulWidget {
  const StationScreen({
    super.key,
    required this.connection,
    this.remoteActions,
    this.androidBackground = false,
    this.desktopCatRequest,
  });

  final StationConnection connection;
  final Widget? remoteActions;
  final bool androidBackground;
  final DesktopCatRequest? desktopCatRequest;

  @override
  State<StationScreen> createState() => _StationScreenState();
}

class _StationScreenState extends State<StationScreen> {
  bool _desktopCatStarted = false;
  String? _lastCatDisplaySample;
  String? _catDisplayLogPath;
  Future<void> _catDisplayWrites = Future.value();
  LocalStationConnection? get _field => switch (widget.connection) {
    final LocalStationConnection connection => connection,
    _ => null,
  };
  _MobileTab _mobileTab = _MobileTab.pass;
  DesktopLayout _desktopLayout = const DesktopLayout();
  final _desktopScroll = ScrollController();
  final _catalogDockArea = GlobalKey();
  CatalogSide? _catalogDragSide;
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
  late final _browser = SatelliteBrowser(
    (message) => widget.connection.send(message),
  );
  String? _operatingPreset;
  Satellite? _runningSatellite;
  bool _selectionChangedDuringPass = false;
  StationMessage? _sample;
  StationMessage? _preview;
  String? _previewError;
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
  bool _switchPreferencesLoaded = false;
  final _announcementRules = <int, PassAnnouncementRule>{};
  final _announcementSchedule = PassAnnouncementSchedule();
  List<AnnouncementPass> _announcementPasses = const [];
  DateTime? _announcementRefreshAt;
  int _announcementRequest = 0;
  final _kepsTimes = <String, ({String? downloadedAt, String? refreshAt})>{};
  final _kepsRetries = <String, String>{};
  int _kepsRequest = 0;
  String? _kepsRefreshProvider;
  String? _kepsError;
  String get _kepsProvider {
    final names = keplerianSourceNames(_customKeplerianSources);
    if (_field != null) {
      return {
        if (_browser.group == 'noaa') 'CelesTrak',
        for (final source in _keplerianSources) names[source] ?? source,
      }.join(' + ');
    }
    if (_browser.group == 'noaa' && _source == 'amsat') return 'SatNOGS';
    return [
      if (_browser.group == 'noaa') 'SatNOGS',
      for (final source in _keplerianSources) names[source] ?? source,
    ].join(' + ');
  }

  bool _receiveCatEnabled = false;
  bool get _useRadio =>
      _receiveCatEnabled && _field?.hardware.radioConnected != false;
  final _orientationSensor = WitMotionSensor();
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
    unawaited(_loadSwitchPreferences());
    _passTimer = Timer.periodic(const Duration(seconds: 1), _passTick);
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

  Future<void> _loadSwitchPreferences() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _browser.restoreFilters(
          includeVisible: preferences.getBool('showVisibleInUpcoming') ?? false,
          modeNames:
              preferences.getStringList('satelliteModeFilters') ??
              [
                if (preferences.getString('satelliteModeFilter')
                    case final String legacyMode)
                  legacyMode,
              ],
        );
        _receiveCatEnabled = preferences.getBool('receiveCatEnabled') ?? false;
        _desktopLayout = DesktopLayout.restore(
          preferences.getString(DesktopLayout.preference),
          preferences.getStringList('desktopPanelOrder'),
        );
        for (final key in preferences.getKeys()) {
          if (!key.startsWith(announcementPreferencePrefix)) continue;
          final id = int.tryParse(
            key.substring(announcementPreferencePrefix.length),
          );
          final rule = PassAnnouncementRule.decode(preferences.getString(key));
          if (id != null && rule != null) _announcementRules[id] = rule;
        }
      });
      if (_canBrowse) _browser.requestIncludedVisibility(_catalogQuery);
    } on Exception {
      // A device with unavailable preference storage can still track passes.
    } finally {
      if (mounted) {
        setState(() => _switchPreferencesLoaded = true);
        _startRequestedDesktopCat();
      }
    }
  }

  Future<void> _persistSwitch(String key, bool enabled) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      if (await preferences.setBool(key, enabled)) return;
    } on Exception {
      // Surface a failed write even though the switch works for this session.
    }
    if (mounted) setState(() => _error = 'Could not save this preference.');
  }

  Future<void> _editAnnouncements(Satellite satellite) async {
    final id = satellite.id;
    final rule = await editPassAnnouncements(
      context,
      satellite.name,
      _announcementRules[id] ?? const PassAnnouncementRule(),
    );
    if (rule == null || !mounted) return;
    if (rule.enabled &&
        _announcementRules[id]?.enabled != true &&
        _announcementRules.values.where((item) => item.enabled).length >= 30) {
      setState(
        () => _error = 'Choose at most 30 satellites for announcements.',
      );
      return;
    }
    setState(() => _announcementRules[id] = rule);
    _announcementRefreshAt = null;
    _announcementRequest++;
    try {
      final preferences = await SharedPreferences.getInstance();
      if (await preferences.setString(
        '$announcementPreferencePrefix$id',
        rule.encode(),
      ))
        return;
    } on Exception {
      // The updated rule still applies for the current session.
    }
    if (mounted)
      setState(() => _error = 'Could not save satellite announcements.');
  }

  void _tickAnnouncements(DateTime now) {
    if (_canBrowse && !(_announcementRefreshAt?.isAfter(now) ?? false)) {
      final ids = _announcementRules.entries
          .where((entry) => entry.value.enabled)
          .map((entry) => entry.key)
          .toList();
      if (ids.isNotEmpty) {
        _announcementRefreshAt = now.add(const Duration(minutes: 1));
        widget.connection.send({
          'command': 'announcementSchedule',
          'requestId': ++_announcementRequest,
          'source': _source,
          'minimumElevation': _minimumElevation,
          'satelliteIds': ids,
        });
      }
    }
    final live = !_replayPass && _busy ? _runningSatellite : null;
    if (_activePass case final forecast? when live != null) {
      final rule = _announcementRules[live.id];
      if (rule != null && _phase == 'waiting') {
        final pass = (
          id: live.id,
          name: _name ?? live.name,
          aos: DateTime.tryParse(forecast['aosAt'] as String? ?? ''),
          los: DateTime.tryParse(forecast['losAt'] as String? ?? ''),
        );
        for (final text in _announcementSchedule.due(
          now,
          pass,
          rule,
          liveBoundaries: true,
        )) {
          unawaited(announcePass(text));
        }
      }
    }
    for (final pass in _announcementPasses) {
      final rule = _announcementRules[pass.id];
      if (rule == null || live?.id == pass.id) continue;
      for (final text in _announcementSchedule.due(now, pass, rule)) {
        unawaited(announcePass(text));
      }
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
    _desktopScroll.dispose();
    _downlink.dispose();
    _orientationSensor.dispose();
    super.dispose();
  }

  void _fieldChanged() {
    if (!mounted) return;
    setState(() {
      if (!_busy && _field?.hardware.canPoint == false) _useRotator = false;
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
    if (event['type'] == 'announcementSchedule' ||
        (event['type'] == 'error' &&
            event['operation'] == 'announcementSchedule')) {
      if (event['requestId'] != _announcementRequest) return;
      if (event['rows'] case final List<dynamic> rows) {
        _announcementPasses = [
          for (final row in rows)
            if (row case {
              'noradId': final int id,
              'satellite': final String name,
            })
              (
                id: id,
                name: name,
                aos: DateTime.tryParse(row['aos'] as String? ?? ''),
                los: DateTime.tryParse(row['los'] as String? ?? ''),
              ),
        ];
        _announcementRefreshAt = DateTime.now().add(const Duration(minutes: 5));
      }
      return;
    }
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
      final id = _runningSatellite?.id;
      if (_busy &&
          !_replayPass &&
          _phase != 'stopping' &&
          name != null &&
          id != null) {
        final rule = _announcementRules[id] ?? const PassAnnouncementRule();
        final boundary = event['boundary'];
        final eventType = switch (boundary) {
          'aos' when rule.aos => PassAnnouncement.aos,
          'los' when rule.los => PassAnnouncement.los,
          _ => null,
        };
        if (eventType != null) {
          final at =
              DateTime.tryParse(
                _activePass?['${boundary}At'] as String? ?? '',
              ) ??
              DateTime.now();
          final text = _announcementSchedule.message(id, name, eventType, at);
          if (text != null) unawaited(announcePass(text));
        }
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
              _browser.suspend();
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
          _browser.readInitialCatalog(event);
          refreshPreview = _canBrowse && _browser.selected != null;
          refreshRotator = _ready;
          refreshRadio = _ready;
          readKepsStatus = _canBrowse;
          refreshCatalog = _canBrowse && _browser.browsesPredictions;
        case 'savedSatellites':
          if (_browser.updateSaved(event, passActive: _busy)) {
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
          final previousMinimum = _minimumElevation;
          _applyStationSettings(event['settings'] as StationMessage);
          if (previousMinimum != _minimumElevation ||
              previousProvider != _kepsProvider ||
              _customKeplerianSources.isNotEmpty) {
            _resetAnnouncementPredictions();
          }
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
          refreshPreview = _browser.selected != null;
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
            refreshPreview = _canBrowse && _browser.selected != null;
            refreshCatalog = _canBrowse && _browser.browsesPredictions;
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
            refreshPreview = !_busy && _browser.selected != null;
            refreshCatalog = _browser.browsesPredictions;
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
          _browser.readPrediction(event, CatalogTab.visible, DateTime.now());
        case 'upcoming':
          _browser.readPrediction(event, CatalogTab.upcoming, DateTime.now());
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
          _catDisplayLogPath = null;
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
            refreshPreview = _browser.selected != null;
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
            _browser.readPredictionError(
              event,
              operation == 'visible' ? CatalogTab.visible : CatalogTab.upcoming,
              DateTime.now(),
            );
            break;
          }
          _error = event['message'] as String?;
          if (operation == 'stop' && _busy && _phase == 'stopping') {
            _phase = 'tracking';
          }
          if (operation == 'live' || operation == 'replay') {
            _busy = false;
            _priorityRunning = false;
          }
          if (operation == 'startup') {
            _ready = false;
            _viewOnlyBrowseReady = false;
            _savingSettings = false;
            _busy = false;
            _browser.suspend();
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
    if (refreshPreview) _loadPreview(_browser.selected);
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
        (event['type'] == 'stationSettings' && _browser.browsesPredictions)) {
      _openCatalog(_browser.tab);
    } else {
      _browser.requestIncludedVisibility(_catalogQuery);
    }
    if (startAmsat) widget.connection.send({'command': 'monitorAmsatStatus'});
    if (event['type'] == 'ready') _startRequestedDesktopCat();
  }

  void _startRequestedDesktopCat() {
    final request = widget.desktopCatRequest;
    if (request == null ||
        _desktopCatStarted ||
        !_ready ||
        !_switchPreferencesLoaded ||
        _busy ||
        _homing ||
        widget.remoteActions != null)
      return;
    _desktopCatStarted = true;
    final satellite = _browser.saved
        .where((item) => item.id == request.noradId)
        .firstOrNull;
    if (satellite == null) {
      setState(
        () =>
            _error = 'Save NORAD ${request.noradId} before queuing Split CAT.',
      );
      return;
    }
    _select(satellite);
    setState(() {
      _receiveCatEnabled = true;
      _catMode = 'split';
      _useRotator = false;
      _catDisplayLogPath = request.logPath;
    });
    _start(withoutRotator: true, pttDisabled: true);
  }

  void _logCatDisplay(
    StationMessage? sample,
    ({String label, String value})? receive,
    ({String label, String value})? transmit,
  ) {
    final path = _catDisplayLogPath;
    final at = sample?['at'];
    if (path == null ||
        !_busy ||
        at is! String ||
        at == _lastCatDisplaySample ||
        sample?['cat'] is! num ||
        sample?['catTx'] is! num ||
        receive == null ||
        transmit == null ||
        receive.value == '—' ||
        transmit.value == '—')
      return;
    _lastCatDisplaySample = at;
    final entry = jsonEncode({
      'at': at,
      'satellite': _runningSatellite?.id,
      'phase': _phase,
      'aosAt': _activePass?['aosAt'],
      'losAt': _activePass?['losAt'],
      'rxLabel': receive.label,
      'rxDisplay': receive.value,
      'txLabel': transmit.label,
      'txDisplay': transmit.value,
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _catDisplayWrites = _catDisplayWrites
          .then((_) async {
            await File(path).writeAsString('$entry\n', mode: FileMode.append);
          })
          .catchError((Object error) {
            if (!mounted || _catDisplayLogPath != path) return;
            setState(() {
              _catDisplayLogPath = null;
              _notice = 'Could not save the CAT display log. $error';
            });
          });
    });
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
    _resetAnnouncementPredictions();
    _browser.observerChanged();
    _preview = null;
    _previewError = null;
    _sample = null;
    _trail = const [];
    _activePass = null;
    _name = null;
  }

  void _resetAnnouncementPredictions() {
    _announcementPasses = const [];
    _announcementRefreshAt = null;
    _announcementRequest++;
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

  void _changeGroup(String? group) {
    if (group == null || group == _browser.group) return;
    final previousProvider = _kepsProvider;
    setState(() => _browser.changeGroup(group));
    if (previousProvider != _kepsProvider) _requestKepsStatus();
    _select(null);
    _openCatalog(_browser.tab);
  }

  void _requestKepsStatus() {
    if (!_canBrowse) return;
    if (_kepsError != null) setState(() => _kepsError = null);
    widget.connection.send({
      'command': 'orbitStatus',
      'source': _source,
      'group': _browser.group,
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
      'group': _browser.group,
      if (automatic) 'automatic': true,
    });
  }

  StationMessage get _catalogQuery => {
    'source': _source,
    'minimumElevation': _minimumElevation,
    'useRotator': _useRotator,
  };

  void _openCatalog(CatalogTab tab) {
    if (!_canBrowse) return;
    _passClock.value = DateTime.now();
    setState(() {
      _browser.open(tab);
      if (!_busy) _error = null;
    });
    if (_browser.browsesPredictions) _browser.request(_catalogQuery);
  }

  void _passTick(Timer timer) {
    final now = DateTime.now();
    final previous = _passClock.value;
    _passClock.value = now;
    _tickAnnouncements(now);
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
    if (_browser.heardFilterExpired(_amsat, previous, now)) {
      setState(() {});
    }
    if (_canBrowse && _kepsRefreshProvider == null) {
      _browser.refreshDue(now, _catalogQuery);
    }
  }

  void _select(
    Satellite? satellite, {
    String? presetId,
    bool fromCatalog = false,
  }) {
    final currentPreset = _browser.selected?.id == satellite?.id
        ? _operatingPreset
        : null;
    final nextPreset = fromCatalog && satellite != null
        ? _browser.preferredPreset(
            satellite,
            currentPreset: currentPreset,
            feed: _amsat,
            now: _passClock.value,
          )
        : presetId ?? currentPreset;
    if (_busy) {
      setState(() {
        _operatingPreset = nextPreset;
        _browser.selected = satellite;
        _selectionChangedDuringPass = true;
        _downlink.clear();
      });
      return;
    }
    setState(() {
      _operatingPreset = nextPreset;
      _browser.selected = satellite;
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
      'group': _browser.group,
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
      'group': _browser.group,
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

  void _start({
    bool demo = false,
    bool priority = false,
    String? priorityAos,
    bool withoutRotator = false,
    bool pttDisabled = false,
  }) {
    if (!_ready || _homing || _field?.hardware.homing == true) return;
    final satellite = _browser.selected;
    if (!demo && satellite == null) return;
    final entered = _downlink.text.trim();
    if (!demo && _useRadio && (_splitCat || _singleCat)) {
      final label = _splitCat ? 'Split CAT' : 'Single-VFO CAT';
      final preset = _selectedOperatingPreset;
      final configured = _field == null
          ? satellite
          : _browser.savedSelection ?? satellite;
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
      _browser.passStarting(DateTime.now());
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
        'group': priority
            ? (_isNoaa(satellite) ? 'noaa' : 'all')
            : _browser.group,
        'minimumElevation': _minimumElevation,
        'source': _source,
        if ((priority ? priorityAos : satellite.aos) case final String startsAt)
          'startsAt': startsAt,
        if (mhz != null) 'downlinkHz': (mhz * 1e6).round(),
        if (_useRadio) ...{'rig': _radio, 'vfo': _vfo},
        if (pttDisabled) 'pttDisabled': true,
        if (_useRadio && _splitCat) ...{
          'splitCat': true,
          'txUpdateIntervalSeconds': _txUpdateSeconds,
          if (_field != null) 'fieldVoice': _fieldVoice,
        },
        if (_useRadio && _singleCat) 'singleCat': true,
        if (!withoutRotator && _useRotator && _rotatorCanMove)
          'rotator': _rotator,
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
    final satellite = _browser.saved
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
        .where((id) => _browser.saved.any((row) => row.id == id))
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
                    for (final satellite in _browser.saved.where(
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
                          '${index + 1}. ${_browser.saved.firstWhere((row) => row.id == id).name}',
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

  Future<void> _saveDesktopLayout(DesktopLayout layout) async {
    setState(() => _desktopLayout = layout);
    try {
      final preferences = await SharedPreferences.getInstance();
      if (await preferences.setString(
        DesktopLayout.preference,
        layout.encode(),
      )) {
        return;
      }
    } on Exception {
      // The layout still applies to the current window.
    }
    if (mounted) setState(() => _error = 'Could not save the panel layout.');
  }

  void _resetPanelLayout() {
    _narrowCatalogOpen = false;
    unawaited(_saveDesktopLayout(const DesktopLayout()));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _desktopScroll.hasClients) _desktopScroll.jumpTo(0);
    });
  }

  Widget _catalogTitleBar() => Tooltip(
    message: 'Drag Satellites to either side',
    child: Draggable<CatalogSide>(
      data: _desktopLayout.catalogSide,
      maxSimultaneousDrags: 1,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      hitTestBehavior: HitTestBehavior.opaque,
      onDragStarted: () =>
          setState(() => _catalogDragSide = _desktopLayout.catalogSide),
      onDragUpdate: (details) {
        final side = _catalogSideAt(details.globalPosition);
        if (side != null && side != _catalogDragSide) {
          setState(() => _catalogDragSide = side);
        }
      },
      onDragEnd: (details) {
        final side = _catalogSideAt(details.offset);
        setState(() => _catalogDragSide = null);
        if (side != null && side != _desktopLayout.catalogSide) {
          unawaited(
            _saveDesktopLayout(_desktopLayout.copyWith(catalogSide: side)),
          );
        }
      },
      feedback: const Material(
        elevation: 5,
        borderRadius: BorderRadius.all(Radius.circular(6)),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Text('Satellites'),
        ),
      ),
      child: MouseRegion(
        cursor: SystemMouseCursors.grab,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(6),
          ),
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: _Heading('Satellites'),
          ),
        ),
      ),
    ),
  );

  CatalogSide? _catalogSideAt(Offset global) {
    final box = _catalogDockArea.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    final local = box.globalToLocal(global);
    // Include the inset around the dashboard so dropping at the window edge works.
    if (!(Offset.zero & box.size).inflate(18).contains(local)) return null;
    return local.dx < box.size.width / 2 ? CatalogSide.left : CatalogSide.right;
  }

  Widget _catalogDockSurface(Widget child) => Stack(
    key: _catalogDockArea,
    fit: StackFit.expand,
    children: [
      child,
      if (_catalogDragSide case final selected?)
        for (final side in CatalogSide.values)
          Positioned(
            top: 0,
            bottom: 0,
            left: side == CatalogSide.left ? 0 : null,
            right: side == CatalogSide.right ? 0 : null,
            child: IgnorePointer(
              child: Container(
                width: 5,
                decoration: BoxDecoration(
                  color: _accent.withValues(alpha: side == selected ? 1 : .28),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),
          ),
    ],
  );

  Widget _operatorMenu() => PopupMenuButton<String>(
    tooltip: 'Operator tools',
    icon: const Icon(Icons.tune_outlined),
    onSelected: (action) {
      if (action == 'reports') {
        showDialog<void>(
          context: context,
          builder: (context) => OperatorReports(
            connection: widget.connection,
            satellite: _browser.selected?.name,
            preview: _sample ?? _preview,
            celestial: _field == null,
            secondGrid: _configuredObserver?['secondGrid'] as String?,
            station: {
              'group': _browser.group,
              'source': _source,
              'minimumElevation': _minimumElevation,
              if (_browser.selected case final satellite?)
                'noradId': satellite.id,
              if (_selectedOperatingPreset?['id'] case final String id)
                'presetId': id,
            },
          ),
        );
      } else if (action == 'priority') {
        unawaited(_configurePriority());
      } else if (action == 'resetPanels') {
        _resetPanelLayout();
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
        value: 'resetPanels',
        enabled: _switchPreferencesLoaded,
        child: const Text('Reset panel layout'),
      ),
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
          _busy ? _name : _browser.selected?.name,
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
    final saved = _browser.saved
        .where((item) => item.id == adjustment.id)
        .firstOrNull;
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
      if (_browser.browsesPredictions) _openCatalog(_browser.tab);
      _loadPreview(_browser.selected);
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
    _browser.heardOnly = values['heardOnly'] == true;
    _browser.heardHours = values['heardHours'] as int? ?? 24;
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
    _loadPreview(_browser.selected);
    if (_browser.browsesPredictions) _openCatalog(_browser.tab);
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
      if (heardOnly != null) _browser.heardOnly = heardOnly;
      if (heardHours != null) _browser.heardHours = heardHours;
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
    final title = switch (_packageInfo) {
      final info? => '$stationAppName ${info.version}',
      null => stationAppName,
    };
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

  Widget _dashboardHeader(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final theme = Theme.of(context);
      final desktop = widget.remoteActions == null;
      final identity = Row(
        children: [
          const Icon(Icons.satellite_alt_outlined, color: _accent, size: 30),
          const SizedBox(width: 12),
          Expanded(
            child: Wrap(
              spacing: 12,
              runSpacing: 2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  stationAppName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (_stationLocation case final location? when desktop)
                  Text(
                    location,
                    key: const ValueKey('header-observer-location'),
                    style: theme.textTheme.bodySmall?.copyWith(color: _muted),
                  ),
              ],
            ),
          ),
        ],
      );
      final reset = _switchPreferencesLoaded ? _resetPanelLayout : null;
      final actions = Wrap(
        spacing: 4,
        runSpacing: 3,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          _Status(label: _status),
          if (widget.connection case final ProcessStationConnection local)
            FilledButton.tonalIcon(
              onPressed: () => _showPairing(local),
              icon: const Icon(Icons.qr_code_2_rounded),
              label: const Text('Phone pairing'),
            ),
          if (desktop) ...[
            _operatorMenu(),
            if (constraints.maxWidth >= 930)
              Tooltip(
                message: 'Reset panel layout',
                child: TextButton.icon(
                  onPressed: reset,
                  icon: const Icon(Icons.restart_alt),
                  label: const Text('Reset layout'),
                ),
              )
            else
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: 'Reset panel layout',
                onPressed: reset,
                icon: const Icon(Icons.restart_alt),
              ),
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: 'Station settings',
              onPressed: _canEditSettings ? _settings : null,
              icon: const Icon(Icons.settings_outlined),
            ),
          ],
        ],
      );
      if (desktop && constraints.maxWidth < 620) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 3,
          children: [identity, actions],
        );
      }
      return Row(
        children: [
          Expanded(child: identity),
          const SizedBox(width: 12),
          actions,
        ],
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    _updateWindowTitle();
    final sample = _sample;
    final dashboard = Scaffold(
      body: SafeArea(
        minimum: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _dashboardHeader(context),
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
                    return _catalogDockSurface(
                      Column(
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
                                ? _catalog(
                                    scrollHeader: true,
                                    titleBar: _catalogTitleBar(),
                                  )
                                : operations,
                          ),
                        ],
                      ),
                    );
                  }
                  final maximumCatalog = math.min(460.0, width - 500);
                  final catalogWidth =
                      (_desktopLayout.catalogWidth ??
                              (width > 1100 ? 284.0 : 256.0))
                          .clamp(212.0, maximumCatalog)
                          .toDouble();
                  final sidebar = SizedBox(
                    key: const ValueKey('desktop-satellite-sidebar'),
                    width: catalogWidth,
                    child: _catalog(
                      titleBar: _catalogTitleBar(),
                      scrollHeader:
                          constraints.maxHeight < 540 ||
                          MediaQuery.textScalerOf(context).scale(12) > 15,
                    ),
                  );
                  final left = _desktopLayout.catalogSide == CatalogSide.left;
                  final divider = Tooltip(
                    key: const ValueKey('desktop-sidebar-divider'),
                    message: 'Resize satellite list',
                    child: MouseRegion(
                      cursor: SystemMouseCursors.resizeLeftRight,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        dragStartBehavior: DragStartBehavior.down,
                        onHorizontalDragUpdate: (event) => setState(() {
                          final current =
                              (_desktopLayout.catalogWidth ?? catalogWidth)
                                  .clamp(212.0, maximumCatalog);
                          final change = left
                              ? event.delta.dx
                              : -event.delta.dx;
                          _desktopLayout = _desktopLayout.copyWith(
                            catalogWidth: (current + change)
                                .clamp(212.0, maximumCatalog)
                                .toDouble(),
                          );
                        }),
                        onHorizontalDragEnd: (_) =>
                            unawaited(_saveDesktopLayout(_desktopLayout)),
                        child: const VerticalDivider(width: 10),
                      ),
                    ),
                  );
                  return _catalogDockSurface(
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (left) ...[sidebar, divider],
                        Expanded(
                          key: const ValueKey('desktop-operations'),
                          child: operations,
                        ),
                        if (!left) ...[divider, sidebar],
                      ],
                    ),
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

  Future<void> _editSatelliteModes() async {
    final draft = {..._browser.modes};
    final modes = await showDialog<Set<SatelliteMode>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          scrollable: true,
          title: const Text('Satellite modes'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final mode in SatelliteMode.values)
                CheckboxListTile(
                  title: Text(mode.label),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: draft.contains(mode),
                  onChanged: (checked) => setDialogState(() {
                    if (checked == true) {
                      draft.add(mode);
                    } else {
                      draft.remove(mode);
                    }
                  }),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, <SatelliteMode>{}),
              child: const Text('Show all'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, draft),
              child: const Text('Apply'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || modes == null) return;
    setState(() => _browser.modes = modes);
    try {
      final preferences = await SharedPreferences.getInstance();
      if (await preferences.setStringList('satelliteModeFilters', [
        for (final mode in SatelliteMode.values)
          if (modes.contains(mode)) mode.name,
      ]))
        return;
    } on Exception {
      // The filter still applies for this session.
    }
    if (mounted) setState(() => _error = 'Could not save the mode filter.');
  }

  Future<void> _editHeardFilter() async {
    final form = GlobalKey<FormState>();
    var hours = _browser.heardHours;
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
              initialValue: '${_browser.heardHours}',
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
            if (_browser.heardOnly)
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

  String _emptyCatalogMessage(bool hadEntries, {required bool hadModeMatches}) {
    if (_browser.scanning) return 'Loading orbital elements…';
    if (hadEntries && !hadModeMatches) {
      return 'No satellites match ${_browser.modeLabel}.';
    }
    if (_browser.heardOnly && _browser.group == 'noaa') {
      return 'AMSAT status does not cover NOAA satellites.';
    }
    if (_browser.heardOnly && hadEntries) {
      final feed = _amsat;
      if (feed == null) return 'Checking AMSAT reports…';
      if (feed.lastHeard == null &&
          _browser.heardHours > AmsatStatusFeed.reportWindow.inHours) {
        return feed.heardFailed
            ? 'AMSAT heard history unavailable.'
            : 'Checking AMSAT heard history…';
      }
      if (feed.heardFailed || (feed.lastHeard == null && feed.failed)) {
        return 'No matching cached AMSAT reports.';
      }
      return 'No satellites reported heard in the last ${_browser.heardHours} h.';
    }
    return switch (_browser.tab) {
      CatalogTab.saved => 'No saved satellites in this group.',
      CatalogTab.visible => 'No satellites above the elevation limit.',
      CatalogTab.upcoming => 'No upcoming passes in the next 24 hours.',
    };
  }

  Widget _catalog({
    bool mobile = false,
    bool scrollHeader = false,
    Widget? titleBar,
  }) {
    final catalog = _browser.rowsForTab(_amsat, _passClock.value);
    final list = catalog.rows;
    final visibleCount = catalog.visibleCount;
    final keps = _kepsTimes[_kepsProvider];
    final kepsDownload = keps?.downloadedAt;
    final kepsRefresh = _nextKepsRefresh;
    const kepsStyle = TextStyle(color: _muted, fontSize: 11);
    Widget row(BuildContext context, int index) {
      final satellite = list[index];
      final visible =
          _browser.tab == CatalogTab.visible || index < visibleCount;
      final matches = _browser.matchedModes(satellite);
      final tile = ListTile(
        dense: !mobile,
        isThreeLine: satellite.peakElevation != null,
        visualDensity: mobile ? VisualDensity.standard : VisualDensity.compact,
        minVerticalPadding: 3,
        selected: _browser.isSelected(satellite),
        selectedTileColor: _accent.withValues(alpha: .08),
        selectedColor: _accent,
        title: Row(
          children: [
            Expanded(
              child: _satelliteTooltip(
                satellite.name,
                Text(
                  satellite.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            if (matches.isNotEmpty)
              _catalogInfoIcon(
                Icons.tune,
                'Matched modes · ${matches.map((mode) => mode.label).join(', ')}',
              ),
            if (_browser.tab == CatalogTab.upcoming && satellite.id == 25544)
              _issModes(iconOnly: true)
            else if (_browser.group != 'noaa' && !_isNoaa(satellite))
              _amsatStatus(satellite, iconOnly: true),
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _catalogSubtitle(satellite, visible: visible),
            if (satellite.id == 25544 && matches.contains(SatelliteMode.aprs))
              ValueListenableBuilder<DateTime>(
                valueListenable: _passClock,
                builder: (context, now, child) {
                  final aprs = _browser.issAprsChoice(
                    satellite,
                    feed: _amsat,
                    now: now,
                  );
                  if (aprs == null) return const SizedBox.shrink();
                  final frequency = aprs.downlinkHz == null
                      ? ''
                      : ' · ${_frequency(aprs.downlinkHz)}';
                  final lastHeard = aprs.lastHeardAt;
                  final heard = lastHeard == null
                      ? 'No AMSAT heard report'
                      : 'AMSAT last heard ${_localTimestamp(context, lastHeard.toIso8601String(), includeTimeZone: true)}';
                  return Text(
                    'Auto preset · ${aprs.label}$frequency'
                    '${aprs.isFallback ? ' (fallback)' : ''} · $heard',
                    style: const TextStyle(color: _accent),
                  );
                },
              ),
          ],
        ),
        trailing: satellite.elevation == null
            ? null
            : Text(_degrees(satellite.elevation)),
        onTap: () {
          _select(satellite, fromCatalog: true);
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
          final filter = _browser.group != 'noaa'
              ? Tooltip(
                  message: 'Filter by the latest AMSAT Heard report',
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.filter_list, size: 17),
                    label: Text(
                      _browser.heardOnly
                          ? 'Heard · ${_browser.heardHours} h'
                          : 'Last heard',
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
          final add = IconButton(
            tooltip: 'Add satellite',
            onPressed: _ready && _addingSatelliteId == null
                ? _addSatellite
                : null,
            icon: const Icon(Icons.add),
          );
          if (titleBar != null) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                titleBar,
                Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [add, if (filter != null) filter],
                ),
              ],
            );
          }
          final wrapFilter =
              constraints.maxWidth <
              MediaQuery.textScalerOf(context).scale(245);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Expanded(child: _Heading('Satellites')),
                  add,
                  if (!wrapFilter && filter != null) filter,
                ],
              ),
              if (wrapFilter && filter != null) filter,
            ],
          );
        },
      ),
      if (_field case final field?) CatalogSyncPanel(catalog: field.catalog),
      if (_browser.groups.length > 1) ...[
        const SizedBox(height: 5),
        Tooltip(
          message: 'Choose the satellite group shown across all three tabs.',
          child: DropdownButtonFormField<String>(
            initialValue: _browser.group,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'Satellite group',
              isDense: true,
            ),
            items: [
              for (final group in _browser.groups)
                DropdownMenuItem(value: group.id, child: Text(group.name)),
            ],
            onChanged: !_canBrowse ? null : _changeGroup,
          ),
        ),
      ],
      const SizedBox(height: 6),
      SizedBox(
        width: double.infinity,
        child: SegmentedButton<CatalogTab>(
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
            ButtonSegment(
              value: CatalogTab.saved,
              label: Text('Saved'),
              tooltip: 'Browse your saved satellites and transponder presets.',
            ),
            ButtonSegment(
              value: CatalogTab.visible,
              label: Text('Visible now'),
              tooltip: 'Show satellites above the tracking elevation limit.',
            ),
            ButtonSegment(
              value: CatalogTab.upcoming,
              label: Text('Upcoming AOS'),
              tooltip:
                  'See when satellites will rise above the tracking elevation limit.',
            ),
          ],
          selected: {_browser.tab},
          onSelectionChanged: !_canBrowse
              ? null
              : (selection) => _openCatalog(selection.single),
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Tooltip(
          message: 'Satellite modes · ${_browser.modeLabel}',
          child: OutlinedButton.icon(
            key: const ValueKey('satellite-mode-filter'),
            icon: const Icon(Icons.tune, size: 18),
            label: Text(
              _browser.modes.length > 1
                  ? 'Satellite modes · ${_browser.modes.length} selected'
                  : 'Satellite modes · ${_browser.modeLabel}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            onPressed: _switchPreferencesLoaded ? _editSatelliteModes : null,
          ),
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
      if (_browser.tab == CatalogTab.upcoming)
        Tooltip(
          message:
              'Include passes already in progress above the future passes.',
          child: CheckboxListTile(
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: EdgeInsets.zero,
            title: const Text('Show visible satellites'),
            value: _browser.showVisibleInUpcoming,
            onChanged: !_canBrowse || !_switchPreferencesLoaded
                ? null
                : (value) {
                    final enabled = value == true;
                    setState(() => _browser.showVisibleInUpcoming = enabled);
                    unawaited(_persistSwitch('showVisibleInUpcoming', enabled));
                    _openCatalog(CatalogTab.upcoming);
                  },
          ),
        ),
      if (_kepsError case final message?)
        Tooltip(
          message: message,
          child: const Text(
            'Keps refresh failed',
            style: TextStyle(color: _muted, fontSize: 11),
          ),
        ),
      if (_browser.browsesPredictions) ...[
        const SizedBox(height: 4),
        Row(
          children: [
            Expanded(
              child: Text(
                _browser.error ??
                    switch ((_browser.tab, _browser.scanning)) {
                      (CatalogTab.upcoming, true) =>
                        'Predicting acquisition times…',
                      (CatalogTab.upcoming, false) =>
                        'Local time · ${_browser.upcomingMinimum ?? _minimumElevation}° minimum'
                            '${_browser.unavailable == 0 ? '' : '\n${_browser.unavailable} without current orbital elements'}',
                      (_, true) => 'Checking visibility…',
                      _ =>
                        _browser.visibleAt == null
                            ? '$_minimumElevation° minimum'
                            : 'Updated ${_utcLabel(_browser.visibleAt)}',
                    },
                style: const TextStyle(color: _muted, fontSize: 11),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.refresh, size: 19),
              visualDensity: mobile
                  ? VisualDensity.standard
                  : VisualDensity.compact,
              tooltip: _browser.tab == CatalogTab.upcoming
                  ? 'Refresh upcoming passes'
                  : 'Refresh visible satellites',
              onPressed: !_canBrowse || _browser.scanning
                  ? null
                  : () => _openCatalog(_browser.tab),
            ),
          ],
        ),
      ] else
        const SizedBox(height: 5),
      if (_queuedSatellite case final satellite? when mobile || scrollHeader)
        _queuedSatelliteNotice(satellite),
      if (_browser.group != 'noaa')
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
        _emptyCatalogMessage(
          catalog.hadEntries,
          hadModeMatches: catalog.hadModeMatches,
        ),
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
      _busy && _selectionChangedDuringPass ? _browser.selected : null;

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
    final isPartial =
        satellite.peakElevationIsLowerBound || satellite.losBeyondWindow;
    final prefix = isPartial ? '≥' : '';
    final duration = satellite.durationSeconds;
    final countdown = time == null
        ? const Text('LOS beyond 24 h', style: TextStyle(color: _losColor))
        : ValueListenableBuilder(
            valueListenable: _passClock,
            builder: (context, now, child) => Text(
              _passCountdown(time, now, isLos: aos == null),
              style: TextStyle(
                color: aos == null ? _losColor : _accent,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          );
    final times = Wrap(
      spacing: 8,
      runSpacing: 2,
      children: [
        Text(label),
        if (aos != null && duration != null)
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Flexible(child: countdown),
              const SizedBox(width: 8),
              Flexible(
                child: Tooltip(
                  message: 'Predicted time above the tracking elevation limit.',
                  child: Text(
                    'Duration $prefix${_durationLabel(isPartial ? duration.floor() : duration.round())}',
                    style: const TextStyle(color: _muted),
                  ),
                ),
              ),
            ],
          )
        else
          countdown,
      ],
    );
    final peak = satellite.peakElevation;
    if (peak == null) return times;
    final peakText = _degrees(isPartial ? (peak * 10).floor() / 10 : peak);
    final peakAt = isPartial ? null : DateTime.tryParse(satellite.peakAt ?? '');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        times,
        const SizedBox(height: 2),
        ValueListenableBuilder(
          valueListenable: _passClock,
          builder: (context, now, _) => Text(
            'Max elevation $prefix$peakText'
            '${peakAt == null ? '' : ' · ${_localTime(context, peakAt, includeSeconds: true)}'}',
            style: TextStyle(
              color: peakAt != null && now.isBefore(peakAt)
                  ? const Color(0xFF80D987)
                  : _muted,
              fontFeatures: const [FontFeature.tabularFigures()],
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

  Widget _catalogInfoIcon(
    IconData icon,
    String message, {
    Color color = _muted,
  }) => Tooltip(
    message: message,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      child: Icon(icon, size: 16, color: color),
    ),
  );

  Color _catalogAmsatColor(Iterable<String> statuses, {required bool cached}) {
    if (cached) return _muted;
    final statusColors = statuses.map(_amsatStatusColor).toSet();
    if (statusColors.contains(_aosColor)) return _aosColor;
    return statusColors.length == 1 ? statusColors.single : _muted;
  }

  Widget _issModes({bool iconOnly = false}) {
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
          return iconOnly
              ? _catalogInfoIcon(Icons.sensors, '$prefix$message')
              : Text('$prefix$message', style: style);
        }
        final details = [
          for (final mode in modes)
            '${mode.mode} · ${mode.status} · '
                '${_localTimestamp(context, mode.at.toIso8601String(), includeTimeZone: true)}',
        ];
        if (iconOnly) {
          return _catalogInfoIcon(
            Icons.sensors,
            ['ISS modes ($source)', ...details].join('\n'),
            color: _catalogAmsatColor(
              modes.map((mode) => mode.status),
              cached: cached,
            ),
          );
        }
        return Tooltip(
          message: ['Latest reports by service', ...details].join('\n'),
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
    bool iconOnly = false,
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
        if (reports.isEmpty) {
          final label = feed == null
              ? 'Checking for reports…'
              : feed.failed
              ? 'Status unavailable'
              : 'No report in 24 h';
          return iconOnly
              ? _catalogInfoIcon(Icons.sensors, '$prefix$label')
              : Text('$prefix$label', style: const TextStyle(color: _muted));
        }
        String detail(AmsatObservation report) =>
            '${report.displayName} · ${report.status} · '
            'reported ${_localTimestamp(context, report.at.toIso8601String(), includeTimeZone: true)}';
        if (iconOnly) {
          final summary = reports.length == 1
              ? reports.single.status
              : '${reports.length} recent reports';
          return _catalogInfoIcon(
            Icons.sensors,
            ['$prefix$summary', ...reports.map(detail)].join('\n'),
            color: _catalogAmsatColor(
              reports.map((report) => report.status),
              cached: cached,
            ),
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
    final satellite = _busy ? _runningSatellite : _browser.selected;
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
    final acquisition = aos == null ? null : DateTime.parse(aos);
    final duration = acquisition != null && los != null
        ? DateTime.parse(los).difference(acquisition)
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
        final passTime = _replayPass
            ? DateTime.tryParse(_sample?['at'] as String? ?? '') ?? now
            : now;
        final reachedAos =
            acquisition == null || !passTime.isBefore(acquisition);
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
              style: reachedAos ? const TextStyle(color: _losColor) : style,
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
    final displayedSatellite = _busy ? _runningSatellite : _browser.selected;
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
    final previewTime = _browser.tab == CatalogTab.visible
        ? _browser.visibleAt
        : null;
    final markers = <SkyMarker>[];
    if (_browser.tab == CatalogTab.visible) {
      for (final satellite in _browser.visibleRows(_amsat, _passClock.value)) {
        final azimuth = satellite.azimuth;
        final elevation = satellite.elevation;
        if (azimuth == null || elevation == null) continue;
        final selected = satellite.id == _browser.selected?.id;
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
            onSelect: () => _select(satellite, fromCatalog: true),
          ),
        );
      }
    }
    final mobile = mobileConstraints != null;
    final antenna = _antennaError == null ? _antennaPosition : null;
    final radio = _radioReadings(sample);
    ({String label, String value}) radioReading(String? vfo) {
      final reading = radio.error == null ? radio.vfos[vfo] : null;
      final parts = [
        'Radio',
        if (reading != null && vfo != null && vfo != 'Current') _vfoLabel(vfo),
        if (reading?['mode'] case final String mode) mode,
      ];
      return (
        label: parts.join(' · '),
        value: _frequency(reading?['frequencyHz'] as num?),
      );
    }

    final skyHeight = mobileConstraints == null
        ? 245.0
        : math
              .min(
                (mobileConstraints.maxWidth - 28).clamp(200.0, 520.0),
                (mobileConstraints.maxHeight - 100).clamp(180.0, 520.0),
              )
              .toDouble();
    final actualRx = radioReading(radio.receiving);
    final actualTx = radioReading(radio.transmit);
    String? actualMode(String? vfo) =>
        radio.error == null ? (radio.vfos[vfo]?['mode'] as String?) : null;
    _logCatDisplay(sample, actualRx, actualTx);
    final metrics = _PassReadbacks(
      predicted: [
        (value: _degrees(displayed?['azimuthDeg'] as num?), detail: null),
        (value: _degrees(displayed?['elevationDeg'] as num?), detail: null),
        (value: _frequency(displayed?['rxHz'] as num?), detail: receiveMode),
        (value: _frequency(displayed?['txHz'] as num?), detail: transmitMode),
      ],
      measured: [
        (value: _degrees(antenna?.azimuth), detail: null),
        (value: _degrees(antenna?.elevation), detail: null),
        (value: actualRx.value, detail: actualMode(radio.receiving)),
        (value: actualTx.value, detail: actualMode(radio.transmit)),
      ],
      stationAtHome: _antennaAtHome && antenna != null,
      rxTooltip: actualRx.label,
      txTooltip: actualTx.label,
      radioOffline: radio.error != null,
      distance: _distance(displayed?['rangeKm'] as num?),
    );
    final repeatsSatellitePoint =
        !mobile &&
        _degrees(mount?['azimuthDeg'] as num?) ==
            _degrees(displayed?['azimuthDeg'] as num?) &&
        _degrees(mount?['elevationDeg'] as num?) ==
            _degrees(displayed?['elevationDeg'] as num?);
    final rotator = _rotatorReadback(repeatsSatellitePoint ? null : mount);
    final radioDetails = _radioReadback(radio);
    final mobileHardware = LayoutBuilder(
      builder: (context, constraints) {
        final left = _Panel(child: rotator);
        final right = _Panel(child: radioDetails);
        if (constraints.maxWidth < 430) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [left, const SizedBox(height: 10), right],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: left),
            const SizedBox(width: 14),
            Expanded(child: right),
          ],
        );
      },
    );
    final summary = _Panel(
      key: const ValueKey('selected-satellite-panel'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: _satelliteTooltip(
                  displayedName,
                  Text(
                    displayedName ?? 'Select a satellite',
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  fallback: displayedSatellite?.name,
                ),
              ),
              if (displayedSatellite case final satellite?
                  when _switchPreferencesLoaded && !_replayPass)
                IconButton(
                  tooltip: 'Pass announcements',
                  constraints: BoxConstraints.tightFor(
                    width: mobile ? 48 : 32,
                    height: mobile ? 48 : 32,
                  ),
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    switch (_announcementRules[satellite.id]?.enabled) {
                      true => Icons.notifications_active_outlined,
                      false => Icons.notifications_off_outlined,
                      null => Icons.notifications_none,
                    },
                    size: 19,
                  ),
                  onPressed: () => _editAnnouncements(satellite),
                ),
            ],
          ),
          const SizedBox(height: 4),
          if (_celestialBody == null) _passSummary(prominent: mobile),
          if (_queuedSatellite case final satellite?) ...[
            const SizedBox(height: 3),
            _queuedSatelliteNotice(satellite),
          ],
          if (_browser.selected case final satellite?
              when _field != null && !_busy)
            Align(
              alignment: Alignment.centerRight,
              child: IconButton(
                tooltip: _browser.saved.any((saved) => saved.id == satellite.id)
                    ? 'Remove from saved satellites'
                    : 'Save satellite',
                icon: Icon(
                  _browser.saved.any((saved) => saved.id == satellite.id)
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
          const SizedBox(height: 6),
          metrics,
        ],
      ),
    );
    Widget chart({bool fillHeight = false}) => _Panel(
      key: const ValueKey('pass-map-panel'),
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
                  ButtonSegment(
                    value: 'sky',
                    label: Text('Sky plot'),
                    tooltip: 'Show azimuth and elevation from your station.',
                  ),
                  ButtonSegment(
                    value: 'world',
                    label: Text('World map'),
                    tooltip: 'Show the ground track and satellite footprint.',
                  ),
                ],
                selected: {_plot},
                onSelectionChanged: (selected) =>
                    _saveDisplayPreferences(plot: selected.single),
              ),
              if (mobile && _plot == 'sky')
                TextButton.icon(
                  onPressed: _canBrowse
                      ? () {
                          _openCatalog(CatalogTab.visible);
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
          Expanded(
            flex: fillHeight ? 1 : 0,
            child: _plot == 'world'
                ? WorldPlot(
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
                    fillHeight: fillHeight,
                    onDisplayChanged: (view, layers, basemap) =>
                        _saveDisplayPreferences(
                          mapView: view,
                          mapLayers: layers,
                          basemap: basemap,
                        ),
                  )
                : SizedBox(
                    height: fillHeight ? null : skyHeight,
                    width: double.infinity,
                    child: SkyPlot(
                      trail: _trail,
                      target: point,
                      markers: markers,
                      markerTargetSize: mobile ? 48 : 24,
                    ),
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
        chart: chart(),
        hardware: switch (_field) {
          final field? => FieldHardwarePanel(
            hardware: field.hardware,
            passActive: _busy,
            orientation: WitMotionPanel(sensor: _orientationSensor),
          ),
          null => mobileHardware,
        },
      );
    }
    Widget scrollWhenResized(Widget child, double? height) => height == null
        ? child
        : SingleChildScrollView(
            primary: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: height),
              child: child,
            ),
          );
    return DesktopWorkspace(
      layout: _desktopLayout,
      onLayoutChanged: (layout) => unawaited(_saveDesktopLayout(layout)),
      scrollController: _desktopScroll,
      panels: {
        DesktopPanel.satellite: (height) => scrollWhenResized(summary, height),
        DesktopPanel.map: (height) => chart(fillHeight: height != null),
        DesktopPanel.controls: (height) => scrollWhenResized(
          KeyedSubtree(
            key: const ValueKey('desktop-controls-panel'),
            child: controls,
          ),
          height,
        ),
        DesktopPanel.rotator: (height) => scrollWhenResized(
          _Panel(key: const ValueKey('desktop-rotator-panel'), child: rotator),
          height,
        ),
        DesktopPanel.radio: (height) => scrollWhenResized(
          _Panel(
            key: const ValueKey('desktop-radio-panel'),
            child: radioDetails,
          ),
          height,
        ),
      },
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

  Widget _rotatorReadback(StationMessage? target) {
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (mobile)
          const _Heading('Antenna rotator')
        else
          Align(
            alignment: Alignment.centerRight,
            child: Tooltip(
              message: _homing
                  ? 'Stop the current return-home move.'
                  : _antennaAtHome
                  ? 'The antenna is at its configured home position.'
                  : 'Move the antenna to its configured home position.',
              child: TextButton(
                style: buttonStyle,
                onPressed: canReturnHome ? _returnHome : null,
                child: Text(_homing ? 'Stop homing' : 'Return Home'),
              ),
            ),
          ),
        if (_rotatorIdentity case (model: final name, id: final id))
          _configureHardware('rotctld', model: name, modelId: id),
        if (antenna != null) ...[
          if (mobile)
            Text(
              'Antenna position · ${_degrees(antenna.azimuth)} az, ${_degrees(antenna.elevation)} el'
              '${_antennaAtHome ? ' · Home' : ''}',
              style: const TextStyle(color: _accent),
            ),
        ] else if (mobile && _antennaError != null)
          Text(
            'Antenna position unavailable. $_antennaError',
            style: const TextStyle(color: _hardwareError),
          )
        else if (_antennaError case final error?) ...[
          const Text(
            'Antenna position unavailable',
            style: TextStyle(color: _hardwareError),
          ),
          Text(error, style: const TextStyle(color: _muted)),
        ] else if (viewOnly)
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
        WitMotionPanel(sensor: _orientationSensor, compact: !mobile),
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
            if (!mobile && _busy && antenna != null)
              const Text(
                'Confirm the cable reference when the pass ends.',
                style: TextStyle(color: _muted),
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

  _RadioReadings _radioReadings(StationMessage? sample) {
    final status = _radioStatus;
    final liveSample = _busy ? sample : null;
    final vfos = <String, StationMessage>{
      for (final vfo
          in (status?['vfos'] as List? ?? const []).whereType<StationMessage>())
        vfo['vfo'] as String: vfo,
    };
    final receiving =
        liveSample?['catVfo'] as String? ??
        status?['activeVfo'] as String? ??
        (vfos.containsKey('Current') ? 'Current' : null);
    final split =
        liveSample?['catTxVfo'] != null && liveSample?['catTxVfo'] != receiving
        ? true
        : status?['split'] as bool?;
    final transmit =
        liveSample?['catTxVfo'] as String? ??
        (split == false ? receiving : status?['txVfo'] as String?);
    if (liveSample?['cat'] case final num hz when receiving != null) {
      vfos[receiving] = {
        'frequencyHz': hz,
        'mode': liveSample?['downlinkMode'],
      };
    }
    if (liveSample?['catTx'] case final num hz when transmit != null) {
      vfos[transmit] = {'frequencyHz': hz, 'mode': liveSample?['uplinkMode']};
    }
    return (
      vfos: vfos,
      receiving:
          liveSample?['catTx'] != null &&
              liveSample?['catTxVfo'] == receiving &&
              liveSample?['singleCatState'] != null
          ? null
          : receiving,
      transmit: transmit,
      split: split,
      error: liveSample?['catRecovering'] == true
          ? 'Reconnecting to rigctld'
          : liveSample?['cat'] != null
          ? null
          : _rigctldConnected == false
          ? 'rigctld unavailable'
          : _radioError,
    );
  }

  Widget _radioReadback(_RadioReadings radio) {
    final mobile = widget.remoteActions != null;
    final status = _radioStatus;
    final (
      vfos: vfos,
      receiving: receiving,
      transmit: transmit,
      split: split,
      error: error,
    ) = radio;
    final portUnavailable = _rigctldConnected == false;
    String modeLabel(String name) => switch (vfos[name]?['mode']) {
      final String mode => ' · $mode',
      _ => '',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (mobile) const _Heading('Radio'),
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
            if (mobile || (name != receiving && name != transmit))
              Text(
                '${_vfoLabel(name)} · ${_frequency(vfos[name]?['frequencyHz'] as num?)}'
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
            const Text('Transmitting', style: TextStyle(color: _hardwareError)),
        ],
      ],
    );
  }

  StationMessage? get _selectedOperatingPreset => _browser
      .savedSelection
      ?.alternatives
      .where((preset) => preset['id'] == _operatingPreset)
      .firstOrNull;

  Future<void> _editTransponder(Satellite satellite) async {
    final presetId = _selectedOperatingPreset?['id'] as String?;
    final saved = _browser.savedSelection ?? satellite;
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
      _browser.saved.map((row) => row.id).toSet(),
    );
    if (!mounted || !_ready || target == null) return;
    setState(() {
      _error = null;
      _addingSatelliteId = target['noradId'] as int;
    });
    widget.connection.send({'command': 'addSatellite', 'target': target});
  }

  void _satelliteAdded(String? presetId) {
    final satellite = _browser.saved.firstWhere(
      (row) => row.id == _addingSatelliteId,
    );
    setState(() => _addingSatelliteId = null);
    if (!_busy) {
      _openCatalog(CatalogTab.saved);
      if (!_browser.savedInGroup.any((row) => row.id == satellite.id)) {
        _changeGroup(_isNoaa(satellite) ? 'noaa' : 'all');
      }
      _select(satellite, presetId: presetId);
    }
    final hidden = !_browser.isHeard(satellite, _amsat, _passClock.value);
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
    final showCatInStation =
        widget.remoteActions == null &&
        _busy &&
        _rigctldConnected != false &&
        _radioError == null;
    final showRxHere =
        cat != null && !(showCatInStation && sample?['catVfo'] is String);
    final showTxInStation =
        catTx != null && showCatInStation && sample?['catTxVfo'] is String;
    final paused = sample?['catPaused'] == true;
    final single = sample?['singleCatState'] as String?;
    final saved = _browser.savedSelection;
    final presetDownlink = _selectedOperatingPreset?['downlinkHz'] as num?;
    final downlink =
        presetDownlink ??
        (_field == null ? _browser.selected : saved ?? _browser.selected)
            ?.downlink;
    final uplink =
        _selectedOperatingPreset?['uplinkHz'] as num? ??
        (_field == null ? _browser.selected : saved ?? _browser.selected)
            ?.uplink;
    final txVfo = _splitTransmitVfo;
    final trackBlock = switch ((
      _ready,
      _savingSettings,
      _homing || _field?.hardware.homing == true,
      _browser.selected,
      _useRotator && !_rotatorCanMove,
    )) {
      (false, _, _, _, _) =>
        _stationControlManaged && !_stationControlAllowed
            ? 'Take station control to track live.'
            : 'Waiting for the tracking engine.',
      (_, true, _, _, _) => 'Wait for settings to finish saving.',
      (_, _, true, _, _) => 'Wait for the antenna to finish homing.',
      (_, _, _, null, _) => 'Select a satellite to track.',
      (_, _, _, _, true) =>
        'Confirm the antenna cable position to track with the rotator.',
      _ => null,
    };
    final canTrackWithoutRotator =
        _ready &&
        !_busy &&
        !_savingSettings &&
        !_homing &&
        _field?.hardware.homing != true &&
        _browser.selected != null &&
        _useRotator &&
        !_rotatorCanMove;
    return _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.remoteActions != null) const _Heading('Pass controls'),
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
            Tooltip(
              message:
                  'Load saved frequencies and radio modes for a service such as voice or APRS.',
              child: DropdownButtonFormField<String>(
                key: ValueKey((saved.id, _operatingPreset)),
                initialValue: _selectedOperatingPreset?['id'] as String? ?? '',
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Operating preset',
                ),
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
                          () => _operatingPreset = id?.isEmpty == true
                              ? null
                              : id,
                        );
                        _select(_browser.selected);
                      },
              ),
            ),
          Tooltip(
            message:
                'Enter a receive-frequency override in MHz. Clear it to use the saved preset.',
            child: TextField(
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
          if (_browser.selected case final satellite? when _field != null)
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
          Tooltip(
            message:
                'Automatically tune the radio to the Doppler-corrected receive frequency during Track live.',
            child: SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              dense: true,
              visualDensity: VisualDensity.compact,
              title: const Text('Receive CAT'),
              subtitle: showRxHere
                  ? Text(_frequency(cat))
                  : cat == null && _useRadio && _phase == 'waiting'
                  ? const Text('Waiting for AOS')
                  : _useRadio &&
                        (_rigctldConnected == false || _radioError != null)
                  ? const Text('Radio CAT is unavailable')
                  : _receiveCatEnabled && !_useRadio
                  ? const Text('Connect the radio to use CAT')
                  : null,
              value: _receiveCatEnabled,
              onChanged: !_ready || _busy || !_switchPreferencesLoaded
                  ? null
                  : (on) {
                      setState(() => _receiveCatEnabled = on);
                      unawaited(_persistSwitch('receiveCatEnabled', on));
                    },
            ),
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
            Tooltip(
              message:
                  'Keep separate receive and transmit VFOs Doppler-corrected using the saved frequencies.',
              child: SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                dense: true,
                visualDensity: VisualDensity.compact,
                title: const Text('Split CAT'),
                subtitle: showTxInStation && !paused
                    ? null
                    : Text(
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
                    : (on) =>
                          setState(() => _catMode = on ? 'split' : 'receive'),
              ),
            ),
          if (_field != null && _useRadio && _splitCat)
            Tooltip(
              message:
                  'Allow the phone microphone to send voice audio when you hold PTT during an eligible pass.',
              child: SwitchListTile.adaptive(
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
            ),
          Tooltip(
            message:
                'Point the antenna during Track live once the cable position is confirmed.',
            child: SwitchListTile.adaptive(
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
          ),
          const SizedBox(height: 4),
          Tooltip(
            message: _busy
                ? 'Stop the current pass.'
                : trackBlock ?? 'Join the visible pass or queue the next rise.',
            child: FilledButton.icon(
              icon: Icon(_busy ? Icons.stop_rounded : Icons.play_arrow_rounded),
              onPressed: _busy
                  ? (_phase == 'stopping' ? null : _stop)
                  : trackBlock != null
                  ? null
                  : () => _start(),
              label: Text(_busy ? 'Stop pass' : 'Track live'),
            ),
          ),
          if (!_busy && trackBlock != null)
            Text(trackBlock, style: const TextStyle(color: _muted)),
          if (canTrackWithoutRotator)
            Tooltip(
              message:
                  'Use the enabled tracking controls with the antenna in its current position.',
              child: OutlinedButton(
                onPressed: () => _start(withoutRotator: true),
                child: const Text('Track without rotator'),
              ),
            ),
          const SizedBox(height: 3),
          Tooltip(
            message:
                'See the predicted sky path and ground track for the selected pass.',
            child: OutlinedButton.icon(
              onPressed: _canBrowse && _browser.selected != null
                  ? () => _showPassPath(_browser.selected!)
                  : null,
              icon: const Icon(Icons.timeline, size: 19),
              label: const Text('Preview path'),
            ),
          ),
          const SizedBox(height: 3),
          Tooltip(
            message: 'Replay a historical ISS pass in simulation.',
            child: OutlinedButton.icon(
              onPressed: !_ready || _busy || _savingSettings || _homing
                  ? null
                  : () => _start(demo: true),
              icon: const Icon(Icons.replay, size: 19),
              label: const Text('Demo replay'),
            ),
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
  Widget build(BuildContext context) {
    final badge = Container(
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
    return label == 'Ready'
        ? Tooltip(
            message:
                'The tracking engine is connected and ready to start a pass. '
                'Check the Radio and Antenna rotator panels for hardware status.',
            child: badge,
          )
        : badge;
  }
}

class _PassReadbacks extends StatelessWidget {
  const _PassReadbacks({
    required this.predicted,
    required this.measured,
    required this.stationAtHome,
    required this.rxTooltip,
    required this.txTooltip,
    required this.radioOffline,
    required this.distance,
  });
  final List<({String value, String? detail})> predicted;
  final List<({String value, String? detail})> measured;
  final bool stationAtHome;
  final String rxTooltip;
  final String txTooltip;
  final bool radioOffline;
  final String distance;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final minimumWidth = MediaQuery.textScalerOf(context).scale(360);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = math.max(constraints.maxWidth, minimumWidth);
        final compact = width < 490;
        Widget cell(Widget child) => Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 4 : 8,
            vertical: 5,
          ),
          child: child,
        );
        Widget heading(String label) => cell(
          Text(
            label,
            style: TextStyle(color: _muted, fontSize: compact ? 11 : 12),
          ),
        );
        TableRow values(
          String label,
          List<({String value, String? detail})> readings, {
          bool station = false,
        }) => TableRow(
          decoration: BoxDecoration(
            color: station ? const Color(0xFF193735) : const Color(0xFF203149),
          ),
          children: [
            cell(
              Semantics(
                header: true,
                child: Container(
                  key: ValueKey('pass-row-${label.toLowerCase()}'),
                  padding: EdgeInsets.symmetric(
                    horizontal: compact ? 3 : 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHigh,
                    border: Border.all(color: theme.colorScheme.outlineVariant),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: compact ? 12 : 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (station && stationAtHome)
                        const Text(
                          'Home',
                          style: TextStyle(color: _muted, fontSize: 11),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            for (final (index, data) in readings.indexed)
              cell(
                Builder(
                  builder: (context) {
                    final frequency = index >= 2;
                    final unavailable = radioOffline && frequency;
                    final reading = Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 5,
                      children: [
                        Text(
                          compact && frequency
                              ? data.value.replaceFirst(' MHz', '')
                              : data.value,
                          style: TextStyle(
                            color: unavailable
                                ? _warning
                                : station
                                ? _accent
                                : null,
                            fontSize: compact ? 13 : 15,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        if (data.detail case final mode?)
                          Text(
                            mode,
                            style: const TextStyle(color: _muted, fontSize: 11),
                          ),
                      ],
                    );
                    if (unavailable) {
                      return Tooltip(
                        message: 'Radio CAT readback unavailable',
                        child: reading,
                      );
                    }
                    if (station && frequency && data.value != '—') {
                      return Tooltip(
                        message: index == 2 ? rxTooltip : txTooltip,
                        child: reading,
                      );
                    }
                    return reading;
                  },
                ),
              ),
          ],
        );
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: width,
            child: IntrinsicHeight(
              child: Row(
                key: const ValueKey('pass-readbacks'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    flex: 6,
                    child: Table(
                      columnWidths: const {
                        0: FlexColumnWidth(1.22),
                        1: FlexColumnWidth(.88),
                        2: FlexColumnWidth(.94),
                        3: FlexColumnWidth(1.55),
                        4: FlexColumnWidth(1.55),
                      },
                      border: TableBorder(
                        horizontalInside: BorderSide(
                          color: theme.colorScheme.outlineVariant,
                        ),
                      ),
                      children: [
                        TableRow(
                          children: [
                            const SizedBox.shrink(),
                            heading(compact ? 'Az' : 'Azimuth'),
                            heading(compact ? 'El' : 'Elevation'),
                            heading(compact ? 'RX MHz' : 'RX frequency'),
                            heading(compact ? 'TX MHz' : 'TX frequency'),
                          ],
                        ),
                        values('Satellite', predicted),
                        values('Station', measured, station: true),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        heading('Distance'),
                        Expanded(
                          child: Tooltip(
                            message:
                                'Distance from the observer to the satellite',
                            child: Container(
                              key: const ValueKey('pass-distance'),
                              alignment: Alignment.center,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 3,
                              ),
                              decoration: BoxDecoration(
                                border: Border.all(
                                  color: theme.colorScheme.outlineVariant,
                                ),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                distance,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: compact ? 13 : 15,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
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
