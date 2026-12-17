import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:satellite_observer/satellite_observer.dart';

import 'bridge.dart';
import 'field_catalog.dart';
import 'field_hardware.dart';
import 'local_orbits.dart';
import 'local_amsat_status.dart';
import 'observer_geometry.dart';

const _groups = {
  'all': 'All amateur',
  'fm': 'Amateur FM',
  'linear': 'Amateur linear',
  'noaa': 'NOAA weather',
};
const _fmIds = {
  25544,
  27607,
  61781,
  43017,
  67291,
  40908,
  43678,
  101101,
  101102,
  40931,
  63492,
};
const _linearIds = {44909, 43803, 7530, 39444, 24278};

bool _inGroup(String group, int id, String name) => switch (group) {
  'noaa' => name.toUpperCase().startsWith('NOAA '),
  'fm' =>
    _fmIds.contains(id) ||
        RegExp(r'\bFM\b', caseSensitive: false).hasMatch(name),
  'linear' => _linearIds.contains(id) || name.toLowerCase().contains('linear'),
  _ => !name.toUpperCase().startsWith('NOAA '),
};

class LocalStationConnection implements StationConnection {
  LocalStationConnection({
    required this.hardware,
    Directory? testDirectory,
    FieldCatalog? catalog,
    this.now = _utcNow,
    this.download,
    this.fetchSatelliteStatus = false,
  }) : catalog = catalog ?? FieldCatalog(directory: testDirectory),
       _ownsCatalog = catalog == null;

  final FieldHardware hardware;
  final FieldCatalog catalog;
  final bool _ownsCatalog;
  StreamSubscription<void>? _catalogChanges;
  void Function(int)? _adjustLinearUplink;
  bool _passControlsRadio = false;
  bool _checkingHandoff = false;
  final DateTime Function() now;
  final Future<String> Function(Uri)? download;
  final bool fetchSatelliteStatus;
  LocalAmsatStatus? _satelliteStatus;
  final _events = StreamController<StationMessage>.broadcast();
  static DateTime _utcNow() => DateTime.now().toUtc();
  late final File _profile;
  late final LocalOrbitCache _cache;
  Map<int, StationMessage> get _targets => catalog.targets;
  Set<int> get _saved => catalog.saved;
  StationMessage? _observer;
  StationMessage _preferences = {
    'radioAddress': '',
    'rotatorAddress': '',
    'vfo': 'VFOA',
    'splitTxSeconds': 20,
    'catMode': 'receive',
    'minimumElevation': 5,
    'orbitSource': 'amsat',
    'orbitSources': ['amsat', 'celestrak'],
    'basemap': 'basic',
  };
  Future<void> _saving = Future.value();
  Timer? _preview;
  Timer? _live;
  int _previewGeneration = 0;
  int _liveGeneration = 0;
  bool _closed = false;

  @override
  Stream<StationMessage> get events => _events.stream;

  StationMessage get _settings => {
    if (_observer != null) 'observer': _observer,
    'preferences': _preferences,
  };

  StationMessage? get _location {
    final site = _observer;
    if (site == null) return null;
    final lat = site['latitudeDeg'] as num;
    final lon = site['longitudeDeg'] as num;
    const letters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ';
    final east = math.min(4319, ((lon + 180) * 12).floor());
    final north = math.min(4319, ((lat + 90) * 24).floor());
    return {
      ...site,
      'grid':
          '${letters[east ~/ 240]}${letters[north ~/ 240]}'
          '${east ~/ 24 % 10}${north ~/ 24 % 10}'
          '${letters[east % 24]}${letters[north % 24]}',
    };
  }

  @override
  Future<void> start() async {
    try {
      await catalog.open();
      final directory = await catalog.directory;
      if (fetchSatelliteStatus) _satelliteStatus = LocalAmsatStatus(directory);
      _profile = File.fromUri(directory.uri.resolve('station.json'));
      _cache = download == null
          ? LocalOrbitCache(directory, now: now)
          : LocalOrbitCache(directory, now: now, download: download!);
      if (await _profile.exists()) {
        final data =
            jsonDecode(await _profile.readAsString()) as StationMessage;
        _observer = data['observer'] as StationMessage?;
        _preferences = {
          ..._preferences,
          ...?data['preferences'] as StationMessage?,
          'vfo': 'VFOA',
        };
      }
      if (_closed) return;
      _catalogChanges = catalog.remoteChanges.stream.listen((_) {
        _emit({
          'type': 'savedSatellites',
          ..._savedMessage,
          'catalogChanged': true,
        });
      });
      _emit({
        'type': 'ready',
        ..._savedMessage,
        'location': _location,
        'settings': _settings,
      });
    } catch (error) {
      _emit({'type': 'error', 'operation': 'startup', 'message': '$error'});
    }
  }

