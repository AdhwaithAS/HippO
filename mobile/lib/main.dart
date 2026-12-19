import 'dart:async';
import 'package:flutter/material.dart';
import 'services/app_updater.dart';
import 'services/hippo_client.dart';
import 'theme/hippo_theme.dart';
import 'ui/home_shell.dart';
import 'ui/pairing_screen.dart';
import 'ui/widgets/update_prompt_dialog.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  ErrorWidget.builder = (FlutterErrorDetails details) {
    final msg = details.exceptionAsString();
    return Material(
      color: const Color(0xFF141417),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF1D1D22),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFEF4444)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.error_outline_rounded,
                    color: Color(0xFFEF4444),
                    size: 28,
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Something went wrong',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 15,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    msg,
                    maxLines: 5,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFD4D4D8),
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  };
  final client = HippoClient();
  await client.init();
  if (client.pairedHost != null) {
    unawaited(client.connect());
  }
  runApp(HippoApp(client: client));
}

class HippoApp extends StatefulWidget {
  final HippoClient client;
  final AppUpdater? updater;
  final bool enableAutoUpdateCheck;

  const HippoApp({
    super.key,
    required this.client,
    this.updater,
    this.enableAutoUpdateCheck = true,
  });

  @override
  State<HippoApp> createState() => _HippoAppState();
}

class _HippoAppState extends State<HippoApp> with WidgetsBindingObserver {
  static const _recheckInterval = Duration(minutes: 30);

  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();
  bool _checkingUpdate = false;
  bool _dialogOpen = false;
  String? _dismissedVersion;
  DateTime? _lastCheckAt;
  String? _lastCheckedDaemonVersion;

  AppUpdater get _updater => widget.updater ?? AppUpdater.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.client.connectionNotifier.addListener(_onConnectionChanged);
    if (widget.enableAutoUpdateCheck) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_checkUpdatesIfNeeded());
      });
    }
  }

  @override
  void dispose() {
    widget.client.connectionNotifier.removeListener(_onConnectionChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onConnectionChanged() {
    if (!widget.enableAutoUpdateCheck) return;
    final dv = widget.client.daemonVersion;
    if (widget.client.status == ConnectionStatus.connected &&
        dv != null &&
        dv != _lastCheckedDaemonVersion) {
      unawaited(_checkUpdatesIfNeeded(forceCheck: true));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.client.onAppResumed();
      if (widget.enableAutoUpdateCheck) {
        unawaited(_checkUpdatesIfNeeded());
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      widget.client.onAppPaused();
    }
  }

  Future<void> _checkUpdatesIfNeeded({bool forceCheck = false}) async {
    if (_checkingUpdate || _dialogOpen || !mounted) return;
    final now = DateTime.now();
    if (!forceCheck &&
        _lastCheckAt != null &&
        now.difference(_lastCheckAt!) < _recheckInterval) {
      return;
    }
    _checkingUpdate = true;
    try {
      final dv = widget.client.daemonVersion;
      final outcome = await _updater.evaluateUpdates(daemonVersion: dv);
      _lastCheckAt = DateTime.now();
      _lastCheckedDaemonVersion = dv;
      if (!mounted || outcome == null || !outcome.hasAnyUpdate) return;
      if (!outcome.isForced && _dismissedVersion == outcome.latestVersion) {
        return;
      }
      final navCtx = _navKey.currentContext;
      if (navCtx == null || !navCtx.mounted) return;

      _dialogOpen = true;
      await showDialog<void>(
        context: navCtx,
        barrierDismissible: !outcome.isForced,
        builder: (_) => UpdatePromptDialog(
          outcome: outcome,
          updater: _updater,
          onRecheck: () => _updater.evaluateUpdates(
            daemonVersion: widget.client.daemonVersion,
          ),
        ),
      );
      _dialogOpen = false;
      if (!outcome.isForced) {
        _dismissedVersion = outcome.latestVersion;
      }
    } finally {
      _checkingUpdate = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    return ListenableBuilder(
      // The root only depends on connection/theme changes. Listening to the
      // client itself rebuilds the whole MaterialApp on every 50 ms chat
      // stream tick.
      listenable: client.connectionNotifier,
      builder: (context, _) {
        return MaterialApp(
          navigatorKey: _navKey,
          title: 'HippO',
          debugShowCheckedModeBanner: false,
          themeMode: client.themeMode,
          theme: HippoTheme.build(
            brightness: Brightness.light,
            accent: client.accentTheme,
          ),
          darkTheme: HippoTheme.build(
            brightness: Brightness.dark,
            accent: client.accentTheme,
          ),
          home: client.pairedHost == null
              ? PairingScreen(client: client)
              : HomeShell(client: client),
        );
      },
    );
  }
}
