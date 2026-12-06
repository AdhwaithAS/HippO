import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hippo_app/protocol/hippo_messages.dart';
import 'package:hippo_app/services/device_services.dart';
import 'package:hippo_app/services/hippo_client.dart';
import 'package:hippo_app/theme/hippo_theme.dart';
import 'package:hippo_app/ui/widgets/code_viewer.dart';
import 'package:hippo_app/ui/widgets/media_viewer.dart';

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

class _FakeFileSaver implements FileSaver {
  final List<({String filename, String mimeType, Uint8List bytes})> saved = [];

  @override
  Future<String> saveToDownloads({
    required String filename,
    required String mimeType,
    required Uint8List bytes,
  }) async {
    saved.add((filename: filename, mimeType: mimeType, bytes: bytes));
    return 'Downloads/HippO/$filename';
  }
}

Future<HippoClient> _makeConnectedClient({FileSaver? fileSaver}) async {
  final client = HippoClient(
    store: _MemKv(),
    alerts: _NoopAlerts(),
    biometrics: _AllowBio(),
    fileSaver: fileSaver,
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
  return client;
}

// 1x1 transparent PNG
final _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

void main() {
  test('detectFileViewKind and guessMimeTypeForPath classify media files', () {
    expect(detectFileViewKind('assets/logo.PNG'), FileViewKind.image);
    expect(detectFileViewKind('photos/shot.webp'), FileViewKind.image);
    expect(detectFileViewKind('videos/launch.mp4'), FileViewKind.video);
    expect(detectFileViewKind('videos/demo.webm'), FileViewKind.video);
    expect(detectFileViewKind('src/main.rs'), FileViewKind.code);

    expect(guessMimeTypeForPath('assets/logo.png'), 'image/png');
    expect(guessMimeTypeForPath('videos/launch.mp4'), 'video/mp4');
    expect(guessMimeTypeForPath('archive.zip'), 'application/zip');
  });

  test(
    'HippoClient reassembles chunked file_bytes and downloads files',
    () async {
      final saver = _FakeFileSaver();
      final client = await _makeConnectedClient(fileSaver: saver);
      addTearDown(client.dispose);

      final fullBytes = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
      client.debugOnSendRpc = (rpc) {
        if (rpc['type'] == 'read_file_bytes') {
          final offset = rpc['offset'] as int;
          if (offset == 0) {
            client.handleServerMessageForTest({
              'type': 'file_bytes',
              'workspace_id': 'ws1',
              'path': 'media/clip.mp4',
              'offset': 0,
              'total_bytes': fullBytes.length,
              'data_b64': base64Encode(fullBytes.sublist(0, 4)),
              'mime_type': 'video/mp4',
              'sha256': 'sha-part1',
              'eof': false,
            });
          } else {
            client.handleServerMessageForTest({
              'type': 'file_bytes',
              'workspace_id': 'ws1',
              'path': 'media/clip.mp4',
              'offset': 4,
              'total_bytes': fullBytes.length,
              'data_b64': base64Encode(fullBytes.sublist(4)),
              'mime_type': 'video/mp4',
              'sha256': 'sha-part2',
              'eof': true,
            });
          }
        }
      };

      await client.readFile('media/clip.mp4');
      expect(client.openFile, isNotNull);
      expect(client.openFile!.viewKind, FileViewKind.video);
      expect(client.openFile!.binaryBytes, fullBytes);
      expect(client.openFile!.mimeType, 'video/mp4');

      final savedPath = await client.downloadFile('media/clip.mp4');
      expect(savedPath, 'Downloads/HippO/clip.mp4');
      expect(saver.saved.length, 1);
      expect(saver.saved.first.filename, 'clip.mp4');
      expect(saver.saved.first.mimeType, 'video/mp4');
      expect(saver.saved.first.bytes, fullBytes);
    },
  );

  testWidgets('File tree menu exposes image/video view and download options', (
    tester,
  ) async {
    final saver = _FakeFileSaver();
    final client = await _makeConnectedClient(fileSaver: saver);
    addTearDown(client.dispose);

    client.currentEntries = [
      TreeEntry(
        name: 'preview.png',
        path: 'assets/preview.png',
        isDir: false,
        sizeBytes: _tinyPng.length,
      ),
      TreeEntry(
        name: 'demo.mp4',
        path: 'videos/demo.mp4',
        isDir: false,
        sizeBytes: 4096,
      ),
      TreeEntry(
        name: 'main.dart',
        path: 'lib/main.dart',
        isDir: false,
        sizeBytes: 120,
      ),
    ];

    final rpcs = <Map<String, dynamic>>[];
    client.debugOnSendRpc = (rpc) {
      rpcs.add(rpc);
      if (rpc['type'] == 'read_file_bytes') {
        final path = rpc['path'] as String;
        client.handleServerMessageForTest({
          'type': 'file_bytes',
          'workspace_id': 'ws1',
          'path': path,
          'offset': 0,
          'total_bytes': _tinyPng.length,
          'data_b64': base64Encode(_tinyPng),
          'mime_type': 'image/png',
          'sha256': 'png-sha',
          'eof': true,
        });
      }
    };

    await tester.pumpWidget(
      MaterialApp(
        theme: HippoTheme.build(
          brightness: Brightness.dark,
          accent: HippoAccentTheme.slateTeal,
        ),
        home: Scaffold(
          body: CodeTabWorkspace(
            client: client,
            showDiff: false,
            onShowDiffChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Open the menu on the first file entry (preview.png).
    final menuButtons = find.byTooltip('File actions');
    expect(menuButtons, findsNWidgets(3));
    await tester.tap(menuButtons.first);
    await tester.pumpAndSettle();

    expect(find.text('View as image'), findsOneWidget);
    expect(find.text('View as video'), findsOneWidget);
    expect(find.text('View as code'), findsOneWidget);
    expect(find.text('Download file'), findsOneWidget);

    // Trigger "Download file" from the tree menu.
    await tester.tap(find.text('Download file'));
    await tester.pumpAndSettle();

    expect(saver.saved.length, 1);
    expect(saver.saved.first.filename, 'preview.png');
    expect(find.textContaining('Saved preview.png'), findsOneWidget);
  });

  testWidgets('ImageFileViewer and VideoFileViewer render and expose menus', (
    tester,
  ) async {
    final saver = _FakeFileSaver();
    final client = await _makeConnectedClient(fileSaver: saver);
    addTearDown(client.dispose);

    client.openFile = FileSnapshot(
      workspaceId: 'ws1',
      path: 'assets/preview.png',
      content: '',
      sha256: 'png-sha',
      dirtyInIde: false,
      truncated: false,
      viewKind: FileViewKind.image,
      binaryBytes: _tinyPng,
      mimeType: 'image/png',
      totalBytes: _tinyPng.length,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: HippoTheme.build(
          brightness: Brightness.dark,
          accent: HippoAccentTheme.slateTeal,
        ),
        home: Scaffold(
          body: CodeTabWorkspace(
            client: client,
            showDiff: false,
            onShowDiffChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(ImageFileViewer), findsOneWidget);
    expect(find.text('preview.png'), findsOneWidget);
    expect(find.text('Download'), findsOneWidget);

    // Open ImageFileViewer menu and tap Download file.
    await tester.tap(find.byTooltip('File actions'));
    await tester.pumpAndSettle();
    expect(find.text('Download file'), findsOneWidget);
    expect(find.text('View as code'), findsOneWidget);
    await tester.tap(find.text('Download file'));
    await tester.pumpAndSettle();
    expect(saver.saved.length, 1);

    // Switch to VideoFileViewer.
    client.openFile = FileSnapshot(
      workspaceId: 'ws1',
      path: 'videos/demo.mp4',
      content: '',
      sha256: 'vid-sha',
      dirtyInIde: false,
      truncated: false,
      viewKind: FileViewKind.video,
      binaryBytes: Uint8List.fromList([0, 1, 2, 3]),
      mimeType: 'video/mp4',
      totalBytes: 4,
    );
    client.codeNotifier.emit();
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump();

    expect(find.byType(VideoFileViewer), findsOneWidget);
    expect(find.text('demo.mp4'), findsOneWidget);
    await tester.tap(find.byTooltip('File actions'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Download file'), findsOneWidget);
  });
}
