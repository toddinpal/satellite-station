import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'bridge.dart';

final _reportsUri = Uri.https('status.amsat.org', '/api/v1/reports.php', {
  'hours': '24',
  'limit': '500',
});
const _statuses = {'Heard', 'Telemetry Only', 'Not Heard', 'Crew Active'};

class LocalAmsatStatus {
  LocalAmsatStatus(Directory directory, {this.download})
    : _file = File.fromUri(directory.uri.resolve('amsat-reports.json'));

  final File _file;
  final Future<StationMessage> Function(Uri)? download;
  Timer? _refresh;
  HttpClient? _client;
  bool _closed = false;
  bool _started = false;

  Future<void> start(void Function(StationMessage) emit) async {
    if (_started || _closed) return;
    _started = true;
    StationMessage saved = {'type': 'amsatStatus', 'reports': []};
    try {
      final stored = jsonDecode(await _file.readAsString()) as StationMessage;
      if (stored['reports'] is List) saved = stored;
    } on Object {
      // Start with an empty feed when the phone has no cache yet.
    }
    if (_closed) return;
    emit({...saved, 'failed': true, 'heardFailed': true});

    Future<void> refresh() async {
      if (_closed) return;
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8);
      _client = client;
      Future<StationMessage> get(Uri uri) async {
        if (download case final read?) return read(uri);
        final request = await client.getUrl(uri);
        request.followRedirects = false;
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        request.headers.set(
          HttpHeaders.userAgentHeader,
          'SatelliteStation-Android',
        );
        final response = await request.close();
        if (response.statusCode != HttpStatus.ok) {
          throw HttpException(
            'AMSAT status returned HTTP ${response.statusCode}.',
          );
        }
        return jsonDecode(await utf8.decoder.bind(response).join())
            as StationMessage;
      }

      Future<List<StationMessage>?> attempt(
        Future<List<StationMessage>> Function() fetch,
      ) async {
        try {
          return await fetch().timeout(const Duration(seconds: 15));
        } on Object {
          return null;
        }
      }

      try {
        final [reports, heard] = await Future.wait([
          attempt(() => _latestReports(get)),
          attempt(() => _recentlyHeard(get)),
        ]);
        if (_closed) return;
        saved = {
          ...saved,
          if (reports != null) 'reports': reports,
          if (heard != null) 'lastHeard': heard,
        };
        emit({
          ...saved,
          'failed': reports == null,
          'heardFailed': heard == null,
        });
        if (reports != null || heard != null) {
          try {
            final temporary = File('${_file.path}.tmp');
            await temporary.writeAsString(jsonEncode(saved), flush: true);
            await temporary.rename(_file.path);
          } on FileSystemException {
            // Fresh reports are still available for this session.
          }
        }
      } finally {
        client.close(force: true);
        _client = null;
        if (!_closed) {
          _refresh = Timer(
            const Duration(minutes: 15),
            () => unawaited(refresh()),
          );
        }
      }
    }

    await refresh();
  }

  void close() {
    _closed = true;
    _refresh?.cancel();
    _client?.close(force: true);
  }
}

StationMessage? _report(StationMessage row) {
  final name = row['name'];
  final status = row['report'];
  final rawTime =
      row['observation_time'] ??
      row['latest_observation_time'] ??
      row['latest_reported_time'];
  final at = rawTime is String ? DateTime.tryParse(rawTime)?.toUtc() : null;
  if (name is! String ||
      name.isEmpty ||
      !_statuses.contains(status) ||
      at == null) {
    return null;
  }
  return {
    'name': name,
    'displayName': row['satellite_display_name'] is String
        ? row['satellite_display_name']
        : name.replaceAll('_', ' '),
    'noradId': row['norad_cat_id'] is int ? row['norad_cat_id'] : null,
    'status': status,
    'at': at.toIso8601String(),
  };
}

Future<List<StationMessage>> _latestReports(
  Future<StationMessage> Function(Uri) get,
) async {
  final reports = <(int?, String), List<StationMessage>>{};
  final visited = <Uri>{};
  Uri? page = _reportsUri;
  while (page != null) {
    if (visited.length >= 20 || !visited.add(page)) {
      throw const FormatException('Invalid AMSAT report pagination.');
    }
    final body = await get(page);
    for (final row in (body['data'] as List).whereType<StationMessage>()) {
      final report = _report(row);
      if (report == null) continue;
      final key = (report['noradId'] as int?, report['name'] as String);
      final existing = reports[key];
      final at = report['at'] as String;
      if (existing == null ||
          at.compareTo(existing.first['at'] as String) > 0) {
        reports[key] = [report];
      } else if (at == existing.first['at'] &&
          !existing.any((item) => item['status'] == report['status'])) {
        existing.add(report);
      }
    }
    final next = (body['links'] as StationMessage?)?['next'];
    page = next == null ? null : _reportsUri.resolve(next as String);
    if (page != null &&
        (page.origin != _reportsUri.origin ||
            page.path != _reportsUri.path ||
            page.userInfo.isNotEmpty ||
            (page.queryParameters['cursor'] ?? '').isEmpty)) {
      throw const FormatException('Invalid AMSAT report page link.');
    }
  }
  return reports.values.expand((rows) => rows).toList();
}

Future<List<StationMessage>> _recentlyHeard(
  Future<StationMessage> Function(Uri) get,
) async {
  final [summary, catalog] = await Future.wait([
    get(_reportsUri.resolve('summary.php?hours=720')),
    get(_reportsUri.resolve('catalog.php')),
  ]);
  final ids = {
    for (final row in (catalog['data'] as List).whereType<StationMessage>())
      row['name']: row['norad_cat_id'],
  };
  return [
    for (final row in (summary['data'] as List).whereType<StationMessage>())
      if (row['report'] == 'Heard')
        if (_report({
              ...row,
              'norad_cat_id': row['norad_cat_id'] ?? ids[row['name']],
            })
            case final report?)
          report,
  ];
}
