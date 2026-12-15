import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:satellite_station/bridge.dart';
import 'package:satellite_station/field_catalog.dart';

const fieldTarget = {
  'noradId': 900001,
  'name': 'Field preset',
  'downlinkHz': 436100000,
  'downlinkMode': 'FM',
};
const desktopTarget = {
  'noradId': 900002,
  'name': 'Desktop preset',
  'downlinkHz': 436200000,
  'downlinkMode': 'FM',
};

Future<void> synced(FieldCatalog catalog, void Function() start) {
  final result = Completer<void>();
  void listener() {
    if (!catalog.syncing) {
      catalog.removeListener(listener);
      result.complete();
    }
  }

  catalog.addListener(listener);
  start();
  return result.future.timeout(const Duration(seconds: 5));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'field catalog migrates, pulls desktop presets and sends offline edits after restart',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'satellite-catalog-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final legacy = File.fromUri(directory.uri.resolve('station.json'));
      await legacy.writeAsString(
        jsonEncode({
          'targets': [fieldTarget],
          'saved': [900001],
          'observer': {'heightM': 1500},
        }),
      );
      var catalog = FieldCatalog(directory: directory);
      final desktop = <int, StationMessage>{900002: desktopTarget};
      List<StationMessage>? received;
      Future<StationMessage> exchange(List<StationMessage> changes) async {
        received = changes;
        for (final change in changes) {
          desktop[change['noradId'] as int] = change['after'] as StationMessage;
        }
        return {'satellites': desktop.values.toList(), 'conflicts': <int>[]};
      }

      await synced(
        catalog,
        () => catalog.configure(station: 'fixture', exchange: exchange),
      );
      expect(catalog.saved, {900001, 900002});
      expect(received?.single['initial'], true);
      catalog.configure();
      await catalog.edit((targets, _) {
        targets[900002] = {...desktopTarget, 'downlinkHz': 436201000};
      });
      catalog.dispose();

      catalog = FieldCatalog(directory: directory);
      addTearDown(catalog.dispose);
      await catalog.open();
      expect(catalog.targets[900002]?['downlinkHz'], 436201000);
      await synced(
        catalog,
        () => catalog.configure(station: 'fixture', exchange: exchange),
      );
      expect(received?.single['before'], desktopTarget);
      expect(desktop[900002]?['downlinkHz'], 436201000);
      expect(catalog.pending, 0);
      expect(
        jsonDecode(await legacy.readAsString())['observer']['heightM'],
        1500,
      );
    },
  );

  test(
    'conflicts survive restart and accepting the desktop replaces the offline copy',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'satellite-conflict-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final desktop = <int, StationMessage>{900002: desktopTarget};
      var flagConflict = false;
      Future<StationMessage> exchange(List<StationMessage> changes) async {
        return {
          'satellites': desktop.values.toList(),
          'conflicts': [if (flagConflict && changes.isNotEmpty) 900002],
        };
      }

      var catalog = FieldCatalog(directory: directory);
      await synced(
        catalog,
        () => catalog.configure(station: 'fixture', exchange: exchange),
      );
      catalog.configure();
      await catalog.edit(
        (targets, _) =>
            targets[900002] = {...desktopTarget, 'downlinkHz': 436211000},
      );
      desktop[900002] = {...desktopTarget, 'downlinkHz': 436222000};
      flagConflict = true;
      await synced(
        catalog,
        () => catalog.configure(station: 'fixture', exchange: exchange),
      );
      expect(catalog.conflicts, {900002});
      expect(catalog.phoneEntry(900002)?['downlinkHz'], 436211000);
      catalog.dispose();

      catalog = FieldCatalog(directory: directory);
      addTearDown(catalog.dispose);
      await synced(
        catalog,
        () => catalog.configure(station: 'fixture', exchange: exchange),
      );
      expect(catalog.conflicts, {900002});
      await catalog.resolve(
        900002,
        keepPhone: false,
        phone: catalog.phoneEntry(900002),
        desktop: catalog.stationEntry(900002),
      );
      expect(catalog.conflicts, isEmpty);
      expect(catalog.phoneEntry(900002)?['downlinkHz'], 436222000);
    },
  );
}
