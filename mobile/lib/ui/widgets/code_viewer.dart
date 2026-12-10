import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../protocol/hippo_messages.dart';
import '../../services/hippo_client.dart';
import '../../theme/hippo_theme.dart';
import 'diff_viewer.dart';
import 'hippo_shared_widgets.dart';
import 'markdown_message_body.dart';
import 'media_viewer.dart';
import 'syntax_highlighter.dart';

String formatByteSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    final kb = bytes / 1024;
    return kb >= 10
        ? '${kb.toStringAsFixed(0)} KB'
        : '${kb.toStringAsFixed(1)} KB';
  }
  final mb = bytes / (1024 * 1024);
  return '${mb.toStringAsFixed(1)} MB';
}

String parentDirPath(String path) {
  final norm = path.replaceAll('\\', '/');
  final idx = norm.lastIndexOf('/');
  return idx <= 0 ? '' : norm.substring(0, idx);
}

String fileNameOnly(String path) {
  final norm = path.replaceAll('\\', '/');
  final idx = norm.lastIndexOf('/');
  return idx == -1 ? norm : norm.substring(idx + 1);
}

class CodeTabWorkspace extends StatefulWidget {
  final HippoClient client;
  final bool showDiff;
  final ValueChanged<bool> onShowDiffChanged;

  const CodeTabWorkspace({
    super.key,
    required this.client,
    required this.showDiff,
    required this.onShowDiffChanged,
  });

  @override
  State<CodeTabWorkspace> createState() => _CodeTabWorkspaceState();
}

class _CodeTabWorkspaceState extends State<CodeTabWorkspace> {
  late final PageController _pageCtrl;

  @override
  void initState() {
    super.initState();
    _pageCtrl = PageController(initialPage: widget.showDiff ? 1 : 0);
  }

