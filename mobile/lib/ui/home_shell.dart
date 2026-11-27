import 'dart:async';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../protocol/hippo_messages.dart';
import '../services/hippo_client.dart';
import '../theme/hippo_theme.dart';
import 'adapter_logo.dart';
import 'pairing_screen.dart';
import 'settings_sheet.dart';

Future<void> _showWorkspacePicker(BuildContext context, HippoClient client) {
  return showModalBottomSheet(
    context: context,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: HippoSpacing.p16,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: HippoSpacing.p8,
              child: Text(
                'Workspace',
                style: Theme.of(ctx).textTheme.titleMedium,
              ),
            ),
            if (client.workspaces.isEmpty)
              const ListTile(title: Text('No workspaces registered yet')),
            for (final w in client.workspaces)
              ListTile(
                leading: Icon(
                  w.ideConnected ? Icons.laptop_mac : Icons.folder_outlined,
                ),
                title: Text(w.name),
                subtitle: Text(w.rootPath, overflow: TextOverflow.ellipsis),
                trailing: client.selectedWorkspaceId == w.id
                    ? const Icon(Icons.check)
                    : null,
                onTap: () {
                  client.selectWorkspace(w.id);
                  Navigator.of(ctx).pop();
                },
              ),
          ],
        ),
      ),
    ),
  );
}

class _WorkspaceChip extends StatelessWidget {
  final HippoClient client;
  const _WorkspaceChip({required this.client});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selected = client.workspaces
        .where((w) => w.id == client.selectedWorkspaceId)
        .firstOrNull;
    final label =
        selected?.name ??
        (client.workspaces.isEmpty ? 'No workspace' : 'Select workspace');

    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: () => _showWorkspacePicker(context, client),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: theme.dividerColor),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.folder_outlined, size: 15),
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 140),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium,
              ),
            ),
            const SizedBox(width: 4),
            Icon(Icons.expand_more, size: 16),
          ],
        ),
      ),
    );
  }
}

class HomeShell extends StatefulWidget {
  final HippoClient client;
  const HomeShell({super.key, required this.client});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _tab = 0;
  bool _codeShowDiff = false;

  Future<void> _openChatLink(String target) async {
    final c = widget.client;
    if (target.startsWith('http://') || target.startsWith('https://')) {
      await Clipboard.setData(ClipboardData(text: target));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Copied link: $target')),
      );
      return;
    }

    final ok = await c.openFileFromLink(target);
    if (!mounted) return;
    if (ok) {
      setState(() {
        _codeShowDiff = false;
        _tab = 2;
      });
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('File is outside registered workspaces'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final theme = Theme.of(context);
        final approvalsCount = c.pendingApprovals.length;
        final isConnected = c.status == ConnectionStatus.connected;

        return Scaffold(
          appBar: AppBar(
            title: Row(
              children: [
                Container(
                  width: HippoSpacing.s8,
                  height: HippoSpacing.s8,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: isConnected
                        ? const Color(0xFF10B981)
                        : theme.colorScheme.outline,
                  ),
                ),
                const SizedBox(width: HippoSpacing.s8),
                Text(
                  'HippO',
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (isConnected) ...[
                  const SizedBox(width: HippoSpacing.s16),
                  Expanded(child: Center(child: _WorkspaceChip(client: c))),
                ] else
                  const Spacer(),
              ],
            ),
            actions: [
              IconButton(
                icon: Icon(
                  theme.brightness == Brightness.dark
                      ? Icons.light_mode_outlined
                      : Icons.dark_mode_outlined,
                ),
                tooltip: 'Switch White / Dark mode',
                onPressed: () {
                  c.setThemeMode(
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
                    builder: (_) => SettingsSheet(client: c),
                  );
                },
              ),
            ],
            bottom: PreferredSize(
              preferredSize: const Size.fromHeight(1),
              child: Divider(height: 1, color: theme.dividerColor),
            ),
          ),
          body: isConnected
              ? Column(
                  children: [
                    if (c.statusMessage != null)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: HippoSpacing.s16,
                          vertical: HippoSpacing.s8,
                        ),
                        color: theme.colorScheme.surface,
                        child: Text(
                          c.statusMessage!,
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    Expanded(
                      child: IndexedStack(
                        index: _tab,
                        children: [
                          _QuotaTab(client: c),
                          _PromptTab(
                            client: c,
                            onOpenApprovals: () => setState(() => _tab = 3),
                            onOpenLink: _openChatLink,
                          ),
                          _CodeTab(
                            client: c,
                            showDiff: _codeShowDiff,
                            onShowDiffChanged: (v) =>
                                setState(() => _codeShowDiff = v),
                          ),
                          _ApprovalsTab(client: c),
                        ],
                      ),
                    ),
                  ],
                )
              : _DisconnectedPage(client: c),
          bottomNavigationBar: isConnected
              ? Container(
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: theme.dividerColor)),
                  ),
                  child: NavigationBar(
                    selectedIndex: _tab,
                    onDestinationSelected: (i) => setState(() => _tab = i),
                    destinations: [
                      const NavigationDestination(
                        icon: Icon(Icons.bolt_outlined),
                        selectedIcon: Icon(Icons.bolt),
                        label: 'Quotas',
                      ),
                      const NavigationDestination(
                        icon: Icon(Icons.terminal_outlined),
                        selectedIcon: Icon(Icons.terminal),
                        label: 'Prompt',
                      ),
                      const NavigationDestination(
                        icon: Icon(Icons.code_outlined),
                        selectedIcon: Icon(Icons.code),
                        label: 'Code',
                      ),
                      NavigationDestination(
                        icon: Badge(
                          isLabelVisible: approvalsCount > 0,
                          label: Text('$approvalsCount'),
                          child: const Icon(Icons.verified_user_outlined),
                        ),
                        selectedIcon: Badge(
                          isLabelVisible: approvalsCount > 0,
                          label: Text('$approvalsCount'),
                          child: const Icon(Icons.verified_user),
                        ),
                        label: 'Approve',
                      ),
                    ],
                  ),
                )
              : null,
        );
      },
    );
  }
}

class _DisconnectedPage extends StatelessWidget {
  final HippoClient client;
  const _DisconnectedPage({required this.client});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isConnecting = client.status == ConnectionStatus.connecting;
    final hostName = client.pairedHost?.hostName ?? 'workstation';
    final detail = client.statusMessage;

