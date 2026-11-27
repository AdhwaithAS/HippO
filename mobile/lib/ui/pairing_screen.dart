import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../services/hippo_client.dart';
import '../theme/hippo_theme.dart';
import 'settings_sheet.dart';

class PairingScreen extends StatefulWidget {
  final HippoClient client;
  const PairingScreen({super.key, required this.client});

  @override
  State<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends State<PairingScreen> {
  final _uriCtrl = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _uriCtrl.dispose();
    super.dispose();
  }

  Future<void> _pair([String? overrideUri]) async {
    final uri = (overrideUri ?? _uriCtrl.text).trim();
    if (uri.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.client.pairFromUri(uri);
      if (mounted &&
          widget.client.status == ConnectionStatus.offline &&
          widget.client.statusMessage != null) {
        setState(() => _error = widget.client.statusMessage);
      } else if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    } catch (e) {
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _scanQr() async {
    final scanned = await Navigator.of(
      context,
    ).push<String>(MaterialPageRoute(builder: (_) => const _QrScannerPage()));
    if (scanned != null && scanned.isNotEmpty) {
      _uriCtrl.text = scanned;
      await _pair(scanned);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('HippO'),
        actions: [
          IconButton(
            icon: Icon(
              theme.brightness == Brightness.dark
                  ? Icons.light_mode_outlined
                  : Icons.dark_mode_outlined,
            ),
            tooltip: 'Switch White / Dark mode',
            onPressed: () {
              final next = theme.brightness == Brightness.dark
                  ? ThemeMode.light
                  : ThemeMode.dark;
              widget.client.setThemeMode(next);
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
                builder: (_) => SettingsSheet(client: widget.client),
              );
            },
          ),
        ],
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: HippoSpacing.p24,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: Image.asset(
                      'assets/hippo-mascot.jpg',
                      width: 88,
                      height: 88,
                      fit: BoxFit.cover,
                    ),
                  ),
                ),
                const SizedBox(height: HippoSpacing.s24),
                Text(
                  'Pair with your workstation',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: HippoSpacing.s8),
                Text(
                  'Run `hippo pair` on your desktop, then scan the QR code or paste the URI.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                  ),
                ),
                const SizedBox(height: HippoSpacing.s24),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _scanQr,
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: HippoSpacing.s16,
                      vertical: HippoSpacing.s16,
                    ),
                  ),
                  icon: const Icon(Icons.qr_code_scanner),
                  label: const Text('Scan Desktop QR'),
                ),
                const SizedBox(height: HippoSpacing.s16),
                TextField(
                  controller: _uriCtrl,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: 'hippo://pair?d=...',
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: HippoSpacing.s16),
                  Text(
                    _error!,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ],
                const SizedBox(height: HippoSpacing.s24),
                FilledButton(
                  onPressed: _busy ? null : () => _pair(),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: HippoSpacing.s24,
                      vertical: HippoSpacing.s16,
                    ),
                  ),
                  child: Text(_busy ? 'Connecting...' : 'Pair & Connect'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _QrScannerPage extends StatelessWidget {
  const _QrScannerPage();

  @override
  Widget build(BuildContext context) {
    var handled = false;
    return Scaffold(
      appBar: AppBar(title: const Text('Scan Pairing QR')),
      body: MobileScanner(
        onDetect: (capture) {
          if (handled) return;
          for (final code in capture.barcodes) {
            final raw = code.rawValue;
            if (raw != null && raw.startsWith('hippo://pair?')) {
              handled = true;
              Navigator.of(context).pop(raw);
              break;
            }
          }
        },
      ),
    );
  }
}
