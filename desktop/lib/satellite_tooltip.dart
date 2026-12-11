import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'amsat_status.dart';

typedef SatelliteTooltipEntry = ({String? label, AmsatCatalogComment? comment});

class SatelliteTooltip extends StatelessWidget {
  SatelliteTooltip({
    super.key,
    String? label,
    AmsatCatalogComment? comment,
    required this.child,
  }) : entries = [(label: label, comment: comment)];

  const SatelliteTooltip.group({
    super.key,
    required this.entries,
    required this.child,
  });

  final List<SatelliteTooltipEntry> entries;
  final Widget child;

  String _description(SatelliteTooltipEntry entry) => [
    if (entry.label case final label?) label,
    if (entry.comment?.text case final text? when text.isNotEmpty) text,
  ].join('\n');

  @override
  Widget build(BuildContext context) {
    if (!entries.any((entry) => entry.comment?.url != null)) {
      final message = entries
          .map(_description)
          .where((text) => text.isNotEmpty)
          .join('\n\n');
      return message.isEmpty ? child : Tooltip(message: message, child: child);
    }
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      richMessage: TextSpan(
        children: [
          for (final (index, entry) in entries.indexed) ...[
            if (index > 0) const TextSpan(text: '\n\n'),
            if (_description(entry) case final text when text.isNotEmpty)
              TextSpan(text: entry.comment?.url == null ? text : '$text\n'),
            if (entry.comment?.url case final uri?)
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: TextButton(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 32),
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => _open(context, uri),
                  child: const Text('Open on AMSAT ↗'),
                ),
              ),
          ],
        ],
      ),
      enableTapToDismiss: false,
      exitDuration: const Duration(milliseconds: 400),
      showDuration: const Duration(seconds: 8),
      ignorePointer: false,
      verticalOffset: 18,
      textAlign: TextAlign.start,
      constraints: const BoxConstraints(maxWidth: 350),
      textStyle: Theme.of(
        context,
      ).textTheme.bodySmall?.copyWith(color: colors.onSurface),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(6),
      ),
      child: child,
    );
  }

  Future<void> _open(BuildContext context, Uri url) async {
    Tooltip.dismissAllToolTips();
    try {
      if (await launchUrl(url, mode: LaunchMode.externalApplication)) return;
    } catch (_) {
      // Use the same feedback for an unavailable browser or a launch error.
    }
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Could not open the AMSAT page.')),
      );
    }
  }
}