  @override
  void didUpdateWidget(covariant CodeTabWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.showDiff != widget.showDiff && _pageCtrl.hasClients) {
      final targetPage = widget.showDiff ? 1 : 0;
      final currentPage = _pageCtrl.page?.round();
      if (currentPage != targetPage) {
        _pageCtrl.animateToPage(
          targetPage,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
    }
  }

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  void _setShowDiff(bool wantDiff) {
    if (wantDiff != widget.showDiff) {
      widget.onShowDiffChanged(wantDiff);
    }
    if (wantDiff && !widget.client.gitHistoryLoading) {
      widget.client.loadDiff();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    return ListenableBuilder(
      listenable: c.codeNotifier,
      builder: (context, _) {
        final theme = Theme.of(context);
        if (c.workspaces.isEmpty) {
          return Center(
            child: Padding(
              padding: HippoSpacing.p24,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.folder_off_outlined,
                    size: 36,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.45),
                  ),
                  const SizedBox(height: HippoSpacing.s16),
                  Text(
                    'No workspace registered',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s8),
                  Text(
                    'Register a folder on your workstation with `hippo workspace add` to browse files and diffs.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.65,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                HippoSpacing.s16,
                12,
                HippoSpacing.s16,
                8,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: SegmentedButton<bool>(
                      showSelectedIcon: false,
                      segments: const [
                        ButtonSegment(
                          value: false,
                          icon: Icon(Icons.folder_open_outlined, size: 17),
                          label: Text('Files'),
                        ),
                        ButtonSegment(
                          value: true,
                          icon: Icon(Icons.difference_outlined, size: 17),
                          label: Text('Diff'),
                        ),
                      ],
                      selected: {widget.showDiff},
                      onSelectionChanged: (s) => _setShowDiff(s.first),
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: theme.dividerColor),
            Expanded(
              child: PageView(
                controller: _pageCtrl,
                onPageChanged: (page) => _setShowDiff(page == 1),
                children: [
                  _FilesAndCodeArea(
                    client: c,
                    onOpenDiffForFile: () {
                      widget.onShowDiffChanged(true);
                      c.loadDiff();
                    },
                  ),
                  GitDiffExplorer(
                    client: c,
                    onOpenInCodeViewer: (path, targetLine) async {
                      widget.onShowDiffChanged(false);
                      await c.readFile(path, targetLine: targetLine);
                    },
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _FilesAndCodeArea extends StatefulWidget {
  final HippoClient client;
  final VoidCallback onOpenDiffForFile;

  const _FilesAndCodeArea({
    required this.client,
    required this.onOpenDiffForFile,
  });

  @override
  State<_FilesAndCodeArea> createState() => _FilesAndCodeAreaState();
}

class _FilesAndCodeAreaState extends State<_FilesAndCodeArea> {
  final _treeSearchCtrl = TextEditingController();
  bool _showTreeSearch = false;
  String _treeQuery = '';

  @override
  void dispose() {
    _treeSearchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    if (c.openFile != null || c.fileLoading) {
      void goBackToTree() {
        final currentPath = c.openFile?.path;
        c.closeOpenFile();
        if (currentPath != null) {
          c.loadTree(parentDirPath(currentPath));
        }
      }

      if (!c.fileLoading && c.openFile != null) {
        final open = c.openFile!;
        if (open.viewKind == FileViewKind.image) {
          return ImageFileViewer(client: c, file: open, onBack: goBackToTree);
        }
        if (open.viewKind == FileViewKind.video) {
          return VideoFileViewer(client: c, file: open, onBack: goBackToTree);
        }
      }

      return _CodeFileViewer(
        client: c,
        onBackToTree: goBackToTree,
        onOpenDiff: widget.onOpenDiffForFile,
      );
    }

    return _FileTreeBrowser(
      client: c,
      showSearch: _showTreeSearch,
      searchCtrl: _treeSearchCtrl,
      query: _treeQuery,
      onToggleSearch: () {
        setState(() {
          _showTreeSearch = !_showTreeSearch;
          if (!_showTreeSearch) {
            _treeSearchCtrl.clear();
            _treeQuery = '';
          }
        });
      },
      onQueryChanged: (q) => setState(() => _treeQuery = q),
    );
  }
}

class _FileTreeBrowser extends StatelessWidget {
  final HippoClient client;
  final bool showSearch;
  final TextEditingController searchCtrl;
  final String query;
  final VoidCallback onToggleSearch;
  final ValueChanged<String> onQueryChanged;

  const _FileTreeBrowser({
    required this.client,
    required this.showSearch,
    required this.searchCtrl,
    required this.query,
    required this.onToggleSearch,
    required this.onQueryChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final entries = client.currentEntries;
    final lowerQ = query.trim().toLowerCase();
    final filtered = lowerQ.isEmpty
        ? entries
        : entries.where((e) => e.name.toLowerCase().contains(lowerQ)).toList();

    final workingStatusByPath = <String, String>{
      for (final wf
          in client.gitHistory?.workingFiles ?? const <GitChangedFile>[])
        wf.path: wf.status,
    };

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
              Expanded(
                child: _BreadcrumbStrip(
                  currentPath: client.currentTreePath,
                  onNavigate: (path) => client.loadTree(path),
                ),
              ),
              IconButton(
                icon: Icon(
                  showSearch ? Icons.search_off : Icons.search,
                  size: 20,
                ),
                visualDensity: VisualDensity.compact,
                tooltip: 'Filter folder',
                onPressed: onToggleSearch,
              ),
              IconButton(
                icon: const Icon(Icons.refresh, size: 20),
                visualDensity: VisualDensity.compact,
                tooltip: 'Refresh folder',
                onPressed: () => client.loadTree(client.currentTreePath),
              ),
            ],
          ),
        ),
        if (showSearch)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              HippoSpacing.s16,
              0,
              HippoSpacing.s16,
              10,
            ),
            child: TextField(
              controller: searchCtrl,
              autofocus: true,
              onChanged: onQueryChanged,
              decoration: InputDecoration(
                hintText: 'Filter files in folder...',
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                prefixIcon: const Icon(Icons.search, size: 18),
                suffixIcon: query.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          searchCtrl.clear();
                          onQueryChanged('');
                        },
                      )
                    : null,
              ),
            ),
          ),
        Expanded(
          child: client.treeLoading && entries.isEmpty
              ? const Center(child: CircularProgressIndicator())
              : filtered.isEmpty && client.currentTreePath.isEmpty
              ? Center(
                  child: Padding(
                    padding: HippoSpacing.p24,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          lowerQ.isNotEmpty
                              ? Icons.search_off_outlined
                              : Icons.folder_open_outlined,
                          size: 32,
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.45,
                          ),
                        ),
                        const SizedBox(height: HippoSpacing.s8),
                        Text(
                          lowerQ.isNotEmpty
                              ? 'No files matching "$query"'
                              : 'This directory is empty',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurface.withValues(
                              alpha: 0.65,
                            ),
                          ),
                        ),
                        if (lowerQ.isNotEmpty) ...[
                          const SizedBox(height: HippoSpacing.s8),
                          TextButton(
                            onPressed: () {
                              searchCtrl.clear();
                              onQueryChanged('');
                            },
                            child: const Text('Clear filter'),
                          ),
                        ],
                      ],
                    ),
                  ),
                )
              : Padding(
                  padding: const EdgeInsets.fromLTRB(
                    HippoSpacing.s16,
                    0,
                    HippoSpacing.s16,
                    HippoSpacing.s16,
                  ),
                  child: Container(
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: theme.dividerColor),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: RefreshIndicator(
                      onRefresh: () => client.refreshCodeArea(showDiff: false),
                      child: ListView.separated(
                        physics: const AlwaysScrollableScrollPhysics(),
                        itemCount:
                            filtered.length +
                            (client.currentTreePath.isNotEmpty && lowerQ.isEmpty
                                ? 1
                                : 0),
                        separatorBuilder: (_, _) =>
                            Divider(height: 1, color: theme.dividerColor),
                        itemBuilder: (context, idx) {
                          final hasParent =
                              client.currentTreePath.isNotEmpty &&
                              lowerQ.isEmpty;
                          if (hasParent && idx == 0) {
                            return ListTile(
                              dense: true,
                              leading: Icon(
                                Icons.subdirectory_arrow_left,
                                size: 18,
                                color: theme.colorScheme.primary,
                              ),
                              title: Text(
                                '..',
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontFamily: 'monospace',
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              subtitle: Text(
                                'Parent directory',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: theme.colorScheme.onSurface.withValues(
                                    alpha: 0.55,
                                  ),
                                ),
                              ),
                              onTap: () => client.loadTree(
                                parentDirPath(client.currentTreePath),
                              ),
                            );
                          }
                          final entry = filtered[hasParent ? idx - 1 : idx];
                          final gitStatus = workingStatusByPath[entry.path];
                          return _TreeEntryTile(
                            entry: entry,
                            gitStatus: gitStatus,
                            onTap: () {
                              if (entry.isDir) {
                                searchCtrl.clear();
                                onQueryChanged('');
                                client.loadTree(entry.path);
                              } else {
                                client.readFile(entry.path);
                              }
                            },
                            onMenuAction: entry.isDir
                                ? null
                                : (action) {
                                    switch (action) {
                                      case 'view_image':
                                        client.readFile(
                                          entry.path,
                                          viewKind: FileViewKind.image,
                                        );
                                      case 'view_video':
                                        client.readFile(
                                          entry.path,
                                          viewKind: FileViewKind.video,
                                        );
                                      case 'view_code':
                                        client.readFile(
                                          entry.path,
                                          viewKind: FileViewKind.code,
                                        );
                                      case 'download':
                                        triggerFileDownload(
                                          context,
                                          client,
                                          entry.path,
                                        );
                                      case 'copy_path':
                                        Clipboard.setData(
                                          ClipboardData(text: entry.path),
                                        );
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              'Copied ${entry.path}',
                                            ),
                                          ),
                                        );
                                    }
                                  },
                          );
                        },
                      ),
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

class _BreadcrumbStrip extends StatelessWidget {
  final String currentPath;
  final ValueChanged<String> onNavigate;

  const _BreadcrumbStrip({required this.currentPath, required this.onNavigate});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final segments = currentPath.isEmpty
        ? const <String>[]
        : currentPath.split('/').where((s) => s.isNotEmpty).toList();

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: segments.isNotEmpty,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _CrumbChip(
            label: 'Root',
            icon: Icons.home_outlined,
            isActive: segments.isEmpty,
            onTap: () => onNavigate(''),
          ),
          for (var i = 0; i < segments.length; i++) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Icon(
                Icons.chevron_right,
                size: 16,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.45),
              ),
            ),
            _CrumbChip(
              label: segments[i],
              isActive: i == segments.length - 1,
              onTap: () => onNavigate(segments.sublist(0, i + 1).join('/')),
            ),
          ],
        ],
      ),
    );
  }
}