  StationMessage get _savedMessage => {
    'satellites': [
      for (final id in _saved)
        if (_targets[id] case final target?) target,
    ],
    'groups': [
      for (final entry in _groups.entries)
        {
          'id': entry.key,
          'name': entry.value,
          'savedIds': [
            for (final id in _saved)
              if (_inGroup(
                entry.key,
                id,
                _targets[id]?['name'] as String? ?? '',
              ))
                id,
          ],
        },
    ],
  };

  void _emit(StationMessage event) {
    if (!_closed) _events.add(event);
  }

  Future<void> _persist() {
    return _saving = _saving.catchError((Object _) {}).then((_) async {
      final temporary = File('${_profile.path}.tmp');
      await temporary.writeAsString(jsonEncode(_settings), flush: true);
      await temporary.rename(_profile.path);
    });
  }

  ({List<LocalOrbitFeed> feeds, String provider}) _feeds(
    StationMessage request,
  ) {
    final source = request['source'] ?? _preferences['orbitSources'];
    final ids = source is String ? [source] : (source as List).cast<String>();
    final noaa = request['group'] == 'noaa';
    final custom = <String, StationMessage>{
      for (final item
          in (_preferences['customOrbitSources'] as List? ?? [])
              .cast<StationMessage>())
        item['id'] as String: item,
    };
    final feeds = <LocalOrbitFeed>[
      if (noaa)
        LocalOrbitFeed(
          'CelesTrak',
          Uri.parse(
            'https://celestrak.org/NORAD/elements/gp.php?GROUP=noaa&FORMAT=json',
          ),
        ),
      for (final id in ids)
        switch (id) {
          'amsat' => LocalOrbitFeed(
            'AMSAT',
            Uri.parse('https://www.amsat.org/tle/current/nasabare.txt'),
          ),
          'celestrak' => LocalOrbitFeed(
            'CelesTrak',
            Uri.parse(
              'https://celestrak.org/NORAD/elements/gp.php?GROUP=amateur&FORMAT=json',
            ),
          ),
          _ => LocalOrbitFeed(
            custom[id]!['name'] as String,
            Uri.parse(custom[id]!['url'] as String),
          ),
        },
    ];
    return (
      feeds: feeds,
      provider: [for (final feed in feeds) feed.name].toSet().join(' + '),
    );
  }

  void _orbitStatus(
    List<LocalOrbitFeed> feeds,
    String provider, {
    DateTime? retry,
  }) {
    final at = _cache.lastDownload(feeds);
    _emit({
      'type': 'orbitStatus',
      'provider': provider,
      'downloadedAt': at?.toIso8601String(),
      'refreshAt': (retry ?? at?.add(localOrbitRefreshInterval))
          ?.toIso8601String(),
    });
  }

  Future<Map<int, LocalElements>> _elements(StationMessage request) async {
    final (feeds: feeds, provider: provider) = _feeds(request);
    await _cache.restore(feeds);
    final cached = newestLocalElements(_cache.records(feeds));
    if (cached.values.any((row) => row.freshAt(now()))) return cached;
    await Future.wait(feeds.map((feed) => _cache.refresh(feed, force: false)));
    _orbitStatus(feeds, provider);
    final elements = newestLocalElements(_cache.records(feeds));
    if (!elements.values.any((row) => row.freshAt(now()))) {
      throw StateError(
        'Connect to the internet to download current Keplerian elements.',
      );
    }
    return elements;
  }

  Observer _site() {
    if (_observer case final observer?) {
      return Observer(
        latitudeDeg: (observer['latitudeDeg'] as num).toDouble(),
        longitudeDeg: (observer['longitudeDeg'] as num).toDouble(),
        altitudeMeters: (observer['heightM'] as num? ?? 0).toDouble(),
      );
    }
    throw StateError('Set your location in Station settings → Observer.');
  }

  LocalElements _targetElements(Map<int, LocalElements> available, int id) {
    final record = available[id];
    if (record != null && record.freshAt(now())) return record;
    throw StateError(
      'No current Keplerian elements for NORAD $id in the selected sources.',
    );
  }

  StationMessage _target(StationMessage request) {
    final saved = _targets[request['noradId']] ?? const {};
    final presets = saved['alternatives'] as List? ?? [];
    final target = request['presetId'] == null
        ? saved
        : presets.cast<StationMessage>().firstWhere(
            (entry) => entry['id'] == request['presetId'],
            orElse: () => saved,
          );
    return {
      ...target,
      if (request['downlinkHz'] case final num rx) ...{
        'downlinkHz': rx,
        'linearTuning': null,
      },
    };
  }

  StationMessage transponder(int noradId, String? presetId) =>
      _target({'noradId': noradId, 'presetId': presetId});

