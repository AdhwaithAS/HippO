import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/app_updater.dart';
import '../services/device_services.dart';
import '../services/hippo_client.dart';
import '../theme/hippo_theme.dart';
import 'adapter_logo.dart';
import 'widgets/hippo_shared_widgets.dart';

class SettingsSheet extends StatelessWidget {
  final HippoClient client;
  final AppUpdater? updater;
  const SettingsSheet({super.key, required this.client, this.updater});

  String _toolDisplayName(String id) {
    for (final a in client.adapters) {
      if (a.id == id && a.displayName.trim().isNotEmpty) {
        return a.displayName;
      }
    }
    return switch (id) {
      'agy' => 'Antigravity CLI',
      'claude' => 'Claude Code',
      'claude-desktop' => 'Claude Desktop',
      'codex' => 'OpenAI Codex',
      'opencode' => 'OpenCode',
      _ => id,
    };
  }

  Widget _buildToolOrderCard(ThemeData theme) {
    final order = client.toolOrder;
    final isCustom = !listEquals(order, HippoClient.defaultToolOrder);
    return Card(
      key: const ValueKey('settings_tool_order_card'),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              HippoSpacing.s16,
              12,
              HippoSpacing.s8,
              4,
            ),
            child: Row(
              children: [
                const Icon(Icons.reorder_rounded, size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Drag to reorder tools in Prompt & Quotas',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.70,
                      ),
                    ),
                  ),
                ),
                if (isCustom)
                  TextButton(
                    key: const ValueKey('settings_tool_order_reset_btn'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: client.resetToolOrder,
                    child: const Text('Reset'),
                  ),
              ],
            ),
          ),
          const Divider(height: 1),
          ReorderableListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            buildDefaultDragHandles: false,
            itemCount: order.length,
            onReorder: (oldIndex, newIndex) {
              final next = List<String>.of(order);
              if (newIndex > oldIndex) newIndex -= 1;
              final moved = next.removeAt(oldIndex);
              next.insert(newIndex, moved);
              client.setToolOrder(next);
            },
            itemBuilder: (context, index) {
              final id = order[index];
              return ListTile(
                key: ValueKey('settings_tool_order_item_$id'),
                dense: true,
                leading: AdapterLogo(adapterId: id, size: 22),
                title: Text(_toolDisplayName(id)),
                trailing: ReorderableDragStartListener(
                  index: index,
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: Icon(
                      Icons.drag_handle_rounded,
                      size: 20,
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.55,
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Future<void> _editEndpoints(BuildContext context) async {
    final host = client.pairedHost;
    if (host == null) return;
    final directCtrl = TextEditingController(text: host.directUrls.join(', '));
    final relayCtrl = TextEditingController(text: host.relayUrl ?? '');
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Host Endpoints'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: directCtrl,
              decoration: const InputDecoration(
                labelText: 'Direct / Tunnel URLs',
                hintText: 'wss://..., ws://192.168.1.10:7749/ws',
              ),
              maxLines: 2,
            ),
            const SizedBox(height: HippoSpacing.s16),
            TextField(
              controller: relayCtrl,
              decoration: const InputDecoration(
                labelText: 'Relay URL (optional)',
                hintText: 'wss://relay.example.com/ws',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () async {
              final urls = directCtrl.text
                  .split(',')
                  .map((s) => s.trim())
                  .where((s) => s.isNotEmpty)
                  .toList();
              final relay = relayCtrl.text;
              Navigator.of(ctx).pop();
              await client.updateHostEndpoints(
                directUrls: urls,
                relayUrl: relay,
              );
            },
            child: const Text('Save & Reconnect'),
          ),
        ],
      ),
    );
  }

  Future<void> _editFileReadLimit(BuildContext context) async {
    final ctrl = TextEditingController(text: '${client.fileReadLimitMb}');
    String? errorText;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('File Read Limit (MB)'),
          content: TextField(
            controller: ctrl,
            keyboardType: TextInputType.number,
            autofocus: true,
            decoration: InputDecoration(
              labelText: 'Limit in MB',
              hintText:
                  '${HippoClient.minFileReadLimitMb}–${HippoClient.maxFileReadLimitMb}',
              suffixText: 'MB',
              errorText: errorText,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () async {
                final parsed = int.tryParse(ctrl.text.trim());
                if (parsed == null ||
                    parsed < HippoClient.minFileReadLimitMb ||
                    parsed > HippoClient.maxFileReadLimitMb) {
                  setDialogState(() {
                    errorText =
                        'Enter ${HippoClient.minFileReadLimitMb}–${HippoClient.maxFileReadLimitMb} MB';
                  });
                  return;
                }
                Navigator.of(ctx).pop();
                await client.setFileReadLimitMb(parsed);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmUnpair(BuildContext context) async {
    final hostName = client.pairedHost?.hostName ?? 'this workstation';
    final confirmed = await showHippoConfirmDialog(
      context: context,
      title: 'Unpair workstation?',
      content:
          'Disconnect and remove pairing details for $hostName from this phone?',
      confirmLabel: 'Unpair',
    );
    if (confirmed) {
      await client.unpair();
      if (context.mounted) {
        Navigator.of(context).pop();
      }
    }
  }

  Widget _sectionHeader(ThemeData theme, String title) => Padding(
    padding: const EdgeInsets.only(left: 4, bottom: HippoSpacing.s8),
    child: Text(
      title,
      style: theme.textTheme.labelMedium?.copyWith(
        fontWeight: FontWeight.w600,
        letterSpacing: 0.6,
        color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
      ),
    ),
  );

  String _endpointSummary(HippoClient c) {
    final host = c.pairedHost;
    if (host == null) return 'Not paired';
    if (c.mode == ConnectionMode.relay) {
      return host.relayUrl?.isNotEmpty == true
          ? host.relayUrl!
          : 'No relay URL configured';
    }
    if (host.directUrls.isNotEmpty) return host.directUrls.first;
    if (host.relayUrl?.isNotEmpty == true) return host.relayUrl!;
    return 'No URLs configured';
  }

  String _notifToolsSummary(HippoClient c) {
    final available = c.availableFiveHourQuotas;
    if (available.isEmpty) return 'Tap to pick when connected';
    final selected = <String>[];
    if (c.selectedNotificationQuotaProviders.isNotEmpty) {
      for (final id in c.selectedNotificationQuotaProviders) {
        final match = available.where((q) => q.provider == id).firstOrNull;
        if (match != null) selected.add(c.shortQuotaLabel(match));
      }
    }
    if (selected.isEmpty) {
      return available.take(2).map(c.shortQuotaLabel).join(', ');
    }
    return selected.take(2).join(', ');
  }

  Future<void> _pickNotificationTools(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => ListenableBuilder(
        listenable: client.settingsNotifier,
        builder: (ctx, _) {
          final items = client.availableFiveHourQuotas;
          return SafeArea(
            child: Padding(
              padding: HippoSpacing.p16,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: HippoSpacing.p8,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '5h Notification Tools',
                          style: Theme.of(ctx).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Select up to 2 AI tools to pin cleanly in your notification.',
                          style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                            color: Theme.of(
                              ctx,
                            ).colorScheme.onSurface.withValues(alpha: 0.65),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (items.isEmpty)
                    const ListTile(
                      title: Text(
                        'Connect and refresh Quotas tab to load 5-hour tools.',
                      ),
                    )
                  else
                    for (final q in items)
                      ListTile(
                        leading: AdapterLogo(adapterId: q.provider, size: 28),
                        title: Text(client.shortQuotaLabel(q)),
                        subtitle: Text(
                          q.remainingPercent != null
                              ? '${q.remainingPercent!.round()}% remaining'
                              : '${q.usedRequestsWindow} reqs in 5h',
                        ),
                        trailing:
                            client.selectedNotificationQuotaProviders.contains(
                              q.provider,
                            )
                            ? const Icon(Icons.check_circle)
                            : const Icon(Icons.circle_outlined),
                        onTap: () =>
                            client.toggleNotificationQuotaProvider(q.provider),
                      ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: client.settingsNotifier,
      builder: (context, _) {
        final theme = Theme.of(context);
        final host = client.pairedHost;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.88,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(
                HippoSpacing.s16,
                HippoSpacing.s16,
                HippoSpacing.s16,
                HippoSpacing.s24,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: HippoSpacing.s16),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.2,
                        ),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  Row(
                    children: [
                      Text(
                        'Settings',
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        icon: const Icon(Icons.close),
                        tooltip: 'Close',
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ],
                  ),
                  const SizedBox(height: HippoSpacing.s16),
                  _sectionHeader(theme, 'APPEARANCE'),
                  Card(
                    child: Padding(
                      padding: HippoSpacing.p16,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SegmentedButton<ThemeMode>(
                            segments: const [
                              ButtonSegment(
                                value: ThemeMode.light,
                                icon: Icon(Icons.light_mode_outlined, size: 17),
                                label: Text('White'),
                              ),
                              ButtonSegment(
                                value: ThemeMode.dark,
                                icon: Icon(Icons.dark_mode_outlined, size: 17),
                                label: Text('Dark'),
                              ),
                              ButtonSegment(
                                value: ThemeMode.system,
                                icon: Icon(
                                  Icons.brightness_auto_outlined,
                                  size: 17,
                                ),
                                label: Text('Auto'),
                              ),
                            ],
                            selected: {client.themeMode},
                            onSelectionChanged: (sel) =>
                                client.setThemeMode(sel.first),
                          ),
                          const SizedBox(height: HippoSpacing.s16),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                for (final t in HippoAccentTheme.values) ...[
                                  ChoiceChip(
                                    selected: client.accentTheme == t,
                                    avatar: CircleAvatar(
                                      backgroundColor:
                                          theme.brightness == Brightness.dark
                                          ? t.darkAccent
                                          : t.lightAccent,
                                      radius: 7,
                                    ),
                                    label: Text(t.label),
                                    onSelected: (_) => client.setAccentTheme(t),
                                  ),
                                  if (t != HippoAccentTheme.values.last)
                                    const SizedBox(width: HippoSpacing.s8),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s24),
                  _sectionHeader(theme, 'ALERTS & SECURITY'),
                  Card(
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: [
                        SwitchListTile(
                          secondary: const Icon(Icons.fingerprint),
                          title: const Text('Biometric lock'),
                          subtitle: const Text(
                            'Confirm approvals with device lock',
                          ),
                          value: client.requireBiometricApproval,
                          onChanged: client.setBiometricApproval,
                        ),
                        Divider(height: 1, color: theme.dividerColor),
                        SwitchListTile(
                          secondary: const Icon(Icons.speed_outlined),
                          title: const Text('5h quota live notification'),
                          subtitle: const Text(
                            'Show 5h odometer in notification shade',
                          ),
                          value: client.persistentFiveHourNotificationEnabled,
                          onChanged: client.setPersistentFiveHourNotification,
                        ),
                        if (client.persistentFiveHourNotificationEnabled) ...[
                          Divider(height: 1, color: theme.dividerColor),
                          ListTile(
                            leading: const Icon(Icons.checklist_rounded),
                            title: const Text('Notification tools (max 2)'),
                            subtitle: Text(
                              _notifToolsSummary(client),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: () => _pickNotificationTools(context),
                          ),
                        ],
                        Divider(height: 1, color: theme.dividerColor),
                        SwitchListTile(
                          secondary: const Icon(Icons.notifications_outlined),
                          title: const Text('Quota reset notifications'),
                          subtitle: const Text(
                            'Alert when a quota window reopens',
                          ),
                          value: client.quotaResetAlertsEnabled,
                          onChanged: client.setResetAlerts,
                        ),
                        Divider(height: 1, color: theme.dividerColor),
                        SwitchListTile(
                          key: const ValueKey(
                            'settings_auto_resume_quota_switch',
                          ),
                          secondary: const Icon(
                            Icons.play_circle_outline_rounded,
                          ),
                          title: const Text('Auto-resume on quota reset'),
                          subtitle: const Text(
                            'Auto-continue stopped tasks or run the next queued prompt when quota restores',
                          ),
                          value: client.autoResumeOnQuotaReset,
                          onChanged: client.setAutoResumeOnQuotaReset,
                        ),
                        Divider(height: 1, color: theme.dividerColor),
                        SwitchListTile(
                          secondary: const Icon(Icons.sync_rounded),
                          title: const Text('Keep alive in background'),
                          subtitle: const Text(
                            'Low-resource worker keeps connection & 5m quota updates alive',
                          ),
                          value: client.backgroundWorkerEnabled,
                          onChanged: client.setBackgroundWorker,
                        ),
                        Divider(height: 1, color: theme.dividerColor),
                        SwitchListTile(
                          secondary: const Icon(
                            Icons.notifications_active_outlined,
                          ),
                          title: const Text('Desktop task notifications'),
                          subtitle: const Text(
                            'Alert when Antigravity or OpenCode tasks finish on desktop',
                          ),
                          value: client.desktopTaskAlertsEnabled,
                          onChanged: client.setDesktopTaskAlerts,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s24),
                  _sectionHeader(theme, 'TOOLS ORDER'),
                  _buildToolOrderCard(theme),
                  const SizedBox(height: HippoSpacing.s24),
                  _sectionHeader(theme, 'CODE & FILES'),
                  Card(
                    clipBehavior: Clip.antiAlias,
                    child: Padding(
                      padding: HippoSpacing.p16,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.description_outlined, size: 22),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'File read limit',
                                      style: theme.textTheme.titleSmall
                                          ?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                    Text(
                                      client.fileReadLimitMb ==
                                              HippoClient.defaultFileReadLimitMb
                                          ? 'Default 16 MB • Max ${HippoClient.maxFileReadLimitMb} MB'
                                          : 'Custom limit • Default 16 MB',
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: theme.colorScheme.onSurface
                                                .withValues(alpha: 0.65),
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                              ActionChip(
                                key: const ValueKey(
                                  'settings_read_limit_badge',
                                ),
                                label: Text(
                                  '${client.fileReadLimitMb} MB',
                                  style: theme.textTheme.labelLarge?.copyWith(
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                onPressed: () => _editFileReadLimit(context),
                              ),
                            ],
                          ),
                          const SizedBox(height: HippoSpacing.s16),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                for (final preset in const [
                                  16,
                                  32,
                                  64,
                                  128,
                                ]) ...[
                                  ChoiceChip(
                                    selected: client.fileReadLimitMb == preset,
                                    label: Text(
                                      preset == 16
                                          ? '$preset MB (Default)'
                                          : '$preset MB',
                                    ),
                                    onSelected: (_) =>
                                        client.setFileReadLimitMb(preset),
                                  ),
                                  if (preset != 128)
                                    const SizedBox(width: HippoSpacing.s8),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: HippoSpacing.s16),
                          Row(
                            children: [
                              OutlinedButton.icon(
                                key: const ValueKey(
                                  'settings_decrease_read_limit_btn',
                                ),
                                onPressed:
                                    client.fileReadLimitMb >
                                        HippoClient.minFileReadLimitMb
                                    ? () => client.setFileReadLimitMb(
                                        client.fileReadLimitMb > 16
                                            ? client.fileReadLimitMb - 16
                                            : HippoClient.minFileReadLimitMb,
                                      )
                                    : null,
                                icon: const Icon(Icons.remove, size: 18),
                                label: const Text('Decrease'),
                              ),
                              const SizedBox(width: HippoSpacing.s8),
                              Expanded(
                                child: FilledButton.tonalIcon(
                                  key: const ValueKey(
                                    'settings_increase_read_limit_btn',
                                  ),
                                  onPressed:
                                      client.fileReadLimitMb <
                                          HippoClient.maxFileReadLimitMb
                                      ? () => client.increaseFileReadLimit(
                                          stepMb: 16,
                                        )
                                      : null,
                                  icon: const Icon(Icons.add, size: 18),
                                  label: const Text('Increase (+16 MB)'),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s24),
                  _sectionHeader(theme, 'CONNECTION'),
                  Card(
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: HippoSpacing.p16,
                          child: SegmentedButton<ConnectionMode>(
                            segments: const [
                              ButtonSegment(
                                value: ConnectionMode.direct,
                                icon: Icon(Icons.wifi_outlined, size: 17),
                                label: Text('Direct'),
                              ),
                              ButtonSegment(
                                value: ConnectionMode.relay,
                                icon: Icon(Icons.cloud_outlined, size: 17),
                                label: Text('Relay'),
                              ),
                            ],
                            selected: {client.mode},
                            onSelectionChanged: (sel) =>
                                client.switchMode(sel.first),
                          ),
                        ),
                        if (host != null) ...[
                          Divider(height: 1, color: theme.dividerColor),
                          ListTile(
                            leading: const Icon(Icons.dns_outlined),
                            title: const Text('Remote & Relay URLs'),
                            subtitle: Text(
                              _endpointSummary(client),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: () => _editEndpoints(context),
                          ),
                          Divider(height: 1, color: theme.dividerColor),
                          ListTile(
                            leading: Icon(
                              Icons.link_off,
                              color: theme.colorScheme.error,
                            ),
                            title: Text(
                              'Unpair ${host.hostName}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: theme.colorScheme.error),
                            ),
                            trailing: Icon(
                              Icons.chevron_right,
                              color: theme.colorScheme.error,
                            ),
                            onTap: () => _confirmUnpair(context),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s24),
                  _sectionHeader(theme, 'ABOUT'),
                  _AboutSettingsCard(updater: updater),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _AboutSettingsCard extends StatefulWidget {
  final AppUpdater? updater;
  const _AboutSettingsCard({this.updater});

  @override
  State<_AboutSettingsCard> createState() => _AboutSettingsCardState();
}

enum _UpdatePhase {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  needsPermission,
  error,
}

class _AboutSettingsCardState extends State<_AboutSettingsCard> {
  static const String _githubUrl = 'https://github.com/adhwaithAS/hippo';
  static const String _supportUrl = 'https://buymeacoffee.com/adhwaithas';

  AppUpdater get _updater => widget.updater ?? AppUpdater.instance;

  AppVersionInfo _installed = const AppVersionInfo(
    versionName: '2.0.0',
    buildNumber: 3,
  );
  _UpdatePhase _phase = _UpdatePhase.idle;
  AppUpdateInfo? _availableUpdate;
  String? _statusText;
  double? _downloadProgress;
  String? _cachedApkPath;

  @override
  void initState() {
    super.initState();
    _loadVersion();
  }

  Future<void> _loadVersion() async {
    final info = await _updater.getInstalledVersion();
    if (!mounted) return;
    setState(() => _installed = info);
  }

  Future<void> _checkForUpdates() async {
    if (_phase == _UpdatePhase.checking || _phase == _UpdatePhase.downloading) {
      return;
    }
    setState(() {
      _phase = _UpdatePhase.checking;
      _statusText = 'Checking GitHub Releases...';
      _downloadProgress = null;
      _availableUpdate = null;
      _cachedApkPath = null;
    });
    try {
      final installed = await _updater.getInstalledVersion();
      final policy = await _updater.fetchVersionPolicy();
      final release = policy != null
          ? policy.toAppUpdateInfo(installed.abis)
          : await _updater.fetchLatestRelease(installed: installed);
      if (!mounted) return;
      _installed = installed;
      if (release == null ||
          !isNewerVersion(installed.versionName, release.version)) {
        setState(() {
          _phase = _UpdatePhase.upToDate;
          _statusText =
              'You\'re on the latest version (${installed.displayLabel})';
        });
        return;
      }
      setState(() {
        _phase = _UpdatePhase.available;
        _availableUpdate = release;
        _statusText = 'Update available: ${release.tagName}';
      });
    } on AppUpdateException catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _UpdatePhase.error;
        _statusText = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _UpdatePhase.error;
        _statusText = 'Update check failed: $e';
      });
    }
  }

  Future<void> _installOrOpenUpdate() async {
    final initial = _availableUpdate;
    if (initial == null) return;
    var update = initial;

    if (update.apkAsset == null &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android) {
      setState(() {
        _phase = _UpdatePhase.checking;
        _statusText = 'Fetching release details...';
      });
      try {
        final resolved = await _updater.fetchLatestRelease(
          installed: _installed,
        );
        if (resolved != null) {
          update = resolved;
          _availableUpdate = resolved;
        }
      } catch (_) {}
      if (!mounted) return;
      if (update.apkAsset == null) {
        setState(() {
          _phase = _UpdatePhase.available;
          _statusText = 'Update available: ${update.tagName}';
        });
      }
    }

    final canSelfUpdateAndroid =
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        update.apkAsset != null;
    if (!canSelfUpdateAndroid) {
      await _openLink(update.releaseUrl);
      return;
    }

    if (_phase == _UpdatePhase.needsPermission && _cachedApkPath != null) {
      setState(() {
        _phase = _UpdatePhase.downloading;
        _downloadProgress = null;
        _statusText = 'Opening Android installer...';
      });
      try {
        final res = await _updater.installApkFile(_cachedApkPath!);
        if (!mounted) return;
        setState(() {
          _phase = res.needsPermission
              ? _UpdatePhase.needsPermission
              : _UpdatePhase.available;
          _statusText = res.needsPermission
              ? 'Allow installs from HippO in Settings, then tap Install again'
              : 'Installer launched for ${update.tagName}';
        });
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _phase = _UpdatePhase.error;
          _statusText = 'Could not launch installer: $e';
        });
      }
      return;
    }

    setState(() {
      _phase = _UpdatePhase.downloading;
      _downloadProgress = 0;
      _statusText = 'Starting download...';
    });
    try {
      final res = await _updater.downloadAndInstall(
        update,
        installed: _installed,
        onProgress: (fraction, status) {
          if (!mounted) return;
          setState(() {
            _downloadProgress = fraction;
            _statusText = status;
          });
        },
      );
      if (!mounted) return;
      final cacheDir = _installed.updateCacheDir;
      if (cacheDir != null) {
        _cachedApkPath = '$cacheDir/hippo-update.apk';
      }
      setState(() {
        _phase = res.needsPermission
            ? _UpdatePhase.needsPermission
            : _UpdatePhase.available;
        _downloadProgress = null;
        _statusText = res.needsPermission
            ? 'Allow installs from HippO in Settings, then tap Install'
            : 'Installer launched for ${update.tagName}';
      });
    } on AppUpdateException catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _UpdatePhase.error;
        _downloadProgress = null;
        _statusText = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _UpdatePhase.error;
        _downloadProgress = null;
        _statusText = 'Update failed: $e';
      });
    }
  }

  Future<void> _openLink(String url) async {
    final launched = await openExternalUrl(url);
    if (!launched && mounted) {
      await Clipboard.setData(ClipboardData(text: url));
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Copied link: $url')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final busy =
        _phase == _UpdatePhase.checking || _phase == _UpdatePhase.downloading;
    final update = _availableUpdate;
    final hasApkAction =
        update != null &&
        (_phase == _UpdatePhase.available ||
            _phase == _UpdatePhase.needsPermission);
    final canSelfUpdateAndroid =
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        update?.apkAsset != null;

    final subtitleText =
        _statusText ??
        'Version ${_installed.versionName} (${_installed.buildNumber})';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              ListTile(
                leading: busy
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2.2),
                      )
                    : Icon(
                        hasApkAction
                            ? Icons.download_for_offline_outlined
                            : Icons.system_update_outlined,
                        color: hasApkAction ? theme.colorScheme.primary : null,
                      ),
                title: Text(
                  hasApkAction
                      ? 'Update available (${update.tagName})'
                      : 'Check for updates',
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(subtitleText),
                    if (_phase == _UpdatePhase.downloading) ...[
                      const SizedBox(height: HippoSpacing.s8),
                      LinearProgressIndicator(value: _downloadProgress),
                    ],
                  ],
                ),
                trailing: hasApkAction
                    ? FilledButton(
                        onPressed: _installOrOpenUpdate,
                        child: Text(
                          _phase == _UpdatePhase.needsPermission
                              ? 'Install'
                              : canSelfUpdateAndroid
                              ? 'Download'
                              : 'Open',
                        ),
                      )
                    : null,
                enabled: !busy,
                onTap: busy
                    ? null
                    : hasApkAction
                    ? _installOrOpenUpdate
                    : _checkForUpdates,
              ),
              Divider(height: 1, color: theme.dividerColor),
              ListTile(
                leading: const Icon(Icons.code_rounded),
                title: const Text('GitHub'),
                subtitle: const Text('github.com/adhwaithAS/hippo'),
                trailing: const Icon(Icons.open_in_new, size: 18),
                onTap: () => _openLink(_githubUrl),
              ),
              Divider(height: 1, color: theme.dividerColor),
              ListTile(
                leading: const Icon(Icons.coffee_outlined),
                title: const Text('Support this project'),
                subtitle: const Text('Buy Me a Coffee • adhwaithas'),
                trailing: const Icon(Icons.open_in_new, size: 18),
                onTap: () => _openLink(_supportUrl),
              ),
            ],
          ),
        ),
        const SizedBox(height: HippoSpacing.s16),
        Center(
          child: Text(
            'HippO ${_installed.displayLabel} (${_installed.buildNumber})',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
            ),
          ),
        ),
      ],
    );
  }
}
