import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../protocol/hippo_messages.dart';
import '../../services/hippo_client.dart';
import '../../theme/hippo_theme.dart';
import 'code_viewer.dart';
import 'diff_parser.dart';
import 'syntax_highlighter.dart';

String formatRelativeTime(DateTime? dt) {
  if (dt == null) return '';
  final diff = DateTime.now().difference(dt);
  if (diff.isNegative || diff.inSeconds < 45) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
  if (diff.inHours < 24) return '${diff.inHours}h ago';
  if (diff.inDays < 14) return '${diff.inDays}d ago';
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
  return '${months[dt.month - 1]} ${dt.day}';
}

class _SelectedDiffTarget {
  final GitCommitSummary? commit;
  final List<GitChangedFile> fileList;
  final int fileIndex;

  const _SelectedDiffTarget({
    required this.commit,
    required this.fileList,
    required this.fileIndex,
  });

  GitChangedFile get file => fileList[fileIndex];
  String? get commitHash => commit?.hash;
}

class GitDiffExplorer extends StatefulWidget {
  final HippoClient client;
  final Future<void> Function(String path, int? targetLine) onOpenInCodeViewer;

  const GitDiffExplorer({
    super.key,
    required this.client,
    required this.onOpenInCodeViewer,
  });

  @override
  State<GitDiffExplorer> createState() => _GitDiffExplorerState();
}

class _GitDiffExplorerState extends State<GitDiffExplorer> {
  final _searchCtrl = TextEditingController();
  bool _showSearch = false;
  String _query = '';
  bool _workingTreeExpanded = true;
  final Set<String> _expandedCommits = <String>{};
  bool _initializedAutoExpand = false;
  String? _lastWorkspaceId;
  _SelectedDiffTarget? _selectedTarget;
  String? _fallbackDiffSource;
  GitHistorySnapshot? _fallbackSnapshot;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  GitHistorySnapshot _effectiveSnapshot(HippoClient c) {
    final hist = c.gitHistory;
    if (hist != null) return hist;
    final rawDiff = c.currentDiff ?? '';
    final cached = _fallbackSnapshot;
    if (cached != null &&
        (identical(_fallbackDiffSource, rawDiff) ||
            _fallbackDiffSource == rawDiff)) {
      return cached;
    }
    final parsedFiles = changedFilesFromUnifiedDiff(rawDiff);
    final snapshot = GitHistorySnapshot(
      workspaceId: c.selectedWorkspaceId ?? '',
      isGitRepo: true,
      branch: null,
      workingFiles: parsedFiles,
      workingDiff: rawDiff,
      commits: const [],
      hasMoreCommits: false,
    );
    _fallbackDiffSource = rawDiff;
    _fallbackSnapshot = snapshot;
    return snapshot;
  }

