import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hippo_app/services/device_services.dart';
import 'package:hippo_app/services/hippo_client.dart';

class _MemKv implements KeyValueStore {
  final Map<String, String> _m = {};
  @override
  Future<String?> read(String key) async => _m[key];
  @override
  Future<void> write(String key, String value) async => _m[key] = value;
  @override
  Future<void> delete(String key) async => _m.remove(key);
}

class _NoopAlerts implements ResetAlertScheduler {
  @override
  Future<void> init() async {}
  @override
  Future<bool> ensurePermissions() async => true;
  @override
  Future<void> scheduleResetAlert({
    required String provider,
    required String displayName,
    required DateTime resetAt,
  }) async {}
  @override
  Future<void> showEventNotification({
    required int id,
    required String title,
    required String body,
  }) async {}
  @override
  Future<void> clearEventNotification(int id) async {}
  @override
  Future<void> updatePersistentFiveHourQuota({
    required String title,
    required String body,
    required List<FiveHourQuotaItem> items,
  }) async {}
  @override
  Future<void> clearPersistentFiveHourQuota() async {}
}

class _AllowBio implements BiometricGuard {
  @override
  Future<bool> confirmApproval(String title) async => true;
}

void main() {
  test(
    'Dart HippoClient pairs and completes E2EE RPC with Rust hippo daemon',
    () async {
      final bin = File('../target/release/hippo');
      if (!bin.existsSync()) {
        return;
      }

      final tmp = await Directory.systemTemp.createTemp('hippo_e2e_');
      Process? daemon;
      try {
        // Pick ephemeral free port.
        final sock = await ServerSocket.bind('127.0.0.1', 0);
        final wsPort = sock.port;
        await sock.close();
        final ideSock = await ServerSocket.bind('127.0.0.1', 0);
        final idePort = ideSock.port;
        await ideSock.close();

        final initRes = await Process.run(bin.path, [
          '--state-dir',
          tmp.path,
          'init',
          '--bind',
          '127.0.0.1:$wsPort',
        ]);
        expect(initRes.exitCode, 0, reason: '${initRes.stderr}');

        // Update ide_bridge_port so it won't clash with any running local daemon.
        final cfgFile = File('${tmp.path}/config.toml');
        final cfgText = await cfgFile.readAsString();
        await cfgFile.writeAsString(
          cfgText.replaceFirst(
            'ide_bridge_port = 7750',
            'ide_bridge_port = $idePort',
          ),
        );

        final pairRes = await Process.run(bin.path, [
          '--state-dir',
          tmp.path,
          'pair',
          '--direct-url',
          'ws://127.0.0.1:$wsPort/ws',
        ]);
        expect(pairRes.exitCode, 0, reason: '${pairRes.stderr}');

        final uriLine = (pairRes.stdout as String)
            .split('\n')
            .firstWhere((l) => l.startsWith('hippo://pair?d='));

        daemon = await Process.start(bin.path, [
          '--state-dir',
          tmp.path,
          'daemon',
          'run',
        ]);

        // Wait briefly for daemon listener.
        await Future.delayed(const Duration(milliseconds: 300));

        final client = HippoClient(
          store: _MemKv(),
          alerts: _NoopAlerts(),
          biometrics: _AllowBio(),
          allowLoopback: true,
        );
        await client.init();
        await client.pairFromUri(uriLine.trim());

        // Wait for E2EE handshake + initial RPCs (list_workspaces, get_quotas).
        final deadline = DateTime.now().add(const Duration(seconds: 12));
        while (DateTime.now().isBefore(deadline) &&
            (client.status != ConnectionStatus.connected ||
                client.adapters.isEmpty ||
                client.quotas.isEmpty)) {
          await Future.delayed(const Duration(milliseconds: 50));
        }

        expect(
          client.status,
          ConnectionStatus.connected,
          reason: 'statusMessage=${client.statusMessage}',
        );
        expect(client.adapters.length, 4);
        expect(client.adapters.first.id, 'agy');
        expect(
          client.adapters.map((a) => a.id),
          containsAll(['agy', 'claude', 'codex', 'opencode']),
        );
        expect(client.adapters.first.models, isNotEmpty);
        expect(
          client.adapters.first.models.first.label,
          'Gemini 4 Hydrogen (High)',
        );
        final oc = client.adapters.firstWhere((a) => a.id == 'opencode');
        expect(oc.displayName, 'OpenCode');
        expect(oc.models, isNotEmpty);
        await client.setQuotaBudget(
          provider: 'agy',
          maxRequests: 60,
          windowHours: 1,
        );
        final qDeadline = DateTime.now().add(const Duration(seconds: 3));
        while (DateTime.now().isBefore(qDeadline) &&
            !client.quotas.any((q) => q.provider == 'agy')) {
          await Future.delayed(const Duration(milliseconds: 50));
        }
        final agy = client.quotas.firstWhere((q) => q.provider == 'agy');
        expect(agy.confidence, 'configured');
        expect(agy.remainingPercent, 100.0);
        await client.disconnect();
      } finally {
        daemon?.kill();
        if (daemon != null) {
          await daemon.exitCode.timeout(
            const Duration(seconds: 2),
            onTimeout: () => -1,
          );
        }
        if (tmp.existsSync()) {
          await tmp.delete(recursive: true);
        }
      }
    },
  );
}
