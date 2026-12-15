import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:satellite_station/bridge.dart';
import 'package:satellite_station/satnogs_transponders.dart';

Future<List<StationMessage>> lookup(int id) => findSatnogsTransponders(
  id,
  fetch: (uri) async {
    expect(uri.host, 'db.satnogs.org');
    return switch (uri.path) {
      '/api/satellites/' => [
        {'norad_cat_id': id, 'name': 'Fixture satellite'},
      ],
      '/api/transmitters/' => [
        {
          'norad_cat_id': id + 1,
          'uuid': 'different-satellite',
          'downlink_low': 145000000,
        },
        {
          'norad_cat_id': id,
          'uuid': 'beacon',
          'description': 'Beacon',
          'downlink_low': 434600000,
          'mode': 'CW',
        },
        {
          'norad_cat_id': id,
          'uuid': 'linear',
          'description': 'Linear transponder',
          'alive': true,
          'status': 'active',
          'invert': true,
          'downlink_low': 434610000,
          'downlink_high': 434670000,
          'mode': 'USB',
          'uplink_low': 146935000,
          'uplink_high': 146995000,
          'uplink_mode': 'LSB',
        },
        {
          'norad_cat_id': id,
          'uuid': 'voice',
          'description': 'Voice repeater CTCSS 67.0 Hz',
          'downlink_low': 434700000,
          'mode': 'FM',
          'uplink_low': 146950000,
          'uplink_mode': 'FM',
        },
        {
          'norad_cat_id': id,
          'uuid': 'data',
          'description': 'Digital service',
          'downlink_low': 434800000,
          'mode': 'BPSK',
        },
      ],
      _ => throw StateError('Unexpected request $uri'),
    };
  },
);

void main() {
  test(
    'filters by NORAD and preserves independent uplink and downlink modes',
    () async {
      final rows = await lookup(90001);
      expect(rows, hasLength(4));
      final linear = rows.first;
      expect(linear['name'], 'Fixture satellite');
      expect(linear['satnogsId'], 'linear');
      expect(linear['downlinkHz'], 434640000);
      expect(linear['uplinkHz'], 146965000);
      expect(linear['downlinkMode'], 'USB');
      expect(linear['uplinkMode'], 'LSB');
      final beacon = rows.singleWhere((row) => row['satnogsId'] == 'beacon');
      expect(beacon['uplinkHz'], isNull);
      final voice = rows.singleWhere((row) => row['satnogsId'] == 'voice');
      expect(voice['uplinkToneHz'], 67.0);
      final data = rows.singleWhere((row) => row['satnogsId'] == 'data');
      expect(data['downlinkMode'], isNull);
    },
  );

  testWidgets('selects a catalog record for review by NORAD ID', (
    tester,
  ) async {
    StationMessage? selected;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              return TextButton(
                onPressed: () async {
                  selected = await showDialog<StationMessage>(
                    context: context,
                    builder: (_) =>
                        SatnogsPicker(initialId: '90001', lookup: lookup),
                  );
                },
                child: const Text('Look up'),
              );
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('Look up'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Search SatNOGS'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Linear transponder'));
    await tester.pumpAndSettle();
    expect(selected?['satnogsId'], 'linear');
    expect(selected?['noradId'], 90001);
  });
}