  void _openFileTarget(_SelectedDiffTarget target) {
    final c = widget.client;
    final f = target.file;
    if (target.commitHash != null) {
      c.loadCommitFileDiff(
        commitHash: target.commitHash!,
        path: f.path,
        oldPath: f.oldPath,
      );
    } else {
      c.loadWorkingFileDiff(path: f.path);
    }
    setState(() => _selectedTarget = target);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = widget.client;
    if (_lastWorkspaceId != c.selectedWorkspaceId) {
      _lastWorkspaceId = c.selectedWorkspaceId;
      _selectedTarget = null;
      _expandedCommits.clear();
      _initializedAutoExpand = false;
    }
    final snap = _effectiveSnapshot(c);

    if (c.gitHistoryLoading && c.gitHistory == null && c.currentDiff == null) {
      return const Center(child: CircularProgressIndicator());
    }

    if (c.gitHistory != null && !c.gitHistory!.isGitRepo) {
      return Center(
        child: Padding(
          padding: HippoSpacing.p24,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.source_outlined,
                size: 36,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.45),
              ),
              const SizedBox(height: HippoSpacing.s16),
              Text(
                'Not a Git repository',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: HippoSpacing.s8),
              Text(
                'Initialize Git in this workspace to view working changes and commit diffs.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (!_initializedAutoExpand && c.gitHistory != null) {
      _initializedAutoExpand = true;
      if (snap.workingFiles.isEmpty && snap.commits.isNotEmpty) {
        _expandedCommits.add(snap.commits.first.hash);
      }
    }

    if (_selectedTarget != null) {
      final sel = _selectedTarget!;
      return _FileDiffDetailView(
        client: c,
        snapshot: snap,
        target: sel,
        onBack: () => setState(() => _selectedTarget = null),
        onSelectSibling: (newIdx) {
          _openFileTarget(
            _SelectedDiffTarget(
              commit: sel.commit,
              fileList: sel.fileList,
              fileIndex: newIdx,
            ),
          );
        },
        onOpenInCodeViewer: widget.onOpenInCodeViewer,
      );
    }

    final lowerQ = _query.trim().toLowerCase();
    final workingFiles = lowerQ.isEmpty
        ? snap.workingFiles
        : snap.workingFiles
              .where((f) => f.path.toLowerCase().contains(lowerQ))
              .toList();
    final commits = lowerQ.isEmpty
        ? snap.commits
        : snap.commits.where((cm) {
            if (cm.subject.toLowerCase().contains(lowerQ) ||
                cm.shortHash.toLowerCase().contains(lowerQ) ||
                cm.author.toLowerCase().contains(lowerQ)) {
              return true;
            }
            return cm.files.any((f) => f.path.toLowerCase().contains(lowerQ));
          }).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            HippoSpacing.s16,
            10,
            HippoSpacing.s8,
            8,
          ),
          child: Row(
            children: [
              if (snap.branch != null) ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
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
                        Icons.alt_route,
                        size: 14,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(width: 5),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 130),
                        child: Text(
                          snap.branch!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: Text(
                  '${snap.workingFiles.length} uncommitted • ${snap.commits.length} commits',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.62),
                  ),
                ),
              ),
              IconButton(
                icon: Icon(
                  _showSearch ? Icons.search_off : Icons.search,
                  size: 20,
                ),
                visualDensity: VisualDensity.compact,
                tooltip: 'Filter commits and files',
                onPressed: () {
                  setState(() {
                    _showSearch = !_showSearch;
                    if (!_showSearch) {
                      _searchCtrl.clear();
                      _query = '';
                    }
                  });
                },
              ),
              IconButton(
                icon: c.gitHistoryLoading
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh, size: 20),
                visualDensity: VisualDensity.compact,
                tooltip: 'Refresh git diff and commits',
                onPressed: () {
                  _initializedAutoExpand = false;
                  c.loadDiff();
                },
              ),
            ],
          ),
        ),
        if (_showSearch)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              HippoSpacing.s16,
              0,
              HippoSpacing.s16,
              10,
            ),
            child: TextField(
              controller: _searchCtrl,
              autofocus: true,
              onChanged: (q) => setState(() => _query = q),
              decoration: InputDecoration(
                hintText: 'Filter commits, hashes, or filenames...',
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                prefixIcon: const Icon(Icons.search, size: 18),
                suffixIcon: _query.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() => _query = '');
                        },
                      )
                    : null,
              ),
            ),
          ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: () => c.loadDiff(),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                HippoSpacing.s16,
                2,
                HippoSpacing.s16,
                HippoSpacing.s24,
              ),
              children: [
                _WorkingTreeDropdownSection(
                  files: workingFiles,
                  expanded: _workingTreeExpanded,
                  onToggle: () => setState(
                    () => _workingTreeExpanded = !_workingTreeExpanded,
                  ),
                  onTapFile: (idx) => _openFileTarget(
                    _SelectedDiffTarget(
                      commit: null,
                      fileList: workingFiles,
                      fileIndex: idx,
                    ),
                  ),
                ),
                if (snap.commits.isNotEmpty) ...[
                  const SizedBox(height: HippoSpacing.s16),
                  Padding(
                    padding: const EdgeInsets.only(left: 4, bottom: 8),
                    child: Row(
                      children: [
                        Text(
                          'COMMITS',
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.7,
                            color: theme.colorScheme.onSurface.withValues(
                              alpha: 0.6,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          'Tap a commit to expand changed files',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onSurface.withValues(
                              alpha: 0.48,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (commits.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 20),
                      child: Center(
                        child: Text(
                          'No commits matching "$_query"',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurface.withValues(
                              alpha: 0.6,
                            ),
                          ),
                        ),
                      ),
                    )
                  else
                    for (var i = 0; i < commits.length; i++) ...[
                      if (i > 0) const SizedBox(height: 10),
                      _CommitDropdownCard(
                        commit: commits[i],
                        filterQuery: lowerQ,
                        expanded:
                            _expandedCommits.contains(commits[i].hash) ||
                            (lowerQ.isNotEmpty &&
                                commits[i].files.any(
                                  (f) => f.path.toLowerCase().contains(lowerQ),
                                )),
                        onToggle: () {
                          setState(() {
                            final h = commits[i].hash;
                            if (_expandedCommits.contains(h)) {
                              _expandedCommits.remove(h);
                            } else {
                              _expandedCommits.add(h);
                            }
                          });
                        },
                        onTapFile: (fileIdx, visibleFiles) => _openFileTarget(
                          _SelectedDiffTarget(
                            commit: commits[i],
                            fileList: visibleFiles,
                            fileIndex: fileIdx,
                          ),
                        ),
                      ),
                    ],
                  if (snap.hasMoreCommits && lowerQ.isEmpty) ...[
                    const SizedBox(height: 12),
                    Center(
                      child: OutlinedButton.icon(
                        onPressed: c.gitHistoryLoading
                            ? null
                            : () => c.loadGitHistory(loadMore: true),
                        icon: const Icon(Icons.history, size: 17),
                        label: Text(
                          c.gitHistoryLoading
                              ? 'Loading commits...'
                              : 'Load older commits',
                        ),
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _WorkingTreeDropdownSection extends StatelessWidget {
  final List<GitChangedFile> files;
  final bool expanded;
  final VoidCallback onToggle;
  final ValueChanged<int> onTapFile;

  const _WorkingTreeDropdownSection({
    required this.files,
    required this.expanded,
    required this.onToggle,
    required this.onTapFile,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final totalAdd = files.fold<int>(0, (s, f) => s + f.additions);
    final totalDel = files.fold<int>(0, (s, f) => s + f.deletions);

    if (files.isEmpty) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: theme.dividerColor),
        ),
        child: Row(
          children: [
            Icon(
              Icons.check_circle_outline,
              size: 18,
              color: isDark ? const Color(0xFF4ADE80) : const Color(0xFF1A7F37),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Clean working tree — no uncommitted changes',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.72),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: theme.colorScheme.primary.withValues(alpha: 0.35),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  Icon(
                    expanded ? Icons.expand_more : Icons.chevron_right,
                    size: 20,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.75),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: isDark
                          ? const Color(0xFFFBBF24)
                          : const Color(0xFFD97706),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Uncommitted changes',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  _DiffNumbersPill(additions: totalAdd, deletions: totalDel),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(height: 1, color: theme.dividerColor),
            for (var i = 0; i < files.length; i++) ...[
              if (i > 0) Divider(height: 1, color: theme.dividerColor),
              _ChangedFileRow(file: files[i], onTap: () => onTapFile(i)),
            ],
          ],
        ],
      ),
    );
  }
}

class _CommitDropdownCard extends StatelessWidget {
  final GitCommitSummary commit;
  final String filterQuery;
  final bool expanded;
  final VoidCallback onToggle;
  final void Function(int fileIdx, List<GitChangedFile> visibleFiles) onTapFile;

  const _CommitDropdownCard({
    required this.commit,
    required this.filterQuery,
    required this.expanded,
    required this.onToggle,
    required this.onTapFile,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final visibleFiles = filterQuery.isEmpty
        ? commit.files
        : commit.files
              .where((f) => f.path.toLowerCase().contains(filterQuery))
              .toList();
    final displayFiles = visibleFiles.isEmpty && filterQuery.isNotEmpty
        ? commit.files
        : visibleFiles;
    final relTime = formatRelativeTime(commit.authoredAt);

    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.dividerColor),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 14, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(
                      expanded ? Icons.expand_more : Icons.chevron_right,
                      size: 20,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: theme.colorScheme.primary.withValues(
                                  alpha: 0.1,
                                ),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: theme.colorScheme.primary.withValues(
                                    alpha: 0.28,
                                  ),
                                ),
                              ),
                              child: Text(
                                commit.shortHash,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: theme.colorScheme.primary,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                commit.subject.isEmpty
                                    ? '(no commit message)'
                                    : commit.subject,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  height: 1.3,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                [
                                  commit.author,
                                  if (relTime.isNotEmpty) relTime,
                                  '${commit.files.length} ${commit.files.length == 1 ? 'file' : 'files'}',
                                ].join(' • '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: theme.colorScheme.onSurface.withValues(
                                    alpha: 0.6,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            _DiffNumbersPill(
                              additions: commit.totalAdditions,
                              deletions: commit.totalDeletions,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(height: 1, color: theme.dividerColor),
            if (displayFiles.isEmpty)
              Padding(
                padding: const EdgeInsets.all(14),
                child: Text(
                  'No file changes in this commit.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              )
            else
              for (var i = 0; i < displayFiles.length; i++) ...[
                if (i > 0) Divider(height: 1, color: theme.dividerColor),
                _ChangedFileRow(
                  file: displayFiles[i],
                  onTap: () => onTapFile(i, displayFiles),
                ),
              ],
          ],
        ],
      ),
    );
  }
}

class _ChangedFileRow extends StatelessWidget {
  final GitChangedFile file;
  final VoidCallback onTap;

  const _ChangedFileRow({required this.file, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final name = fileNameOnly(file.path);
    final dir = parentDirPath(file.path);

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            GitStatusBadge(status: file.status),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (dir.isNotEmpty || file.oldPath != null)
                    Text(
                      file.oldPath != null ? 'from ${file.oldPath}' : dir,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.56,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (file.isBinary)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: theme.dividerColor),
                ),
                child: Text('BIN', style: theme.textTheme.labelSmall),
              )
            else
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _DiffNumbersPill(
                    additions: file.additions,
                    deletions: file.deletions,
                  ),
                  const SizedBox(width: 6),
                  DiffStatMeter(
                    additions: file.additions,
                    deletions: file.deletions,
                  ),
                ],
              ),
            const SizedBox(width: 4),
            Icon(
              Icons.chevron_right,
              size: 18,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.42),
            ),
          ],
        ),
      ),
    );
  }
}

