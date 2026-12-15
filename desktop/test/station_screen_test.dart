import 'dart:async';
import 'dart:math' as math;
import 'dart:ui'
    show FragmentProgram, ImageByteFormat, PictureRecorder, PointerDeviceKind;
import 'package:flutter/gestures.dart' show PointerScrollEvent;

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:satellite_station/bridge.dart';
import 'package:satellite_station/city_lights_texture.dart';
import 'package:satellite_station/field_hardware.dart';
import 'package:satellite_station/local_station_connection.dart';
import 'package:satellite_station/main.dart';
import 'package:satellite_station/round_world_map.dart';
import 'package:satellite_station/sky_plot.dart';
import 'package:satellite_station/world_map_layers.dart';
import 'package:satellite_station/world_plot.dart'
    show Basemap, MapProjection, MapView, WorldPlot;

class TestConnection implements StationConnection {
  TestConnection({
    this.cableWrap,
    this.issAlternatives,
    this.displayPreferences,
    this.phoneObserver,
    this.viewOnly = false,
  });

  final StationMessage? cableWrap;
  final List<StationMessage>? issAlternatives;
  final StationMessage? displayPreferences;
  final StationMessage? phoneObserver;
  final bool viewOnly;
  final _events = StreamController<StationMessage>.broadcast();
  final sent = <StationMessage>[];

  @override
  Stream<StationMessage> get events => _events.stream;

