import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'bridge.dart';
import 'observer_geometry.dart';

const _reportNames = {
  'passes': 'Pass schedule',
  'positions': 'Satellite ephemeris',
  'Sun': 'Sun ephemeris',
  'Moon': 'Moon ephemeris',
};

class OperatorReports extends StatefulWidget {
  const OperatorReports({
    super.key,
    required this.connection,
    required this.station,
    this.satellite,
    this.preview,
    this.celestial = true,
  });

  final StationConnection connection;
  final StationMessage station;
  final String? satellite;
  final StationMessage? preview;
  final bool celestial;

  @override
  State<OperatorReports> createState() => _OperatorReportsState();
}

class _OperatorReportsState extends State<OperatorReports> {
  final _grid = TextEditingController();
  final _form = GlobalKey<FormState>();
  late final StreamSubscription<StationMessage> _events;
  late StationMessage? _position = widget.preview;
  String _kind = 'passes';
  int _hours = 24;
  int _step = 5;
  bool _allSaved = true;
  bool _loading = false;
  int? _request;
  int _unavailable = 0;
  String? _error;
  List<StationMessage> _rows = [];

  @override
  void initState() {
    super.initState();
    _events = widget.connection.events.listen((event) {
      if (event['type'] == 'sample' || event['type'] == 'preview') {
        setState(() => _position = event);
      }
      if (_request == null || event['requestId'] != _request) return;
      if (event['type'] == 'operatorReport') {
        setState(() {
          _rows = (event['rows'] as List).cast<StationMessage>();
          _unavailable = event['unavailable'] as int? ?? 0;
          _loading = false;
        });
      } else if (event['type'] == 'error' &&
          event['operation'] == 'operatorReport') {
        setState(() {
          _error = event['message'] as String?;
          _loading = false;
        });
      }
    });
  }

  @override
  void dispose() {
    unawaited(_events.cancel());
    _grid.dispose();
    super.dispose();
  }

  void _generate() {
    if (!_form.currentState!.validate()) return;
    setState(() {
      _request = DateTime.now().microsecondsSinceEpoch;
      _rows = [];
      _unavailable = 0;
      _error = null;
      _loading = true;
    });
    widget.connection.send({
      ...widget.station,
      'command': 'operatorReport',
      'requestId': _request,
      'kind': _kind,
      'hours': _hours,
      'stepMinutes': _step,
      'secondGrid': _grid.text.trim(),
      'allSaved': _allSaved,
    });
  }

  List<String> get _columns => switch (_kind) {
    'passes' => [
      'Satellite',
      'AOS (UTC)',
      'LOS (UTC)',
      'Peak (UTC)',
      'Max el (°)',
      'Duration (s)',
      if (_grid.text.trim().isNotEmpty) 'Common visibility (UTC)',
    ],
    'positions' => [
      'Time (UTC)',
      'Az (°)',
      'El (°)',
      'Range (km)',
      'RX (Hz)',
      'TX (Hz)',
      'MA',
      if (_grid.text.trim().isNotEmpty) ...[
        'Second az (°)',
        'Second el (°)',
        'Second range (km)',
      ],
    ],
    _ => ['Time (UTC)', 'Az (°)', 'El (°)', 'RA (h)', 'Dec (°)'],
  };

  String _number(Object? value, [int digits = 1]) =>
      value is num ? value.toStringAsFixed(digits) : '';
  String _time(Object? value) => (value as String? ?? '')
      .replaceFirst('T', ' ')
      .replaceFirst(RegExp(r'\.\d+Z$'), 'Z');