  double _minimum(StationMessage request) =>
      (request['minimumElevation'] as num? ?? 5).toDouble().clamp(0.0, 89.9);

  DateTime _passStart(StationMessage request, DateTime current) =>
      DateTime.tryParse(request['startsAt'] as String? ?? '')?.toUtc() ??
      current;

  StationMessage _observerCoordinates(StationMessage value) {
    final observer = {...?_observer, ...value}..remove('grid');
    if (value.containsKey('secondGrid')) {
      final grid = value['secondGrid'];
      if (grid is! String ||
          (grid.trim().isNotEmpty && gridCenter(grid) == null)) {
        throw StateError('Enter a valid second observer Maidenhead grid.');
      }
      if (grid.trim().isEmpty) {
        observer.remove('secondGrid');
      } else {
        observer['secondGrid'] = grid.trim().toUpperCase();
      }
    }
    if (value['grid'] case final String locator) {
      final center = gridCenter(locator);
      if (center == null) {
        throw StateError('Enter a valid Maidenhead locator.');
      }
      return {
        ...observer,
        'latitudeDeg': center.latitude,
        'longitudeDeg': center.longitude,
        'heightM': observer['heightM'] ?? 0,
      };
    }
    return observer;
  }

  @override
  void send(StationMessage request) => unawaited(_handle(request));

