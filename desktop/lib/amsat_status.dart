import 'bridge.dart';

const amsatAttribution =
    'Satellite status data: AMSAT, https://status.amsat.org';

const _issServices = {
  'ISS_[FM]': 'FM voice',
  'ISS_[UHF_Digi]': 'UHF APRS',
  'ISS_[VHF_Digi]': 'VHF APRS',
  'ISS_[SSTV]': 'SSTV',
  'ISS_[DATV]': 'HamTV',
  'ISS_[Crew]': 'Crew radio',
};

class AmsatObservation {
  const AmsatObservation({
    required this.name,
    required this.displayName,
    required this.noradId,
    required this.status,
    required this.at,
  });

  final String name;
  final String displayName;
  final int? noradId;
  final String status;
  final DateTime at;
}

class AmsatStatusFeed {
  const AmsatStatusFeed({
    this.observations = const [],
    this.failed = false,
    this.lastHeard,
    this.heardFailed = false,
  });

  factory AmsatStatusFeed.fromJson(StationMessage event) => AmsatStatusFeed(
    failed: event['failed'] == true,
    observations: _parseObservations(event['reports'] as List),
    lastHeard: switch (event['lastHeard']) {
      final List rows => _parseObservations(rows),
      _ => null,
    },
    heardFailed: event['heardFailed'] == true,
  );

  final List<AmsatObservation> observations;
  final bool failed;
  final List<AmsatObservation>? lastHeard;
  final bool heardFailed;

  static const reportWindow = Duration(hours: 24);
  static const maxHeardHours = 720;

  static List<AmsatObservation> _parseObservations(List rows) => [
    for (final row in rows)
      if (row case {
        'name': final String name,
        'displayName': final String displayName,
        'status': final String status,
        'at': final String timestamp,
      })
        AmsatObservation(
          name: name,
          displayName: displayName,
          noradId: row['noradId'] as int?,
          status: status,
          at: DateTime.parse(timestamp),
        ),
  ];

  Iterable<AmsatObservation> heardReports(int hours) =>
      lastHeard ??
      (hours <= reportWindow.inHours
          ? observations.where((report) => report.status == 'Heard')
          : const []);

  bool heardWithin(int id, String name, DateTime now, int hours) {
    final satellite = _normalize(name);
    final cutoff = now.subtract(Duration(hours: hours));
    return heardReports(hours).any(
      (report) =>
          report.at.isAfter(cutoff) && _matchesSatellite(report, id, satellite),
    );
  }

  List<({String mode, String status, DateTime at})> issModes(DateTime now) {
    final cutoff = now.subtract(reportWindow);
    final latest = <String, ({DateTime at, Set<String> statuses})>{};
    for (final report in observations) {
      if (!_issServices.containsKey(report.name) ||
          (report.noradId != null && report.noradId != 25544) ||
          !report.at.isAfter(cutoff)) {
        continue;
      }
      final previous = latest[report.name];
      if (previous == null || report.at.isAfter(previous.at)) {
        latest[report.name] = (at: report.at, statuses: {report.status});
      } else if (report.at.isAtSameMomentAs(previous.at)) {
        previous.statuses.add(report.status);
      }
    }
    return [
      for (final service in _issServices.entries)
        if (latest[service.key] case final report?)
          (
            mode: service.value,
            status: report.statuses.length == 1
                ? report.statuses.single
                : 'Conflicting reports',
            at: report.at,
          ),
    ];
  }

  DateTime? issLastHeard(String mode, DateTime now) {
    DateTime? latest;
    for (final report in observations.followedBy(lastHeard ?? const [])) {
      if (_issServices[report.name] != mode ||
          (report.noradId != null && report.noradId != 25544) ||
          report.status != 'Heard' ||
          report.at.isAfter(now)) {
        continue;
      }
      if (latest == null || report.at.isAfter(latest)) latest = report.at;
    }
    return latest;
  }