  @override
  Future<void> start() async {
    if (viewOnly) show({'type': 'stationControl', 'allowed': false});
    show({
      'type': 'ready',
      'canRestartHamlib': true,
      if (viewOnly) 'viewOnlyBrowsing': true,
      if (phoneObserver != null) 'observer': phoneObserver,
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
  }

  void show(StationMessage event) => _events.add(event);

  @override
  void send(StationMessage message) => sent.add(message);

  @override
  Future<void> close() async {}
}

class _TestFieldConnection extends LocalStationConnection {
  _TestFieldConnection(this.bridge, {required super.hardware});

  final TestConnection bridge;

  @override
  Stream<StationMessage> get events => bridge.events;

  @override
  Future<void> start() => bridge.start();

  @override
  void send(StationMessage message) => bridge.send(message);

  @override
  Future<void> close() => hardware.close();
}

void main() {
  testWidgets('speaks live pass boundaries and ignores replay and Stop pass', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const channel = MethodChannel('satellite_station/announcements');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final spoken = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'speak');
      spoken.add(call.arguments as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final bridge = TestConnection();
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();

    void boundary(String name) =>
        bridge.show({'type': 'passBoundary', 'boundary': name});

    await tester.tap(find.text('Track live'));
    await tester.pumpAndSettle();
    bridge.show({'type': 'phase', 'phase': 'waiting', 'name': 'ISS'});
    boundary('aos');
    bridge.show({'type': 'phase', 'phase': 'tracking'});
    boundary('los');
    bridge.show({'type': 'done'});
    await tester.pumpAndSettle();
    expect(spoken, ['ISS. Acquisition of signal.', 'ISS. Loss of signal.']);

    await tester.tap(find.text('Track live'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stop pass'));
    boundary('los');
    bridge.show({'type': 'done', 'stopped': true});
    await tester.pumpAndSettle();
    expect(spoken, hasLength(2));

    await tester.tap(find.text('Demo replay'));
    await tester.pumpAndSettle();
    boundary('aos');
    boundary('los');
    bridge.show({'type': 'done'});
    await tester.pumpAndSettle();
    expect(spoken, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('standalone phone Station tab connects both direct devices', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const channel = MethodChannel('test_field_station_connections');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'connectRadio' ||
        'radioStatus' => {'vfoA': 437801200, 'vfoB': 145989400, 'mode': 'FM'},
        'pairedBluetooth' => [
          {'name': 'RC2500-SPP', 'address': 'paired-device'},
        ],
        'connectRotator' ||
        'rotatorPosition' => {'azimuth': 29, 'elevation': 5},
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final connection = _TestFieldConnection(
      TestConnection(),
      hardware: FieldHardware(channel: channel),
    );
    await tester.pumpWidget(
      StationApp(
        connection: connection,
        remoteActions: const Text('On this device'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(NavigationBar),
        matching: find.text('Station'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect FT-991A'));
    await tester.pumpAndSettle();
    expect(calls.first.arguments, 38400);
    expect(find.text('VFO A · 437.801200 MHz · FM'), findsOneWidget);
    expect(find.text('VFO B · 145.989400 MHz'), findsOneWidget);
    await tester.tap(find.text('Connect RC2500'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('RC2500-SPP'));
    await tester.pumpAndSettle();
    expect(
      calls.where((call) => call.method == 'connectRotator').single.arguments,
      'paired-device',
    );
    expect(find.text('29° az · 5° el'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Android keeps a standalone live pass scheduled while paused', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(410, 890));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final messenger = tester.binding.defaultBinaryMessenger;
    final service = <Object?>[];
    messenger.setMockMethodCallHandler(stationBackgroundChannel, (call) async {
      expect(call.method, 'tracking');
      service.add(call.arguments);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(stationBackgroundChannel, null),
    );
    final bridge = TestConnection();
    final connection = _TestFieldConnection(bridge, hardware: FieldHardware());
    await tester.pumpWidget(
      StationApp(
        connection: connection,
        remoteActions: const SizedBox(),
        androidBackground: true,
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Track live'));
    await tester.tap(find.text('Track live'));
    await tester.pumpAndSettle();
    expect(service, [true]);
    expect(bridge.sent.last['command'], 'live');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(bridge.sent.any((message) => message['command'] == 'stop'), isFalse);
    bridge.show({'type': 'done'});
    await tester.pump();
    expect(service, [true, false]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Upcoming AOS can show live passes with yellow LOS text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final connection = TestConnection();
    await tester.pumpWidget(StationApp(connection: connection));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upcoming AOS'));
    await tester.pumpAndSettle();

    final now = DateTime.now().toUtc();
    void upcoming() {
      final request = connection.sent.last;
      expect(request['command'], 'upcoming');
      connection.show({
        'type': 'upcoming',
        'requestId': request['requestId'],
        'group': request['group'],
        'minimumElevation': 5,
        'unavailable': 0,
        'satellites': [
          {
            'noradId': 27607,
            'name': 'SO-50 next pass',
            'startsAt': now.add(const Duration(hours: 1)).toIso8601String(),
          },
        ],
      });
    }

    upcoming();
    await tester.pumpAndSettle();
    expect(connection.sent.last['command'], 'upcoming');
    await tester.tap(find.text('Show visible satellites'));
    await tester.pumpAndSettle();
    upcoming();
    await tester.pumpAndSettle();
    final request = connection.sent.last;
    expect(request['command'], 'visible');
    connection.show({
      'type': 'visible',
      'requestId': request['requestId'],
      'group': request['group'],
      'satellites': [
        {
          'noradId': 27607,
          'name': 'SO-50 current pass',
          'startsAt': now
              .subtract(const Duration(minutes: 3))
              .toIso8601String(),
          'endsAt': now.add(const Duration(minutes: 4)).toIso8601String(),
          'elevationDeg': 24,
        },
      ],
    });
    await tester.pumpAndSettle();
    expect(find.text('SO-50 current pass'), findsOneWidget);
    expect(find.text('SO-50 next pass'), findsOneWidget);
    final los = find.textContaining(RegExp(r'^LOS in '));
    expect(tester.widget<Text>(los).style?.color, const Color(0xFFFFD766));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'Preview path plots the selected pass without starting tracking',
    (tester) async {
      final bridge = TestConnection();
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1300, 900);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      final preview = find.text('Preview path');
      expect(
        tester.getCenter(preview).dy,
        lessThan(tester.getCenter(find.text('Demo replay')).dy),
      );
      await tester.tap(preview);
      await tester.pump();
      final request = bridge.sent.last;
      expect(request['command'], 'previewPath');
      expect(request['noradId'], 25544);
      expect(request.containsKey('rig'), isFalse);
      expect(request.containsKey('rotator'), isFalse);
      bridge.show({
        'type': 'previewPath',
        'requestId': request['requestId'],
        'pass': {
          'aosAt': '2026-12-12T16:20:00Z',
          'losAt': '2026-12-12T16:26:00Z',
        },
        'points': [
          [45, 5, 40, -112],
          [60, 65, 41, -106],
          [90, 5, 42, -96],
        ],
      });
      await tester.pumpAndSettle();
      expect(find.text('ISS FM voice repeater · Pass path'), findsOneWidget);
      expect(
        tester.widgetList<SkyPlot>(find.byType(SkyPlot)).last.trail,
        hasLength(3),
      );
      expect(
        bridge.sent.where(
          (message) => ['live', 'replay', 'stop'].contains(message['command']),
        ),
        isEmpty,
      );
      await tester.tap(find.widgetWithText(TextButton, 'Close'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('phone opens on Pass and keeps station actions across tabs', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(384, 812));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final connection = TestConnection(
      cableWrap: {
        'neutralAzimuthDeg': 0,
        'clockwiseDeg': 180,
        'counterclockwiseDeg': 180,
        'message': 'Check the cable reference.',
      },
    );
    await tester.pumpWidget(
      StationApp(
        connection: connection,
        remoteActions: const Text('Persistent receive controls'),
      ),
    );
    await tester.pump();

    final navigation = find.byType(NavigationBar);
    Finder tab(String label) =>
        find.descendant(of: navigation, matching: find.text(label));

    expect(tester.widget<NavigationBar>(navigation).selectedIndex, 0);
    expect(
      find.byKey(const ValueKey('selected-satellite-panel')),
      findsOneWidget,
    );
    expect(find.text('Antenna rotator'), findsNothing);

    await tester.tap(tab('Satellites'));
    await tester.pumpAndSettle();
    expect(find.text('Upcoming AOS'), findsOneWidget);
    await tester.tap(find.text('SO-50 FM'));
    await tester.pumpAndSettle();
    expect(tester.widget<NavigationBar>(navigation).selectedIndex, 0);
    expect(find.text('SO-50 FM'), findsOneWidget);

    await tester.tap(tab('Map'));
    await tester.pumpAndSettle();
    expect(find.byType(SkyPlot), findsOneWidget);
    expect(tester.widget<SkyPlot>(find.byType(SkyPlot)).markerTargetSize, 48);
    expect(find.text('Persistent receive controls'), findsOneWidget);

    connection.show({
      'type': 'rotatorPosition',
      'requestId': 1,
      'message': 'rotctld timed out.',
      'cableWrap': connection.cableWrap,
    });
    await tester.pump();
    await tester.tap(tab('Station'));
    await tester.pumpAndSettle();
    expect(find.textContaining('rotctld timed out.'), findsOneWidget);
    expect(
      find.text('A position reading is required before confirmation.'),
      findsOneWidget,
    );
    expect(find.text('Persistent receive controls'), findsOneWidget);
    expect(find.text('Confirm untwisted heading'), findsOneWidget);
  });

  testWidgets('view-only phone previews and browses without hardware control', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(410, 890));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final connection = TestConnection(viewOnly: true);
    await tester.pumpWidget(
      StationApp(connection: connection, remoteActions: const SizedBox()),
    );
    await tester.pumpAndSettle();

    expect(find.text('View only'), findsOneWidget);
    expect(find.text('Calculating AOS and LOS…'), findsOneWidget);
    expect(
      connection.sent.map((message) => message['command']),
      unorderedEquals(['orbitStatus', 'preview']),
    );
    final preview = connection.sent.lastWhere((m) => m['command'] == 'preview');
    final start = DateTime.now().toUtc().add(const Duration(minutes: 5));
    connection.show({
      'type': 'preview',
      'requestId': preview['requestId'],
      'azimuthDeg': 45,
      'elevationDeg': -20,
      'rangeKm': 4825.7,
      'rxHz': 437802000,
      'txHz': 145988000,
      'pass': {
        'aosAt': start.toIso8601String(),
        'losAt': start.add(const Duration(minutes: 7)).toIso8601String(),
      },
    });
    await tester.pumpAndSettle();
    expect(find.text('Calculating AOS and LOS…'), findsNothing);
    expect(find.text('437.802000 MHz'), findsOneWidget);
    await tester.ensureVisible(find.text('Track live'));
    expect(
      tester
          .widget<FilledButton>(
            find.ancestor(
              of: find.text('Track live'),
              matching: find.byType(FilledButton),
            ),
          )
          .onPressed,
      isNull,
    );

    final navigation = find.byType(NavigationBar);
    await tester.tap(
      find.descendant(of: navigation, matching: find.text('Satellites')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upcoming AOS'));
    await tester.pumpAndSettle();
    final upcoming = connection.sent.last;
    expect(upcoming['command'], 'upcoming');
    connection.show({'type': 'stationControl', 'allowed': false});
    connection.show({
      'type': 'upcoming',
      'group': upcoming['group'],
      'requestId': upcoming['requestId'],
      'minimumElevation': 5,
      'unavailable': 0,
      'satellites': [
        {
          'noradId': 27607,
          'name': 'SO-50 FM',
          'startsAt': start.toIso8601String(),
        },
      ],
    });
    await tester.pumpAndSettle();
    expect(find.text('SO-50 FM'), findsOneWidget);
    await tester.tap(find.text('SO-50 FM'));
    await tester.pumpAndSettle();
    expect(connection.sent.last['command'], 'preview');
    expect(connection.sent.last['noradId'], 27607);
    await tester.tap(
      find.descendant(of: navigation, matching: find.text('Satellites')),
    );
    await tester.pumpAndSettle();
    connection.show({
      'type': 'remoteConnectionLost',
      'retrying': true,
      'message': 'The station connection dropped.',
    });
    await tester.pumpAndSettle();
    expect(tester.widget<NavigationBar>(navigation).selectedIndex, 1);
    expect(find.text('Reconnecting'), findsOneWidget);
    final beforeRecovery = connection.sent.length;
    await connection.start();
    await tester.pumpAndSettle();
    expect(tester.widget<NavigationBar>(navigation).selectedIndex, 1);
    expect(find.text('Reconnecting'), findsNothing);
    expect(find.text('View only'), findsOneWidget);
    final recovery = connection.sent.skip(beforeRecovery);
    expect(
      recovery.map((message) => message['command']),
      unorderedEquals(['orbitStatus', 'preview', 'upcoming']),
    );
    expect(
      recovery.firstWhere(
        (message) => message['command'] == 'preview',
      )['noradId'],
      27607,
    );
    await tester.tap(
      find.descendant(of: navigation, matching: find.text('Station')),
    );
    await tester.pumpAndSettle();
    final updates = find.textContaining(RegExp(r'^Updates(?: · .+)?$'));
    await tester.ensureVisible(updates);
    await tester.tap(updates);
    await tester.pumpAndSettle();
    expect(find.text('Satellite Station updates'), findsOneWidget);
    expect(find.text('Check for updates'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('mobile rails and tabs fit short layouts with enlarged text', (
    tester,
  ) async {
    final connection = TestConnection();
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    for (final (size, adaptiveNavigation) in [
      (const Size(320, 580), NavigationBar),
      (const Size(800, 360), NavigationRail),
      (const Size(834, 1194), NavigationRail),
    ]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpWidget(
        StationApp(
          connection: connection,
          remoteActions: const Text('Persistent receive controls'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(adaptiveNavigation), findsOneWidget);
      expect(
        MediaQuery.textScalerOf(
          tester.element(find.byType(adaptiveNavigation)),
        ).scale(10),
        15,
      );
      for (final label in ['Pass', 'Satellites', 'Map', 'Station']) {
        final tab = find.descendant(
          of: find.byType(adaptiveNavigation),
          matching: find.text(label),
        );
        await tester.ensureVisible(tab);
        await tester.tap(tab);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '$label at $size');
      }
    }
  });

  for (final mobile in [false, true]) {
    testWidgets(
      'add a receive-only satellite on ${mobile ? 'mobile' : 'desktop'}',
      (tester) async {
        final bridge = TestConnection();
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.binding.setSurfaceSize(
          mobile ? const Size(360, 640) : const Size(1280, 840),
        );
        await tester.pumpWidget(
          StationApp(
            connection: bridge,
            remoteActions: mobile ? const Text('Remote controls') : null,
          ),
        );
        await tester.pumpAndSettle();
        if (mobile) {
          await tester.tap(
            find.descendant(
              of: find.byType(NavigationBar),
              matching: find.text('Satellites'),
            ),
          );
          await tester.pumpAndSettle();
        }
        await tester.tap(find.byTooltip('Add satellite'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Satellite name'),
          'Fixture satellite',
        );
        final norad = find.widgetWithText(TextFormField, 'NORAD catalog ID');
        await tester.enterText(norad, '25544');
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Receive frequency'),
          '2400.000001',
        );
        await tester.tap(find.text('Save satellite'));
        await tester.pumpAndSettle();
        expect(find.text('This satellite is already saved.'), findsOneWidget);
        await tester.enterText(norad, '900001');
        await tester.tap(find.text('Save satellite'));
        await tester.pumpAndSettle();
        const target = {
          'noradId': 900001,
          'name': 'Fixture satellite',
          'downlinkHz': 2400000001,
          'downlinkMode': 'FM',
        };
        expect(bridge.sent.last, {'command': 'addSatellite', 'target': target});
        bridge.show({
          'type': 'savedSatellites',
          'addedId': 900001,
          'satellites': [target],
        });
        await tester.pumpAndSettle();
        expect(bridge.sent.last['command'], 'preview');
        expect(bridge.sent.last['noradId'], 900001);
        expect(find.text('Fixture satellite saved.'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  test('round map bundles its shader and world texture', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final program = await FragmentProgram.fromAsset('shaders/round_world.frag');
    program.fragmentShader().dispose();
    final texture = await rootBundle.load('assets/basic-world-geographic.png');
    expect(texture.lengthInBytes, greaterThan(0));
    final lights = await rootBundle.load('assets/black-marble-geographic.png');
    expect(lights.lengthInBytes, greaterThan(0));
  });

  test('rectangular city lights are masked by the solar terminator', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final lights = await loadMapTexture('assets/black-marble-mercator.png');
    const denver = (lat: 39.7392, lon: -104.9903);
    final size = Size.square(lights.width.toDouble());
    final origin = projectWorld(denver, size) - const Offset(8, 8);
    final visible = origin & const Size(16, 16);

    Future<int> brightestPixel(WorldPoint sun) async {
      final recorder = PictureRecorder();
      WorldMapLayers(
        layers: const {MapLayer.cityLights},
        satellite: null,
        heightKm: null,
        sun: sun,
        track: const [],
        worldWidth: size.width,
        visible: visible,
        view: const MapView(),
        cityLights: lights,
      ).paint(Canvas(recorder), visible.size);
      final picture = recorder.endRecording();
      final image = await picture.toImage(16, 16);
      try {
        final rgba = (await image.toByteData(format: ImageByteFormat.rawRgba))!;
        return [
          for (var byte = 3; byte < rgba.lengthInBytes; byte += 4)
            rgba.getUint8(byte),
        ].reduce(math.max);
      } finally {
        image.dispose();
        picture.dispose();
      }
    }

    try {
      expect(await brightestPixel(denver), 0);
      expect(
        await brightestPixel((lat: -denver.lat, lon: denver.lon + 180)),
        greaterThan(100),
      );
    } finally {
      lights.dispose();
    }
  });

  test('round projections preserve observer center and bearings', () {
    const here = (lat: 0.0, lon: 179.0);
    const east = (lat: 0.0, lon: -91.0);
    const opposite = (lat: 0.0, lon: -1.0);
    const equidistant = AzimuthalProjection(here, MapProjection.equidistant);
    const equalArea = AzimuthalProjection(here, MapProjection.equalArea);
    expect(equidistant.project(here), Offset.zero);
    expect(equidistant.project(east)!.dx, closeTo(0.5, 1e-10));
    expect(equalArea.project(east)!.dx, closeTo(math.sqrt(0.5), 1e-10));
    expect(equidistant.project(opposite), isNull);
    expect(
      equidistant.project((lat: 30.0, lon: 179.0))!.dy,
      closeTo(-1 / 6, 1e-10),
    );
  });

  testWidgets(
    'round map centers on the observer and persists display options',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = TestConnection(displayPreferences: {'plot': 'world'});
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Map projection'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(
          CheckedPopupMenuItem<MapProjection>,
          'Round · Equidistant',
        ),
      );
      await tester.pumpAndSettle();
      final round = find.byType(RoundWorldMap);
      final observer = find.byTooltip('Observer · 39.74° N, 104.99° W');
      expect(round, findsOneWidget);
      expect(tester.getCenter(observer), tester.getCenter(round));
      expect(find.byType(TileLayer), findsNothing);
      expect(find.byTooltip('Basemap'), findsNothing);

      final viewer = find.byType(InteractiveViewer);
      final viewport = tester
          .widget<InteractiveViewer>(viewer)
          .transformationController!;
      final dashboard = Scrollable.of(tester.element(round)).position;
      final dashboardOffset = dashboard.pixels;
      final center = tester.getCenter(viewer);
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: center,
          kind: PointerDeviceKind.mouse,
          scrollDelta: const Offset(0, -120),
        ),
      );
      await tester.pumpAndSettle();
      final mouseZoom = viewport.value.getMaxScaleOnAxis();
      expect(mouseZoom, greaterThan(1));
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: center,
          kind: PointerDeviceKind.trackpad,
          scrollDelta: const Offset(0, -50),
        ),
      );
      await tester.pumpAndSettle();
      expect(viewport.value.getMaxScaleOnAxis(), greaterThan(mouseZoom));
      expect(dashboard.pixels, dashboardOffset);
      final beforePan = viewport.value.getTranslation();
      await tester.dragFrom(
        center,
        const Offset(-55, 26),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(viewport.value.getTranslation(), isNot(beforePan));

      await tester.tap(find.text('Map options'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckboxListTile, 'Ground track'));
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'Observer distance rings'),
      );
      await tester.ensureVisible(
        find.widgetWithText(CheckboxListTile, 'Day/night terminator'),
      );
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'Day/night terminator'),
      );
      final cityLights = find.widgetWithText(CheckboxListTile, 'City lights');
      await tester.ensureVisible(cityLights);
      await tester.tap(cityLights);
      await tester.pumpAndSettle();
      final brightness = find.byKey(const ValueKey('city-lights-brightness'));
      await tester.ensureVisible(brightness);
      await tester.tapAt(tester.getCenter(brightness) - const Offset(35, 0));
      await tester.pumpAndSettle();
      final intensity = tester.widget<Slider>(brightness).value;
      expect(intensity, lessThan(0.75));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();

      final change = bridge.sent.lastWhere(
        (event) => event['command'] == 'saveDisplayPreferences',
      );
      expect(change['mapView'], {
        'projection': 'equidistant',
        'details': ['arrows', 'labels', 'rings'],
        'nightOpacity': 0.56,
        'cityLightIntensity': intensity,
      });
      expect(change['mapLayers'], contains('daylight'));
      expect(change['mapLayers'], contains('cityLights'));
      expect(find.text('NASA Black Marble 2016'), findsOneWidget);

      await tester.tap(find.byTooltip('Map projection'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CheckedPopupMenuItem<MapProjection>, 'Rectangular'),
      );
      await tester.pumpAndSettle();
      expect(round, findsNothing);
      expect(find.byType(FlutterMap), findsOneWidget);
      expect(find.byKey(const ValueKey('map-options-basemap')), findsNothing);
      expect(find.text('NASA Black Marble 2016'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test('world map overlays use the same projection as OpenStreetMap tiles', () {
    const crs = Epsg3857();
    const zoom = 4.0;
    final world = Size.square(crs.scale(zoom));
    for (final point in [
      (lat: 0.0, lon: 0.0),
      (lat: 39.7392, lon: -104.9903),
      (lat: -67.5, lon: 179.8),
      (lat: 90.0, lon: -179.8),
    ]) {
      final overlay = projectWorld(point, world);
      final tile = crs.latLngToOffset(
        LatLng(point.lat.clamp(-mercatorLimit, mercatorLimit), point.lon),
        zoom,
      );
      expect((tile - overlay).distance, lessThan(0.00001));
    }
  });

  testWidgets('rectangular map pans across the antimeridian at overview zoom', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 510,
              child: WorldPlot(
                name: 'Test satellite',
                latitude: 1,
                longitude: -172,
                observerLatitude: 0,
                observerLongitude: -178,
                layers: const {MapLayer.grid},
                basemap: Basemap.basic,
                view: const MapView(),
                onDisplayChanged: (_, _, _) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final map = find.byType(FlutterMap);
    final controller = tester.widget<FlutterMap>(map).mapController!;
    final basemap = find.byWidgetPredicate(
      (widget) =>
          widget is Image &&
          widget.image is AssetImage &&
          (widget.image as AssetImage).assetName == 'assets/basic-world.png',
    );
    expect(basemap, findsOneWidget);
    final zoom = controller.camera.zoom;
    expect(controller.move(const LatLng(0, 175), zoom), isTrue);
    await tester.pumpAndSettle();
    expect(basemap, findsNWidgets(2));
    expect(find.byTooltip('Observer · 0.00° N, 178.00° W'), findsOneWidget);

    final gesture = await tester.startGesture(tester.getCenter(map));
    await gesture.moveBy(const Offset(-55, 0));
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    final longitude = (controller.camera.center.longitude + 180) % 360 - 180;
    expect(longitude, inInclusiveRange(-180, -125));
    expect(controller.camera.zoom, zoom);
    expect(basemap, findsNWidgets(2));
    expect(find.byTooltip('Observer · 0.00° N, 178.00° W'), findsOneWidget);

    expect(controller.move(const LatLng(0, -175), zoom), isTrue);
    await tester.pumpAndSettle();
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: tester.getCenter(map),
        scrollDelta: const Offset(-55, 0),
      ),
    );
    await tester.pumpAndSettle();
    final afterScroll = (controller.camera.center.longitude + 180) % 360 - 180;
    expect(afterScroll, inInclusiveRange(125, 180));
    expect(controller.camera.zoom, zoom);
  });

  test('ground track connects across both antimeridian copies', () async {
    for (final left in [-16.0, 344.0]) {
      final recorder = PictureRecorder();
      const size = Size(32, 20);
      WorldMapLayers(
        layers: const {},
        satellite: null,
        heightKm: null,
        sun: null,
        track: const [
          [0, 176],
          [0, -176],
        ],
        worldWidth: 360,
        visible: Offset(left, 170) & size,
        view: const MapView(),
      ).paint(Canvas(recorder), size);
      final picture = recorder.endRecording();
      final image = await picture.toImage(32, 20);
      try {
        final pixels = (await image.toByteData(
          format: ImageByteFormat.rawRgba,
        ))!;
        for (final x in [14, 15, 16, 17]) {
          expect(pixels.getUint8((10 * 32 + x) * 4 + 3), greaterThan(0));
        }
      } finally {
        image.dispose();
        picture.dispose();
      }
    }
  });
  testWidgets('restores world map settings and saves layer toggles', (
    tester,
  ) async {
    final bridge = TestConnection(
      displayPreferences: {
        'plot': 'world',
        'mapLayers': ['grid', 'sun'],
        'basemap': 'terrain',
      },
    );
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    expect(find.text('Terrain and labels: Natural Earth'), findsOneWidget);
    expect(find.byType(TileLayer), findsNothing);
    for (final label in ['Footprint', 'Maidenhead', 'Sun', 'Moon']) {
      expect(find.widgetWithText(FilterChip, label), findsNothing);
    }
    expect(find.widgetWithText(FilterChip, 'Day/night'), findsNothing);
    final options = find.text('Map options');
    await tester.ensureVisible(options);
    await tester.tap(options);
    await tester.pumpAndSettle();

    final grid = find.widgetWithText(CheckboxListTile, 'Maidenhead grid');
    expect(tester.widget<CheckboxListTile>(grid).value, isTrue);
    expect(
      tester
          .widget<CheckboxListTile>(
            find.widgetWithText(CheckboxListTile, 'Sun marker'),
          )
          .value,
      isTrue,
    );
    for (final label in ['Satellite footprint', 'Moon marker']) {
      expect(
        tester
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, label),
            )
            .value,
        isFalse,
      );
    }
    await tester.ensureVisible(grid);
    await tester.tap(grid);
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(
      bridge.sent.lastWhere(
        (event) => event['command'] == 'saveDisplayPreferences',
      )['mapLayers'],
      ['sun'],
    );
    await tester.tap(options);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Terrain + Maidenhead'));
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(find.text('Terrain'), findsNothing);
    expect(find.byType(TileLayer), findsNothing);
    final terrain = bridge.sent.lastWhere(
      (event) => event['command'] == 'saveDisplayPreferences',
    );
    expect(terrain['basemap'], 'terrain');
    expect(terrain['mapLayers'], containsAll(['grid', 'daylight', 'sun']));
    expect((terrain['mapView'] as Map)['projection'], 'mercator');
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
    await tester.ensureVisible(find.text('Updates'));
    await tester.tap(find.text('Updates'));
    await tester.pumpAndSettle();
    expect(find.text('Check for updates'), findsOneWidget);
    expect(find.text('Download latest version'), findsOneWidget);
    await tester.ensureVisible(find.text('Observer'));
    await tester.tap(find.text('Observer'));
    await tester.pumpAndSettle();
    expect(find.text('Maidenhead grid · DM79MR'), findsOneWidget);
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Latitude'),
      '40.25',
    );
    await tester.pumpAndSettle();
    expect(find.text('Maidenhead grid · DN70MG'), findsOneWidget);
    final longitude = find.widgetWithText(TextFormField, 'Longitude');
    await tester.enterText(longitude, '-181');
    await tester.pumpAndSettle();
    expect(find.text('Maidenhead grid · —'), findsOneWidget);
    await tester.enterText(longitude, '-104.9903');
    await tester.pumpAndSettle();
    expect(find.text('Maidenhead grid · DN70MG'), findsOneWidget);
    await tester.tap(find.text('Hamlib'));
    await tester.pumpAndSettle();
    expect(find.text('rigctld Hamlib model ID'), findsOneWidget);
    await tester.tap(find.text('Start rigctld'));
    expect(bridge.sent.last, {'command': 'startHamlib', 'daemon': 'rigctld'});
    bridge.show({
      'type': 'hamlibStartup',
      'daemon': 'rigctld',
      'status': 'existing',
      'address': '127.0.0.1:4532',
    });
    await tester.pumpAndSettle();
    expect(find.text('Already listening on 127.0.0.1:4532'), findsOneWidget);
    await tester.tap(find.text('Restart rigctld'));
    expect(bridge.sent.last, {'command': 'restartHamlib', 'daemon': 'rigctld'});
    bridge.show({
      'type': 'hamlibStartup',
      'daemon': 'rigctld',
      'status': 'restarted',
      'address': '127.0.0.1:4532',
    });
    await tester.pumpAndSettle();
    expect(find.text('Restarted on 127.0.0.1:4532'), findsWidgets);
    await tester.tap(find.text('Test rigctld connection'));
    await tester.pumpAndSettle();
    expect(bridge.sent.last, {
      'command': 'testHamlib',
      'daemon': 'rigctld',
      'address': '127.0.0.1:4532',
      'model': 1020,
    });
    bridge.show({
      'type': 'hamlibTest',
      'daemon': 'rigctld',
      'model': 'FT-817',
      'frequencyHz': 437800000,
    });
    await tester.pumpAndSettle();
    expect(find.text('Connected to FT-817 · 437.800000 MHz'), findsOneWidget);
    final autoStart = find.text('Start rigctld automatically');
    await tester.ensureVisible(autoStart);
    await tester.tap(autoStart);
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

  testWidgets('rotctld startup error opens its log and configuration', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    final opened = <String>[];
    messenger.setMockMethodCallHandler(launcher, (call) async {
      opened.add(call.arguments['url'] as String);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(launcher, null));
    final bridge = TestConnection();
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    const logPath = '/Station files/rotctld-startup.log';
    bridge.show({
      'type': 'hamlibStartup',
      'daemon': 'rotctld',
      'status': 'error',
      'message': 'rotctld exited during startup.',
      'logPath': logPath,
    });
    await tester.pumpAndSettle();
    expect(find.text('rotctld exited during startup.'), findsOneWidget);
    await tester.tap(find.text('Open log'));
    await tester.pumpAndSettle();
    expect(opened, [Uri.file(logPath).toString()]);
    await tester.tap(find.text('Configure rotctld'));
    await tester.pumpAndSettle();
    final testButton = find.text('Test rotctld connection');
    expect(testButton.hitTestable(), findsOneWidget);
    await tester.tap(testButton);
    await tester.pumpAndSettle();
    expect(bridge.sent.last, {
      'command': 'testHamlib',
      'daemon': 'rotctld',
      'address': '127.0.0.1:4533',
      'model': 603,
    });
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

  testWidgets('pass reports reuse the second observer saved in Settings', (
    tester,
  ) async {
    final bridge = TestConnection();
    final ready = bridge.events.firstWhere((event) => event['type'] == 'ready');
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    final startup = await ready;
    await tester.tap(find.byTooltip('Station settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Observer'));
    await tester.pumpAndSettle();
    final field = find.widgetWithText(
      TextFormField,
      'Second observer grid (optional)',
    );
    await tester.ensureVisible(field);
    await tester.enterText(field, 'fn31pr');
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    final saved = bridge.sent.last;
    expect(saved['command'], 'saveStationSettings');
    expect(saved['settings']['observer']['secondGrid'], 'FN31PR');
    bridge.show({
      'type': 'stationSettings',
      'settings': saved['settings'],
      'location': startup['location'],
    });
    await tester.pumpAndSettle();
    for (var attempt = 0; attempt < 2; attempt++) {
      await tester.tap(find.byTooltip('Operator tools'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pass reports and ephemerides'));
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(TextFormField, 'Second observer grid (optional)'),
        findsNothing,
      );
      expect(find.text('Second observer · FN31PR'), findsOneWidget);
      await tester.tap(find.text('Generate'));
      await tester.pump();
      final request = bridge.sent.last;
      expect(request['command'], 'operatorReport');
      expect(request['secondGrid'], 'FN31PR');
      bridge.show({
        'type': 'operatorReport',
        'requestId': request['requestId'],
        'rows': <StationMessage>[],
      });
      await tester.pumpAndSettle();
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'device location fills observer coordinates for review before saving',
    (tester) async {
      const channel = MethodChannel('flutter.baseflow.com/geolocator');
      final messenger = tester.binding.defaultBinaryMessenger;
      var requests = 0;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => switch (call.method) {
          'isLocationServiceEnabled' => true,
          'checkPermission' => 0,
          'requestPermission' => ++requests == 1 ? 0 : 2,
          'getCurrentPosition' => {
            'latitude': 40.123456,
            'longitude': -105.654321,
            'accuracy': 18.0,
          },
          _ => throw UnsupportedError(call.method),
        },
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final bridge = TestConnection();
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Station settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Observer'));
      await tester.pumpAndSettle();

      final button = find.text('Use device location');
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Allow location access in your device settings, then try again.',
        ),
        findsOneWidget,
      );
      expect(find.text('39.7392'), findsOneWidget);

      await tester.tap(find.text('Maidenhead grid'));
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text('Device location · ±18 m'), findsOneWidget);
      expect(find.text('40.123456'), findsOneWidget);
      expect(find.text('-105.654321'), findsOneWidget);
      expect(find.text('Maidenhead grid · DN70EC'), findsOneWidget);
      expect(
        bridge.sent.where((event) => event['command'] == 'saveStationSettings'),
        isEmpty,
      );

      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      expect(bridge.sent.last['command'], 'saveStationSettings');
      expect(bridge.sent.last['settings']['observer'], {
        'latitudeDeg': 40.123456,
        'longitudeDeg': -105.654321,
        'heightM': 1600,
      });
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'phone saves device coordinates and altitude to the shared station on Apply',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const channel = MethodChannel('flutter.baseflow.com/geolocator');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => switch (call.method) {
          'isLocationServiceEnabled' => true,
          'checkPermission' => 2,
          'getCurrentPosition' => {
            'latitude': 40.123456,
            'longitude': -105.654321,
            'accuracy': 12.0,
            'altitude': 1643.7,
            'altitude_accuracy': 15.0,
          },
          _ => throw UnsupportedError(call.method),
        },
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final bridge = TestConnection(
        phoneObserver: {
          'latitudeDeg': 39.7392,
          'longitudeDeg': -104.9903,
          'heightM': 1600,
        },
      );
      await tester.pumpWidget(
        StationApp(connection: bridge, remoteActions: const SizedBox()),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(NavigationBar),
          matching: find.text('Station'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Station settings'));
      await tester.tap(find.text('Station settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Observer'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Use device location'));
      await tester.pumpAndSettle();
      expect(find.text('40.123456'), findsOneWidget);
      expect(find.text('1644'), findsOneWidget);
      expect(find.textContaining('Device altitude · ±15 m'), findsOneWidget);
      expect(find.text('Maidenhead grid · DN70EC'), findsOneWidget);
      expect(
        bridge.sent.where((event) => event['command'] == 'saveObserver'),
        isEmpty,
      );
      final secondObserver = find.widgetWithText(
        TextFormField,
        'Second observer grid (optional)',
      );
      await tester.ensureVisible(secondObserver);
      await tester.enterText(secondObserver, 'fn31pr');
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      const observer = {
        'latitudeDeg': 40.123456,
        'longitudeDeg': -105.654321,
        'heightM': 1644,
        'secondGrid': 'FN31PR',
      };
      expect(bridge.sent.last, {'command': 'saveObserver', ...observer});
      bridge.show({
        'type': 'stationObserver',
        'observer': observer,
        'location': {...observer, 'grid': 'DN70EC'},
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('Grid DN70EC'), findsOneWidget);
      expect(bridge.sent.last['command'], 'preview');
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Windows location failure shows recovery steps and opens Settings',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const channel = MethodChannel('flutter.baseflow.com/geolocator');
      final calls = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return switch (call.method) {
          'isLocationServiceEnabled' => true,
          'requestPermission' => throw PlatformException(code: 'UNKNOWN_ERROR'),
          'openLocationSettings' => true,
          _ => throw UnsupportedError(call.method),
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final bridge = TestConnection();
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Station settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Observer'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Use device location'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('set Geolocation Service to Manual'),
        findsOneWidget,
      );
      await tester.tap(find.text('Open Windows location settings'));
      await tester.pumpAndSettle();
      expect(calls.last, 'openLocationSettings');
      await tester.pumpWidget(const SizedBox());
    },
  );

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
        'pass': {
          'elements': {
            'source': 'CelesTrak',
            'epoch': '2026-12-11T16:15:22.000Z',
          },
        },
      });
      bridge.show({
        'type': 'sample',
        'azimuthDeg': 30,
        'elevationDeg': 45,
        'rxHz': 437802000,
        'txHz': 145989000,
      });
      await tester.pumpAndSettle();
      final beforeSavedSelection = bridge.sent.length;
      await tester.tap(find.text('SO-50 FM'));
      await tester.pumpAndSettle();
      expect(bridge.sent, hasLength(beforeSavedSelection));
      expect(find.text('After this pass · SO-50 FM'), findsOneWidget);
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
      expect(find.text('After this pass · AO-7 Mode B'), findsOneWidget);
      expect(find.text('ISS FM voice repeater'), findsOneWidget);
      final currentEpoch = find.text(
        'Keps · CelesTrak · Epoch 2026-12-11 16:15:22 UTC',
      );
      expect(currentEpoch, findsOneWidget);
      expect(find.text('RX frequency · FM'), findsOneWidget);
      expect(find.text('TX estimate · FM'), findsOneWidget);
      expect(find.text('Stop pass'), findsOneWidget);
      bridge.show({'type': 'done', 'stopped': false});
      await tester.pumpAndSettle();
      expect(bridge.sent.last['command'], 'preview');
      expect(bridge.sent.last['noradId'], 7530);
      expect(currentEpoch, findsNothing);
      bridge.show({
        'type': 'preview',
        'requestId': bridge.sent.last['requestId'],
        'elements': {'source': 'AMSAT', 'epoch': '2026-12-11T15:34:56.000Z'},
      });
      await tester.pumpAndSettle();
      expect(
        find.text('Keps · AMSAT · Epoch 2026-12-11 15:34:56 UTC'),
        findsOneWidget,
      );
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

  testWidgets('restores rotator selection but waits for cable confirmation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final cable = {
      'neutralAzimuthDeg': 0,
      'clockwiseDeg': 180,
      'counterclockwiseDeg': 180,
    };
    final bridge = TestConnection(
      cableWrap: cable,
      displayPreferences: {'useRotator': true},
    );
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    final rotator = find.widgetWithText(SwitchListTile, 'Rotator');
    final track = find.widgetWithText(FilledButton, 'Track live');
    expect(tester.widget<SwitchListTile>(rotator).value, isTrue);
    expect(tester.widget<FilledButton>(track).onPressed, isNull);
    expect(bridge.sent.where((event) => event['command'] == 'live'), isEmpty);
    final savedRotatorValues = bridge.sent
        .where((event) => event['command'] == 'saveRotatorPreference')
        .map((event) => event['useRotator']);

    await tester.tap(rotator);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(rotator).value, isFalse);
    expect(tester.widget<FilledButton>(track).onPressed, isNotNull);
    expect(savedRotatorValues, [false]);

    bridge.show({
      'type': 'cableWrap',
      'cableWrap': {...cable, 'cableOffsetDeg': 0},
    });
    await tester.pumpAndSettle();
    await tester.tap(rotator);
    await tester.pumpAndSettle();
    expect(savedRotatorValues, [false, true]);
    await tester.tap(track);
    await tester.pumpAndSettle();
    expect(bridge.sent.last['command'], 'live');
    expect(bridge.sent.last['rotator'], '127.0.0.1:4533');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('refreshes Keps during tracking and keeps the last good time', (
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
      bridge.sent.firstWhere((event) => event['command'] == 'orbitStatus'),
      {'command': 'orbitStatus', 'source': 'amsat', 'group': 'all'},
    );
    final now = DateTime.now().toUtc();
    const interval = Duration(hours: 2);
    final due = now.add(const Duration(minutes: 15));
    bridge.show({
      'type': 'orbitStatus',
      'provider': 'AMSAT',
      'downloadedAt': due.subtract(interval).toIso8601String(),
      'refreshAt': due.toIso8601String(),
    });
    await tester.pumpAndSettle();
    final keps = find.textContaining('Keps · AMSAT');
    final initial = tester.widget<Text>(keps).data;
    expect(initial, contains('Updated'));
    expect(find.textContaining(RegExp(r'^Next .* · in ')), findsOneWidget);

    await tester.tap(find.text('Track live'));
    bridge.show({'type': 'phase', 'phase': 'tracking'});
    await tester.pumpAndSettle();
    final button = find.byTooltip('Refresh Keps');
    await tester.tap(button);
    await tester.pump();
    final refresh = bridge.sent.last;
    expect(refresh['command'], 'refreshKeps');
    expect(refresh['source'], 'amsat');
    final refreshButton = find.ancestor(
      of: button,
      matching: find.byType(IconButton),
    );
    expect(tester.widget<IconButton>(refreshButton).onPressed, isNull);
    bridge.show({
      'type': 'kepsRefresh',
      'provider': 'AMSAT',
      'requestId': refresh['requestId'],
      'message': 'Mock provider failure',
    });
    await tester.pumpAndSettle();
    expect(find.text('Keps refresh failed'), findsOneWidget);
    expect(tester.widget<Text>(keps).data, initial);
    expect(find.textContaining(RegExp(r'^Next .* · in ')), findsOneWidget);
    expect(find.text('Stop pass'), findsOneWidget);

    await tester.tap(button);
    await tester.pump();
    final retry = bridge.sent.last;
    bridge.show({
      'type': 'orbitStatus',
      'provider': 'AMSAT',
      'downloadedAt': now.toIso8601String(),
      'refreshAt': now.add(interval).toIso8601String(),
    });
    bridge.show({
      'type': 'kepsRefresh',
      'provider': 'AMSAT',
      'requestId': retry['requestId'],
    });
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(keps).data, isNot(initial));
    expect(find.text('Keps refresh failed'), findsNothing);
    expect(find.text('Stop pass'), findsOneWidget);
    expect(bridge.sent.last, retry);
    final countdown = find.textContaining(RegExp(r'^Next .* · in '));
    final firstCountdown = tester.widget<Text>(countdown).data;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1100)),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(tester.widget<Text>(countdown).data, isNot(firstCountdown));

    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('narrow-catalog-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upcoming AOS'));
    await tester.pumpAndSettle();
    expect(button.hitTestable(), findsOneWidget);
    expect(countdown.hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'automatically refreshes expired Keps with no satellite selected',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = TestConnection();
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      await tester.tap(find.text('All amateur'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('NOAA satellites').last);
      await tester.pumpAndSettle();
      final now = DateTime.now().toUtc();
      final track = find.widgetWithText(FilledButton, 'Track live');
      expect(tester.widget<FilledButton>(track).onPressed, isNull);
      bridge.show({
        'type': 'orbitStatus',
        'provider': 'SatNOGS',
        'downloadedAt': now
            .subtract(const Duration(hours: 3))
            .toIso8601String(),
        'refreshAt': now.subtract(const Duration(hours: 1)).toIso8601String(),
      });
      await tester.pump(const Duration(seconds: 1));
      final refresh = bridge.sent.last;
      expect(refresh['command'], 'refreshKeps');
      expect(refresh['group'], 'noaa');
      expect(refresh['automatic'], isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(bridge.sent.where((event) => event['command'] == 'refreshKeps'), [
        refresh,
      ]);

      bridge.show({
        'type': 'kepsRefresh',
        'provider': 'SatNOGS',
        'requestId': refresh['requestId'],
        'message': 'Mock provider failure',
        'retryAt': now.add(const Duration(minutes: 5)).toIso8601String(),
      });
      await tester.pump(const Duration(seconds: 1));
      expect(bridge.sent.where((event) => event['command'] == 'refreshKeps'), [
        refresh,
      ]);
      expect(find.text('Keps refresh failed'), findsOneWidget);
      expect(find.textContaining(RegExp(r'^Next .* · in ')), findsOneWidget);
      expect(bridge.sent.where((event) => event['command'] == 'live'), isEmpty);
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
    final modeSpans =
        (tester.widget<Text>(issModes).textSpan! as TextSpan).children!;
    expect((modeSpans[0] as TextSpan).style!.color, const Color(0xFF8BE3A2));
    expect((modeSpans[2] as TextSpan).style!.color, const Color(0xFFFF8A88));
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
      const amsatUrl = 'https://www.amsat.org/live-fm-satellites/#:~:text=ISS';
      bridge.show({
        'type': 'amsatComments',
        'comments': [
          {
            'names': ['ISS', 'Zarya'],
            'text': comment,
            'category': 'fm',
            'url': amsatUrl,
          },
        ],
      });
      await tester.pumpAndSettle();
      final iss = find.widgetWithText(ListTile, 'ISS FM voice repeater');
      final so50 = find.widgetWithText(ListTile, 'SO-50 FM');
      expect(iss, findsOneWidget);
      expect(so50, findsNothing);
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Tooltip &&
              widget.richMessage?.toPlainText().startsWith(comment) == true,
        ),
        findsNWidgets(2),
      );
      const launcher = MethodChannel('plugins.flutter.io/url_launcher');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final opened = <String>[];
      messenger.setMockMethodCallHandler(launcher, (call) async {
        if (call.method != 'launch') return false;
        final url = (call.arguments as Map)['url'] as String;
        opened.add(url);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(launcher, null));
      final title = find.descendant(
        of: iss,
        matching: find.text('ISS FM voice repeater'),
      );
      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await pointer.addPointer(location: const Offset(2, 2));
      await pointer.moveTo(tester.getCenter(title));
      await tester.pumpAndSettle();
      final link = find.text('Open on AMSAT ↗');
      expect(link, findsOneWidget);
      await pointer.moveTo(tester.getCenter(link));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(link);
      await pointer.removePointer();
      await tester.pumpAndSettle();
      expect(opened, [amsatUrl]);
      await tester.longPress(title);
      await tester.pumpAndSettle();
      await tester.tap(link);
      await tester.pumpAndSettle();
      expect(opened, [amsatUrl, amsatUrl]);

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
        (text: comment, url: Uri.parse(amsatUrl)),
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
      expect(bridge.sent.last, {
        'command': 'saveDisplayPreferences',
        'heardOnly': false,
      });
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'the satellite panel contains five readouts above the side-by-side hardware panels',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bridge = TestConnection();
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      final observer = find.text(
        'Observer · 39.7392° N, 104.9903° W · Grid DM79MR',
      );
      expect(observer, findsOneWidget);
      final heading = find.text('Antenna rotator');
      final radio = find.text('Radio');
      final panel = find.byKey(const ValueKey('selected-satellite-panel'));
      for (final readout in [
        'Azimuth',
        'Elevation',
        'Distance',
        'RX frequency · FM',
        'TX estimate · FM',
      ]) {
        expect(
          find.descendant(of: panel, matching: find.text(readout)),
          findsOneWidget,
        );
      }
      expect(
        tester.getTopLeft(heading).dy,
        greaterThan(tester.getBottomLeft(panel).dy),
      );
      expect(tester.getTopLeft(radio).dy, tester.getTopLeft(heading).dy);
      expect(
        tester.getTopLeft(radio).dx,
        greaterThan(tester.getTopLeft(heading).dx),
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
      final antenna = find.text('Antenna position · 45.0° az, 20.0° el');
      expect(antenna, findsOneWidget);
      expect(tester.getTopLeft(antenna).dx, tester.getTopLeft(heading).dx);
      bridge.show({...position, 'model': 'GS-232B', 'modelId': 603});
      await tester.pumpAndSettle();
      final model = find.text('GS-232B · Model 603');
      expect(tester.widget<Text>(model).style?.decoration, isNull);
      await tester.longPress(model);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open rotctld settings'));
      await tester.pumpAndSettle();
      expect(find.text('rotctld Hamlib model ID'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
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
      expect(
        find.text('Antenna position · 46.0° az, 20.0° el'),
        findsOneWidget,
      );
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
    },
  );

  testWidgets('daemon disconnects warn on the relevant readouts and clear', (
    tester,
  ) async {
    final bridge = TestConnection();
    await tester.pumpWidget(StationApp(connection: bridge));
    await tester.pumpAndSettle();
    final radio = bridge.sent.firstWhere(
      (message) => message['command'] == 'monitorRigctld',
    );
    final rotator = bridge.sent.firstWhere(
      (message) => message['command'] == 'monitorRotator',
    );
    bridge.show({
      'type': 'rigctldStatus',
      'requestId': radio['requestId'],
      'connected': false,
    });
    bridge.show({
      'type': 'rotatorPosition',
      'requestId': rotator['requestId'],
      'message': 'rotctld unavailable',
    });
    await tester.pumpAndSettle();
    expect(find.byTooltip('rigctld is unreachable'), findsNWidgets(2));
    expect(
      tester
          .widget<Text>(find.text('Antenna position unavailable'))
          .style
          ?.color,
      const Color(0xFFFF8A88),
    );
    expect(
      tester.widget<Text>(find.text('rigctld unavailable')).style?.color,
      const Color(0xFFFF8A88),
    );
    expect(find.text('Configure rotctld'), findsOneWidget);
    await tester.tap(find.text('Configure rigctld'));
    await tester.pumpAndSettle();
    expect(find.text('Test rigctld connection'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    bridge.show({
      'type': 'rigctldStatus',
      'requestId': radio['requestId'],
      'connected': true,
    });
    bridge.show({
      'type': 'rotatorPosition',
      'requestId': rotator['requestId'],
      'azimuthDeg': 45,
      'elevationDeg': 20,
      'model': 'GS-232B',
      'modelId': 603,
    });
    bridge.show({
      'type': 'radioStatus',
      'requestId': radio['requestId'],
      'status': {
        'model': 'FT-991',
        'modelId': 1035,
        'activeVfo': 'VFOA',
        'txVfo': 'VFOB',
        'split': true,
        'vfos': [
          {'vfo': 'VFOA', 'frequencyHz': 437792854, 'mode': 'FM'},
          {'vfo': 'VFOB', 'frequencyHz': 145992394, 'mode': 'FM'},
        ],
      },
    });
    await tester.pumpAndSettle();
    expect(find.byTooltip('rigctld is unreachable'), findsNothing);
    expect(find.text('Antenna position · 45.0° az, 20.0° el'), findsOneWidget);
    expect(find.text('VFO A · 437.792854 MHz · FM · RX'), findsOneWidget);
    expect(find.text('VFO B · 145.992394 MHz · FM · TX'), findsOneWidget);
    expect(find.text('Split · On'), findsOneWidget);
    for (final (label, daemon) in [
      ('GS-232B · Model 603', 'rotctld'),
      ('FT-991 · Model 1035', 'rigctld'),
    ]) {
      final model = find.widgetWithText(TextButton, label);
      await tester.ensureVisible(model);
      await tester.tap(model);
      await tester.pumpAndSettle();
      expect(find.text('Test $daemon connection'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'tracking settings save multiple built-in and custom Keplerian sources',
    (tester) async {
      final bridge = TestConnection();
      await tester.pumpWidget(StationApp(connection: bridge));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Station settings'));
      await tester.pumpAndSettle();
      final addSource = find.widgetWithText(TextButton, 'Add Keplerian source');
      await tester.ensureVisible(addSource);
      await tester.tap(addSource);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Source name'),
        'Other satellites',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'HTTPS catalog URL'),
        'https://example.test/keps.tle',
      );
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      final celestrak = find.widgetWithText(FilterChip, 'CelesTrak');
      await tester.ensureVisible(celestrak);
      await tester.tap(celestrak);
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      final settings = bridge.sent.lastWhere(
        (event) => event['command'] == 'saveStationSettings',
      );
      final prefs = (settings['settings'] as Map)['preferences'] as Map;
      final custom = (prefs['customOrbitSources'] as List).single as Map;
      expect(custom['url'], 'https://example.test/keps.tle');
      expect(custom['name'], 'Other satellites');
      expect(prefs['orbitSources'], ['amsat', custom['id'], 'celestrak']);
      await tester.pumpWidget(const SizedBox());
    },
  );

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
      expect(find.text('436.800123 MHz'), findsNothing);
      final preview = bridge.sent.last;
      expect(preview['command'], 'preview');
      bridge.show({
        'type': 'preview',
        'requestId': preview['requestId'],
        'azimuthDeg': 92.5,
        'elevationDeg': -12.0,
        'rxHz': 436799321,
        'rangeKm': 4372,
      });
      await tester.pumpAndSettle();
      expect(find.text('436.799321 MHz'), findsOneWidget);
      expect(find.text('4372 km'), findsOneWidget);
      expect(find.text('Calculating current position…'), findsNothing);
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
        'rangeKm': 4825.7,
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
      expect(find.text('Distance'), findsOneWidget);
      expect(find.text('4826 km'), findsOneWidget);
      expect(find.text('© OpenStreetMap contributors'), findsOneWidget);
      expect(
        tester.widget<TileLayer>(find.byType(TileLayer)).urlTemplate,
        'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
      );
      expect(find.bySemanticsLabel('Satellite ground track'), findsOneWidget);
      await tester.tap(find.text('Map options'));
      await tester.pumpAndSettle();
      for (final label in [
        'Sun marker',
        'Moon marker',
        'Maidenhead grid',
        'Day/night terminator',
      ]) {
        await tester.ensureVisible(find.text(label));
        await tester.tap(find.text(label));
      }
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Sun · 7.50° N, 111.00° E'), findsOneWidget);
      expect(find.byTooltip('Moon · 5.00° S, 55.00° W'), findsOneWidget);
      expect(observer, findsOneWidget);
      final map = find.byType(FlutterMap);
      final center = tester.getCenter(map);
      final camera = tester.widget<FlutterMap>(map).mapController!;
      final overview = camera.camera.zoom;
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
      expect(camera.camera.zoom, greaterThan(overview));
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: center,
          kind: PointerDeviceKind.mouse,
          scrollDelta: const Offset(0, 30),
        ),
      );
      await tester.pumpAndSettle();
      expect(dashboard.pixels, dashboardOffset);
      final beforePan = camera.camera.center;
      await tester.dragFrom(
        center,
        const Offset(-48, 25),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(camera.camera.center, isNot(beforePan));
      await tester.tap(find.byTooltip('Center on satellite'));
      await tester.pumpAndSettle();
      expect(camera.camera.center.latitude, closeTo(12.345, 0.001));
      expect(camera.camera.center.longitude, lessThan(-100));
      await tester.tap(find.byTooltip('Center on observer'));
      await tester.pumpAndSettle();
      expect(camera.camera.center.latitude, closeTo(39.7392, 0.001));
      expect(camera.camera.center.longitude, closeTo(-104.9903, 0.001));
      final observerCenter = camera.camera.center;
      final observerZoom = camera.camera.zoom;
      Future<void> selectBasemap(String label) async {
        await tester.tap(find.text('Map options'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('map-options-basemap')));
        await tester.pumpAndSettle();
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Apply'));
        await tester.pumpAndSettle();
      }

      await selectBasemap('Basic');
      expect(find.byType(TileLayer), findsNothing);
      expect(find.text('Labels: Natural Earth'), findsOneWidget);
      expect(find.bySemanticsLabel('Satellite ground track'), findsOneWidget);
      expect(observer, findsOneWidget);
      expect(camera.camera.center, observerCenter);
      expect(camera.camera.zoom, observerZoom);
      expect(bridge.sent.last['command'], 'saveDisplayPreferences');
      expect(bridge.sent.last['basemap'], 'basic');

      await selectBasemap('OpenStreetMap');
      expect(find.byType(TileLayer), findsOneWidget);
      expect(find.text('© OpenStreetMap contributors'), findsOneWidget);
      await tester.tap(find.byTooltip('Reset world map'));
      await tester.pumpAndSettle();
      expect(camera.camera.zoom, closeTo(overview, 0.000001));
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
    PackageInfo.setMockInitialValues(
      appName: 'Satellite Station',
      packageName: 'net.satellitestation.satellite_station',
      version: '0.3.15',
      buildNumber: '25',
      buildSignature: '',
    );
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
    final labels = summary.children.cast<Text>();
    expect(labels[0].data, startsWith('AOS in '));
    expect(labels[1].data, 'Duration 8m 0s');
    expect(labels[2].data, startsWith('AOS '));
    expect(labels[3].data, startsWith('LOS '));
    expect(labels[0].style!.color, const Color(0xFF8BE3A2));
    expect(labels[2].style!.color, const Color(0xFF8BE3A2));
    expect(labels[3].style!.color, const Color(0xFFFFD766));
    expect(find.text('Local time'), findsNothing);
    expect(
      titles.last,
      'Satellite Station 0.3.15 · 39.7392° N, 104.9903° W · Grid DM79MR · '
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
