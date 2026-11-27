import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hippo_app/main.dart';
import 'package:hippo_app/protocol/hippo_crypto.dart';
import 'package:hippo_app/protocol/hippo_messages.dart';
import 'package:hippo_app/services/device_services.dart';
import 'package:hippo_app/services/hippo_client.dart';
import 'package:hippo_app/theme/hippo_theme.dart';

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
      expect(alerts.lastFiveHourTitle, '5h Limits: Gemini 82% • Claude/GPT 100%');
      expect(alerts.lastFiveHourBody, isNot(contains('Weekly')));

      // User can pick which 2 tools show in the 5h notification.
      await client.toggleNotificationQuotaProvider('codex');
      await client.toggleNotificationQuotaProvider('agy:gemini-5h');
      expect(alerts.lastFiveHourItems.length, 2);
      expect(alerts.lastFiveHourItems[0].label, 'OpenAI Codex');
      expect(alerts.lastFiveHourItems[1].label, 'Gemini');
      expect(alerts.lastFiveHourTitle, '5h Limits: OpenAI Codex 60% • Gemini 82%');

      await client.setPersistentFiveHourNotification(false);
      expect(alerts.clearedFiveHour, isTrue);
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
        rootPath: '/home/adhwaithas/Projects (c)/OpenSource/hippo',
        ideConnected: false,
      ),
    ];
    client.selectedWorkspaceId = 'ws1';

    final resolved = client.resolveFileTarget(
      'file:///home/adhwaithas/Projects%20(c)/OpenSource/hippo/crates/hippo-daemon/src/main.rs#L10-L20',
    );
    expect(resolved, isNotNull);
    expect(resolved!.workspaceId, 'ws1');
    expect(resolved.relPath, 'crates/hippo-daemon/src/main.rs');
    expect(resolved.isDir, isFalse);

    final relResolved = client.resolveFileTarget('./mobile/pubspec.yaml');
    expect(relResolved?.relPath, 'mobile/pubspec.yaml');
  });

  testWidgets('renders markdown file link cleanly and switches to Code tab on tap', (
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
    client.workspaces = [
      WorkspaceInfo(
        id: 'ws1',
        name: 'hippo',
        rootPath: '/home/adhwaithas/Projects (c)/OpenSource/hippo',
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
      'Hi! How can I help you with hippo or [main.rs](file:///home/adhwaithas/Projects%20(c)/OpenSource/hippo/crates/hippo-daemon/src/main.rs) today?',
    );
    client.promptHistory.add(turn1);

    await tester.pumpWidget(HippoApp(client: client));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Prompt'));
    await tester.pumpAndSettle();

    expect(find.text('Back'), findsOneWidget);
    expect(find.text('Default model'), findsOneWidget);
    expect(find.text('Auto-Safe'), findsOneWidget);
    expect(find.text('Chats'), findsNothing);
    expect(find.text('New'), findsNothing);

    expect(find.textContaining('file:///'), findsNothing);
    expect(find.text('main.rs'), findsOneWidget);

    await tester.tap(find.text('main.rs'));
    await tester.pumpAndSettle();

    final nav = tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect(nav.selectedIndex, 2);
  });

  testWidgets('hold or right swipe on previous chat opens edit and delete options', (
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
  });
}
