import 'dart:async';
import 'dart:ffi';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:satellite_station/software_updates.dart';

StationRelease _published(Abi platform) => StationRelease.fromJson({
  'tag_name': 'v0.10.0',
  'assets': [
    {'name': 'Satellite-Station-0.10.0-Windows-x64.zip', 'state': 'uploaded'},
    {'name': 'Satellite-Station-Android-arm64-0.10.0.apk', 'state': 'uploaded'},
  ],
}, platform);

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
