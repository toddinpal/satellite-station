import 'package:material_ui/material_ui.dart';

import 'bridge.dart';
import 'satnogs_transponders.dart';

Future<StationMessage?> editFieldTransponder(
  BuildContext context,
  String name,
  StationMessage current,
) => _transponderDialog(context, '$name · Transponder', current);

Future<StationMessage?> addSatellite(BuildContext context, Set<int> savedIds) =>
    _transponderDialog(context, 'Add satellite', {}, savedIds: savedIds);

Future<StationMessage?> _transponderDialog(
  BuildContext context,
  String title,
  StationMessage current, {
  Set<int>? savedIds,
}) {
  var form = GlobalKey<FormState>();
  final result = <String, dynamic>{};
  final adding = savedIds != null;
  var draft = current;
  var norad = '';
  var asPreset = false;
  bool imported() => adding && draft.containsKey('satnogsId');
  var uplink = (current['uplinkHz'] as num?)?.toString() ?? '';
  String? uplinkMode = current['uplinkMode'] as String? ?? 'FM';
  final tuning = {...?current['linearTuning'] as StationMessage?};
  var useLinear = current['linearTuning'] is StationMessage;

  Widget tuningNumber(
    String key,
    String label,
    int initial,
    int min,
    int max,
  ) => TextFormField(
    initialValue: '${tuning[key] ?? initial}',
    keyboardType: const TextInputType.numberWithOptions(signed: true),
    decoration: InputDecoration(labelText: label, suffixText: 'Hz'),
    validator: (value) {
      final number = int.tryParse(value?.trim() ?? '');
      return number == null || number < min || number > max
          ? 'Enter $min to $max Hz.'
          : null;
    },
    onSaved: (value) => tuning[key] = int.parse(value!.trim()),
  );

  Widget frequency(String key, String label, {bool optional = false}) {
    final mhz = draft[key] is num
        ? ((draft[key] as num) / 1e6).toStringAsFixed(6)
        : '';
    return TextFormField(
      initialValue: mhz,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      decoration: InputDecoration(labelText: label, suffixText: 'MHz'),
      onChanged: optional ? (value) => uplink = value.trim() : null,
      validator: (value) {
        final text = value?.trim() ?? '';
        if (optional && text.isEmpty) return null;
        final parsed = double.tryParse(text);
        return parsed == null ||
                !parsed.isFinite ||
                parsed < 0.001 ||
                parsed > 100000
            ? 'Enter a frequency between 0.001 and 100,000 MHz.'
            : null;
      },
      onSaved: (value) {
        final parsed = double.tryParse(value?.trim() ?? '');
        result[key] = parsed == null ? null : (parsed * 1e6).round();
      },
    );
  }

  Widget mode(String key, String label) => DropdownButtonFormField<String>(
    initialValue: draft[key] is String
        ? draft[key] as String
        : imported()
        ? null
        : 'FM',
    decoration: InputDecoration(labelText: label),
    items: [
      for (final mode in transponderModes)
        DropdownMenuItem(value: mode, child: Text(mode)),
      if (draft[key] case final String mode
          when !transponderModes.contains(mode))
        DropdownMenuItem(value: mode, child: Text(mode)),
    ],
    onChanged: (value) {
      if (key == 'uplinkMode') uplinkMode = value;
    },
    validator: (value) =>
        value == null && (key == 'downlinkMode' || uplink.isNotEmpty)
        ? 'Select a radio mode.'
        : null,
    onSaved: (value) => result[key] = value,
  );

  return showDialog<StationMessage>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setDialogState) => AlertDialog(
        title: Text(title),
        scrollable: true,
        content: Form(
          key: form,
          child: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (savedIds != null) ...[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      icon: const Icon(Icons.search),
                      label: const Text('Look up in SatNOGS'),
                      onPressed: () async {
                        final selection = await showDialog<StationMessage>(
                          context: context,
                          builder: (_) => SatnogsPicker(initialId: norad),
                        );
                        if (!context.mounted || selection == null) return;
                        setDialogState(() {
                          draft = selection;
                          form = GlobalKey<FormState>();
                          norad = '${draft['noradId']}';
                          asPreset = savedIds.contains(draft['noradId']);
                          uplink = draft['uplinkHz']?.toString() ?? '';
                          uplinkMode = draft['uplinkMode'] as String?;
                        });
                      },
                    ),
                  ),
                  if (imported())
                    Text(
                      asPreset
                          ? 'Adds a preset to the saved satellite.'
                          : 'Review ${draft['description']} before saving.',
                    ),
                  TextFormField(
                    initialValue:
                        draft[asPreset ? 'description' : 'name'] as String?,
                    autofocus: !imported(),
                    decoration: InputDecoration(
                      labelText: asPreset ? 'Preset name' : 'Satellite name',
                    ),
                    validator: (value) {
                      final name = value?.trim() ?? '';
                      return name.isEmpty ||
                              name.length > 100 ||
                              RegExp(r'[\x00-\x1f]').hasMatch(name)
                          ? 'Enter a name of up to 100 characters.'
                          : null;
                    },
                    onSaved: (value) => result['name'] = value!.trim(),
                  ),
                  TextFormField(
                    initialValue: norad,
                    readOnly: imported(),
                    onChanged: (value) => norad = value,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'NORAD catalog ID',
                    ),
                    validator: (value) {
                      final input = value?.trim() ?? '';
                      final id = int.tryParse(input);
                      if (id == null ||
                          !RegExp(r'^\d{1,9}$').hasMatch(input) ||
                          id < 1) {
                        return 'Enter a positive NORAD catalog ID.';
                      }
                      return !asPreset && savedIds.contains(id)
                          ? 'This satellite is already saved.'
                          : null;
                    },
                    onSaved: (value) =>
                        result['noradId'] = int.parse(value!.trim()),
                  ),
                ],
                frequency('downlinkHz', 'Receive frequency'),
                mode('downlinkMode', 'Receive mode'),
                frequency(
                  'uplinkHz',
                  'Transmit frequency (optional)',
                  optional: true,
                ),
                mode('uplinkMode', 'Transmit mode'),
                TextFormField(
                  initialValue: (draft['uplinkToneHz'] as num?)
                      ?.toStringAsFixed(1),
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Uplink CTCSS tone',
                    suffixText: 'Hz',
                    helperText: 'Leave blank for no tone',
                  ),
                  validator: (value) {
                    final text = value?.trim() ?? '';
                    if (text.isEmpty) return null;
                    if (uplink.isEmpty ||
                        !['FM', 'FM-N', 'DATA-FM'].contains(uplinkMode)) {
                      return 'Enter an FM transmit frequency to use a tone.';
                    }
                    final tone = double.tryParse(text);
                    return tone == null ||
                            !tone.isFinite ||
                            tone < 67 ||
                            tone > 254.1
                        ? 'Enter a tone between 67 and 254.1 Hz.'
                        : null;
                  },
                  onSaved: (value) => result['uplinkToneHz'] = double.tryParse(
                    value?.trim() ?? '',
                  ),
                ),
                if (!adding) ...[
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Linear tuning and converter offsets'),
                    value: useLinear,
                    onChanged: (value) =>
                        setDialogState(() => useLinear = value!),
                  ),
                  if (useLinear) ...[
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Inverting transponder'),
                      value: tuning['inverting'] == true,
                      onChanged: (value) =>
                          setDialogState(() => tuning['inverting'] = value!),
                    ),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Follow the receive VFO dial'),
                      subtitle: const Text('Requires addressable Split CAT'),
                      value: tuning['followDial'] == true,
                      onChanged: (value) =>
                          setDialogState(() => tuning['followDial'] = value!),
                    ),
                    if (tuning['followDial'] == true)
                      tuningNumber(
                        'dialRangeHz',
                        'Maximum dial offset',
                        25000,
                        100,
                        250000,
                      ),
                    tuningNumber(
                      'uplinkCalibrationHz',
                      'Uplink calibration',
                      0,
                      -250000,
                      250000,
                    ),
                    tuningNumber(
                      'receiveConverterHz',
                      'Receive converter RF minus IF',
                      0,
                      -100000000000,
                      100000000000,
                    ),
                    tuningNumber(
                      'transmitConverterHz',
                      'Transmit converter RF minus IF',
                      0,
                      -100000000000,
                      100000000000,
                    ),
                  ],
                ],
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
              form.currentState!.save();
              if (!adding) result['linearTuning'] = useLinear ? tuning : null;
              if (imported()) result['satnogsId'] = draft['satnogsId'];
              if (result['uplinkHz'] == null) {
                result['uplinkMode'] = null;
                result['uplinkToneHz'] = null;
              }
              if (adding) result.removeWhere((_, value) => value == null);
              Navigator.pop(context, result);
            },
            child: Text(
              asPreset
                  ? 'Save operating preset'
                  : adding
                  ? 'Save satellite'
                  : 'Save transponder',
            ),
          ),
        ],
      ),
    ),
  );
}
