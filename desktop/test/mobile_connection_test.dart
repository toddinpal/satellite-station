import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:satellite_station/mobile.dart';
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
  test('pairing accepts a LAN code and preserves base64url characters', () {
    final pairing = StationPairing.parse(' ${pairingCode()} ');
    expect(pairing.host, '192.168.1.42');
    expect(pairing.port, 4545);
    expect(pairing.encode(), pairingCode());
    expect(pairing.token, 'aBCd_0123-xyz-QRstUvWxYz_0123456789AbCdEfgH');
    expect(
      StationPairing.parse(pairingCode(host: '172.22.0.8')).host,
      '172.22.0.8',
    );
  });

  testWidgets('saved pairing offers reconnect and can be forgotten', (
    tester,
  ) async {
    const channel = MethodChannel('satellite_station/pairing');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var saved = pairingCode();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'read') return saved;
      if (call.method == 'clear') saved = '';
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(const MobileStation());
    await tester.pumpAndSettle();
    expect(find.text('Reconnect'), findsOneWidget);
    expect(find.text('Connect with new code'), findsOneWidget);
    await tester.tap(find.text('Forget saved station'));
    await tester.pumpAndSettle();
    expect(find.text('Reconnect'), findsNothing);
    expect(saved, isEmpty);
  });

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

  testWidgets('pairing scanner rejects unrelated codes and accepts a station', (
    tester,
  ) async {
    await tester.pumpWidget(const MobileStation());
    await tester.tap(find.text('Scan QR code'));
    await tester.pumpAndSettle();
    expect(find.text('Scan station QR code'), findsOneWidget);

    final scanner = tester.widget<MobileScanner>(find.byType(MobileScanner));
    scanner.onDetect!(
      const BarcodeCapture(
        barcodes: [
          Barcode(format: BarcodeFormat.qrCode, rawValue: 'unrelated QR'),
        ],
      ),
    );
    await tester.pump();
    expect(
      find.text('Use the QR code from your Satellite Station station gateway.'),
      findsOneWidget,
    );

    scanner.onDetect!(
      BarcodeCapture(
        barcodes: [
          Barcode(format: BarcodeFormat.qrCode, rawValue: pairingCode()),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Disconnect from station'), findsOneWidget);
    expect(find.text('Scan station QR code'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
