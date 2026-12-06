import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import '../../protocol/hippo_messages.dart';
import '../../services/hippo_client.dart';

String _formatMediaSize(int bytes) {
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

String _mediaFileName(String path) {
  final norm = path.replaceAll('\\', '/');
  final idx = norm.lastIndexOf('/');
  return idx == -1 ? norm : norm.substring(idx + 1);
}

String _mediaExtension(String path) {
  final name = _mediaFileName(path);
  final dot = name.lastIndexOf('.');
  return dot != -1 ? name.substring(dot) : '.mp4';
}

Future<void> triggerFileDownload(
  BuildContext context,
  HippoClient client,
  String path,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    final saved = await client.downloadFile(path);
    messenger?.showSnackBar(
      SnackBar(content: Text('Saved ${_mediaFileName(path)} to $saved')),
    );
  } catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text('Download failed: $e')));
  }
}

class ImageFileViewer extends StatefulWidget {
  final HippoClient client;
  final FileSnapshot file;
  final VoidCallback onBack;

  const ImageFileViewer({
    super.key,
    required this.client,
    required this.file,
    required this.onBack,
  });

  @override
  State<ImageFileViewer> createState() => _ImageFileViewerState();
}

class _ImageFileViewerState extends State<ImageFileViewer> {
  final TransformationController _transformCtrl = TransformationController();

  @override
  void dispose() {
    _transformCtrl.dispose();
    super.dispose();
  }