    return Center(
      child: SingleChildScrollView(
        padding: HippoSpacing.p24,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 80,
                  height: 80,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface,
                    shape: BoxShape.circle,
                    border: Border.all(color: theme.dividerColor),
                  ),
                  child: Center(
                    child: isConnecting
                        ? const SizedBox(
                            width: 28,
                            height: 28,
                            child: CircularProgressIndicator(strokeWidth: 2.5),
                          )
                        : Icon(
                            Icons.link_off_rounded,
                            size: 34,
                            color: theme.colorScheme.onSurface.withValues(
                              alpha: 0.75,
                            ),
                          ),
                  ),
                ),
              ),
              const SizedBox(height: HippoSpacing.s24),
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: theme.dividerColor),
                  ),
                  child: Text(
                    isConnecting ? 'CONNECTING' : '404 • CONNECTION LOST',
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.8,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: HippoSpacing.s16),
              Text(
                isConnecting ? 'Reconnecting...' : 'Not connected',
                textAlign: TextAlign.center,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
                ),
              ),
              const SizedBox(height: HippoSpacing.s8),
              Text(
                'Could not reach $hostName. Make sure `hippo.service` is running on your workstation or scan a fresh QR code.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
                  height: 1.45,
                ),
              ),
              if (detail != null && detail.trim().isNotEmpty) ...[
                const SizedBox(height: HippoSpacing.s16),
                Container(
                  padding: HippoSpacing.p16,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: theme.dividerColor),
                  ),
                  child: Text(
                    detail,
                    textAlign: TextAlign.center,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.7,
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: HippoSpacing.s24),
              FilledButton.icon(
                onPressed: isConnecting ? null : () => client.connect(),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: HippoSpacing.s16,
                    vertical: HippoSpacing.s16,
                  ),
                ),
                icon: const Icon(Icons.refresh_rounded, size: 19),
                label: Text(isConnecting ? 'Connecting...' : 'Reconnect'),
              ),
              const SizedBox(height: HippoSpacing.s8),
              OutlinedButton.icon(
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => PairingScreen(client: client),
                    ),
                  );
                },
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: HippoSpacing.s16,
                    vertical: HippoSpacing.s16,
                  ),
                ),
                icon: const Icon(Icons.qr_code_scanner_rounded, size: 19),
                label: const Text('Re-pair'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuotaTab extends StatefulWidget {
  final HippoClient client;
  const _QuotaTab({required this.client});

  @override
  State<_QuotaTab> createState() => _QuotaTabState();
}

class _QuotaTabState extends State<_QuotaTab> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  String _countdown(DateTime? resetAt) {
    if (resetAt == null) return '';
    final diff = resetAt.difference(DateTime.now());
    if (diff.isNegative) return 'Reset open';
    if (diff.inDays > 0) {
      final days = diff.inDays;
      final remHrs = diff.inHours % 24;
      return '${days}d ${remHrs}h';
    }
    final hrs = diff.inHours;
    final mins = diff.inMinutes % 60;
    final secs = diff.inSeconds % 60;
    if (hrs > 0) return '${hrs}h ${mins}m';
    return '${mins}m ${secs}s';
  }

  String _formatTokens(int tokens) {
    if (tokens >= 1000000) return '${(tokens / 1000000).toStringAsFixed(1)}M';
    if (tokens >= 1000) return '${(tokens / 1000).toStringAsFixed(1)}k';
    return '$tokens';
  }

  String _confidenceLabel(String raw) => switch (raw) {
    'exact' => 'EXACT',
    'observed' => 'OBSERVED',
    'configured' => 'LIMIT SET',
    'local_usage' => 'LOCAL LOGS',
    'ide_bridge' => 'IDE ACTIVE',
    _ => raw.toUpperCase(),
  };

  Future<void> _openSetLimitSheet() async {
    final c = widget.client;
    final options = <({String key, String label})>[
      (key: 'agy', label: 'Antigravity CLI (All)'),
      for (final m
          in c.adapters.where((a) => a.id == 'agy').expand((a) => a.models))
        (key: 'agy:${m.id}', label: 'Antigravity • ${m.label}'),
      (key: 'claude', label: 'Claude Code'),
      (key: 'codex', label: 'OpenAI Codex'),
    ];
    String provider = options.first.key;
    final reqCtrl = TextEditingController(text: '30');
    final winCtrl = TextEditingController(text: '5');

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) => SafeArea(
            child: Padding(
              padding: EdgeInsets.only(
                left: HippoSpacing.s24,
                right: HippoSpacing.s24,
                top: HippoSpacing.s24,
                bottom: MediaQuery.of(ctx).viewInsets.bottom + HippoSpacing.s24,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Configure Custom Limit',
                    style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s16),
                  DropdownButtonFormField<String>(
                    initialValue: provider,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Tool / Model',
                    ),
                    items: options
                        .map(
                          (o) => DropdownMenuItem(
                            value: o.key,
                            child: Text(
                              o.label,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) {
                      if (v != null) setModalState(() => provider = v);
                    },
                  ),
                  const SizedBox(height: HippoSpacing.s16),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: reqCtrl,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'Requests',
                          ),
                        ),
                      ),
                      const SizedBox(width: HippoSpacing.s8),
                      Expanded(
                        child: TextField(
                          controller: winCtrl,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'Window (hrs)',
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: HippoSpacing.s24),
                  Row(
                    children: [
                      OutlinedButton(
                        onPressed: () {
                          widget.client.setQuotaBudget(
                            provider: provider,
                            maxRequests: null,
                            windowHours: null,
                          );
                          Navigator.of(ctx).pop();
                        },
                        child: const Text('Clear'),
                      ),
                      const SizedBox(width: HippoSpacing.s8),
                      Expanded(
                        child: FilledButton(
                          onPressed: () {
                            final reqs = int.tryParse(reqCtrl.text.trim());
                            final hrs = int.tryParse(winCtrl.text.trim()) ?? 1;
                            if (reqs != null && reqs > 0) {
                              widget.client.setQuotaBudget(
                                provider: provider,
                                maxRequests: reqs,
                                windowHours: hrs,
                              );
                            }
                            Navigator.of(ctx).pop();
                          },
                          child: const Text('Save Limit'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  List<List<QuotaStatus>> _groupQuotas(List<QuotaStatus> quotas) {
    final groups = <String, List<QuotaStatus>>{};
    for (final q in quotas) {
      final key = _isWindowQuota(q)
          ? 'window:${_quotaTitle(q)}'
          : 'single:${q.provider}';
      groups.putIfAbsent(key, () => <QuotaStatus>[]).add(q);
    }
    return groups.values.toList();
  }

  bool _isWindowQuota(QuotaStatus q) =>
      q.displayName.endsWith(' • 5h Limit') ||
      q.displayName.endsWith(' • Weekly Limit');

  String _quotaTitle(QuotaStatus q) {
    for (final suffix in const [' • 5h Limit', ' • Weekly Limit']) {
      if (q.displayName.endsWith(suffix)) {
        return q.displayName.substring(0, q.displayName.length - suffix.length);
      }
    }
    return q.displayName;
  }

  String _windowLabel(QuotaStatus q) {
    if (q.displayName.endsWith(' • 5h Limit')) return '5h limit';
    if (q.displayName.endsWith(' • Weekly Limit')) return 'Weekly limit';
    return '';
  }

  int _windowOrder(QuotaStatus q) {
    if (q.displayName.endsWith(' • 5h Limit')) return 0;
    if (q.displayName.endsWith(' • Weekly Limit')) return 1;
    return 2;
  }

  String? _visibleSourceNote(QuotaStatus q) {
    final note = q.sourceNote
        .replaceAll(
          RegExp(r'\s*•\s*Live via agy /usage', caseSensitive: false),
          '',
        )
        .replaceAll(RegExp(r'Live via agy /usage', caseSensitive: false), '')
        .trim();
    return note.isEmpty ? null : note;
  }

  Widget _buildQuotaCard(ThemeData theme, List<QuotaStatus> items) {
    final sorted = [...items]
      ..sort((a, b) => _windowOrder(a).compareTo(_windowOrder(b)));
    final showWindowLabels = sorted.any(_isWindowQuota);
    final notes = <String>{};
    for (final q in sorted) {
      final note = _visibleSourceNote(q);
      if (note != null) notes.add(note);
    }

    return Card(
      child: Padding(
        padding: HippoSpacing.p16,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                AdapterLogo(adapterId: sorted.first.provider, size: 24),
                const SizedBox(width: HippoSpacing.s8),
                Expanded(
                  child: Text(
                    _quotaTitle(sorted.first),
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (sorted.first.confidence != 'exact') ...[
                  const SizedBox(width: HippoSpacing.s8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: HippoSpacing.s8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: theme.dividerColor),
                    ),
                    child: Text(
                      _confidenceLabel(sorted.first.confidence),
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
                ],
              ],
            ),
            for (final q in sorted) ...[
              const SizedBox(height: HippoSpacing.s16),
              _buildQuotaWindow(theme, q, showLabel: showWindowLabels),
            ],
            if (notes.isNotEmpty) ...[
              const SizedBox(height: HippoSpacing.s8),
              Text(
                notes.join('\n'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildQuotaWindow(
    ThemeData theme,
    QuotaStatus q, {
    required bool showLabel,
  }) {
    final pct = q.remainingPercent;
    final percentLabel = pct == null
        ? null
        : '${pct.toStringAsFixed(0)}% remaining';
    final hasUsage = q.usedRequestsWindow > 0 || q.estimatedTokensWindow > 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showLabel)
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                _windowLabel(q),
                style: theme.textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (percentLabel != null)
                Text(
                  percentLabel,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                ),
            ],
          ),
        if (pct != null) ...[
          const SizedBox(height: HippoSpacing.s8),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: LinearProgressIndicator(minHeight: 8, value: pct / 100),
          ),
          if (!showLabel) ...[
            const SizedBox(height: HippoSpacing.s8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  percentLabel!,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                ),
                if (q.resetAt != null)
                  Text(
                    'Resets in ${_countdown(q.resetAt)}',
                    style: theme.textTheme.bodySmall,
                  ),
              ],
            ),
          ],
        ] else if (!showLabel && q.resetAt != null) ...[
          const SizedBox(height: HippoSpacing.s8),
          Text('Resets in ${_countdown(q.resetAt)}'),
        ],
        if (showLabel && q.resetAt != null) ...[
          const SizedBox(height: HippoSpacing.s8),
          Text(
            'Resets in ${_countdown(q.resetAt)}',
            style: theme.textTheme.bodySmall,
          ),
        ],
        if (hasUsage) ...[
          const SizedBox(height: HippoSpacing.s8),
          Text(
            '${q.usedRequestsWindow} reqs • ${_formatTokens(q.estimatedTokensWindow)} tokens',
            style: theme.textTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = widget.client;
    final quotas = c.quotas;
    return RefreshIndicator(
      onRefresh: () => c.sendRpc({'type': 'get_quotas'}),
      child: ListView(
        padding: HippoSpacing.p16,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Active Tools & Quotas',
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                ),
              ),
              TextButton.icon(
                onPressed: c.status == ConnectionStatus.connected
                    ? _openSetLimitSheet
                    : null,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('Set Limit'),
              ),
            ],
          ),
          const SizedBox(height: HippoSpacing.s8),
          if (c.status != ConnectionStatus.connected)
            Card(
              child: Padding(
                padding: HippoSpacing.p24,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Not connected', style: theme.textTheme.titleMedium),
                    const SizedBox(height: HippoSpacing.s8),
                    Text(
                      'Connect to your workstation to view real session limits, usage logs, and active IDE tools.',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.7,
                        ),
                      ),
                    ),
                    const SizedBox(height: HippoSpacing.s16),
                    FilledButton(
                      onPressed: c.status == ConnectionStatus.connecting
                          ? null
                          : () => c.connect(),
                      child: Text(
                        c.status == ConnectionStatus.connecting
                            ? 'Connecting...'
                            : 'Connect Host',
                      ),
                    ),
                  ],
                ),
              ),
            )
          else if (quotas.isEmpty)
            Card(
              child: Padding(
                padding: HippoSpacing.p24,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'No quota data available',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: HippoSpacing.s8),
                    Text(
                      'No active rate limits, local session usage, or custom limits were found on your host.',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.7,
                        ),
                      ),
                    ),
                    const SizedBox(height: HippoSpacing.s16),
                    OutlinedButton(
                      onPressed: _openSetLimitSheet,
                      child: const Text('Set Custom Limit'),
                    ),
                  ],
                ),
              ),
            )
          else
            for (final group in _groupQuotas(quotas)) ...[
              _buildQuotaCard(theme, group),
              const SizedBox(height: HippoSpacing.s16),
            ],
        ],
      ),
    );
  }
}