class _DiffNumbersPill extends StatelessWidget {
  final int additions;
  final int deletions;

  const _DiffNumbersPill({required this.additions, required this.deletions});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final addColor = isDark ? const Color(0xFF4ADE80) : const Color(0xFF1A7F37);
    final delColor = isDark ? const Color(0xFFF87171) : const Color(0xFFCF222E);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (additions > 0 || deletions == 0)
          Text(
            '+$additions',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: addColor,
            ),
          ),
        if (deletions > 0) ...[
          const SizedBox(width: 4),
          Text(
            '-$deletions',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: delColor,
            ),
          ),
        ],
      ],
    );
  }
}

class DiffStatMeter extends StatelessWidget {
  final int additions;
  final int deletions;

  const DiffStatMeter({
    super.key,
    required this.additions,
    required this.deletions,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final addColor = isDark ? const Color(0xFF3FB950) : const Color(0xFF1A7F37);
    final delColor = isDark ? const Color(0xFFF85149) : const Color(0xFFCF222E);
    final neutralColor = theme.colorScheme.onSurface.withValues(alpha: 0.14);

    final total = additions + deletions;
    var greenBlocks = 0;
    var redBlocks = 0;
    if (total > 0) {
      if (total <= 5) {
        greenBlocks = additions;
        redBlocks = deletions;
      } else {
        greenBlocks = additions == 0
            ? 0
            : math.max(1, ((additions / total) * 5).round());
        redBlocks = deletions == 0
            ? 0
            : math.max(1, ((deletions / total) * 5).round());
        while (greenBlocks + redBlocks > 5) {
          if (greenBlocks >= redBlocks && greenBlocks > 1) {
            greenBlocks--;
          } else if (redBlocks > 1) {
            redBlocks--;
          } else {
            break;
          }
        }
      }
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < 5; i++) ...[
          if (i > 0) const SizedBox(width: 2),
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(1.5),
              color: i < greenBlocks
                  ? addColor
                  : (i < greenBlocks + redBlocks ? delColor : neutralColor),
            ),
          ),
        ],
      ],
    );
  }
}

