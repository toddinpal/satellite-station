import 'dart:async';
import 'dart:io';

import '../lib/mobile_connection.dart';

Future<void> main(List<String> arguments) async {
  final pair = StationPairing.parse(
    await File(arguments.single).readAsString(),
  );
  final mobile = MobileStationConnection(pair);
  final ready = mobile.events
      .firstWhere(
        (event) => event['type'] == 'ready' || event['type'] == 'error',
      )
      .timeout(const Duration(seconds: 12));
  unawaited(mobile.start());
  try {
    final initial = await ready;
    if (initial['type'] != 'ready')
      throw StateError(initial['message'] as String);
    final reading = mobile.events
        .firstWhere((event) => event['type'] == 'rotatorPosition')
        .timeout(const Duration(seconds: 8));
    mobile.send({'command': 'monitorRotator', 'requestId': 77});
    final event = await reading;
    if (event['requestId'] != 77 ||
        event['azimuthDeg'] != 12 ||
        event['elevationDeg'] != 34) {
      throw StateError('The mobile bridge did not relay rotator readback.');
    }
    final audio = pair.openClient();
    try {
      final request = await pair.request(
        audio,
        'GET',
        '/station/audio',
        session: mobile.session,
      );
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      if (response.statusCode != 200)
        throw StateError(await stationResponseError(response));
      var bytes = 0;
      var nonzero = 0;
      await for (final chunk in response.timeout(const Duration(seconds: 8))) {
        bytes += chunk.length;
        nonzero += chunk.where((value) => value != 0).length;
        if (bytes >= 48_000) break;
      }
      if (bytes < 48_000 || nonzero == 0)
        throw StateError('No Digirig audio samples.');
      stdout.writeln(
        'The Dart mobile client verified the TLS session, relayed rotator readback, and received live Digirig PCM ($bytes bytes).',
      );
    } finally {
      audio.close(force: true);
    }
  } finally {
    await mobile.close();
  }
}
