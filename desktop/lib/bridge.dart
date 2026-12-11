import 'dart:async';
import 'dart:convert';
import 'dart:io';

typedef StationMessage = Map<String, dynamic>;

abstract interface class StationConnection {
  Stream<StationMessage> get events;
  Future<void> start();
  void send(StationMessage message);
  Future<void> close();
}

class ProcessStationConnection implements StationConnection {
  ProcessStationConnection({this.projectDirectory});

  final String? projectDirectory;
  final _events = StreamController<StationMessage>.broadcast();
  Process? _process;
  Future<void>? _closing;
  bool _started = false;
  bool _inputClosed = false;

  Future<String?> readPairingCode() async {
    final file = File.fromUri(
      _findProject().uri.resolve('.mobile-gateway/pairing.txt'),
    );
    if (!await file.exists()) return null;
    final code = (await file.readAsString()).trim();
    if (!code.startsWith('ss1.') || code.length > 1000) {
      throw const FormatException('The station pairing file is invalid.');
    }
    return code;
  }

  @override
  Stream<StationMessage> get events => _events.stream;

  @override
  Future<void> start() async {
    if (_started) return;
    _started = true;
    try {
      final directory = _findProject();
      final process = await Process.start(_findNode(), [
        'dist/desktop.js',
        'station.json',
        '--start-hamlib',
      ], workingDirectory: directory.path);
      if (_closing != null) {
        await process.stdin.close();
        return;
      }
      _process = process;
      var diagnostics = '';
      process.stderr.transform(utf8.decoder).listen((chunk) {
        diagnostics += chunk;
        if (diagnostics.length > 4096) {
          diagnostics = diagnostics.substring(diagnostics.length - 4096);
        }
      });
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            try {
              final message = jsonDecode(line) as StationMessage;
              if (!_events.isClosed) _events.add(message);
            } catch (_) {
              _error('The tracking engine sent an invalid response.');
            }
          });
      unawaited(
        process.exitCode.then((code) {
          _process = null;
          if (_closing == null) {
            final detail = diagnostics.trim();
            _error(
              detail.isEmpty
                  ? 'Tracking engine exited with code $code.'
                  : 'Tracking engine exited with code $code. $detail',
              operation: 'startup',
            );
          }
        }),
      );
    } catch (error) {
      _error(error.toString(), operation: 'startup');
    }
  }

  @override
  void send(StationMessage message) {
    final process = _process;
    if (process == null || _closing != null) {
      _error('Tracking engine is unavailable.', operation: 'startup');
      return;
    }
    try {
      process.stdin.writeln(jsonEncode(message));
    } catch (error) {
      _error(error.toString(), operation: 'startup');
    }
  }

  @override
  Future<void> close() {
    if (_process == null) {
      _closing ??= Future<void>.value();
      return Future<void>.value();
    }
    return _closing ??= _close().whenComplete(() => _closing = null);
  }

  Future<void> _close() async {
    final process = _process;
    if (process != null) {
      try {
        if (!_inputClosed) {
          _inputClosed = true;
          await process.stdin.close();
        }
        await process.exitCode.timeout(const Duration(seconds: 12));
      } on TimeoutException {
        _error('The tracking engine has yet to finish stopping.');
        rethrow;
      } on IOException {
        // The child already closed its input.
      }
    }
  }

  void _error(String text, {String operation = 'engine'}) {
    if (!_events.isClosed) {
      _events.add({'type': 'error', 'operation': operation, 'message': text});
    }
  }

  Directory _findProject() {
    if (projectDirectory case final String path) {
      return Directory(path).absolute;
    }
    for (final start in [
      Directory.current.absolute,
      File(Platform.resolvedExecutable).parent,
    ]) {
      var directory = start;
      while (true) {
        if (File.fromUri(
              directory.uri.resolve('dist/desktop.js'),
            ).existsSync() &&
            File.fromUri(directory.uri.resolve('station.json')).existsSync()) {
          return directory;
        }
        final parent = directory.parent;
        if (parent.path == directory.path) break;
        directory = parent;
      }
    }
    throw StateError('The tracking engine and station.json were not found.');
  }

  String _findNode() {
    final override = Platform.environment['SATELLITE_NODE'];
    if (override != null && File(override).existsSync()) return override;
    final windows = Platform.isWindows;
    final name = windows ? 'node.exe' : 'node';
    final path = Platform.environment['PATH'] ?? '';
    for (final entry in path.split(windows ? ';' : ':')) {
      if (entry.isEmpty) continue;
      final directory = Directory(entry.replaceAll('"', ''));
      final file = File.fromUri(directory.absolute.uri.resolve(name));
      if (file.existsSync()) return file.path;
    }
    if (!windows) {
      for (final candidate in [
        '/opt/homebrew/bin/node',
        '/usr/local/bin/node',
        '/usr/bin/node',
      ]) {
        if (File(candidate).existsSync()) return candidate;
      }
    }
    throw StateError('Node.js is required to run the tracking engine.');
  }
}
