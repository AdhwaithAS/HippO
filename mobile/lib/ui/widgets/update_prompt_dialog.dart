import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../services/app_updater.dart';
import '../../services/device_services.dart';
import '../../theme/hippo_theme.dart';

/// Modal update prompt for both the mobile app and the workstation daemon.
///
/// When [outcome.isForced] is true, the dialog cannot be dismissed until the
/// required update is completed and re-checked.
class UpdatePromptDialog extends StatefulWidget {
  final UpdateCheckOutcome outcome;
  final AppUpdater updater;
  final Future<UpdateCheckOutcome?> Function()? onRecheck;

  const UpdatePromptDialog({
    super.key,
    required this.outcome,
    required this.updater,
    this.onRecheck,
  });

  @override
  State<UpdatePromptDialog> createState() => _UpdatePromptDialogState();
}

class _UpdatePromptDialogState extends State<UpdatePromptDialog> {
  static const String _daemonUpdateCmd = 'hippo update';

  late UpdateCheckOutcome _outcome;
  bool _downloading = false;
  bool _rechecking = false;
  bool _needsPermission = false;
  double? _progress;
  String? _statusText;
  String? _error;
  String? _cachedApkPath;

  @override
  void initState() {
    super.initState();
    _outcome = widget.outcome;
  }

  @override
  void didUpdateWidget(covariant UpdatePromptDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.outcome != widget.outcome) {
      _outcome = widget.outcome;
    }
  }

  Future<void> _startAppUpdate() async {
    if (_downloading) return;
    var release = _outcome.release;
    if (release == null &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android) {
      setState(() {
        _downloading = true;
        _error = null;
        _progress = null;
        _statusText = 'Fetching release details...';
      });
      try {
        final installed = await widget.updater.getInstalledVersion();
        release = await widget.updater.fetchLatestRelease(installed: installed);
      } catch (_) {
        release = null;
      }
      if (!mounted) return;
      if (release == null) {
        setState(() => _downloading = false);
      }
    }
    final canSelfUpdateAndroid =
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        release?.apkAsset != null;

    if (!canSelfUpdateAndroid) {
      final url = release?.releaseUrl ?? AppUpdater.fallbackReleasePageUrl;
      final launched = await openExternalUrl(url);
      if (!launched && mounted) {
        await Clipboard.setData(ClipboardData(text: url));
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Copied link: $url')));
      }
      return;
    }

    if (_needsPermission && _cachedApkPath != null) {
      setState(() {
        _downloading = true;
        _error = null;
        _progress = null;
        _statusText = 'Opening Android installer...';
      });
      try {
        final res = await widget.updater.installApkFile(_cachedApkPath!);
        if (!mounted) return;
        setState(() {
          _downloading = false;
          _needsPermission = res.needsPermission;
          _error = res.needsPermission
              ? 'Allow "Install unknown apps" for HippO in Android settings, then tap Install Again.'
              : null;
        });
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _downloading = false;
          _error = 'Could not launch installer: $e';
        });
      }
      return;
    }

    setState(() {
      _downloading = true;
      _needsPermission = false;
      _error = null;
      _progress = 0;
      _statusText = 'Starting download...';
    });

    try {
      final installed = await widget.updater.getInstalledVersion();
      final cacheDir = installed.updateCacheDir;
      if (cacheDir != null && cacheDir.isNotEmpty) {
        _cachedApkPath = '$cacheDir/hippo-update.apk';
      }
      final res = await widget.updater.downloadAndInstall(
        release!,
        installed: installed,
        onProgress: (fraction, status) {
          if (!mounted) return;
          setState(() {
            _progress = fraction;
            _statusText = status;
          });
        },
      );
      if (!mounted) return;
      if (res.needsPermission) {
        setState(() {
          _downloading = false;
          _needsPermission = true;
          _error =
              'Allow "Install unknown apps" for HippO in Android settings, then tap Install Again.';
        });
        return;
      }
      setState(() => _downloading = false);
    } on AppUpdateException catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = 'Update failed: $e';
      });
    }
  }

  Future<void> _recheck() async {
    if (_rechecking || widget.onRecheck == null) return;
    setState(() {
      _rechecking = true;
      _error = null;
    });
    try {
      final next = await widget.onRecheck!();
      if (!mounted) return;
      if (next == null || !next.hasAnyUpdate) {
        Navigator.of(context).pop();
        return;
      }
      setState(() {
        _outcome = next;
        _rechecking = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _rechecking = false);
    }
  }

  Future<void> _copyDaemonCommand() async {
    await Clipboard.setData(const ClipboardData(text: _daemonUpdateCmd));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Copied: $_daemonUpdateCmd')));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isForced = _outcome.isForced;

    return PopScope(
      canPop: !isForced,
      child: AlertDialog(
        titlePadding: const EdgeInsets.fromLTRB(24, 22, 24, 8),
        contentPadding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
        actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        title: Row(
          children: [
            Icon(
              isForced
                  ? Icons.system_update_alt_rounded
                  : Icons.system_update_rounded,
              size: 22,
              color: isForced
                  ? theme.colorScheme.error
                  : theme.colorScheme.primary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                isForced ? 'Update Required' : 'Update Available',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  isForced
                      ? 'This version is no longer supported. Please update to continue using HippO.'
                      : 'A newer version of HippO is ready to install.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.78),
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: HippoSpacing.s16),
                if (_outcome.appUpdateAvailable)
                  _VersionRowCard(
                    title: 'Mobile App',
                    currentVersion: 'v${_outcome.installedAppVersion}',
                    latestVersion: 'v${_outcome.latestVersion}',
                    requiredUpdate: _outcome.appUpdateRequired,
                  ),
                if (_outcome.appUpdateAvailable &&
                    _outcome.daemonUpdateAvailable)
                  const SizedBox(height: HippoSpacing.s8),
                if (_outcome.daemonUpdateAvailable)
                  _DaemonUpdateCard(
                    currentVersion: 'v${_outcome.installedDaemonVersion}',
                    latestVersion: 'v${_outcome.latestVersion}',
                    requiredUpdate: _outcome.daemonUpdateRequired,
                    command: _daemonUpdateCmd,
                    onCopy: _copyDaemonCommand,
                  ),
                if (_outcome.notes.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: theme.dividerColor),
                    ),
                    child: Text(
                      _outcome.notes,
                      maxLines: 5,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.75,
                        ),
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
                if (_downloading) ...[
                  const SizedBox(height: 12),
                  LinearProgressIndicator(value: _progress),
                  const SizedBox(height: 6),
                  Text(
                    _statusText ??
                        (_progress != null
                            ? 'Downloading update (${(_progress! * 100).round()}%)...'
                            : 'Downloading update...'),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                    ),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          if (!isForced)
            TextButton(
              onPressed: _downloading
                  ? null
                  : () => Navigator.of(context).pop(),
              child: const Text('Later'),
            ),
          if (isForced && widget.onRecheck != null)
            OutlinedButton(
              onPressed: _rechecking || _downloading ? null : _recheck,
              child: Text(_rechecking ? 'Checking...' : 'Re-check'),
            ),
          if (_outcome.appUpdateAvailable)
            FilledButton(
              key: const ValueKey('update_dialog_install_btn'),
              onPressed: _downloading ? null : _startAppUpdate,
              child: Text(
                _needsPermission
                    ? 'Install Again'
                    : _downloading
                    ? 'Downloading...'
                    : 'Update App',
              ),
            )
          else if (!isForced)
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('OK'),
            ),
        ],
      ),
    );
  }
}

