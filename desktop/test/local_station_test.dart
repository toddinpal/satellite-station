import 'dart:io';
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:satellite_station/bridge.dart';
import 'package:satellite_station/field_hardware.dart';
import 'package:satellite_station/local_orbits.dart';
import 'package:satellite_station/local_station_connection.dart';
import 'package:satellite_station/ptt_button.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'field selection reuses Keps until two refresh intervals have passed',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'satellite-selection-test',
      );
      addTearDown(() => directory.delete(recursive: true));
      final feed = LocalOrbitFeed(
        'Fixture',
        Uri.parse('https://example.test/elements'),
      );
      var now = DateTime.utc(2019, 6, 5, 19);
      var downloads = 0;
      final cache = LocalOrbitCache(
        directory,
        now: () => now,
        download: (_) async {
          downloads++;
          return _tle;
        },
      );
      expect(await cache.refresh(feed, force: true), isTrue);
      now = now.add(const Duration(hours: 3));
      expect(cache.refreshForSelection(feed), isNull);
      expect(cache.records([feed]).single.id, 25544);
      expect(downloads, 1);
      now = now.add(const Duration(hours: 1));
      final refresh = cache.refreshForSelection(feed);
      expect(refresh, isNotNull);
      expect(cache.records([feed]).single.id, 25544);
      expect(await refresh, isTrue);
      expect(downloads, 2);
      expect(cache.refreshForSelection(feed), isNull);
    },
  );

  testWidgets(
    'field PTT releases when a held touch is cancelled during setup',
    (tester) async {
      const channel = MethodChannel('test_field_ptt');
      final requests = <MethodCall>[];
      final starting = Completer<bool>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            requests.add(call);
            if (call.method == 'startVoice') return starting.future;
            return null;
          });
      final hardware = FieldHardware(channel: channel)
        ..radio = {'voiceReady': true};
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PttButton(
              enabled: true,
              transmitting: false,
              disabledReason: '',
              onHold: hardware.startVoice,
              onRelease: hardware.stopVoice,
            ),
          ),
        ),
      );
      final press = await tester.startGesture(
        tester.getCenter(find.text('Hold PTT')),
      );
      await tester.pump();
      expect(requests.single.method, 'startVoice');
      await press.cancel();
      await tester.pump();
      expect(requests.last.method, 'stopVoice');
      expect(requests.last.arguments, requests.first.arguments);
      starting.complete(true);
      await tester.pump();
      expect(hardware.voiceSending, isFalse);
      expect(hardware.voiceHeld, isFalse);
      await hardware.close();
    },
  );

  test(
    'field predictions and saved station work after restarting offline',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'satellite-field-test',
      );
      addTearDown(() => directory.delete(recursive: true));
      var downloads = 0;
      var now = DateTime.utc(2019, 6, 5, 19);
      var station = LocalStationConnection(
        hardware: FieldHardware(),
        testDirectory: directory,
        now: () => now,
        download: (uri) async {
          downloads++;
          return _tle;
        },
      );
      Future<StationMessage> event(String type, StationMessage message) {
        final waiting = station.events.firstWhere(
          (event) => event['type'] == type || event['type'] == 'error',
        );
        station.send(message);
        return waiting.timeout(const Duration(seconds: 12));
      }

      var ready = station.events.firstWhere(
        (event) => event['type'] == 'ready',
      );
      await station.start();
      await ready;
      expect(station.transponder(44909, null)['uplinkHz'], 145965000);
      final settings = await event('stationSettings', {
        'command': 'saveStationSettings',
        'settings': {
          'observer': {
            'grid': 'DM79MR',
            'heightM': 1600,
            'secondGrid': ' fn31pr ',
          },
          'preferences': {'basemap': 'terrain'},
        },
      });
      expect(settings['location']['grid'], 'DM79MR');
      final refresh = await event('kepsRefresh', {
        'command': 'refreshKeps',
        'source': 'amsat',
      });
      expect(refresh['message'], isNull);
      expect(downloads, 1);

      final saved = await event('savedSatellites', {
        'command': 'saveTransponder',
        'noradId': 44909,
        'name': 'RS-44',
        'transponder': {
          'downlinkHz': 435641000,
          'downlinkMode': 'USB',
          'uplinkHz': 145965000,
          'uplinkMode': 'LSB',
          'uplinkToneHz': null,
        },
      });
      expect(saved['updatedId'], 44909);
      expect(station.transponder(44909, null)['uplinkHz'], 145965000);
      const newTarget = {
        'noradId': 900001,
        'name': 'Fixture receive-only satellite',
        'downlinkHz': 2400000000,
        'downlinkMode': 'USB',
      };
      final add = {'command': 'addSatellite', 'target': newTarget};
      expect((await event('savedSatellites', add))['addedId'], 900001);
      final duplicate = await event('savedSatellites', add);
      expect(duplicate['type'], 'error');
      expect(duplicate['message'], contains('already in Saved'));
      final imported = await event('savedSatellites', {
        'command': 'addSatellite',
        'target': {
          ...newTarget,
          'name': 'Fixture CW beacon',
          'downlinkHz': 436000000,
          'downlinkMode': 'CW',
          'satnogsId': 'mock-cw',
        },
      });
      expect(imported['addedPresetId'], 'satnogs-mock-cw');
      await station.close();

      Completer<String>? pendingDownload;
      station = LocalStationConnection(
        hardware: FieldHardware(),
        testDirectory: directory,
        now: () => now,
        download: (_) async {
          downloads++;
          if (pendingDownload case final pending?) return pending.future;
          throw const SocketException('offline');
        },
      );
      addTearDown(station.close);
      ready = station.events.firstWhere((event) => event['type'] == 'ready');
      await station.start();
      final restored = await ready;
      expect(restored['location']['grid'], 'DM79MR');
      expect(restored['settings']['observer']['secondGrid'], 'FN31PR');
      expect(restored['settings']['preferences']['basemap'], 'terrain');
      final savedRs44 = (restored['satellites'] as List)
          .cast<StationMessage>()
          .singleWhere((satellite) => satellite['noradId'] == 44909);
      expect(savedRs44['downlinkHz'], 435641000);
      expect(savedRs44['uplinkHz'], 145965000);
      expect(station.transponder(900001, null)['downlinkHz'], 2400000000);
      expect(
        station.transponder(900001, 'satnogs-mock-cw')['downlinkHz'],
        436000000,
      );

      final catalog = await event('upcoming', {
        'command': 'upcoming',
        'source': 'amsat',
        'group': 'all',
        'requestId': 1,
      });
      expect(catalog['type'], 'upcoming', reason: '${catalog['message']}');
      final pass = (catalog['satellites'] as List).single as StationMessage;
      expect(pass['noradId'], 25544);
      expect(pass['peakElevationDeg'], greaterThan(5));
      expect(pass['durationSeconds'], greaterThan(0));
      final path = await event('previewPath', {
        'command': 'previewPath',
        'source': 'amsat',
        'noradId': 25544,
        'startsAt': pass['startsAt'],
        'requestId': 2,
      });
      expect(path['message'], isNull);
      expect(path['points'], hasLength(inInclusiveRange(2, 121)));
      final preview = await event('preview', {
        'command': 'preview',
        'source': 'amsat',
        'noradId': 25544,
        'requestId': 3,
      });
      expect(preview['rxHz'], isPositive);
      expect(preview['txHz'], isPositive);
      expect(preview['rangeKm'], isPositive);
      expect(preview['elements']['source'], 'AMSAT');
      expect(downloads, 1);

      const track = {'command': 'live', 'source': 'amsat', 'noradId': 25544};
      now = now.add(const Duration(hours: 3));
      final queued = await event('phase', track);
      expect(queued['phase'], anyOf('waiting', 'tracking'));
      expect(downloads, 1);
      await event('done', {'command': 'stop'});

      now = now.add(const Duration(hours: 1));
      pendingDownload = Completer<String>();
      final due = await event('phase', track);
      expect(due['phase'], anyOf('waiting', 'tracking'));
      expect(downloads, 2);
      final status = station.events.firstWhere(
        (row) => row['type'] == 'orbitStatus',
      );
      pendingDownload.complete(_tle);
      await status.timeout(const Duration(seconds: 5));
      await event('done', {'command': 'stop'});
    },
  );

  test(
    'RC2500 field pointing honors cable limits and stops on opposite motion',
    () async {
      const channel = MethodChannel('test_field_hardware');
      final calls = <MethodCall>[];
      var azimuth = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            if (call.method == 'connectRotator' ||
                call.method == 'rotatorPosition') {
              return {'azimuth': azimuth, 'elevation': 0};
            }
            return null;
          });
      final hardware = FieldHardware(channel: channel);
      addTearDown(hardware.close);
      await hardware.connectRotator('RC2500');
      await expectLater(
        hardware.planPass([
          [15, 20, 0, 0],
        ]),
        throwsStateError,
      );
      await hardware.calibrate();
      await expectLater(
        hardware.planPass([
          [160, 20, 0, 0],
          [190, 25, 0, 0],
        ]),
        throwsStateError,
      );
      expect(calls.where((call) => call.method == 'pointRotator'), isEmpty);
      await hardware.planPass([
        [350, 20, 0, 0],
        [10, 25, 0, 0],
      ]);
      await hardware.point({
        'azimuthDeg': 350,
        'elevationDeg': 20,
      }, enabled: () => true);
      expect(calls.last.arguments, {'azimuth': 350, 'elevation': 20});
      azimuth = 5;
      await expectLater(
        hardware.point({
          'azimuthDeg': 355,
          'elevationDeg': 20,
        }, enabled: () => true),
        throwsStateError,
      );
      await hardware.stopTracking();
      expect(calls.last.method, 'stopRotator');
      expect(hardware.canPoint, isFalse);
    },
  );
}

const _tle = '''ISS historical demo
1 25544U 98067A   19156.50900463  .00003075  00000-0  59442-4 0  9992
2 25544  51.6433  59.2583 0008217  16.4489 347.6017 15.51174618173442''';