  Future<void> _handle(StationMessage request) async {
    if (_closed) return;
    final operation = request['command'];
    final requestId = request['requestId'];
    try {
      switch (operation) {
        case 'monitorAmsatStatus':
          unawaited(_satelliteStatus?.start(_emit));
        case 'saveStationSettings':
          final changes = request['settings'] as StationMessage;
          if (changes['observer'] case final StationMessage observer) {
            _observer = _observerCoordinates(observer);
          }
          _preferences = {
            ..._preferences,
            ...changes['preferences'] as StationMessage,
            'vfo': 'VFOA',
          };
          await _persist();
          _emit({
            'type': 'stationSettings',
            'settings': _settings,
            'location': _location,
          });
        case 'saveDisplayPreferences':
          final changes = {...request}..remove('command');
          _preferences = {..._preferences, ...changes};
          await _persist();
        case 'toggleSavedSatellite':
          final target = request['target'] as StationMessage;
          final id = target['noradId'] as int;
          await catalog.edit((targets, saved) {
            if (!saved.remove(id)) {
              targets.putIfAbsent(id, () => target);
              saved.add(id);
            }
          });
          _emit({'type': 'savedSatellites', ..._savedMessage});
        case 'addSatellite':
          final target = request['target'] as StationMessage;
          final id = target['noradId'] as int;
          final presetId = await catalog.edit((targets, saved) {
            if (saved.add(id)) {
              targets[id] = target;
              return null;
            }
            final satnogsId = target['satnogsId'];
            if (satnogsId is! String) {
              throw StateError('NORAD $id is already in Saved satellites.');
            }
            final existing = targets[id]!;
            final presets =
                (existing['alternatives'] as List?)?.cast<StationMessage>() ??
                [];
            final presetId = 'satnogs-$satnogsId';
            if (existing['satnogsId'] == satnogsId ||
                presets.any((row) => row['id'] == presetId)) {
              throw StateError('This SatNOGS transmitter is already saved.');
            }
            final preset = {...target, 'id': presetId}..remove('noradId');
            targets[id] = {
              ...existing,
              'alternatives': [...presets, preset],
            };
            return presetId;
          });
          _emit({
            'type': 'savedSatellites',
            ..._savedMessage,
            'addedId': id,
            if (presetId != null) 'addedPresetId': presetId,
          });
        case 'saveTransponder':
          final id = request['noradId'] as int;
          final changes = request['transponder'] as StationMessage;
          await catalog.edit((targets, saved) {
            final existing =
                targets[id] ?? {'noradId': id, 'name': request['name']};
            targets[id] = switch (request['presetId']) {
              final String presetId => {
                ...existing,
                'alternatives': [
                  for (final preset
                      in (existing['alternatives'] as List)
                          .cast<StationMessage>())
                    if (preset['id'] == presetId)
                      {...preset, ...changes}
                    else
                      preset,
                ],
              },
              _ => {...existing, ...changes},
            };
            saved.add(id);
          });
          _emit({'type': 'savedSatellites', ..._savedMessage, 'updatedId': id});
        case 'orbitStatus':
          final (feeds: feeds, provider: provider) = _feeds(request);
          await _cache.restore(feeds);
          _orbitStatus(feeds, provider);
        case 'refreshKeps':
          final (feeds: feeds, provider: provider) = _feeds(request);
          await _cache.restore(feeds);
          final results = await Future.wait(
            feeds.map(
              (feed) =>
                  _cache.refresh(feed, force: request['automatic'] != true),
            ),
          );
          final failed = results.any((ok) => !ok);
          final retry = failed ? now().add(const Duration(minutes: 5)) : null;
          _orbitStatus(feeds, provider, retry: retry);
          _emit({
            'type': 'kepsRefresh',
            'requestId': requestId,
            'provider': provider,
            if (failed)
              'message':
                  'Some Keplerian sources could not be refreshed. Cached elements are available until they expire.',
            if (retry != null) 'retryAt': retry.toIso8601String(),
          });
        case 'visible' || 'upcoming':
          final observer = _site();
          final group = request['group'] as String? ?? 'all';
          final available = await _elements(request);
          final time = now();
          final minimum = _minimum(request);
          final targets = {
            for (final row in available.values)
              if (_inGroup(
                group,
                row.id,
                _targets[row.id]?['name'] as String? ?? row.name,
              ))
                row.id:
                    _targets[row.id] ?? {'noradId': row.id, 'name': row.name},
          };
          final result = await _catalogInWorker(
            observer,
            available,
            targets,
            time,
            minimum,
            operation == 'visible',
          );
          _emit({
            'type': operation,
            'group': group,
            'requestId': requestId,
            ...result,
          });
        case 'operatorReport' || 'announcementSchedule':
          final announcements = operation == 'announcementSchedule';
          final kind = announcements ? 'passes' : request['kind'];
          if (kind != 'passes' && kind != 'positions') {
            throw StateError(
              'Celestial ephemerides require the station engine.',
            );
          }
          final ids = announcements
              ? (request['satelliteIds'] as List).cast<int>()
              : (request['priorityIds'] as List?)?.cast<int>() ??
                    (kind == 'passes' && request['allSaved'] == true
                        ? _saved.toList()
                        : [request['noradId'] as int]);
          final available = await _elements(request);
          final observer = _site();
          final time = now();
          final from =
              DateTime.tryParse(request['from'] as String? ?? '')?.toUtc() ??
              time;
          final until = from.add(
            Duration(
              hours: announcements
                  ? 3
                  : (request['hours'] as int? ?? 24).clamp(1, 168),
            ),
          );
          final step = Duration(
            minutes: (request['stepMinutes'] as int? ?? 5).clamp(1, 60),
          );
          final minimum = _minimum(request);
          final grid = gridCenter(request['secondGrid'] as String? ?? '');
          final selected = <(LocalElements, StationMessage)>[];
          final unavailable = <int>[];
          for (final id in ids) {
            final record = available[id];
            if (record == null || !record.freshAt(time)) {
              unavailable.add(id);
              continue;
            }
            selected.add((record, _target({...request, 'noradId': id})));
          }
          if (selected.isEmpty)
            throw StateError('Keps unavailable for the selected satellites.');
          final rows = await _localReport(
            selected,
            observer,
            from,
            until,
            minimum,
            step,
            grid,
            kind == 'passes',
          );
          _emit({
            'type': operation,
            'requestId': requestId,
            'rows': rows,
            'unavailable': unavailable,
          });
        case 'previewPath':
          final observer = _site();
          final record = _targetElements(
            await _elements(request),
            request['noradId'] as int,
          );
          final start = _passStart(
            request,
            now(),
          ).subtract(const Duration(seconds: 1));
          final minimum = _minimum(request);
          final result = await _pathInWorker(observer, record, start, minimum);
          _emit({'type': 'previewPath', 'requestId': requestId, ...result});
        case 'preview':
          _preview?.cancel();
          final generation = ++_previewGeneration;
          await _previewSatellite(request, generation);
        case 'stopPreview':
          _previewGeneration++;
          _preview?.cancel();
        case 'live' || 'replay':
          _previewGeneration++;
          _preview?.cancel();
          _live?.cancel();
          _adjustLinearUplink = null;
          final generation = ++_liveGeneration;
          await _runPass(request, generation);
        case 'stop':
          _adjustLinearUplink = null;
          _passControlsRadio = false;
          _liveGeneration++;
          _live?.cancel();
          try {
            await Future.wait([
              hardware.stopTracking(),
              hardware.stopRadioTracking(),
            ]);
          } finally {
            _emit({'type': 'done', 'stopped': true});
          }
        case 'adjustLinearUplink':
          final adjust = _adjustLinearUplink;
          if (adjust == null)
            throw StateError('Start a configured linear Split CAT pass first.');
          final delta = request['deltaHz'] as int;
          if (delta.abs() > 1000)
            throw StateError('Adjust by at most 1,000 Hz at a time.');
          adjust(delta);
        case 'priorityHandoff':
          if (_checkingHandoff) return;
          _checkingHandoff = true;
          final generation = _liveGeneration;
          try {
            final canStop =
                _live?.isActive == true &&
                (!_passControlsRadio || await hardware.confirmReceiving()) &&
                generation == _liveGeneration;
            _emit({'type': 'priorityHandoff', 'approved': canStop});
            if (canStop) await _handle({'command': 'stop'});
          } on Exception {
            _emit({'type': 'priorityHandoff', 'approved': false});
          } finally {
            _checkingHandoff = false;
          }
      }
    } catch (error) {
      _emit({
        'type': operation == 'previewPath' ? 'previewPath' : 'error',
        'operation': operation,
        'requestId': requestId,
        'group': request['group'],
        'message': error is StateError ? error.message : '$error',
      });
    }
  }

