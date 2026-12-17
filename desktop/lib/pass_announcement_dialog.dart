import 'package:material_ui/material_ui.dart';

import 'pass_announcements.dart';

Future<PassAnnouncementRule?> editPassAnnouncements(
  BuildContext context,
  String satellite,
  PassAnnouncementRule rule,
) {
  var before = rule.leadMinutes > 0;
  var minutes = before ? '${rule.leadMinutes}' : '10';
  var aos = rule.aos;
  var los = rule.los;
  final form = GlobalKey<FormState>();
  return showDialog<PassAnnouncementRule>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        scrollable: true,
        title: Text('$satellite announcements'),
        content: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Speak pass announcements while Satellite Station is running.',
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Before AOS'),
                value: before,
                onChanged: (value) => setState(() => before = value),
              ),
              if (before)
                TextFormField(
                  initialValue: minutes,
                  decoration: const InputDecoration(
                    labelText: 'Minutes before AOS',
                  ),
                  keyboardType: TextInputType.number,
                  onChanged: (value) => minutes = value,
                  validator: (value) {
                    final parsed = int.tryParse(value ?? '');
                    if (parsed == null || parsed < 1 || parsed > 120) {
                      return 'Enter 1 to 120 minutes.';
                    }
                    return null;
                  },
                ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('At AOS'),
                value: aos,
                onChanged: (value) => setState(() => aos = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('At LOS'),
                value: los,
                onChanged: (value) => setState(() => los = value),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) {
                Navigator.pop(
                  context,
                  PassAnnouncementRule(
                    leadMinutes: before ? int.parse(minutes) : 0,
                    aos: aos,
                    los: los,
                  ),
                );
              }
            },
            child: const Text('Save'),
          ),
        ],
      ),
    ),
  );
}
