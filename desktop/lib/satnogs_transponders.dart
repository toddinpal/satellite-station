import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'bridge.dart';

const transponderModes = [
  'FM',
  'FM-N',
  'USB',
  'LSB',
  'CW',
  'CW-R',
  'AM',
  'DATA-USB',
  'DATA-LSB',
  'DATA-FM',
];

Future<List<StationMessage>> findSatnogsTransponders(
  int id, {
  Future<Object?> Function(Uri)? fetch,
}) async {
  const host = 'db.satnogs.org';
  final read = fetch ?? _fetch;
  final [satellites, transmitters] = await Future.wait([
    read(
      Uri.https(host, '/api/satellites/', {
        'norad_cat_id': '$id',
        'format': 'json',
      }),
    ),
    read(
      Uri.https(host, '/api/transmitters/', {
        'satellite__norad_cat_id': '$id',
        'format': 'json',
      }),
    ),
  ]);
  if (satellites is! List || transmitters is! List) {
    throw const FormatException('Unexpected SatNOGS response.');
  }
  final satellite = satellites.whereType<StationMessage>().firstWhere(
    (row) => row['norad_cat_id'] == id,
    orElse: () => const {},
  );
  final name = satellite['name'] as String?;
  final records = <StationMessage>[];
  for (final row in transmitters.whereType<StationMessage>()) {
    final uuid = row['uuid'];
    final rx = _center(row['downlink_low'], row['downlink_high']);
    if (row['norad_cat_id'] != id ||
        rx == null ||
        uuid is! String ||
        !RegExp(r'^[A-Za-z0-9-]{1,64}$').hasMatch(uuid)) {
      continue;
    }
    final description = row['description'] as String? ?? 'Transponder';
    final tx = _center(row['uplink_low'], row['uplink_high']);
    final txMode = _radioMode(row['uplink_mode']);
    final tones = RegExp(
      r'\bCTCSS\s+(\d{2,3}(?:\.\d)?)\s*Hz\b',
      caseSensitive: false,
    ).allMatches(description).toList();
    final tone = tones.length == 1
        ? double.tryParse(tones.single.group(1)!)
        : null;
    final active = row['alive'] == true && row['status'] == 'active';
    records.add({
      'noradId': id,
      'satnogsId': uuid,
      'name': name ?? 'NORAD $id',
      'description': description,
      'downlinkHz': rx,
      'downlinkMode': _radioMode(row['mode']),
      'uplinkHz': tx,
      'uplinkMode': txMode,
      if (tx != null &&
          txMode == 'FM' &&
          tone != null &&
          tone >= 67 &&
          tone <= 254.1)
        'uplinkToneHz': tone,
      'catalogMode': row['mode'],
      'status': row['status'],
      'unconfirmed': row['unconfirmed'] == true,
      'priority':
          (active ? 4 : 0) +
          (tx == null ? 0 : 2) +
          (row['unconfirmed'] == true ? 0 : 1),
    });
  }
  records.sort(
    (a, b) => (b['priority'] as int).compareTo(a['priority'] as int),
  );
  return records;
}

String? _radioMode(Object? mode) {
  final name = mode is String ? mode.trim().toUpperCase() : '';
  if (name == 'FMN') return 'FM-N';
  return transponderModes.contains(name) ? name : null;
}

int? _center(Object? low, Object? high) {
  int? valid(Object? hz) =>
      hz is int && hz >= 1000 && hz <= 100000000000 ? hz : null;
  final first = valid(low);
  final last = valid(high);
  if (first == null || last == null) return first ?? last;
  return ((first + last) / 2).round();
}

Future<Object?> _fetch(Uri uri) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client
        .getUrl(uri)
        .timeout(const Duration(seconds: 12));
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final response = await request.close().timeout(const Duration(seconds: 12));
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('SatNOGS returned HTTP ${response.statusCode}.');
    }
    var size = 0;
    final body = await response
        .map((chunk) {
          size += chunk.length;
          if (size > 512 * 1024)
            throw const FormatException('SatNOGS response too large.');
          return chunk;
        })
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 12));
    return jsonDecode(body);
  } finally {
    client.close(force: true);
  }
}

class SatnogsPicker extends StatefulWidget {
  const SatnogsPicker({
    super.key,
    required this.initialId,
    this.lookup = findSatnogsTransponders,
  });

  final String initialId;
  final Future<List<StationMessage>> Function(int) lookup;

  @override
  State<SatnogsPicker> createState() => _SatnogsPickerState();
}

class _SatnogsPickerState extends State<SatnogsPicker> {
  late String _query = widget.initialId;
  bool _loading = false;
  String? _message;
  List<StationMessage> _rows = const [];

  Future<void> _search() async {
    if (_loading) return;
    final id = int.tryParse(_query.trim());
    if (id == null || id < 1 || id > 999999999) {
      setState(() => _message = 'Enter a valid NORAD catalog ID.');
      return;
    }
    setState(() {
      _loading = true;
      _message = null;
      _rows = const [];
    });
    try {
      final rows = await widget.lookup(id);
      if (!mounted) return;
      setState(() {
        _rows = rows;
        _message = rows.isEmpty
            ? 'SatNOGS has no frequencies for NORAD $id.'
            : null;
      });
    } catch (_) {
      if (mounted)
        setState(
          () => _message =
              'SatNOGS lookup failed. Retry or enter frequencies manually.',
        );
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _mhz(Object? hz) => '${((hz as int) / 1e6).toStringAsFixed(6)} MHz';

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Find transponders in SatNOGS'),
    scrollable: true,
    content: SizedBox(
      width: 480,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextFormField(
            initialValue: _query,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'NORAD catalog ID'),
            textInputAction: TextInputAction.search,
            enabled: !_loading,
            onChanged: (value) => _query = value,
            onFieldSubmitted: (_) => _search(),
          ),
          TextButton.icon(
            onPressed: _loading ? null : _search,
            icon: const Icon(Icons.search),
            label: const Text('Search SatNOGS'),
          ),
          if (_loading) const LinearProgressIndicator(),
          if (_message case final message?) Text(message),
          for (final row in _rows)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(row['description'] as String),
              subtitle: Text(
                [
                  'RX ${_mhz(row['downlinkHz'])} ${row['catalogMode'] ?? ''}'
                      .trimRight(),
                  if (row['uplinkHz'] != null)
                    'TX ${_mhz(row['uplinkHz'])} ${row['uplinkMode'] ?? ''}'
                        .trimRight(),
                  if (row['status'] != null) 'Catalog status ${row['status']}',
                  if (row['unconfirmed'] == true) 'Unconfirmed',
                ].join(' · '),
              ),
              onTap: () => Navigator.pop(context, row),
            ),
          TextButton(
            onPressed: () => launchUrl(
              Uri.https('www.amsat.org', '/amateur-satellite-index'),
            ),
            child: const Text('Find NORAD IDs in AMSAT’s index'),
          ),
          const Text(
            'Data from SatNOGS DB (Libre Space Foundation), CC BY-SA 4.0.',
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Back'),
      ),
    ],
  );
}