  Future<({LocalElements record, Future<LocalElements?>? update})?>
  _selectCachedElements(StationMessage request, bool Function() current) async {
    final id = request['noradId'] as int;
    final (feeds: feeds, provider: provider) = _feeds(request);
    await _cache.restore(feeds);
    if (!current()) return null;
    LocalElements? usableRecord() {
      final record = newestLocalElements(_cache.records(feeds))[id];
      return record != null && record.freshAt(now()) ? record : null;
    }

    final cached = usableRecord();
    final downloads = feeds
        .map(_cache.refreshForSelection)
        .whereType<Future<bool>>()
        .toList();
    final update = downloads.isEmpty
        ? null
        : Future.wait(downloads).then((results) {
            if (!current()) return null;
            if (results.any((ok) => ok)) _orbitStatus(feeds, provider);
            return usableRecord();
          });
    final record = cached ?? await update;
    if (!current()) return null;
    if (record == null) {
      throw StateError(
        'No current Keplerian elements for NORAD $id in the selected sources.',
      );
    }
    return (record: record, update: cached == null ? null : update);
  }

  Future<void> _previewSatellite(StationMessage request, int generation) async {
    final requestId = request['requestId'];
    try {
      final observer = _site();
      final selected = await _selectCachedElements(
        request,
        () => !_closed && generation == _previewGeneration,
      );
      if (selected == null) return;
      final (record: record, update: update) = selected;
      final minimum = _minimum(request);
      final at = now();
      var start = _passStart(request, at).subtract(const Duration(seconds: 1));
      if (start.isBefore(at.subtract(const Duration(seconds: 1)))) start = at;
      final pass = await _passInWorker(observer, record, start, minimum);
      if (_closed || generation != _previewGeneration) return;
      final orbit = SatelliteObserver(
        elements: record.elements,
        observer: observer,
      );
      final target = _target(request);
      void tick() {
        if (_closed || generation != _previewGeneration) return;
        final time = now();
        if (!record.freshAt(time) ||
            (pass != null && time.isAfter(pass.set.utc))) {
          _preview?.cancel();
          final next = {...request}..remove('startsAt');
          unawaited(_previewSatellite(next, ++_previewGeneration));
          return;
        }
        _emit({
          'type': 'preview',
          'requestId': requestId,
          ..._sample(orbit, time, target, record: record, observer: observer),
          'pass': pass == null ? null : localPassTimes(pass, minimum),
          'elements': record.readout,
        });
      }

      tick();
      if (generation != _previewGeneration) return;
      _preview = Timer.periodic(const Duration(seconds: 1), (_) => tick());
      if (update != null) {
        unawaited(
          update.then((latest) {
            if (_closed || generation != _previewGeneration) return;
            if (latest != null &&
                latest.elements.epoch.isAfter(record.elements.epoch)) {
              _preview?.cancel();
              unawaited(_previewSatellite(request, ++_previewGeneration));
            }
          }),
        );
      }
    } catch (error) {
      if (generation == _previewGeneration) {
        _emit({
          'type': 'previewError',
          'requestId': requestId,
          'message': error is StateError ? error.message : '$error',
        });
      }
    }
  }

