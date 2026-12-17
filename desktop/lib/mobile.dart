import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'bridge.dart' show StationMessage;
import 'catalog_sync_panel.dart';
import 'field_catalog.dart';
import 'field_hardware.dart';
import 'local_station_connection.dart';
import 'main.dart' show StationApp, stationAppName, stationBackgroundChannel;
import 'hold_to_talk.dart';
import 'mobile_connection.dart';
import 'ptt_button.dart';
import 'software_updates.dart';
import 'station_theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MobileStation(checkReleaseAtStartup: fetchLatestStationRelease));
}

class MobileStation extends StatefulWidget {
  const MobileStation({super.key, this.checkReleaseAtStartup});

  final Future<StationRelease> Function()? checkReleaseAtStartup;

  @override
  State<MobileStation> createState() => _MobileStationState();
}

class _MobileStationState extends State<MobileStation> {
  static const _store = MethodChannel('satellite_station/pairing');
  final _pairingCode = TextEditingController();
  final _catalog = FieldCatalog();
  final _pairingNavigator = GlobalKey<NavigatorState>();
  final _fieldNavigator = GlobalKey<NavigatorState>();
  final _remoteNavigator = GlobalKey<NavigatorState>();
  late final _package = PackageInfo.fromPlatform();
  late final AppLifecycleListener _catalogLifecycle;
  MobileStationConnection? _station;
  LocalStationConnection? _local;
  StreamSubscription<bool>? _pairingEvents;
  StationPairing? _savedPairing;
  String? _error;

  @override
  void initState() {
    super.initState();
    stationBackgroundChannel.setMethodCallHandler((call) async {
      if (call.method != 'stop' || !mounted) return;
      if (_station != null) _disconnect();
      if (_local != null) await _closeLocal();
    });
    _catalogLifecycle = AppLifecycleListener(
      onResume: () => unawaited(_catalog.sync()),
    );
    unawaited(_readPairing());
  }

  Future<void> _readPairing() async {
    try {
      final code = await _store.invokeMethod<String>('read');
      if (mounted && code != null && _savedPairing == null) {
        final pairing = StationPairing.parse(code);
        setState(() => _savedPairing = pairing);
        _catalog.configure(
          station: pairing.fingerprint,
          exchange: pairing.exchangeCatalog,
        );
      }
    } on Exception {
      // Pairing by QR or text still works if local storage is unavailable.
    }
  }

  Future<void> _remember(MobileStationConnection station) async {
    final code = station.pairing.encode();
    if (_savedPairing?.encode() == code) {
      unawaited(_catalog.sync());
      return;
    }
    try {
      await _store.invokeMethod<void>('save', code);
      if (mounted && _station == station) {
        setState(() => _savedPairing = station.pairing);
        _catalog.configure(
          station: station.pairing.fingerprint,
          exchange: station.pairing.exchangeCatalog,
        );
      }
    } on Exception {
      // The authenticated session can still be used.
    }
  }

  Future<void> _forget() async {
    try {
      await _store.invokeMethod<void>('clear');
      if (mounted) {
        setState(() => _savedPairing = null);
        _catalog.configure();
      }
    } on Exception {
      if (mounted)
        setState(() => _error = 'Could not remove the saved pairing.');
    }
  }

  void _connect() {
    try {
      _openStation(StationPairing.parse(_pairingCode.text));
    } on FormatException catch (error) {
      setState(() => _error = error.message);
    }
  }

  Future<void> _scanPairingCode(BuildContext context) async {
    final pairing = await Navigator.of(context).push<StationPairing>(
      MaterialPageRoute(builder: (_) => const _PairingScanner()),
    );
    if (mounted && pairing != null) _openStation(pairing);
  }

  void _openStation(StationPairing pairing) {
    _pairingCode.clear();
    unawaited(_pairingEvents?.cancel());
    if (_station case final previous?) unawaited(previous.close());
    final station = MobileStationConnection(pairing);
    _pairingEvents = station.attached.stream.listen((connected) {
      if (connected && _station == station) unawaited(_remember(station));
    });
    setState(() {
      _station = station;
      _error = null;
    });
  }

  void _disconnect() {
    final station = _station;
    unawaited(_pairingEvents?.cancel());
    setState(() => _station = null);
    if (station != null) unawaited(station.close());
  }

  void _openLocal() {
    setState(
      () => _local = LocalStationConnection(
        hardware: FieldHardware(),
        catalog: _catalog,
        fetchSatelliteStatus: true,
      ),
    );
    unawaited(_catalog.sync());
  }

  void _switchToLocal() {
    _disconnect();
    _openLocal();
  }

  Future<void> _closeLocal() async {
    final local = _local;
    if (local == null) return;
    try {
      await local.close();
    } finally {
      if (mounted) setState(() => _local = null);
    }
  }

