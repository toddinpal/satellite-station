import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:satellite_observer/satellite_observer.dart';

import 'bridge.dart';

const localOrbitRefreshInterval = Duration(hours: 2);
const _maxCatalogBytes = 8 * 1024 * 1024;

class LocalElements {
  const LocalElements(this.id, this.name, this.source, this.elements);

  final int id;
  final String name;
  final String source;
  final GpElements elements;

  bool freshAt(DateTime time) {
    final age = time.difference(elements.epoch);
    return age <= const Duration(days: 7) && age >= const Duration(days: -1);
  }

  StationMessage get readout => {
    'source': source,
    'epoch': elements.epoch.toIso8601String(),
  };
}

List<LocalElements> parseLocalElements(String body, String source) {
  final result = <LocalElements>[];
  if (body.trimLeft().startsWith('[')) {
    final rows = jsonDecode(body) as List;
    for (final row in rows.whereType<StationMessage>()) {
      try {
        final id = int.parse('${row['NORAD_CAT_ID']}');
        final name = row['OBJECT_NAME'] as String;
        final value = row['EPOCH'] as String;
        final epoch = DateTime.parse(
          RegExp(r'(?:Z|[+-]\d\d:\d\d)$', caseSensitive: false).hasMatch(value)
              ? value
              : '${value}Z',
        ).toUtc();
        double number(String key) => double.parse('${row[key]}');
        final elements = GpElements.fromMeanElements(
          name: name,
          epoch: epoch,
          inclinationDeg: number('INCLINATION'),
          raanDeg: number('RA_OF_ASC_NODE'),
          eccentricity: number('ECCENTRICITY'),
          argPerigeeDeg: number('ARG_OF_PERICENTER'),
          meanAnomalyDeg: number('MEAN_ANOMALY'),
          meanMotionRevPerDay: number('MEAN_MOTION'),
          bStar: number('BSTAR'),
          meanMotionDotRevPerDay2: number('MEAN_MOTION_DOT'),
          meanMotionDdotRevPerDay3: number('MEAN_MOTION_DDOT'),
        );
        result.add(LocalElements(id, name, source, elements));
      } catch (_) {
        // A malformed record may coexist with usable orbital data.
      }
    }
  } else {
    final lines = const LineSplitter().convert(body);
    for (var index = 0; index + 1 < lines.length; index++) {
      final first = lines[index];
      final second = lines[index + 1];
      if (!first.startsWith('1 ') || !second.startsWith('2 ')) continue;
      try {
        final id = int.parse(first.substring(2, 7).trim());
        final previous = index == 0 ? '' : lines[index - 1].trim();
        final name = previous.isEmpty || previous.startsWith('2 ')
            ? 'NORAD $id'
            : previous.replaceFirst(RegExp(r'^0 '), '');
        result.add(
          LocalElements(
            id,
            name,
            source,
            GpElements.fromTle(first, second, name: name),
          ),
        );
      } catch (_) {
        // A malformed record may coexist with usable orbital data.
      }
    }
  }
  if (result.isEmpty)
    throw const FormatException('No usable orbital elements.');
  return result;
}

Map<int, LocalElements> newestLocalElements(Iterable<LocalElements> records) {
  final results = <int, LocalElements>{};
  for (final record in records) {
    final previous = results[record.id];
    if (previous == null ||
        record.elements.epoch.isAfter(previous.elements.epoch)) {
      results[record.id] = record;
    }
  }
  return results;
}

class LocalOrbitFeed {
  const LocalOrbitFeed(this.name, this.url);
  final String name;
  final Uri url;
}

class LocalOrbitCache {
  LocalOrbitCache(
    this.directory, {
    required this.now,
    this.download = _download,
  });

  final Directory directory;
  final DateTime Function() now;
  final Future<String> Function(Uri) download;
  final _entries = <Uri, ({DateTime at, List<LocalElements> elements})>{};
  final _inFlight = <Uri, Future<bool>>{};
  final _selectionAttempts = <Uri, DateTime>{};

  File _file(LocalOrbitFeed feed) => File.fromUri(
    directory.uri.resolve(
      'elements-${sha256.convert(utf8.encode(feed.url.toString()))}.json',
    ),
  );

  Iterable<LocalElements> records(Iterable<LocalOrbitFeed> feeds) sync* {
    for (final feed in feeds) {
      yield* _entries[feed.url]?.elements ?? const [];
    }
  }

  DateTime? lastDownload(Iterable<LocalOrbitFeed> feeds) {
    DateTime? oldest;
    for (final feed in feeds) {
      final at = _entries[feed.url]?.at;
      if (at == null) continue;
      if (oldest == null || at.isBefore(oldest)) oldest = at;
    }
    return oldest;
  }

  Future<void> restore(Iterable<LocalOrbitFeed> feeds) async {
    for (final feed in feeds) {
      if (_entries.containsKey(feed.url)) continue;
      try {
        final cached =
            jsonDecode(await _file(feed).readAsString()) as StationMessage;
        final elements = parseLocalElements(
          cached['body'] as String,
          feed.name,
        );
        final at = DateTime.parse(cached['at'] as String).toUtc();
        _entries.putIfAbsent(feed.url, () => (at: at, elements: elements));
      } catch (_) {
        // A missing or invalid cache will be filled by the next refresh.
      }
    }
  }