class _FileDiffDetailView extends StatefulWidget {
  final HippoClient client;
  final GitHistorySnapshot snapshot;
  final _SelectedDiffTarget target;
  final VoidCallback onBack;
  final ValueChanged<int> onSelectSibling;
  final Future<void> Function(String path, int? targetLine) onOpenInCodeViewer;

  const _FileDiffDetailView({
    required this.client,
    required this.snapshot,
    required this.target,
    required this.onBack,
    required this.onSelectSibling,
    required this.onOpenInCodeViewer,
  });

  @override
  State<_FileDiffDetailView> createState() => _FileDiffDetailViewState();
}

class _FileDiffDetailViewState extends State<_FileDiffDetailView> {
  final _vCtrl = ScrollController();
  final _hCtrl = ScrollController();
  bool _showFullFile = false;
  bool _wrapLines = false;
  final Map<int, int> _expandedCounts = {};
  String? _activeKey;
  int _currentHunkNavIdx = 0;
  String? _parsedSource;
  List<ParsedFileDiff> _parsedFiles = const [];
  String? _fullLinesSource;
  List<String>? _fullLines;
  int? _rowsSignature;
  List<DiffDisplayRow> _rowsCache = const [];
  List<int> _hunkRowIndicesCache = const [];

  @override
  void dispose() {
    _vCtrl.dispose();
    _hCtrl.dispose();
    super.dispose();
  }

  // Parsing the whole diff on every setState (wrap toggle, expand gap, font
  // size, hunk navigation) dominated the diff screen. Keyed by source identity.
  List<ParsedFileDiff> _parseDiff(String raw) {
    if (identical(_parsedSource, raw)) return _parsedFiles;
    final parsed = parseUnifiedDiff(raw);
    _parsedSource = raw;
    _parsedFiles = parsed;
    return parsed;
  }

  List<String> _splitFullLines(String content) {
    if (identical(_fullLinesSource, content) && _fullLines != null) {
      return _fullLines!;
    }
    final lines = splitFileLinesPreservingContent(content);
    _fullLinesSource = content;
    _fullLines = lines;
    return lines;
  }

