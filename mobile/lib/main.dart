import 'dart:async';
import 'package:flutter/material.dart';
import 'services/hippo_client.dart';
import 'theme/hippo_theme.dart';
import 'ui/home_shell.dart';
import 'ui/pairing_screen.dart';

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
  const HippoApp({super.key, required this.client});

  @override
  State<HippoApp> createState() => _HippoAppState();
}

class _HippoAppState extends State<HippoApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.client.onAppResumed();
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
