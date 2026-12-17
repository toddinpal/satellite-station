import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

const _project = '/toddinpal/satellite-station';
final latestReleasePage = Uri.https('github.com', '$_project/releases/latest');

Version? _releaseVersion(String? value) {
  if (value == null) return null;
  final tag = value.startsWith('v') ? value.substring(1) : value;
  try {
    return Version.parse(tag.split('+').first);
  } on FormatException {
    return null;
  }
}

class StationRelease {
  const StationRelease(this.version, this.download);

  factory StationRelease.fromJson(Map<String, dynamic> release, Abi platform) {
    final tag = release['tag_name'] is String
        ? release['tag_name'] as String
        : null;
    final version = _releaseVersion(tag);
    if (version == null) throw const FormatException('Invalid release version');
    final package = switch (platform) {
      Abi.androidArm64 => 'Satellite-Station-Android-arm64-$version.apk',
      Abi.windowsX64 => 'Satellite-Station-$version-Windows-x64.zip',
      Abi.linuxX64 => 'Satellite-Station-$version-Linux-x64.tar.gz',
      Abi.macosArm64 => 'Satellite-Station-$version-macOS-arm64.zip',
      Abi.macosX64 => 'Satellite-Station-$version-macOS-x64.zip',
      _ => null,
    };
    final assets = release['assets'] is List
        ? release['assets'] as List
        : const [];
    final packageAvailable =
        package != null &&
        assets.any(
          (asset) =>
              asset is Map &&
              asset['name'] == package &&
              asset['state'] == 'uploaded',
        );
    return StationRelease(
      version,
      packageAvailable
          ? Uri.https('github.com', '$_project/releases/download/$tag/$package')
          : Uri.https('github.com', '$_project/releases/tag/$tag'),
    );
  }

  final Version version;
  final Uri download;

  int? compareToInstalled(String? installed) {
    final current = _releaseVersion(installed);
    return current == null ? null : version.compareTo(current);
  }
}

Future<StationRelease> fetchLatestStationRelease() async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    return await (() async {
      final request = await client.getUrl(
        Uri.https('api.github.com', '/repos$_project/releases/latest'),
      );
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.github+json',
      );
      request.headers.set(HttpHeaders.userAgentHeader, 'SatelliteStation');
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('GitHub returned HTTP ${response.statusCode}');
      }
      final data = await utf8.decoder.bind(response).join();
      final decoded = jsonDecode(data);
      if (decoded is! Map<String, dynamic>)
        throw const FormatException('Invalid release response');
      return StationRelease.fromJson(decoded, Abi.current());
    })().timeout(const Duration(seconds: 10));
  } finally {
    client.close(force: true);
  }
}

class StartupUpdateCheck extends StatefulWidget {
  const StartupUpdateCheck({
    super.key,
    required this.navigator,
    required this.child,
    this.installed,
    this.checkRelease = fetchLatestStationRelease,
  });

  final NavigatorState? Function() navigator;
  final Widget child;
  final Future<PackageInfo>? installed;
  final Future<StationRelease> Function() checkRelease;

  @override
  State<StartupUpdateCheck> createState() => _StartupUpdateCheckState();
}

