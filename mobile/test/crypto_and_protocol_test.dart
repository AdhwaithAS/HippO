import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hippo_app/main.dart';
import 'package:hippo_app/protocol/hippo_crypto.dart';
import 'package:hippo_app/protocol/hippo_messages.dart';
import 'package:hippo_app/services/device_services.dart';
import 'package:hippo_app/services/hippo_client.dart';
import 'package:hippo_app/theme/hippo_theme.dart';
import 'package:hippo_app/ui/adapter_logo.dart';
import 'package:hippo_app/ui/settings_sheet.dart';

class InMemoryKvStore implements KeyValueStore {
  final Map<String, String> _data = {};
  @override
  Future<String?> read(String key) async => _data[key];
  @override
  Future<void> write(String key, String value) async => _data[key] = value;
  @override
  Future<void> delete(String key) async => _data.remove(key);
}

class NoopAlerts implements ResetAlertScheduler {
  String? lastFiveHourTitle;
  String? lastFiveHourBody;
  List<FiveHourQuotaItem> lastFiveHourItems = [];
  bool clearedFiveHour = false;
  final List<({int id, String title, String body})> events = [];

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
  }) async {
    events.add((id: id, title: title, body: body));
  }

  @override
  Future<void> clearEventNotification(int id) async {
    events.removeWhere((e) => e.id == id);
  }

  @override
  Future<void> updatePersistentFiveHourQuota({
    required String title,
    required String body,
    required List<FiveHourQuotaItem> items,
  }) async {
    clearedFiveHour = false;
    lastFiveHourTitle = title;
    lastFiveHourBody = body;
    lastFiveHourItems = items;
  }

  @override
  Future<void> clearPersistentFiveHourQuota() async {
    clearedFiveHour = true;
    lastFiveHourTitle = null;
    lastFiveHourBody = null;
  }
}

class AllowBiometrics implements BiometricGuard {
  @override
  Future<bool> confirmApproval(String title) async => true;
}

class _FakeBackgroundWorker implements BackgroundWorkerController {
  int startCount = 0;
  int stopCount = 0;
  String? lastStatus;

  @override
  Future<void> start({String? statusText}) async {
    startCount += 1;
    lastStatus = statusText;
  }

  @override
  Future<void> stop() async {
    stopCount += 1;
  }

  @override
  Future<void> updateStatus(String statusText) async {
    lastStatus = statusText;
  }
}

