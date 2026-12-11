import 'package:material_ui/material_ui.dart';

import 'bridge.dart';

List<String> selectedKeplerianSources(StationMessage preferences) {
  final selected = (preferences['orbitSources'] as List?)
      ?.whereType<String>()
      .toList();
  return selected != null && selected.isNotEmpty
      ? selected
      : [preferences['orbitSource'] as String? ?? 'amsat'];
}

List<StationMessage> customKeplerianSources(StationMessage preferences) =>
    (preferences['customOrbitSources'] as List?)
        ?.whereType<StationMessage>()
        .toList() ??
    [];

Map<String, String> keplerianSourceNames(List<StationMessage> custom) => {
  'amsat': 'AMSAT',
  'celestrak': 'CelesTrak',
  for (final source in custom) source['id'] as String: source['name'] as String,
};

class KeplerianSourcesEditor extends StatelessWidget {
  const KeplerianSourcesEditor({
    super.key,
    required this.preferences,
    required this.allowEditing,
    required this.onChanged,
  });

  final StationMessage preferences;
  final bool allowEditing;
  final VoidCallback onChanged;

  void _save(List<String> selected, List<StationMessage> custom) {
    preferences['orbitSources'] = selected;
    preferences['orbitSource'] = selected.first;
    if (allowEditing) preferences['customOrbitSources'] = custom;
    onChanged();
  }

  Future<void> _edit(BuildContext context, StationMessage? existing) async {
    final form = GlobalKey<FormState>();
    final custom = customKeplerianSources(preferences);
    final others = custom
        .where((source) => source['id'] != existing?['id'])
        .toList();
    String name = existing?['name'] as String? ?? '';
    String url = existing?['url'] as String? ?? '';
    final edit = await showDialog<StationMessage>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          existing == null ? 'Add Keplerian source' : 'Edit Keplerian source',
        ),
        scrollable: true,
        content: Form(
          key: form,
          child: SizedBox(
            width: 390,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  initialValue: name,
                  decoration: const InputDecoration(labelText: 'Source name'),
                  maxLength: 50,
                  onChanged: (value) => name = value.trim(),
                  validator: (_) {
                    final used = keplerianSourceNames(
                      others,
                    ).values.map((label) => label.toLowerCase());
                    if (name.isEmpty ||
                        name.contains('+') ||
                        used.contains(name.toLowerCase()) ||
                        name.toLowerCase() == 'satnogs') {
                      return 'Enter a unique name without a plus sign.';
                    }
                    return null;
                  },
                ),
                TextFormField(
                  initialValue: url,
                  decoration: const InputDecoration(
                    labelText: 'HTTPS catalog URL',
                  ),
                  keyboardType: TextInputType.url,
                  onChanged: (value) => url = value.trim(),
                  validator: (_) {
                    final uri = Uri.tryParse(url);
                    if (uri == null ||
                        uri.scheme != 'https' ||
                        uri.host.isEmpty ||
                        uri.userInfo.isNotEmpty ||
                        uri.hasFragment ||
                        url.length > 2048) {
                      return 'Enter a direct HTTPS URL without credentials or a fragment.';
                    }
                    if (others.any(
                      (source) => Uri.tryParse(source['url'] as String) == uri,
                    )) {
                      return 'A source already uses this URL.';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 8),
                const Text('Use a direct link to a TLE or OMM JSON catalog.'),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (!form.currentState!.validate()) return;
              Navigator.pop(context, <String, dynamic>{
                'id':
                    existing?['id'] ??
                    'custom-${DateTime.now().microsecondsSinceEpoch}',
                'name': name,
                'url': url,
              });
            },
            child: Text(existing == null ? 'Add' : 'Save'),
          ),
        ],
      ),
    );
    if (edit == null || !context.mounted) return;
    final selected = selectedKeplerianSources(preferences);
    if (existing == null) {
      custom.add(edit);
      selected.add(edit['id'] as String);
    } else {
      custom[custom.indexWhere((source) => source['id'] == edit['id'])] = edit;
    }
    _save(selected, custom);
  }

  @override
  Widget build(BuildContext context) {
    final selected = selectedKeplerianSources(preferences);
    final custom = customKeplerianSources(preferences);
    final names = keplerianSourceNames(custom);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Keplerian sources',
          style: Theme.of(context).textTheme.titleSmall,
        ),
        Wrap(
          spacing: 6,
          children: [
            for (final source in names.entries)
              FilterChip(
                label: Text(source.value),
                selected: selected.contains(source.key),
                visualDensity: VisualDensity.compact,
                onSelected:
                    selected.length == 1 && selected.contains(source.key)
                    ? null
                    : (on) {
                        if (on) {
                          selected.add(source.key);
                        } else {
                          selected.remove(source.key);
                        }
                        _save(selected, custom);
                      },
              ),
          ],
        ),
        if (allowEditing) ...[
          for (final source in custom)
            Row(
              children: [
                Expanded(
                  child: Text(
                    source['url'] as String,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  tooltip: 'Edit ${source['name']}',
                  onPressed: () => _edit(context, source),
                  icon: const Icon(Icons.edit_outlined, size: 18),
                ),
                IconButton(
                  tooltip: 'Remove ${source['name']}',
                  onPressed: () {
                    custom.remove(source);
                    selected.remove(source['id']);
                    if (selected.isEmpty) selected.add('amsat');
                    _save(selected, custom);
                  },
                  icon: const Icon(Icons.close, size: 18),
                ),
              ],
            ),
          TextButton.icon(
            onPressed: custom.length >= 16 ? null : () => _edit(context, null),
            icon: const Icon(Icons.add, size: 18),
            label: const Text('Add Keplerian source'),
          ),
        ],
      ],
    );
  }
}