class _StartupUpdateCheckState extends State<StartupUpdateCheck> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_check());
    });
  }

  Future<void> _check() async {
    try {
      final installed = await (widget.installed ?? PackageInfo.fromPlatform());
      if (!mounted || _releaseVersion(installed.version) == null) return;
      final release = await widget.checkRelease();
      if (!mounted ||
          (release.compareToInstalled(installed.version) ?? 0) <= 0) {
        return;
      }
      final preferences = await SharedPreferences.getInstance();
      final key = 'startupUpdatePrompted.${release.version}';
      if (!mounted || preferences.getBool(key) == true) return;
      if (widget.navigator() == null || !await preferences.setBool(key, true)) {
        return;
      }
      if (!mounted) return;
      final navigator = widget.navigator();
      if (navigator == null || !navigator.mounted) return;
      final openDownload = await showDialog<bool>(
        context: navigator.context,
        builder: (context) => AlertDialog(
          title: const Text('Satellite Station update available'),
          content: Text(
            'Version ${release.version} is available. '
            'You’re running ${installed.version}.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Skip this version'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(context, true),
              icon: const Icon(Icons.open_in_new, size: 16),
              label: const Text('Download update'),
            ),
          ],
        ),
      );
      if (!mounted || openDownload != true) return;
      await _openStartupDownload(release.download);
    } on Exception {
      // The startup check should never interrupt station operation.
    }
  }

  Future<void> _openStartupDownload(Uri url) async {
    try {
      if (await launchUrl(url, mode: LaunchMode.externalApplication)) return;
    } on Exception {
      // The manually accessible download link remains available.
    }
    if (!mounted) return;
    final navigator = widget.navigator();
    if (navigator == null || !navigator.mounted) return;
    ScaffoldMessenger.maybeOf(navigator.context)?.showSnackBar(
      const SnackBar(
        content: Text('Couldn’t open the download link. Try again in Updates.'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class StationUpdatesButton extends StatelessWidget {
  const StationUpdatesButton({super.key, this.installed});

  final PackageInfo? installed;

  @override
  Widget build(BuildContext context) {
    final version = installed?.version;
    return OutlinedButton.icon(
      icon: const Icon(Icons.system_update_alt),
      label: Text(
        version == null || version.isEmpty ? 'Updates' : 'Updates · $version',
      ),
      onPressed: () => showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Satellite Station updates'),
          content: SizedBox(
            width: 380,
            height: 235,
            child: SoftwareUpdates(installed: installed),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Close'),
            ),
          ],
        ),
      ),
    );
  }
}

class SoftwareUpdates extends StatefulWidget {
  const SoftwareUpdates({
    super.key,
    required this.installed,
    this.checkRelease = fetchLatestStationRelease,
  });

  final PackageInfo? installed;
  final Future<StationRelease> Function() checkRelease;

  @override
  State<SoftwareUpdates> createState() => _SoftwareUpdatesState();
}

class _SoftwareUpdatesState extends State<SoftwareUpdates> {
  StationRelease? _latest;
  bool _checking = false;
  String? _error;
  bool _downloadError = false;
  bool get _latestIsOlder =>
      (_latest?.compareToInstalled(widget.installed?.version) ?? 0) < 0;

  Future<void> _check() async {
    setState(() {
      _checking = true;
      _latest = null;
      _error = null;
      _downloadError = false;
    });
    try {
      final latest = await widget.checkRelease();
      if (mounted) setState(() => _latest = latest);
    } on Exception {
      if (mounted) {
        setState(
          () => _error =
              'Couldn’t reach GitHub to check for updates. Try again or open the download link.',
        );
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _openDownload() async {
    final url = _latestIsOlder
        ? latestReleasePage
        : _latest?.download ?? latestReleasePage;
    try {
      final opened = await launchUrl(url, mode: LaunchMode.externalApplication);
      if (mounted) setState(() => _downloadError = !opened);
    } on Exception {
      if (mounted) setState(() => _downloadError = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final installed = widget.installed;
    final latest = _latest;
    final message = latest == null
        ? null
        : switch (latest.compareToInstalled(installed?.version)) {
            final int order when order > 0 =>
              'Version ${latest.version} is available.',
            0 => 'You’re up to date. The latest release is ${latest.version}.',
            final int order when order < 0 =>
              'Your installed version is newer than the latest release (${latest.version}).',
            _ => 'Latest release · ${latest.version}',
          };
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 10),
      children: [
        Text(
          installed == null
              ? 'Installed version unavailable'
              : 'Installed version · ${installed.version}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        if (installed != null && installed.buildNumber.isNotEmpty)
          Text('Build ${installed.buildNumber}'),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.tonal(
              onPressed: _checking ? null : _check,
              child: Text(_checking ? 'Checking…' : 'Check for updates'),
            ),
            TextButton.icon(
              onPressed: _openDownload,
              icon: const Icon(Icons.open_in_new, size: 16),
              label: Text(
                _latestIsOlder
                    ? 'View latest release'
                    : 'Download latest version',
              ),
            ),
          ],
        ),
        if (_checking)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: LinearProgressIndicator(),
          ),
        if (_error ?? message case final String status)
          Padding(padding: const EdgeInsets.only(top: 8), child: Text(status)),
        if (_downloadError)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('Couldn’t open the download link.'),
          ),
        if (Platform.isAndroid && !_latestIsOlder)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('Open the downloaded APK to install the update.'),
          ),
      ],
    );
  }
}