class _PromptTab extends StatefulWidget {
  final HippoClient client;
  final VoidCallback onOpenApprovals;
  final ValueChanged<String> onOpenLink;
  const _PromptTab({
    required this.client,
    required this.onOpenApprovals,
    required this.onOpenLink,
  });

  @override
  State<_PromptTab> createState() => _PromptTabState();
}

class _PromptTabState extends State<_PromptTab> {
  final _promptCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  ApprovalMode _mode = ApprovalMode.autoSafe;
  final bool _includeIde = true;
  int _lastTurnCount = 0;

  @override
  void dispose() {
    _promptCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _pickModel() {
    final c = widget.client;
    final adapter = c.adapters
        .where((a) => a.id == c.selectedAdapterId)
        .firstOrNull;
    final availableModels = adapter?.models ?? const <ModelOption>[];

    showModalBottomSheet(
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
                child: Text(
                  'Model (${adapter?.displayName ?? c.selectedAdapterId})',
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
              ),
              ListTile(
                leading: const Icon(Icons.auto_awesome_outlined),
                title: const Text('Default (CLI setting)'),
                trailing: c.selectedModel == null
                    ? const Icon(Icons.check)
                    : null,
                onTap: () {
                  setState(() => c.selectedModel = null);
                  Navigator.of(ctx).pop();
                },
              ),
              for (final m in availableModels)
                ListTile(
                  leading: const Icon(Icons.memory_outlined),
                  title: Text(m.label),
                  subtitle: m.id != m.label ? Text(m.id) : null,
                  trailing: c.selectedModel == m.id
                      ? const Icon(Icons.check)
                      : null,
                  onTap: () {
                    setState(() => c.selectedModel = m.id);
                    Navigator.of(ctx).pop();
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _pickMode() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: HippoSpacing.p16,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: HippoSpacing.p8,
                child: Text(
                  'Safety Mode',
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
              ),
              for (final m in ApprovalMode.values)
                ListTile(
                  leading: const Icon(Icons.shield_outlined),
                  title: Text(m.label),
                  trailing: _mode == m ? const Icon(Icons.check) : null,
                  onTap: () {
                    setState(() => _mode = m);
                    Navigator.of(ctx).pop();
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _pickConversation() {
    final c = widget.client;
    c.loadConversations();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => ListenableBuilder(
        listenable: c,
        builder: (ctx, _) => SafeArea(
          child: DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.55,
            minChildSize: 0.35,
            maxChildSize: 0.85,
            builder: (ctx, scrollCtrl) => Padding(
              padding: HippoSpacing.p16,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Padding(
                        padding: HippoSpacing.p8,
                        child: Text(
                          'Conversations',
                          style: Theme.of(ctx).textTheme.titleMedium,
                        ),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: () {
                          c.startNewChat();
                          Navigator.of(ctx).pop();
                        },
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('New Chat'),
                      ),
                    ],
                  ),
                  const SizedBox(height: HippoSpacing.s8),
                  Expanded(
                    child: c.conversations.isEmpty
                        ? Center(
                            child: Text(
                              'No previous chats yet.',
                              style: Theme.of(ctx).textTheme.bodyMedium
                                  ?.copyWith(
                                    color: Theme.of(ctx).colorScheme.onSurface
                                        .withValues(alpha: 0.65),
                                  ),
                            ),
                          )
                        : ListView.separated(
                            controller: scrollCtrl,
                            itemCount: c.conversations.length,
                            separatorBuilder: (_, _) => Divider(
                              height: 1,
                              color: Theme.of(ctx).dividerColor,
                            ),
                            itemBuilder: (ctx, idx) {
                              final conv = c.conversations[idx];
                              final active = c.activeConversationId == conv.id;
                              return _wrapConversationSwipe(
                                context: context,
                                conv: conv,
                                child: ListTile(
                                  leading: AdapterLogo(
                                    adapterId: conv.adapter,
                                    size: 26,
                                  ),
                                  title: Text(
                                    conv.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    '${conv.adapter} • ${conv.messageCount} ${conv.messageCount == 1 ? 'turn' : 'turns'}',
                                  ),
                                  trailing: active
                                      ? const Icon(Icons.check)
                                      : null,
                                  onLongPress: () =>
                                      _showConversationActionsSheet(conv),
                                  onTap: () {
                                    c.loadConversation(conv.id);
                                    Navigator.of(ctx).pop();
                                  },
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _send() async {
    final text = _promptCtrl.text.trim();
    if (text.isEmpty) return;
    final c = widget.client;
    // Typing on the landing screen always begins a fresh conversation.
    if (c.promptHistory.isEmpty && c.activeConversationId != null) {
      await c.startNewChat();
    }
    await c.runPrompt(text, _mode, _includeIde);
    _promptCtrl.clear();
  }

  Widget _sectionLabel(ThemeData theme, String label) => Text(
    label,
    style: theme.textTheme.labelLarge?.copyWith(
      color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
    ),
  );

  Widget _buildAdapterDropdown(ThemeData theme) {
    final c = widget.client;
    final visibleAdapters = c.adapters.where((a) => a.available).toList();
    if (visibleAdapters.isEmpty) {
      return Text(
        'No installed AI tools found on workstation.',
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
        ),
      );
    }
    final selected =
        visibleAdapters.where((a) => a.id == c.selectedAdapterId).firstOrNull ??
        visibleAdapters.first;

    return InkWell(
      key: const ValueKey('ai_tool_selector'),
      borderRadius: BorderRadius.circular(14),
      onTap: _pickAdapter,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: HippoSpacing.s16,
          vertical: 14,
        ),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: theme.dividerColor),
        ),
        child: Row(
          children: [
            AdapterLogo(adapterId: selected.id, size: 22),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                selected.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (selected.models.isNotEmpty) ...[
              const SizedBox(width: HippoSpacing.s8),
              Text(
                '${selected.models.length} models',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
                ),
              ),
            ],
            const SizedBox(width: HippoSpacing.s8),
            Icon(
              Icons.expand_more,
              size: 20,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _editConversationTitle(ConversationSummary conv) async {
    final ctrl = TextEditingController(text: conv.title);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename Chat'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(labelText: 'Chat name'),
          onSubmitted: (_) {
            Navigator.of(ctx).pop();
            widget.client.renameConversation(conv.id, ctrl.text);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              widget.client.renameConversation(conv.id, ctrl.text);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmDeleteConversation(ConversationSummary conv) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete chat?'),
        content: Text('Delete "${conv.title}" from this workstation?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.client.deleteConversation(conv.id);
    }
  }

  Future<void> _showConversationActionsSheet(ConversationSummary conv) {
    final theme = Theme.of(context);
    return showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: HippoSpacing.p16,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: HippoSpacing.p8,
                child: Text(
                  conv.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
              ),
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('Edit name'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  _editConversationTitle(conv);
                },
              ),
              ListTile(
                leading: Icon(
                  Icons.delete_outline,
                  color: theme.colorScheme.error,
                ),
                title: Text(
                  'Delete chat',
                  style: TextStyle(color: theme.colorScheme.error),
                ),
                onTap: () {
                  Navigator.of(ctx).pop();
                  _confirmDeleteConversation(conv);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _wrapConversationSwipe({
    required BuildContext context,
    required ConversationSummary conv,
    required Widget child,
  }) {
    final theme = Theme.of(context);
    return Dismissible(
      key: ValueKey('conv_swipe_${conv.id}'),
      direction: DismissDirection.horizontal,
      dismissThresholds: const {
        DismissDirection.startToEnd: 0.25,
        DismissDirection.endToStart: 0.25,
      },
      confirmDismiss: (direction) async {
        if (direction == DismissDirection.startToEnd) {
          await _editConversationTitle(conv);
        } else if (direction == DismissDirection.endToStart) {
          await _confirmDeleteConversation(conv);
        }
        return false;
      },
      background: Container(
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: HippoSpacing.s16),
        color: theme.colorScheme.primary.withValues(alpha: 0.12),
        child: Row(
          children: [
            Icon(Icons.edit_outlined, size: 18, color: theme.colorScheme.primary),
            const SizedBox(width: HippoSpacing.s8),
            Text(
              'Edit',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
      secondaryBackground: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.symmetric(horizontal: HippoSpacing.s16),
        color: theme.colorScheme.error.withValues(alpha: 0.12),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            Text(
              'Delete',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.error,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: HippoSpacing.s8),
            Icon(Icons.delete_outline, size: 18, color: theme.colorScheme.error),
          ],
        ),
      ),
      child: child,
    );
  }

  Widget _buildConversationTile(ThemeData theme, ConversationSummary conv) {
    return _wrapConversationSwipe(
      context: context,
      conv: conv,
      child: ListTile(
        leading: AdapterLogo(adapterId: conv.adapter, size: 26),
        title: Text(conv.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          '${conv.adapter} • ${conv.messageCount} '
          '${conv.messageCount == 1 ? 'turn' : 'turns'}',
        ),
        trailing: const Icon(Icons.chevron_right),
        onLongPress: () => _showConversationActionsSheet(conv),
        onTap: () => widget.client.loadConversation(conv.id),
      ),
    );
  }

  Widget _buildLanding(ThemeData theme) {
    final c = widget.client;
    final recent = c.conversations.take(5).toList();

    return ListView(
      padding: const EdgeInsets.fromLTRB(
        HippoSpacing.s16,
        HippoSpacing.s24,
        HippoSpacing.s16,
        HippoSpacing.s16,
      ),
      children: [
        Text(
          'Start a new chat',
          style: theme.textTheme.headlineSmall?.copyWith(
            fontWeight: FontWeight.w700,
            letterSpacing: -0.4,
          ),
        ),
        const SizedBox(height: HippoSpacing.s8),
        Text(
          'Choose an AI tool or open a previous chat below.',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
            height: 1.4,
          ),
        ),
        const SizedBox(height: HippoSpacing.s24),
        _sectionLabel(theme, 'AI TOOL'),
        const SizedBox(height: HippoSpacing.s8),
        if (c.adapters.isEmpty)
          Text(
            'Connect to your workstation to load AI tools.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
            ),
          )
        else
          _buildAdapterDropdown(theme),
        const SizedBox(height: HippoSpacing.s24),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            _sectionLabel(theme, 'PREVIOUS CHATS'),
            if (c.conversations.length > recent.length)
              TextButton(
                onPressed: _pickConversation,
                child: const Text('View all'),
              ),
          ],
        ),
        const SizedBox(height: HippoSpacing.s8),
        if (recent.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: HippoSpacing.s8),
            child: Row(
              children: [
                Icon(
                  Icons.chat_bubble_outline,
                  size: 18,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.45),
                ),
                const SizedBox(width: HippoSpacing.s8),
                Expanded(
                  child: Text(
                    'No previous chats yet.',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.65,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          )
        else
          Card(
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (var i = 0; i < recent.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: theme.dividerColor),
                  _buildConversationTile(theme, recent[i]),
                ],
              ],
            ),
          ),
      ],
    );
  }

  String _adapterLabel(HippoClient c, String id) {
    for (final a in c.adapters) {
      if (a.id == id) return a.displayName;
    }
    return id;
  }

  void _pickAdapter() {
    final c = widget.client;
    final visibleAdapters = c.adapters.where((a) => a.available).toList();
    if (visibleAdapters.isEmpty) return;
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: HippoSpacing.p16,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: HippoSpacing.p8,
                child: Text(
                  'AI Tool',
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
              ),
              for (final a in visibleAdapters)
                ListTile(
                  leading: AdapterLogo(adapterId: a.id, size: 28),
                  title: Text(a.displayName),
                  subtitle: a.models.isNotEmpty
                      ? Text('${a.models.length} models available')
                      : null,
                  trailing: c.selectedAdapterId == a.id
                      ? const Icon(Icons.check)
                      : null,
                  onTap: () {
                    setState(() {
                      c.selectedAdapterId = a.id;
                      c.selectedModel = null;
                    });
                    Navigator.of(ctx).pop();
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTurnStatusBadge(ThemeData theme, String status) {
    final isRunning = status == 'running';
    final isApproval = status == 'waiting_approval';
    final isFailed = status == 'failed' || status == 'error';
    final label = switch (status) {
      'running' => 'Running',
      'waiting_approval' => 'Approval',
      'completed' => 'Done',
      'cancelled' => 'Stopped',
      _ => status,
    };
    final color = isApproval
        ? Colors.amber
        : isFailed
        ? theme.colorScheme.error
        : isRunning
        ? theme.colorScheme.primary
        : theme.colorScheme.onSurface.withValues(alpha: 0.55);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    final theme = Theme.of(context);
    final selectedWs = c.workspaces
        .where((w) => w.id == c.selectedWorkspaceId)
        .firstOrNull;
    final isBusy =
        c.activeJobStatus == 'running' ||
        c.activeJobStatus == 'waiting_approval';
    final showLanding = c.promptHistory.isEmpty;

    if (c.promptHistory.length != _lastTurnCount) {
      _lastTurnCount = c.promptHistory.length;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollCtrl.hasClients) {
          _scrollCtrl.animateTo(
            _scrollCtrl.position.maxScrollExtent,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
          );
        }
      });
    }

    return Column(
      children: [
        SizedBox(
          height: 48,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(
              horizontal: HippoSpacing.s16,
              vertical: HippoSpacing.s8,
            ),
            children: [
              if (!showLanding) ...[
                _PillChip(
                  icon: Icons.arrow_back,
                  label: 'Back',
                  onTap: () => c.startNewChat(),
                ),
                const SizedBox(width: HippoSpacing.s8),
              ],
              _PillChip(
                icon: Icons.auto_awesome_outlined,
                label: c.selectedModelLabel ?? 'Default model',
                onTap: _pickModel,
              ),
              const SizedBox(width: HippoSpacing.s8),
              _PillChip(
                icon: Icons.shield_outlined,
                label: _mode.label,
                onTap: _pickMode,
              ),
            ],
          ),
        ),
        Expanded(
          child: c.promptHistory.isEmpty
              ? _buildLanding(theme)
              : ListView.separated(
                  controller: _scrollCtrl,
                  padding: const EdgeInsets.fromLTRB(
                    HippoSpacing.s16,
                    HippoSpacing.s8,
                    HippoSpacing.s16,
                    HippoSpacing.s24,
                  ),
                  itemCount: c.promptHistory.length,
                  separatorBuilder: (_, _) =>
                      const SizedBox(height: HippoSpacing.s24),
                  itemBuilder: (context, i) {
                    final turn = c.promptHistory[i];
                    final textOut = turn.output.toString();
                    final maxBubbleWidth =
                        MediaQuery.of(context).size.width * 0.82;
                    final turnBusy =
                        turn.status == 'running' ||
                        turn.status == 'waiting_approval';
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Align(
                          alignment: Alignment.centerRight,
                          child: Container(
                            constraints: BoxConstraints(
                              maxWidth: maxBubbleWidth,
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: HippoSpacing.s16,
                              vertical: 12,
                            ),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.primary.withValues(
                                alpha: 0.11,
                              ),
                              borderRadius: const BorderRadius.only(
                                topLeft: Radius.circular(20),
                                topRight: Radius.circular(20),
                                bottomLeft: Radius.circular(20),
                                bottomRight: Radius.circular(4),
                              ),
                            ),
                            child: Text(
                              turn.prompt,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                height: 1.4,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: HippoSpacing.s16),
                        Row(
                          children: [
                            AdapterLogo(adapterId: turn.adapter, size: 24),
                            const SizedBox(width: HippoSpacing.s8),
                            Expanded(
                              child: Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      [
                                        _adapterLabel(c, turn.adapter),
                                        if (turn.model != null) turn.model!,
                                      ].join(' • '),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.labelLarge
                                          ?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ),
                                  const SizedBox(width: HippoSpacing.s8),
                                  _buildTurnStatusBadge(theme, turn.status),
                                ],
                              ),
                            ),
                            if (textOut.isNotEmpty)
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                iconSize: 16,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 28,
                                  minHeight: 28,
                                ),
                                tooltip: 'Copy output',
                                onPressed: () {
                                  Clipboard.setData(
                                    ClipboardData(text: textOut),
                                  );
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('Copied output'),
                                    ),
                                  );
                                },
                                icon: const Icon(Icons.copy_outlined),
                              ),
                          ],
                        ),
                        if (turn.tools.isNotEmpty) ...[
                          const SizedBox(height: HippoSpacing.s8),
                          Padding(
                            padding: const EdgeInsets.only(left: 32),
                            child: Wrap(
                              spacing: HippoSpacing.s8,
                              runSpacing: HippoSpacing.s8,
                              children: turn.tools
                                  .map(
                                    (t) => Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color: theme.colorScheme.surface,
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                          color: theme.dividerColor,
                                        ),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.terminal_outlined,
                                            size: 12,
                                            color: theme.colorScheme.onSurface
                                                .withValues(alpha: 0.65),
                                          ),
                                          const SizedBox(width: 5),
                                          Text(
                                            t,
                                            style: theme.textTheme.labelSmall,
                                          ),
                                        ],
                                      ),
                                    ),
                                  )
                                  .toList(),
                            ),
                          ),
                        ],
                        const SizedBox(height: HippoSpacing.s8),
                        Padding(
                          padding: const EdgeInsets.only(left: 32),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (textOut.isEmpty && turnBusy) ...[
                                const LinearProgressIndicator(minHeight: 2),
                                const SizedBox(height: HippoSpacing.s8),
                                Text(
                                  turn.status == 'waiting_approval'
                                      ? 'Waiting for approval...'
                                      : 'Thinking & streaming response...',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurface
                                        .withValues(alpha: 0.65),
                                  ),
                                ),
                              ] else
                                _MarkdownMessageBody(
                                  text: textOut.isNotEmpty
                                      ? textOut
                                      : 'Completed (${turn.status}) with no text output.',
                                  onLinkTap: widget.onOpenLink,
                                ),
                              if (turn.status == 'waiting_approval') ...[
                                const SizedBox(height: HippoSpacing.s16),
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: FilledButton.tonalIcon(
                                    onPressed: widget.onOpenApprovals,
                                    icon: const Icon(
                                      Icons.verified_user_outlined,
                                      size: 18,
                                    ),
                                    label: const Text('Review Approval'),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              HippoSpacing.s16,
              HippoSpacing.s8,
              HippoSpacing.s16,
              HippoSpacing.s16,
            ),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: HippoSpacing.s8,
                vertical: 6,
              ),
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                borderRadius: BorderRadius.circular(26),
                border: Border.all(color: theme.dividerColor),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _promptCtrl,
                      minLines: 1,
                      maxLines: 5,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: InputDecoration(
                        hintText:
                            'Message ${_adapterLabel(c, c.selectedAdapterId)}...',
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: HippoSpacing.s16,
                          vertical: 10,
                        ),
                      ),
                    ),
                  ),
                  if (isBusy) ...[
                    IconButton.filledTonal(
                      icon: const Icon(Icons.stop_rounded, size: 20),
                      tooltip: 'Stop',
                      onPressed: () => c.cancelActiveJob(),
                    ),
                    const SizedBox(width: 4),
                  ],
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _promptCtrl,
                    builder: (context, val, _) {
                      final canSend =
                          selectedWs != null && val.text.trim().isNotEmpty;
                      return IconButton.filled(
                        icon: const Icon(Icons.arrow_upward_rounded, size: 20),
                        tooltip: 'Send',
                        onPressed: canSend ? () => _send() : null,
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _MarkdownMessageBody extends StatefulWidget {
  final String text;
  final ValueChanged<String> onLinkTap;

  const _MarkdownMessageBody({
    required this.text,
    required this.onLinkTap,
  });

  @override
  State<_MarkdownMessageBody> createState() => _MarkdownMessageBodyState();
}

class _MarkdownMessageBodyState extends State<_MarkdownMessageBody> {
  final List<TapGestureRecognizer> _recognizers = [];

  @override
  void dispose() {
    _clearRecognizers();
    super.dispose();
  }

  void _clearRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  TapGestureRecognizer _makeRecognizer(String target) {
    final rec = TapGestureRecognizer()..onTap = () => widget.onLinkTap(target);
    _recognizers.add(rec);
    return rec;
  }

  List<InlineSpan> _parseInline(
    String input,
    TextStyle baseStyle,
    ThemeData theme,
  ) {
    final spans = <InlineSpan>[];
    var i = 0;
    final buf = StringBuffer();

    void flushBuf() {
      if (buf.isNotEmpty) {
        spans.add(TextSpan(text: buf.toString(), style: baseStyle));
        buf.clear();
      }
    }

    while (i < input.length) {
      // 1. Markdown link: [label](url) with balanced parentheses in url.
      if (input[i] == '[') {
        final closeBracket = input.indexOf(']', i + 1);
        if (closeBracket != -1 &&
            closeBracket + 1 < input.length &&
            input[closeBracket + 1] == '(') {
          var depth = 1;
          var j = closeBracket + 2;
          while (j < input.length && depth > 0) {
            if (input[j] == '(') {
              depth++;
            } else if (input[j] == ')') {
              depth--;
            }
            if (depth > 0) j++;
          }
          if (depth == 0) {
            final label = input.substring(i + 1, closeBracket);
            final target = input.substring(closeBracket + 2, j).trim();
            final isWebUrl =
                target.startsWith('http://') || target.startsWith('https://');
            flushBuf();
            if (isWebUrl) {
              spans.add(
                TextSpan(
                  text: label,
                  style: baseStyle.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.w600,
                    decoration: TextDecoration.underline,
                    decorationColor: theme.colorScheme.primary.withValues(
                      alpha: 0.55,
                    ),
                  ),
                  recognizer: _makeRecognizer(target),
                ),
              );
            } else {
              spans.add(
                WidgetSpan(
                  alignment: PlaceholderAlignment.middle,
                  child: Material(
                    color: theme.colorScheme.primary.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(6),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => widget.onLinkTap(target),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.description_outlined,
                              size: 13,
                              color: theme.colorScheme.primary,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              label,
                              style: baseStyle.copyWith(
                                color: theme.colorScheme.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              );
            }
            i = j + 1;
            continue;
          }
        }
      }

      // 2. Inline code: `code`
      if (input[i] == '`') {
        final endTick = input.indexOf('`', i + 1);
        if (endTick != -1) {
          flushBuf();
          spans.add(
            TextSpan(
              text: ' ${input.substring(i + 1, endTick)} ',
              style: baseStyle.copyWith(
                fontFamily: 'monospace',
                fontSize: (baseStyle.fontSize ?? 14) - 1,
                backgroundColor: theme.colorScheme.onSurface.withValues(
                  alpha: 0.08,
                ),
              ),
            ),
          );
          i = endTick + 1;
          continue;
        }
      }

      // 3. Bold: **text**
      if (input.startsWith('**', i)) {
        final endBold = input.indexOf('**', i + 2);
        if (endBold != -1) {
          flushBuf();
          spans.addAll(
            _parseInline(
              input.substring(i + 2, endBold),
              baseStyle.copyWith(fontWeight: FontWeight.w700),
              theme,
            ),
          );
          i = endBold + 2;
          continue;
        }
      }

      // 4. Italic: *text* (non-space right after *)
      if (input[i] == '*' &&
          i + 1 < input.length &&
          input[i + 1] != ' ' &&
          input[i + 1] != '*') {
        final endItalic = input.indexOf('*', i + 1);
        if (endItalic != -1 && endItalic > i + 1) {
          flushBuf();
          spans.addAll(
            _parseInline(
              input.substring(i + 1, endItalic),
              baseStyle.copyWith(fontStyle: FontStyle.italic),
              theme,
            ),
          );
          i = endItalic + 1;
          continue;
        }
      }

      buf.write(input[i]);
      i++;
    }
    flushBuf();
    return spans;
  }

  List<_MdBlock> _parseBlocks(String raw) {
    final lines = raw.replaceAll('\r\n', '\n').split('\n');
    final blocks = <_MdBlock>[];
    final paraBuf = <String>[];

    void flushPara() {
      if (paraBuf.isEmpty) return;
      blocks.add(_MdBlock.paragraph(paraBuf.join('\n')));
      paraBuf.clear();
    }

    var i = 0;
    while (i < lines.length) {
      final line = lines[i];
      final trimmed = line.trimLeft();

      if (trimmed.startsWith('```')) {
        flushPara();
        final lang = trimmed.substring(3).trim();
        final codeLines = <String>[];
        i++;
        while (i < lines.length && !lines[i].trimLeft().startsWith('```')) {
          codeLines.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        blocks.add(_MdBlock.code(codeLines.join('\n'), lang));
        continue;
      }

      if (trimmed.isEmpty) {
        flushPara();
        i++;
        continue;
      }

      final headingMatch = RegExp(r'^(#{1,3})\s+(.*)$').firstMatch(trimmed);
      if (headingMatch != null) {
        flushPara();
        blocks.add(
          _MdBlock.heading(
            headingMatch.group(2)!,
            headingMatch.group(1)!.length,
          ),
        );
        i++;
        continue;
      }

      if (trimmed.startsWith('- ') || trimmed.startsWith('* ')) {
        flushPara();
        blocks.add(_MdBlock.listItem('•', trimmed.substring(2)));
        i++;
        continue;
      }

      final numMatch = RegExp(r'^(\d+\.)\s+(.*)$').firstMatch(trimmed);
      if (numMatch != null) {
        flushPara();
        blocks.add(_MdBlock.listItem(numMatch.group(1)!, numMatch.group(2)!));
        i++;
        continue;
      }

      paraBuf.add(line);
      i++;
    }
    flushPara();
    return blocks;
  }

  @override
  Widget build(BuildContext context) {
    _clearRecognizers();
    final theme = Theme.of(context);
    final bodyStyle =
        theme.textTheme.bodyMedium?.copyWith(height: 1.55) ??
        const TextStyle(fontSize: 14, height: 1.55);
    final blocks = _parseBlocks(widget.text);

    return SelectionArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < blocks.length; i++) ...[
            if (i > 0)
              SizedBox(
                height:
                    blocks[i].isListItem && blocks[i - 1].isListItem ? 4 : 10,
              ),
            _buildBlock(blocks[i], bodyStyle, theme),
          ],
        ],
      ),
    );
  }

  Widget _buildBlock(_MdBlock b, TextStyle bodyStyle, ThemeData theme) {
    if (b.kind == _MdBlockKind.code) {
      return Container(
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: theme.dividerColor),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 6, 4),
              child: Row(
                children: [
                  Text(
                    b.lang.isEmpty ? 'code' : b.lang,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.copy_outlined, size: 15),
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    padding: EdgeInsets.zero,
                    tooltip: 'Copy code',
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: b.text));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Copied code')),
                      );
                    },
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: theme.dividerColor),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(12),
              child: SelectableText(
                b.text,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12.5,
                  height: 1.45,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (b.kind == _MdBlockKind.heading) {
      final style = (b.headingLevel == 1
              ? theme.textTheme.titleMedium
              : theme.textTheme.titleSmall)
          ?.copyWith(fontWeight: FontWeight.w700, height: 1.4) ??
          bodyStyle.copyWith(fontWeight: FontWeight.w700);
      return Text.rich(
        TextSpan(children: _parseInline(b.text, style, theme)),
      );
    }

    if (b.kind == _MdBlockKind.listItem) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: HippoSpacing.s8),
            child: Text(
              b.marker,
              style: bodyStyle.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          Expanded(
            child: Text.rich(
              TextSpan(children: _parseInline(b.text, bodyStyle, theme)),
            ),
          ),
        ],
      );
    }

    return Text.rich(
      TextSpan(children: _parseInline(b.text, bodyStyle, theme)),
    );
  }
}