  List<AmsatObservation> forSatellite({
    required int noradId,
    required String name,
    required DateTime now,
  }) {
    final satellite = _normalize(name);
    final service = switch (noradId) {
      25544 when satellite.contains(' FM') || satellite.contains('REPEATER') =>
        'ISS_[FM]',
      25544
          when satellite.contains('UHF') &&
              (satellite.contains('DIGI') || satellite.contains('APRS')) =>
        'ISS_[UHF_Digi]',
      25544
          when satellite.contains('VHF') &&
              (satellite.contains('DIGI') || satellite.contains('APRS')) =>
        'ISS_[VHF_Digi]',
      25544 when satellite.contains('SSTV') => 'ISS_[SSTV]',
      7530 when satellite.contains('MODE B') => 'AO-7_[U/v]',
      7530 when satellite.contains('MODE A') => 'AO-7_[V/a]',
      _ => null,
    };
    final cutoff = now.subtract(reportWindow);
    return observations.where((report) {
      if (!report.at.isAfter(cutoff)) return false;
      if (service != null && report.name != service) return false;
      return _matchesSatellite(report, noradId, satellite);
    }).toList();
  }

  static bool _matchesSatellite(AmsatObservation report, int id, String name) {
    if (report.noradId != null) return report.noradId == id;
    final base = _normalize(report.name.split('_[').first);
    return base.isNotEmpty && (name == base || name.startsWith('$base '));
  }
}

typedef AmsatCatalogComment = ({String text, Uri? url});

Uri? _amsatPage(Object? value) {
  final uri = value is String ? Uri.tryParse(value) : null;
  return uri != null &&
          uri.scheme == 'https' &&
          uri.userInfo.isEmpty &&
          !uri.hasPort &&
          const {
            'amsat.org',
            'www.amsat.org',
            'status.amsat.org',
          }.contains(uri.host)
      ? uri
      : null;
}

class AmsatCatalogComments {
  const AmsatCatalogComments([this.entries = const []]);

  factory AmsatCatalogComments.fromJson(List rows) => AmsatCatalogComments([
    for (final row in rows)
      if (row case {
        'names': final List names,
        'text': final String text,
        'category': final String category,
      })
        (
          names: names.whereType<String>().map(_normalize).toList(),
          comment: (text: text, url: _amsatPage(row['url'])),
          category: category,
        ),
  ]);

  final List<
    ({List<String> names, AmsatCatalogComment comment, String category})
  >
  entries;

  AmsatCatalogComment? forName(String? name, {String? fallback}) {
    if (name == null) return null;
    final primary = _normalize(name);
    final names = [
      primary,
      if (fallback != null) _normalize(fallback),
      for (final match in RegExp(r'\(([^)]+)\)').allMatches(name))
        _normalize(match[1]!),
    ];
    final service = switch (primary) {
      _ when RegExp(r'\b(APRS|DIGI|PACKET)\b').hasMatch(primary) => 'packet',
      _ when RegExp(r'\b(SSTV|SSDV|HAMTV)\b').hasMatch(primary) => 'image',
      _ when RegExp(r'\b(FM|REPEATER)\b').hasMatch(primary) => 'fm',
      _ when RegExp(r'\b(LINEAR|USB|LSB)\b').hasMatch(primary) => 'linear',
      _ => null,
    };
    var best = 0;
    AmsatCatalogComment? match;
    for (final entry in entries) {
      for (final alias in entry.names.where((alias) => alias.isNotEmpty)) {
        final base = alias.replaceFirst(RegExp(r' MODE [AB]$'), '');
        for (final candidate in names) {
          final score = candidate == alias || candidate.startsWith('$alias ')
              ? alias.length + 10
              : candidate == base
              ? base.length
              : 0;
          if (score == 0) continue;
          final ranked = score + (entry.category == service ? 100 : 0);
          if (ranked > best) {
            best = ranked;
            match = entry.comment;
          }
        }
      }
    }
    return match;
  }
}

String _normalize(String value) => value
    .toUpperCase()
    .replaceAllMapped(RegExp(r'(?<=[A-Z])(?=\d)|(?<=\d)(?=[A-Z])'), (_) => ' ')
    .replaceAll(RegExp(r'[^A-Z0-9]+'), ' ')
    .trim()
    .replaceAllMapped(RegExp(r'\b0+(\d+)\b'), (match) => match[1]!);