  List<String> _cells(StationMessage row) {
    final second = row['secondObserver'] as StationMessage?;
    return switch (_kind) {
      'passes' => [
        row['satellite'] as String,
        _time(row['aos']),
        _time(row['los']),
        _time(row['peak']),
        _number(row['maximumDeg']),
        _number(row['durationSeconds'], 0),
        if (_grid.text.trim().isNotEmpty)
          (row['commonVisibility'] as List)
              .cast<StationMessage>()
              .map(
                (interval) =>
                    '${_time(interval['from'])} – ${_time(interval['through'])}',
              )
              .join(' / '),
      ],
      'positions' => [
        _time(row['at']),
        _number(row['azimuthDeg']),
        _number(row['elevationDeg']),
        _number(row['rangeKm']),
        _number(row['rxHz'], 0),
        _number(row['txHz'], 0),
        _number(row['orbitPhase']),
        if (_grid.text.trim().isNotEmpty) ...[
          _number(second?['azimuthDeg']),
          _number(second?['elevationDeg']),
          _number(second?['rangeKm']),
        ],
      ],
      _ => [
        _time(row['at']),
        _number(row['azimuthDeg']),
        _number(row['elevationDeg']),
        _number(row['raHours'], 3),
        _number(row['declinationDeg'], 2),
      ],
    };
  }

  String _csv() {
    String escape(String cell) {
      final text = RegExp(r'^[=+@]|^-\D').hasMatch(cell) ? "'$cell" : cell;
      return '"${text.replaceAll('"', '""')}"';
    }

    return [
      _columns,
      ..._rows.map(_cells),
    ].map((row) => row.map(escape).join(',')).join('\r\n');
  }

  Future<void> _copyCsv() async {
    await Clipboard.setData(ClipboardData(text: _csv()));
    if (mounted) {
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(const SnackBar(content: Text('Report copied as CSV')));
    }
  }