class _CrumbChip extends StatelessWidget {
  final String label;
  final IconData? icon;
  final bool isActive;
  final VoidCallback onTap;

  const _CrumbChip({
    required this.label,
    this.icon,
    required this.isActive,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: isActive
              ? theme.colorScheme.primary.withValues(alpha: 0.1)
              : theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: isActive
                ? theme.colorScheme.primary.withValues(alpha: 0.35)
                : theme.dividerColor,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(
                icon,
                size: 14,
                color: isActive
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurface.withValues(alpha: 0.7),
              ),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: isActive ? FontWeight.w600 : FontWeight.w500,
                color: isActive ? theme.colorScheme.primary : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TreeEntryTile extends StatelessWidget {
  final TreeEntry entry;
  final String? gitStatus;
  final VoidCallback onTap;
  final ValueChanged<String>? onMenuAction;

  const _TreeEntryTile({
    required this.entry,
    required this.gitStatus,
    required this.onTap,
    this.onMenuAction,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mediaKind = entry.isDir
        ? FileViewKind.code
        : detectFileViewKind(entry.name);
    final meta = entry.isDir ? null : languageMetaForPath(entry.name);
    final badgeColor = switch (mediaKind) {
      FileViewKind.image => theme.colorScheme.tertiary,
      FileViewKind.video => theme.colorScheme.secondary,
      FileViewKind.code => meta?.accentFor(theme.brightness),
    };

    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.fromLTRB(14, 2, entry.isDir ? 14 : 4, 2),
      leading: entry.isDir
          ? Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(
                Icons.folder_outlined,
                size: 18,
                color: theme.colorScheme.primary,
              ),
            )
          : Container(
              width: 30,
              height: 30,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: badgeColor!.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: badgeColor.withValues(alpha: 0.28)),
              ),
              child: mediaKind == FileViewKind.image
                  ? Icon(Icons.image_outlined, size: 16, color: badgeColor)
                  : mediaKind == FileViewKind.video
                  ? Icon(Icons.videocam_outlined, size: 16, color: badgeColor)
                  : Text(
                      meta!.badge,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: badgeColor,
                      ),
                    ),
            ),
      title: Text(
        entry.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodyMedium?.copyWith(
          fontWeight: entry.isDir ? FontWeight.w500 : FontWeight.w400,
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (gitStatus != null) ...[
            GitStatusBadge(status: gitStatus!, compact: true),
            const SizedBox(width: 8),
          ],
          if (!entry.isDir)
            Text(
              formatByteSize(entry.sizeBytes),
              style: theme.textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
              ),
            ),
          if (!entry.isDir && onMenuAction != null)
            PopupMenuButton<String>(
              icon: Icon(
                Icons.more_vert,
                size: 18,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
              ),
              tooltip: 'File actions',
              onSelected: onMenuAction,
              itemBuilder: (_) => const [
                PopupMenuItem(
                  value: 'view_image',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.image_outlined, size: 18),
                    title: Text('View as image'),
                  ),
                ),
                PopupMenuItem(
                  value: 'view_video',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.videocam_outlined, size: 18),
                    title: Text('View as video'),
                  ),
                ),
                PopupMenuItem(
                  value: 'view_code',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.code, size: 18),
                    title: Text('View as code'),
                  ),
                ),
                PopupMenuItem(
                  value: 'download',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.download_outlined, size: 18),
                    title: Text('Download file'),
                  ),
                ),
                PopupMenuItem(
                  value: 'copy_path',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.link, size: 18),
                    title: Text('Copy relative path'),
                  ),
                ),
              ],
            ),
          if (entry.isDir)
            Icon(
              Icons.chevron_right,
              size: 18,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.45),
            ),
        ],
      ),
      onTap: onTap,
    );
  }
}

class _CodeFileViewer extends StatefulWidget {
  final HippoClient client;
  final VoidCallback onBackToTree;
  final VoidCallback onOpenDiff;

  const _CodeFileViewer({
    required this.client,
    required this.onBackToTree,
    required this.onOpenDiff,
  });

  @override
  State<_CodeFileViewer> createState() => _CodeFileViewerState();
}

class _CodeFileViewerState extends State<_CodeFileViewer> {
  final _editCtrl = TextEditingController();
  final _findCtrl = TextEditingController();
  final _vCodeCtrl = ScrollController();
  final _vGutterCtrl = ScrollController();
  final _hCodeCtrl = ScrollController();

  String? _loadedKey;
  bool _isEditing = false;
  bool _isDirty = false;
  bool _markdownPreview = false;
  bool _suppressEditChange = false;
  bool _wrapLines = false;
  double _fontSize = 12.5;
  bool _showFindBar = false;
  bool _caseSensitive = false;
  String _findQuery = '';
  List<({int line, int start, int end})> _findMatches = const [];
  int _activeMatchIndex = 0;

  int? _selStartLine;
  int? _selEndLine;

  List<String> _lines = const [];
  CodeDocumentHighlighter? _highlighter;
  String? _lastHandledErrorCode;
  int? _lastAppliedTargetLine;
  List<String>? _measuredLines;
  double _measuredFontSize = -1;
  double _measuredMaxWidth = 240;

  @override
  void initState() {
    super.initState();
    _vCodeCtrl.addListener(_syncGutterScroll);
    _editCtrl.addListener(_onEditTextChanged);
  }

  @override
  void dispose() {
    _vCodeCtrl.removeListener(_syncGutterScroll);
    _editCtrl.removeListener(_onEditTextChanged);
    _editCtrl.dispose();
    _findCtrl.dispose();
    _vCodeCtrl.dispose();
    _vGutterCtrl.dispose();
    _hCodeCtrl.dispose();
    super.dispose();
  }