  Future<bool> refresh(LocalOrbitFeed feed, {required bool force}) async {
    final current = _entries[feed.url];
    if (!force &&
        current != null &&
        now().difference(current.at) < localOrbitRefreshInterval) {
      return true;
    }
    return _inFlight.putIfAbsent(feed.url, () async {
      try {
        final body = await download(feed.url);
        final elements = parseLocalElements(body, feed.name);
        final at = now();
        final file = _file(feed);
        final temporary = File('${file.path}.tmp');
        await temporary.writeAsString(
          jsonEncode({'at': at.toIso8601String(), 'body': body}),
          flush: true,
        );
        await temporary.rename(file.path);
        _entries[feed.url] = (at: at, elements: elements);
        return true;
      } catch (_) {
        return false;
      } finally {
        _inFlight.remove(feed.url);
      }
    });
  }

  Future<bool>? refreshForSelection(LocalOrbitFeed feed) {
    final time = now();
    final current = _entries[feed.url]?.at;
    if (current != null &&
        time.difference(current) < localOrbitRefreshInterval * 2) {
      return null;
    }
    if (_inFlight[feed.url] case final pending?) return pending;
    final lastAttempt = _selectionAttempts[feed.url];
    if (lastAttempt != null &&
        time.difference(lastAttempt) < const Duration(minutes: 5)) {
      return null;
    }
    _selectionAttempts[feed.url] = time;
    return refresh(feed, force: false);
  }

  static Future<String> _download(Uri url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      return await (() async {
        final request = await client.getUrl(url);
        final response = await request.close();
        if (response.statusCode != 200)
          throw HttpException('HTTP ${response.statusCode}', uri: url);
        final bytes = <int>[];
        await for (final chunk in response) {
          if (bytes.length + chunk.length > _maxCatalogBytes) {
            throw const FormatException(
              'The orbital element catalog is too large.',
            );
          }
          bytes.addAll(chunk);
        }
        return utf8.decode(bytes);
      })().timeout(const Duration(seconds: 20));
    } finally {
      client.close(force: true);
    }
  }
}

Pass? localPass(
  SatelliteObserver orbit,
  DateTime from,
  double minimum, {
  bool includeInProgress = true,
}) {
  final visible = orbit.lookAngleAt(from).elevationDeg >= minimum;
  final start = visible && includeInProgress
      ? from.subtract(const Duration(days: 1))
      : from;
  for (final pass in orbit.passes(
    from: start,
    to: from.add(const Duration(days: 1)),
    minElevationDeg: minimum,
    sampleStep: const Duration(seconds: 10),
  )) {
    if (!pass.set.utc.isAfter(from)) continue;
    if (!includeInProgress && !pass.rise.utc.isAfter(from)) continue;
    return pass;
  }
  return null;
}

StationMessage localPassTimes(Pass pass, double minimum) => {
  'aosAt': pass.rise.utc.toIso8601String(),
  'losAt': pass.set.utc.toIso8601String(),
  'minimumElevation': minimum,
};

StationMessage localSample(
  SatelliteObserver orbit,
  DateTime time,
  StationMessage target, {
  double dialOffsetHz = 0,
  LocalElements? record,
}) {
  final look = orbit.lookAngleAt(time);
  final point = orbit.subPointAt(time);
  final rx = target['downlinkHz'] as num?;
  final tx = target['uplinkHz'] as num?;
  final tuning = target['linearTuning'] as StationMessage?;
  final factor = 1 - look.rangeRateKmS / 299792.458;
  final correctedRx = rx == null
      ? null
      : ((rx + dialOffsetHz) * factor -
                (tuning?['receiveConverterHz'] as num? ?? 0))
            .round();
  final calibration = tuning?['uplinkCalibrationHz'] as num? ?? 0;
  final uplink = tx == null
      ? null
      : tx +
            calibration +
            (tuning?['inverting'] == true ? -dialOffsetHz : dialOffsetHz);
  final correctedTx = uplink == null
      ? null
      : (uplink / factor - (tuning?['transmitConverterHz'] as num? ?? 0))
            .round();
  final elements = record?.elements;
  final anomaly = elements == null
      ? null
      : elements.meanAnomalyRad +
            time.difference(elements.epoch).inMilliseconds /
                60000 *
                elements.meanMotionRadPerMin;
  return {
    'at': time.toIso8601String(),
    'azimuthDeg': look.azimuthDeg,
    'elevationDeg': look.elevationDeg,
    'rangeKm': look.rangeKm,
    'rangeRateKmS': look.rangeRateKmS,
    if (anomaly != null) 'orbitPhase': (anomaly / (2 * math.pi) % 1) * 256,
    'satelliteLatitudeDeg': point.latitudeDeg,
    'satelliteLongitudeDeg': point.longitudeDeg,
    'satelliteHeightKm': point.altitudeKm,
    if (correctedRx != null) 'rxHz': correctedRx,
    if (rx != null) 'rxDopplerHz': ((rx + dialOffsetHz) * (factor - 1)).round(),
    if (correctedTx != null) 'txHz': correctedTx,
    'downlinkMode': target['downlinkMode'],
    'uplinkMode': target['uplinkMode'],
  };
}

List<List<double>> localPassPath(SatelliteObserver orbit, Pass pass) {
  final duration = pass.duration.inMilliseconds;
  final segments = math.min(120, math.max(1, (duration / 5000).ceil()));
  return List.generate(segments + 1, (index) {
    final at = pass.rise.utc.add(
      Duration(milliseconds: (duration * index / segments).round()),
    );
    final look = orbit.lookAngleAt(at);
    final point = orbit.subPointAt(at);
    return [
      look.azimuthDeg,
      look.elevationDeg,
      point.latitudeDeg,
      point.longitudeDeg,
    ];
  });
}
