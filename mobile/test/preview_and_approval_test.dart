import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hippo_app/protocol/hippo_messages.dart';
import 'package:hippo_app/services/device_services.dart';
import 'package:hippo_app/services/hippo_client.dart';
import 'package:hippo_app/services/local_preview_server.dart';
import 'package:hippo_app/ui/widgets/approval_overlay.dart';
import 'package:hippo_app/ui/widgets/browser_tab.dart';

class _MemKv implements KeyValueStore {
  final Map<String, String> _data = {};
  @override
  Future<String?> read(String key) async => _data[key];
  @override
  Future<void> write(String key, String value) async => _data[key] = value;
  @override
  Future<void> delete(String key) async => _data.remove(key);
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

class _AllowBiometrics implements BiometricGuard {
  @override
  Future<bool> confirmApproval(String title) async => true;
}

class _NoopWorker implements BackgroundWorkerController {
  @override
  Future<void> start({String? statusText}) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> updateStatus(String statusText) async {}
}

HippoClient _makeClient(List<Map<String, dynamic>> sent) {
  final client = HippoClient(
    store: _MemKv(),
    alerts: _NoopAlerts(),
    biometrics: _AllowBiometrics(),
    worker: _NoopWorker(),
  );
  client.debugOnSendRpc = sent.add;
  return client;
}

class _PassthroughHttpOverrides extends HttpOverrides {}

void main() {
  group('ApprovalOverlay stacked popups', () {
    testWidgets(
      'auto-pops on approval, stacks multiple, minimizes, and approves',
      (tester) async {
        final sent = <Map<String, dynamic>>[];
        final client = _makeClient(sent);
        addTearDown(client.dispose);
        final overlayKey = GlobalKey<ApprovalOverlayState>();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Stack(
                children: [
                  const Center(child: Text('Underlying Screen')),
                  ApprovalOverlay(key: overlayKey, client: client),
                ],
              ),
            ),
          ),
        );

        expect(find.text('Approval Required'), findsNothing);

        await client.handleServerMessageForTest({
          'type': 'job_event_envelope',
          'job_id': 'job-1',
          'seq': 1,
          'event': {
            'kind': 'approval_required',
            'approval_id': 'appr-1',
            'title': 'Edit src/app.tsx',
            'command_or_diff': '+ const a = 1;',
          },
        });
        await tester.pump();
        expect(find.text('Approval Required'), findsOneWidget);
        expect(find.text('Edit src/app.tsx'), findsOneWidget);

        await client.handleServerMessageForTest({
          'type': 'job_event_envelope',
          'job_id': 'job-1',
          'seq': 2,
          'event': {
            'kind': 'approval_required',
            'approval_id': 'appr-2',
            'title': 'Run npm test',
            'command_or_diff': 'npm test',
          },
        });
        await tester.pump();
        expect(find.text('Approval 1 of 2'), findsOneWidget);
        expect(find.text('+1 queued behind'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('approval_minimize_btn')));
        await tester.pump();
        expect(find.text('2 approvals pending'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('approval_collapsed_pill')));
        await tester.pump();
        expect(find.text('Approval 1 of 2'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('approval_approve_btn')));
        await tester.pumpAndSettle();
        expect(find.text('Approval Required'), findsOneWidget);
        expect(find.text('Run npm test'), findsOneWidget);
        expect(
          sent.any(
            (m) =>
                m['type'] == 'approval_decision' &&
                m['approval_id'] == 'appr-1' &&
                m['approved'] == true,
          ),
          isTrue,
        );
      },
    );
  });

  group('LocalPreviewServer E2EE loopback bridge', () {
    test(
      'proxies loopback requests, blocks cross-origin and ws upgrades',
      () async {
        final server = LocalPreviewServer(
          forwarder:
              ({
                required port,
                required method,
                required pathAndQuery,
                required headers,
                required bodyB64,
              }) async {
                return ProxyHttpResponse(
                  requestId: 'req-1',
                  status: 200,
                  headers: const [
                    HttpHeaderEntry(name: 'content-type', value: 'text/html'),
                  ],
                  bodyB64: base64Encode(
                    utf8.encode('<h1>$port:$pathAndQuery</h1>'),
                  ),
                  truncated: false,
                );
              },
        );
        server.targetPort = 5173;
        final bridgePort = await server.start();
        addTearDown(server.stop);

        await HttpOverrides.runWithHttpOverrides(() async {
          final httpClient = HttpClient();
          addTearDown(httpClient.close);

          final okReq = await httpClient.getUrl(
            Uri.parse('http://127.0.0.1:$bridgePort/pricing?tab=pro'),
          );
          final okResp = await okReq.close();
          expect(okResp.statusCode, 200);
          final body = await utf8.decodeStream(okResp);
          expect(body, '<h1>5173:/pricing?tab=pro</h1>');

          final corsReq = await httpClient.getUrl(
            Uri.parse('http://127.0.0.1:$bridgePort/'),
          );
          corsReq.headers.set('origin', 'https://evil.example.com');
          final corsResp = await corsReq.close();
          expect(corsResp.statusCode, 403);
          await corsResp.drain<void>();

          final wsReq = await httpClient.getUrl(
            Uri.parse('http://127.0.0.1:$bridgePort/'),
          );
          wsReq.headers.set('upgrade', 'websocket');
          final wsResp = await wsReq.close();
          expect(wsResp.statusCode, 426);
          await wsResp.drain<void>();
        }, _PassthroughHttpOverrides());
      },
    );
  });

  group('HippoClient.sendCorrectionPrompt', () {
    test(
      'includes inspected element metadata and screenshot attachment',
      () async {
        final sent = <Map<String, dynamic>>[];
        final client = _makeClient(sent);
        addTearDown(client.dispose);
        client.selectedWorkspaceId = 'ws-1';
        client.selectedAdapterId = 'agy';

        await client.sendCorrectionPrompt(
          prompt: 'Increase button padding',
          routeLabel: 'http://localhost:5173/pricing',
          selectedElement: const {
            'tag': 'button',
            'selector': '#cta-btn',
            'text': 'Get Started',
            'width': 120,
            'height': 36,
          },
          consoleLogs: const ['[ERROR] TypeError: undefined is not a function'],
          screenshotPng: Uint8List.fromList([137, 80, 78, 71]),
        );

        final runMsg = sent.lastWhere((m) => m['type'] == 'run_prompt');
        final prompt = runMsg['prompt'] as String;
        expect(prompt, contains('http://localhost:5173/pricing'));
        expect(prompt, contains('#cta-btn'));
        expect(prompt, contains('TypeError: undefined is not a function'));
        expect(prompt, contains('Increase button padding'));
        final images = runMsg['images'] as List;
        expect(images.length, 1);
        expect((images.first as Map)['filename'], 'browser-preview.png');
      },
    );
  });

  group('BrowserTab UX & Console Viewer', () {
    testWidgets(
      'shows omnibar, inspect hint, viewport toggle, and console sheet',
      (tester) async {
        final sent = <Map<String, dynamic>>[];
        final client = _makeClient(sent);
        addTearDown(client.dispose);
        client.selectedPreviewPort = 5173;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: BrowserTab(client: client)),
          ),
        );

        expect(find.text(':5173'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('browser_inspect_chip')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('browser_console_btn')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('browser_desktop_chip')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('browser_inspect_chip')));
        await tester.pump();
        expect(find.text('Tap any element on page to inspect'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('browser_desktop_chip')));
        await tester.pump();
        expect(find.text('Desktop'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('browser_console_btn')));
        await tester.pumpAndSettle();
        expect(find.text('Browser Console'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('console_eval_input')),
          findsOneWidget,
        );
      },
    );

    testWidgets('port picker sheet selects port and closes cleanly', (
      tester,
    ) async {
      final sent = <Map<String, dynamic>>[];
      final client = _makeClient(sent);
      addTearDown(client.dispose);
      client.selectedPreviewPort = 5173;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: BrowserTab(client: client)),
        ),
      );

      await tester.tap(find.byKey(const ValueKey('browser_port_chip')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Workstation Preview Port'), findsOneWidget);

      await tester.tap(find.text(':3000'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(client.selectedPreviewPort, 3000);
      expect(find.text(':3000'), findsOneWidget);
    });

    testWidgets('send prompts user to choose new chat or previous session', (
      tester,
    ) async {
      final sent = <Map<String, dynamic>>[];
      final client = _makeClient(sent);
      addTearDown(client.dispose);
      client.selectedWorkspaceId = 'ws-1';
      client.selectedAdapterId = 'agy';
      client.selectedPreviewPort = 5173;
      client.conversations = [
        ConversationSummary(
          id: 'conv-1',
          workspaceId: 'ws-1',
          adapter: 'claude',
          title: 'Landing page tweaks',
          updatedAt: 1700000000,
          messageCount: 4,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: BrowserTab(client: client)),
        ),
      );

      expect(
        find.byKey(const ValueKey('browser_screenshot_btn')),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const ValueKey('browser_fix_input')),
        'Fix header spacing',
      );
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('browser_fix_send')));
      await tester.pumpAndSettle();

      expect(find.text('Send to Chat'), findsOneWidget);
      expect(find.text('Create New Chat'), findsOneWidget);
      expect(find.text('Landing page tweaks'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('browser_send_session_conv-1')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final loadMsg = sent.lastWhere((m) => m['type'] == 'load_conversation');
      expect(loadMsg['conversation_id'], 'conv-1');

      final runMsg = sent.lastWhere((m) => m['type'] == 'run_prompt');
      expect(runMsg['conversation_id'], 'conv-1');
      expect(runMsg['prompt'], contains('Fix header spacing'));
    });

    testWidgets(
      'send to new chat resets session before dispatching correction',
      (tester) async {
        final sent = <Map<String, dynamic>>[];
        final client = _makeClient(sent);
        addTearDown(client.dispose);
        client.selectedWorkspaceId = 'ws-1';
        client.selectedAdapterId = 'agy';
        client.selectedPreviewPort = 5173;
        client.activeConversationId = 'conv-1';

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: BrowserTab(client: client)),
          ),
        );

        await tester.enterText(
          find.byKey(const ValueKey('browser_fix_input')),
          'Start fresh here',
        );
        await tester.pump();

        await tester.tap(find.byKey(const ValueKey('browser_fix_send')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('browser_send_new_chat')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(sent.any((m) => m['type'] == 'reset_session'), isTrue);
        final runMsg = sent.lastWhere((m) => m['type'] == 'run_prompt');
        expect(runMsg['conversation_id'], isNull);
        expect(runMsg['prompt'], contains('Start fresh here'));
      },
    );

    testWidgets('correction dock can be collapsed and reopened', (
      tester,
    ) async {
      final sent = <Map<String, dynamic>>[];
      final client = _makeClient(sent);
      addTearDown(client.dispose);
      client.selectedPreviewPort = 5173;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: BrowserTab(client: client)),
        ),
      );

      expect(find.byKey(const ValueKey('browser_fix_input')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('browser_dock_close_btn')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('browser_dock_close_btn')));
      await tester.pump();

      expect(find.byKey(const ValueKey('browser_fix_input')), findsNothing);
      expect(
        find.byKey(const ValueKey('browser_dock_open_btn')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('browser_dock_open_btn')));
      await tester.pump();

      expect(find.byKey(const ValueKey('browser_fix_input')), findsOneWidget);

      expect(find.byKey(const ValueKey('browser_console_btn')), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('browser_toolbar_toggle_btn')),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('browser_console_btn')), findsNothing);
      expect(find.byKey(const ValueKey('browser_desktop_chip')), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey('browser_toolbar_toggle_btn')),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('browser_console_btn')), findsOneWidget);
    });
  });
}
