import 'dart:async';
import 'dart:ffi' show Abi;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:satellite_station/software_updates.dart';
import 'package:shared_preferences/shared_preferences.dart';

StationRelease _published(Abi platform) => StationRelease.fromJson({
  'tag_name': 'v0.10.0',
  'assets': [
    {'name': 'Satellite-Station-0.10.0-Windows-x64.zip', 'state': 'uploaded'},
    {'name': 'Satellite-Station-Android-arm64-0.10.0.apk', 'state': 'uploaded'},
  ],
}, platform);

Widget _startup(
  Future<StationRelease> Function() checkRelease, {
  String version = '0.9.9',
}) {
  final navigator = GlobalKey<NavigatorState>();
  return StartupUpdateCheck(
    navigator: () => navigator.currentState,
    installed: Future.value(
      PackageInfo(
        appName: 'Satellite Station',
        packageName: 'satellite_station',
        version: version,
        buildNumber: '25',
      ),
    ),
    checkRelease: checkRelease,
    child: MaterialApp(
      navigatorKey: navigator,
      home: const Scaffold(body: Text('Station ready')),
    ),
  );
}

void main() {
  test('compares release numbers and selects only an uploaded platform build', () {
    final release = _published(Abi.windowsX64);
    expect(release.compareToInstalled('0.9.9'), greaterThan(0));
    expect(release.compareToInstalled('0.10.0+42'), 0);
    expect(release.compareToInstalled('0.10.0-rc.1'), greaterThan(0));
    expect(release.compareToInstalled('0.11.0'), lessThan(0));
    expect(
      release.download.path,
      '/toddinpal/satellite-station/releases/download/v0.10.0/Satellite-Station-0.10.0-Windows-x64.zip',
    );
    expect(
      _published(Abi.androidArm64).download.path,
      '/toddinpal/satellite-station/releases/download/v0.10.0/Satellite-Station-Android-arm64-0.10.0.apk',
    );
    expect(
      _published(Abi.linuxX64).download.path,
      '/toddinpal/satellite-station/releases/tag/v0.10.0',
    );
  });

  testWidgets(
    'startup remembers a skipped version and prompts for a newer one',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final first = _published(Abi.windowsX64);
      final next = StationRelease.fromJson({
        'tag_name': 'v0.10.1',
      }, Abi.windowsX64);
      var latest = first;
      var checks = 0;
      Future<StationRelease> checkRelease() async {
        checks++;
        return latest;
      }

      Future<void> launch() async {
        await tester.pumpWidget(_startup(checkRelease));
        await tester.pumpAndSettle();
      }

      await launch();
      expect(
        find.textContaining('Version 0.10.0 is available'),
        findsOneWidget,
      );
      await tester.tap(find.text('Skip this version'));
      await tester.pumpAndSettle();
      expect(find.text('Station ready'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      await launch();
      expect(checks, 2);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pumpWidget(const SizedBox());

      latest = next;
      await launch();
      expect(checks, 3);
      expect(
        find.textContaining('Version 0.10.1 is available'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('accepting the mobile-size startup prompt opens the APK link', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(380, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final opened = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'launch');
      opened.add((call.arguments as Map)['url'] as String);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final release = _published(Abi.androidArm64);

    await tester.pumpWidget(_startup(() async => release));
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
    await tester.tap(find.text('Download update'));
    await tester.pumpAndSettle();
    expect(opened, [release.download.toString()]);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('startup stays quiet when current or the release check fails', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      _startup(() async => _published(Abi.windowsX64), version: '0.10.0'),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await tester.pumpWidget(const SizedBox());

    await tester.pumpWidget(
      _startup(() async => throw const FormatException('Offline')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Station ready'), findsOneWidget);
  });

  testWidgets(
    'checks only on request and keeps the download link after an error',
    (tester) async {
      var calls = 0;
      final second = Completer<StationRelease>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SoftwareUpdates(
              installed: PackageInfo(
                appName: 'Satellite Station',
                packageName: 'satellite_station',
                version: '0.9.9',
                buildNumber: '25',
              ),
              checkRelease: () async {
                calls++;
                if (calls == 1) throw const FormatException('Invalid response');
                return second.future;
              },
            ),
          ),
        ),
      );
      expect(calls, 0);
      expect(find.text('Installed version · 0.9.9'), findsOneWidget);
      expect(find.text('Build 25'), findsOneWidget);
      await tester.tap(find.text('Check for updates'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Couldn’t reach GitHub'), findsOneWidget);
      expect(find.text('Download latest version'), findsOneWidget);

      await tester.tap(find.text('Check for updates'));
      await tester.pump();
      expect(find.text('Checking…'), findsOneWidget);
      second.complete(_published(Abi.windowsX64));
      await tester.pumpAndSettle();
      expect(find.text('Version 0.10.0 is available.'), findsOneWidget);
    },
  );
}