  Future<void> _runPass(StationMessage request, int generation) async {
    final replay = request['command'] == 'replay';
    final observer = replay
        ? Observer(
            latitudeDeg: 39.7392,
            longitudeDeg: -104.9903,
            altitudeMeters: 1609,
          )
        : _site();
    final id = replay ? 25544 : request['noradId'] as int;
    final selected = replay
        ? null
        : await _selectCachedElements(
            request,
            () => !_closed && generation == _liveGeneration,
          );
    if (!replay && selected == null) return;
    final record = replay
        ? parseLocalElements(_demoTle, 'Historical demo').single
        : selected!.record;
    final minimum = replay ? 0.0 : _minimum(request);
    var start = replay
        ? DateTime.utc(2019, 6, 5, 19)
        : _passStart(request, now()).subtract(const Duration(seconds: 1));
    final current = now();
    if (!replay && start.isBefore(current.subtract(const Duration(seconds: 1))))
      start = current;
    final pass = await _passInWorker(observer, record, start, minimum);
    if (_closed || generation != _liveGeneration) return;
    if (pass == null) throw StateError('No pass found in the next 24 hours.');
    final orbit = SatelliteObserver(
      elements: record.elements,
      observer: observer,
    );
    final target = {...(replay ? _targets[id] ?? const {} : _target(request))};
    final linear = target['linearTuning'] is StationMessage
        ? {...target['linearTuning'] as StationMessage}
        : null;
    if (linear != null) target['linearTuning'] = linear;
    final controlsRadio = !replay && request.containsKey('rig');
    _passControlsRadio = controlsRadio;
    final split = controlsRadio && request['splitCat'] == true;
    final allowVoice = split && request['fieldVoice'] == true;
    if (controlsRadio && linear?['followDial'] == true && !split) {
      throw StateError('Following the receive dial requires Split CAT.');
    }
    double dialOffsetHz = 0;
    int? lastProgrammedRx;
    var calibrationChanged = false;
    if (linear != null && split) {
      _adjustLinearUplink = (delta) {
        final trim = (linear['uplinkCalibrationHz'] as num? ?? 0) + delta;
        if (trim.abs() > 250000)
          throw StateError('Uplink calibration exceeds 250,000 Hz.');
        linear['uplinkCalibrationHz'] = trim;
        calibrationChanged = true;
      };
    }
    if (split &&
        (target['downlinkHz'] == null ||
            target['uplinkHz'] == null ||
            target['uplinkMode'] == null)) {
      throw StateError(
        'Set both frequencies and an uplink mode before enabling Split CAT.',
      );
    }
    final controlsRotator = !replay && request.containsKey('rotator');
    var mountActive = false;
    if (controlsRotator) {
      try {
        await hardware.planPass(localPassPath(orbit, pass));
        mountActive = true;
      } catch (error) {
        _emit({'type': 'notice', 'device': 'rotator', 'message': '$error'});
      }
    }
    if (_closed || generation != _liveGeneration) return;
    final name = replay ? 'ISS historical demo' : target['name'] ?? record.name;
    final times = localPassTimes(pass, minimum);
    var phase = replay
        ? 'replaying'
        : now().isBefore(pass.rise.utc)
        ? 'waiting'
        : 'tracking';
    _emit({
      'type': 'phase',
      'phase': phase,
      'pass': times,
      'name': name,
      'startsAt': times['aosAt'],
      'endsAt': times['losAt'],
      'elements': record.readout,
    });
    var demoTime = pass.rise.utc;
    var tickBusy = false;
    Future<void> tick() async {
      if (_closed || generation != _liveGeneration || tickBusy) return;
      tickBusy = true;
      try {
        final time = replay ? demoTime : now();
        if (time.isAfter(pass.set.utc)) {
          _live?.cancel();
          _adjustLinearUplink = null;
          _passControlsRadio = false;
          if (phase == 'tracking') {
            _emit({'type': 'passBoundary', 'boundary': 'los'});
          }
          await Future.wait([
            hardware.stopTracking(),
            hardware.stopRadioTracking(),
          ]);
          if (mountActive &&
              _preferences['homeAfterPass'] == true &&
              generation == _liveGeneration &&
              !_closed) {
            try {
              await hardware.home();
            } catch (error) {
              _emit({
                'type': 'notice',
                'device': 'rotator',
                'message': '$error',
              });
            }
          }
          if (generation == _liveGeneration) _emit({'type': 'done'});
          return;
        }
        final waiting = time.isBefore(pass.rise.utc);
        if (!replay && !waiting && phase == 'waiting') {
          phase = 'tracking';
          _emit({'type': 'passBoundary', 'boundary': 'aos'});
          _emit({
            'type': 'phase',
            'phase': phase,
            'radio': controlsRadio && hardware.radioConnected,
            'rotator': mountActive,
          });
        }
        var dialMoved = false;
        if (linear?['followDial'] == true &&
            split &&
            lastProgrammedRx != null) {
          final receiveHz = await hardware.linkedReceiveFrequency();
          if (receiveHz != null && (receiveHz - lastProgrammedRx!).abs() >= 5) {
            final factor =
                1 - orbit.lookAngleAt(time).rangeRateKmS / 299792.458;
            dialOffsetHz += (receiveHz - lastProgrammedRx!) / factor;
            if (dialOffsetHz.abs() >
                (linear?['dialRangeHz'] as num? ?? 25000)) {
              throw StateError(
                'The receive dial moved outside the saved transponder range.',
              );
            }
            dialMoved = true;
          }
        }
        final sample = _sample(
          orbit,
          time,
          target,
          record: record,
          observer: observer,
          dialOffsetHz: dialOffsetHz,
        );
        _emit({
          'type': 'sample',
          ...sample,
          'beforeAos': waiting,
          'elements': record.readout,
          if (hardware.radio?['vfoA'] case final int hz when controlsRadio)
            'cat': hz,
          if (hardware.radio?['vfoB'] case final int hz
              when split && hardware.radio?['splitVerified'] == true)
            'catTx': hz,
          if (split)
            'catPaused':
                hardware.voiceHeld || hardware.radio?['transmitting'] == true,
          if (linear != null) 'linearDialOffsetHz': dialOffsetHz.round(),
          if (linear != null && split)
            'uplinkCalibrationHz': linear['uplinkCalibrationHz'] ?? 0,
        });
        if (controlsRadio && !_checkingHandoff) {
          await hardware.tune(
            sample,
            enabled: () => !_closed && generation == _liveGeneration,
            split: split,
            uplinkToneHz: target['uplinkToneHz'] as num?,
            txIntervalSeconds: request['txUpdateIntervalSeconds'] as int?,
            dialMoved: dialMoved || calibrationChanged,
            voiceWindowMs: allowVoice && !waiting
                ? pass.set.utc.difference(time).inMilliseconds
                : 0,
          );
          if (split &&
              hardware.radio?['splitVerified'] == true &&
              hardware.radio?['transmitting'] == false) {
            lastProgrammedRx = hardware.radio?['vfoA'] as int?;
            if (hardware.radio?['vfoB'] == sample['txHz'])
              calibrationChanged = false;
          }
        }
        if (mountActive &&
            !waiting &&
            !_closed &&
            generation == _liveGeneration) {
          try {
            await hardware.point(
              sample,
              enabled: () => !_closed && generation == _liveGeneration,
            );
          } catch (error) {
            mountActive = false;
            await hardware.stopTracking();
            _emit({'type': 'notice', 'device': 'rotator', 'message': '$error'});
          }
        }
        if (replay) demoTime = demoTime.add(const Duration(seconds: 5));
      } catch (error) {
        _live?.cancel();
        _adjustLinearUplink = null;
        await Future.wait([
          hardware.stopTracking(),
          hardware.stopRadioTracking(),
        ]);
        _emit({
          'type': 'error',
          'operation': request['command'],
          'message': '$error',
        });
        _emit({'type': 'done', 'stopped': true});
      } finally {
        tickBusy = false;
      }
    }

    _live = Timer.periodic(
      Duration(milliseconds: replay ? 100 : 1000),
      (_) => unawaited(tick()),
    );
    unawaited(tick());
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _preview?.cancel();
    _live?.cancel();
    _satelliteStatus?.close();
    await _catalogChanges?.cancel();
    if (_ownsCatalog) catalog.dispose();
    await hardware.close();
    await _events.close();
  }
}

