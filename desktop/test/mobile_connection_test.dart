import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:satellite_station/mobile_connection.dart';

String pairingCode({String host = '192.168.1.42', String? token}) {
  final body = jsonEncode({
    'host': host,
    'port': 4545,
    'token': token ?? 'aBCd_0123-xyz-QRstUvWxYz_0123456789AbCdEfgH',
    'fingerprint': '0123456789abcdef' * 4,
  });
  return 'ss1.${base64Url.encode(utf8.encode(body)).replaceAll('=', '')}';
}

void main() {
  test(
    'pairing accepts a LAN code and preserves base64url characters',
    () {
      final pairing = StationPairing.parse(' ${pairingCode()} ');
      expect(pairing.host, '192.168.1.42');
      expect(pairing.port, 4545);
      expect(pairing.token, 'aBCd_0123-xyz-QRstUvWxYz_0123456789AbCdEfgH');
      expect(
        StationPairing.parse(pairingCode(host: '172.22.0.8')).host,
        '172.22.0.8',
      );
    },
  );

  test('pairing rejects invalid tokens and public hosts', () {
    expect(
      () => StationPairing.parse(pairingCode(token: 'short')),
      throwsFormatException,
    );
    expect(
      () => StationPairing.parse(pairingCode(host: '8.8.8.8')),
      throwsFormatException,
    );
  });
}
