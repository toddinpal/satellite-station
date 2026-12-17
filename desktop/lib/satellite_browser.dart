import 'amsat_status.dart';
import 'bridge.dart';

enum CatalogTab { saved, visible, upcoming }

enum SatelliteMode {
  fm('FM voice'),
  linear('Linear transponder'),
  aprs('APRS'),
  sstv('SSTV'),
  cw('CW'),
  weakSignal('FT4 / FT8'),
  packet('Other packet / telemetry');

  const SatelliteMode(this.label);

  final String label;
  static final _wordSeparator = RegExp(r'[^A-Z0-9]+');

  bool matches({
    required String name,
    String? downlinkMode,
    String? uplinkMode,
    bool twoWay = false,
    bool linearTuning = false,
  }) {
    final rx = downlinkMode?.toUpperCase();
    final tx = uplinkMode?.toUpperCase();
    final words = name.toUpperCase().split(_wordSeparator).toSet();
    final isAprs = words.contains('APRS') || rx == 'APRS' || tx == 'APRS';
    final isSstv = words.contains('SSTV') || rx == 'SSTV';
    const sideband = {'USB', 'LSB', 'SSB'};
    const packetModes = {
      'DATA-FM',
      'PKTFM',
      'AX.25',
      'AFSK',
      'FSK',
      'GFSK',
      'GMSK',
      'BPSK',
      'QPSK',
    };
    return switch (this) {
      fm => rx == 'FM' && twoWay && !isAprs && !isSstv,
      linear =>
        linearTuning ||
            words.contains('LINEAR') ||
            (twoWay && sideband.contains(rx) && sideband.contains(tx)),
      aprs => isAprs,
      sstv => isSstv,
      cw => rx == 'CW' || rx == 'CWR' || words.contains('CW'),
      weakSignal => const {
        'FT4',
        'FT8',
      }.any((mode) => words.contains(mode) || rx == mode || tx == mode),
      packet =>
        !isAprs &&
            !isSstv &&
            (packetModes.contains(rx) ||
                packetModes.contains(tx) ||
                words.contains('TELEMETRY') ||
                words.contains('PACKET')),
    };
  }
}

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

/// Owns the catalog lists and request scheduling. The screen supplies its clock
/// and decides when the station connection can browse.
class SatelliteBrowser {
  SatelliteBrowser(this._send);

  final void Function(StationMessage) _send;

  CatalogTab _tab = CatalogTab.upcoming;
  CatalogTab get tab => _tab;
  bool get browsesPredictions => _tab != CatalogTab.saved;

  String _group = 'all';
  String get group => _group;
  List<SatelliteGroup> _groups = const [SatelliteGroup('all', 'All amateur')];
  List<SatelliteGroup> get groups => _groups;

  List<Satellite> _saved = const [];
  List<Satellite> get saved => _saved;
  List<Satellite> _visible = const [];
  List<Satellite> _upcoming = const [];
  Satellite? selected;
  Satellite? get savedSelection =>
      _saved.where((satellite) => satellite.id == selected?.id).firstOrNull;

  bool showVisibleInUpcoming = false;
  Set<SatelliteMode> modes = const {};
  String get modeLabel => modes.isEmpty
      ? 'All modes'
      : SatelliteMode.values
            .where(modes.contains)
            .map((mode) => mode.label)
            .join(', ');
  bool heardOnly = false;
  int heardHours = 24;

  bool get _includeVisible =>
      _tab == CatalogTab.upcoming && showVisibleInUpcoming;

  String? _visibleAt;
  String? get visibleAt => _visibleAt;
  num? _upcomingMinimum;
  num? get upcomingMinimum => _upcomingMinimum;
  int _unavailable = 0;
  int get unavailable => _unavailable;
  String? _error;
  String? get error => _error;

  bool _scanning = false;
  bool get scanning => _scanning;
  bool _pending = false;
  CatalogTab? _requestedTab;
  int _requestId = 0;
  DateTime? _refreshAt;
  DateTime? _includedVisibilityRefreshAt;