void main() {
  test('parses pairing URI bundle', () {
    final json = jsonEncode({
      'version': 1,
      'host_id': '11111111-1111-1111-1111-111111111111',
      'host_name': 'dev-box',
      'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
      'direct_urls': ['ws://100.64.0.2:7749/ws'],
      'relay_url': 'wss://relay.example.com/ws',
      'pairing_secret': 'sec',
      'expires_at_unix': 2000000000,
    });
    final uri = 'hippo://pair?d=${base64Encode(utf8.encode(json))}';
    final parsed = PairingBundle.fromUri(uri);
    expect(parsed.hostName, 'dev-box');
    expect(parsed.directUrls.first, 'ws://100.64.0.2:7749/ws');
  });

  test('parses conversation summary with RFC-3339 updated_at', () {
    final summary = ConversationSummary.fromJson({
      'id': 'c1',
      'workspace_id': 'ws1',
      'adapter': 'agy',
      'title': 'Fix the bug',
      'updated_at': '2026-11-27T18:56:49.123456Z',
      'message_count': 3,
    });
    expect(
      summary.updatedAt,
      DateTime.parse('2026-11-27T18:56:49.123456Z').millisecondsSinceEpoch,
    );
    expect(summary.messageCount, 3);
  });

  test('parses conversation summary with legacy numeric updated_at', () {
    final summary = ConversationSummary.fromJson({
      'id': 'c1',
      'workspace_id': 'ws1',
      'adapter': 'agy',
      'title': 'Fix the bug',
      'updated_at': 2000000000000,
      'message_count': 1,
    });
    expect(summary.updatedAt, 2000000000000);
  });

  test('startClientHandshake signs pairing init packet', () async {
    final kp = await generateOrLoadEd25519KeyPair(null);
    final res = await startClientHandshake(
      hostId: '11111111-1111-1111-1111-111111111111',
      hostEd25519PkB64: base64Encode((await kp.extractPublicKey()).bytes),
      clientId: '22222222-2222-2222-2222-222222222222',
      clientName: 'test-phone',
      clientEdKeyPair: kp,
    );
    expect(res.initJson['client_name'], 'test-phone');
  });

  testWidgets('switches white/dark mode and theme accent cleanly', (
    tester,
  ) async {
    final client = HippoClient(
      store: InMemoryKvStore(),
      alerts: NoopAlerts(),
      biometrics: AllowBiometrics(),
    );
    await client.init();
    await tester.pumpWidget(HippoApp(client: client));
    await tester.pumpAndSettle();

    expect(find.text('Pair with your workstation'), findsOneWidget);
    expect(client.accentTheme, HippoAccentTheme.monochrome);
    await client.setThemeMode(ThemeMode.light);
    await client.setAccentTheme(HippoAccentTheme.cobalt);
    await tester.pumpAndSettle();
    expect(client.themeMode, ThemeMode.light);
    expect(client.accentTheme, HippoAccentTheme.cobalt);
  });

  test('unpair clears saved host and state', () async {
    final kv = InMemoryKvStore();
    await kv.write(
      'hippo_paired_host',
      jsonEncode({
        'version': 1,
        'host_id': '11111111-1111-1111-1111-111111111111',
        'host_name': 'dev-box',
        'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
        'direct_urls': ['ws://127.0.0.1:7749/ws'],
        'relay_url': null,
        'pairing_secret': 'sec',
        'expires_at_unix': 2000000000,
      }),
    );

    final client = HippoClient(
      store: kv,
      alerts: NoopAlerts(),
      biometrics: AllowBiometrics(),
    );
    await client.init();
    expect(client.pairedHost, isNotNull);

    await client.unpair();
    expect(client.pairedHost, isNull);
    expect(await kv.read('hippo_paired_host'), isNull);
  });

  test('orders workspaces by recent use and first seen', () async {
    final kv = InMemoryKvStore();
    final now = DateTime.now().millisecondsSinceEpoch;
    await kv.write(
      'hippo_workspace_activity',
      jsonEncode({
        'first_seen': {
          'old': now - 3000,
          'recent': now - 4000,
          'new': now - 1000,
        },
        'last_used': {
          'old': now - 500,
          'recent': now - 2000,
          'new': now - 3000,
        },
      }),
    );

    final client = HippoClient(
      store: kv,
      alerts: NoopAlerts(),
      biometrics: AllowBiometrics(),
    );
    await client.init();
    client.workspaces = [
      WorkspaceInfo(
        id: 'old',
        name: 'Old',
        rootPath: '/old',
        ideConnected: false,
      ),
      WorkspaceInfo(
        id: 'recent',
        name: 'Recent',
        rootPath: '/recent',
        ideConnected: false,
      ),
      WorkspaceInfo(
        id: 'new',
        name: 'New',
        rootPath: '/new',
        ideConnected: false,
      ),
    ];

    expect(client.orderedWorkspaces.map((w) => w.id).toList(), [
      'old',
      'new',
      'recent',
    ]);
  });

  testWidgets('shows Not connected in quota tab when host is disconnected', (
    tester,
  ) async {
    final kv = InMemoryKvStore();
    await kv.write(
      'hippo_paired_host',
      jsonEncode({
        'version': 1,
        'host_id': '11111111-1111-1111-1111-111111111111',
        'host_name': 'dev-box',
        'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
        'direct_urls': ['ws://127.0.0.1:7749/ws'],
        'relay_url': null,
        'pairing_secret': 'sec',
        'expires_at_unix': 2000000000,
      }),
    );

    final client = HippoClient(
      store: kv,
      alerts: NoopAlerts(),
      biometrics: AllowBiometrics(),
    );
    await client.init();
    await tester.pumpWidget(HippoApp(client: client));
    await tester.pumpAndSettle();

    expect(find.text('Not connected'), findsOneWidget);
    expect(find.text('404 • CONNECTION LOST'), findsOneWidget);
    expect(find.text('Reconnect'), findsOneWidget);
    expect(find.text('Re-pair'), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    // Direct / Relay must live inside SettingsSheet, not the top AppBar.
    expect(find.text('Direct'), findsNothing);
    expect(find.text('Relay'), findsNothing);

    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);
    expect(find.text('APPEARANCE'), findsOneWidget);
    expect(find.text('ALERTS & SECURITY'), findsOneWidget);
    expect(find.text('CONNECTION'), findsOneWidget);
    expect(find.text('Direct'), findsOneWidget);
    expect(find.text('Relay'), findsOneWidget);
  });

  testWidgets(
    'groups 5h and weekly limits in one card without agy source note',
    (tester) async {
      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': '11111111-1111-1111-1111-111111111111',
          'host_name': 'dev-box',
          'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
          'direct_urls': ['ws://127.0.0.1:7749/ws'],
          'relay_url': null,
          'pairing_secret': 'sec',
          'expires_at_unix': 2000000000,
        }),
      );

      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.status = ConnectionStatus.connected;
      client.quotas = [
        QuotaStatus(
          provider: 'agy:gemini-5h',
          displayName: 'Antigravity Gemini • 5h Limit',
          remainingPercent: 2,
          usedRequestsWindow: 4,
          estimatedTokensWindow: 1200,
          resetAt: DateTime.now().add(const Duration(hours: 1)),
          confidence: 'exact',
          sourceNote: 'Gemini 4 Hydrogen • Live via agy /usage',
        ),
        QuotaStatus(
          provider: 'agy:gemini-weekly',
          displayName: 'Antigravity Gemini • Weekly Limit',
          remainingPercent: 75,
          usedRequestsWindow: 12,
          estimatedTokensWindow: 4800,
          resetAt: DateTime.now().add(const Duration(days: 3)),
          confidence: 'exact',
          sourceNote: 'Gemini 4 Hydrogen • Live via agy /usage',
        ),
      ];

      await tester.pumpWidget(HippoApp(client: client));
      await tester.pumpAndSettle();

      expect(find.text('Antigravity Gemini'), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);
      expect(find.text('5h limit'), findsOneWidget);
      expect(find.text('Weekly limit'), findsOneWidget);
      expect(find.text('EXACT'), findsNothing);
      expect(find.textContaining('Live via agy'), findsNothing);
      expect(find.byType(Card), findsOneWidget);
    },
  );

  testWidgets('prompt tab lands on tool chooser and previous chats', (
    tester,
  ) async {
    final kv = InMemoryKvStore();
    await kv.write(
      'hippo_paired_host',
      jsonEncode({
        'version': 1,
        'host_id': '11111111-1111-1111-1111-111111111111',
        'host_name': 'dev-box',
        'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
        'direct_urls': ['ws://127.0.0.1:7749/ws'],
        'relay_url': null,
        'pairing_secret': 'sec',
        'expires_at_unix': 2000000000,
      }),
    );

    final client = HippoClient(
      store: kv,
      alerts: NoopAlerts(),
      biometrics: AllowBiometrics(),
    );
    await client.init();
    client.status = ConnectionStatus.connected;
    client.selectedWorkspaceId = 'ws1';
    client.adapters = [
      AdapterInfo(id: 'agy', displayName: 'Antigravity', available: true),
      AdapterInfo(id: 'claude', displayName: 'Claude Code', available: true),
      AdapterInfo(id: 'codex', displayName: 'OpenAI Codex', available: false),
    ];
    client.conversations = [
      ConversationSummary(
        id: 'c1',
        workspaceId: 'ws1',
        adapter: 'agy',
        title: 'Fix pairing bug',
        updatedAt: 0,
        messageCount: 2,
      ),
    ];

    await tester.pumpWidget(HippoApp(client: client));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Prompt'));
    await tester.pumpAndSettle();

    expect(find.text('Start a new chat'), findsOneWidget);
    expect(find.byKey(const ValueKey('ai_tool_selector')), findsOneWidget);
    expect(find.text('Antigravity'), findsOneWidget);
    expect(find.textContaining('not on PATH'), findsNothing);
    expect(find.textContaining('Codex'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('ai_tool_selector')));
    await tester.pumpAndSettle();
    expect(find.text('AI Tool'), findsOneWidget);
    expect(find.text('Claude Code'), findsOneWidget);
    expect(find.textContaining('not on PATH'), findsNothing);
    await tester.tap(find.text('Claude Code').last);
    await tester.pumpAndSettle();
    expect(client.selectedAdapterId, 'claude');

    await tester.drag(find.text('Start a new chat'), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(find.text('Fix pairing bug'), findsOneWidget);
  });

  testWidgets(
    'composer action switches between voice and send based on input',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;

      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': '11111111-1111-1111-1111-111111111111',
          'host_name': 'dev-box',
          'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
          'direct_urls': ['ws://127.0.0.1:7749/ws'],
          'relay_url': null,
          'pairing_secret': 'sec',
          'expires_at_unix': 2000000000,
        }),
      );
      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.status = ConnectionStatus.connected;
      client.workspaces = [
        WorkspaceInfo(
          id: 'ws1',
          name: 'hippo',
          rootPath: '/tmp/hippo',
          ideConnected: false,
        ),
      ];
      client.selectedWorkspaceId = 'ws1';
      client.adapters = [
        AdapterInfo(id: 'agy', displayName: 'Antigravity', available: true),
      ];
      client.selectedAdapterId = 'agy';

      await tester.pumpWidget(
        HippoApp(client: client, enableAutoUpdateCheck: false),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('composer_voice_button')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('composer_send_button')), findsNothing);

      await tester.enterText(find.byType(TextField).first, 'Hello there');
      await tester.pump();
      expect(find.byKey(const ValueKey('composer_voice_button')), findsNothing);
      expect(
        find.byKey(const ValueKey('composer_send_button')),
        findsOneWidget,
      );

      await tester.enterText(find.byType(TextField).first, '   ');
      await tester.pump();
      expect(
        find.byKey(const ValueKey('composer_voice_button')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('composer_send_button')), findsNothing);

      debugDefaultTargetPlatformOverride = null;
    },
  );

  test(
    'syncFiveHourNotification pins 5h limits and ignores weekly limits',
    () async {
      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': '11111111-1111-1111-1111-111111111111',
          'host_name': 'dev-box',
          'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
          'direct_urls': ['ws://127.0.0.1:7749/ws'],
          'relay_url': null,
          'pairing_secret': 'sec',
          'expires_at_unix': 2000000000,
        }),
      );

      final alerts = NoopAlerts();
      final client = HippoClient(
        store: kv,
        alerts: alerts,
        biometrics: AllowBiometrics(),
      );
      await client.init();

      client.quotas = [
        QuotaStatus(
          provider: 'agy:gemini-5h',
          displayName: 'Antigravity Gemini • 5h Limit',
          remainingPercent: 82,
          usedRequestsWindow: 4,
          estimatedTokensWindow: 1200,
          resetAt: DateTime.now().add(const Duration(hours: 2, minutes: 15)),
          confidence: 'exact',
          sourceNote: '',
        ),
        QuotaStatus(
          provider: 'agy:gemini-weekly',
          displayName: 'Antigravity Gemini • Weekly Limit',
          remainingPercent: 75,
          usedRequestsWindow: 12,
          estimatedTokensWindow: 4800,
          resetAt: DateTime.now().add(const Duration(days: 3)),
          confidence: 'exact',
          sourceNote: '',
        ),
        QuotaStatus(
          provider: 'agy:3p-5h',
          displayName: 'Antigravity Claude / GPT • 5h Limit',
          remainingPercent: 100,
          usedRequestsWindow: 0,
          estimatedTokensWindow: 0,
          resetAt: DateTime.now().add(const Duration(hours: 5)),
          confidence: 'exact',
          sourceNote: '',
        ),
        QuotaStatus(
          provider: 'codex',
          displayName: 'OpenAI Codex',
          remainingPercent: 60,
          usedRequestsWindow: 10,
          estimatedTokensWindow: 5000,
          resetAt: DateTime.now().add(const Duration(hours: 1, minutes: 30)),
          confidence: 'exact',
          sourceNote: '',
        ),
      ];

      await client.syncFiveHourNotification();
      expect(alerts.clearedFiveHour, isFalse);
      expect(alerts.lastFiveHourItems.length, 2);
      expect(alerts.lastFiveHourItems[0].label, 'Gemini');
      expect(alerts.lastFiveHourItems[1].label, 'Claude/GPT');
      expect(
        alerts.lastFiveHourTitle,
        '5h Limits: Gemini 82% • Claude/GPT 100%',
      );
      expect(alerts.lastFiveHourBody, isNot(contains('Weekly')));

      // User can pick which 2 tools show in the 5h notification.
      await client.toggleNotificationQuotaProvider('codex');
      await client.toggleNotificationQuotaProvider('agy:gemini-5h');
      expect(alerts.lastFiveHourItems.length, 2);
      expect(alerts.lastFiveHourItems[0].label, 'OpenAI Codex');
      expect(alerts.lastFiveHourItems[1].label, 'Gemini');
      expect(
        alerts.lastFiveHourTitle,
        '5h Limits: OpenAI Codex 60% • Gemini 82%',
      );

      await client.setPersistentFiveHourNotification(false);
      expect(alerts.clearedFiveHour, isTrue);
    },
  );

  test(
    'restores cached quotas and catches up reset alerts missed while away',
    () async {
      final kv = InMemoryKvStore();
      final resetAt = DateTime.now().subtract(const Duration(hours: 1));
      await kv.write(
        'hippo_quota_snapshot',
        jsonEncode({
          'saved_at': resetAt.toUtc().toIso8601String(),
          'quotas': [
            {
              'provider': 'agy:gemini-5h',
              'display_name': 'Antigravity Gemini • 5h Limit',
              'remaining_percent': 0.0,
              'used_requests_window': 50,
              'estimated_tokens_window': 500000,
              'reset_at': resetAt.toUtc().toIso8601String(),
              'confidence': 'exact',
              'source_note': '',
            },
          ],
        }),
      );

      final alerts = NoopAlerts();
      final client = HippoClient(
        store: kv,
        alerts: alerts,
        biometrics: AllowBiometrics(),
      );
      await client.init();
      await Future<void>.delayed(Duration.zero);

      expect(client.quotas, hasLength(1));
      expect(client.quotas.first.remainingPercent, 100);
      expect(client.quotas.first.resetAt, isNull);
      expect(
        alerts.events.any(
          (e) => e.title.contains('Gemini') && e.title.contains('restored'),
        ),
        isTrue,
      );
      // The stale exhausted window is cleared in cache so it is not re-notified.
      final cached = await kv.read('hippo_quota_snapshot');
      expect(cached, isNotNull);
      expect(cached, contains('"reset_at":null'));

      final secondAlerts = NoopAlerts();
      final secondClient = HippoClient(
        store: kv,
        alerts: secondAlerts,
        biometrics: AllowBiometrics(),
      );
      await secondClient.init();
      await Future<void>.delayed(Duration.zero);
      expect(
        secondAlerts.events.any((e) => e.title.contains('restored')),
        isFalse,
      );
    },
  );

  test('ignores loopback URLs and updates remote/relay endpoints', () async {
    expect(HippoClient.isLoopbackUrl('ws://127.0.0.1:7749/ws'), isTrue);
    expect(HippoClient.isLoopbackUrl('ws://localhost:7749/ws'), isTrue);
    expect(HippoClient.isLoopbackUrl('ws://192.168.1.25:7749/ws'), isFalse);
    expect(HippoClient.isLoopbackUrl('wss://relay.example.com/ws'), isFalse);

    final kv = InMemoryKvStore();
    await kv.write(
      'hippo_paired_host',
      jsonEncode({
        'version': 1,
        'host_id': '11111111-1111-1111-1111-111111111111',
        'host_name': 'dev-box',
        'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
        'direct_urls': ['ws://127.0.0.1:7749/ws'],
        'relay_url': null,
        'pairing_secret': 'sec',
        'expires_at_unix': 2000000000,
      }),
    );

    final client = HippoClient(
      store: kv,
      alerts: NoopAlerts(),
      biometrics: AllowBiometrics(),
    );
    await client.init();
    await client.connect();
    expect(client.status, ConnectionStatus.offline);
    expect(client.statusMessage, contains('No reachable remote/LAN'));
  });

  test(
    'notifies when workstation connection breaks unexpectedly, not on manual disconnect',
    () async {
      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': '11111111-1111-1111-1111-111111111111',
          'host_name': 'dev-box',
          'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
          'direct_urls': ['ws://192.0.2.1:7749/ws'],
          'relay_url': null,
          'pairing_secret': 'sec',
          'expires_at_unix': 2000000000,
        }),
      );

      final alerts = NoopAlerts();
      final client = HippoClient(
        store: kv,
        alerts: alerts,
        biometrics: AllowBiometrics(),
      );
      await client.init();
      await client.connect();
      expect(client.status, ConnectionStatus.offline);
      expect(
        alerts.events.any((e) => e.title == 'Disconnected from dev-box'),
        isTrue,
      );

      alerts.events.clear();
      await client.disconnect();
      expect(alerts.events, isEmpty);
    },
  );

  test('resolves workspace file:// links with spaces and parentheses', () async {
    final client = HippoClient(
      store: InMemoryKvStore(),
      alerts: NoopAlerts(),
      biometrics: AllowBiometrics(),
    );
    await client.init();
    client.workspaces = [
      WorkspaceInfo(
        id: 'ws1',
        name: 'hippo',
        rootPath: '/home/dev/Projects (c)/OpenSource/hippo',
        ideConnected: false,
      ),
    ];
    client.selectedWorkspaceId = 'ws1';

    final resolved = client.resolveFileTarget(
      'file:///home/dev/Projects%20(c)/OpenSource/hippo/crates/hippo-daemon/src/main.rs#L10-L20',
    );
    expect(resolved, isNotNull);
    expect(resolved!.workspaceId, 'ws1');
    expect(resolved.relPath, 'crates/hippo-daemon/src/main.rs');
    expect(resolved.isDir, isFalse);

    final relResolved = client.resolveFileTarget('./mobile/pubspec.yaml');
    expect(relResolved?.relPath, 'mobile/pubspec.yaml');
  });

  testWidgets(
    'renders markdown file link cleanly and switches to Code tab on tap',
    (tester) async {
      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': '11111111-1111-1111-1111-111111111111',
          'host_name': 'dev-box',
          'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
          'direct_urls': ['ws://127.0.0.1:7749/ws'],
          'relay_url': null,
          'pairing_secret': 'sec',
          'expires_at_unix': 2000000000,
        }),
      );

      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.status = ConnectionStatus.connected;
      client.workspaces = [
        WorkspaceInfo(
          id: 'ws1',
          name: 'hippo',
          rootPath: '/home/dev/Projects (c)/OpenSource/hippo',
          ideConnected: false,
        ),
      ];
      client.selectedWorkspaceId = 'ws1';

      final turn1 = PromptTurn(
        requestId: 'r1',
        jobId: 'j1',
        adapter: 'agy',
        prompt: 'hi',
        status: 'completed',
      );
      turn1.output.write(
        'Hi! How can I help you with hippo or [main.rs](file:///home/dev/Projects%20(c)/OpenSource/hippo/crates/hippo-daemon/src/main.rs) today?',
      );
      client.promptHistory.add(turn1);

      await tester.pumpWidget(HippoApp(client: client));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();

      expect(find.text('Back'), findsOneWidget);
      expect(find.text('Default model'), findsOneWidget);
      expect(find.text('YOLO'), findsOneWidget);
      expect(find.text('Chats'), findsNothing);
      expect(find.text('New'), findsNothing);

      expect(find.textContaining('file:///'), findsNothing);
      expect(find.text('main.rs'), findsOneWidget);

      await tester.tap(find.text('main.rs'));
      await tester.pumpAndSettle();

      final nav = tester.widget<NavigationBar>(find.byType(NavigationBar));
      expect(nav.selectedIndex, 2);
    },
  );

  testWidgets(
    'hold or right swipe on previous chat opens edit and delete options',
    (tester) async {
      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': '11111111-1111-1111-1111-111111111111',
          'host_name': 'dev-box',
          'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
          'direct_urls': ['ws://127.0.0.1:7749/ws'],
          'relay_url': null,
          'pairing_secret': 'sec',
          'expires_at_unix': 2000000000,
        }),
      );

      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.status = ConnectionStatus.connected;
      client.selectedWorkspaceId = 'ws1';
      client.conversations = [
        ConversationSummary(
          id: 'c1',
          workspaceId: 'ws1',
          adapter: 'agy',
          title: 'Old chat name',
          updatedAt: 0,
          messageCount: 2,
        ),
      ];

      await tester.pumpWidget(HippoApp(client: client));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();

      // Long press opens Edit name / Delete chat actions.
      await tester.longPress(find.text('Old chat name'));
      await tester.pumpAndSettle();
      expect(find.text('Edit name'), findsOneWidget);
      expect(find.text('Delete chat'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // Right swipe opens Rename Chat directly.
      await tester.drag(find.text('Old chat name'), const Offset(300, 0));
      await tester.pumpAndSettle();
      expect(find.text('Rename Chat'), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, 'Renamed chat');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(client.conversations.first.title, 'Renamed chat');
      expect(find.text('Renamed chat'), findsOneWidget);

      // Left swipe opens Delete confirmation directly.
      await tester.drag(find.text('Renamed chat'), const Offset(-300, 0));
      await tester.pumpAndSettle();
      expect(find.text('Delete chat?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();
      expect(client.conversations, isEmpty);
    },
  );

  test(
    'rejects invalid pairing bundle schemes/versions and expired bundles',
    () async {
      final badSchemeJson = jsonEncode({
        'version': 1,
        'host_id': '11111111-1111-1111-1111-111111111111',
        'host_name': 'dev-box',
        'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
        'direct_urls': ['http://192.168.1.5:7749/ws'],
        'relay_url': null,
        'pairing_secret': 'sec',
        'expires_at_unix': 2000000000,
      });
      expect(
        () => PairingBundle.fromUri(
          'hippo://pair?d=${base64Encode(utf8.encode(badSchemeJson))}',
        ),
        throwsFormatException,
      );

      final expiredJson = jsonEncode({
        'version': 1,
        'host_id': '11111111-1111-1111-1111-111111111111',
        'host_name': 'dev-box',
        'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
        'direct_urls': ['ws://192.168.1.5:7749/ws'],
        'relay_url': null,
        'pairing_secret': 'sec',
        'expires_at_unix': 1000,
      });
      final client = HippoClient(
        store: InMemoryKvStore(),
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      await expectLater(
        () => client.pairFromUri(
          'hippo://pair?d=${base64Encode(utf8.encode(expiredJson))}',
        ),
        throwsStateError,
      );
    },
  );

  test('relay client auth signs challenge nonce', () async {
    final kp = await generateOrLoadEd25519KeyPair(null);
    final sig = await signRelayClientAuth(
      hostId: '11111111-1111-1111-1111-111111111111',
      clientId: '22222222-2222-2222-2222-222222222222',
      clientEdKeyPair: kp,
      nonceB64: base64Encode(List<int>.filled(32, 9)),
    );
    expect(base64Decode(sig).length, 64);
  });

  test('parses conversation active_status and turn timestamps', () {
    final summary = ConversationSummary.fromJson({
      'id': 'c_run',
      'workspace_id': 'ws1',
      'adapter': 'agy',
      'title': 'Active task',
      'updated_at': '2026-11-28T10:00:00Z',
      'message_count': 2,
      'active_status': 'running',
    });
    expect(summary.activeStatus, 'running');
    expect(summary.isRunning, isTrue);

    final turn = ConversationTurn.fromJson({
      'job_id': 'j1',
      'adapter': 'agy',
      'prompt': 'Build UI',
      'output': 'Done',
      'tools': ['read_file'],
      'status': 'completed',
      'started_at': '2026-11-28T10:00:00Z',
      'completed_at': '2026-11-28T10:00:14.200Z',
    });
    expect(turn.startedAt, isNotNull);
    expect(turn.completedAt, isNotNull);
    expect(turn.completedAt!.difference(turn.startedAt!).inMilliseconds, 14200);
  });

  test(
    'queues follow-up prompts, edits, reorders, deletes, and dispatches per-prompt model without started-new-chat banner',
    () async {
      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': '11111111-1111-1111-1111-111111111111',
          'host_name': 'dev-box',
          'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
          'direct_urls': ['ws://127.0.0.1:7749/ws'],
          'relay_url': null,
          'pairing_secret': 'sec',
          'expires_at_unix': 2000000000,
        }),
      );
      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.workspaces = [
        WorkspaceInfo(
          id: 'ws1',
          name: 'hippo',
          rootPath: '/tmp/hippo',
          ideConnected: false,
        ),
      ];
      client.selectedWorkspaceId = 'ws1';
      client.adapters = [
        AdapterInfo(
          id: 'agy',
          displayName: 'Antigravity',
          available: true,
          models: [
            ModelOption(id: 'gemini-2.5-pro', label: 'Gemini 2.5 Pro'),
            ModelOption(id: 'claude-sonnet-4', label: 'Claude Sonnet 4'),
          ],
        ),
      ];
      client.selectedAdapterId = 'agy';
      client.selectedModel = 'gemini-2.5-pro';

      final sentRpcs = <Map<String, dynamic>>[];
      client.debugOnSendRpc = sentRpcs.add;

      await client.runPrompt('First task', ApprovalMode.askBeforeWrite, true);
      expect(client.isPromptBusy, isTrue);
      expect(sentRpcs.last['model'], 'gemini-2.5-pro');

      final firstReqId = sentRpcs.last['request_id'] as String;
      await client.handleServerMessageForTest({
        'type': 'job_accepted',
        'request_id': firstReqId,
        'job_id': 'job-1',
        'conversation_id': 'conv-1',
      });

      final q1 = client.enqueuePrompt(
        prompt: 'Second task',
        mode: ApprovalMode.askBeforeWrite,
        includeIdeContext: true,
        model: client.selectedModel,
      );
      client.enqueuePrompt(
        prompt: 'Third task',
        mode: ApprovalMode.autoSafe,
        includeIdeContext: true,
        model: 'claude-sonnet-4',
      );
      final q3 = client.enqueuePrompt(
        prompt: 'Remove me',
        mode: ApprovalMode.askBeforeWrite,
        includeIdeContext: true,
        model: null,
      );

      client.updateQueuedPrompt(q1.id, prompt: 'Edited second task');
      client.updateQueuedPromptModel(q1.id, null);
      client.deleteQueuedPrompt(q3.id);
      client.reorderQueuedPrompts(1, 0);
      expect(client.promptQueue.map((e) => e.prompt).toList(), [
        'Third task',
        'Edited second task',
      ]);

      await client.handleServerMessageForTest({
        'type': 'job_event_envelope',
        'job_id': 'job-1',
        'seq': 1,
        'timestamp': '2026-11-28T10:00:12Z',
        'event': {'kind': 'completed', 'exit_code': 0},
      });
      await client.handleServerMessageForTest({
        'type': 'job_event_envelope',
        'job_id': 'job-1',
        'seq': 2,
        'timestamp': '2026-11-28T10:00:12Z',
        'event': {'kind': 'status_changed', 'status': 'completed'},
      });

      expect(client.promptQueue.length, 1);
      expect(client.promptHistory.length, 2);
      expect(client.promptHistory.last.prompt, 'Third task');
      expect(client.promptHistory.last.model, 'claude-sonnet-4');
      expect(client.selectedModel, 'gemini-2.5-pro');
      expect(
        sentRpcs.where((m) => m['type'] == 'run_prompt').last['model'],
        'claude-sonnet-4',
      );

      // No "Started a new chat" banner on session_reset.
      await client.handleServerMessageForTest({'type': 'session_reset'});
      expect(client.statusMessage, isNull);
    },
  );

  testWidgets(
    'approvals empty icon, decreasing quota bar, landing controls, collapsible tools, timing, and queue UI',
    (tester) async {
      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': '11111111-1111-1111-1111-111111111111',
          'host_name': 'dev-box',
          'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
          'direct_urls': ['ws://127.0.0.1:7749/ws'],
          'relay_url': null,
          'pairing_secret': 'sec',
          'expires_at_unix': 2000000000,
        }),
      );

      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.status = ConnectionStatus.connected;
      client.workspaces = [
        WorkspaceInfo(
          id: 'ws1',
          name: 'hippo',
          rootPath: '/tmp/hippo',
          ideConnected: false,
        ),
      ];
      client.selectedWorkspaceId = 'ws1';
      client.adapters = [
        AdapterInfo(
          id: 'agy',
          displayName: 'Antigravity',
          available: true,
          models: [
            ModelOption(id: 'gemini-2.5-pro', label: 'Gemini 2.5 Pro'),
            ModelOption(id: 'claude-sonnet-4', label: 'Claude Sonnet 4'),
          ],
        ),
      ];
      client.selectedAdapterId = 'agy';
      client.quotas = [
        QuotaStatus(
          provider: 'agy',
          displayName: 'Antigravity',
          remainingPercent: 80,
          usedRequestsWindow: 4,
          estimatedTokensWindow: 1200,
          resetAt: null,
          confidence: 'exact',
          sourceNote: '',
        ),
      ];
      client.conversations = [
        ConversationSummary(
          id: 'c_run',
          workspaceId: 'ws1',
          adapter: 'agy',
          title: 'Running background chat',
          updatedAt: 0,
          messageCount: 1,
          activeStatus: 'running',
        ),
      ];

      await tester.pumpWidget(HippoApp(client: client));
      await tester.pump(const Duration(milliseconds: 500));

      // Quota card shows Antigravity asset logo and decreasing widthFactor as percentage drops.
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Image &&
              w.image is AssetImage &&
              (w.image as AssetImage).assetName ==
                  'assets/antigravity-logo.png',
        ),
        findsOneWidget,
      );
      var frac = tester.widget<FractionallySizedBox>(
        find.byType(FractionallySizedBox).first,
      );
      expect(frac.widthFactor, closeTo(0.8, 0.01));

      await client.handleServerMessageForTest({
        'type': 'quotas_snapshot',
        'quotas': [
          {
            'provider': 'agy',
            'display_name': 'Antigravity',
            'remaining_percent': 20.0,
            'used_requests_window': 16,
            'estimated_tokens_window': 4800,
            'reset_at': null,
            'confidence': 'exact',
            'source_note': '',
          },
        ],
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      frac = tester.widget<FractionallySizedBox>(
        find.byType(FractionallySizedBox).first,
      );
      expect(frac.widthFactor, closeTo(0.2, 0.01));

      // Browser tab replaces Approve tab in bottom navigation.
      await tester.tap(find.text('Browser'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('E2EE Localhost Browser'), findsOneWidget);
      expect(find.byIcon(Icons.public), findsWidgets);

      // Prompt landing: controls sit at the bottom above composer, running chat has badge.
      await tester.tap(find.text('Prompt'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        find.byKey(const ValueKey('landing_composer_controls')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('landing_composer_controls')),
          matching: find.text('Default model'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('landing_composer_controls')),
          matching: find.text('YOLO'),
        ),
        findsOneWidget,
      );
      expect(find.text('Back'), findsNothing);
      expect(find.byKey(const ValueKey('conv_running_c_run')), findsOneWidget);
      expect(find.text('Running'), findsOneWidget);

      // Clear running summary and inspect completed turn first (tools collapsed + timing).
      client.conversations = [];
      final started = DateTime(2026, 11, 28, 10, 0, 0);
      final finishedTurn = PromptTurn(
        requestId: 'r_done',
        jobId: 'j_done',
        adapter: 'agy',
        prompt: 'Check repo',
        status: 'completed',
        startedAt: started,
        completedAt: started.add(const Duration(milliseconds: 14200)),
      );
      finishedTurn.tools.addAll(['read_file', 'run_command']);
      finishedTurn.output.write('All checks green.');
      client.promptHistory.add(finishedTurn);
      client.chatNotifier.emit();
      await tester.pumpAndSettle();

      // Tools start collapsed, expand on tap, and hide again on second tap.
      expect(find.text('Used 2 tools • run_command'), findsOneWidget);
      expect(find.text('read_file'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('tools_toggle_r_done')));
      await tester.pumpAndSettle();
      expect(find.text('read_file'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('tools_toggle_r_done')));
      await tester.pumpAndSettle();
      expect(find.text('read_file'), findsNothing);

      // Completed turn displays prompted clock time and task duration.
      expect(find.byKey(const ValueKey('turn_timing_r_done')), findsOneWidget);
      expect(find.textContaining('Prompted '), findsOneWidget);
      expect(find.text('Took 14.2s'), findsOneWidget);

      // Add active streaming turn + queued prompt and verify streaming indicator & queue UI.
      final streamingTurn = PromptTurn(
        requestId: 'r_stream',
        jobId: 'j_stream',
        adapter: 'agy',
        prompt: 'Next task',
        status: 'running',
      );
      streamingTurn.output.write('Partial streamed text...');
      client.promptHistory.add(streamingTurn);
      client.activeJobId = 'j_stream';
      client.activeJobStatus = 'running';
      final queuedItem = client.enqueuePrompt(
        prompt: 'Queued follow-up',
        mode: ApprovalMode.askBeforeWrite,
        includeIdeContext: true,
        model: 'claude-sonnet-4',
      );
      client.chatNotifier.emit();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 50));

      // Streaming animation remains visible even when partial text has arrived.
      expect(
        find.byKey(const ValueKey('turn_streaming_r_stream')),
        findsOneWidget,
      );
      expect(find.text('Streaming response...'), findsOneWidget);

      // Queued prompt displays per-prompt model selector, edit, and delete buttons.
      expect(find.byKey(const ValueKey('prompt_queue_panel')), findsOneWidget);
      expect(find.text('1. Queued follow-up'), findsOneWidget);
      expect(
        find.byKey(ValueKey('queue_model_${queuedItem.id}')),
        findsOneWidget,
      );
      expect(find.text('Claude Sonnet 4'), findsOneWidget);

      Future<void> pumpFrames() async {
        for (var k = 0; k < 5; k++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await tester.tap(find.byKey(ValueKey('queue_model_${queuedItem.id}')));
      await pumpFrames();
      expect(find.text('Model for queued prompt'), findsOneWidget);
      await tester.tap(find.text('Gemini 2.5 Pro').last);
      await pumpFrames();
      expect(queuedItem.model, 'gemini-2.5-pro');
      expect(client.selectedModel, isNull);

      await tester.tap(find.byKey(ValueKey('queue_delete_${queuedItem.id}')));
      await pumpFrames();
      expect(client.promptQueue, isEmpty);
    },
  );

  testWidgets(
    'prompt home view places model pill left and safety mode pill right with fixed equal widths',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(412, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': '11111111-1111-1111-1111-111111111111',
          'host_name': 'dev-box',
          'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
          'direct_urls': ['ws://127.0.0.1:7749/ws'],
          'relay_url': null,
          'pairing_secret': 'sec',
          'expires_at_unix': 2000000000,
        }),
      );
      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.status = ConnectionStatus.connected;
      client.workspaces = [
        WorkspaceInfo(
          id: 'ws1',
          name: 'hippo',
          rootPath: '/tmp/hippo',
          ideConnected: false,
        ),
      ];
      client.selectedWorkspaceId = 'ws1';
      client.adapters = [
        AdapterInfo(
          id: 'agy',
          displayName: 'Antigravity',
          available: true,
          models: [
            ModelOption(
              id: 'very-long-model',
              label:
                  'Gemini 4 Hydrogen Ultra Experimental Preview Build With Very Long Name',
            ),
          ],
        ),
      ];
      client.selectedAdapterId = 'agy';
      client.selectedModel = 'very-long-model';

      await tester.pumpWidget(HippoApp(client: client));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();

      final rowRect = tester.getRect(
        find.byKey(const ValueKey('landing_composer_controls')),
      );
      final modelRect = tester.getRect(
        find.byKey(const ValueKey('landing_model_pill')),
      );
      final modeRect = tester.getRect(
        find.byKey(const ValueKey('landing_mode_pill')),
      );

      expect(modelRect.left, closeTo(rowRect.left, 0.5));
      expect(modeRect.right, closeTo(rowRect.right, 0.5));
      expect(modelRect.right, lessThan(modeRect.left));
      expect(modelRect.width, closeTo(modeRect.width, 0.5));
      expect(modelRect.width, closeTo(164.0, 0.5));
    },
  );

  testWidgets(
    'long chat exposes a jump-to-latest arrow that returns to the newest turn',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(412, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': '11111111-1111-1111-1111-111111111111',
          'host_name': 'dev-box',
          'host_ed25519_pk': base64Encode(List<int>.filled(32, 7)),
          'direct_urls': ['ws://127.0.0.1:7749/ws'],
          'relay_url': null,
          'pairing_secret': 'sec',
          'expires_at_unix': 2000000000,
        }),
      );
      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.status = ConnectionStatus.connected;
      client.workspaces = [
        WorkspaceInfo(
          id: 'ws1',
          name: 'hippo',
          rootPath: '/tmp/hippo',
          ideConnected: false,
        ),
      ];
      client.selectedWorkspaceId = 'ws1';
      client.adapters = [
        AdapterInfo(id: 'agy', displayName: 'Antigravity', available: true),
      ];
      client.selectedAdapterId = 'agy';

      for (var i = 0; i < 10; i++) {
        final turn = PromptTurn(
          requestId: 'r_$i',
          jobId: 'j_$i',
          adapter: 'agy',
          prompt: 'Prompt number $i',
          status: 'completed',
        );
        turn.output.write(
          List.generate(12, (line) => 'Line $line of answer $i').join('\n'),
        );
        client.promptHistory.add(turn);
      }

      await tester.pumpWidget(HippoApp(client: client));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();

      final list = find.byKey(const ValueKey('chat_message_list'));
      final jump = find.byKey(const ValueKey('chat_jump_to_latest'));
      expect(list, findsOneWidget);
      expect(jump, findsNothing);

      // Scroll up through the history; the arrow should appear.
      await tester.drag(list, const Offset(0, 900));
      await tester.pumpAndSettle();
      expect(jump, findsOneWidget);

      // One tap returns to the most recent turn and hides the arrow.
      await tester.tap(jump);
      await tester.pumpAndSettle();
      expect(jump, findsNothing);
    },
  );

  test(
    '5m quota polling interval and background worker lifecycle controls',
    () async {
      expect(HippoClient.quotaPollInterval, const Duration(minutes: 5));
      expect(HippoClient.keepalivePingInterval, const Duration(seconds: 45));

      final kv = InMemoryKvStore();
      await kv.write(
        'hippo_paired_host',
        jsonEncode({
          'version': 1,
          'host_id': 'h_test',
          'host_name': 'desktop',
          'host_ed25519_pk': 'pk',
          'direct_urls': ['ws://127.0.0.1:8787/ws'],
          'expires_at_unix': 9999999999,
          'pairing_secret': '',
        }),
      );
      final worker = _FakeBackgroundWorker();
      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
        worker: worker,
      );
      await client.init();
      await Future.delayed(Duration.zero);

      expect(client.backgroundWorkerEnabled, isTrue);
      expect(worker.startCount, greaterThanOrEqualTo(1));

      await client.setBackgroundWorker(false);
      expect(client.backgroundWorkerEnabled, isFalse);
      expect(await kv.read('hippo_background_worker'), 'false');
      expect(worker.stopCount, greaterThanOrEqualTo(1));

      await client.setBackgroundWorker(true);
      expect(client.backgroundWorkerEnabled, isTrue);
      expect(await kv.read('hippo_background_worker'), 'true');
      expect(worker.startCount, greaterThanOrEqualTo(2));

      await client.handleServerMessageForTest({'type': 'pong'});
      await client.unpair();
      expect(client.pairedHost, isNull);
    },
  );

  testWidgets(
    'OpenCode quota card hides local logs text and expands submodel reqs/tokens',
    (tester) async {
      final client = HippoClient(
        store: InMemoryKvStore(),
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.pairedHost = PairingBundle(
        version: 1,
        hostId: 'h1',
        hostName: 'desktop',
        hostEd25519Pk: 'pk',
        directUrls: ['ws://127.0.0.1:8787/ws'],
        relayUrl: null,
        expiresAtUnix: 9999999999,
        pairingSecret: '',
      );
      client.status = ConnectionStatus.connected;
      client.adapters = [
        AdapterInfo(
          id: 'opencode',
          displayName: 'OpenCode',
          available: true,
          models: [
            ModelOption(
              id: 'opencode/deepseek-v4.1-flash-free',
              label: 'opencode • Deepseek V4.1 Flash Free',
            ),
            ModelOption(
              id: 'anthropic/claude-sonnet-4-5',
              label: 'anthropic • Claude Sonnet 4.5',
            ),
          ],
        ),
      ];
      client.quotas = [
        QuotaStatus(
          provider: 'opencode',
          displayName: 'OpenCode',
          remainingPercent: null,
          usedRequestsWindow: 3,
          estimatedTokensWindow: 41500,
          resetAt: null,
          confidence: 'local_usage',
          sourceNote: 'Read from local ~/.local/share/opencode/opencode.db',
        ),
        QuotaStatus(
          provider: 'opencode:opencode/deepseek-v4.1-flash-free',
          displayName: 'OpenCode • opencode/deepseek-v4.1-flash-free',
          remainingPercent: null,
          usedRequestsWindow: 2,
          estimatedTokensWindow: 19900,
          resetAt: null,
          confidence: 'local_usage',
          sourceNote: '2 Hippo reqs in 5h window',
        ),
      ];

      await tester.pumpWidget(HippoApp(client: client));
      await tester.pumpAndSettle();

      expect(find.text('LOCAL LOGS'), findsNothing);
      expect(find.textContaining('Read from local'), findsNothing);
      expect(find.text('3 reqs • 41.5k tokens'), findsOneWidget);
      expect(find.text('Models (2)'), findsOneWidget);

      await tester.tap(find.text('Models (2)'));
      await tester.pumpAndSettle();
      expect(find.text('opencode • Deepseek V4.1 Flash Free'), findsOneWidget);
      expect(find.text('2 reqs • 19.9k tokens'), findsNothing);

      await tester.tap(find.text('opencode • Deepseek V4.1 Flash Free'));
      await tester.pumpAndSettle();
      expect(find.text('2 reqs • 19.9k tokens'), findsOneWidget);
    },
  );

  testWidgets('swipe down in Prompt and Code areas dispatches refresh RPCs', (
    tester,
  ) async {
    final sent = <Map<String, dynamic>>[];
    final client = HippoClient(
      store: InMemoryKvStore(),
      alerts: NoopAlerts(),
      biometrics: AllowBiometrics(),
    );
    await client.init();
    client.pairedHost = PairingBundle(
      version: 1,
      hostId: 'h1',
      hostName: 'desktop',
      hostEd25519Pk: 'pk',
      directUrls: ['ws://127.0.0.1:8787/ws'],
      relayUrl: null,
      expiresAtUnix: 9999999999,
      pairingSecret: '',
    );
    client.status = ConnectionStatus.connected;
    client.workspaces = [
      WorkspaceInfo(
        id: 'ws1',
        name: 'hippo',
        rootPath: '/tmp/hippo',
        ideConnected: false,
      ),
    ];
    client.selectedWorkspaceId = 'ws1';
    client.currentEntries = [
      TreeEntry(
        name: 'README.md',
        path: 'README.md',
        isDir: false,
        sizeBytes: 128,
      ),
    ];
    client.debugOnSendRpc = (msg) => sent.add(msg);

    await tester.pumpWidget(HippoApp(client: client));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Prompt'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('prompt_refresh_btn')), findsNothing);
    sent.clear();

    await tester.fling(
      find.text('Start a new chat'),
      const Offset(0, 300),
      1000,
    );
    await tester.pumpAndSettle();
    expect(
      sent.map((m) => m['type']),
      containsAll(['list_workspaces', 'list_adapters', 'list_conversations']),
    );

    await tester.tap(find.text('Code'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('code_refresh_btn')), findsNothing);
    sent.clear();

    await tester.fling(find.text('README.md'), const Offset(0, 300), 1000);
    await tester.pumpAndSettle();
    expect(sent.map((m) => m['type']), contains('get_tree'));
  });

  test(
    'desktop_task_finished shows event notification and respects toggle',
    () async {
      final alerts = NoopAlerts();
      final client = HippoClient(
        store: InMemoryKvStore(),
        alerts: alerts,
        biometrics: AllowBiometrics(),
      );
      await client.init();

      await client.handleServerMessageForTest({
        'type': 'desktop_task_finished',
        'adapter': 'agy',
        'conversation_id': 'agy-ide:c1',
        'title': 'Refactor UI',
        'outcome': 'completed',
      });
      expect(alerts.events.length, 1);
      expect(alerts.events.first.title, 'Antigravity finished on desktop');
      expect(alerts.events.first.body, 'Refactor UI');

      await client.setDesktopTaskAlerts(false);
      await client.handleServerMessageForTest({
        'type': 'desktop_task_finished',
        'adapter': 'opencode',
        'conversation_id': 'opencode-sys:s1',
        'title': 'Fix auth',
        'outcome': 'succeeded',
      });
      expect(alerts.events.length, 1);
    },
  );

  test(
    'protocol/JSON error triggers auto-reconnect and newer connect wins cleanly',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => server.close(force: true));

      final hostKp = await Ed25519().newKeyPair();
      final hostPkB64 = base64Encode((await hostKp.extractPublicKey()).bytes);
      var connCount = 0;

      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        connCount += 1;
        final currentConn = connCount;
        if (currentConn == 1) {
          // Simulate Cloudflare 502 HTML error frame causing JSON decode failure.
          ws.add('<html>502 Bad Gateway</html>');
        } else {
          ws.listen((raw) async {
            final msg = jsonDecode(raw as String) as Map<String, dynamic>;
            if (msg['kind'] == 'handshake_init') {
              await ws.close();
            }
          });
        }
      });

      final client = HippoClient(
        store: InMemoryKvStore(),
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
        allowLoopback: true,
      );
      await client.init();
      client.pairedHost = PairingBundle(
        version: 1,
        hostId: '00000000-0000-0000-0000-000000000001',
        hostName: 'workstation',
        hostEd25519Pk: hostPkB64,
        directUrls: ['ws://127.0.0.1:${server.port}/ws'],
        relayUrl: null,
        expiresAtUnix: 9999999999,
        pairingSecret: '',
      );

      await client.connect();
      await Future.delayed(const Duration(milliseconds: 200));
      expect(client.status, ConnectionStatus.offline);
      expect(client.statusMessage, contains('Handshake/protocol error'));

      // Auto-reconnect timer (1s initial backoff) should dial connection #2 automatically.
      await Future.delayed(const Duration(milliseconds: 1250));
      expect(connCount, greaterThanOrEqualTo(2));

      // Overlapping connect() while previous close might still be completing does not
      // leave the client stuck in disconnected when retried.
      unawaited(client.connect());
      await client.connect();
      await Future.delayed(const Duration(milliseconds: 100));
      expect(connCount, greaterThanOrEqualTo(3));

      await client.disconnect();
      client.dispose();
    },
  );

  testWidgets(
    'File read limit defaults to 16 MB and can be increased in Settings',
    (tester) async {
      final kv = InMemoryKvStore();
      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      expect(client.fileReadLimitMb, 16);
      expect(client.fileReadLimitBytes, 16 * 1024 * 1024);

      final sent = <Map<String, dynamic>>[];
      client.selectedWorkspaceId = 'ws1';
      client.debugOnSendRpc = (msg) => sent.add(msg);
      await client.readFile('big.log');
      expect(sent.last['type'], 'read_file');
      expect(sent.last['max_bytes'], 16 * 1024 * 1024);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsSheet(client: client)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('File read limit'), findsOneWidget);
      expect(find.text('16 MB'), findsOneWidget);

      await tester.ensureVisible(
        find.byKey(const ValueKey('settings_increase_read_limit_btn')),
      );
      await tester.tap(
        find.byKey(const ValueKey('settings_increase_read_limit_btn')),
      );
      await tester.pumpAndSettle();
      expect(client.fileReadLimitMb, 32);
      expect(find.text('32 MB'), findsAtLeastNWidgets(1));

      await tester.ensureVisible(find.text('64 MB'));
      await tester.tap(find.text('64 MB'));
      await tester.pumpAndSettle();
      expect(client.fileReadLimitMb, 64);

      await client.readFile('huge.log');
      expect(sent.last['max_bytes'], 64 * 1024 * 1024);

      // Verify persistence across new HippoClient.init().
      final client2 = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client2.init();
      expect(client2.fileReadLimitMb, 64);
    },
  );

  testWidgets(
    'navbar workspace chip truncates long names with ellipsis without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final client = HippoClient(
        store: InMemoryKvStore(),
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.pairedHost = PairingBundle(
        version: 1,
        hostId: 'h1',
        hostName: 'desktop',
        hostEd25519Pk: 'pk',
        directUrls: ['ws://127.0.0.1:8787/ws'],
        relayUrl: null,
        expiresAtUnix: 9999999999,
        pairingSecret: '',
      );
      client.status = ConnectionStatus.connected;
      const longName =
          'extremely-long-workspace-repository-name-for-mobile-navbar-test';
      client.workspaces = [
        WorkspaceInfo(
          id: 'ws1',
          name: longName,
          rootPath: '/tmp/$longName',
          ideConnected: false,
        ),
      ];
      client.selectedWorkspaceId = 'ws1';

      await tester.pumpWidget(
        HippoApp(client: client, enableAutoUpdateCheck: false),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final chipText = tester.widget<Text>(find.text(longName));
      expect(chipText.overflow, TextOverflow.ellipsis);
      expect(chipText.maxLines, 1);
    },
  );

  testWidgets(
    'navbar workspace chip truncates long names with ellipsis without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final client = HippoClient(
        store: InMemoryKvStore(),
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.pairedHost = PairingBundle(
        version: 1,
        hostId: 'h1',
        hostName: 'desktop',
        hostEd25519Pk: 'pk',
        directUrls: ['ws://127.0.0.1:8787/ws'],
        relayUrl: null,
        expiresAtUnix: 9999999999,
        pairingSecret: '',
      );
      client.status = ConnectionStatus.connected;
      const longName =
          'extremely-long-workspace-repository-name-for-mobile-navbar-test';
      client.workspaces = [
        WorkspaceInfo(
          id: 'ws1',
          name: longName,
          rootPath: '/tmp/$longName',
          ideConnected: false,
        ),
      ];
      client.selectedWorkspaceId = 'ws1';

      await tester.pumpWidget(
        HippoApp(client: client, enableAutoUpdateCheck: false),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final chipText = tester.widget<Text>(find.text(longName));
      expect(chipText.overflow, TextOverflow.ellipsis);
      expect(chipText.maxLines, 1);
    },
  );

  test('default safety mode is YOLO (autoSafe)', () async {
    final client = HippoClient(
      store: InMemoryKvStore(),
      alerts: NoopAlerts(),
      biometrics: AllowBiometrics(),
    );
    await client.init();

    expect(client.selectedSafetyMode, ApprovalMode.autoSafe);
    expect(client.selectedSafetyMode.label, 'YOLO');
    expect(ApprovalModeWire.fromWire(null), ApprovalMode.autoSafe);
    expect(ApprovalModeWire.fromWire('unknown'), ApprovalMode.autoSafe);

    await client.handleServerMessageForTest({
      'type': 'conversation_loaded',
      'conversation_id': 'conv_new',
      'adapter': 'agy',
      'turns': const <dynamic>[],
    });
    expect(client.selectedSafetyMode, ApprovalMode.autoSafe);
  });

  testWidgets(
    'auto-resume on quota reset toggles in Settings, shows banner, and runs next queued prompt on restore',
    (tester) async {
      final kv = InMemoryKvStore();
      final sent = <Map<String, dynamic>>[];
      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      expect(client.autoResumeOnQuotaReset, isFalse);

      client.debugOnSendRpc = (msg) => sent.add(msg);
      client.status = ConnectionStatus.connected;
      client.pairedHost = PairingBundle(
        version: 1,
        hostId: 'h1',
        hostName: 'desktop',
        hostEd25519Pk: 'pk',
        directUrls: ['ws://127.0.0.1:8787/ws'],
        relayUrl: null,
        expiresAtUnix: 9999999999,
        pairingSecret: '',
      );
      client.workspaces = [
        WorkspaceInfo(
          id: 'ws1',
          name: 'hippo',
          rootPath: '/tmp/hippo',
          ideConnected: false,
        ),
      ];
      client.selectedWorkspaceId = 'ws1';

      // Toggle in SettingsSheet and verify KV persistence.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsSheet(client: client)),
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const ValueKey('settings_auto_resume_quota_switch')),
      );
      await tester.tap(
        find.byKey(const ValueKey('settings_auto_resume_quota_switch')),
      );
      await tester.pumpAndSettle();
      expect(client.autoResumeOnQuotaReset, isTrue);
      expect(await kv.read('hippo_auto_resume_quota'), 'true');

      // Exhaust adapter quota via snapshot, enqueue a prompt, then restore quota.
      await client.handleServerMessageForTest({
        'type': 'quotas_snapshot',
        'quotas': [
          {
            'provider': 'agy:gemini-5h',
            'display_name': 'Antigravity Gemini • 5h Limit',
            'remaining_percent': 0.0,
            'used_requests_window': 50,
            'estimated_tokens_window': 500000,
            'reset_at': DateTime.now()
                .add(const Duration(hours: 1))
                .toUtc()
                .toIso8601String(),
            'confidence': 'exact',
            'source_note': 'exhausted',
          },
        ],
      });

      client.enqueuePrompt(
        prompt: 'Run queued follow-up',
        mode: ApprovalMode.autoSafe,
        includeIdeContext: true,
        adapterId: 'agy',
      );
      expect(client.promptQueue.length, 1);

      await client.handleServerMessageForTest({
        'type': 'quotas_snapshot',
        'quotas': [
          {
            'provider': 'agy:gemini-5h',
            'display_name': 'Antigravity Gemini • 5h Limit',
            'remaining_percent': 100.0,
            'used_requests_window': 0,
            'estimated_tokens_window': 0,
            'reset_at': DateTime.now()
                .add(const Duration(hours: 5))
                .toUtc()
                .toIso8601String(),
            'confidence': 'exact',
            'source_note': 'restored',
          },
        ],
      });
      await tester.pump();
      expect(client.promptQueue, isEmpty);
      expect(
        sent.any(
          (m) =>
              m['type'] == 'run_prompt' &&
              m['prompt'] == 'Run queued follow-up',
        ),
        isTrue,
      );

      // Verify daemon auto_resume_state renders banner & Cancel button in Prompt tab.
      client.activeJobStatus = 'failed';
      await client.handleServerMessageForTest({
        'type': 'auto_resume_state',
        'enabled': true,
        'pending': [
          {
            'id': 'res_1',
            'workspace_id': 'ws1',
            'conversation_id': 'conv_1',
            'adapter': 'agy',
            'model': null,
            'prompt_preview': 'Continue',
            'resume_at': DateTime.now()
                .add(const Duration(minutes: 20))
                .toUtc()
                .toIso8601String(),
          },
        ],
      });
      client.activeConversationId = 'conv_1';
      await tester.pumpWidget(
        HippoApp(client: client, enableAutoUpdateCheck: false),
      );
      await tester.pump();
      await tester.tap(find.text('Prompt'));
      await tester.pump();

      expect(
        find.byKey(const ValueKey('quota_auto_resume_banner')),
        findsOneWidget,
      );
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('quota_auto_resume_banner')),
          matching: find.text('Cancel'),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('quota_auto_resume_banner')),
        findsNothing,
      );
      expect(
        sent.any(
          (m) => m['type'] == 'cancel_quota_resume' && m['id'] == 'res_1',
        ),
        isTrue,
      );
    },
  );

  test(
    'keeps last opened workspace as default across restarts and new workspaces',
    () async {
      final kv = InMemoryKvStore();
      final client1 = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client1.init();
      await client1.handleServerMessageForTest({
        'type': 'workspaces_list',
        'workspaces': [
          {
            'id': 'ws_default',
            'name': 'Default',
            'root_path': '/tmp/default',
            'ide_connected': false,
          },
          {
            'id': 'ws_last',
            'name': 'LastOpened',
            'root_path': '/tmp/last',
            'ide_connected': false,
          },
        ],
      });
      expect(client1.selectedWorkspaceId, 'ws_default');

      await client1.selectWorkspace('ws_last');
      expect(client1.selectedWorkspaceId, 'ws_last');
      expect(await kv.read('hippo_last_workspace_id'), 'ws_last');

      // Simulate old activity timestamp for ws_last so a newly registered
      // workspace would beat it by first_seen if not explicitly persisted.
      final oldTs = DateTime.now().millisecondsSinceEpoch - 60000;
      await kv.write(
        'hippo_workspace_activity',
        jsonEncode({
          'first_seen': {'ws_default': oldTs, 'ws_last': oldTs},
          'last_used': {'ws_last': oldTs},
        }),
      );

      final client2 = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client2.init();
      await client2.handleServerMessageForTest({
        'type': 'workspaces_list',
        'workspaces': [
          {
            'id': 'ws_new',
            'name': 'BrandNew',
            'root_path': '/tmp/new',
            'ide_connected': false,
          },
          {
            'id': 'ws_default',
            'name': 'Default',
            'root_path': '/tmp/default',
            'ide_connected': false,
          },
          {
            'id': 'ws_last',
            'name': 'LastOpened',
            'root_path': '/tmp/last',
            'ide_connected': false,
          },
        ],
      });
      expect(client2.selectedWorkspaceId, 'ws_last');

      // Additional newly registered workspace push must not steal selection.
      await client2.handleServerMessageForTest({
        'type': 'workspaces_list',
        'workspaces': [
          {
            'id': 'ws_newer',
            'name': 'Newer',
            'root_path': '/tmp/newer',
            'ide_connected': false,
          },
          {
            'id': 'ws_new',
            'name': 'BrandNew',
            'root_path': '/tmp/new',
            'ide_connected': false,
          },
          {
            'id': 'ws_last',
            'name': 'LastOpened',
            'root_path': '/tmp/last',
            'ide_connected': false,
          },
        ],
      });
      expect(client2.selectedWorkspaceId, 'ws_last');

      // If the saved workspace is removed on the host, fall back cleanly.
      await client2.handleServerMessageForTest({
        'type': 'workspaces_list',
        'workspaces': [
          {
            'id': 'ws_default',
            'name': 'Default',
            'root_path': '/tmp/default',
            'ide_connected': false,
          },
        ],
      });
      expect(client2.selectedWorkspaceId, 'ws_default');
      expect(await kv.read('hippo_last_workspace_id'), 'ws_default');

      await client2.unpair();
      expect(await kv.read('hippo_last_workspace_id'), isNull);
    },
  );

  test(
    'shows desktop running status even when conversation has completed turns',
    () async {
      final sent = <Map<String, dynamic>>[];
      final client = HippoClient(
        store: InMemoryKvStore(),
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.debugOnSendRpc = sent.add;
      client.selectedWorkspaceId = 'ws_1';

      await client.handleServerMessageForTest({
        'type': 'conversations_list',
        'workspace_id': 'ws_1',
        'conversations': [
          {
            'id': 'agy-ide:desk_1',
            'workspace_id': 'ws_1',
            'adapter': 'agy',
            'title': 'Desktop run',
            'updated_at': '2026-12-19T12:00:00Z',
            'message_count': 2,
            'active_status': 'running',
          },
        ],
      });
      await client.handleServerMessageForTest({
        'type': 'conversation_loaded',
        'conversation_id': 'agy-ide:desk_1',
        'adapter': 'agy',
        'turns': [
          {
            'job_id': 'j1',
            'adapter': 'agy',
            'prompt': 'Run task',
            'status': 'completed',
            'output': 'Previous turn output',
            'tools': const <String>[],
          },
        ],
      });

      expect(client.conversationRunningStatus('agy-ide:desk_1'), 'running');
      expect(client.isConversationRunning('agy-ide:desk_1'), isTrue);

      sent.clear();
      await client.handleServerMessageForTest({
        'type': 'desktop_task_finished',
        'adapter': 'agy',
        'conversation_id': 'agy-ide:desk_1',
        'title': 'Desktop run',
        'outcome': 'completed',
      });
      expect(
        sent.any(
          (m) =>
              m['type'] == 'list_conversations' && m['workspace_id'] == 'ws_1',
        ),
        isTrue,
      );
    },
  );

  testWidgets('claude-desktop renders Claude logo asset with desktop badge', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: AdapterLogo(adapterId: 'claude-desktop', size: 28),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final image = tester.widget<Image>(find.byType(Image));
    expect((image.image as AssetImage).assetName, 'assets/claude-logo.png');
    expect(find.byIcon(Icons.desktop_windows_rounded), findsOneWidget);
  });

  testWidgets(
    'claude-desktop quota card shows only reqs and tool order sorts adapters & quotas',
    (tester) async {
      final kv = InMemoryKvStore();
      final client = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client.init();
      client.pairedHost = PairingBundle(
        version: 1,
        hostId: 'h1',
        hostName: 'desktop',
        hostEd25519Pk: 'pk',
        directUrls: ['ws://127.0.0.1:8787/ws'],
        relayUrl: null,
        expiresAtUnix: 9999999999,
        pairingSecret: '',
      );
      client.status = ConnectionStatus.connected;
      client.adapters = [
        AdapterInfo(
          id: 'agy',
          displayName: 'Antigravity CLI',
          available: true,
          models: const [],
        ),
        AdapterInfo(
          id: 'opencode',
          displayName: 'OpenCode',
          available: true,
          models: const [],
        ),
        AdapterInfo(
          id: 'claude-desktop',
          displayName: 'Claude Desktop',
          available: true,
          models: const [],
        ),
      ];
      client.quotas = [
        QuotaStatus(
          provider: 'agy',
          displayName: 'Antigravity CLI',
          remainingPercent: 80,
          usedRequestsWindow: 2,
          estimatedTokensWindow: 1000,
          resetAt: null,
          confidence: 'exact',
          sourceNote: '',
        ),
        QuotaStatus(
          provider: 'claude-desktop',
          displayName: 'Claude Desktop',
          remainingPercent: null,
          usedRequestsWindow: 3,
          estimatedTokensWindow: 900,
          resetAt: null,
          confidence: 'local_usage',
          sourceNote: '',
        ),
      ];

      await client.setToolOrder([
        'claude-desktop',
        'opencode',
        'agy',
        'claude',
        'codex',
      ]);
      expect(client.orderedAdapters.map((a) => a.id).toList(), [
        'claude-desktop',
        'opencode',
        'agy',
      ]);

      // Persists across restart.
      final client2 = HippoClient(
        store: kv,
        alerts: NoopAlerts(),
        biometrics: AllowBiometrics(),
      );
      await client2.init();
      expect(client2.toolOrder.first, 'claude-desktop');

      await tester.pumpWidget(
        HippoApp(client: client, enableAutoUpdateCheck: false),
      );
      await tester.pump();
      await tester.tap(find.text('Quotas'));
      await tester.pumpAndSettle();

      expect(find.text('Claude Desktop'), findsOneWidget);
      expect(find.text('3 reqs'), findsOneWidget);
      expect(find.textContaining('900'), findsNothing);
      final cdY = tester.getTopLeft(find.text('Claude Desktop')).dy;
      final agyY = tester.getTopLeft(find.text('Antigravity CLI')).dy;
      expect(cdY, lessThan(agyY));

      // Reorder directly inside Quotas tab (drag/reorder callback) and verify persistence.
      final list = tester.widget<ReorderableListView>(
        find.byKey(const ValueKey('quota_reorderable_list')),
      );
      list.onReorder(0, 2);
      await tester.pumpAndSettle();
      expect(client.toolOrder.first, 'agy');
      expect(client.orderedAdapters.map((a) => a.id).toList(), [
        'agy',
        'claude-desktop',
        'opencode',
      ]);

      // Settings sheet should no longer show TOOLS ORDER.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsSheet(client: client)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('TOOLS ORDER'), findsNothing);
      expect(
        find.byKey(const ValueKey('settings_tool_order_card')),
        findsNothing,
      );
    },
  );
}
