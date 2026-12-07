import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hippo_app/protocol/hippo_messages.dart';
import 'package:hippo_app/services/device_services.dart';
import 'package:hippo_app/services/hippo_client.dart';
import 'package:hippo_app/theme/hippo_theme.dart';
import 'package:hippo_app/ui/home_shell.dart';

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

Future<HippoClient> _makeConnectedClient(
  List<Map<String, dynamic>> sentRpcs,
) async {
  final client = HippoClient(
    store: _MemKv(),
    alerts: _NoopAlerts(),
    biometrics: _AllowBio(),
  );
  await client.init();
  client.debugOnSendRpc = sentRpcs.add;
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
      id: 'claude',
      displayName: 'Claude Code',
      available: true,
      models: const [],
    ),
  ];
  client.selectedAdapterId = 'claude';
  client.conversations = [
    ConversationSummary(
      id: 'conv-1',
      workspaceId: 'ws1',
      adapter: 'claude',
      title: 'Fix back navigation',
      updatedAt: 1700000000,
      messageCount: 1,
    ),
  ];
  return client;
}

Future<void> _loadSampleConversation(HippoClient client) async {
  await client.handleServerMessageForTest({
    'type': 'conversation_loaded',
    'conversation_id': 'conv-1',
    'adapter': 'claude',
    'turns': [
      {
        'job_id': 'job-1',
        'adapter': 'claude',
        'prompt': 'Explain the routing',
        'status': 'completed',
        'output': 'Here is how routing works.',
        'tools': <String>[],
      },
    ],
  });
}

Widget _buildApp(HippoClient client) {
  return MaterialApp(
    theme: HippoTheme.build(
      brightness: Brightness.light,
      accent: HippoAccentTheme.monochrome,
    ),
    home: HomeShell(client: client),
  );
}

void main() {
  testWidgets(
    'system back inside individual chat returns to Start a new chat before allowing app pop',
    (tester) async {
      final sentRpcs = <Map<String, dynamic>>[];
      final client = await _makeConnectedClient(sentRpcs);

      await tester.pumpWidget(_buildApp(client));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();
      expect(find.text('Start a new chat'), findsOneWidget);

      await tester.tap(find.text('Fix back navigation'));
      await _loadSampleConversation(client);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('chat_message_list')), findsOneWidget);
      expect(find.text('Start a new chat'), findsNothing);

      // System back (bottom back arrow or edge swipe) returns to landing page.
      final handled = await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(handled, isTrue);
      expect(find.text('Start a new chat'), findsOneWidget);
      expect(find.byKey(const ValueKey('chat_message_list')), findsNothing);
      expect(client.promptHistory, isEmpty);
      expect(client.activeConversationId, isNull);
      expect(sentRpcs.any((m) => m['type'] == 'reset_session'), isTrue);

      // A second back press from Start a new chat bubbles out normally.
      sentRpcs.clear();
      final secondHandled = await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(secondHandled, isFalse);
      expect(sentRpcs.any((m) => m['type'] == 'reset_session'), isFalse);
    },
  );

  testWidgets(
    'system back closes open sheet first, then exits individual chat on next back',
    (tester) async {
      final sentRpcs = <Map<String, dynamic>>[];
      final client = await _makeConnectedClient(sentRpcs);

      await tester.pumpWidget(_buildApp(client));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();

      await _loadSampleConversation(client);
      await tester.pumpAndSettle();

      // Open the Safety Mode sheet inside the individual chat.
      await tester.tap(find.text(client.selectedSafetyMode.label));
      await tester.pumpAndSettle();
      expect(find.text('Safety Mode'), findsOneWidget);

      // First back dismisses the modal sheet, keeping the chat open.
      final firstHandled = await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(firstHandled, isTrue);
      expect(find.text('Safety Mode'), findsNothing);
      expect(find.byKey(const ValueKey('chat_message_list')), findsOneWidget);
      expect(sentRpcs.any((m) => m['type'] == 'reset_session'), isFalse);

      // Second back leaves the individual chat for Start a new chat.
      final secondHandled = await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(secondHandled, isTrue);
      expect(find.text('Start a new chat'), findsOneWidget);
      expect(sentRpcs.any((m) => m['type'] == 'reset_session'), isTrue);
    },
  );

  testWidgets(
    'system back on other tabs does not reset an active background chat',
    (tester) async {
      final sentRpcs = <Map<String, dynamic>>[];
      final client = await _makeConnectedClient(sentRpcs);

      await tester.pumpWidget(_buildApp(client));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();
      await _loadSampleConversation(client);
      await tester.pumpAndSettle();

      // Switch to Quotas tab while the chat remains loaded in Prompt tab.
      await tester.tap(find.text('Quotas'));
      await tester.pumpAndSettle();

      final quotasBackHandled = await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(quotasBackHandled, isFalse);
      expect(client.promptHistory, isNotEmpty);
      expect(sentRpcs.any((m) => m['type'] == 'reset_session'), isFalse);

      // Returning to Prompt tab and pressing back navigates to Start a new chat.
      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();

      final chatBackHandled = await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(chatBackHandled, isTrue);
      expect(find.text('Start a new chat'), findsOneWidget);
      expect(client.promptHistory, isEmpty);
    },
  );

  testWidgets(
    'prompt queue can be minimized while keeping the top item visible',
    (tester) async {
      final sentRpcs = <Map<String, dynamic>>[];
      final client = await _makeConnectedClient(sentRpcs);

      client.promptQueue.addAll([
        QueuedPrompt(
          id: 'q1',
          prompt: 'First queued task',
          adapterId: 'claude',
          model: null,
          mode: ApprovalMode.askBeforeWrite,
          includeIdeContext: true,
        ),
        QueuedPrompt(
          id: 'q2',
          prompt: 'Second queued task',
          adapterId: 'claude',
          model: null,
          mode: ApprovalMode.askBeforeWrite,
          includeIdeContext: true,
        ),
      ]);

      await tester.pumpWidget(_buildApp(client));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('prompt_queue_panel')), findsOneWidget);
      expect(find.text('1. First queued task'), findsOneWidget);
      expect(find.text('2. Second queued task'), findsOneWidget);

      // Minimize the queue: top item stays visible, second item is hidden.
      await tester.tap(find.byKey(const ValueKey('queue_minimize_toggle')));
      await tester.pumpAndSettle();

      expect(find.text('1. First queued task'), findsOneWidget);
      expect(find.text('+1 more'), findsOneWidget);
      expect(find.text('2. Second queued task'), findsNothing);

      // Tapping the minimized top preview expands the full queue again.
      await tester.tap(find.byKey(const ValueKey('queue_minimized_top_q1')));
      await tester.pumpAndSettle();

      expect(find.text('1. First queued task'), findsOneWidget);
      expect(find.text('2. Second queued task'), findsOneWidget);
    },
  );
}
