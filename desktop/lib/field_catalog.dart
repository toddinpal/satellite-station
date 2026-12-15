import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'bridge.dart';

typedef CatalogExchange = Future<StationMessage> Function(List<StationMessage>);

class FieldCatalog extends ChangeNotifier {
  FieldCatalog({Directory? directory}) : _testDirectory = directory;

  final Directory? _testDirectory;
  final remoteChanges = StreamController<void>.broadcast();
  final _seed = <int, StationMessage>{};
  Map<int, StationMessage> _targets = {};
  Set<int> _saved = {};
  Map<int, StationMessage> _baseline = {};
  Set<int> _conflicts = {};
  String? _lastStation;
  DateTime? _lastSync;
  late File _file;
  Future<Directory>? _directory;
  Future<void>? _opening;
  Future<void> _writes = Future.value();
  Timer? _poll;
  String? _station;
  CatalogExchange? _exchange;
  bool _syncing = false;
  bool _resync = false;
  bool _closed = false;
  String? _error;

  Map<int, StationMessage> get targets => _targets;
  Set<int> get saved => _saved;
  Set<int> get conflicts => _initial ? const {} : Set.unmodifiable(_conflicts);
  bool get paired => _exchange != null;
  bool get syncing => _syncing;
  DateTime? get lastSync => _lastStation == _station ? _lastSync : null;
  String? get error => _error;
  int get pending =>
      _changes(_visible, initial: _initial).length + conflicts.length;
  StationMessage? phoneEntry(int id) =>
      _saved.contains(id) ? _targets[id] : null;
  StationMessage? stationEntry(int id) => _baseline[id];

  Future<Directory> get directory => _directory ??= _findDirectory();

  Future<Directory> _findDirectory() async {
    const channel = MethodChannel('satellite_station/field');
    final folder =
        _testDirectory ??
        Directory((await channel.invokeMethod<String>('directory'))!);
    return folder.create(recursive: true);
  }

  Future<void> open() => _opening ??= _open();

  Future<void> _open() async {
    final folder = await directory;
    _file = File.fromUri(folder.uri.resolve('catalog.json'));
    final bundled =
        jsonDecode(await rootBundle.loadString('assets/mobile-satellites.json'))
            as StationMessage;
    _seed.addAll(_rows(bundled['satellites']));
    if (await _file.exists()) {
      final data = jsonDecode(await _file.readAsString()) as StationMessage;
      _targets = _rows(data['targets']);
      _saved = (data['saved'] as List).cast<int>().toSet();
      _baseline = _rows(data['baseline']);
      _conflicts = (data['conflicts'] as List? ?? []).cast<int>().toSet();
      _lastStation = data['station'] as String?;
      _lastSync = DateTime.tryParse(data['lastSync'] as String? ?? '');
      return;
    }

    // Import field presets from versions that stored the catalog in station.json.
    _targets = {..._seed};
    _saved = {..._seed.keys};
    final settings = File.fromUri(folder.uri.resolve('station.json'));
    if (await settings.exists()) {
      final legacy =
          jsonDecode(await settings.readAsString()) as StationMessage;
      for (final entry
          in (legacy['targets'] as List? ?? []).cast<StationMessage>()) {
        final id = entry['noradId'] as int;
        final bundled = _seed[id];
        final merged = {...?bundled, ...entry};
        if (entry.containsKey('uplinkHz') &&
            entry['uplinkHz'] != bundled?['uplinkHz'] &&
            !entry.containsKey('uplinkToneHz')) {
          merged.remove('uplinkToneHz');
        }
        _targets[id] = _target(merged);
      }
      _saved = (legacy['saved'] as List? ?? _saved.toList())
          .cast<int>()
          .toSet();
    }
    await _commit(
      targets: _targets,
      saved: _saved,
      baseline: {},
      conflicts: {},
    );
  }

  void configure({String? station, CatalogExchange? exchange}) {
    if (_closed) return;
    _station = station;
    _exchange = exchange;
    _error = null;
    _poll?.cancel();
    if (exchange != null) {
      _poll = Timer.periodic(
        const Duration(seconds: 15),
        (_) => unawaited(sync()),
      );
      unawaited(sync());
    }
    _notify();
  }

