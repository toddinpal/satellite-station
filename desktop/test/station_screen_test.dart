import 'dart:async';
import 'dart:ui' show PointerDeviceKind;
import 'package:flutter/gestures.dart' show PointerScrollEvent;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:satellite_station/bridge.dart';
import 'package:satellite_station/main.dart';
import 'package:satellite_station/sky_plot.dart';

class TestConnection implements StationConnection {
  TestConnection({
    this.cableWrap,
    this.issAlternatives,
    this.displayPreferences,
  });

  final StationMessage? cableWrap;
  final List<StationMessage>? issAlternatives;
  final StationMessage? displayPreferences;
  final _events = StreamController<StationMessage>.broadcast();
  final sent = <StationMessage>[];

  @override
  Stream<StationMessage> get events => _events.stream;

  @override
  Future<void> start() async => show({
    'type': 'ready',
    if (cableWrap != null) 'cableWrap': cableWrap,
    'location': {
      'latitudeDeg': 39.7392,
      'longitudeDeg': -104.9903,
      'grid': 'DM79MR',
    },
    'settings': {
      'observer': {
        'latitudeDeg': 39.7392,
        'longitudeDeg': -104.9903,
        'heightM': 1600,
      },
      'preferences': {
        'orbitSource': 'amsat',
        'radioAddress': '127.0.0.1:4532',
        'rotatorAddress': '127.0.0.1:4533',
        'vfo': 'VFOA',
        'splitTxSeconds': 15,
        'minimumElevation': 5,
        'plot': 'sky',
        'rigctld': {'serial': 'COM17'},
        'rotctld': {'serial': 'COM5'},
        ...?displayPreferences,
      },
    },
    'groups': [
      {
        'id': 'all',
        'name': 'All amateur',
        'savedIds': [25544, 27607],
      },
      {'id': 'noaa', 'name': 'NOAA satellites', 'savedIds': []},
    ],
    'satellites': [
      {
        'noradId': 25544,
        'name': 'ISS FM voice repeater',
        'downlinkHz': 437800000,
        'uplinkHz': 145990000,
        'downlinkMode': 'FM',
        'uplinkMode': 'FM',
        if (issAlternatives != null) 'alternatives': issAlternatives,
      },
      {'noradId': 27607, 'name': 'SO-50 FM', 'downlinkHz': 436795000},
    ],
  });

  void show(StationMessage event) => _events.add(event);

  @override
  void send(StationMessage message) => sent.add(message);

  @override
  Future<void> close() async {}
}

