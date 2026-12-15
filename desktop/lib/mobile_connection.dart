import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'bridge.dart';

class StationPairing {
  const StationPairing(this.host, this.port, this.token, this.fingerprint);

  factory StationPairing.parse(String text) {
    final code = text.trim();
    try {
      if (!code.startsWith('ss1.') || code.length > 1000) {
        throw const FormatException();
      }
      final encoded = base64Url.normalize(code.substring(4));
      final data = jsonDecode(utf8.decode(base64Url.decode(encoded)));
      if (data case {
        'host': final String host,
        'port': final int port,
        'token': final String token,
        'fingerprint': final String fingerprint,
      } when port >= 1024 && port <= 65535) {
        final address = InternetAddress.tryParse(host);
        if (address != null &&
            address.type == InternetAddressType.IPv4 &&
            _isPrivate(address) &&
            RegExp(r'^[a-f0-9]{64}$').hasMatch(fingerprint) &&
            RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) {
          return StationPairing(host, port, token, fingerprint);
        }
      }
    } on FormatException {
      // Give a single actionable error for malformed pairing text.
    }
    throw const FormatException(
      'Paste the pairing code from the station laptop.',
    );
  }

  final String host;
  final int port;
  final String token;
  final String fingerprint;

  String encode() {
    final data = utf8.encode(
      jsonEncode({
        'host': host,
        'port': port,
        'token': token,
        'fingerprint': fingerprint,
      }),
    );
    return 'ss1.${base64Url.encode(data).replaceAll('=', '')}';
  }

  static bool _isPrivate(InternetAddress address) {
    final octets = address.rawAddress;
    return address.address == '127.0.0.1' ||
        octets[0] == 10 ||
        (octets[0] == 192 && octets[1] == 168) ||
        (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31);
  }

  HttpClient openClient() {
    return HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..connectionTimeout = const Duration(seconds: 5)
      ..findProxy = ((_) => 'DIRECT')
      ..badCertificateCallback = (certificate, host, port) =>
          host == this.host &&
          port == this.port &&
          sha256.convert(certificate.der).toString() == fingerprint;
  }

  Future<HttpClientRequest> request(
    HttpClient client,
    String method,
    String path, {
    String? session,
  }) async {
    final request = await client.openUrl(
      method,
      Uri(scheme: 'https', host: host, port: port, path: path),
    );
    request.followRedirects = false;
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    if (session != null) request.headers.set('X-Station-Session', session);
    return request;
  }

  Future<StationMessage> exchangeCatalog(List<StationMessage> changes) async {
    final client = openClient();
    const deadline = Duration(seconds: 10);
    try {
      final call = await request(
        client,
        'POST',
        '/station/catalog',
      ).timeout(deadline);
      call.headers.contentType = ContentType.json;
      call.write(jsonEncode({'changes': changes}));
      final reply = await call.close().timeout(deadline);
      if (reply.statusCode == HttpStatus.notFound ||
          reply.statusCode == HttpStatus.conflict) {
        throw const HttpException(
          'Update the station gateway to use catalog sync.',
        );
      }
      if (reply.statusCode != HttpStatus.ok) {
        throw HttpException(await stationResponseError(reply));
      }
      final body = await reply.transform(utf8.decoder).join().timeout(deadline);
      return jsonDecode(body) as StationMessage;
    } finally {
      client.close(force: true);
    }
  }
}

Future<String> stationResponseError(HttpClientResponse response) async {
  try {
    final result = await response
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 5));
    if (jsonDecode(result) case {'message': final String message}) {
      return message;
    }
  } on Exception {
    // Fall back to the HTTP status when the body is unavailable.
  }
  return 'Station request failed (HTTP ${response.statusCode}).';
}

class MobileStationConnection implements StationConnection {
  MobileStationConnection(this.pairing) : _client = pairing.openClient();

  final StationPairing pairing;
  final HttpClient _client;
  final _events = StreamController<StationMessage>.broadcast();
  final attached = StreamController<bool>.broadcast();
  bool _started = false;
  bool _closed = false;
  bool _reportedLoss = false;
  int _voiceSequence = 0;
  String? _session;
  Timer? _heartbeat;