  Future<T> _write<T>(Future<T> Function() operation) {
    final next = _writes.then((_) => operation());
    _writes = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<T> edit<T>(
    T Function(Map<int, StationMessage>, Set<int>) change,
  ) async {
    await open();
    final result = await _write(() async {
      final targets = {..._targets};
      final saved = {..._saved};
      final result = change(targets, saved);
      final canonical = targets.map((id, row) => MapEntry(id, _target(row)));
      await _commit(
        targets: canonical,
        saved: saved,
        baseline: _baseline,
        conflicts: _conflicts,
        station: _lastStation,
        lastSync: _lastSync,
      );
      return result;
    });
    if (_syncing) {
      _resync = true;
    } else {
      unawaited(sync());
    }
    return result;
  }

  bool get _initial => _station != _lastStation;
  Map<int, StationMessage> get _visible => {
    for (final id in _saved)
      if (_targets[id] case final row?) id: row,
  };

  List<StationMessage> _changes(
    Map<int, StationMessage> local, {
    required bool initial,
  }) {
    final base = initial ? _seed : _baseline;
    return [
      for (final id in initial ? local.keys : {...base.keys, ...local.keys})
        if ((initial || !_conflicts.contains(id)) &&
            !_same(base[id], local[id]))
          {
            'noradId': id,
            'before': base[id],
            'after': local[id],
            if (initial) 'initial': true,
          },
    ];
  }

  Future<void> sync() async {
    final exchange = _exchange;
    final station = _station;
    if (_closed || exchange == null || station == null) return;
    if (_syncing) {
      _resync = true;
      return;
    }
    _syncing = true;
    _notify();
    try {
      await open();
      final sent = _visible;
      final initial = _initial;
      final skipped = initial ? <int>{} : {..._conflicts};
      final response = await exchange(_changes(sent, initial: initial));
      if (response['satellites'] is! List || response['conflicts'] is! List) {
        throw const FormatException('Invalid station catalog response.');
      }
      await _write(() async {
        if (_closed || station != _station || exchange != _exchange) return;
        final incoming = _rows(response['satellites']);
        final flagged = (response['conflicts'] as List).cast<int>().toSet();
        final conflicts = {...flagged, if (!initial) ..._conflicts};
        final local = _visible;
        final updated = {...local};
        for (final id in {...local.keys, ...sent.keys, ...incoming.keys}) {
          final phone = local[id];
          final desktop = incoming[id];
          if (_same(phone, desktop)) {
            conflicts.remove(id);
          } else if (conflicts.contains(id)) {
            continue;
          } else if (skipped.contains(id)) {
            // A conflict was resolved on the phone while this pull ran.
            if (!_same(desktop, _baseline[id])) conflicts.add(id);
          } else if (_same(phone, sent[id])) {
            if (desktop == null) {
              updated.remove(id);
            } else {
              updated[id] = desktop;
            }
          } else if (!_same(desktop, sent[id]) &&
              !_same(desktop, _baseline[id])) {
            // Both sides advanced while the request was in flight.
            conflicts.add(id);
          }
        }
        final changed = !_sameRows(local, updated);
        if (initial ||
            changed ||
            !_sameRows(_baseline, incoming) ||
            !setEquals(_conflicts, conflicts)) {
          await _commit(
            targets: {..._targets, ...updated},
            saved: updated.keys.toSet(),
            baseline: incoming,
            conflicts: conflicts,
            station: station,
            lastSync: DateTime.now(),
          );
        } else {
          _lastSync = DateTime.now();
        }
        if (changed && !_closed) remoteChanges.add(null);
        _error = null;
      });
    } catch (error) {
      if (exchange == _exchange) {
        _error = error is HttpException
            ? error.message
            : 'Station unavailable for catalog sync';
      }
    } finally {
      _syncing = false;
      _notify();
      if (_resync) {
        _resync = false;
        unawaited(sync());
      }
    }
  }

  Future<void> resolve(
    int id, {
    required bool keepPhone,
    required StationMessage? phone,
    required StationMessage? desktop,
  }) async {
    await open();
    await _write(() async {
      if (!_conflicts.contains(id) || _initial) return;
      if (!_same(phone, phoneEntry(id)) || !_same(desktop, stationEntry(id))) {
        throw StateError('The catalog changed. Review the current versions.');
      }
      final saved = {..._saved};
      final targets = {..._targets};
      if (!keepPhone) {
        if (_baseline[id] case final desktop?) {
          targets[id] = desktop;
          saved.add(id);
        } else {
          saved.remove(id);
        }
      }
      await _commit(
        targets: targets,
        saved: saved,
        baseline: _baseline,
        conflicts: {..._conflicts}..remove(id),
        station: _lastStation,
        lastSync: _lastSync,
      );
      if (!keepPhone && !_closed) remoteChanges.add(null);
    });
    unawaited(sync());
  }

  Future<void> _commit({
    required Map<int, StationMessage> targets,
    required Set<int> saved,
    required Map<int, StationMessage> baseline,
    required Set<int> conflicts,
    String? station,
    DateTime? lastSync,
  }) async {
    final body = jsonEncode({
      'targets': targets.values.toList(),
      'saved': saved.toList(),
      'baseline': baseline.values.toList(),
      'conflicts': conflicts.toList(),
      'station': station,
      'lastSync': lastSync?.toIso8601String(),
    });
    final temporary = File('${_file.path}.tmp');
    await temporary.writeAsString(body, flush: true);
    await temporary.rename(_file.path);
    _targets = targets;
    _saved = saved;
    _baseline = baseline;
    _conflicts = conflicts;
    _lastStation = station;
    _lastSync = lastSync;
    _notify();
  }

  void _notify() {
    if (!_closed) notifyListeners();
  }

  @override
  void dispose() {
    _closed = true;
    _poll?.cancel();
    unawaited(remoteChanges.close());
    super.dispose();
  }
}

Map<int, StationMessage> _rows(Object? rows) => {
  for (final row in (rows as List? ?? []).cast<StationMessage>())
    row['noradId'] as int: _target(row),
};

StationMessage _target(StationMessage row) => {
  for (final key in [
    'noradId',
    'id',
    'name',
    'downlinkHz',
    'downlinkMode',
    'uplinkHz',
    'uplinkMode',
    'uplinkToneHz',
    'satnogsId',
    'linearTuning',
  ])
    if (row[key] != null) key: row[key],
  if (row['alternatives'] case final List presets when presets.isNotEmpty)
    'alternatives': presets.cast<StationMessage>().map(_target).toList(),
};

bool _same(StationMessage? a, StationMessage? b) =>
    jsonEncode(a) == jsonEncode(b);

bool _sameRows(Map<int, StationMessage> a, Map<int, StationMessage> b) =>
    a.length == b.length &&
    a.entries.every((entry) => _same(entry.value, b[entry.key]));
