import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:satellite_station/amsat_status.dart';
import 'package:satellite_station/bridge.dart';
import 'package:satellite_station/local_amsat_status.dart';

void main() {
  test('uses AMSAT directly and retains downloaded reports offline', () async {
    final directory = await Directory.systemTemp.createTemp('amsat-phone-');
    addTearDown(() => directory.delete(recursive: true));
    final visited = <Uri>[];
    final report = {
      'name': 'ISS_[FM]',
      'satellite_display_name': 'ISS FM voice',
      'report': 'Heard',
      'observation_time': '2026-12-15T10:00:00Z',
    };
    final status = LocalAmsatStatus(
      directory,
      download: (uri) async {
        visited.add(uri);
        return {
          'data': switch (uri.path.split('/').last) {
            'reports.php' => [
              {...report, 'norad_cat_id': 25544},
            ],
            'summary.php' => [report],
            _ => [
              {'name': 'ISS_[FM]', 'norad_cat_id': 25544},
            ],
          },
        };
      },
    );
    addTearDown(status.close);
    final events = <StationMessage>[];
    await status.start(events.add);
    expect(visited.map((uri) => uri.host).toSet(), {'status.amsat.org'});
    expect(events.last['failed'], false);
    final now = DateTime.utc(2026, 12, 15, 11);
    final feed = AmsatStatusFeed.fromJson(events.last);
    expect(feed.issModes(now).single.status, 'Heard');
    expect(feed.heardWithin(25544, 'ISS', now, 48), isTrue);
    status.close();

    final offline = LocalAmsatStatus(
      directory,
      download: (_) async => throw const SocketException('Offline'),
    );
    addTearDown(offline.close);
    events.clear();
    await offline.start(events.add);
    expect(events.first['failed'], true);
    expect(
      AmsatStatusFeed.fromJson(events.last).issModes(now).single.status,
      'Heard',
    );
  });
}
