import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'main.dart' show StationApp;
import 'mobile_connection.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MobileStation());
}

class MobileStation extends StatefulWidget {
  const MobileStation({super.key});

  @override
  State<MobileStation> createState() => _MobileStationState();
}

class _MobileStationState extends State<MobileStation> {
  final _pairingCode = TextEditingController();
  MobileStationConnection? _station;
  String? _error;

  void _connect() {
    try {
      final pairing = StationPairing.parse(_pairingCode.text);
      _pairingCode.clear();
      setState(() {
        _station = MobileStationConnection(pairing);
        _error = null;
      });
    } on FormatException catch (error) {
      setState(() => _error = error.message);
    }
  }

  void _disconnect() {
    final station = _station;
    setState(() => _station = null);
    if (station != null) unawaited(station.close());
  }

  @override
  void dispose() {
    _pairingCode.dispose();
    if (_station case final station?) unawaited(station.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_station case final station?) {
      return StationApp(
        key: ObjectKey(station),
        connection: station,
        remoteActions: _ReceiveControls(
          station: station,
          disconnect: _disconnect,
        ),
      );
    }
    return MaterialApp(
      title: 'Satellite Station',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF82E9D8),
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xFF101820),
      ),
      home: Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Align(
                      alignment: Alignment.centerLeft,
                      child: Icon(Icons.satellite_alt_outlined, size: 38),
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      'Satellite Station',
                      style: TextStyle(
                        fontSize: 30,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      'Join the same Wi-Fi network as the station laptop. '
                      'Paste the pairing code shown by the station gateway.',
                    ),
                    const SizedBox(height: 20),
                    TextField(
                      controller: _pairingCode,
                      enableSuggestions: false,
                      autocorrect: false,
                      obscureText: true,
                      decoration: InputDecoration(
                        labelText: 'Station pairing code',
                        border: const OutlineInputBorder(),
                        errorText: _error,
                        suffixIcon: IconButton(
                          tooltip: 'Paste pairing code',
                          icon: const Icon(Icons.content_paste),
                          onPressed: () async {
                            final data = await Clipboard.getData(
                              Clipboard.kTextPlain,
                            );
                            if (mounted && data?.text != null) {
                              _pairingCode.text = data!.text!;
                            }
                          },
                        ),
                      ),
                      onSubmitted: (_) => _connect(),
                    ),
                    const SizedBox(height: 18),
                    FilledButton(
                      onPressed: _connect,
                      child: const Text('Connect'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ReceiveControls extends StatefulWidget {
  const _ReceiveControls({required this.station, required this.disconnect});

  final MobileStationConnection station;
  final VoidCallback disconnect;

  @override
  State<_ReceiveControls> createState() => _ReceiveControlsState();
}

class _ReceiveControlsState extends State<_ReceiveControls> {
  static const _audio = MethodChannel('satellite_station/receive_audio');
  late final StreamSubscription<bool> _connection;
  late final AppLifecycleListener _lifecycle;
  HttpClient? _client;
  bool _playing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _connection = widget.station.attached.stream.listen((connected) {
      if (!mounted) return;
      if (!connected) _stop();
      setState(() {});
    });
    _lifecycle = AppLifecycleListener(onPause: _stop);
  }

  void _stop() {
    final client = _client;
    _client = null;
    client?.close(force: true);
    _playing = false;
    unawaited(_audio.invokeMethod<void>('stop'));
    if (mounted) setState(() {});
  }

  Future<void> _listen() async {
    final session = widget.station.session;
    if (session == null || _client != null) return;
    final pairing = widget.station.pairing;
    final client = pairing.openClient();
    setState(() {
      _client = client;
      _error = null;
    });
    try {
      final request = await pairing.request(
        client,
        'GET',
        '/station/audio',
        session: session,
      );
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(await stationResponseError(response));
      }
      if (response.headers.value('x-audio-format') !=
          's16le;rate=24000;channels=1') {
        throw const FormatException('Unsupported station audio format.');
      }
      if (_client != client) return;
      await _audio.invokeMethod<void>('start');
      if (_client != client) return;
      if (mounted) setState(() => _playing = true);
      int? pending;
      await for (final chunk in response.timeout(const Duration(seconds: 8))) {
        if (_client != client) break;
        if (chunk.isEmpty) continue;
        final prefix = pending == null ? 0 : 1;
        final available = chunk.length + prefix;
        final aligned = available - available % 2;
        if (aligned > 0) {
          final frame = Uint8List(aligned);
          if (pending != null) frame[0] = pending;
          frame.setRange(prefix, aligned, chunk);
          await _audio.invokeMethod<void>('write', frame);
        }
        pending = available.isOdd ? chunk.last : null;
      }
      if (_client == client)
        throw const HttpException('The station audio stream ended.');
    } on Exception catch (error) {
      if (mounted && _client == client)
        setState(() => _error = error.toString());
    } finally {
      if (_client == client) _stop();
    }
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    unawaited(_connection.cancel());
    _client?.close(force: true);
    _client = null;
    unawaited(_audio.invokeMethod<void>('stop'));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        children: [
          FilledButton.tonalIcon(
            onPressed: !widget.station.connected
                ? null
                : _client == null
                ? _listen
                : _stop,
            icon: Icon(
              _playing ? Icons.volume_up_outlined : Icons.headphones_outlined,
            ),
            label: Text(
              _playing
                  ? 'Mute receive audio'
                  : _client == null
                  ? 'Listen'
                  : 'Cancel audio',
            ),
          ),
          TextButton(
            onPressed: widget.disconnect,
            child: const Text('Disconnect'),
          ),
        ],
      ),
      if (_error case final message?)
        Text(
          message,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
    ],
  );
}
