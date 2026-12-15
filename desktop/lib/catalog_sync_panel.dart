import 'package:material_ui/material_ui.dart';

import 'bridge.dart';
import 'field_catalog.dart';

class CatalogSyncPanel extends StatelessWidget {
  const CatalogSyncPanel({super.key, required this.catalog});

  final FieldCatalog catalog;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: catalog,
    builder: (context, _) {
      if (!catalog.paired) return const SizedBox.shrink();
      final time = catalog.lastSync?.toLocal();
      final synced = time == null
          ? 'Ready to sync'
          : 'Synced ${MaterialLocalizations.of(context).formatShortDate(time)} '
                '${TimeOfDay.fromDateTime(time).format(context)}';
      final text = catalog.syncing
          ? 'Syncing satellite catalog…'
          : catalog.error ?? synced;
      return Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            catalog.pending == 0 ? text : '$text · ${catalog.pending} pending',
          ),
          TextButton(
            onPressed: catalog.syncing ? null : catalog.sync,
            child: const Text('Sync now'),
          ),
          if (catalog.conflicts.isNotEmpty)
            TextButton(
              onPressed: () => _review(context),
              child: Text('Review changes (${catalog.conflicts.length})'),
            ),
        ],
      );
    },
  );

  Future<void> _review(BuildContext context) async {
    final id = catalog.conflicts.first;
    final phone = catalog.phoneEntry(id);
    final desktop = catalog.stationEntry(id);
    final keepPhone = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          'Review ${phone?['name'] ?? desktop?['name'] ?? 'NORAD $id'}',
        ),
        scrollable: true,
        content: Text(
          'Phone\n${_describe(phone)}\n\nDesktop\n${_describe(desktop)}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Later'),
          ),
          OutlinedButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Use desktop'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Keep phone'),
          ),
        ],
      ),
    );
    if (keepPhone == null || !context.mounted) return;
    try {
      await catalog.resolve(
        id,
        keepPhone: keepPhone,
        phone: phone,
        desktop: desktop,
      );
    } catch (error) {
      if (context.mounted) {
        final text = error is StateError
            ? error.message
            : 'Could not save the catalog choice.';
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(text)));
      }
    }
  }

  String _describe(StationMessage? target) {
    if (target == null) return 'Removed from Saved';
    String frequency(Object? hz) =>
        hz is num ? '${(hz / 1e6).toStringAsFixed(6)} MHz' : '—';
    String describePreset(StationMessage row) => [
      row['name'],
      'RX ${frequency(row['downlinkHz'])} ${row['downlinkMode'] ?? ''}'
          .trimRight(),
      if (row['uplinkHz'] != null)
        'TX ${frequency(row['uplinkHz'])} ${row['uplinkMode'] ?? ''}'
            .trimRight(),
      if (row['uplinkToneHz'] != null) 'CTCSS ${row['uplinkToneHz']} Hz',
    ].join(' · ');
    return [
      describePreset(target),
      for (final preset
          in (target['alternatives'] as List? ?? []).cast<StationMessage>())
        describePreset(preset),
    ].join('\n');
  }
}