class _VersionRowCard extends StatelessWidget {
  final String title;
  final String currentVersion;
  final String latestVersion;
  final bool requiredUpdate;

  const _VersionRowCard({
    required this.title,
    required this.currentVersion,
    required this.latestVersion,
    required this.requiredUpdate,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '$currentVersion → $latestVersion',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.72),
                  ),
                ),
              ],
            ),
          ),
          if (requiredUpdate)
            Text(
              'Required',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.error,
                fontWeight: FontWeight.w700,
              ),
            ),
        ],
      ),
    );
  }
}

class _DaemonUpdateCard extends StatelessWidget {
  final String currentVersion;
  final String latestVersion;
  final bool requiredUpdate;
  final String command;
  final VoidCallback onCopy;

  const _DaemonUpdateCard({
    required this.currentVersion,
    required this.latestVersion,
    required this.requiredUpdate,
    required this.command,
    required this.onCopy,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Workstation Daemon',
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$currentVersion → $latestVersion',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.72,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (requiredUpdate)
                Text(
                  'Required',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.error,
                    fontWeight: FontWeight.w700,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: theme.scaffoldBackgroundColor,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: theme.dividerColor),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    command,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12.5,
                    ),
                  ),
                ),
                InkWell(
                  key: const ValueKey('update_dialog_copy_daemon_cmd'),
                  borderRadius: BorderRadius.circular(6),
                  onTap: onCopy,
                  child: const Padding(
                    padding: EdgeInsets.all(4),
                    child: Icon(Icons.copy_rounded, size: 16),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