StationMessage _sample(
  SatelliteObserver orbit,
  DateTime time,
  StationMessage target, {
  required LocalElements record,
  required Observer observer,
  double dialOffsetHz = 0,
}) {
  final position = localSample(
    orbit,
    time,
    target,
    dialOffsetHz: dialOffsetHz,
    record: record,
  );
  final geometry = observerGeometry(
    position,
    observer.latitudeDeg,
    observer.longitudeDeg,
    observerHeightKm: observer.altitudeMeters / 1000,
  );
  return {
    ...position,
    if (geometry != null) 'nadirSquintDeg': geometry['nadirSquintDeg'],
    'groundTrack': [
      for (var minute = -12; minute <= 12; minute++)
        if (orbit.subPointAt(time.add(Duration(minutes: minute)))
            case final point)
          [point.latitudeDeg, point.longitudeDeg],
    ],
  };
}

Future<Pass?> _passInWorker(
  Observer observer,
  LocalElements record,
  DateTime start,
  double minimum,
) => Isolate.run(
  () => localPass(
    SatelliteObserver(elements: record.elements, observer: observer),
    start,
    minimum,
  ),
);

Future<List<StationMessage>> _localReport(
  List<(LocalElements, StationMessage)> selected,
  Observer observer,
  DateTime from,
  DateTime until,
  double minimum,
  Duration step,
  ({double latitude, double longitude})? grid,
  bool passes,
) => Isolate.run(() {
  final rows = <StationMessage>[];
  for (final (record, target) in selected) {
    final orbit = SatelliteObserver(
      elements: record.elements,
      observer: observer,
    );
    final second = grid == null
        ? null
        : SatelliteObserver(
            elements: record.elements,
            observer: Observer(
              latitudeDeg: grid.latitude,
              longitudeDeg: grid.longitude,
            ),
          );
    if (passes) {
      final others =
          second?.passes(from: from, to: until, minElevationDeg: minimum) ??
          const <Pass>[];
      for (final pass in orbit.passes(
        from: from,
        to: until,
        minElevationDeg: minimum,
      )) {
        rows.add({
          'noradId': record.id,
          'satellite': target['name'] ?? record.name,
          'sortAt': pass.rise.utc.toIso8601String(),
          'aos': pass.rise.utc.toIso8601String(),
          'los': pass.set.utc.toIso8601String(),
          'peak': pass.culmination.utc.toIso8601String(),
          'maximumDeg': pass.peakElevationDeg,
          'durationSeconds': pass.duration.inMilliseconds / 1000,
          'commonVisibility': [
            for (final other in others)
              if (other.rise.utc.isBefore(pass.set.utc) &&
                  other.set.utc.isAfter(pass.rise.utc))
                {
                  'from':
                      (other.rise.utc.isAfter(pass.rise.utc)
                              ? other.rise.utc
                              : pass.rise.utc)
                          .toIso8601String(),
                  'through':
                      (other.set.utc.isBefore(pass.set.utc)
                              ? other.set.utc
                              : pass.set.utc)
                          .toIso8601String(),
                },
          ],
        });
      }
    } else {
      for (var at = from; !at.isAfter(until); at = at.add(step)) {
        final look = second?.lookAngleAt(at);
        rows.add({
          ...localSample(orbit, at, target, record: record),
          if (look != null)
            'secondObserver': {
              'azimuthDeg': look.azimuthDeg,
              'elevationDeg': look.elevationDeg,
              'rangeKm': look.rangeKm,
            },
        });
      }
    }
  }
  if (passes)
    rows.sort(
      (a, b) => (a['sortAt'] as String).compareTo(b['sortAt'] as String),
    );
  return rows;
});

