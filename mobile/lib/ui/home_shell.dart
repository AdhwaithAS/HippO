import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../protocol/hippo_messages.dart';
import '../services/device_services.dart';
import '../services/hippo_client.dart';
import '../theme/hippo_theme.dart';
import 'adapter_logo.dart';
import 'pairing_screen.dart';
import 'widgets/approval_overlay.dart';
import 'widgets/browser_tab.dart';
import 'widgets/code_viewer.dart';
import 'widgets/hippo_shared_widgets.dart';
import 'widgets/markdown_message_body.dart';

Future<void> _showWorkspacePicker(BuildContext context, HippoClient client) {
  return showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (ctx) {
      final workspaces = client.orderedWorkspaces;
      final screenHeight = MediaQuery.sizeOf(ctx).height;
      return ConstrainedBox(
        constraints: BoxConstraints(maxHeight: screenHeight * 0.75),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                HippoSpacing.s24,
                HippoSpacing.s8,
                HippoSpacing.s24,
                HippoSpacing.s8,
              ),
              child: Text(
                'Workspace',
                style: Theme.of(ctx).textTheme.titleMedium,
              ),
            ),
            if (workspaces.isEmpty)
              const ListTile(title: Text('No workspaces registered yet'))
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: HippoSpacing.s8),
                  itemCount: workspaces.length,
                  itemBuilder: (context, index) {
                    final w = workspaces[index];
                    return ListTile(
                      leading: Icon(
                        w.ideConnected
                            ? Icons.laptop_mac
                            : Icons.folder_outlined,
                      ),
                      title: Text(
                        w.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        w.rootPath,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: client.selectedWorkspaceId == w.id
                          ? const Icon(Icons.check)
                          : null,
                      onTap: () {
                        client.selectWorkspace(w.id);
                        Navigator.of(ctx).pop();
                      },
                    );
                  },
                ),
              ),
          ],
        ),
      );
    },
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
        (client.workspaces.isEmpty
            ? (client.workspacesLoading ? 'Loading...' : 'No workspace')
            : 'Select workspace');

    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 200.0;
        if (available < 24) {
          return const SizedBox.shrink();
        }
        final compact = available < 90;
        final showFolder = available >= 90;
        final showChevron = available >= 52;
        final maxChipWidth = math.min(200.0, available);
        return ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxChipWidth),
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: () => _showWorkspacePicker(context, client),
            child: Container(
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 7 : 10,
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
                  if (showFolder) ...[
                    const Icon(Icons.folder_outlined, size: 15),
                    const SizedBox(width: 6),
                  ],
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                      style: theme.textTheme.labelMedium,
                    ),
                  ),
                  if (showChevron) ...[
                    const SizedBox(width: 4),
                    const Icon(Icons.expand_more, size: 16),
                  ],
                ],
              ),
            ),
          ),
        );
      },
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
  final GlobalKey<ApprovalOverlayState> _approvalOverlayKey =
      GlobalKey<ApprovalOverlayState>();

  Future<void> _openChatLink(String target) async {
    final c = widget.client;
    if (target.startsWith('http://') || target.startsWith('https://')) {
      await Clipboard.setData(ClipboardData(text: target));
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Copied link: $target')));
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
        const SnackBar(content: Text('File is outside registered workspaces')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    return ListenableBuilder(
      listenable: c.connectionNotifier,
      builder: (context, _) {
        final theme = Theme.of(context);
        final isConnected = c.status == ConnectionStatus.connected;

        final scaffold = Scaffold(
          appBar: AppBar(
            titleSpacing: 12,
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
                  const SizedBox(width: 10),
                  Expanded(
                    child: Align(
                      alignment: Alignment.center,
                      child: _WorkspaceChip(client: c),
                    ),
                  ),
                ] else
                  const Spacer(),
              ],
            ),
            actions: [HippoAppBarActions(client: c)],
            bottom: PreferredSize(
              preferredSize: const Size.fromHeight(1),
              child: Divider(height: 1, color: theme.dividerColor),
            ),
          ),
          body: isConnected
              ? Stack(
                  children: [
                    Column(
                      children: [
                        if (c.statusMessage != null)
                          HippoStatusBanner(
                            message: c.statusMessage!,
                            isError: c.statusIsError,
                            onDismiss: c.clearStatusMessage,
                          ),
                        Expanded(
                          child: IndexedStack(
                            index: _tab,
                            children: [
                              _QuotaTab(client: c),
                              _PromptTab(
                                client: c,
                                onOpenApprovals: () =>
                                    _approvalOverlayKey.currentState?.expand(),
                                onOpenLink: _openChatLink,
                              ),
                              CodeTabWorkspace(
                                client: c,
                                showDiff: _codeShowDiff,
                                onShowDiffChanged: (v) =>
                                    setState(() => _codeShowDiff = v),
                              ),
                              BrowserTab(client: c),
                            ],
                          ),
                        ),
                      ],
                    ),
                    ApprovalOverlay(key: _approvalOverlayKey, client: c),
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
                    onDestinationSelected: (i) {
                      if (i == _tab) return;
                      HapticFeedback.selectionClick();
                      setState(() => _tab = i);
                    },
                    destinations: const [
                      NavigationDestination(
                        icon: Icon(Icons.bolt_outlined),
                        selectedIcon: Icon(Icons.bolt),
                        label: 'Quotas',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.terminal_outlined),
                        selectedIcon: Icon(Icons.terminal),
                        label: 'Prompt',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.code_outlined),
                        selectedIcon: Icon(Icons.code),
                        label: 'Code',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.public_outlined),
                        selectedIcon: Icon(Icons.public),
                        label: 'Browser',
                      ),
                    ],
                  ),
                )
              : null,
        );

        return ListenableBuilder(
          listenable: c.chatNotifier,
          child: scaffold,
          builder: (context, child) {
            final inIndividualChat =
                isConnected && _tab == 1 && c.promptHistory.isNotEmpty;
            return PopScope(
              canPop: !inIndividualChat,
              onPopInvokedWithResult: (didPop, _) {
                if (didPop || !inIndividualChat) return;
                unawaited(c.startNewChat());
              },
              child: child!,
            );
          },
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
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.65,
                      ),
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
                InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => showHippoErrorDialog(
                    context,
                    title: 'Connection error',
                    message: detail,
                  ),
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(
                      HippoSpacing.s16,
                      12,
                      HippoSpacing.s8,
                      12,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.error.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: theme.colorScheme.error.withValues(alpha: 0.3),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.error_outline_rounded,
                          size: 18,
                          color: theme.colorScheme.error,
                        ),
                        const SizedBox(width: HippoSpacing.s8),
                        Expanded(
                          child: Text(
                            detail,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontFamily: 'monospace',
                              color: theme.colorScheme.onSurface.withValues(
                                alpha: 0.85,
                              ),
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.copy_rounded, size: 16),
                          tooltip: 'Copy error',
                          visualDensity: VisualDensity.compact,
                          onPressed: () async {
                            await Clipboard.setData(
                              ClipboardData(text: detail),
                            );
                            if (!context.mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Copied error')),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: HippoSpacing.s24),
              FilledButton.icon(
                onPressed: () => client.connect(),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: HippoSpacing.s16,
                    vertical: HippoSpacing.s16,
                  ),
                ),
                icon: const Icon(Icons.refresh_rounded, size: 19),
                label: Text(isConnecting ? 'Retry now' : 'Reconnect'),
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

class _CountdownText extends StatefulWidget {
  final DateTime resetAt;
  final TextStyle? style;
  const _CountdownText({required this.resetAt, this.style});

  @override
  State<_CountdownText> createState() => _CountdownTextState();
}

class _CountdownTextState extends State<_CountdownText> {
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

  String _countdown(DateTime resetAt) {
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

  @override
  Widget build(BuildContext context) {
    return Text('Resets in ${_countdown(widget.resetAt)}', style: widget.style);
  }
}

class _QuotaTabState extends State<_QuotaTab> {
  static final _liveNoteBulletRe = RegExp(
    r'\s*•\s*Live via agy /usage',
    caseSensitive: false,
  );
  static final _liveNoteRe = RegExp(
    r'Live via agy /usage',
    caseSensitive: false,
  );

  bool _opencodeModelsExpanded = false;
  final Set<String> _expandedOpencodeModels = {};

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
      (key: 'claude-desktop', label: 'Claude Desktop'),
      (key: 'codex', label: 'OpenAI Codex'),
      (key: 'opencode', label: 'OpenCode'),
      for (final m
          in c.adapters
              .where((a) => a.id == 'opencode')
              .expand((a) => a.models))
        (key: 'opencode:${m.id}', label: 'OpenCode • ${m.label}'),
    ];
    String provider = options.first.key;
    final reqCtrl = TextEditingController(text: '30');
    final winCtrl = TextEditingController(text: '5');
    String labelForKey(String k) => options
        .firstWhere((o) => o.key == k, orElse: () => options.first)
        .label;

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final theme = Theme.of(ctx);
            final currentReqs = int.tryParse(reqCtrl.text.trim());
            final currentHrs = int.tryParse(winCtrl.text.trim());
            final canSave = currentReqs != null && currentReqs > 0;

            return SingleChildScrollView(
              padding: EdgeInsets.only(
                left: HippoSpacing.s24,
                right: HippoSpacing.s24,
                top: HippoSpacing.s8,
                bottom: MediaQuery.of(ctx).viewInsets.bottom + HippoSpacing.s24,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primary.withValues(
                            alpha: 0.12,
                          ),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          Icons.tune_rounded,
                          size: 20,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Set Quota Limit',
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              'Rolling request budget per tool or model',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurface.withValues(
                                  alpha: 0.65,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: HippoSpacing.s16),
                  Text(
                    'Tool / Model',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                    ),
                  ),
                  const SizedBox(height: 6),
                  InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () async {
                      final picked = await showModalBottomSheet<String>(
                        context: ctx,
                        useSafeArea: true,
                        showDragHandle: true,
                        builder: (pickCtx) => SafeArea(
                          child: ListView(
                            shrinkWrap: true,
                            padding: const EdgeInsets.fromLTRB(
                              HippoSpacing.s16,
                              0,
                              HippoSpacing.s16,
                              HippoSpacing.s16,
                            ),
                            children: [
                              Padding(
                                padding: HippoSpacing.p8,
                                child: Text(
                                  'Select Tool or Model',
                                  style: Theme.of(pickCtx).textTheme.titleMedium
                                      ?.copyWith(fontWeight: FontWeight.w700),
                                ),
                              ),
                              for (final o in options)
                                ListTile(
                                  leading: AdapterLogo(
                                    adapterId: o.key,
                                    size: 24,
                                  ),
                                  title: Text(
                                    o.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  trailing: provider == o.key
                                      ? const Icon(Icons.check_rounded)
                                      : null,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  onTap: () => Navigator.of(pickCtx).pop(o.key),
                                ),
                            ],
                          ),
                        ),
                      );
                      if (picked != null) {
                        setModalState(() => provider = picked);
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: theme.dividerColor),
                      ),
                      child: Row(
                        children: [
                          AdapterLogo(adapterId: provider, size: 22),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              labelForKey(provider),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Icon(
                            Icons.unfold_more_rounded,
                            size: 18,
                            color: theme.colorScheme.onSurface.withValues(
                              alpha: 0.6,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s16),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: reqCtrl,
                          keyboardType: TextInputType.number,
                          onChanged: (_) => setModalState(() {}),
                          decoration: const InputDecoration(
                            labelText: 'Requests',
                            suffixText: 'reqs',
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: winCtrl,
                          keyboardType: TextInputType.number,
                          onChanged: (_) => setModalState(() {}),
                          decoration: const InputDecoration(
                            labelText: 'Window',
                            suffixText: 'hrs',
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final preset in const [
                        (label: '5h', hrs: 5),
                        (label: '24h', hrs: 24),
                        (label: '7d', hrs: 168),
                      ])
                        ChoiceChip(
                          label: Text(preset.label),
                          selected: currentHrs == preset.hrs,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => setModalState(() {
                            winCtrl.text = preset.hrs.toString();
                          }),
                        ),
                      for (final reqPreset in const [30, 50, 100, 250])
                        ChoiceChip(
                          label: Text('$reqPreset reqs'),
                          selected: currentReqs == reqPreset,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => setModalState(() {
                            reqCtrl.text = reqPreset.toString();
                          }),
                        ),
                    ],
                  ),
                  const SizedBox(height: HippoSpacing.s24),
                  Row(
                    children: [
                      OutlinedButton.icon(
                        onPressed: () {
                          widget.client.setQuotaBudget(
                            provider: provider,
                            maxRequests: null,
                            windowHours: null,
                          );
                          Navigator.of(ctx).pop();
                        },
                        icon: const Icon(Icons.delete_outline, size: 17),
                        label: const Text('Clear'),
                      ),
                      const SizedBox(width: HippoSpacing.s8),
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: canSave
                              ? () {
                                  final hrs = (currentHrs ?? 1).clamp(1, 8760);
                                  widget.client.setQuotaBudget(
                                    provider: provider,
                                    maxRequests: currentReqs,
                                    windowHours: hrs,
                                  );
                                  Navigator.of(ctx).pop();
                                }
                              : null,
                          icon: const Icon(Icons.check_rounded, size: 18),
                          label: const Text('Save Limit'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  String _quotaGroupKey(QuotaStatus q) =>
      q.provider == 'opencode' || q.provider.startsWith('opencode:')
      ? 'opencode_group'
      : _isWindowQuota(q)
      ? 'window:${_quotaTitle(q)}'
      : 'single:${q.provider}';

  String _baseToolId(String provider) =>
      provider.split(':').first.trim().toLowerCase();

  void _reorderQuotaGroups(
    List<List<QuotaStatus>> groups,
    int oldIndex,
    int newIndex,
  ) {
    if (oldIndex < 0 || oldIndex >= groups.length) return;
    if (newIndex > oldIndex) newIndex -= 1;
    if (newIndex == oldIndex || newIndex < 0 || newIndex >= groups.length) {
      return;
    }
    final reorderedGroups = List<List<QuotaStatus>>.of(groups);
    final moved = reorderedGroups.removeAt(oldIndex);
    reorderedGroups.insert(newIndex, moved);

    // Derive new tool order from the visible reordered groups while preserving
    // relative order of any hidden/unlisted tools.
    final nextOrder = <String>[];
    final seen = <String>{};
    for (final g in reorderedGroups) {
      final base = _baseToolId(g.first.provider);
      if (base.isNotEmpty && seen.add(base)) {
        nextOrder.add(base);
      }
    }
    for (final id in widget.client.toolOrder) {
      if (seen.add(id)) {
        nextOrder.add(id);
      }
    }
    unawaited(widget.client.setToolOrder(nextOrder));
  }

  List<List<QuotaStatus>> _groupQuotas(List<QuotaStatus> quotas) {
    final groups = <String, List<QuotaStatus>>{};
    for (final q in quotas) {
      final key = _quotaGroupKey(q);
      groups.putIfAbsent(key, () => <QuotaStatus>[]).add(q);
    }
    final indexed = groups.values.toList().indexed.toList();
    indexed.sort((a, b) {
      final byRank = widget.client
          .toolOrderRank(a.$2.first.provider)
          .compareTo(widget.client.toolOrderRank(b.$2.first.provider));
      return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
    });
    return [for (final entry in indexed) entry.$2];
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
        .replaceAll(_liveNoteBulletRe, '')
        .replaceAll(_liveNoteRe, '')
        .trim();
    if (note.isEmpty || note.toLowerCase().startsWith('read from local ')) {
      return null;
    }
    return note;
  }

  Widget _buildQuotaCard(ThemeData theme, List<QuotaStatus> items) {
    final isOpenCodeGroup = items.any(
      (q) => q.provider == 'opencode' || q.provider.startsWith('opencode:'),
    );
    if (isOpenCodeGroup) {
      return _buildOpenCodeQuotaCard(theme, items);
    }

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
                if (sorted.first.confidence != 'exact' &&
                    sorted.first.confidence != 'local_usage') ...[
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

  Widget _buildOpenCodeQuotaCard(ThemeData theme, List<QuotaStatus> items) {
    final mainItem =
        items.where((q) => q.provider == 'opencode').firstOrNull ?? items.first;
    final quotaByModel = <String, QuotaStatus>{};
    for (final q in items) {
      if (q.provider.startsWith('opencode:')) {
        quotaByModel[q.provider.substring('opencode:'.length)] = q;
      }
    }

    final adapterModels = widget.client.adapters
        .where((a) => a.id == 'opencode')
        .expand((a) => a.models)
        .toList();
    final submodels = <({String id, String label, QuotaStatus? quota})>[];
    final seenIds = <String>{};

    for (final m in adapterModels) {
      if (seenIds.add(m.id)) {
        submodels.add((id: m.id, label: m.label, quota: quotaByModel[m.id]));
      }
    }
    for (final entry in quotaByModel.entries) {
      if (seenIds.add(entry.key)) {
        final rawLabel = entry.value.displayName
            .replaceFirst('OpenCode • ', '')
            .trim();
        submodels.add((
          id: entry.key,
          label: rawLabel.isEmpty ? entry.key : rawLabel,
          quota: entry.value,
        ));
      }
    }
    submodels.sort((a, b) {
      final aUsed =
          (a.quota?.usedRequestsWindow ?? 0) > 0 ||
          (a.quota?.estimatedTokensWindow ?? 0) > 0;
      final bUsed =
          (b.quota?.usedRequestsWindow ?? 0) > 0 ||
          (b.quota?.estimatedTokensWindow ?? 0) > 0;
      if (aUsed != bUsed) return aUsed ? -1 : 1;
      return a.label.compareTo(b.label);
    });

    return Card(
      child: Padding(
        padding: HippoSpacing.p16,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const AdapterLogo(adapterId: 'opencode', size: 24),
                const SizedBox(width: HippoSpacing.s8),
                Expanded(
                  child: Text(
                    'OpenCode',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (mainItem.confidence != 'exact' &&
                    mainItem.confidence != 'local_usage') ...[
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
                      _confidenceLabel(mainItem.confidence),
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: HippoSpacing.s16),
            _buildQuotaWindow(theme, mainItem, showLabel: false),
            if (submodels.isNotEmpty) ...[
              const SizedBox(height: HippoSpacing.s16),
              Divider(height: 1, color: theme.dividerColor),
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => setState(
                  () => _opencodeModelsExpanded = !_opencodeModelsExpanded,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    children: [
                      for (final m in submodels.take(4)) ...[
                        AdapterLogo(adapterId: 'opencode:${m.id}', size: 16),
                        const SizedBox(width: 4),
                      ],
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          'Models (${submodels.length})',
                          style: theme.textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Icon(
                        _opencodeModelsExpanded
                            ? Icons.expand_less
                            : Icons.expand_more,
                        size: 18,
                      ),
                    ],
                  ),
                ),
              ),
              if (_opencodeModelsExpanded)
                for (final m in submodels) ...[
                  _buildOpenCodeSubmodelRow(theme, m),
                ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildOpenCodeSubmodelRow(
    ThemeData theme,
    ({String id, String label, QuotaStatus? quota}) item,
  ) {
    final isExpanded = _expandedOpencodeModels.contains(item.id);
    final reqs = item.quota?.usedRequestsWindow ?? 0;
    final tokens = item.quota?.estimatedTokensWindow ?? 0;
    final pct = item.quota?.remainingPercent;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => setState(() {
            if (isExpanded) {
              _expandedOpencodeModels.remove(item.id);
            } else {
              _expandedOpencodeModels.add(item.id);
            }
          }),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            child: Row(
              children: [
                AdapterLogo(adapterId: 'opencode:${item.id}', size: 18),
                const SizedBox(width: HippoSpacing.s8),
                Expanded(
                  child: Text(
                    item.label,
                    style: theme.textTheme.bodyMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Icon(
                  isExpanded ? Icons.expand_less : Icons.expand_more,
                  size: 16,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
                ),
              ],
            ),
          ),
        ),
        if (isExpanded)
          Padding(
            padding: const EdgeInsets.only(left: 30, right: 4, bottom: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (pct != null) ...[
                  _DecreasingQuotaBar(percent: pct),
                  const SizedBox(height: 6),
                ],
                Text(
                  '$reqs reqs • ${_formatTokens(tokens)} tokens'
                  '${pct != null ? ' • ${pct.toStringAsFixed(0)}% left' : ''}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.78),
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
      ],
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
          _DecreasingQuotaBar(percent: pct),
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
                  _CountdownText(
                    resetAt: q.resetAt!,
                    style: theme.textTheme.bodySmall,
                  ),
              ],
            ),
          ],
        ] else if (!showLabel && q.resetAt != null) ...[
          const SizedBox(height: HippoSpacing.s8),
          _CountdownText(resetAt: q.resetAt!),
        ],
        if (showLabel && q.resetAt != null) ...[
          const SizedBox(height: HippoSpacing.s8),
          _CountdownText(resetAt: q.resetAt!, style: theme.textTheme.bodySmall),
        ],
        if (hasUsage || q.remainingPercent == null) ...[
          const SizedBox(height: HippoSpacing.s8),
          Text(
            q.provider == 'claude-desktop' && q.remainingPercent == null
                ? '${q.usedRequestsWindow} reqs'
                : '${q.usedRequestsWindow} reqs • ${_formatTokens(q.estimatedTokensWindow)} tokens',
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
    final c = widget.client;
    return ListenableBuilder(
      listenable: c.quotaTabNotifier,
      builder: (context, _) {
        final theme = Theme.of(context);
        final quotas = c.quotas;
        return RefreshIndicator(
          onRefresh: () => c.requestQuotas(),
          child: ListView(
            padding: HippoSpacing.p16,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      'Active Tools & Quotas',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.7,
                        ),
                      ),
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
                        Text(
                          'Not connected',
                          style: theme.textTheme.titleMedium,
                        ),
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
                          onPressed: () => c.connect(),
                          child: Text(
                            c.status == ConnectionStatus.connecting
                                ? 'Retry now'
                                : 'Connect Host',
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              else if (quotas.isEmpty && c.quotasLoading)
                Card(
                  child: Padding(
                    padding: HippoSpacing.p24,
                    child: Row(
                      children: [
                        const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2.2),
                        ),
                        const SizedBox(width: HippoSpacing.s16),
                        Expanded(
                          child: Text(
                            'Loading active tools & quotas...',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurface.withValues(
                                alpha: 0.75,
                              ),
                            ),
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
                Builder(
                  builder: (context) {
                    final groups = _groupQuotas(quotas);
                    return ReorderableListView.builder(
                      key: const ValueKey('quota_reorderable_list'),
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      buildDefaultDragHandles: false,
                      itemCount: groups.length,
                      onReorder: (oldIndex, newIndex) =>
                          _reorderQuotaGroups(groups, oldIndex, newIndex),
                      proxyDecorator: (child, index, animation) => Material(
                        color: Colors.transparent,
                        elevation: 6,
                        shadowColor: theme.colorScheme.shadow.withValues(
                          alpha: 0.25,
                        ),
                        borderRadius: BorderRadius.circular(16),
                        child: child,
                      ),
                      itemBuilder: (context, index) {
                        final group = groups[index];
                        final groupKey = _quotaGroupKey(group.first);
                        return ReorderableDelayedDragStartListener(
                          key: ValueKey('quota_group_$groupKey'),
                          index: index,
                          child: Padding(
                            padding: const EdgeInsets.only(
                              bottom: HippoSpacing.s16,
                            ),
                            child: _buildQuotaCard(theme, group),
                          ),
                        );
                      },
                    );
                  },
                ),
            ],
          ),
        );
      },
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
  /// Distance from the bottom (in pixels) beyond which the "jump to latest"
  /// button is shown and auto-follow is paused.
  static const double _followThreshold = 240;

  final _promptCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  final _voice = LocalVoiceInput();
  final bool _includeIde = true;
  final List<PromptImageAttachment> _attachedImages = [];
  final List<PromptFileAttachment> _attachedFiles = [];
  bool _pickingAttachment = false;
  bool _voiceInitialized = false;
  bool _voiceAvailable = true;
  bool _listening = false;
  String _voiceBaseText = '';
  int _lastTurnCount = 0;
  String? _lastConversationId;
  bool _showJumpToLatest = false;
  bool _queueMinimized = false;

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_handleScroll);
  }

  @override
  void dispose() {
    _scrollCtrl.removeListener(_handleScroll);
    if (_voiceInitialized) {
      unawaited(_voice.cancel().catchError((_) {}));
    }
    _promptCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _showVoiceMessage(String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
      );
  }

  String _voiceErrorMessage(String raw) {
    final lower = raw.toLowerCase();
    if (lower.contains('permission')) {
      return 'Microphone permission is required for voice input.';
    }
    if (lower.contains('no_match') || lower.contains('speech_timeout')) {
      return 'No speech detected. Tap the mic and try again.';
    }
    return 'Voice input error: $raw';
  }

  Future<void> _toggleVoiceInput() async {
    if (_listening) {
      try {
        await _voice.stop();
      } catch (_) {}
      if (mounted) setState(() => _listening = false);
      return;
    }
    if (_pickingAttachment) return;
    if (!LocalVoiceInput.isSupported) {
      _showVoiceMessage('Voice input is not supported on this platform.');
      return;
    }
    try {
      if (!_voiceInitialized) {
        _voiceInitialized = true;
        _voiceAvailable = await _voice.initialize(
          onStatus: (status) {
            if (!mounted) return;
            if ((status == 'done' || status == 'notListening') && _listening) {
              setState(() => _listening = false);
            }
          },
          onError: (error, permanent) {
            if (!mounted) return;
            if (_listening) setState(() => _listening = false);
            if (permanent) _voiceAvailable = false;
            _showVoiceMessage(_voiceErrorMessage(error));
          },
        );
      }
      if (!_voiceAvailable) {
        _showVoiceMessage('Voice input is not available on this device.');
        return;
      }
      final base = _promptCtrl.text;
      _voiceBaseText = base.isEmpty || base.endsWith(' ') ? base : '$base ';
      await _voice.start(
        onResult: (text, isFinal) {
          if (!mounted) return;
          final combined = '$_voiceBaseText$text';
          _promptCtrl.value = TextEditingValue(
            text: combined,
            selection: TextSelection.collapsed(offset: combined.length),
          );
          if (isFinal && _listening) {
            setState(() => _listening = false);
          } else if (!isFinal && !_listening) {
            setState(() => _listening = true);
          }
        },
      );
      if (mounted) setState(() => _listening = true);
    } catch (e) {
      if (!mounted) return;
      _voiceAvailable = false;
      if (_listening) setState(() => _listening = false);
      _showVoiceMessage('Could not start voice input: $e');
    }
  }

  void _handleScroll() {
    if (!_scrollCtrl.hasClients) return;
    _syncJumpButton(_scrollCtrl.position);
  }

  bool get _isNearBottom {
    if (!_scrollCtrl.hasClients) return true;
    final position = _scrollCtrl.position;
    return position.maxScrollExtent - position.pixels <= _followThreshold;
  }

  void _syncJumpButton(ScrollMetrics metrics) {
    if (!mounted) return;
    final show = metrics.maxScrollExtent - metrics.pixels > _followThreshold;
    if (show != _showJumpToLatest) {
      setState(() => _showJumpToLatest = show);
    }
  }

  void _jumpToLatest({bool animate = true}) {
    if (!_scrollCtrl.hasClients) return;
    final target = _scrollCtrl.position.maxScrollExtent;
    if (!animate) {
      _scrollCtrl.jumpTo(target);
      return;
    }
    _scrollCtrl
        .animateTo(
          target,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
        )
        .whenComplete(() {
          if (mounted) {
            setState(() => _showJumpToLatest = false);
          }
        });
  }

  void _pickModel() {
    final c = widget.client;
    final adapter = c.adapters
        .where((a) => a.id == c.selectedAdapterId)
        .firstOrNull;
    showModelPickerSheet(
      context: context,
      title: 'Model (${adapter?.displayName ?? c.selectedAdapterId})',
      models: adapter?.models ?? const <ModelOption>[],
      selectedModel: c.selectedModel,
      onSelected: (model) => setState(() => c.selectModel(model)),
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
                  trailing: widget.client.selectedSafetyMode == m
                      ? const Icon(Icons.check)
                      : null,
                  onTap: () {
                    widget.client.selectSafetyMode(m);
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
        listenable: c.chatPickerNotifier,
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
                            itemCount: c.orderedConversations.length,
                            separatorBuilder: (_, _) => Divider(
                              height: 1,
                              color: Theme.of(ctx).dividerColor,
                            ),
                            itemBuilder: (ctx, idx) {
                              final conv = c.orderedConversations[idx];
                              final active = c.activeConversationId == conv.id;
                              final pinned = c.isConversationPinned(conv.id);
                              final runningStatus = c.conversationRunningStatus(
                                conv.id,
                              );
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
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (pinned) ...[
                                        Icon(
                                          Icons.push_pin,
                                          size: 15,
                                          color: Theme.of(
                                            ctx,
                                          ).colorScheme.primary,
                                        ),
                                        if (runningStatus != null || active)
                                          const SizedBox(
                                            width: HippoSpacing.s8,
                                          ),
                                      ],
                                      if (runningStatus != null) ...[
                                        _RunningChatBadge(
                                          key: ValueKey(
                                            'conv_running_${conv.id}',
                                          ),
                                          status: runningStatus,
                                        ),
                                        if (active)
                                          const SizedBox(
                                            width: HippoSpacing.s8,
                                          ),
                                      ],
                                      if (active) const Icon(Icons.check),
                                    ],
                                  ),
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

  void _showAttachmentPickerSheet() {
    if (_pickingAttachment) return;
    final theme = Theme.of(context);
    showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(
          HippoSpacing.s16,
          0,
          HippoSpacing.s16,
          HippoSpacing.s24,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Attach to prompt',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: HippoSpacing.s16),
            Row(
              children: [
                Expanded(
                  child: _AttachmentOptionCard(
                    icon: Icons.add_photo_alternate_outlined,
                    title: 'Image',
                    subtitle: 'Auto-compressed',
                    countLabel: '${_attachedImages.length}/4',
                    enabled: _attachedImages.length < 4,
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _pickImage();
                    },
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _AttachmentOptionCard(
                    icon: Icons.upload_file_outlined,
                    title: 'File',
                    subtitle: 'Max 2 MB',
                    countLabel: '${_attachedFiles.length}/4',
                    enabled: _attachedFiles.length < 4,
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _pickFile();
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _pickImage() async {
    if (_pickingAttachment || _attachedImages.length >= 4) return;
    setState(() => _pickingAttachment = true);
    try {
      final picked = await LocalMediaPicker.pickImage();
      if (!mounted || picked == null) return;
      setState(() => _attachedImages.add(picked));
    } catch (e) {
      if (!mounted) return;
      showHippoErrorDialog(
        context,
        title: 'Image upload failed',
        message: e.toString(),
      );
    } finally {
      if (mounted) setState(() => _pickingAttachment = false);
    }
  }

  Future<void> _pickFile() async {
    if (_pickingAttachment || _attachedFiles.length >= 4) return;
    setState(() => _pickingAttachment = true);
    try {
      final picked = await LocalMediaPicker.pickFile();
      if (!mounted || picked == null) return;
      setState(() => _attachedFiles.add(picked));
    } catch (e) {
      if (!mounted) return;
      showHippoErrorDialog(
        context,
        title: 'File upload failed',
        message: e.toString(),
      );
    } finally {
      if (mounted) setState(() => _pickingAttachment = false);
    }
  }

  Future<void> _send() async {
    if (_listening) {
      try {
        await _voice.stop();
      } catch (_) {}
      if (mounted) setState(() => _listening = false);
    }
    final text = _promptCtrl.text.trim();
    if (text.isEmpty && _attachedImages.isEmpty && _attachedFiles.isEmpty) {
      return;
    }
    final images = List<PromptImageAttachment>.from(_attachedImages);
    final files = List<PromptFileAttachment>.from(_attachedFiles);
    final c = widget.client;
    // Typing on the landing screen always begins a fresh conversation.
    if (c.promptHistory.isEmpty && c.activeConversationId != null) {
      await c.startNewChat();
    }
    if (c.isPromptBusy || c.promptQueue.isNotEmpty) {
      c.enqueuePrompt(
        prompt: text,
        mode: c.selectedSafetyMode,
        includeIdeContext: _includeIde,
        adapterId: c.selectedAdapterId,
        model: c.selectedModel,
        images: images,
        files: files,
      );
      _promptCtrl.clear();
      setState(() {
        _attachedImages.clear();
        _attachedFiles.clear();
      });
      return;
    }
    _promptCtrl.clear();
    setState(() {
      _attachedImages.clear();
      _attachedFiles.clear();
    });
    await c.runPrompt(
      text,
      c.selectedSafetyMode,
      _includeIde,
      images: images,
      files: files,
    );
  }

  void _pickModelForQueuedPrompt(QueuedPrompt item) {
    final c = widget.client;
    final adapter = c.adapters.where((a) => a.id == item.adapterId).firstOrNull;
    showModelPickerSheet(
      context: context,
      title: 'Model for queued prompt',
      models: adapter?.models ?? const <ModelOption>[],
      selectedModel: item.model,
      onSelected: (model) => c.updateQueuedPromptModel(item.id, model),
    );
  }

  Future<void> _editQueuedPrompt(QueuedPrompt item) async {
    final c = widget.client;
    final ctrl = TextEditingController(text: item.prompt);
    final adapter = c.adapters.where((a) => a.id == item.adapterId).firstOrNull;
    final availableModels = adapter?.models ?? const <ModelOption>[];
    var chosenModel = item.model;
    var chosenMode = item.mode;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('Edit Queued Prompt'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  minLines: 2,
                  maxLines: 5,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: const InputDecoration(labelText: 'Prompt'),
                ),
                const SizedBox(height: HippoSpacing.s16),
                DropdownButtonFormField<String?>(
                  initialValue:
                      availableModels.any((m) => m.id == chosenModel) ||
                          chosenModel == null
                      ? chosenModel
                      : null,
                  decoration: const InputDecoration(labelText: 'Model'),
                  items: [
                    const DropdownMenuItem<String?>(
                      value: null,
                      child: Text('Default model'),
                    ),
                    for (final m in availableModels)
                      DropdownMenuItem<String?>(
                        value: m.id,
                        child: Text(m.label),
                      ),
                  ],
                  onChanged: (v) => setDialogState(() => chosenModel = v),
                ),
                const SizedBox(height: HippoSpacing.s16),
                DropdownButtonFormField<ApprovalMode>(
                  initialValue: chosenMode,
                  decoration: const InputDecoration(labelText: 'Safety Mode'),
                  items: [
                    for (final m in ApprovalMode.values)
                      DropdownMenuItem<ApprovalMode>(
                        value: m,
                        child: Text(m.label),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) setDialogState(() => chosenMode = v);
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                c.updateQueuedPrompt(
                  item.id,
                  prompt: ctrl.text,
                  mode: chosenMode,
                );
                c.updateQueuedPromptModel(item.id, chosenModel);
                Navigator.of(ctx).pop();
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
  }

  Widget _sectionLabel(ThemeData theme, String label) => Text(
    label,
    style: theme.textTheme.labelLarge?.copyWith(
      color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
    ),
  );

  Widget _buildAdapterDropdown(ThemeData theme) {
    final c = widget.client;
    final visibleAdapters = c.orderedAdapters
        .where((a) => a.available)
        .toList();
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
    final nextTitle = await showHippoTextPromptDialog(
      context: context,
      title: 'Rename Chat',
      labelText: 'Chat name',
      initialValue: conv.title,
    );
    if (nextTitle != null) {
      await widget.client.renameConversation(conv.id, nextTitle);
    }
  }

  Future<void> _confirmDeleteConversation(ConversationSummary conv) async {
    final confirmed = await showHippoConfirmDialog(
      context: context,
      title: 'Delete chat?',
      content: 'Delete "${conv.title}" from this workstation?',
      confirmLabel: 'Delete',
    );
    if (confirmed) {
      await widget.client.deleteConversation(conv.id);
    }
  }

  Future<void> _showConversationActionsSheet(ConversationSummary conv) {
    final theme = Theme.of(context);
    final c = widget.client;
    final isPinned = c.isConversationPinned(conv.id);
    final canPin =
        isPinned ||
        c.pinnedConversationIds.length < HippoClient.maxPinnedConversations;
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
                leading: Icon(
                  isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                ),
                title: Text(isPinned ? 'Unpin chat' : 'Pin chat'),
                subtitle: !canPin
                    ? const Text('Max 3 pinned chats reached')
                    : null,
                onTap: () async {
                  Navigator.of(ctx).pop();
                  final ok = await c.togglePinConversation(conv.id);
                  if (!ok && mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'You can pin up to 3 chats. Unpin one first.',
                        ),
                      ),
                    );
                  }
                },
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
            Icon(
              Icons.edit_outlined,
              size: 18,
              color: theme.colorScheme.primary,
            ),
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
            Icon(
              Icons.delete_outline,
              size: 18,
              color: theme.colorScheme.error,
            ),
          ],
        ),
      ),
      child: child,
    );
  }

  Widget _buildConversationTile(ThemeData theme, ConversationSummary conv) {
    final runningStatus = widget.client.conversationRunningStatus(conv.id);
    final pinned = widget.client.isConversationPinned(conv.id);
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
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (pinned) ...[
              Icon(Icons.push_pin, size: 15, color: theme.colorScheme.primary),
              const SizedBox(width: HippoSpacing.s8),
            ],
            if (runningStatus != null) ...[
              _RunningChatBadge(
                key: ValueKey('conv_running_${conv.id}'),
                status: runningStatus,
              ),
              const SizedBox(width: HippoSpacing.s8),
            ],
            const Icon(Icons.chevron_right),
          ],
        ),
        onLongPress: () => _showConversationActionsSheet(conv),
        onTap: () => widget.client.loadConversation(conv.id),
      ),
    );
  }

  Widget _buildLanding(ThemeData theme) {
    final c = widget.client;
    final recent = c.orderedConversations.take(5).toList();

    return RefreshIndicator(
      onRefresh: c.refreshPromptArea,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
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
          if (recent.isEmpty &&
              c.conversationsLoading &&
              c.status == ConnectionStatus.connected)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: HippoSpacing.s8),
              child: Row(
                children: [
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: HippoSpacing.s8),
                  Expanded(
                    child: Text(
                      'Loading previous chats...',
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
          else if (recent.isEmpty)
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
      ),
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
    final visibleAdapters = c.orderedAdapters
        .where((a) => a.available)
        .toList();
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
                    setState(() => c.selectAdapter(a.id));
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
      'running' => 'Streaming',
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
          if (isRunning)
            SizedBox(
              width: 8,
              height: 8,
              child: CircularProgressIndicator(strokeWidth: 1.6, color: color),
            )
          else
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

  Widget _buildQuotaAutoResumeBanner(
    BuildContext context,
    ThemeData theme,
    HippoClient c,
  ) {
    final matching = c.pendingQuotaResumes.where(
      (r) =>
          (c.activeConversationId != null &&
              r.conversationId == c.activeConversationId) ||
          (c.activeConversationId == null &&
              r.workspaceId == c.selectedWorkspaceId),
    );
    if (matching.isEmpty) return const SizedBox.shrink();
    final item = matching.first;
    final resetAt = item.resumeAt;
    final resetLabel = resetAt == null
        ? 'when quota restores'
        : 'at ${resetAt.hour.toString().padLeft(2, '0')}:${resetAt.minute.toString().padLeft(2, '0')}';

    return Container(
      key: const ValueKey('quota_auto_resume_banner'),
      margin: const EdgeInsets.only(bottom: HippoSpacing.s8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.primary.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: theme.colorScheme.primary.withValues(alpha: 0.30),
        ),
      ),
      child: Row(
        children: [
          Icon(
            Icons.schedule_rounded,
            size: 18,
            color: theme.colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Quota paused (${item.adapter}) — auto-continuing $resetLabel',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: () => c.cancelQuotaResume(item.id),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  Widget _buildPromptQueue(
    BuildContext context,
    ThemeData theme,
    HippoClient c,
    bool isBusy,
  ) {
    final topItem = c.promptQueue.first;
    final extraCount = c.promptQueue.length - 1;

    return Container(
      key: const ValueKey('prompt_queue_panel'),
      margin: const EdgeInsets.only(bottom: HippoSpacing.s8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
            child: Row(
              children: [
                Icon(
                  Icons.playlist_play_rounded,
                  size: 18,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 6),
                Text(
                  'Up next (${c.promptQueue.length})',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                if (isBusy)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Text(
                      'Runs next',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.6,
                        ),
                      ),
                    ),
                  )
                else
                  TextButton.icon(
                    key: const ValueKey('queue_run_next'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                    ),
                    onPressed: () => c.dispatchNextQueuedPrompt(),
                    icon: const Icon(Icons.play_arrow_rounded, size: 16),
                    label: const Text('Run next'),
                  ),
                IconButton(
                  key: const ValueKey('queue_minimize_toggle'),
                  icon: Icon(
                    _queueMinimized
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 20,
                  ),
                  tooltip: _queueMinimized ? 'Expand queue' : 'Minimize queue',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => setState(() {
                    _queueMinimized = !_queueMinimized;
                  }),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: theme.dividerColor),
          if (_queueMinimized)
            InkWell(
              key: ValueKey('queue_minimized_top_${topItem.id}'),
              borderRadius: const BorderRadius.vertical(
                bottom: Radius.circular(18),
              ),
              onTap: () => setState(() => _queueMinimized = false),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 9),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '1. ${topItem.prompt}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.85,
                          ),
                        ),
                      ),
                    ),
                    if (extraCount > 0) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primary.withValues(
                            alpha: 0.12,
                          ),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          '+$extraCount more',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 210),
              child: ReorderableListView.builder(
                shrinkWrap: true,
                buildDefaultDragHandles: false,
                itemCount: c.promptQueue.length,
                onReorder: c.reorderQueuedPrompts,
                itemBuilder: (context, idx) {
                  final item = c.promptQueue[idx];
                  final modelLabel =
                      c.modelLabelFor(item.adapterId, item.model) ??
                      'Default model';
                  return Container(
                    key: ValueKey('queue_item_${item.id}'),
                    decoration: BoxDecoration(
                      border: idx > 0
                          ? Border(top: BorderSide(color: theme.dividerColor))
                          : null,
                    ),
                    padding: const EdgeInsets.fromLTRB(6, 8, 6, 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ReorderableDragStartListener(
                          index: idx,
                          child: Padding(
                            padding: const EdgeInsets.all(6),
                            child: Icon(
                              Icons.drag_indicator_rounded,
                              size: 18,
                              color: theme.colorScheme.onSurface.withValues(
                                alpha: 0.55,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: () => _editQueuedPrompt(item),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 2,
                                  ),
                                  child: Text(
                                    '${idx + 1}. ${item.prompt}',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      height: 1.35,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                              InkWell(
                                key: ValueKey('queue_model_${item.id}'),
                                borderRadius: BorderRadius.circular(14),
                                onTap: () => _pickModelForQueuedPrompt(item),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: theme.colorScheme.onSurface
                                        .withValues(alpha: 0.05),
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color: theme.dividerColor,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(
                                        Icons.auto_awesome_outlined,
                                        size: 12,
                                      ),
                                      const SizedBox(width: 5),
                                      ConstrainedBox(
                                        constraints: const BoxConstraints(
                                          maxWidth: 145,
                                        ),
                                        child: Text(
                                          modelLabel,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.labelSmall,
                                        ),
                                      ),
                                      const SizedBox(width: 2),
                                      const Icon(Icons.expand_more, size: 14),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          key: ValueKey('queue_edit_${item.id}'),
                          icon: const Icon(Icons.edit_outlined, size: 17),
                          tooltip: 'Edit queued prompt',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => _editQueuedPrompt(item),
                        ),
                        IconButton(
                          key: ValueKey('queue_delete_${item.id}'),
                          icon: Icon(
                            Icons.delete_outline,
                            size: 17,
                            color: theme.colorScheme.error,
                          ),
                          tooltip: 'Delete queued prompt',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => c.deleteQueuedPrompt(item.id),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    return ListenableBuilder(
      listenable: c.chatPickerNotifier,
      builder: (context, _) {
        final theme = Theme.of(context);
        final selectedWs = c.workspaces
            .where((w) => w.id == c.selectedWorkspaceId)
            .firstOrNull;
        final isBusy = c.isPromptBusy;
        final willQueue = isBusy || c.promptQueue.isNotEmpty;
        final showLanding = c.promptHistory.isEmpty;

        final conversationChanged =
            c.activeConversationId != _lastConversationId;
        if (conversationChanged) {
          _lastConversationId = c.activeConversationId;
          _lastTurnCount = c.promptHistory.length;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            // Opening a chat always lands on the most recent turn.
            _jumpToLatest(animate: false);
          });
        } else if (c.promptHistory.length != _lastTurnCount) {
          final followLatest = _isNearBottom;
          _lastTurnCount = c.promptHistory.length;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            if (followLatest) {
              _jumpToLatest();
            } else if (_scrollCtrl.hasClients) {
              _syncJumpButton(_scrollCtrl.position);
            }
          });
        }

        return Column(
          children: [
            if (!showLanding)
              SizedBox(
                height: 48,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(
                    horizontal: HippoSpacing.s16,
                    vertical: HippoSpacing.s8,
                  ),
                  children: [
                    _PillChip(
                      icon: Icons.arrow_back,
                      label: 'Back',
                      onTap: () => c.startNewChat(),
                    ),
                    const SizedBox(width: HippoSpacing.s8),
                    _PillChip(
                      icon: Icons.auto_awesome_outlined,
                      label: c.selectedModelLabel ?? 'Default model',
                      onTap: _pickModel,
                    ),
                    const SizedBox(width: HippoSpacing.s8),
                    _PillChip(
                      icon: Icons.shield_outlined,
                      label: c.selectedSafetyMode.label,
                      onTap: _pickMode,
                    ),
                  ],
                ),
              ),
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: c.promptHistory.isEmpty
                        ? _buildLanding(theme)
                        : NotificationListener<ScrollMetricsNotification>(
                            onNotification: (notification) {
                              _syncJumpButton(notification.metrics);
                              return false;
                            },
                            child: RefreshIndicator(
                              onRefresh: c.refreshPromptArea,
                              child: ListView.separated(
                                key: const ValueKey('chat_message_list'),
                                physics: const AlwaysScrollableScrollPhysics(),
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
                                  final turnFinished = !turnBusy;
                                  return Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      _UserPromptBubble(
                                        key: ValueKey(
                                          'user_prompt_${turn.requestId}',
                                        ),
                                        prompt: turn.prompt,
                                        maxWidth: maxBubbleWidth,
                                      ),
                                      const SizedBox(height: HippoSpacing.s16),
                                      Row(
                                        children: [
                                          AdapterLogo(
                                            adapterId: turn.adapter,
                                            size: 24,
                                          ),
                                          const SizedBox(
                                            width: HippoSpacing.s8,
                                          ),
                                          Expanded(
                                            child: Row(
                                              children: [
                                                Flexible(
                                                  child: Text(
                                                    [
                                                      _adapterLabel(
                                                        c,
                                                        turn.adapter,
                                                      ),
                                                      if (turn.model != null)
                                                        c.modelLabelFor(
                                                              turn.adapter,
                                                              turn.model,
                                                            ) ??
                                                            turn.model!,
                                                    ].join(' • '),
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: theme
                                                        .textTheme
                                                        .labelLarge
                                                        ?.copyWith(
                                                          fontWeight:
                                                              FontWeight.w600,
                                                        ),
                                                  ),
                                                ),
                                                const SizedBox(
                                                  width: HippoSpacing.s8,
                                                ),
                                                _buildTurnStatusBadge(
                                                  theme,
                                                  turn.status,
                                                ),
                                              ],
                                            ),
                                          ),
                                          if (textOut.isNotEmpty)
                                            IconButton(
                                              visualDensity:
                                                  VisualDensity.compact,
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
                                                ScaffoldMessenger.of(
                                                  context,
                                                ).showSnackBar(
                                                  const SnackBar(
                                                    content: Text(
                                                      'Copied output',
                                                    ),
                                                  ),
                                                );
                                              },
                                              icon: const Icon(
                                                Icons.copy_outlined,
                                              ),
                                            ),
                                        ],
                                      ),
                                      if (turn.tools.isNotEmpty) ...[
                                        const SizedBox(height: HippoSpacing.s8),
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            left: 32,
                                          ),
                                          child: _CollapsibleToolsList(
                                            key: ValueKey(
                                              'turn_tools_${turn.requestId}',
                                            ),
                                            requestId: turn.requestId,
                                            tools: turn.tools,
                                          ),
                                        ),
                                      ],
                                      const SizedBox(height: HippoSpacing.s8),
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          left: 32,
                                        ),
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            if (textOut.isEmpty &&
                                                turnBusy) ...[
                                              const LinearProgressIndicator(
                                                minHeight: 2,
                                              ),
                                              const SizedBox(
                                                height: HippoSpacing.s8,
                                              ),
                                              if (turn.status == 'running')
                                                _StreamingIndicatorRow(
                                                  key: ValueKey(
                                                    'turn_streaming_${turn.requestId}',
                                                  ),
                                                  label:
                                                      'Thinking & streaming response...',
                                                )
                                              else
                                                Text(
                                                  'Waiting for approval...',
                                                  style: theme
                                                      .textTheme
                                                      .bodySmall
                                                      ?.copyWith(
                                                        color: theme
                                                            .colorScheme
                                                            .onSurface
                                                            .withValues(
                                                              alpha: 0.65,
                                                            ),
                                                      ),
                                                ),
                                            ] else ...[
                                              MarkdownMessageBody(
                                                text: textOut.isNotEmpty
                                                    ? textOut
                                                    : 'Completed (${turn.status}) with no text output.',
                                                onLinkTap: widget.onOpenLink,
                                              ),
                                              if (turn.status == 'running') ...[
                                                const SizedBox(
                                                  height: HippoSpacing.s8,
                                                ),
                                                _StreamingIndicatorRow(
                                                  key: ValueKey(
                                                    'turn_streaming_${turn.requestId}',
                                                  ),
                                                  label:
                                                      'Streaming response...',
                                                ),
                                              ],
                                            ],
                                            if (turn.status ==
                                                'waiting_approval') ...[
                                              const SizedBox(
                                                height: HippoSpacing.s16,
                                              ),
                                              Align(
                                                alignment:
                                                    Alignment.centerRight,
                                                child: FilledButton.tonalIcon(
                                                  onPressed:
                                                      widget.onOpenApprovals,
                                                  icon: const Icon(
                                                    Icons
                                                        .verified_user_outlined,
                                                    size: 18,
                                                  ),
                                                  label: const Text(
                                                    'Review Approval',
                                                  ),
                                                ),
                                              ),
                                            ],
                                            if (turnFinished) ...[
                                              const SizedBox(
                                                height: HippoSpacing.s8,
                                              ),
                                              _TurnTimingFooter(
                                                key: ValueKey(
                                                  'turn_timing_${turn.requestId}',
                                                ),
                                                startedAt: turn.startedAt,
                                                duration: turn.duration,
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
                          ),
                  ),
                  if (!showLanding && _showJumpToLatest)
                    Positioned(
                      right: HippoSpacing.s16,
                      bottom: HippoSpacing.s16,
                      child: _JumpToLatestButton(
                        key: const ValueKey('chat_jump_to_latest'),
                        onTap: () => _jumpToLatest(),
                      ),
                    ),
                ],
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
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (showLanding) ...[
                      LayoutBuilder(
                        key: const ValueKey('landing_composer_controls'),
                        builder: (context, constraints) {
                          final pillWidth = math.min(
                            164.0,
                            (constraints.maxWidth - HippoSpacing.s8) / 2,
                          );
                          return Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              _PillChip(
                                key: const ValueKey('landing_model_pill'),
                                width: pillWidth,
                                icon: Icons.auto_awesome_outlined,
                                label: c.selectedModelLabel ?? 'Default model',
                                onTap: _pickModel,
                              ),
                              _PillChip(
                                key: const ValueKey('landing_mode_pill'),
                                width: pillWidth,
                                icon: Icons.shield_outlined,
                                label: c.selectedSafetyMode.label,
                                onTap: _pickMode,
                              ),
                            ],
                          );
                        },
                      ),
                      const SizedBox(height: HippoSpacing.s8),
                    ],
                    if (c.pendingQuotaResumes.any(
                      (r) =>
                          (c.activeConversationId != null &&
                              r.conversationId == c.activeConversationId) ||
                          (c.activeConversationId == null &&
                              r.workspaceId == c.selectedWorkspaceId),
                    ))
                      _buildQuotaAutoResumeBanner(context, theme, c),
                    if (c.promptQueue.isNotEmpty)
                      _buildPromptQueue(context, theme, c, isBusy),
                    if (_attachedImages.isNotEmpty) ...[
                      SizedBox(
                        height: 64,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: _attachedImages.length,
                          separatorBuilder: (_, _) =>
                              const SizedBox(width: HippoSpacing.s8),
                          itemBuilder: (_, idx) {
                            final img = _attachedImages[idx];
                            return Stack(
                              clipBehavior: Clip.none,
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: Image.memory(
                                    img.bytes,
                                    width: 60,
                                    height: 60,
                                    fit: BoxFit.cover,
                                  ),
                                ),
                                Positioned(
                                  top: -4,
                                  right: -4,
                                  child: InkWell(
                                    onTap: () => setState(
                                      () => _attachedImages.removeAt(idx),
                                    ),
                                    child: Container(
                                      padding: const EdgeInsets.all(2),
                                      decoration: BoxDecoration(
                                        color: theme.colorScheme.surface,
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: theme.dividerColor,
                                        ),
                                      ),
                                      child: const Icon(
                                        Icons.close_rounded,
                                        size: 14,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                      const SizedBox(height: HippoSpacing.s8),
                    ],
                    if (_attachedFiles.isNotEmpty) ...[
                      Wrap(
                        spacing: HippoSpacing.s8,
                        runSpacing: 6,
                        children: [
                          for (var idx = 0; idx < _attachedFiles.length; idx++)
                            Chip(
                              avatar: const Icon(
                                Icons.insert_drive_file_outlined,
                                size: 16,
                              ),
                              label: Text(
                                _attachedFiles[idx].filename,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onDeleted: () =>
                                  setState(() => _attachedFiles.removeAt(idx)),
                            ),
                        ],
                      ),
                      const SizedBox(height: HippoSpacing.s8),
                    ],
                    if (_listening)
                      Padding(
                        padding: const EdgeInsets.only(
                          bottom: HippoSpacing.s8,
                          left: 4,
                        ),
                        child: Row(
                          key: const ValueKey('composer_voice_listening'),
                          children: [
                            Icon(
                              Icons.graphic_eq_rounded,
                              size: 16,
                              color: theme.colorScheme.error,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'Listening… speak your prompt',
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: theme.colorScheme.error,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    Container(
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
                          IconButton(
                            key: const ValueKey('composer_attach_button'),
                            icon: Icon(
                              Icons.add_rounded,
                              size: 22,
                              color:
                                  (_attachedImages.isNotEmpty ||
                                      _attachedFiles.isNotEmpty)
                                  ? theme.colorScheme.primary
                                  : null,
                            ),
                            tooltip: 'Attach image or file',
                            onPressed: selectedWs != null && !_pickingAttachment
                                ? _showAttachmentPickerSheet
                                : null,
                          ),
                          Expanded(
                            child: TextField(
                              controller: _promptCtrl,
                              minLines: 1,
                              maxLines: 5,
                              textInputAction: TextInputAction.send,
                              onSubmitted: (_) => _send(),
                              decoration: InputDecoration(
                                hintText: isBusy
                                    ? 'Queue next prompt...'
                                    : 'Message ${_adapterLabel(c, c.selectedAdapterId)}...',
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                filled: false,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: HippoSpacing.s8,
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
                              final hasContent =
                                  val.text.trim().isNotEmpty ||
                                  _attachedImages.isNotEmpty ||
                                  _attachedFiles.isNotEmpty;
                              if (!hasContent && LocalVoiceInput.isSupported) {
                                return IconButton.filled(
                                  key: const ValueKey('composer_voice_button'),
                                  icon: _listening
                                      ? const Icon(Icons.stop_rounded, size: 20)
                                      : const Icon(
                                          Icons.mic_none_rounded,
                                          size: 20,
                                        ),
                                  style: _listening
                                      ? IconButton.styleFrom(
                                          backgroundColor:
                                              theme.colorScheme.error,
                                          foregroundColor: Colors.white,
                                        )
                                      : null,
                                  tooltip: _listening
                                      ? 'Stop voice input'
                                      : 'Voice input',
                                  onPressed:
                                      selectedWs != null && !_pickingAttachment
                                      ? _toggleVoiceInput
                                      : null,
                                );
                              }
                              final canSend = selectedWs != null && hasContent;
                              return IconButton.filled(
                                key: const ValueKey('composer_send_button'),
                                icon: Icon(
                                  willQueue
                                      ? Icons.playlist_add_rounded
                                      : Icons.arrow_upward_rounded,
                                  size: 20,
                                ),
                                tooltip: willQueue ? 'Queue prompt' : 'Send',
                                onPressed: canSend ? () => _send() : null,
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _AttachmentOptionCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final String countLabel;
  final bool enabled;
  final VoidCallback onTap;

  const _AttachmentOptionCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.countLabel,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fg = enabled
        ? theme.colorScheme.onSurface
        : theme.colorScheme.onSurface.withValues(alpha: 0.38);

    return Material(
      color: theme.colorScheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: theme.dividerColor),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primary.withValues(
                        alpha: enabled ? 0.12 : 0.05,
                      ),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      icon,
                      size: 20,
                      color: enabled ? theme.colorScheme.primary : fg,
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.06,
                      ),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      countLabel,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: fg.withValues(alpha: 0.7),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                title,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: fg.withValues(alpha: 0.65),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _JumpToLatestButton extends StatelessWidget {
  final VoidCallback onTap;

  const _JumpToLatestButton({super.key, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Tooltip(
      message: 'Jump to latest',
      child: Material(
        elevation: 3,
        color: theme.colorScheme.surface,
        shape: StadiumBorder(side: BorderSide(color: theme.dividerColor)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: HippoSpacing.s16,
              vertical: 10,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.arrow_downward_rounded,
                  size: 18,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: HippoSpacing.s8),
                Text(
                  'Latest',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PillChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final double? width;

  const _PillChip({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.width,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: Container(
        width: width,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: theme.dividerColor),
        ),
        child: Row(
          mainAxisSize: width != null ? MainAxisSize.max : MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 15),
            const SizedBox(width: 6),
            if (width != null)
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium,
                ),
              )
            else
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

class _DecreasingQuotaBar extends StatelessWidget {
  final double percent;
  const _DecreasingQuotaBar({required this.percent});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final clamped = percent.clamp(0.0, 100.0);
    final target = clamped / 100.0;
    final fillColor = clamped <= 10
        ? theme.colorScheme.error
        : clamped <= 25
        ? const Color(0xFFD97706)
        : theme.colorScheme.primary;
    final trackColor = theme.colorScheme.onSurface.withValues(alpha: 0.08);

    return Semantics(
      label: '${clamped.toStringAsFixed(0)}% remaining',
      value: '${clamped.toStringAsFixed(0)}%',
      child: Container(
        height: 10,
        width: double.infinity,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: trackColor,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: theme.dividerColor.withValues(alpha: 0.7)),
        ),
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(end: target),
          duration: const Duration(milliseconds: 450),
          curve: Curves.easeOutCubic,
          builder: (context, animValue, _) => Align(
            alignment: Alignment.centerLeft,
            child: FractionallySizedBox(
              widthFactor: animValue.clamp(0.0, 1.0),
              heightFactor: 1,
              child: Container(
                decoration: BoxDecoration(
                  color: fillColor,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RunningChatBadge extends StatelessWidget {
  final String status;
  const _RunningChatBadge({super.key, required this.status});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isApproval = status == 'waiting_approval';
    final color = isApproval
        ? const Color(0xFFD97706)
        : theme.colorScheme.primary;
    final label = isApproval ? 'Approval' : 'Running';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 9,
            height: 9,
            child: CircularProgressIndicator(strokeWidth: 1.7, color: color),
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
}

class _StreamingIndicatorRow extends StatefulWidget {
  final String label;
  const _StreamingIndicatorRow({super.key, required this.label});

  @override
  State<_StreamingIndicatorRow> createState() => _StreamingIndicatorRowState();
}

class _StreamingIndicatorRowState extends State<_StreamingIndicatorRow>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1050),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;
    return Row(
      children: [
        AnimatedBuilder(
          animation: _ctrl,
          builder: (context, _) => Row(
            mainAxisSize: MainAxisSize.min,
            children: List.generate(3, (i) {
              final phase = (_ctrl.value - i * 0.2) % 1.0;
              final wave = (phase < 0.5 ? phase * 2 : (1.0 - phase) * 2).clamp(
                0.0,
                1.0,
              );
              return Container(
                width: 6,
                height: 6,
                margin: EdgeInsets.only(right: i == 2 ? 0 : 4),
                decoration: BoxDecoration(
                  color: primary.withValues(alpha: 0.25 + wave * 0.75),
                  shape: BoxShape.circle,
                ),
              );
            }),
          ),
        ),
        const SizedBox(width: HippoSpacing.s8),
        Text(
          widget.label,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}

class _UserPromptBubble extends StatefulWidget {
  final String prompt;
  final double maxWidth;

  const _UserPromptBubble({
    super.key,
    required this.prompt,
    required this.maxWidth,
  });

  @override
  State<_UserPromptBubble> createState() => _UserPromptBubbleState();
}

class _UserPromptBubbleState extends State<_UserPromptBubble> {
  bool _pressing = false;
  bool _copied = false;
  Timer? _resetTimer;

  @override
  void dispose() {
    _resetTimer?.cancel();
    super.dispose();
  }

  void _copyPrompt() {
    if (widget.prompt.isEmpty) return;
    Clipboard.setData(ClipboardData(text: widget.prompt));
    HapticFeedback.mediumImpact();
    _resetTimer?.cancel();
    setState(() {
      _pressing = false;
      _copied = true;
    });
    _resetTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) {
        setState(() => _copied = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Align(
      alignment: Alignment.centerRight,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPressStart: (_) => setState(() => _pressing = true),
        onLongPressEnd: (_) => setState(() => _pressing = false),
        onLongPressCancel: () => setState(() => _pressing = false),
        onLongPress: _copyPrompt,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedScale(
              scale: _pressing ? 0.97 : 1.0,
              duration: const Duration(milliseconds: 140),
              curve: Curves.easeOutCubic,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOut,
                constraints: BoxConstraints(maxWidth: widget.maxWidth),
                padding: const EdgeInsets.symmetric(
                  horizontal: HippoSpacing.s16,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(
                    alpha: _copied ? 0.20 : 0.11,
                  ),
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(20),
                    topRight: Radius.circular(20),
                    bottomLeft: Radius.circular(20),
                    bottomRight: Radius.circular(4),
                  ),
                ),
                child: Text(
                  widget.prompt,
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.4),
                ),
              ),
            ),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              switchInCurve: Curves.easeOutBack,
              switchOutCurve: Curves.easeIn,
              transitionBuilder: (child, anim) => FadeTransition(
                opacity: anim,
                child: ScaleTransition(
                  scale: Tween<double>(begin: 0.85, end: 1.0).animate(anim),
                  alignment: Alignment.centerRight,
                  child: child,
                ),
              ),
              child: _copied
                  ? Padding(
                      key: const ValueKey('copied_badge'),
                      padding: const EdgeInsets.only(top: 4, right: 2),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.check_rounded,
                            size: 13,
                            color: theme.colorScheme.primary,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'Copied',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    )
                  : const SizedBox.shrink(key: ValueKey('not_copied')),
            ),
          ],
        ),
      ),
    );
  }
}

class _CollapsibleToolsList extends StatefulWidget {
  final String requestId;
  final List<String> tools;
  const _CollapsibleToolsList({
    super.key,
    required this.requestId,
    required this.tools,
  });

  @override
  State<_CollapsibleToolsList> createState() => _CollapsibleToolsListState();
}

class _CollapsibleToolsListState extends State<_CollapsibleToolsList> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final count = widget.tools.length;
    final headerText = 'Used $count ${count == 1 ? 'tool' : 'tools'}';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          key: ValueKey('tools_toggle_${widget.requestId}'),
          borderRadius: BorderRadius.circular(10),
          onTap: () => setState(() => _expanded = !_expanded),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: theme.colorScheme.surface,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: theme.dividerColor),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.build_outlined,
                  size: 13,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    _expanded || widget.tools.isEmpty
                        ? headerText
                        : '$headerText • ${widget.tools.last}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Icon(
                  _expanded ? Icons.expand_less : Icons.expand_more,
                  size: 16,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                ),
              ],
            ),
          ),
        ),
        if (_expanded) ...[
          const SizedBox(height: HippoSpacing.s8),
          Wrap(
            spacing: HippoSpacing.s8,
            runSpacing: HippoSpacing.s8,
            children: widget.tools
                .map(
                  (t) => Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surface,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: theme.dividerColor),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.terminal_outlined,
                          size: 12,
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.65,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Text(t, style: theme.textTheme.labelSmall),
                      ],
                    ),
                  ),
                )
                .toList(),
          ),
        ],
      ],
    );
  }
}

class _TurnTimingFooter extends StatelessWidget {
  final DateTime startedAt;
  final Duration? duration;

  const _TurnTimingFooter({
    super.key,
    required this.startedAt,
    required this.duration,
  });

  static String _formatClock(DateTime dt) {
    final local = dt.toLocal();
    final now = DateTime.now();
    final hour24 = local.hour;
    final period = hour24 >= 12 ? 'PM' : 'AM';
    final hour12 = hour24 % 12 == 0 ? 12 : hour24 % 12;
    final min = local.minute.toString().padLeft(2, '0');
    final sameDay =
        local.year == now.year &&
        local.month == now.month &&
        local.day == now.day;
    if (sameDay) {
      return '$hour12:$min $period';
    }
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    return '${months[local.month - 1]} ${local.day}, $hour12:$min $period';
  }

  static String _formatDuration(Duration d) {
    if (d.inMilliseconds < 1000) {
      final ms = d.inMilliseconds;
      return ms <= 0 ? '<1s' : '${ms}ms';
    }
    if (d.inSeconds < 60) {
      return '${(d.inMilliseconds / 1000).toStringAsFixed(1)}s';
    }
    if (d.inMinutes < 60) {
      final secs = d.inSeconds % 60;
      return '${d.inMinutes}m ${secs}s';
    }
    final mins = d.inMinutes % 60;
    return '${d.inHours}h ${mins.toString().padLeft(2, '0')}m';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.55);
    final style = theme.textTheme.labelSmall?.copyWith(color: muted);

    return Wrap(
      spacing: 12,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.schedule_outlined, size: 12, color: muted),
            const SizedBox(width: 4),
            Text('Prompted ${_formatClock(startedAt)}', style: style),
          ],
        ),
        if (duration != null)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.timer_outlined, size: 12, color: muted),
              const SizedBox(width: 4),
              Text('Took ${_formatDuration(duration!)}', style: style),
            ],
          ),
      ],
    );
  }
}