  @override
  void dispose() {
    stationBackgroundChannel.setMethodCallHandler(null);
    _catalogLifecycle.dispose();
    _pairingCode.dispose();
    unawaited(_pairingEvents?.cancel());
    if (_station case final station?) unawaited(station.close());
    if (_local case final local?) unawaited(local.close());
    _catalog.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = _buildApp();
    final checkRelease = widget.checkReleaseAtStartup;
    if (checkRelease == null) return app;
    return StartupUpdateCheck(
      navigator: () =>
          (_local != null
                  ? _fieldNavigator
                  : _station != null
                  ? _remoteNavigator
                  : _pairingNavigator)
              .currentState,
      installed: _package,
      checkRelease: checkRelease,
      child: app,
    );
  }

  Widget _buildApp() {
    if (_local case final local?) {
      return StationApp(
        key: ObjectKey(local),
        navigatorKey: _fieldNavigator,
        androidBackground: true,
        connection: local,
        remoteActions: _FieldActions(
          hardware: local.hardware,
          changeMode: _closeLocal,
        ),
      );
    }
    if (_station case final station?) {
      return StationApp(
        key: ObjectKey(station),
        navigatorKey: _remoteNavigator,
        androidBackground: true,
        connection: station,
        remoteActions: _ReceiveControls(
          station: station,
          disconnect: _disconnect,
          useDevice: _switchToLocal,
        ),
      );
    }
    return MaterialApp(
      navigatorKey: _pairingNavigator,
      title: stationAppName,
      debugShowCheckedModeBanner: false,
      theme: stationTheme(),
      highContrastTheme: stationTheme(highContrast: true),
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
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Icon(Icons.satellite_alt_outlined, size: 38),
                        FutureBuilder<PackageInfo>(
                          future: _package,
                          builder: (context, snapshot) =>
                              StationUpdatesButton(installed: snapshot.data),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Builder(
                      builder: (context) => Semantics(
                        header: true,
                        child: Text(
                          stationAppName,
                          style: Theme.of(context).textTheme.headlineMedium,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      onPressed: Platform.isAndroid ? _openLocal : null,
                      icon: const Icon(Icons.satellite_alt),
                      label: const Text('Use this device'),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Predict passes on this phone and connect field hardware directly.',
                    ),
                    const SizedBox(height: 16),
                    const Divider(),
                    const SizedBox(height: 8),
                    const Text('Connect to a station'),
                    const SizedBox(height: 4),
                    const Text(
                      'Join the station’s Wi-Fi and open Phone pairing on the station computer.',
                    ),
                    const SizedBox(height: 16),
                    if (_savedPairing case final saved?) ...[
                      Text('Saved station · ${saved.host}:${saved.port}'),
                      CatalogSyncPanel(catalog: _catalog),
                      const SizedBox(height: 6),
                      FilledButton(
                        onPressed: () => _openStation(saved),
                        child: const Text('Reconnect'),
                      ),
                      TextButton(
                        onPressed: _forget,
                        child: const Text('Forget saved station'),
                      ),
                      const SizedBox(height: 10),
                    ],
                    Builder(
                      builder: (context) => OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 48),
                        ),
                        onPressed: () => _scanPairingCode(context),
                        icon: const Icon(Icons.qr_code_scanner),
                        label: const Text('Scan QR code'),
                      ),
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
                      child: Text(
                        _savedPairing == null
                            ? 'Connect'
                            : 'Connect with new code',
                      ),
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

class _FieldActions extends StatelessWidget {
  const _FieldActions({required this.hardware, required this.changeMode});

  final FieldHardware hardware;
  final Future<void> Function() changeMode;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: hardware,
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 10,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Tooltip(
              message: hardware.listening
                  ? 'Mute audio from the connected radio.'
                  : 'Play receive audio from the radio connected to this device.',
              child: FilledButton.icon(
                onPressed: hardware.voiceHeld ? null : hardware.listen,
                icon: Icon(
                  hardware.listening
                      ? Icons.volume_off_outlined
                      : Icons.headphones_outlined,
                ),
                label: Text(
                  hardware.listening ? 'Mute receive audio' : 'Listen',
                ),
              ),
            ),
            PttButton(
              enabled: hardware.voiceReady || hardware.voiceHeld,
              transmitting: hardware.voiceSending,
              disabledReason:
                  'Enable Phone PTT and Split CAT for an active voice pass.',
              onHold: () => unawaited(hardware.startVoice()),
              onRelease: () => unawaited(hardware.stopVoice()),
            ),
            TextButton(onPressed: changeMode, child: const Text('Switch mode')),
            const Text('On this device'),
          ],
        ),
        if (hardware.radioError case final error?)
          Text(
            error,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        if (hardware.voiceError case final error?)
          Semantics(
            liveRegion: true,
            child: Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
      ],
    ),
  );
}

class _PairingScanner extends StatefulWidget {
  const _PairingScanner();

