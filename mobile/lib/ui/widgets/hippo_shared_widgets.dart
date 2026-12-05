import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../protocol/hippo_messages.dart';
import '../../services/hippo_client.dart';
import '../../theme/hippo_theme.dart';
import '../settings_sheet.dart';

class HippoAppBarActions extends StatelessWidget {
  final HippoClient client;

  const HippoAppBarActions({super.key, required this.client});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          icon: Icon(
            theme.brightness == Brightness.dark
                ? Icons.light_mode_outlined
                : Icons.dark_mode_outlined,
          ),
          tooltip: 'Switch White / Dark mode',
          onPressed: () {
            client.setThemeMode(
              theme.brightness == Brightness.dark
                  ? ThemeMode.light
                  : ThemeMode.dark,
            );
          },
        ),
        IconButton(
          icon: const Icon(Icons.tune),
          tooltip: 'Settings',
          onPressed: () {
            showModalBottomSheet(
              context: context,
              isScrollControlled: true,
              useSafeArea: true,
              builder: (_) => SettingsSheet(client: client),
            );
          },
        ),
      ],
    );
  }
}

Future<bool> showHippoConfirmDialog({
  required BuildContext context,
  required String title,
  required String content,
  required String confirmLabel,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Text(content),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return confirmed == true;
}

Future<String?> showHippoTextPromptDialog({
  required BuildContext context,
  required String title,
  required String labelText,
  required String initialValue,
  String confirmLabel = 'Save',
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _HippoTextPromptDialog(
      title: title,
      labelText: labelText,
      initialValue: initialValue,
      confirmLabel: confirmLabel,
    ),
  );
}

class _HippoTextPromptDialog extends StatefulWidget {
  final String title;
  final String labelText;
  final String initialValue;
  final String confirmLabel;

  const _HippoTextPromptDialog({
    required this.title,
    required this.labelText,
    required this.initialValue,
    required this.confirmLabel,
  });

  @override
  State<_HippoTextPromptDialog> createState() => _HippoTextPromptDialogState();
}

class _HippoTextPromptDialogState extends State<_HippoTextPromptDialog> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        textCapitalization: TextCapitalization.sentences,
        decoration: InputDecoration(labelText: widget.labelText),
        onSubmitted: (_) => Navigator.of(context).pop(_ctrl.text),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_ctrl.text),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

Future<void> showModelPickerSheet({
  required BuildContext context,
  required String title,
  required List<ModelOption> models,
  required String? selectedModel,
  required ValueChanged<String?> onSelected,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.only(
          left: HippoSpacing.s16,
          right: HippoSpacing.s16,
          top: HippoSpacing.s16,
          bottom: MediaQuery.of(ctx).viewInsets.bottom + HippoSpacing.s16,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: HippoSpacing.p8,
              child: Text(title, style: Theme.of(ctx).textTheme.titleMedium),
            ),
            ListTile(
              leading: const Icon(Icons.auto_awesome_outlined),
              title: const Text('Default (CLI setting)'),
              trailing: selectedModel == null ? const Icon(Icons.check) : null,
              onTap: () {
                onSelected(null);
                Navigator.of(ctx).pop();
              },
            ),
            for (final m in models)
              ListTile(
                leading: const Icon(Icons.memory_outlined),
                title: Text(m.label),
                subtitle: m.id != m.label ? Text(m.id) : null,
                trailing: selectedModel == m.id
                    ? const Icon(Icons.check)
                    : null,
                onTap: () {
                  onSelected(m.id);
                  Navigator.of(ctx).pop();
                },
              ),
          ],
        ),
      ),
    ),
  );
}

Future<void> showHippoErrorDialog(
  BuildContext context, {
  String title = 'Error details',
  required String message,
}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      return AlertDialog(
        title: Row(
          children: [
            Icon(
              Icons.error_outline_rounded,
              color: theme.colorScheme.error,
              size: 22,
            ),
            const SizedBox(width: HippoSpacing.s8),
            Expanded(child: Text(title)),
          ],
        ),
        content: SingleChildScrollView(
          child: SelectableText(
            message,
            style: theme.textTheme.bodySmall?.copyWith(
              fontFamily: 'monospace',
              height: 1.45,
            ),
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: message));
              if (!ctx.mounted) return;
              Navigator.of(ctx).pop();
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(const SnackBar(content: Text('Copied error')));
            },
            icon: const Icon(Icons.copy_rounded, size: 16),
            label: const Text('Copy'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      );
    },
  );
}

class HippoStatusBanner extends StatelessWidget {
  final String message;
  final bool isError;
  final VoidCallback onDismiss;

  const HippoStatusBanner({
    super.key,
    required this.message,
    required this.isError,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bgColor = isError
        ? theme.colorScheme.error.withValues(alpha: 0.10)
        : theme.colorScheme.surface;
    final borderColor = isError
        ? theme.colorScheme.error.withValues(alpha: 0.35)
        : theme.dividerColor;
    final fgColor = isError
        ? theme.colorScheme.error
        : theme.colorScheme.onSurface.withValues(alpha: 0.85);

    return Material(
      color: bgColor,
      child: InkWell(
        onTap: isError
            ? () => showHippoErrorDialog(
                context,
                title: 'Error details',
                message: message,
              )
            : null,
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(
            HippoSpacing.s16,
            HippoSpacing.s8,
            HippoSpacing.s8,
            HippoSpacing.s8,
          ),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: borderColor)),
          ),
          child: Row(
            children: [
              Icon(
                isError
                    ? Icons.error_outline_rounded
                    : Icons.info_outline_rounded,
                size: 18,
                color: fgColor,
              ),
              const SizedBox(width: HippoSpacing.s8),
              Expanded(
                child: Text(
                  message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: fgColor,
                    fontWeight: isError ? FontWeight.w500 : FontWeight.normal,
                  ),
                ),
              ),
              IconButton(
                icon: Icon(Icons.close_rounded, size: 18, color: fgColor),
                tooltip: 'Dismiss',
                visualDensity: VisualDensity.compact,
                onPressed: onDismiss,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