void main() {
  testWidgets('restores world map settings and saves layer toggles', (
    tester,
  ) async {
    final bridge = TestConnection(
      displayPreferences: {
        'plot': 'world',
        'mapLayers': ['grid', 'sun'],
      },
    );
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    final grid = find.widgetWithText(FilterChip, 'Maidenhead');
    expect(tester.widget<FilterChip>(grid).selected, isTrue);
    expect(
      tester
          .widget<FilterChip>(find.widgetWithText(FilterChip, 'Sun'))
          .selected,
      isTrue,
    );
    expect(
      tester
          .widget<FilterChip>(find.widgetWithText(FilterChip, 'Footprint'))
          .selected,
      isFalse,
    );
    await tester.ensureVisible(grid);
    await tester.tap(grid);
    await tester.pumpAndSettle();
    expect(
      bridge.sent.lastWhere(
        (event) => event['command'] == 'saveDisplayPreferences',
      ),
      {
        'command': 'saveDisplayPreferences',
        'mapLayers': ['sun'],
      },
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('asks before trusting the saved cable position', (tester) async {
    final cable = {
      'neutralAzimuthDeg': 0,
      'clockwiseDeg': 180,
      'counterclockwiseDeg': 180,
    };
    final bridge = TestConnection(cableWrap: cable);
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    final monitor = bridge.sent.lastWhere(
      (event) => event['command'] == 'monitorRotator',
    );
    bridge.show({
      'type': 'rotatorPosition',
      'requestId': monitor['requestId'],
      'azimuthDeg': 330,
      'elevationDeg': 8,
      'cableWrap': cable,
      'savedCable': {
        'azimuthDeg': 330,
        'elevationDeg': 8,
        'cableOffsetDeg': -30,
      },
    });
    await tester.pumpAndSettle();
    expect(find.text('Confirm the saved antenna position'), findsOneWidget);
    expect(
      find.textContaining('30.0° counterclockwise from untwisted'),
      findsOneWidget,
    );
    expect(
      bridge.sent.any((event) => event['command'] == 'restoreCablePosition'),
      isFalse,
    );
    await tester.tap(find.text('Use saved position'));
    await tester.pumpAndSettle();
    expect(bridge.sent.last, {
      'command': 'restoreCablePosition',
      'rotator': '127.0.0.1:4533',
      'accept': true,
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('selects an ISS packet preset for preview and live tracking', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1267, 814);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = TestConnection(
      issAlternatives: [
        {
          'id': 'aprs-uhf',
          'name': 'ISS APRS UHF',
          'downlinkHz': 437825000,
          'uplinkHz': 437825000,
          'downlinkMode': 'DATA-FM',
          'uplinkMode': 'DATA-FM',
        },
      ],
    );
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    final dropdown = find.widgetWithText(
      DropdownButtonFormField<String>,
      'Operating preset',
    );
    await tester.ensureVisible(dropdown);
    await tester.tap(dropdown);
    await tester.pumpAndSettle();
    await tester.tap(find.text('ISS APRS UHF').hitTestable());
    await tester.pumpAndSettle();
    final preview = bridge.sent.lastWhere(
      (event) => event['command'] == 'preview',
    );
    expect(preview['noradId'], 25544);
    expect(preview['presetId'], 'aprs-uhf');
    final reportedAt = DateTime.now().toIso8601String();
    bridge.show({
      'type': 'amsatStatus',
      'reports': [
        {
          'name': 'ISS_[FM]',
          'displayName': 'ISS [FM]',
          'noradId': 25544,
          'at': reportedAt,
          'status': 'Not heard',
        },
        {
          'name': 'ISS_[UHF_Digi]',
          'displayName': 'ISS [UHF Digi]',
          'noradId': 25544,
          'at': reportedAt,
          'status': 'Heard',
        },
      ],
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('UHF APRS heard'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Downlink (MHz)'))
          .decoration
          ?.hintText,
      '437.825000',
    );
    await tester.tap(find.text('Track live'));
    await tester.pumpAndSettle();
    final live = bridge.sent.lastWhere((event) => event['command'] == 'live');
    expect(live['noradId'], 25544);
    expect(live['presetId'], 'aprs-uhf');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('settings submit observer and local Hamlib startup options', (
    tester,
  ) async {
    final bridge = TestConnection();
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Station settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Observer'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Latitude'),
      '40.25',
    );
    await tester.tap(find.text('Hamlib'));
    await tester.pumpAndSettle();
    expect(find.text('rigctld Hamlib model ID'), findsOneWidget);
    await tester.tap(find.text('Test rigctld connection'));
    await tester.pumpAndSettle();
    expect(bridge.sent.last, {
      'command': 'testHamlib',
      'daemon': 'rigctld',
      'address': '127.0.0.1:4532',
    });
    bridge.show({
      'type': 'hamlibTest',
      'daemon': 'rigctld',
      'model': 'FT-817',
      'frequencyHz': 437800000,
    });
    await tester.pumpAndSettle();
    expect(find.text('Connected to FT-817 · 437.800000 MHz'), findsOneWidget);
    await tester.tap(find.text('Start rigctld automatically'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    final message = bridge.sent.last;
    expect(message['command'], 'saveStationSettings');
    final settings = message['settings'] as StationMessage;
    expect(settings['observer']['latitudeDeg'], 40.25);
    expect(settings['observer']['longitudeDeg'], -104.9903);
    expect(settings['preferences']['rigctld']['autoStart'], isTrue);
    expect(settings['preferences']['rigctld']['serial'], 'COM17');
    expect(settings['preferences']['rotctld']['autoStart'], isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('observer settings accept a Maidenhead grid', (tester) async {
    final bridge = TestConnection();
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Station settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Observer'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Maidenhead grid'));
    await tester.pumpAndSettle();
    final locator = find.widgetWithText(TextFormField, 'Grid locator');
    await tester.enterText(locator, 'DM79ZZ');
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(find.text('Enter a 4-, 6-, or 8-character locator'), findsOneWidget);
    await tester.enterText(locator, 'DM79MR');
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(bridge.sent.last['command'], 'saveStationSettings');
    expect(bridge.sent.last['settings']['observer']['grid'], 'DM79MR');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'catalog browsing keeps the active satellite and selects the next',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = TestConnection();
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Track live'));
      await tester.pumpAndSettle();
      bridge.show({
        'type': 'phase',
        'phase': 'tracking',
        'name': 'ISS FM voice repeater',
      });
      bridge.show({
        'type': 'sample',
        'azimuthDeg': 30,
        'elevationDeg': 45,
        'rxHz': 437802000,
        'txHz': 145989000,
      });
      await tester.pumpAndSettle();
      await tester.tap(find.text('Visible now'));
      await tester.pumpAndSettle();
      expect(bridge.sent.last['command'], 'visible');
      await tester.tap(find.text('Upcoming AOS'));
      await tester.pumpAndSettle();
      final request = bridge.sent.last;
      expect(request['command'], 'upcoming');
      final nextRise = DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 15))
          .toIso8601String();
      bridge.show({
        'type': 'upcoming',
        'requestId': request['requestId'],
        'minimumElevation': 5,
        'unavailable': 0,
        'satellites': [
          {
            'noradId': 7530,
            'name': 'AO-7 Mode B',
            'startsAt': nextRise,
            'downlinkMode': 'USB',
            'uplinkMode': 'LSB',
          },
        ],
      });
      await tester.pumpAndSettle();
      final commandsBeforeSelection = bridge.sent.length;
      await tester.tap(find.text('AO-7 Mode B'));
      await tester.pumpAndSettle();
      expect(bridge.sent, hasLength(commandsBeforeSelection));
      expect(find.text('Next selection · AO-7 Mode B'), findsOneWidget);
      expect(find.text('ISS FM voice repeater'), findsOneWidget);
      expect(find.text('RX frequency · FM'), findsOneWidget);
      expect(find.text('TX estimate · FM'), findsOneWidget);
      expect(find.text('Stop pass'), findsOneWidget);
      bridge.show({'type': 'done', 'stopped': false});
      await tester.pumpAndSettle();
      expect(bridge.sent.last['command'], 'preview');
      expect(bridge.sent.last['noradId'], 7530);
      expect(find.text('RX frequency · USB'), findsOneWidget);
      expect(find.text('TX estimate · LSB'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'rotator requires an untwisted reference when cable wrap is enabled',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final cable = {
        'neutralAzimuthDeg': 0,
        'clockwiseDeg': 180,
        'counterclockwiseDeg': 180,
        'message': 'Confirm the antenna is at the untwisted heading.',
      };
      final bridge = TestConnection(cableWrap: cable);
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      final switchFinder = find.widgetWithText(SwitchListTile, 'Rotator');
      expect(tester.widget<SwitchListTile>(switchFinder).onChanged, isNull);

      final monitor = bridge.sent.singleWhere(
        (r) => r['command'] == 'monitorRotator',
      );
      bridge.show({
        'type': 'rotatorPosition',
        'requestId': monitor['requestId'],
        'azimuthDeg': 0,
        'elevationDeg': 0,
        'cableWrap': cable,
      });
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm untwisted heading'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm reference'));
      await tester.pumpAndSettle();
      expect(bridge.sent.last, {
        'command': 'calibrateCableWrap',
        'rotator': '127.0.0.1:4533',
      });

      bridge.show({
        'type': 'cableWrap',
        'cableWrap': {...cable, 'message': null, 'cableOffsetDeg': -20},
      });
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(switchFinder).onChanged, isNotNull);
      expect(
        find.text('Cable rotation estimate · 20.0° CCW from untwisted'),
        findsOneWidget,
      );
      bridge.show({'type': 'cableWrap', 'cableWrap': cable});
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(switchFinder).onChanged, isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('AMSAT status stays with the selected satellite and mode', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = TestConnection();
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    expect(
      bridge.sent.where((r) => r['command'] == 'monitorAmsatStatus'),
      hasLength(1),
    );
    final now = DateTime.now().toUtc();
    final reports = [
      {
        'name': 'ISS_[FM]',
        'displayName': 'ISS [FM]',
        'noradId': 25544,
        'status': 'Heard',
        'at': now.subtract(const Duration(minutes: 10)).toIso8601String(),
      },
      {
        'name': 'ISS_[UHF_Digi]',
        'displayName': 'ISS [UHF Digi]',
        'noradId': 25544,
        'status': 'Not Heard',
        'at': now.toIso8601String(),
      },
      {
        'name': 'SO-50_[FM]',
        'displayName': 'SO-50 [FM]',
        'status': 'Heard',
        'at': now.subtract(const Duration(hours: 25)).toIso8601String(),
      },
    ];
    bridge.show({'type': 'amsatStatus', 'reports': reports});
    await tester.pumpAndSettle();
    final issModes = find.text(
      'ISS modes (AMSAT) · FM voice heard · UHF APRS not heard',
    );
    expect(find.text('AMSAT · Heard'), findsOneWidget);
    expect(issModes, findsOneWidget);
    expect(find.text('AMSAT · No report in 24 h'), findsOneWidget);

    await tester.tap(find.text('SO-50 FM'));
    await tester.pumpAndSettle();
    expect(find.text('AMSAT · No report in 24 h'), findsNWidgets(2));
    expect(issModes, findsNothing);

    bridge.show({'type': 'amsatStatus', 'reports': reports, 'failed': true});
    await tester.pumpAndSettle();
    expect(find.text('AMSAT (cached) · Heard'), findsOneWidget);
    expect(find.text('AMSAT · Status unavailable'), findsNWidgets(2));

    await tester.tap(find.text('Upcoming AOS'));
    await tester.pumpAndSettle();
    bridge.show({
      'type': 'upcoming',
      'minimumElevation': 5,
      'unavailable': 0,
      'satellites': [
        {
          'noradId': 25544,
          'name': 'ISS FM voice repeater',
          'startsAt': now.add(const Duration(minutes: 15)).toIso8601String(),
        },
      ],
    });
    bridge.show({'type': 'amsatStatus', 'reports': reports});
    await tester.pumpAndSettle();
    expect(issModes, findsOneWidget);
    await tester.tap(find.text('ISS FM voice repeater'));
    await tester.pumpAndSettle();
    expect(issModes, findsNWidgets(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'last heard window filters every tab and preserves AMSAT comments',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = TestConnection(
        displayPreferences: {'heardOnly': true, 'heardHours': 48},
      );
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      final filter = find.text('Heard · 48 h');
      expect(filter, findsOneWidget);
      expect(find.text('Checking AMSAT reports…'), findsOneWidget);

      final now = DateTime.now();
      final reports = [
        {
          'name': 'ISS_[UHF_Digi]',
          'displayName': 'ISS UHF APRS',
          'noradId': 25544,
          'status': 'Heard',
          'at': now.subtract(const Duration(hours: 30)).toIso8601String(),
        },
        {
          'name': 'SO-50_[FM]',
          'displayName': 'SO-50 FM',
          'noradId': 27607,
          'status': 'Not Heard',
          'at': now.toIso8601String(),
        },
      ];
      bridge.show({
        'type': 'amsatStatus',
        'reports': [reports.last],
        'lastHeard': [reports.first],
      });
      const comment = 'Check the test repeater schedule.';
      bridge.show({
        'type': 'amsatComments',
        'comments': [
          {
            'names': ['ISS', 'Zarya'],
            'text': comment,
            'category': 'fm',
          },
        ],
      });
      await tester.pumpAndSettle();
      final iss = find.widgetWithText(ListTile, 'ISS FM voice repeater');
      final so50 = find.widgetWithText(ListTile, 'SO-50 FM');
      expect(iss, findsOneWidget);
      expect(so50, findsNothing);
      expect(find.byTooltip(comment), findsNWidgets(2));

      final satellites = [
        {
          'noradId': 25544,
          'name': 'ISS FM voice repeater',
          'azimuthDeg': 40,
          'elevationDeg': 30,
        },
        {
          'noradId': 27607,
          'name': 'SO-50 FM',
          'azimuthDeg': 90,
          'elevationDeg': 25,
        },
      ];
      await tester.tap(find.text('Visible now'));
      bridge.show({
        'type': 'visible',
        'at': now.toIso8601String(),
        'satellites': satellites,
      });
      await tester.pumpAndSettle();
      expect(iss, findsOneWidget);
      expect(so50, findsNothing);
      expect(
        tester.widget<SkyPlot>(find.byType(SkyPlot)).markers.single.name,
        'ISS FM voice repeater',
      );
      expect(
        tester.widget<SkyPlot>(find.byType(SkyPlot)).markers.single.comment,
        comment,
      );

      await tester.tap(find.text('Upcoming AOS'));
      bridge.show({
        'type': 'upcoming',
        'minimumElevation': 5,
        'unavailable': 0,
        'satellites': [
          for (final satellite in satellites)
            {
              ...satellite,
              'startsAt': now.add(const Duration(minutes: 5)).toIso8601String(),
            },
        ],
      });
      await tester.pumpAndSettle();
      expect(iss, findsOneWidget);
      expect(so50, findsNothing);
      await tester.tap(filter);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '24');
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      expect(iss, findsNothing);
      expect(
        find.text('No satellites reported heard in the last 24 h.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Heard · 24 h'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show all'));
      await tester.pumpAndSettle();
      expect(iss, findsOneWidget);
      expect(so50, findsOneWidget);
      expect(
        bridge.sent.last,
        {'command': 'saveDisplayPreferences', 'heardOnly': false},
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('main panel shows observer and measured antenna position', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = TestConnection();
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    expect(
      find.text('Observer · 39.7392° N, 104.9903° W · Grid DM79MR'),
      findsOneWidget,
    );
    final request = bridge.sent.firstWhere(
      (r) => r['command'] == 'monitorRotator',
    );
    expect(request['rotator'], '127.0.0.1:4533');
    final position = {
      'type': 'rotatorPosition',
      'requestId': request['requestId'],
      'azimuthDeg': 45,
      'elevationDeg': 20,
    };
    bridge.show(position);
    await tester.pumpAndSettle();
    expect(find.text('Antenna position · 45.0° az, 20.0° el'), findsOneWidget);
    final homeButton = find.widgetWithText(TextButton, 'Return Home');
    expect(tester.widget<TextButton>(homeButton).onPressed, isNotNull);
    await tester.tap(homeButton);
    expect(bridge.sent.last, {'command': 'rotatorHome'});
    bridge.show({
      'type': 'rotatorHome',
      'position': {'azimuthDeg': 0, 'elevationDeg': 0},
      'atHome': true,
    });
    await tester.pumpAndSettle();
    final homePosition = find.text(
      'Antenna position · 0.0° az, 0.0° el · Home',
    );
    expect(homePosition, findsOneWidget);
    expect(find.textContaining('Rotator at home'), findsNothing);
    expect(tester.widget<TextButton>(homeButton).onPressed, isNull);
    expect(bridge.sent.any((r) => r['command'] == 'live'), isFalse);
    bridge.show({...position, 'azimuthDeg': 46});
    await tester.pumpAndSettle();
    expect(find.text('Antenna position · 46.0° az, 20.0° el'), findsOneWidget);
    expect(homePosition, findsNothing);
    bridge.show({
      'type': 'rotatorPosition',
      'requestId': request['requestId'],
      'message': 'Connection lost',
    });
    await tester.pumpAndSettle();
    expect(find.text('Antenna position unavailable'), findsOneWidget);
    expect(find.text('Antenna position · 46.0° az, 20.0° el'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Return Home offers cable recovery from the current heading', (
    tester,
  ) async {
    final cable = {
      'neutralAzimuthDeg': 0,
      'counterclockwiseDeg': 180,
      'clockwiseDeg': 180,
    };
    final bridge = TestConnection(cableWrap: cable);
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    final request = bridge.sent.lastWhere(
      (event) => event['command'] == 'monitorRotator',
    );
    bridge.show({
      'type': 'rotatorPosition',
      'requestId': request['requestId'],
      'azimuthDeg': 205,
      'elevationDeg': 8,
      'cableWrap': cable,
    });
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Return Home'));
    await tester.tap(find.text('Return Home'));
    expect(bridge.sent.last, {'command': 'rotatorHome'});
    bridge.show({
      'type': 'rotatorHome',
      'cableWrap': cable,
      'recovery': {
        'id': 42,
        'neutralAzimuthDeg': 0,
        'position': {'azimuthDeg': 205, 'elevationDeg': 8},
        'routes': [
          {'offsetDeg': -155, 'moveDeg': 155},
        ],
      },
    });
    await tester.pumpAndSettle();
    expect(find.text('Confirm the cable position'), findsOneWidget);
    expect(
      find.text('Return Home by turning 155.0° clockwise'),
      findsOneWidget,
    );
    await tester.tap(
      find.text('Confirm 155.0° counterclockwise from untwisted'),
    );
    await tester.pumpAndSettle();
    expect(bridge.sent.last, {
      'command': 'rotatorHome',
      'recoveryId': 42,
      'offsetDeg': -155,
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('FT-817ND split is opt-in and displays TX and pause status', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = TestConnection();
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Receive CAT'));
    await tester.pumpAndSettle();
    final split = find.widgetWithText(SwitchListTile, 'Split CAT');
    expect(tester.widget<SwitchListTile>(split).value, isFalse);
    expect(find.text('RX VFO A · TX VFO B'), findsOneWidget);
    await tester.tap(find.text('Split CAT'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Track live'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Track live'));
    await tester.pumpAndSettle();
    final live = bridge.sent.lastWhere(
      (message) => message['command'] == 'live',
    );
    expect(live['vfo'], 'VFOA');
    expect(live['splitCat'], isTrue);
    expect(live['txUpdateIntervalSeconds'], 15);
    final sample = {
      'type': 'sample',
      'azimuthDeg': 100.0,
      'elevationDeg': 10.0,
      'cat': 437800100,
      'catTx': 145989900,
    };
    bridge.show(sample);
    await tester.pumpAndSettle();
    expect(find.text('TX 145.989900 MHz'), findsOneWidget);
    bridge.show({...sample, 'catPaused': true});
    await tester.pumpAndSettle();
    expect(find.text('Paused while transmitting'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a visible sky marker selects a target and sends live and stop commands',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = TestConnection();
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      expect(find.text('Satellite Station'), findsOneWidget);
      const so50Tooltip = 'SO-50 FM\nAzimuth 90.0° · Elevation 32.6°';
      const issTooltip =
          'ISS FM voice repeater\nAzimuth 230.0° · Elevation 41.0°';
      expect(find.byTooltip(so50Tooltip), findsNothing);
      await tester.tap(find.text('Visible now'));
      await tester.pumpAndSettle();
      expect(bridge.sent.last['command'], 'visible');
      final visibleAt = DateTime.now();
      final futurePeak = visibleAt.add(const Duration(minutes: 2));
      bridge.show({
        'type': 'visible',
        'at': '2026-11-20T20:00:00Z',
        'satellites': [
          {
            'noradId': 27607,
            'name': 'SO-50 FM',
            'azimuthDeg': 90,
            'elevationDeg': 32.6,
            'peakElevationDeg': 47.34,
            'peakAt': futurePeak.toIso8601String(),
            'endsAt': DateTime.now()
                .toUtc()
                .add(const Duration(minutes: 5))
                .toIso8601String(),
          },
          {
            'noradId': 25544,
            'name': 'ISS FM voice repeater',
            'azimuthDeg': 230,
            'elevationDeg': 41,
            'peakElevationDeg': 43.39,
            'peakElevationIsLowerBound': true,
            'losBeyondWindow': true,
          },
        ],
      });
      await tester.pumpAndSettle();
      expect(find.textContaining(RegExp(r'^LOS in ')), findsOneWidget);
      final before = find.textContaining('Max elevation 47.3° · ');
      final peakText = tester.widget<Text>(before).textSpan! as TextSpan;
      expect(peakText.children!.first.style!.color, const Color(0xFF80D987));
      expect(find.text('Max elevation ≥43.3°'), findsOneWidget);
      final marker = find.byTooltip(so50Tooltip);
      expect(marker, findsOneWidget);
      expect(find.byTooltip(issTooltip), findsOneWidget);
      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await pointer.addPointer(location: tester.getCenter(marker));
      await tester.pumpAndSettle();
      expect(find.text(so50Tooltip, findRichText: true), findsOneWidget);
      await pointer.removePointer();
      await tester.pumpAndSettle();
      await tester.tap(marker);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ListTile>(find.widgetWithText(ListTile, 'SO-50 FM'))
            .selected,
        isTrue,
      );
      expect(bridge.sent.last['command'], 'preview');
      expect(bridge.sent.last.containsKey('rig'), isFalse);
      await tester.tap(find.text('Track live'));
      await tester.pumpAndSettle();
      expect(bridge.sent.last['command'], 'live');
      expect(bridge.sent.last['noradId'], 27607);
      expect(bridge.sent.last.containsKey('rig'), isFalse);
      bridge.show({
        'type': 'sample',
        'azimuthDeg': 120.0,
        'elevationDeg': 33.5,
        'rxHz': 436800123,
        'at': '2026-11-20T20:01:00Z',
      });
      await tester.pumpAndSettle();
      expect(find.text('120.0°'), findsOneWidget);
      expect(find.text('436.800123 MHz'), findsOneWidget);
      await tester.tap(find.text('Stop pass'));
      await tester.pumpAndSettle();
      expect(bridge.sent.last['command'], 'stop');
      bridge.show({'type': 'done', 'stopped': true});
      await tester.pumpAndSettle();
      await tester.tap(find.text('Demo replay'));
      await tester.pumpAndSettle();
      expect(bridge.sent.last, {'command': 'replay'});
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'world map uses the selected satellite ground position while below the horizon',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = TestConnection();
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      await tester.tap(find.text('World map'));
      await tester.pumpAndSettle();
      final observer = find.byTooltip('Observer · 39.74° N, 104.99° W');
      expect(observer, findsOneWidget);
      final preview = bridge.sent.lastWhere(
        (event) => event['command'] == 'preview',
      );
      bridge.show({
        'type': 'preview',
        'requestId': preview['requestId'],
        'azimuthDeg': 45,
        'elevationDeg': -20,
        'satelliteLatitudeDeg': 12.345,
        'satelliteLongitudeDeg': -145.12,
        'satelliteHeightKm': 430,
        'sun': [7.5, 111.0],
        'moon': [-5.0, -55.0],
        'groundTrack': [
          [20, 179],
          [12.345, -145.12],
          [0, -120],
        ],
      });
      await tester.pumpAndSettle();
      expect(
        find.byTooltip('ISS FM voice repeater · 12.35° N, 145.12° W'),
        findsOneWidget,
      );
      expect(find.text('geoBoundaries · CC BY 4.0'), findsOneWidget);
      expect(find.bySemanticsLabel('Satellite ground track'), findsOneWidget);
      await tester.tap(find.text('Sun'));
      await tester.tap(find.text('Moon'));
      await tester.tap(find.text('Day/night'));
      await tester.tap(find.text('Maidenhead'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Sun · 7.50° N, 111.00° E'), findsOneWidget);
      expect(find.byTooltip('Moon · 5.00° S, 55.00° W'), findsOneWidget);
      expect(observer, findsOneWidget);
      final map = find.byType(InteractiveViewer);
      final center = tester.getCenter(map);
      final viewport = tester
          .widget<InteractiveViewer>(map)
          .transformationController!;
      final dashboard = Scrollable.of(tester.element(map)).position;
      final dashboardOffset = dashboard.pixels;
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: center,
          kind: PointerDeviceKind.mouse,
          scrollDelta: const Offset(0, -120),
        ),
      );
      await tester.pumpAndSettle();
      expect(viewport.value.getMaxScaleOnAxis(), greaterThan(1));
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: center,
          kind: PointerDeviceKind.mouse,
          scrollDelta: const Offset(0, 30),
        ),
      );
      await tester.pumpAndSettle();
      expect(dashboard.pixels, dashboardOffset);
      final beforePan = viewport.value.getTranslation();
      await tester.dragFrom(
        center,
        const Offset(-48, 25),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(viewport.value.getTranslation(), isNot(beforePan));
      await tester.tap(find.byTooltip('Center on satellite'));
      await tester.pumpAndSettle();
      expect(viewport.value.getMaxScaleOnAxis(), greaterThanOrEqualTo(2.5));
      final centeredSatellite = viewport.value.getTranslation();
      await tester.tap(find.byTooltip('Center on observer'));
      await tester.pumpAndSettle();
      expect(viewport.value.getTranslation(), isNot(centeredSatellite));
      await tester.tap(find.byTooltip('Reset world map'));
      await tester.pumpAndSettle();
      expect(viewport.value.getMaxScaleOnAxis(), 1);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'overlapping sky markers let the operator choose either satellite',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = TestConnection();
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Visible now'));
      await tester.pumpAndSettle();
      bridge.show({
        'type': 'visible',
        'at': '2026-11-20T20:00:00Z',
        'satellites': [
          {
            'noradId': 27607,
            'name': 'SO-50 FM',
            'azimuthDeg': 90,
            'elevationDeg': 32.6,
          },
          {
            'noradId': 25544,
            'name': 'ISS FM voice repeater',
            'azimuthDeg': 90,
            'elevationDeg': 32.6,
          },
        ],
      });
      await tester.pumpAndSettle();
      await tester.tap(find.byType(PopupMenuButton<SkyMarker>).last);
      await tester.pumpAndSettle();
      expect(find.byType(PopupMenuItem<SkyMarker>), findsNWidgets(2));
      await tester.tap(
        find.widgetWithText(PopupMenuItem<SkyMarker>, 'SO-50 FM'),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ListTile>(find.widgetWithText(ListTile, 'SO-50 FM'))
            .selected,
        isTrue,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('upcoming catalog selects and queues a predicted AOS', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1050, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = TestConnection();
    const windowChannel = MethodChannel('satellite_station/window');
    final messenger = tester.binding.defaultBinaryMessenger;
    final titles = <String>[];
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      expect(call.method, 'setTitle');
      titles.add(call.arguments as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(windowChannel, null));
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upcoming AOS'));
    await tester.pumpAndSettle();
    expect(bridge.sent.last['command'], 'upcoming');
    expect(bridge.sent.last['minimumElevation'], 5);
    expect(find.text('Predicting acquisition times…'), findsOneWidget);
    final now = DateTime.now().toUtc();
    final aos = now.add(const Duration(minutes: 40)).toIso8601String();
    bridge.show({
      'type': 'upcoming',
      'minimumElevation': 5,
      'unavailable': 0,
      'satellites': [
        {
          'noradId': 25544,
          'name': 'ISS pass already reached',
          'startsAt': now
              .subtract(const Duration(seconds: 20))
              .toIso8601String(),
        },
        {
          'noradId': 27607,
          'name': 'SO-50 FM',
          'downlinkHz': 436795000,
          'startsAt': aos,
          'peakElevationDeg': 47.34,
          'durationSeconds': 494.2,
        },
      ],
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('Local time'), findsOneWidget);
    expect(find.textContaining(RegExp(r'^AOS \w{3} ')), findsNWidgets(2));
    expect(find.text('Max elevation 47.3° · Duration 8m 14s'), findsOneWidget);
    expect(find.text('AOS reached'), findsOneWidget);
    final countdown = find.textContaining(RegExp(r'^in \d+m \d+s$'));
    expect(countdown, findsOneWidget);
    final before = tester.widget<Text>(countdown).data;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1100)),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(tester.widget<Text>(countdown).data, isNot(before));
    await tester.tap(find.text('SO-50 FM'));
    await tester.pumpAndSettle();
    final request = bridge.sent.last;
    expect(request['command'], 'preview');
    expect(request['noradId'], 27607);
    expect(request.containsKey('rig'), isFalse);
    bridge.show({
      'type': 'preview',
      'requestId': request['requestId'],
      'azimuthDeg': 243.1,
      'elevationDeg': -12.5,
      'rxHz': 436796234,
      'txHz': 145849532,
      'rxDopplerHz': 1234,
      'at': now.toIso8601String(),
      'pass': {
        'aosAt': aos,
        'losAt': now.add(const Duration(minutes: 48)).toIso8601String(),
        'minimumElevation': 5,
      },
    });
    await tester.pumpAndSettle();
    expect(find.text('243.1°'), findsOneWidget);
    expect(find.text('-12.5°'), findsOneWidget);
    expect(find.text('436.796234 MHz'), findsOneWidget);
    expect(find.textContaining('RX Doppler +1234 Hz'), findsOneWidget);
    expect(find.textContaining(RegExp(r'^AOS in ')), findsOneWidget);
    expect(find.textContaining(RegExp(r'^LOS in ')), findsNothing);
    final timestampWithZone = RegExp(r'^(AOS|LOS) .+ \d\d:\d\d:\d\d \S+$');
    expect(find.textContaining(timestampWithZone), findsNWidgets(2));
    expect(find.text('Duration 8m 0s'), findsOneWidget);
    final summary = tester.widget<Wrap>(
      find.ancestor(
        of: find.text('Duration 8m 0s'),
        matching: find.byType(Wrap),
      ),
    );
    expect((summary.children[2] as Text).data, startsWith('AOS in '));
    expect((summary.children[3] as Text).data, 'Duration 8m 0s');
    expect(find.text('Local time'), findsNothing);
    expect(
      titles.last,
      'Satellite Station · 39.7392° N, 104.9903° W · Grid DM79MR · '
      'SO-50 FM · RX 436.796234 MHz · TX 145.849532 MHz',
    );
    bridge.show({
      'type': 'preview',
      'requestId': request['requestId'],
      'azimuthDeg': 243.1,
      'elevationDeg': -12.5,
      'rxHz': 436796235,
      'txHz': 145849531,
      'at': now.toIso8601String(),
      'pass': {
        'aosAt': now.subtract(const Duration(minutes: 1)).toIso8601String(),
        'losAt': now.add(const Duration(minutes: 5)).toIso8601String(),
      },
    });
    await tester.pumpAndSettle();
    expect(find.textContaining(RegExp(r'^AOS in ')), findsNothing);
    expect(find.textContaining(RegExp(r'^LOS in ')), findsOneWidget);
    expect(find.text('Duration 6m 0s'), findsOneWidget);
    expect(titles.last, endsWith('RX 436.796235 MHz · TX 145.849531 MHz'));
    await tester.tap(find.text('Track live'));
    await tester.pumpAndSettle();
    final live = bridge.sent.lastWhere(
      (message) => message['command'] == 'live',
    );
    expect(live['noradId'], 27607);
    expect(live['startsAt'], aos);
    expect(find.text('243.1°'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('satellite group switches the catalog and the map', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = TestConnection();
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Visible now'));
    await tester.pumpAndSettle();
    bridge.show({
      'type': 'visible',
      'group': 'all',
      'satellites': [
        {
          'noradId': 27607,
          'name': 'SO-50 FM',
          'azimuthDeg': 90,
          'elevationDeg': 32.6,
        },
      ],
    });
    await tester.pumpAndSettle();
    expect(
      find.byTooltip('SO-50 FM\nAzimuth 90.0° · Elevation 32.6°'),
      findsOneWidget,
    );
    await tester.tap(find.text('All amateur'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('NOAA satellites').last);
    await tester.pumpAndSettle();
    expect(bridge.sent.last['group'], 'noaa');
    expect(
      find.byTooltip('SO-50 FM\nAzimuth 90.0° · Elevation 32.6°'),
      findsNothing,
    );
    bridge.show({
      'type': 'visible',
      'group': 'noaa',
      'satellites': [
        {
          'noradId': 54234,
          'name': 'NOAA 21',
          'azimuthDeg': 45,
          'elevationDeg': 15,
        },
      ],
    });
    await tester.pumpAndSettle();
    expect(
      find.byTooltip('NOAA 21\nAzimuth 45.0° · Elevation 15.0°'),
      findsOneWidget,
    );
    final queries = bridge.sent.length;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2100)),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(bridge.sent.length, queries + 1);
    expect(bridge.sent.last['command'], 'visible');
    expect(bridge.sent.last['group'], 'noaa');
    bridge.show({
      'type': 'visible',
      'group': 'noaa',
      'requestId': bridge.sent.last['requestId'],
      'satellites': [
        {
          'noradId': 54234,
          'name': 'NOAA 21',
          'azimuthDeg': 46,
          'elevationDeg': 16.5,
        },
      ],
    });
    await tester.pumpAndSettle();
    expect(
      find.byTooltip('NOAA 21\nAzimuth 46.0° · Elevation 16.5°'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  });
}