  @override
  State<_PairingScanner> createState() => _PairingScannerState();
}

class _PairingScannerState extends State<_PairingScanner> {
  bool _accepted = false;
  bool _invalidCode = false;

  void _onDetect(BarcodeCapture capture) {
    if (_accepted || !mounted || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    for (final barcode in capture.barcodes) {
      final code = barcode.rawValue;
      if (barcode.format != BarcodeFormat.qrCode || code == null) continue;
      try {
        final pairing = StationPairing.parse(code);
        _accepted = true;
        Navigator.of(context).pop(pairing);
        return;
      } on FormatException {
        if (!_invalidCode) setState(() => _invalidCode = true);
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Scan station QR code')),
    body: SafeArea(
      child: Column(
        children: [
          Expanded(
            child: MobileScanner(
              onDetect: _onDetect,
              errorBuilder: (context, error) => const Center(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    'Camera unavailable. Go back to paste the pairing code.',
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Semantics(
              liveRegion: true,
              child: Text(
                _invalidCode
                    ? 'Use the QR code from your Satellite Station station gateway.'
                    : 'Point the camera at the station pairing QR code.',
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _ReceiveControls extends StatefulWidget {
  const _ReceiveControls({
    required this.station,
    required this.disconnect,
    required this.useDevice,
  });

  final MobileStationConnection station;
  final VoidCallback disconnect;
  final VoidCallback useDevice;

  @override
  State<_ReceiveControls> createState() => _ReceiveControlsState();
}

class _ReceiveControlsState extends State<_ReceiveControls> {
  static const _audio = MethodChannel('satellite_station/receive_audio');
  late final StreamSubscription<bool> _connection;
  late final StreamSubscription<StationMessage> _stationEvents;
  late final AppLifecycleListener _lifecycle;
  HttpClient? _client;
  bool _playing = false;
  bool _backgroundAudio = false;
  bool _backgroundAudioRequested = false;
  bool _foreground = true;
  bool _voiceInUse = false;
  bool _voiceReady = false;
  String? _error;
  StationMessage? _control;
  bool _requestingControl = false;
  String? _controlError;

  @override
  void initState() {
    super.initState();
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    widget.station.setForeground(_foreground);
    if (_foreground && widget.station.connected) {
      unawaited(_keepScreenOn(true));
    }
    _connection = widget.station.attached.stream.listen((connected) {
      if (!mounted) return;
      unawaited(_keepScreenOn(connected && _foreground));
      if (!connected) {
        _stop();
        _control = null;
        _controlError = null;
        _voiceReady = false;
        _error = null;
      }
      setState(() {});
    });
    _stationEvents = widget.station.events.listen((event) {
      if (event['type'] == 'stationControl' && mounted) {
        setState(() => _control = event);
      } else if (event['type'] == 'remoteConnectionLost' && mounted) {
        setState(() {});
      } else if (mounted && event['type'] == 'sample') {
        final ready = event['remoteVoiceReady'] == true;
        if (_voiceReady != ready) setState(() => _voiceReady = ready);
      } else if (mounted &&
          (event['type'] == 'done' ||
              event['type'] == 'phase' && event['phase'] != 'tracking')) {
        if (_voiceReady) setState(() => _voiceReady = false);
      }
    });
    _lifecycle = AppLifecycleListener(
      onResume: () {
        _foreground = true;
        widget.station.setForeground(true);
        unawaited(_keepScreenOn(widget.station.connected));
      },
      onPause: () {
        _foreground = false;
        widget.station.setForeground(false);
        unawaited(_keepScreenOn(false));
        if (!_backgroundAudio && !_voiceInUse) _stop();
      },
    );
  }

  Future<void> _keepScreenOn(bool enabled) async {
    try {
      await _audio.invokeMethod<void>('keepScreenOn', enabled);
    } on Exception {
      // The station connection can still run without screen-awake support.
    }
  }

  Future<void> _takeControl() async {
    final status = _control;
    final session = widget.station.session;
    if (_requestingControl || session == null || status == null) {
      return;
    }
    final waiting = status['waiting'] == true;
    final pass = status['pass'] as StationMessage?;
    final passId = pass?['id'] as int?;
    String? action = waiting ? 'cancel' : 'take';
    if (!waiting && passId != null) {
      final name = pass?['name'] as String? ?? 'the current satellite';
      final los = DateTime.tryParse(
        pass?['endsAt'] as String? ?? '',
      )?.toLocal();
      action = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Desktop pass in progress'),
          content: Text(
            'The desktop is tracking $name.'
            '${los == null ? '' : ' LOS is expected at '
                      '${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(los))}.'}'
            ' Wait for the pass to finish or stop it now and take control.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, 'wait'),
              child: const Text('Wait until LOS'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, 'stop'),
              child: const Text('Stop pass and take control'),
            ),
          ],
        ),
      );
    }
    if (!mounted || action == null || widget.station.session != session) return;
    setState(() {
      _requestingControl = true;
      _controlError = null;
    });
    try {
      await widget.station.requestControl(action, passId: passId);
    } on HttpException catch (error) {
      if (mounted && widget.station.session == session)
        setState(() => _controlError = error.message);
    } on Exception catch (error) {
      if (mounted && widget.station.session == session)
        setState(() => _controlError = error.toString());
    } finally {
      if (mounted) setState(() => _requestingControl = false);
    }
  }

  Future<void> _setBackgroundAudio(bool active) async {
    _backgroundAudioRequested = active;
    if (!active) _backgroundAudio = false;
    try {
      await stationBackgroundChannel.invokeMethod<void>('receiveAudio', active);
      if (mounted && active && _backgroundAudioRequested)
        _backgroundAudio = true;
    } on Exception {
      // Receive audio remains available while the app is visible.
    }
  }

  void _stop({bool forPtt = false}) {
    final client = _client;
    _client = null;
    client?.close(force: true);
    _playing = false;
    if (!forPtt) unawaited(_setBackgroundAudio(false));
    unawaited(_audio.invokeMethod<void>('stop'));
    if (mounted) setState(() {});
  }

  Future<void> _listen() async {
    final session = widget.station.session;
    if (session == null || _client != null || _voiceInUse) return;
    final pairing = widget.station.pairing;
    final client = pairing.openClient();
    setState(() {
      _client = client;
      _error = null;
    });
    try {
      if (!_backgroundAudio) await _setBackgroundAudio(true);
      if (_client != client) return;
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
    unawaited(_stationEvents.cancel());
    unawaited(_keepScreenOn(false));
    _client?.close(force: true);
    _client = null;
    unawaited(_setBackgroundAudio(false));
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
          if (widget.station.connectionLost)
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
              onPressed: widget.station.reconnect,
              child: const Text('Reconnect'),
            ),
          if (widget.station.connectionLost)
            TextButton(
              onPressed: widget.useDevice,
              child: const Text('Use this device'),
            ),
          if (_control case final status? when status['allowed'] != true)
            Tooltip(
              message: status['waiting'] == true
                  ? 'Cancel the pending station takeover.'
                  : 'Request control of the radio and rotator. An active desktop pass gives you takeover options.',
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                onPressed: widget.station.connected && !_requestingControl
                    ? _takeControl
                    : null,
                child: Text(
                  status['waiting'] == true
                      ? 'Cancel takeover'
                      : 'Take control',
                ),
              ),
            ),
          Tooltip(
            message: _client == null
                ? 'Play receive audio streamed from the remote station.'
                : 'Stop the remote receive audio stream.',
            child: FilledButton.tonalIcon(
              style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
              onPressed: !widget.station.connected || _voiceInUse
                  ? null
                  : _client == null
                  ? _listen
                  : _stop,
              icon: Icon(
                _playing ? Icons.volume_up_outlined : Icons.headphones_outlined,
              ),
              label: Text(
                _playing
                    ? 'Mute audio'
                    : _client == null
                    ? 'Listen'
                    : 'Cancel audio',
              ),
            ),
          ),
          HoldToTalk(
            station: widget.station,
            enabled:
                widget.station.connected &&
                _control?['allowed'] == true &&
                _control?['voiceTransmit'] == true &&
                _voiceReady,
            disabledReason: _control?['voiceTransmit'] != true
                ? 'Enable transmit audio at the station gateway.'
                : _control?['allowed'] != true
                ? 'Take station control to transmit.'
                : 'Start a voice pass with Split CAT to transmit.',
            pauseListening: () {
              final resume = _client != null;
              _stop(forPtt: resume);
              setState(() => _voiceInUse = true);
              return resume;
            },
            resumeListening: (resume) {
              if (!mounted) return;
              setState(() => _voiceInUse = false);
              if (resume && (_foreground || _backgroundAudio)) {
                unawaited(_listen());
              } else {
                unawaited(_setBackgroundAudio(false));
              }
            },
          ),
          IconButton(
            tooltip: 'Disconnect from station',
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            onPressed: widget.disconnect,
            icon: const Icon(Icons.link_off),
          ),
        ],
      ),
      if (_control?['waiting'] == true)
        const Text('Control will transfer after the desktop pass stops.'),
      if ((_controlError ?? _control?['message'] as String?)
          case final message?)
        Text(
          message,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      if (_error case final message?)
        Text(
          message,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
    ],
  );
}