Future<StationMessage> _pathInWorker(
  Observer observer,
  LocalElements record,
  DateTime start,
  double minimum,
) => Isolate.run(() {
  final orbit = SatelliteObserver(
    elements: record.elements,
    observer: observer,
  );
  final pass = localPass(orbit, start, minimum);
  if (pass == null) throw StateError('No pass found in the next 24 hours.');
  return {
    'points': localPassPath(orbit, pass),
    'pass': localPassTimes(pass, minimum),
  };
});

Future<StationMessage> _catalogInWorker(
  Observer observer,
  Map<int, LocalElements> available,
  Map<int, StationMessage> targets,
  DateTime time,
  double minimum,
  bool visible,
) => Isolate.run(
  () => _catalog(observer, available, targets, time, minimum, visible),
);

StationMessage _catalog(
  Observer observer,
  Map<int, LocalElements> available,
  Map<int, StationMessage> targets,
  DateTime time,
  double minimum,
  bool visible,
) {
  final results = <StationMessage>[];
  var unavailable = 0;
  for (final entry in targets.entries) {
    try {
      final record = available[entry.key]!;
      if (!record.freshAt(time)) {
        unavailable++;
        continue;
      }
      final orbit = SatelliteObserver(
        elements: record.elements,
        observer: observer,
      );
      final look = orbit.lookAngleAt(time);
      if (visible && look.elevationDeg < minimum) continue;
      final pass = localPass(orbit, time, minimum, includeInProgress: visible);
      if (visible && (pass == null || pass.rise.utc.isAfter(time))) {
        results.add({
          ...entry.value,
          'azimuthDeg': look.azimuthDeg,
          'elevationDeg': look.elevationDeg,
          'losBeyondWindow': true,
        });
      } else if (pass != null) {
        results.add({
          ...entry.value,
          'azimuthDeg': look.azimuthDeg,
          'elevationDeg': look.elevationDeg,
          'startsAt': pass.rise.utc.toIso8601String(),
          'endsAt': pass.set.utc.toIso8601String(),
          'peakAt': pass.culmination.utc.toIso8601String(),
          'peakElevationDeg': pass.peakElevationDeg,
          'durationSeconds': pass.duration.inSeconds,
        });
      }
    } catch (_) {
      unavailable++;
    }
  }
  results.sort(
    visible
        ? (a, b) =>
              (b['elevationDeg'] as num).compareTo(a['elevationDeg'] as num)
        : (a, b) =>
              (a['startsAt'] as String).compareTo(b['startsAt'] as String),
  );
  return {
    'satellites': results,
    'at': time.toIso8601String(),
    'minimumElevation': minimum,
    'unavailable': unavailable,
  };
}

const _demoTle = '''ISS historical demo
1 25544U 98067A   19156.50900463  .00003075  00000-0  59442-4 0  9992
2 25544  51.6433  59.2583 0008217  16.4489 347.6017 15.51174618173442''';