  Future<void> _saveCsv() async {
    try {
      final home =
          Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
      final downloads = home == null
          ? null
          : Directory('$home${Platform.pathSeparator}Downloads');
      final directory = downloads != null && await downloads.exists()
          ? downloads
          : await Directory.systemTemp.createTemp('satellite-station-report-');
      final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(
        ':',
        '-',
      );
      final file = File.fromUri(
        directory.uri.resolve('satellite-station-$_kind-$stamp.csv'),
      );
      await file.writeAsString(_csv());
      if (mounted) {
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text('Saved ${file.path}')));
      }
    } catch (error) {
      if (mounted) setState(() => _error = 'Could not save the CSV. $error');
    }
  }

  Future<void> _print() async {
    const escape = HtmlEscape();
    final title = escape.convert(_reportNames[_kind]!);
    String cells(List<String> row, String tag) =>
        row.map((value) => '<$tag>${escape.convert(value)}</$tag>').join();
    try {
      final folder = await Directory.systemTemp.createTemp(
        'satellite-station-report-',
      );
      final file = File.fromUri(folder.uri.resolve('report.html'));
      await file.writeAsString(
        '<!doctype html><meta charset="utf-8"><title>$title</title>'
        '<style>body{font:14px system-ui;margin:2rem}th,td{border:1px solid #aaa;padding:.3rem;text-align:left}'
        'table{border-collapse:collapse}thead{display:table-header-group}@media print{button{display:none}}</style>'
        '<button onclick="window.print()">Print or save PDF</button><h1>$title</h1>'
        '<table><thead><tr>${cells(_columns, 'th')}</tr></thead><tbody>'
        '${_rows.map((row) => '<tr>${cells(_cells(row), 'td')}</tr>').join()}</tbody></table>',
      );
      if (!await launchUrl(file.uri, mode: LaunchMode.externalApplication)) {
        throw FileSystemException('Open the saved report', file.path);
      }
    } catch (error) {
      if (mounted)
        setState(() => _error = 'Could not open the printable report. $error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final satelliteBased = _kind == 'passes' || _kind == 'positions';
    final desktop =
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.linux;
    final phase = _position?['orbitPhase'] as num?;
    final squint = _position?['nadirSquintDeg'] as num?;
    final grid = gridCenter(_grid.text);
    final extraSite = grid == null
        ? null
        : observerGeometry(_position, grid.latitude, grid.longitude);
    return AlertDialog(
      title: const Text('Pass reports and ephemerides'),
      content: SizedBox(
        width: 760,
        height: 510,
        child: Form(
          key: _form,
          child: ListView(
            children: [
              DropdownButtonFormField<String>(
                initialValue: _kind,
                decoration: const InputDecoration(labelText: 'Report'),
                items: [
                  for (final entry in _reportNames.entries)
                    if (widget.celestial ||
                        entry.key == 'passes' ||
                        entry.key == 'positions')
                      DropdownMenuItem(
                        value: entry.key,
                        child: Text(entry.value),
                      ),
                ],
                onChanged: _loading
                    ? null
                    : (value) => setState(() {
                        _kind = value!;
                        _rows = [];
                        _hours = _hours > 48 && _kind != 'passes' ? 24 : _hours;
                      }),
              ),
              const SizedBox(height: 8),
              if (satelliteBased && widget.satellite != null)
                Text('Selected satellite · ${widget.satellite}'),
              if (satelliteBased && phase != null && squint != null)
                Tooltip(
                  message:
                      'Nadir squint assumes an Earth-pointing antenna on the spacecraft.',
                  child: Text(
                    'Orbital phase (MA) ${_number(phase)} of 256 · Nadir squint ${_number(squint)}°',
                  ),
                ),
              if (_kind == 'passes')
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Include all saved satellites'),
                  value: _allSaved,
                  onChanged: _loading
                      ? null
                      : (value) => setState(() => _allSaved = value!),
                ),
              if (satelliteBased)
                TextFormField(
                  controller: _grid,
                  enabled: !_loading,
                  textCapitalization: TextCapitalization.characters,
                  decoration: const InputDecoration(
                    labelText: 'Second observer grid (optional)',
                  ),
                  onChanged: (_) => setState(() => _rows = []),
                  validator: (value) =>
                      value == null ||
                          value.trim().isEmpty ||
                          gridCenter(value) != null
                      ? null
                      : 'Enter a 4-, 6-, or 8-character Maidenhead grid.',
                ),
              if (satelliteBased && extraSite != null)
                Text(
                  'Second observer now · Az ${_number(extraSite['azimuthDeg'])}° · '
                  'El ${_number(extraSite['elevationDeg'])}° · Range ${_number(extraSite['rangeKm'])} km',
                ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 12,
                children: [
                  DropdownButton<int>(
                    value: _hours,
                    items: [
                      for (final hours in [
                        6,
                        12,
                        24,
                        48,
                        if (_kind == 'passes') 168,
                      ])
                        DropdownMenuItem(
                          value: hours,
                          child: Text('Next $hours hours'),
                        ),
                    ],
                    onChanged: _loading
                        ? null
                        : (value) => setState(() => _hours = value!),
                  ),
                  if (_kind != 'passes')
                    DropdownButton<int>(
                      value: _step,
                      items: [
                        for (final step in [1, 5, 15, 30, 60])
                          DropdownMenuItem(
                            value: step,
                            child: Text('Every $step min'),
                          ),
                      ],
                      onChanged: _loading
                          ? null
                          : (value) => setState(() => _step = value!),
                    ),
                ],
              ),
              if (_loading) const LinearProgressIndicator(),
              if (_error case final error?)
                Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (_unavailable > 0)
                Text('Keps unavailable for $_unavailable satellites.'),
              if (_request != null &&
                  !_loading &&
                  _rows.isEmpty &&
                  _error == null)
                const Text('No results.'),
              if (_rows.isNotEmpty) ...[
                Text('${_rows.length} rows · UTC'),
                if (_rows.length > 30)
                  const Text(
                    'Showing the first 30 rows. CSV and print include the complete report.',
                  ),
                ..._rows
                    .take(30)
                    .map(
                      (row) => ListTile(
                        dense: true,
                        title: Text(_cells(row).first),
                        subtitle: Text(
                          [
                            for (final (index, text) in _cells(row).indexed)
                              if (index > 0 && text.isNotEmpty)
                                '${_columns[index]} $text',
                          ].join(' · '),
                        ),
                      ),
                    ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
        if (_rows.isNotEmpty)
          TextButton(onPressed: _copyCsv, child: const Text('Copy CSV')),
        if (_rows.isNotEmpty && desktop)
          TextButton(onPressed: _saveCsv, child: const Text('Save CSV')),
        if (_rows.isNotEmpty && desktop)
          TextButton(onPressed: _print, child: const Text('Print / PDF')),
        FilledButton(
          onPressed:
              _loading ||
                  (_kind == 'positions' && widget.satellite == null) ||
                  (_kind == 'passes' && !_allSaved && widget.satellite == null)
              ? null
              : _generate,
          child: const Text('Generate'),
        ),
      ],
    );
  }
}