  void _syncKey(String key) {
    if (_activeKey != key) {
      _activeKey = key;
      _expandedCounts.clear();
      _currentHunkNavIdx = 0;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _vCtrl.hasClients) _vCtrl.jumpTo(0);
      });
    }
  }

  ParsedFileDiff? _findParsedDiff(
    GitChangedFile file,
    DiffFileDetail? detail,
    GitHistorySnapshot snap,
  ) {
    final raw =
        detail?.diff ??
        (widget.target.commitHash == null ? snap.workingDiff : '');
    if (raw.trim().isEmpty) return null;
    final parsed = _parseDiff(raw);
    for (final p in parsed) {
      if (p.newPath == file.path ||
          p.oldPath == file.path ||
          (file.oldPath != null && p.oldPath == file.oldPath)) {
        return p;
      }
    }
    if (detail != null && parsed.isNotEmpty) return parsed.first;
    return null;
  }

  void _jumpToHunkRowIndex(List<int> hunkRowIndices, int delta) {
    if (hunkRowIndices.isEmpty || !_vCtrl.hasClients) return;
    setState(() {
      _currentHunkNavIdx =
          (_currentHunkNavIdx + delta + hunkRowIndices.length) %
          hunkRowIndices.length;
    });
    final rowIndex = hunkRowIndices[_currentHunkNavIdx];
    final approxOffset = (rowIndex * 21.0 - 48.0).clamp(
      0.0,
      _vCtrl.position.maxScrollExtent,
    );
    _vCtrl.animateTo(
      approxOffset,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = widget.client;
    final file = widget.target.file;
    final commit = widget.target.commit;
    final cacheKey = HippoClient.diffFileKey(
      widget.target.commitHash,
      file.path,
    );
    _syncKey(cacheKey);

    final detail = c.diffFileCache[cacheKey];
    final isLoading = c.loadingDiffFileKey == cacheKey && detail == null;
    final parsedFile = _findParsedDiff(file, detail, widget.snapshot);
    final fileContent = detail?.fileContent;
    final fullLines = fileContent != null ? _splitFullLines(fileContent) : null;

    final rowsSignature = Object.hash(
      parsedFile,
      fullLines,
      _showFullFile,
      file.status,
      Object.hashAll(
        _expandedCounts.entries.map((e) => Object.hash(e.key, e.value)),
      ),
    );
    List<DiffDisplayRow> rows;
    List<int> hunkRowIndices;
    if (_rowsSignature == rowsSignature) {
      rows = _rowsCache;
      hunkRowIndices = _hunkRowIndicesCache;
    } else {
      rows = <DiffDisplayRow>[];
      hunkRowIndices = <int>[];
      if (_showFullFile) {
        final fullDiffLines = buildFullFileWithDiff(
          fullContent: fileContent,
          fileDiff: parsedFile,
          status: file.status,
        );
        var inChange = false;
        for (var i = 0; i < fullDiffLines.length; i++) {
          final l = fullDiffLines[i];
          rows.add(DiffCodeDisplayRow(l));
          final changed = l.kind != DiffLineKind.context;
          if (changed && !inChange) {
            hunkRowIndices.add(i);
          }
          inChange = changed;
        }
      } else if (parsedFile != null) {
        final built = buildExpandableHunkRows(
          fileDiff: parsedFile,
          fullNewLines: fullLines,
          expandedCounts: _expandedCounts,
        );
        rows.addAll(built);
        for (var i = 0; i < rows.length; i++) {
          if (rows[i] is DiffHunkDividerRow &&
              !(rows[i] as DiffHunkDividerRow).isTrailing) {
            hunkRowIndices.add(i);
          }
        }
      }
      _rowsSignature = rowsSignature;
      _rowsCache = rows;
      _hunkRowIndicesCache = hunkRowIndices;
    }

    final additions = parsedFile?.additions ?? file.additions;
    final deletions = parsedFile?.deletions ?? file.deletions;
    final firstChangedLine = parsedFile?.hunks.firstOrNull?.newStart;
    final lang = languageMetaForPath(file.path).language;
    final palette = SyntaxPalette.forBrightness(theme.brightness);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Sticky File Header
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 6, 12, 6),
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back, size: 20),
                tooltip: 'Back to commits',
                onPressed: widget.onBack,
              ),
              GitStatusBadge(status: file.status),
              const SizedBox(width: 8),
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: file.path));
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('Copied ${file.path}')),
                    );
                  },
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        fileNameOnly(file.path),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        commit == null
                            ? (parentDirPath(file.path).isEmpty
                                  ? 'Working tree'
                                  : '${parentDirPath(file.path)} • Working tree')
                            : '${commit.shortHash} • ${commit.subject}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.6,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (!file.isBinary)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    _DiffNumbersPill(
                      additions: additions,
                      deletions: deletions,
                    ),
                    const SizedBox(height: 3),
                    DiffStatMeter(additions: additions, deletions: deletions),
                  ],
                ),
            ],
          ),
        ),
        if (file.oldPath != null && file.oldPath != file.path)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            decoration: BoxDecoration(
              color: theme.colorScheme.surface,
              border: Border(top: BorderSide(color: theme.dividerColor)),
            ),
            child: Text(
              'Renamed from ${file.oldPath} → ${file.path}',
              style: theme.textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                color: theme.colorScheme.onSurface.withValues(alpha: 0.72),
              ),
            ),
          ),
        // Control Bar
        Container(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            border: Border(
              top: BorderSide(color: theme.dividerColor),
              bottom: BorderSide(color: theme.dividerColor),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _DiffModePill(
                        showFullFile: _showFullFile,
                        onChanged: (full) => setState(() {
                          _showFullFile = full;
                          _currentHunkNavIdx = 0;
                        }),
                      ),
                      const SizedBox(width: 8),
                      if (hunkRowIndices.isNotEmpty) ...[
                        _MiniStepperButton(
                          icon: Icons.keyboard_arrow_up,
                          tooltip: 'Previous change',
                          onTap: () => _jumpToHunkRowIndex(hunkRowIndices, -1),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            '${(_currentHunkNavIdx % hunkRowIndices.length) + 1}/${hunkRowIndices.length}',
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontFamily: 'monospace',
                            ),
                          ),
                        ),
                        _MiniStepperButton(
                          icon: Icons.keyboard_arrow_down,
                          tooltip: 'Next change',
                          onTap: () => _jumpToHunkRowIndex(hunkRowIndices, 1),
                        ),
                        const SizedBox(width: 8),
                      ],
                      _DiffChipButton(
                        label: _wrapLines ? 'Wrap: On' : 'Wrap',
                        active: _wrapLines,
                        onTap: () => setState(() => _wrapLines = !_wrapLines),
                      ),
                    ],
                  ),
                ),
              ),
              if (file.status != 'D') ...[
                const SizedBox(width: 6),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  icon: const Icon(Icons.open_in_new, size: 15),
                  label: const Text('Open'),
                  onPressed: () =>
                      widget.onOpenInCodeViewer(file.path, firstChangedLine),
                ),
              ],
            ],
          ),
        ),
        if (isLoading && parsedFile != null)
          const LinearProgressIndicator(minHeight: 2),
        // GitHub-style Diff Body
        Expanded(
          child: isLoading && parsedFile == null
              ? const Center(child: CircularProgressIndicator())
              : file.isBinary || (parsedFile != null && parsedFile.isBinary)
              ? _DiffEmptyNotice(
                  icon: Icons.memory_outlined,
                  title: 'Binary file modified',
                  subtitle: 'Binary file changes cannot be displayed as text.',
                )
              : rows.isEmpty
              ? _DiffEmptyNotice(
                  icon: Icons.info_outline,
                  title: file.status == 'A' || file.status == 'U'
                      ? 'Empty file created'
                      : 'No textual line changes',
                  subtitle: (parsedFile?.metadataNotes.isNotEmpty == true)
                      ? parsedFile!.metadataNotes.join('\n')
                      : 'File mode or metadata changed with 0 diff lines.',
                )
              : _GitHubDiffTable(
                  rows: rows,
                  language: lang,
                  palette: palette,
                  wrapLines: _wrapLines,
                  vCtrl: _vCtrl,
                  hCtrl: _hCtrl,
                  onExpandGap: (gapIdx, amount) {
                    setState(() {
                      _expandedCounts[gapIdx] =
                          (_expandedCounts[gapIdx] ?? 0) + amount;
                    });
                  },
                ),
        ),
        // Bottom sibling file navigation inside commit/working tree
        if (widget.target.fileList.length > 1)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: theme.colorScheme.surface,
              border: Border(top: BorderSide(color: theme.dividerColor)),
            ),
            child: Row(
              children: [
                TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: widget.target.fileIndex > 0
                      ? () =>
                            widget.onSelectSibling(widget.target.fileIndex - 1)
                      : null,
                  icon: const Icon(Icons.chevron_left, size: 18),
                  label: const Text('Prev file'),
                ),
                const Spacer(),
                Text(
                  'File ${widget.target.fileIndex + 1} of ${widget.target.fileList.length}',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
                  ),
                ),
                const Spacer(),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed:
                      widget.target.fileIndex + 1 <
                          widget.target.fileList.length
                      ? () =>
                            widget.onSelectSibling(widget.target.fileIndex + 1)
                      : null,
                  iconAlignment: IconAlignment.end,
                  icon: const Icon(Icons.chevron_right, size: 18),
                  label: const Text('Next file'),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _GitHubDiffTable extends StatelessWidget {
  final List<DiffDisplayRow> rows;
  final CodeLanguage language;
  final SyntaxPalette palette;
  final bool wrapLines;
  final ScrollController vCtrl;
  final ScrollController hCtrl;
  final void Function(int gapIndex, int amount) onExpandGap;

  // Only one diff detail is visible at a time, and its row list is stable
  // across rebuilds (see `_FileDiffDetailViewState`), so cache the O(rows)
  // width and max-line-number scans here instead of redoing them every build.
  static List<DiffDisplayRow>? _measuredRowsRef;
  static double _measuredContentWidth = 0;
  static int _measuredMaxLineNum = 1;

  const _GitHubDiffTable({
    required this.rows,
    required this.language,
    required this.palette,
    required this.wrapLines,
    required this.vCtrl,
    required this.hCtrl,
    required this.onExpandGap,
  });

  double _measureMaxWidth(TextStyle style) {
    final candidates = <String>[];
    for (final r in rows) {
      if (r is DiffCodeDisplayRow) {
        final t = r.line.text;
        if (candidates.length < 3) {
          candidates.add(t);
        } else {
          var minIdx = 0;
          for (var i = 1; i < candidates.length; i++) {
            if (candidates[i].length < candidates[minIdx].length) {
              minIdx = i;
            }
          }
          if (t.length > candidates[minIdx].length) {
            candidates[minIdx] = t;
          }
        }
      }
    }
    var maxTextW = 0.0;
    final painter = TextPainter(textDirection: TextDirection.ltr, maxLines: 1);
    for (final s in candidates) {
      painter.text = TextSpan(
        text: s.replaceAll('\t', '    '),
        style: style.copyWith(fontWeight: FontWeight.w600),
      );
      painter.layout();
      if (painter.width > maxTextW) maxTextW = painter.width;
    }
    return maxTextW + 160;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    const fontSize = 12.0;
    const baseStyle = TextStyle(
      fontFamily: 'monospace',
      fontSize: fontSize,
      height: 1.48,
    );

    if (!identical(_measuredRowsRef, rows)) {
      _measuredRowsRef = rows;
      _measuredContentWidth = _measureMaxWidth(baseStyle);
      _measuredMaxLineNum = rows.fold<int>(1, (acc, r) {
        if (r is! DiffCodeDisplayRow) return acc;
        return math.max(
          acc,
          math.max(r.line.oldLine ?? 0, r.line.newLine ?? 0),
        );
      });
    }
    final maxLineNum = _measuredMaxLineNum;
    final digits = math.max(3, maxLineNum.toString().length);
    final numColWidth = digits * 7.6 + 10;

    final colors = _DiffColors.forBrightness(isDark, theme);

    Widget buildRow(DiffDisplayRow row, double? fixedRowWidth) {
      if (row is DiffHunkDividerRow) {
        return Container(
          width: fixedRowWidth,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: colors.hunkBg,
            border: Border(
              top: BorderSide(color: theme.dividerColor),
              bottom: BorderSide(color: theme.dividerColor),
            ),
          ),
          child: Row(
            children: [
              if (row.canExpand) ...[
                _ExpandContextButton(
                  label: row.hiddenCount <= 20
                      ? 'Expand ${row.hiddenCount}'
                      : 'Expand 20',
                  icon: Icons.unfold_more,
                  color: colors.hunkFg,
                  onTap: () =>
                      onExpandGap(row.gapIndex, math.min(20, row.hiddenCount)),
                ),
                if (row.hiddenCount > 20) ...[
                  const SizedBox(width: 6),
                  _ExpandContextButton(
                    label: 'All (${row.hiddenCount})',
                    icon: Icons.expand,
                    color: colors.hunkFg,
                    onTap: () => onExpandGap(row.gapIndex, row.hiddenCount),
                  ),
                ],
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  row.headerLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: baseStyle.copyWith(
                    color: colors.hunkFg,
                    fontSize: 11.5,
                  ),
                ),
              ),
            ],
          ),
        );
      }

      final line = (row as DiffCodeDisplayRow).line;
      final (
        rowBg,
        gutterBg,
        signChar,
        signColor,
        inlineColor,
      ) = switch (line.kind) {
        DiffLineKind.added => (
          colors.addRowBg,
          colors.addGutterBg,
          '+',
          colors.addAccent,
          colors.addInlineBg,
        ),
        DiffLineKind.removed => (
          colors.delRowBg,
          colors.delGutterBg,
          '-',
          colors.delAccent,
          colors.delInlineBg,
        ),
        DiffLineKind.context => (
          Colors.transparent,
          colors.ctxGutterBg,
          ' ',
          colors.ctxNum,
          Colors.transparent,
        ),
      };

      final overlays = [
        for (final r in line.emphasisRanges)
          HighlightOverlay(start: r.start, end: r.end, background: inlineColor),
      ];

      final spans = CodeDocumentHighlighter.highlightSingleLine(
        line.text,
        language,
        baseStyle,
        palette,
        overlays: overlays,
      );

      final codeWidget = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1.5),
        child: Text.rich(
          TextSpan(children: spans),
          maxLines: wrapLines ? null : 1,
          softWrap: wrapLines,
        ),
      );

      final rowChild = Row(
        crossAxisAlignment: wrapLines
            ? CrossAxisAlignment.stretch
            : CrossAxisAlignment.center,
        children: [
          // Old line number
          Container(
            width: numColWidth,
            color: gutterBg,
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
            alignment: Alignment.topRight,
            child: Text(
              line.oldLine?.toString() ?? '',
              style: baseStyle.copyWith(
                color: line.kind == DiffLineKind.removed
                    ? colors.delAccent
                    : colors.ctxNum,
                fontSize: 11,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          // New line number
          Container(
            width: numColWidth,
            color: gutterBg,
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
            alignment: Alignment.topRight,
            child: Text(
              line.newLine?.toString() ?? '',
              style: baseStyle.copyWith(
                color: line.kind == DiffLineKind.added
                    ? colors.addAccent
                    : colors.ctxNum,
                fontSize: 11,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          // + / - sign column
          Container(
            width: 18,
            color: gutterBg,
            padding: const EdgeInsets.symmetric(vertical: 1.5),
            alignment: Alignment.topCenter,
            child: Text(
              signChar,
              style: baseStyle.copyWith(
                color: signColor,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          Expanded(child: codeWidget),
        ],
      );

      return Container(
        width: fixedRowWidth,
        color: rowBg,
        child: wrapLines ? IntrinsicHeight(child: rowChild) : rowChild,
      );
    }

    if (wrapLines) {
      return SelectionArea(
        child: Scrollbar(
          controller: vCtrl,
          child: ListView.builder(
            controller: vCtrl,
            itemCount: rows.length,
            itemBuilder: (context, idx) => buildRow(rows[idx], null),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final contentWidth = math.max(
          constraints.maxWidth,
          _measuredContentWidth + numColWidth * 2 + 24,
        );
        return Scrollbar(
          controller: hCtrl,
          child: SingleChildScrollView(
            controller: hCtrl,
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: contentWidth,
              height: constraints.maxHeight,
              child: SelectionArea(
                child: Scrollbar(
                  controller: vCtrl,
                  child: ListView.builder(
                    controller: vCtrl,
                    itemCount: rows.length,
                    itemBuilder: (context, idx) =>
                        buildRow(rows[idx], contentWidth),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _DiffColors {
  final Color addRowBg;
  final Color addGutterBg;
  final Color addInlineBg;
  final Color addAccent;
  final Color delRowBg;
  final Color delGutterBg;
  final Color delInlineBg;
  final Color delAccent;
  final Color ctxGutterBg;
  final Color ctxNum;
  final Color hunkBg;
  final Color hunkFg;

  const _DiffColors({
    required this.addRowBg,
    required this.addGutterBg,
    required this.addInlineBg,
    required this.addAccent,
    required this.delRowBg,
    required this.delGutterBg,
    required this.delInlineBg,
    required this.delAccent,
    required this.ctxGutterBg,
    required this.ctxNum,
    required this.hunkBg,
    required this.hunkFg,
  });

  factory _DiffColors.forBrightness(bool isDark, ThemeData theme) {
    if (isDark) {
      return _DiffColors(
        addRowBg: const Color(0xFF0E291A),
        addGutterBg: const Color(0xFF133A24),
        addInlineBg: const Color(0xFF21613C),
        addAccent: const Color(0xFF4ADE80),
        delRowBg: const Color(0xFF2D1216),
        delGutterBg: const Color(0xFF41181E),
        delInlineBg: const Color(0xFF70242E),
        delAccent: const Color(0xFFF87171),
        ctxGutterBg: theme.colorScheme.surface.withValues(alpha: 0.65),
        ctxNum: theme.colorScheme.onSurface.withValues(alpha: 0.4),
        hunkBg: const Color(0xFF132033),
        hunkFg: const Color(0xFF79C0FF),
      );
    }
    return _DiffColors(
      addRowBg: const Color(0xFFE6FFEC),
      addGutterBg: const Color(0xFFCCFFD8),
      addInlineBg: const Color(0xFFABF2BC),
      addAccent: const Color(0xFF1A7F37),
      delRowBg: const Color(0xFFFFEBE9),
      delGutterBg: const Color(0xFFFFD7D5),
      delInlineBg: const Color(0xFFFF8182).withValues(alpha: 0.45),
      delAccent: const Color(0xFFCF222E),
      ctxGutterBg: theme.colorScheme.surface,
      ctxNum: theme.colorScheme.onSurface.withValues(alpha: 0.42),
      hunkBg: const Color(0xFFDDF4FF),
      hunkFg: const Color(0xFF0969DA),
    );
  }
}

class _ExpandContextButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;

  const _ExpandContextButton({
    required this.label,
    required this.icon,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DiffModePill extends StatelessWidget {
  final bool showFullFile;
  final ValueChanged<bool> onChanged;

  const _DiffModePill({required this.showFullFile, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
        color: theme.scaffoldBackgroundColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.dividerColor),
      ),
      padding: const EdgeInsets.all(2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _pillItem(
            theme,
            label: 'Changes',
            selected: !showFullFile,
            onTap: () => onChanged(false),
          ),
          _pillItem(
            theme,
            label: 'Full file',
            selected: showFullFile,
            onTap: () => onChanged(true),
          ),
        ],
      ),
    );
  }

  Widget _pillItem(
    ThemeData theme, {
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: selected
              ? theme.colorScheme.primary.withValues(alpha: 0.14)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            fontWeight: FontWeight.w600,
            color: selected
                ? theme.colorScheme.primary
                : theme.colorScheme.onSurface.withValues(alpha: 0.65),
          ),
        ),
      ),
    );
  }
}

class _DiffChipButton extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _DiffChipButton({
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: active
              ? theme.colorScheme.primary.withValues(alpha: 0.14)
              : theme.scaffoldBackgroundColor,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active ? theme.colorScheme.primary : theme.dividerColor,
          ),
        ),
        child: Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            fontWeight: FontWeight.w600,
            color: active ? theme.colorScheme.primary : null,
          ),
        ),
      ),
    );
  }
}

class _MiniStepperButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  const _MiniStepperButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Container(
        width: 24,
        height: 24,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: theme.scaffoldBackgroundColor,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: theme.dividerColor),
        ),
        child: Icon(icon, size: 16),
      ),
    );
  }
}

class _DiffEmptyNotice extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;

  const _DiffEmptyNotice({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: HippoSpacing.p24,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 32,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.45),
            ),
            const SizedBox(height: HippoSpacing.s8),
            Text(
              title,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
