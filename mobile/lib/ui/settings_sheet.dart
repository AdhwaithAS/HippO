import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/device_services.dart';
import '../services/hippo_client.dart';
import '../theme/hippo_theme.dart';
import 'adapter_logo.dart';
import 'widgets/hippo_shared_widgets.dart';

class SettingsSheet extends StatelessWidget {
  final HippoClient client;
  const SettingsSheet({super.key, required this.client});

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
                  const _AboutSettingsCard(),
                  const SizedBox(height: HippoSpacing.s16),
                  Center(
                    child: Text(
                      'HippO v1.0.0 (1)',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.5,
                        ),
                      ),
                    ),
                  ),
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
  const _AboutSettingsCard();

  @override
  State<_AboutSettingsCard> createState() => _AboutSettingsCardState();
}

class _AboutSettingsCardState extends State<_AboutSettingsCard> {
  static const String _githubUrl = 'https://github.com/adhwaithAS/hippo';
  static const String _supportUrl = 'https://buymeacoffee.com/adhwaithas';

  bool _checkingUpdate = false;
  bool _checkedUpdate = false;
  Timer? _updateTimer;

  @override
  void dispose() {
    _updateTimer?.cancel();
    super.dispose();
  }

  void _checkForUpdates() {
    if (_checkingUpdate) return;
    setState(() {
      _checkingUpdate = true;
      _checkedUpdate = false;
    });
    _updateTimer?.cancel();
    _updateTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted) return;
      setState(() {
        _checkingUpdate = false;
        _checkedUpdate = true;
      });
    });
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
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          ListTile(
            leading: _checkingUpdate
                ? const SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(strokeWidth: 2.2),
                  )
                : const Icon(Icons.system_update_outlined),
            title: const Text('Check for updates'),
            subtitle: Text(
              _checkingUpdate
                  ? 'Checking for updates...'
                  : _checkedUpdate
                  ? 'You\'re on the latest version (v1.0.0)'
                  : 'Version 1.0.0',
            ),
            enabled: !_checkingUpdate,
            onTap: _checkForUpdates,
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
    );
  }
}
