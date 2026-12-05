import 'package:flutter/material.dart';
import '../../protocol/hippo_messages.dart';
import '../../services/hippo_client.dart';
import '../../theme/hippo_theme.dart';

/// Displays pending workstation approvals as a direct stacked popup deck over
/// any active tab, automatically expanding whenever a new approval arrives.
class ApprovalOverlay extends StatefulWidget {
  final HippoClient client;

  const ApprovalOverlay({super.key, required this.client});

  @override
  State<ApprovalOverlay> createState() => ApprovalOverlayState();
}

class ApprovalOverlayState extends State<ApprovalOverlay> {
  bool _collapsed = false;
  int _lastCount = 0;
  String? _lastTopId;
  bool _busy = false;

  void expand() {
    if (!mounted) return;
    setState(() => _collapsed = false);
  }

  Future<void> _handleDecision(PendingApproval item, bool approved) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.client.decideApproval(item, approved);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.client.approvalsNotifier,
      builder: (context, _) {
        final items = widget.client.pendingApprovals;
        if (items.isEmpty) {
          _lastCount = 0;
          _lastTopId = null;
          _collapsed = false;
          return const SizedBox.shrink();
        }

        final topId = items.first.approvalId;
        if (items.length > _lastCount ||
            (topId != _lastTopId && _lastCount == 0)) {
          _collapsed = false;
        }
        _lastCount = items.length;
        _lastTopId = topId;

        if (_collapsed) {
          return _buildCollapsedPill(context, items.length);
        }
        return _buildStackedModal(context, items);
      },
    );
  }

  Widget _buildCollapsedPill(BuildContext context, int count) {
    final theme = Theme.of(context);
    return Positioned(
      right: HippoSpacing.s16,
      bottom: HippoSpacing.s16,
      child: Material(
        elevation: 6,
        color: theme.colorScheme.primary,
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          key: const ValueKey('approval_collapsed_pill'),
          borderRadius: BorderRadius.circular(999),
          onTap: expand,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.verified_user_outlined,
                  size: 18,
                  color: theme.colorScheme.onPrimary,
                ),
                const SizedBox(width: 8),
                Text(
                  '$count ${count == 1 ? 'approval' : 'approvals'} pending',
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: theme.colorScheme.onPrimary,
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

  Widget _buildStackedModal(BuildContext context, List<PendingApproval> items) {
    final theme = Theme.of(context);
    final visibleDepth = items.length > 3 ? 3 : items.length;

    return Positioned.fill(
      child: Material(
        color: Colors.black.withValues(alpha: 0.48),
        child: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: HippoSpacing.s16,
                vertical: HippoSpacing.s24,
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.topCenter,
                  children: [
                    for (int depth = visibleDepth - 1; depth >= 1; depth--)
                      Positioned(
                        top: depth * 12.0,
                        left: depth * 10.0,
                        right: depth * 10.0,
                        child: _buildBackdropCard(theme, items[depth], depth),
                      ),
                    _buildFrontCard(theme, items.first, items.length),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBackdropCard(ThemeData theme, PendingApproval item, int depth) {
    return IgnorePointer(
      child: Container(
        height: 220,
        decoration: BoxDecoration(
          color: theme.cardTheme.color ?? theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: theme.dividerColor),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.14),
              blurRadius: 16,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        padding: HippoSpacing.p16,
        alignment: Alignment.topLeft,
        child: Opacity(
          opacity: depth == 1 ? 0.5 : 0.3,
          child: Text(
            item.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall,
          ),
        ),
      ),
    );
  }

  Widget _buildFrontCard(
    ThemeData theme,
    PendingApproval item,
    int totalCount,
  ) {
    final screenH = MediaQuery.of(context).size.height;
    return Container(
      key: ValueKey('approval_popup_${item.approvalId}'),
      decoration: BoxDecoration(
        color: theme.cardTheme.color ?? theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: theme.dividerColor),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.22),
            blurRadius: 28,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Padding(
        padding: HippoSpacing.p16,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.verified_user_outlined,
                        size: 14,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        totalCount > 1
                            ? 'Approval 1 of $totalCount'
                            : 'Approval Required',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: theme.colorScheme.primary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
                const Spacer(),
                IconButton(
                  key: const ValueKey('approval_minimize_btn'),
                  tooltip: 'Minimize to peek screen',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.keyboard_arrow_down_rounded),
                  onPressed: () => setState(() => _collapsed = true),
                ),
              ],
            ),
            const SizedBox(height: HippoSpacing.s8),
            Text(
              item.title,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: HippoSpacing.s16),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: screenH * 0.34),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.scaffoldBackgroundColor,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: theme.dividerColor),
                ),
                child: SingleChildScrollView(
                  child: SelectableText(
                    item.commandOrDiff,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      height: 1.45,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: HippoSpacing.s16),
            Row(
              children: [
                if (totalCount > 1)
                  Expanded(
                    child: Text(
                      '+${totalCount - 1} queued behind',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.6,
                        ),
                      ),
                    ),
                  )
                else
                  const Spacer(),
                const SizedBox(width: HippoSpacing.s8),
                OutlinedButton(
                  key: const ValueKey('approval_reject_btn'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(84, 42),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                  ),
                  onPressed: _busy ? null : () => _handleDecision(item, false),
                  child: const Text('Reject'),
                ),
                const SizedBox(width: HippoSpacing.s8),
                FilledButton(
                  key: const ValueKey('approval_approve_btn'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(92, 42),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 10,
                    ),
                  ),
                  onPressed: _busy ? null : () => _handleDecision(item, true),
                  child: Text(_busy ? 'Working...' : 'Approve'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