  List<Satellite> get savedInGroup {
    final ids = _groups.firstWhere((group) => group.id == _group).savedIds;
    return ids == null
        ? _saved
        : _saved.where((satellite) => ids.contains(satellite.id)).toList();
  }

  void restoreFilters({
    required bool includeVisible,
    required Iterable<String> modeNames,
  }) {
    showVisibleInUpcoming = includeVisible;
    modes = SatelliteMode.values
        .where((mode) => modeNames.contains(mode.name))
        .toSet();
  }

  void readInitialCatalog(StationMessage event) {
    _readSaved(event);
    selected ??= savedInGroup.firstOrNull;
  }

  bool updateSaved(StationMessage event, {required bool passActive}) {
    final selectedId = selected?.id;
    final previouslySaved = _saved.any(
      (satellite) => satellite.id == selectedId,
    );
    _readSaved(event);
    final refreshSelection =
        !passActive &&
        selectedId != null &&
        (event['catalogChanged'] == true || event['updatedId'] == selectedId);
    if (refreshSelection && selected?.aos == null) {
      selected =
          savedSelection ?? (previouslySaved ? _saved.firstOrNull : selected);
    }
    return refreshSelection;
  }

  void _readSaved(StationMessage event) {
    _saved = _satellites(event);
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

  void changeGroup(String group) {
    _group = group;
    _clearPredictions();
  }

  void observerChanged() {
    _clearPredictions();
    if (selected case final satellite?) {
      selected = Satellite.fromJson({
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

  void _clearPredictions() {
    _visible = const [];
    _upcoming = const [];
    _visibleAt = null;
    _upcomingMinimum = null;
    _unavailable = 0;
  }

  void open(CatalogTab tab) {
    _tab = tab;
    _scanning = browsesPredictions;
    _error = null;
    _pending = false;
    _refreshAt = null;
    _includedVisibilityRefreshAt = null;
  }

  void suspend() {
    _scanning = false;
    _pending = false;
  }

  void passStarting(DateTime now) {
    _scanning = false;
    if (_pending) {
      _pending = false;
      _refreshAt = now;
      _requestId++;
    }
  }

  void request(StationMessage query, [CatalogTab? requested]) {
    final tab = requested ?? _tab;
    _requestedTab = tab;
    _pending = true;
    _send({
      'command': tab.name,
      'requestId': ++_requestId,
      'group': _group,
      ...query,
    });
  }

  void requestIncludedVisibility(StationMessage query) {
    if (_includeVisible &&
        _refreshAt != null &&
        _includedVisibilityRefreshAt == null &&
        !_pending) {
      request(query, CatalogTab.visible);
    }
  }

  void refreshDue(DateTime now, StationMessage query) {
    if (_pending) return;
    final refresh = _refreshAt;
    final visibleRefresh = _includedVisibilityRefreshAt;
    if (refresh != null && !now.isBefore(refresh)) {
      request(query);
    } else if (_includeVisible &&
        visibleRefresh != null &&
        !now.isBefore(visibleRefresh)) {
      request(query, CatalogTab.visible);
    }
  }

  void readPrediction(StationMessage event, CatalogTab tab, DateTime now) {
    if (!_matches(event, tab)) return;
    if (tab == CatalogTab.visible) {
      _visible = _satellites(event);
      _visibleAt = event['at'] as String?;
      _finish(tab, now.add(const Duration(seconds: 2)));
      return;
    }

    _upcoming = _satellites(event);
    _upcomingMinimum = event['minimumElevation'] as num;
    _unavailable = event['unavailable'] as int;
    final nextUpdate = now.add(const Duration(minutes: 1));
    final nextRise = DateTime.tryParse(_upcoming.firstOrNull?.aos ?? '');
    _finish(
      tab,
      nextRise != null && nextRise.isBefore(nextUpdate) ? nextRise : nextUpdate,
    );
  }

  void readPredictionError(StationMessage event, CatalogTab tab, DateTime now) {
    if (!_matches(event, tab)) return;
    final wasScanning = _scanning && tab == _tab;
    _finish(tab, now.add(const Duration(seconds: 30)));
    if (wasScanning) _error = event['message'] as String?;
  }

  bool _matches(StationMessage event, CatalogTab tab) =>
      (tab == _tab || (tab == CatalogTab.visible && _includeVisible)) &&
      (event['group'] ?? _group) == _group &&
      (event['requestId'] == null && tab == _tab ||
          (event['requestId'] == _requestId && tab == _requestedTab));

  void _finish(CatalogTab tab, DateTime nextRefresh) {
    _pending = false;
    if (tab == _tab) {
      _scanning = false;
      _refreshAt = nextRefresh;
    } else {
      _includedVisibilityRefreshAt = nextRefresh;
    }
  }

  static List<Satellite> _satellites(StationMessage event) =>
      (event['satellites'] as List)
          .cast<StationMessage>()
          .map(Satellite.fromJson)
          .toList();

  bool isSelected(Satellite satellite) =>
      selected?.id == satellite.id &&
      (_tab != CatalogTab.upcoming || selected?.aos == satellite.aos);

  bool isHeard(Satellite satellite, AmsatStatusFeed? feed, DateTime now) =>
      !heardOnly ||
      (feed?.heardWithin(satellite.id, satellite.name, now, heardHours) ??
          false);

  bool heardFilterExpired(
    AmsatStatusFeed? feed,
    DateTime previous,
    DateTime now,
  ) {
    if (!heardOnly || feed == null) return false;
    return feed.heardReports(heardHours).any((report) {
      final expires = report.at.add(Duration(hours: heardHours));
      return expires.isAfter(previous) && !expires.isAfter(now);
    });
  }

  ({
    List<Satellite> rows,
    int visibleCount,
    bool hadEntries,
    bool hadModeMatches,
  })
  rowsForTab(AmsatStatusFeed? feed, DateTime now) {
    final unfiltered = switch (_tab) {
      CatalogTab.saved => savedInGroup,
      CatalogTab.visible => _visible,
      CatalogTab.upcoming => [if (_includeVisible) ..._visible, ..._upcoming],
    };
    final modeMatches = _modeFilter(unfiltered);
    return (
      rows: _heardFilter(modeMatches, feed, now),
      visibleCount: _includeVisible ? visibleRows(feed, now).length : 0,
      hadEntries: unfiltered.isNotEmpty,
      hadModeMatches: modeMatches.isNotEmpty,
    );
  }

  List<Satellite> visibleRows(AmsatStatusFeed? feed, DateTime now) =>
      _heardFilter(_modeFilter(_visible), feed, now);

  List<Satellite> _heardFilter(
    List<Satellite> satellites,
    AmsatStatusFeed? feed,
    DateTime now,
  ) => heardOnly
      ? satellites.where((satellite) => isHeard(satellite, feed, now)).toList()
      : satellites;

  List<Satellite> _modeFilter(List<Satellite> satellites) {
    if (modes.isEmpty) return satellites;
    final savedById = {for (final satellite in _saved) satellite.id: satellite};
    return satellites.where((row) {
      final satellite = savedById[row.id] ?? row;
      return modes.any((mode) => _matchesMode(mode, satellite, row));
    }).toList();
  }

  List<SatelliteMode> matchedModes(Satellite row) {
    if (modes.isEmpty) return const [];
    final satellite = _savedOrRow(row);
    return SatelliteMode.values
        .where(
          (mode) => modes.contains(mode) && _matchesMode(mode, satellite, row),
        )
        .toList();
  }

  Satellite _savedOrRow(Satellite row) =>
      _saved.where((satellite) => satellite.id == row.id).firstOrNull ?? row;

  static bool _matchesMode(
    SatelliteMode mode,
    Satellite satellite,
    Satellite row,
  ) =>
      _matchesDefault(mode, satellite, row) ||
      satellite.alternatives.any((preset) => _matchesPreset(mode, preset));

  String? preferredPreset(
    Satellite row, {
    String? currentPreset,
    required AmsatStatusFeed? feed,
    required DateTime now,
  }) {
    if (modes.isEmpty) return currentPreset;
    if (issAprsChoice(row, feed: feed, now: now) case final choice?) {
      return choice.id;
    }
    final satellite = _savedOrRow(row);
    final matching = satellite.alternatives
        .where((preset) => modes.any((mode) => _matchesPreset(mode, preset)))
        .toList();
    final current = matching
        .where((preset) => preset['id'] == currentPreset)
        .firstOrNull;
    if (modes.any((mode) => _matchesDefault(mode, satellite, row))) {
      return current == null ? null : currentPreset;
    }
    if (matching.isEmpty) return currentPreset;
    return (current ?? matching.first)['id'] as String?;
  }

  ({
    String id,
    String label,
    num? downlinkHz,
    DateTime? lastHeardAt,
    bool isFallback,
  })?
  issAprsChoice(
    Satellite row, {
    required AmsatStatusFeed? feed,
    required DateTime now,
  }) {
    if (row.id != 25544 || !modes.contains(SatelliteMode.aprs)) return null;
    final presets = _savedOrRow(row).alternatives
        .where((preset) => _matchesPreset(SatelliteMode.aprs, preset))
        .toList();
    if (presets.isEmpty) return null;
    final byFrequency = {
      for (final preset in presets) preset['downlinkHz']: preset,
    };
    final heard =
        (feed?.issModes(now) ?? const [])
            .where((report) => report.status == 'Heard')
            .toList()
          ..sort((first, second) {
            final byTime = second.at.compareTo(first.at);
            return byTime == 0 ? first.mode.compareTo(second.mode) : byTime;
          });
    for (final report in heard) {
      final frequency = switch (report.mode) {
        'UHF APRS' => 437825000,
        'VHF APRS' => 145825000,
        _ => null,
      };
      if (frequency == null) continue;
      if (byFrequency[frequency]?['id'] case final String presetId) {
        return (
          id: presetId,
          label: report.mode,
          downlinkHz: frequency,
          lastHeardAt: report.at,
          isFallback: false,
        );
      }
    }
    final fallback = byFrequency[437825000] ?? presets.first;
    final frequency = fallback['downlinkHz'] as num?;
    final band = switch (frequency) {
      437825000 => 'UHF APRS',
      145825000 => 'VHF APRS',
      _ => null,
    };
    final id = fallback['id'] as String?;
    return id == null
        ? null
        : (
            id: id,
            label: band ?? fallback['name'] as String,
            downlinkHz: frequency,
            lastHeardAt: band == null ? null : feed?.issLastHeard(band, now),
            isFallback: true,
          );
  }

  static bool _matchesDefault(
    SatelliteMode mode,
    Satellite satellite,
    Satellite row,
  ) => mode.matches(
    name: satellite.name,
    downlinkMode: satellite.downlinkMode ?? row.downlinkMode,
    uplinkMode: satellite.uplinkMode ?? row.uplinkMode,
    twoWay:
        (satellite.downlink ?? row.downlink) != null &&
        (satellite.uplink ?? row.uplink) != null,
    linearTuning: satellite.linearTuning != null,
  );

  static bool _matchesPreset(SatelliteMode mode, StationMessage preset) =>
      mode.matches(
        name: '${preset['name'] ?? ''} ${preset['id'] ?? ''}',
        downlinkMode: preset['downlinkMode'] as String?,
        uplinkMode: preset['uplinkMode'] as String?,
        twoWay: preset['downlinkHz'] != null && preset['uplinkHz'] != null,
        linearTuning: preset['linearTuning'] != null,
      );
}
