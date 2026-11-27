import 'package:flutter/material.dart';
import 'services/hippo_client.dart';
import 'theme/hippo_theme.dart';
import 'ui/home_shell.dart';
import 'ui/pairing_screen.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final client = HippoClient();
  await client.init();
  runApp(HippoApp(client: client));
}

class HippoApp extends StatelessWidget {
  final HippoClient client;
  const HippoApp({super.key, required this.client});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: client,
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
