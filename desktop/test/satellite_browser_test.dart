import 'package:flutter_test/flutter_test.dart';
import 'package:satellite_station/amsat_status.dart';
import 'package:satellite_station/bridge.dart';
import 'package:satellite_station/satellite_browser.dart';

const _query = {'source': 'amsat', 'minimumElevation': 5, 'useRotator': false};

StationMessage _prediction(StationMessage request, int noradId, String name) =>
    {
      'requestId': request['requestId'],
      'group': request['group'],
      'minimumElevation': 5,
      'unavailable': 0,
      'satellites': [
        {'noradId': noradId, 'name': name},
      ],
    };

void main() {
  test('ISS APRS follows latest heard band when APRS is the selected mode', () {
    final browser = SatelliteBrowser((_) {});
    browser.readInitialCatalog({
      'satellites': [
        {
          'noradId': 25544,
          'name': 'ISS FM voice repeater',
          'downlinkHz': 437800000,
          'uplinkHz': 145990000,
          'downlinkMode': 'FM',
          'uplinkMode': 'FM',
          'alternatives': [
            {
              'id': 'aprs-vhf',
              'name': 'ISS APRS VHF',
              'downlinkHz': 145825000,
              'downlinkMode': 'DATA-FM',
            },
            {
              'id': 'aprs-uhf',
              'name': 'ISS APRS UHF',
              'downlinkHz': 437825000,
              'downlinkMode': 'DATA-FM',
            },
          ],
        },
      ],
    });
    final iss = browser.selected!;
    final now = DateTime.utc(2026, 12, 17, 0);
    AmsatObservation report(String band, String status, Duration ago) =>
        AmsatObservation(
          name: 'ISS_[${band}_Digi]',
          displayName: 'ISS $band packet',
          noradId: 25544,
          status: status,
          at: now.subtract(ago),
        );
    final recentVhf = AmsatStatusFeed(
      observations: [
        report('UHF', 'Heard', const Duration(hours: 2)),
        report('VHF', 'Heard', const Duration(minutes: 15)),
      ],
    );
    final telemetry = AmsatStatusFeed(
      observations: [
        ...recentVhf.observations,
        report('VHF', 'Telemetry only', const Duration(minutes: 10)),
      ],
    );
    browser.restoreFilters(includeVisible: false, modeNames: ['aprs']);
    expect(browser.preferredPreset(iss, feed: recentVhf, now: now), 'aprs-vhf');
    expect(browser.issAprsChoice(iss, feed: recentVhf, now: now), (
      id: 'aprs-vhf',
      label: 'VHF APRS',
      downlinkHz: 145825000,
      lastHeardAt: now.subtract(const Duration(minutes: 15)),
      isFallback: false,
    ));
    expect(browser.preferredPreset(iss, feed: telemetry, now: now), 'aprs-uhf');
    expect(browser.preferredPreset(iss, feed: null, now: now), 'aprs-uhf');
    expect(browser.issAprsChoice(iss, feed: null, now: now), (
      id: 'aprs-uhf',
      label: 'UHF APRS',
      downlinkHz: 437825000,
      lastHeardAt: null,
      isFallback: true,
    ));
    final historical = AmsatStatusFeed(
      lastHeard: [
        report('UHF', 'Heard', const Duration(days: 2)),
        report('VHF', 'Heard', const Duration(days: 1, hours: 1)),
      ],
      observations: [report('UHF', 'Not heard', const Duration(minutes: 5))],
    );
    expect(browser.issAprsChoice(iss, feed: historical, now: now), (
      id: 'aprs-uhf',
      label: 'UHF APRS',
      downlinkHz: 437825000,
      lastHeardAt: now.subtract(const Duration(days: 2)),
      isFallback: true,
    ));

    browser.restoreFilters(includeVisible: false, modeNames: ['fm', 'aprs']);
    expect(browser.matchedModes(iss), [SatelliteMode.fm, SatelliteMode.aprs]);
    expect(browser.preferredPreset(iss, feed: recentVhf, now: now), 'aprs-vhf');
    browser.restoreFilters(includeVisible: false, modeNames: ['fm', 'linear']);
    expect(
      browser.preferredPreset(
        iss,
        currentPreset: 'aprs-uhf',
        feed: recentVhf,
        now: now,
      ),
      isNull,
    );
  });

  test('late catalog replies cannot replace the new tab or group', () {
    final sent = <StationMessage>[];
    final browser = SatelliteBrowser(sent.add);
    final now = DateTime.utc(2026, 12, 16, 23);

    browser.open(CatalogTab.upcoming);
    browser.request(_query);
    final oldUpcoming = sent.last;
    browser.open(CatalogTab.visible);
    browser.request(_query);
    final oldVisible = sent.last;
    browser.changeGroup('noaa');
    browser.open(CatalogTab.upcoming);
    browser.request(_query);
    final current = sent.last;

    browser.readPrediction(
      _prediction(oldVisible, 25544, 'Old visibility'),
      CatalogTab.visible,
      now,
    );
    browser.readPrediction(
      _prediction(oldUpcoming, 25544, 'Old upcoming'),
      CatalogTab.upcoming,
      now,
    );
    browser.readPrediction(
      _prediction(current, 25544, 'Wrong group')..['group'] = 'all',
      CatalogTab.upcoming,
      now,
    );
    expect(browser.scanning, isTrue);
    expect(browser.rowsForTab(null, now).rows, isEmpty);

    browser.readPrediction(
      _prediction(current, 33591, 'NOAA 19'),
      CatalogTab.upcoming,
      now,
    );
    expect(browser.scanning, isFalse);
    expect(browser.rowsForTab(null, now).rows.single.id, 33591);
  });

  test('a pass start invalidates a pending catalog reply and retries', () {
    final sent = <StationMessage>[];
    final browser = SatelliteBrowser(sent.add);
    final now = DateTime.utc(2026, 12, 16, 23);
    browser.open(CatalogTab.upcoming);
    browser.request(_query);
    final cancelled = sent.last;

    browser.passStarting(now);
    browser.readPrediction(
      _prediction(cancelled, 25544, 'Cancelled request'),
      CatalogTab.upcoming,
      now,
    );
    expect(browser.rowsForTab(null, now).rows, isEmpty);

    browser.refreshDue(now, _query);
    final retry = sent.last;
    browser.refreshDue(now, _query);
    expect(sent, hasLength(2));
    expect(retry['command'], 'upcoming');
    expect(retry['requestId'], isNot(cancelled['requestId']));

    browser.readPrediction(
      _prediction(retry, 25544, 'ISS'),
      CatalogTab.upcoming,
      now,
    );
    expect(browser.rowsForTab(null, now).rows.single.name, 'ISS');
  });
}