  void _syncGutterScroll() {
    if (!_vCodeCtrl.hasClients || !_vGutterCtrl.hasClients) return;
    final target = _vCodeCtrl.offset.clamp(
      0.0,
      _vGutterCtrl.position.maxScrollExtent,
    );
    if ((_vGutterCtrl.offset - target).abs() > 0.2) {
      _vGutterCtrl.jumpTo(target);
    }
  }

  void _onEditTextChanged() {
    if (_suppressEditChange) return;
    final file = widget.client.openFile;
    if (file == null) return;
    final dirty = _editCtrl.text != file.content;
    if (dirty != _isDirty) {
      setState(() => _isDirty = dirty);
    }
  }

  bool _isMarkdownFile(String path) {
    final lower = path.trim().toLowerCase();
    return lower.endsWith('.md') || lower.endsWith('.markdown');
  }

  double get _rowHeight => (_fontSize * 1.52).ceilToDouble();

  void _syncLoadedFile(FileSnapshot file) {
    final key = '${file.workspaceId}:${file.path}:${file.sha256}';
    if (_loadedKey != key) {
      final sameFileSaved =
          _loadedKey?.startsWith('${file.workspaceId}:${file.path}:') == true;
      _loadedKey = key;
      _lines = _splitLines(file.content);
      _highlighter = CodeDocumentHighlighter.forLines(file.path, _lines);
      if (!_isDirty || !sameFileSaved) {
        if (!sameFileSaved) {
          _markdownPreview = false;
        }
        _suppressEditChange = true;
        _editCtrl.text = file.content;
        _suppressEditChange = false;
        _isDirty = false;
      } else if (_editCtrl.text == file.content) {
        _isDirty = false;
        _isEditing = false;
      }
      if (!sameFileSaved) {
        _isEditing = false;
        _showFindBar = false;
        _findCtrl.clear();
        _findQuery = '';
        _findMatches = const [];
        _selStartLine = widget.client.openFileTargetLine;
        _selEndLine =
            widget.client.openFileTargetEndLine ??
            widget.client.openFileTargetLine;
        _lastAppliedTargetLine = null;
      } else {
        _recomputeFindMatches();
      }
    }

    final targetLine = widget.client.openFileTargetLine;
    if (targetLine != null && _lastAppliedTargetLine != targetLine) {
      _lastAppliedTargetLine = targetLine;
      _selStartLine = targetLine;
      _selEndLine = widget.client.openFileTargetEndLine ?? targetLine;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _scrollToLine(targetLine);
      });
    }

    final codeErr = widget.client.lastCodeError;
    if (codeErr != null && codeErr.code != _lastHandledErrorCode) {
      _lastHandledErrorCode = codeErr.code;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _presentCodeErrorDialog(codeErr);
      });
    } else if (codeErr == null) {
      _lastHandledErrorCode = null;
    }
  }

  List<String> _splitLines(String content) {
    if (content.isEmpty) return const [''];
    return content.replaceAll('\r\n', '\n').split('\n');
  }

  void _scrollToLine(int oneBasedLine) {
    if (!_vCodeCtrl.hasClients || _lines.isEmpty) return;
    final clamped = oneBasedLine.clamp(1, _lines.length);
    final viewport = _vCodeCtrl.position.viewportDimension;
    final targetOffset = ((clamped - 1) * _rowHeight - viewport * 0.28).clamp(
      0.0,
      _vCodeCtrl.position.maxScrollExtent,
    );
    _vCodeCtrl.animateTo(
      targetOffset,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  void _recomputeFindMatches() {
    final q = _findQuery;
    if (q.isEmpty) {
      _findMatches = const [];
      _activeMatchIndex = 0;
      return;
    }
    final needle = _caseSensitive ? q : q.toLowerCase();
    final matches = <({int line, int start, int end})>[];
    for (var i = 0; i < _lines.length; i++) {
      final hay = _caseSensitive ? _lines[i] : _lines[i].toLowerCase();
      var from = 0;
      while (true) {
        final idx = hay.indexOf(needle, from);
        if (idx == -1) break;
        matches.add((line: i + 1, start: idx, end: idx + needle.length));
        from = idx + math.max(1, needle.length);
      }
    }
    _findMatches = matches;
    _activeMatchIndex = 0;
  }

  void _stepFindMatch(int delta) {
    if (_findMatches.isEmpty) return;
    setState(() {
      _activeMatchIndex =
          (_activeMatchIndex + delta + _findMatches.length) %
          _findMatches.length;
    });
    _scrollToLine(_findMatches[_activeMatchIndex].line);
  }

  Future<void> _presentCodeErrorDialog(
    ({String code, String message}) err,
  ) async {
    final c = widget.client;
    final file = c.openFile;
    if (file == null) return;
    if (err.code == 'dirty_buffer_conflict') {
      final force = await showHippoConfirmDialog(
        context: context,
        title: 'Unsaved changes in IDE',
        content:
            '${file.path} has unsaved edits in your desktop IDE. Force save from mobile anyway?',
        confirmLabel: 'Force save',
      );
      c.clearCodeError();
      if (force) {
        await c.saveOpenFile(_editCtrl.text, forceDirty: true);
      }
    } else if (err.code == 'hash_mismatch') {
      final reload = await showHippoConfirmDialog(
        context: context,
        title: 'File changed on disk',
        content:
            '${file.path} was modified on your workstation since you opened it. Reload the latest version?',
        confirmLabel: 'Reload',
      );
      c.clearCodeError();
      if (reload) {
        _isDirty = false;
        _isEditing = false;
        await c.readFile(file.path);
      }
    }
  }

  Future<void> _handleBack() async {
    if (_isEditing && _isDirty) {
      final discard = await showHippoConfirmDialog(
        context: context,
        title: 'Discard unsaved edits?',
        content: 'You have unsaved changes in this file.',
        confirmLabel: 'Discard',
      );
      if (!discard) return;
    }
    widget.onBackToTree();
  }

  Future<void> _toggleEditMode(FileSnapshot file) async {
    if (file.truncated) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Large truncated files cannot be edited on mobile.'),
        ),
      );
      return;
    }
    if (_isEditing && _isDirty) {
      final discard = await showHippoConfirmDialog(
        context: context,
        title: 'Discard edits?',
        content: 'Revert unsaved edits and switch back to Read mode?',
        confirmLabel: 'Discard',
      );
      if (!discard) return;
      _editCtrl.text = file.content;
      _isDirty = false;
    }
    setState(() {
      _isEditing = !_isEditing;
      if (_isEditing) {
        _showFindBar = false;
      }
    });
  }

  Future<void> _openGoToLineDialog() async {
    final result = await showHippoTextPromptDialog(
      context: context,
      title: 'Go to line',
      labelText: 'Line number (1 – ${_lines.length})',
      initialValue: '${_selStartLine ?? 1}',
      confirmLabel: 'Jump',
    );
    if (result == null) return;
    final line = int.tryParse(result.trim());
    if (line == null || line < 1 || line > _lines.length) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Enter a line between 1 and ${_lines.length}')),
      );
      return;
    }
    setState(() {
      _selStartLine = line;
      _selEndLine = line;
    });
    _scrollToLine(line);
  }

  void _onTapLineNumber(int line) {
    setState(() {
      if (_selStartLine == line && _selEndLine == line) {
        _selStartLine = null;
        _selEndLine = null;
      } else {
        _selStartLine = line;
        _selEndLine = line;
      }
    });
  }

  void _onLongPressLineNumber(int line) {
    setState(() {
      if (_selStartLine == null) {
        _selStartLine = line;
        _selEndLine = line;
      } else {
        final anchor = _selStartLine!;
        _selStartLine = math.min(anchor, line);
        _selEndLine = math.max(anchor, line);
      }
    });
  }

  void _copySelectedLines(FileSnapshot file) {
    final start = (_selStartLine ?? 1).clamp(1, _lines.length);
    final end = (_selEndLine ?? start).clamp(start, _lines.length);
    final text = _lines.sublist(start - 1, end).join('\n');
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          start == end ? 'Copied line $start' : 'Copied lines $start–$end',
        ),
      ),
    );
  }

  void _copyLineRef(FileSnapshot file) {
    final start = _selStartLine ?? 1;
    final end = _selEndLine ?? start;
    final ref = start == end
        ? '${file.path}#L$start'
        : '${file.path}#L$start-L$end';
    Clipboard.setData(ClipboardData(text: ref));
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Copied $ref')));
  }

  double _measureMaxLineWidth(BuildContext context, TextStyle style) {
    if (identical(_measuredLines, _lines) &&
        _measuredFontSize == _fontSize &&
        _measuredMaxWidth > 0) {
      return _measuredMaxWidth;
    }
    if (_lines.isEmpty) return 240;
    final candidates = <String>[];
    for (final l in _lines) {
      if (candidates.length < 3) {
        candidates.add(l);
      } else {
        var minIdx = 0;
        for (var i = 1; i < candidates.length; i++) {
          if (candidates[i].length < candidates[minIdx].length) {
            minIdx = i;
          }
        }
        if (l.length > candidates[minIdx].length) {
          candidates[minIdx] = l;
        }
      }
    }
    var maxW = 0.0;
    final painter = TextPainter(textDirection: TextDirection.ltr, maxLines: 1);
    for (final line in candidates) {
      painter.text = TextSpan(text: line, style: style);
      painter.layout();
      if (painter.width > maxW) maxW = painter.width;
    }
    _measuredLines = _lines;
    _measuredFontSize = _fontSize;
    _measuredMaxWidth = maxW + 48;
    return _measuredMaxWidth;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = widget.client;
    final file = c.openFile;
    if (file == null) {
      _lastAppliedTargetLine = null;
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back, size: 20),
                  tooltip: 'Back to folder',
                  onPressed: widget.onBackToTree,
                ),
                Text('Opening file...', style: theme.textTheme.titleSmall),
              ],
            ),
          ),
          const Expanded(child: Center(child: CircularProgressIndicator())),
        ],
      );
    }
    _syncLoadedFile(file);

    final meta = languageMetaForPath(file.path);
    final dirPath = parentDirPath(file.path);
    final name = fileNameOnly(file.path);
    final palette = SyntaxPalette.forBrightness(theme.brightness);
    final codeStyle = TextStyle(
      fontFamily: 'monospace',
      fontSize: _fontSize,
      height: _rowHeight / _fontSize,
      color: palette.plain,
    );

    final matchesByLine = <int, List<({int start, int end, bool active})>>{};
    for (var i = 0; i < _findMatches.length; i++) {
      final m = _findMatches[i];
      (matchesByLine[m.line] ??= []).add((
        start: m.start,
        end: m.end,
        active: i == _activeMatchIndex,
      ));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // File header
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back, size: 20),
                tooltip: 'Back to folder',
                onPressed: _handleBack,
              ),
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: file.path));
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('Copied ${file.path}')),
                    );
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 2,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            if (_isDirty) ...[
                              const SizedBox(width: 6),
                              Container(
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: theme.colorScheme.primary,
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (dirPath.isNotEmpty)
                          Text(
                            dirPath,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurface.withValues(
                                alpha: 0.58,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              if (_isEditing) ...[
                TextButton(
                  onPressed: () => _toggleEditMode(file),
                  child: const Text('Read'),
                ),
                const SizedBox(width: 4),
                FilledButton.icon(
                  onPressed: _isDirty
                      ? () => c.saveOpenFile(_editCtrl.text)
                      : null,
                  icon: const Icon(Icons.save_outlined, size: 16),
                  label: const Text('Save'),
                ),
              ] else ...[
                if (_isMarkdownFile(file.path))
                  IconButton(
                    key: const ValueKey('code_viewer_markdown_toggle'),
                    icon: Icon(
                      _markdownPreview
                          ? Icons.code_rounded
                          : Icons.visibility_outlined,
                      size: 20,
                    ),
                    visualDensity: VisualDensity.compact,
                    tooltip: _markdownPreview
                        ? 'View raw Markdown'
                        : 'Preview Markdown',
                    onPressed: () {
                      setState(() {
                        _markdownPreview = !_markdownPreview;
                        if (_markdownPreview) {
                          _showFindBar = false;
                        }
                      });
                    },
                  ),
                IconButton(
                  icon: Icon(
                    _showFindBar ? Icons.search_off : Icons.search,
                    size: 20,
                  ),
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Find in file',
                  onPressed: () {
                    setState(() {
                      _showFindBar = !_showFindBar;
                      if (_showFindBar) {
                        _markdownPreview = false;
                      } else {
                        _findCtrl.clear();
                        _findQuery = '';
                        _findMatches = const [];
                      }
                    });
                  },
                ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                  ),
                  icon: Icon(
                    file.truncated ? Icons.lock_outline : Icons.edit_outlined,
                    size: 15,
                  ),
                  label: const Text('Edit'),
                  onPressed: () => _toggleEditMode(file),
                ),
                PopupMenuButton<String>(
                  icon: const Icon(Icons.more_vert, size: 20),
                  tooltip: 'File actions',
                  onSelected: (action) {
                    switch (action) {
                      case 'copy_all':
                        Clipboard.setData(ClipboardData(text: file.content));
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Copied file contents')),
                        );
                      case 'copy_path':
                        Clipboard.setData(ClipboardData(text: file.path));
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('Copied ${file.path}')),
                        );
                      case 'goto':
                        _openGoToLineDialog();
                      case 'diff':
                        widget.onOpenDiff();
                      case 'view_image':
                        c.readFile(file.path, viewKind: FileViewKind.image);
                      case 'view_video':
                        c.readFile(file.path, viewKind: FileViewKind.video);
                      case 'download':
                        triggerFileDownload(context, c, file.path);
                      case 'refresh':
                        c.readFile(file.path);
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: 'download',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.download_outlined, size: 18),
                        title: Text('Download file'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'view_image',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.image_outlined, size: 18),
                        title: Text('View as image'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'view_video',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.videocam_outlined, size: 18),
                        title: Text('View as video'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'copy_all',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.copy_outlined, size: 18),
                        title: Text('Copy all code'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'copy_path',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.link, size: 18),
                        title: Text('Copy relative path'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'goto',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.format_list_numbered, size: 18),
                        title: Text('Go to line...'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'diff',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.difference_outlined, size: 18),
                        title: Text('View Git Diff'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'refresh',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.refresh, size: 18),
                        title: Text('Reload from workstation'),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        if (file.truncated)
          _ViewerInfoBanner(
            icon: Icons.warning_amber_rounded,
            color: const Color(0xFFD97706),
            text:
                'Preview truncated at ${c.fileReadLimitMb} MB — editing disabled to protect disk contents.',
          ),
        if (file.dirtyInIde)
          _ViewerInfoBanner(
            icon: Icons.edit_note,
            color: theme.colorScheme.primary,
            text: 'Unsaved buffer open in desktop IDE.',
            actionLabel: 'Reload',
            onAction: () => c.readFile(file.path),
          ),
        if (_showFindBar && !_isEditing)
          _FindInFileBar(
            controller: _findCtrl,
            matchCount: _findMatches.length,
            activeIndex: _activeMatchIndex,
            caseSensitive: _caseSensitive,
            onChanged: (q) {
              setState(() {
                _findQuery = q;
                _recomputeFindMatches();
              });
              if (_findMatches.isNotEmpty) {
                _scrollToLine(_findMatches.first.line);
              }
            },
            onToggleCase: () {
              setState(() {
                _caseSensitive = !_caseSensitive;
                _recomputeFindMatches();
              });
            },
            onPrev: () => _stepFindMatch(-1),
            onNext: () => _stepFindMatch(1),
            onClose: () => setState(() {
              _showFindBar = false;
              _findCtrl.clear();
              _findQuery = '';
              _findMatches = const [];
            }),
          ),
        if (!_isEditing && _selStartLine != null)
          _SelectedLineBar(
            startLine: _selStartLine!,
            endLine: _selEndLine ?? _selStartLine!,
            onCopyLines: () => _copySelectedLines(file),
            onCopyRef: () => _copyLineRef(file),
            onClear: () => setState(() {
              _selStartLine = null;
              _selEndLine = null;
            }),
          ),
        Expanded(
          child: _isEditing
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(
                    HippoSpacing.s16,
                    4,
                    HippoSpacing.s16,
                    HippoSpacing.s16,
                  ),
                  child: TextField(
                    controller: _editCtrl,
                    maxLines: null,
                    expands: true,
                    textAlignVertical: TextAlignVertical.top,
                    style: codeStyle.copyWith(height: 1.5),
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: theme.colorScheme.surface,
                      contentPadding: const EdgeInsets.all(12),
                    ),
                  ),
                )
              : (_markdownPreview && _isMarkdownFile(file.path))
              ? SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: MarkdownMessageBody(
                    text: file.content,
                    onLinkTap: (target) {
                      final trimmed = target.trim();
                      if (trimmed.startsWith('http://') ||
                          trimmed.startsWith('https://')) {
                        Clipboard.setData(ClipboardData(text: trimmed));
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('Copied link: $trimmed')),
                        );
                        return;
                      }
                      final cleaned = trimmed
                          .replaceFirst(RegExp(r'^file://'), '')
                          .split('#')
                          .first;
                      if (cleaned.isNotEmpty) {
                        c.readFile(cleaned);
                      }
                    },
                  ),
                )
              : _ReadOnlyCodeSurface(
                  lines: _lines,
                  highlighter: _highlighter!,
                  palette: palette,
                  codeStyle: codeStyle,
                  rowHeight: _rowHeight,
                  wrapLines: _wrapLines,
                  vCodeCtrl: _vCodeCtrl,
                  vGutterCtrl: _vGutterCtrl,
                  hCodeCtrl: _hCodeCtrl,
                  selStartLine: _selStartLine,
                  selEndLine: _selEndLine,
                  matchesByLine: matchesByLine,
                  measureMaxWidth: (ctx) =>
                      _measureMaxLineWidth(ctx, codeStyle),
                  onTapLine: _onTapLineNumber,
                  onLongPressLine: _onLongPressLineNumber,
                ),
        ),
        // Bottom status strip
        Container(
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            border: Border(top: BorderSide(color: theme.dividerColor)),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: meta.accentFor(theme.brightness),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: _isEditing ? null : _openGoToLineDialog,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      child: Text(
                        '${meta.label} • ${_lines.length} lines • ${formatByteSize(file.content.length)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.72,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (!_isEditing) ...[
                _FooterToggleChip(
                  label: _wrapLines ? 'Wrap: On' : 'Wrap',
                  active: _wrapLines,
                  onTap: () => setState(() => _wrapLines = !_wrapLines),
                ),
                const SizedBox(width: 6),
                _FooterToggleChip(
                  label: 'A-',
                  active: false,
                  onTap: _fontSize > 10.5
                      ? () => setState(() => _fontSize -= 1)
                      : null,
                ),
                const SizedBox(width: 4),
                _FooterToggleChip(
                  label: 'A+',
                  active: false,
                  onTap: _fontSize < 17
                      ? () => setState(() => _fontSize += 1)
                      : null,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _ReadOnlyCodeSurface extends StatelessWidget {
  final List<String> lines;
  final CodeDocumentHighlighter highlighter;
  final SyntaxPalette palette;
  final TextStyle codeStyle;
  final double rowHeight;
  final bool wrapLines;
  final ScrollController vCodeCtrl;
  final ScrollController vGutterCtrl;
  final ScrollController hCodeCtrl;
  final int? selStartLine;
  final int? selEndLine;
  final Map<int, List<({int start, int end, bool active})>> matchesByLine;
  final double Function(BuildContext) measureMaxWidth;
  final ValueChanged<int> onTapLine;
  final ValueChanged<int> onLongPressLine;

  const _ReadOnlyCodeSurface({
    required this.lines,
    required this.highlighter,
    required this.palette,
    required this.codeStyle,
    required this.rowHeight,
    required this.wrapLines,
    required this.vCodeCtrl,
    required this.vGutterCtrl,
    required this.hCodeCtrl,
    required this.selStartLine,
    required this.selEndLine,
    required this.matchesByLine,
    required this.measureMaxWidth,
    required this.onTapLine,
    required this.onLongPressLine,
  });

  bool _isSelected(int lineNum) {
    if (selStartLine == null) return false;
    final end = selEndLine ?? selStartLine!;
    return lineNum >= selStartLine! && lineNum <= end;
  }

  List<HighlightOverlay> _overlaysForLine(int lineNum, ThemeData theme) {
    final list = matchesByLine[lineNum];
    if (list == null || list.isEmpty) return const [];
    final isDark = theme.brightness == Brightness.dark;
    return [
      for (final m in list)
        HighlightOverlay(
          start: m.start,
          end: m.end,
          background: m.active
              ? (isDark ? const Color(0xFFB45309) : const Color(0xFFFDE047))
              : (isDark
                    ? const Color(0xFF92400E).withValues(alpha: 0.65)
                    : const Color(0xFFFEF08A)),
          fontWeight: m.active ? FontWeight.w700 : null,
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final digits = math.max(3, lines.length.toString().length);
    final gutterWidth = digits * (codeStyle.fontSize ?? 12.5) * 0.68 + 20;
    final highlightRowColor = theme.colorScheme.primary.withValues(alpha: 0.12);
    final highlightGutterColor = theme.colorScheme.primary.withValues(
      alpha: 0.2,
    );

    if (wrapLines) {
      return SelectionArea(
        child: Scrollbar(
          controller: vCodeCtrl,
          child: ListView.builder(
            controller: vCodeCtrl,
            padding: const EdgeInsets.symmetric(vertical: 8),
            itemCount: lines.length,
            itemBuilder: (context, idx) {
              final lineNum = idx + 1;
              final selected = _isSelected(lineNum);
              final overlays = _overlaysForLine(lineNum, theme);
              return Container(
                color: selected ? highlightRowColor : null,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    GestureDetector(
                      onTap: () => onTapLine(lineNum),
                      onLongPress: () => onLongPressLine(lineNum),
                      child: Container(
                        width: gutterWidth,
                        padding: const EdgeInsets.fromLTRB(6, 2, 10, 2),
                        color: selected
                            ? highlightGutterColor
                            : theme.colorScheme.surface.withValues(alpha: 0.55),
                        alignment: Alignment.topRight,
                        child: Text(
                          '$lineNum',
                          style: codeStyle.copyWith(
                            color: selected
                                ? theme.colorScheme.primary
                                : theme.colorScheme.onSurface.withValues(
                                    alpha: 0.42,
                                  ),
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(10, 2, 14, 2),
                        child: Text.rich(
                          TextSpan(
                            children: highlighter.highlightLine(
                              idx,
                              codeStyle,
                              palette,
                              overlays: overlays,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final contentWidth = math.max(
          math.max(120.0, constraints.maxWidth - gutterWidth),
          measureMaxWidth(context),
        );
        return Row(
          children: [
            // Pinned left gutter
            Container(
              width: gutterWidth,
              decoration: BoxDecoration(
                color: theme.colorScheme.surface.withValues(alpha: 0.6),
                border: Border(right: BorderSide(color: theme.dividerColor)),
              ),
              child: ListView.builder(
                controller: vGutterCtrl,
                physics: const NeverScrollableScrollPhysics(),
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemExtent: rowHeight,
                itemCount: lines.length,
                itemBuilder: (context, idx) {
                  final lineNum = idx + 1;
                  final selected = _isSelected(lineNum);
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onTapLine(lineNum),
                    onLongPress: () => onLongPressLine(lineNum),
                    child: Container(
                      color: selected ? highlightGutterColor : null,
                      padding: const EdgeInsets.only(right: 10, left: 6),
                      alignment: Alignment.centerRight,
                      child: Text(
                        '$lineNum',
                        style: codeStyle.copyWith(
                          color: selected
                              ? theme.colorScheme.primary
                              : theme.colorScheme.onSurface.withValues(
                                  alpha: 0.42,
                                ),
                          fontWeight: selected ? FontWeight.w700 : null,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            // Horizontally + vertically scrollable syntax-highlighted code
            Expanded(
              child: Scrollbar(
                controller: hCodeCtrl,
                child: SingleChildScrollView(
                  controller: hCodeCtrl,
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: contentWidth,
                    height: constraints.maxHeight,
                    child: SelectionArea(
                      child: Scrollbar(
                        controller: vCodeCtrl,
                        child: ListView.builder(
                          controller: vCodeCtrl,
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          itemExtent: rowHeight,
                          itemCount: lines.length,
                          itemBuilder: (context, idx) {
                            final lineNum = idx + 1;
                            final selected = _isSelected(lineNum);
                            final overlays = _overlaysForLine(lineNum, theme);
                            return Container(
                              color: selected ? highlightRowColor : null,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              alignment: Alignment.centerLeft,
                              child: Text.rich(
                                TextSpan(
                                  children: highlighter.highlightLine(
                                    idx,
                                    codeStyle,
                                    palette,
                                    overlays: overlays,
                                  ),
                                ),
                                maxLines: 1,
                                softWrap: false,
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _ViewerInfoBanner extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String text;
  final String? actionLabel;
  final VoidCallback? onAction;

  const _ViewerInfoBanner({
    required this.icon,
    required this.color,
    required this.text,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        border: Border(
          top: BorderSide(color: theme.dividerColor),
          bottom: BorderSide(color: color.withValues(alpha: 0.25)),
        ),
      ),
      child: Row(
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.labelSmall?.copyWith(color: color),
            ),
          ),
          if (actionLabel != null && onAction != null)
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              onPressed: onAction,
              child: Text(actionLabel!),
            ),
        ],
      ),
    );
  }
}

class _FindInFileBar extends StatelessWidget {
  final TextEditingController controller;
  final int matchCount;
  final int activeIndex;
  final bool caseSensitive;
  final ValueChanged<String> onChanged;
  final VoidCallback onToggleCase;
  final VoidCallback onPrev;
  final VoidCallback onNext;
  final VoidCallback onClose;

  const _FindInFileBar({
    required this.controller,
    required this.matchCount,
    required this.activeIndex,
    required this.caseSensitive,
    required this.onChanged,
    required this.onToggleCase,
    required this.onPrev,
    required this.onNext,
    required this.onClose,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final countLabel = controller.text.isEmpty
        ? ''
        : (matchCount == 0 ? '0/0' : '${activeIndex + 1}/$matchCount');
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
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
            child: TextField(
              controller: controller,
              autofocus: true,
              onChanged: onChanged,
              onSubmitted: (_) => onNext(),
              decoration: const InputDecoration(
                hintText: 'Find in file...',
                isDense: true,
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
              ),
            ),
          ),
          if (countLabel.isNotEmpty) ...[
            const SizedBox(width: 8),
            Text(
              countLabel,
              style: theme.textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
              ),
            ),
          ],
          IconButton(
            icon: Text(
              'Aa',
              style: TextStyle(
                fontWeight: FontWeight.w700,
                fontSize: 12,
                color: caseSensitive
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
            visualDensity: VisualDensity.compact,
            tooltip: 'Match case',
            onPressed: onToggleCase,
          ),
          IconButton(
            icon: const Icon(Icons.keyboard_arrow_up, size: 19),
            visualDensity: VisualDensity.compact,
            onPressed: matchCount > 0 ? onPrev : null,
          ),
          IconButton(
            icon: const Icon(Icons.keyboard_arrow_down, size: 19),
            visualDensity: VisualDensity.compact,
            onPressed: matchCount > 0 ? onNext : null,
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 18),
            visualDensity: VisualDensity.compact,
            onPressed: onClose,
          ),
        ],
      ),
    );
  }
}

class _SelectedLineBar extends StatelessWidget {
  final int startLine;
  final int endLine;
  final VoidCallback onCopyLines;
  final VoidCallback onCopyRef;
  final VoidCallback onClear;

  const _SelectedLineBar({
    required this.startLine,
    required this.endLine,
    required this.onCopyLines,
    required this.onCopyRef,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = startLine == endLine
        ? 'Line $startLine'
        : 'Lines $startLine–$endLine';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: theme.colorScheme.primary.withValues(alpha: 0.08),
        border: Border(
          bottom: BorderSide(
            color: theme.colorScheme.primary.withValues(alpha: 0.25),
          ),
        ),
      ),
      child: Row(
        children: [
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w600,
              color: theme.colorScheme.primary,
            ),
          ),
          const Spacer(),
          TextButton.icon(
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            icon: const Icon(Icons.copy_outlined, size: 14),
            label: const Text('Copy'),
            onPressed: onCopyLines,
          ),
          TextButton.icon(
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            icon: const Icon(Icons.tag, size: 14),
            label: const Text('#L'),
            onPressed: onCopyRef,
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 16),
            visualDensity: VisualDensity.compact,
            onPressed: onClear,
          ),
        ],
      ),
    );
  }
}

class _FooterToggleChip extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback? onTap;

  const _FooterToggleChip({
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: active
              ? theme.colorScheme.primary.withValues(alpha: 0.14)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: active ? theme.colorScheme.primary : theme.dividerColor,
          ),
        ),
        child: Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            fontWeight: FontWeight.w600,
            color: onTap == null
                ? theme.colorScheme.onSurface.withValues(alpha: 0.3)
                : (active ? theme.colorScheme.primary : null),
          ),
        ),
      ),
    );
  }
}

class GitStatusBadge extends StatelessWidget {
  final String status;
  final bool compact;

  const GitStatusBadge({super.key, required this.status, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final letter = status.isEmpty ? 'M' : status[0].toUpperCase();
    final Color color = switch (letter) {
      'A' || 'U' => isDark ? const Color(0xFF4ADE80) : const Color(0xFF1A7F37),
      'D' => isDark ? const Color(0xFFF87171) : const Color(0xFFCF222E),
      'R' || 'C' => isDark ? const Color(0xFFC084FC) : const Color(0xFF8250DF),
      _ => isDark ? const Color(0xFFFBBF24) : const Color(0xFF9A6700),
    };
    return Container(
      width: compact ? 20 : 22,
      height: compact ? 20 : 22,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Text(
        letter,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: compact ? 10.5 : 11,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}