  void _resetZoom() {
    _transformCtrl.value = Matrix4.identity();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final file = widget.file;
    final bytes = file.binaryBytes ?? Uint8List(0);
    final name = _mediaFileName(file.path);
    final sizeLabel = _formatMediaSize(file.totalBytes ?? bytes.length);

    return Column(
      children: [
        _MediaViewerHeader(
          icon: Icons.image_outlined,
          title: name,
          subtitle: '${file.mimeType ?? 'image'} · $sizeLabel',
          onBack: widget.onBack,
          menuItems: const [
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
            PopupMenuItem(
              value: 'view_code',
              child: ListTile(
                dense: true,
                leading: Icon(Icons.code, size: 18),
                title: Text('View as code'),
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
          onSelected: (action) {
            switch (action) {
              case 'download':
                triggerFileDownload(context, widget.client, file.path);
              case 'copy_path':
                Clipboard.setData(ClipboardData(text: file.path));
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(SnackBar(content: Text('Copied ${file.path}')));
              case 'view_code':
                widget.client.readFile(file.path, viewKind: FileViewKind.code);
              case 'refresh':
                widget.client.readFile(file.path, viewKind: FileViewKind.image);
            }
          },
        ),
        Expanded(
          child: Container(
            width: double.infinity,
            color: theme.colorScheme.surfaceContainerLowest,
            child: bytes.isEmpty
                ? Center(
                    child: Text(
                      'Empty image file',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.6,
                        ),
                      ),
                    ),
                  )
                : InteractiveViewer(
                    transformationController: _transformCtrl,
                    minScale: 0.5,
                    maxScale: 6.0,
                    child: Center(
                      child: Image.memory(
                        bytes,
                        fit: BoxFit.contain,
                        errorBuilder: (ctx, err, _) => Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.broken_image_outlined,
                                size: 40,
                                color: theme.colorScheme.error,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                'Unable to decode image ($name)',
                                textAlign: TextAlign.center,
                                style: theme.textTheme.bodyMedium,
                              ),
                              const SizedBox(height: 12),
                              FilledButton.icon(
                                onPressed: () => triggerFileDownload(
                                  context,
                                  widget.client,
                                  file.path,
                                ),
                                icon: const Icon(Icons.download_outlined),
                                label: const Text('Download file'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainer,
            border: Border(top: BorderSide(color: theme.dividerColor)),
          ),
          child: Row(
            children: [
              Text(
                'Pinch to zoom · Drag to pan',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: _resetZoom,
                icon: const Icon(Icons.fit_screen_outlined, size: 16),
                label: const Text('Reset'),
              ),
              const SizedBox(width: 4),
              FilledButton.tonalIcon(
                onPressed: () =>
                    triggerFileDownload(context, widget.client, file.path),
                icon: const Icon(Icons.download_outlined, size: 16),
                label: const Text('Download'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class VideoFileViewer extends StatefulWidget {
  final HippoClient client;
  final FileSnapshot file;
  final VoidCallback onBack;

  const VideoFileViewer({
    super.key,
    required this.client,
    required this.file,
    required this.onBack,
  });

  @override
  State<VideoFileViewer> createState() => _VideoFileViewerState();
}

class _VideoFileViewerState extends State<VideoFileViewer> {
  VideoPlayerController? _controller;
  File? _tempFile;
  bool _initializing = true;
  String? _error;
  bool _muted = false;

  @override
  void initState() {
    super.initState();
    _initVideo();
  }

  @override
  void didUpdateWidget(covariant VideoFileViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file.path != widget.file.path ||
        oldWidget.file.binaryBytes != widget.file.binaryBytes) {
      _disposePlayer();
      _initVideo();
    }
  }

  Future<void> _initVideo() async {
    setState(() {
      _initializing = true;
      _error = null;
    });
    final bytes = widget.file.binaryBytes;
    if (bytes == null || bytes.isEmpty) {
      setState(() {
        _initializing = false;
        _error = 'Video file is empty.';
      });
      return;
    }

    try {
      final ext = _mediaExtension(widget.file.path);
      final tmp = File(
        '${Directory.systemTemp.path}/hippo_vid_${DateTime.now().microsecondsSinceEpoch}$ext',
      );
      await tmp.writeAsBytes(bytes, flush: true);
      if (!mounted) {
        if (await tmp.exists()) await tmp.delete();
        return;
      }
      _tempFile = tmp;
      final ctrl = VideoPlayerController.file(tmp);
      _controller = ctrl;
      await ctrl.initialize();
      if (!mounted) return;
      ctrl.addListener(_onVideoTick);
      setState(() {
        _initializing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _initializing = false;
        _error = e.toString();
      });
    }
  }

  void _onVideoTick() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _disposePlayer() async {
    final ctrl = _controller;
    _controller = null;
    if (ctrl != null) {
      ctrl.removeListener(_onVideoTick);
      await ctrl.dispose();
    }
    final tmp = _tempFile;
    _tempFile = null;
    if (tmp != null && await tmp.exists()) {
      try {
        await tmp.delete();
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _disposePlayer();
    super.dispose();
  }

  String _formatDuration(Duration d) {
    final mins = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final secs = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (d.inHours > 0) {
      return '${d.inHours}:$mins:$secs';
    }
    return '$mins:$secs';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final file = widget.file;
    final bytes = file.binaryBytes ?? Uint8List(0);
    final name = _mediaFileName(file.path);
    final sizeLabel = _formatMediaSize(file.totalBytes ?? bytes.length);
    final ctrl = _controller;

    return Column(
      children: [
        _MediaViewerHeader(
          icon: Icons.videocam_outlined,
          title: name,
          subtitle: '${file.mimeType ?? 'video'} · $sizeLabel',
          onBack: widget.onBack,
          menuItems: const [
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
            PopupMenuItem(
              value: 'refresh',
              child: ListTile(
                dense: true,
                leading: Icon(Icons.refresh, size: 18),
                title: Text('Reload from workstation'),
              ),
            ),
          ],
          onSelected: (action) {
            switch (action) {
              case 'download':
                triggerFileDownload(context, widget.client, file.path);
              case 'copy_path':
                Clipboard.setData(ClipboardData(text: file.path));
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(SnackBar(content: Text('Copied ${file.path}')));
              case 'refresh':
                widget.client.readFile(file.path, viewKind: FileViewKind.video);
            }
          },
        ),
        Expanded(
          child: Container(
            width: double.infinity,
            color: Colors.black,
            child: _initializing
                ? const Center(child: CircularProgressIndicator())
                : _error != null || ctrl == null || !ctrl.value.isInitialized
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.videocam_off_outlined,
                            size: 40,
                            color: Colors.white.withValues(alpha: 0.7),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            _error ?? 'Unable to play video ($name)',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: Colors.white70,
                            ),
                          ),
                          const SizedBox(height: 16),
                          FilledButton.icon(
                            onPressed: () => triggerFileDownload(
                              context,
                              widget.client,
                              file.path,
                            ),
                            icon: const Icon(Icons.download_outlined),
                            label: const Text('Download file'),
                          ),
                        ],
                      ),
                    ),
                  )
                : GestureDetector(
                    onTap: () {
                      if (ctrl.value.isPlaying) {
                        ctrl.pause();
                      } else {
                        ctrl.play();
                      }
                    },
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Center(
                          child: AspectRatio(
                            aspectRatio: ctrl.value.aspectRatio > 0
                                ? ctrl.value.aspectRatio
                                : 16 / 9,
                            child: VideoPlayer(ctrl),
                          ),
                        ),
                        if (!ctrl.value.isPlaying)
                          Container(
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.5),
                              shape: BoxShape.circle,
                            ),
                            padding: const EdgeInsets.all(14),
                            child: const Icon(
                              Icons.play_arrow_rounded,
                              size: 44,
                              color: Colors.white,
                            ),
                          ),
                      ],
                    ),
                  ),
          ),
        ),
        if (ctrl != null && ctrl.value.isInitialized)
          Container(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainer,
              border: Border(top: BorderSide(color: theme.dividerColor)),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                VideoProgressIndicator(
                  ctrl,
                  allowScrubbing: true,
                  padding: const EdgeInsets.symmetric(vertical: 6),
                ),
                Row(
                  children: [
                    IconButton(
                      icon: Icon(
                        ctrl.value.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                      ),
                      tooltip: ctrl.value.isPlaying ? 'Pause' : 'Play',
                      onPressed: () {
                        if (ctrl.value.isPlaying) {
                          ctrl.pause();
                        } else {
                          ctrl.play();
                        }
                      },
                    ),
                    Text(
                      '${_formatDuration(ctrl.value.position)} / ${_formatDuration(ctrl.value.duration)}',
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontFamily: 'monospace',
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: Icon(
                        _muted
                            ? Icons.volume_off_outlined
                            : Icons.volume_up_outlined,
                      ),
                      tooltip: _muted ? 'Unmute' : 'Mute',
                      onPressed: () {
                        setState(() {
                          _muted = !_muted;
                        });
                        ctrl.setVolume(_muted ? 0.0 : 1.0);
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.download_outlined),
                      tooltip: 'Download file',
                      onPressed: () => triggerFileDownload(
                        context,
                        widget.client,
                        file.path,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _MediaViewerHeader extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onBack;
  final List<PopupMenuEntry<String>> menuItems;
  final ValueChanged<String> onSelected;

  const _MediaViewerHeader({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onBack,
    required this.menuItems,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainer,
        border: Border(bottom: BorderSide(color: theme.dividerColor)),
      ),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back, size: 20),
            tooltip: 'Back to files',
            onPressed: onBack,
          ),
          Icon(icon, size: 18, color: theme.colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              ],
            ),
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, size: 20),
            tooltip: 'File actions',
            onSelected: onSelected,
            itemBuilder: (_) => menuItems,
          ),
        ],
      ),
    );
  }
}