  @override
  Stream<StationMessage> get events => _events.stream;
  bool get connected => _session != null;
  bool get connectionLost => _reportedLoss;
  String? get session => _session;
  int nextVoicePress() => ++_voiceSequence;

  Future<void> voiceFrame(HttpClient client, int id, List<int>? pcm) async {
    final session = _session;
    if (session == null || _closed)
      throw const HttpException('Reconnect to the station first.');
    final request = await pairing.request(
      client,
      pcm == null ? 'DELETE' : 'POST',
      '/station/voice',
      session: session,
    );
    request.headers.set('X-Station-Voice-Id', id);
    if (pcm != null) {
      request.headers.contentType = ContentType.binary;
      request.contentLength = pcm.length;
      request.add(pcm);
    }
    final response = await request.close().timeout(
      pcm == null ? const Duration(seconds: 8) : const Duration(seconds: 12),
    );
    if (response.statusCode != HttpStatus.noContent) {
      throw HttpException(await stationResponseError(response));
    }
    await response.drain<void>();
  }

  @override
  Future<void> start() async {
    if (_started || _closed) return;
    _started = true;
    try {
      final request = await pairing.request(_client, 'GET', '/station/events');
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      if (_closed) return;
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(await stationResponseError(response));
      }
      final session = response.headers.value('x-station-session');
      if (session == null)
        throw const HttpException('Missing station session.');
      _session = session;
      attached.add(true);
      _heartbeat = Timer.periodic(
        const Duration(seconds: 4),
        (_) => unawaited(_send({'command': 'heartbeat'})),
      );
      await for (final line
          in response
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 12))) {
        if (_closed) break;
        final event = jsonDecode(line) as StationMessage;
        if (event['type'] != 'heartbeat') _events.add(event);
      }
      if (!_closed) _lost('The station connection ended.');
    } on Exception catch (error) {
      if (!_closed) _lost(error.toString());
    }
  }

  @override
  void send(StationMessage message) => unawaited(_send(message));

  Future<void> requestControl(String action, {int? passId}) async {
    final session = _session;
    if (session == null || _closed) {
      throw const HttpException('Reconnect to the station first.');
    }
    final request = await pairing.request(
      _client,
      'POST',
      '/station/control',
      session: session,
    );
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({'action': action, 'passId': ?passId}));
    final response = await request.close().timeout(const Duration(seconds: 7));
    if (response.statusCode != HttpStatus.noContent) {
      throw HttpException(await stationResponseError(response));
    }
    await response.drain<void>();
  }

  Future<void> _send(StationMessage message) async {
    final session = _session;
    if (session == null || _closed) return;
    final command = message['command'];
    final packet = {...message};
    if (command == 'live') {
      packet['rig'] = message['rig'] is String;
      packet['rotator'] = message['rotator'] is String;
    }
    try {
      final request = await pairing.request(
        _client,
        'POST',
        '/station/command',
        session: session,
      );
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(packet));
      final response = await request.close().timeout(
        const Duration(seconds: 7),
      );
      if (response.statusCode != HttpStatus.noContent) {
        throw HttpException(await stationResponseError(response));
      }
      await response.drain<void>();
    } on Exception catch (error) {
      if (_closed || _session != session) return;
      if (command == 'heartbeat' || command == 'stop') {
        _lost(error.toString());
      } else {
        _events.add({
          'type': 'error',
          'operation': command,
          'message': error.toString(),
          if (message.containsKey('group')) 'group': message['group'],
          if (message.containsKey('requestId'))
            'requestId': message['requestId'],
        });
        if (command == 'live' || command == 'replay') {
          _events.add({'type': 'done', 'stopped': true});
        }
      }
    }
  }

  void _lost(String message) {
    if (_closed || _reportedLoss) return;
    _reportedLoss = true;
    _client.close(force: true);
    _heartbeat?.cancel();
    _session = null;
    attached.add(false);
    _events.add({'type': 'error', 'operation': 'startup', 'message': message});
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
    _heartbeat?.cancel();
    _session = null;
    await Future.wait([_events.close(), attached.close()]);
  }
}