enum _MdBlockKind { paragraph, heading, listItem, code }

class _MdBlock {
  final _MdBlockKind kind;
  final String text;
  final String marker;
  final String lang;
  final int headingLevel;

  bool get isListItem => kind == _MdBlockKind.listItem;

  const _MdBlock._({
    required this.kind,
    required this.text,
    this.marker = '',
    this.lang = '',
    this.headingLevel = 0,
  });

  factory _MdBlock.paragraph(String text) =>
      _MdBlock._(kind: _MdBlockKind.paragraph, text: text);

  factory _MdBlock.heading(String text, int level) =>
      _MdBlock._(kind: _MdBlockKind.heading, text: text, headingLevel: level);

  factory _MdBlock.listItem(String marker, String text) =>
      _MdBlock._(kind: _MdBlockKind.listItem, text: text, marker: marker);

  factory _MdBlock.code(String text, String lang) =>
      _MdBlock._(kind: _MdBlockKind.code, text: text, lang: lang);
}

class _PillChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _PillChip({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: HippoSpacing.s16 / 1.3,
          vertical: 6,
        ),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: theme.dividerColor),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15),
            const SizedBox(width: HippoSpacing.s8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CodeTab extends StatefulWidget {
  final HippoClient client;
  final bool showDiff;
  final ValueChanged<bool> onShowDiffChanged;
  const _CodeTab({
    required this.client,
    required this.showDiff,
    required this.onShowDiffChanged,
  });

  @override
  State<_CodeTab> createState() => _CodeTabState();
}

class _CodeTabState extends State<_CodeTab> {
  final _editCtrl = TextEditingController();
  String? _loadedSha;

  @override
  void dispose() {
    _editCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    final theme = Theme.of(context);
    final file = c.openFile;
    if (file != null && _loadedSha != file.sha256) {
      _loadedSha = file.sha256;
      _editCtrl.text = file.content;
    }

    return Padding(
      padding: HippoSpacing.p16,
      child: Column(
        children: [
          Row(
            children: [
              OutlinedButton.icon(
                icon: const Icon(Icons.folder_outlined, size: 18),
                label: Text(
                  c.currentTreePath.isEmpty ? 'Root' : c.currentTreePath,
                ),
                onPressed: () {
                  widget.onShowDiffChanged(false);
                  c.openFile = null;
                  _loadedSha = null;
                  c.loadTree('');
                },
              ),
              const Spacer(),
              SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: false, label: Text('Files')),
                  ButtonSegment(value: true, label: Text('Diff')),
                ],
                selected: {widget.showDiff},
                onSelectionChanged: (s) {
                  widget.onShowDiffChanged(s.first);
                  if (s.first) c.loadDiff();
                },
              ),
            ],
          ),
          const SizedBox(height: HippoSpacing.s16),
          if (widget.showDiff)
            Expanded(
              child: Container(
                width: double.infinity,
                padding: HippoSpacing.p16,
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: theme.dividerColor),
                ),
                child: SingleChildScrollView(
                  child: SelectableText(
                    (c.currentDiff == null || c.currentDiff!.isEmpty)
                        ? 'Clean working tree.'
                        : c.currentDiff!,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                  ),
                ),
              ),
            )
          else if (file != null)
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          file.path,
                          style: theme.textTheme.titleSmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (file.dirtyInIde) ...[
                        const Chip(label: Text('Unsaved in IDE')),
                        const SizedBox(width: HippoSpacing.s8),
                      ],
                      IconButton(
                        icon: const Icon(Icons.save_outlined),
                        tooltip: 'Save edit',
                        onPressed: () => c.saveOpenFile(_editCtrl.text),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () {
                          c.openFile = null;
                          _loadedSha = null;
                          setState(() {});
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: HippoSpacing.s8),
                  Expanded(
                    child: TextField(
                      controller: _editCtrl,
                      maxLines: null,
                      expands: true,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            )
          else
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: theme.dividerColor),
                ),
                child: ListView.separated(
                  itemCount: c.currentEntries.length,
                  separatorBuilder: (_, _) =>
                      Divider(height: 1, color: theme.dividerColor),
                  itemBuilder: (context, i) {
                    final entry = c.currentEntries[i];
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: HippoSpacing.s16,
                        vertical: 0,
                      ),
                      leading: Icon(
                        entry.isDir
                            ? Icons.folder_outlined
                            : Icons.description_outlined,
                        size: 20,
                      ),
                      title: Text(entry.name),
                      onTap: () {
                        if (entry.isDir) {
                          c.loadTree(entry.path);
                        } else {
                          c.readFile(entry.path);
                        }
                      },
                    );
                  },
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ApprovalsTab extends StatelessWidget {
  final HippoClient client;
  const _ApprovalsTab({required this.client});

  @override
  Widget build(BuildContext context) {
    final items = client.pendingApprovals;
    if (items.isEmpty) {
      return const Center(child: Text('No pending approvals.'));
    }
    return ListView.separated(
      padding: HippoSpacing.p16,
      itemCount: items.length,
      separatorBuilder: (_, _) => const SizedBox(height: HippoSpacing.s16),
      itemBuilder: (context, i) {
        final item = items[i];
        return Card(
          child: Padding(
            padding: HippoSpacing.p16,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: HippoSpacing.s8),
                SelectableText(
                  item.commandOrDiff,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
                const SizedBox(height: HippoSpacing.s16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    OutlinedButton(
                      onPressed: () => client.decideApproval(item, false),
                      child: const Text('Reject'),
                    ),
                    const SizedBox(width: HippoSpacing.s8),
                    FilledButton(
                      onPressed: () => client.decideApproval(item, true),
                      child: const Text('Approve'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
