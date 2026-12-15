import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:package_info_plus/package_info_plus.dart';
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

class _LoopbackHttp extends HttpOverrides {}

class _LoopbackPairing extends StationPairing {
  _LoopbackPairing(int port) : super('127.0.0.1', port, '', '');

  @override
  HttpClient openClient() => _LoopbackHttp().createHttpClient(null);

  @override
  Future<HttpClientRequest> request(
    HttpClient client,
    String method,
    String path, {
    String? session,
  }) async {
    final request = await client.openUrl(
      method,
      Uri(scheme: 'http', host: host, port: port, path: path),
    );
    if (session != null) request.headers.set('X-Station-Session', session);
    return request;
  }
}

void main() {
  test(
    'a missing heartbeat response keeps the stream, then a stream loss reconnects',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final connection = MobileStationConnection(_LoopbackPairing(server.port));
      addTearDown(() async {
        await connection.close();
        await server.close(force: true);
      });
      final reconnected = connection.events.firstWhere(
        (event) => event['type'] == 'ready' && event['attempt'] == 2,
      );
      final changes = <bool>[];
      final attachments = connection.attached.stream.listen(changes.add);
      final losses = <bool>[];
      final events = connection.events.listen((event) {
        if (event['type'] == 'remoteConnectionLost') {
          losses.add(event['retrying'] == true);
        }
      });
      addTearDown(attachments.cancel);
      addTearDown(events.cancel);
      HttpResponse? firstStream;
      var attempts = 0;
      final commands = <Object?>[];
      server.listen((request) async {
        final response = request.response;
        if (request.uri.path == '/station/events') {
          ++attempts;
          response.bufferOutput = false;
          response.headers.set('x-station-session', 'session-$attempts');
          response.headers.contentType = ContentType.json;
          response.writeln(
            jsonEncode({'type': 'stationControl', 'allowed': false}),
          );
          response.writeln(jsonEncode({'type': 'ready', 'attempt': attempts}));
          if (attempts == 1) firstStream = response;
          await response.flush();
          return;
        }
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        commands.add(body['command']);
        if (commands.length == 1) {
          final socket = await response.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        response.statusCode = HttpStatus.noContent;
        await response.close();
        await firstStream?.close();
      });
      unawaited(connection.start());
      await reconnected.timeout(
        const Duration(seconds: 18),
        onTimeout: () => fail(
          'No second ready event. Attempts: $attempts. '
          'Attachments: $changes. Losses: $losses. Commands: $commands.',
        ),
      );
      expect(changes, [true, false, true]);
      expect(losses, [true]);
      expect(connection.session, 'session-2');
      final staleVoiceClient = connection.pairing.openClient();
      addTearDown(() => staleVoiceClient.close(force: true));
      await expectLater(
        connection.voiceFrame(staleVoiceClient, 'session-1', 1, [0, 0]),
        throwsA(isA<HttpException>()),
      );
      expect(commands, ['heartbeat', 'heartbeat']);
    },
    timeout: const Timeout(Duration(seconds: 22)),
  );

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
    final forget = find.text('Forget saved station');
    await tester.ensureVisible(forget);
    await tester.tap(forget);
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

  testWidgets(
    'installed version and update controls are available before pairing',
    (tester) async {
      PackageInfo.setMockInitialValues(
        appName: 'Satellite Station',
        packageName: 'net.satellitestation.satellite_station',
        version: '0.3.18',
        buildNumber: '28',
        buildSignature: '',
      );
      await tester.pumpWidget(const MobileStation());
      await tester.pumpAndSettle();
      await tester.tap(find.text('Updates · 0.3.18'));
      await tester.pumpAndSettle();
      expect(find.text('Installed version · 0.3.18'), findsOneWidget);
      expect(find.text('Check for updates'), findsOneWidget);
      expect(find.text('Download latest version'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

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
