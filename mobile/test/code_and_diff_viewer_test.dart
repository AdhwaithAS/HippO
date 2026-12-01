import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hippo_app/protocol/hippo_messages.dart';
import 'package:hippo_app/services/device_services.dart';
import 'package:hippo_app/services/hippo_client.dart';
import 'package:hippo_app/theme/hippo_theme.dart';
import 'package:hippo_app/ui/widgets/code_viewer.dart';
import 'package:hippo_app/ui/widgets/diff_parser.dart';
import 'package:hippo_app/ui/widgets/syntax_highlighter.dart';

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

Future<HippoClient> _makeConnectedClient() async {
  final client = HippoClient(
    store: _MemKv(),
    alerts: _NoopAlerts(),
    biometrics: _AllowBio(),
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

void main() {
  test(
    'parses unified diff with renames, binary files, and intraline edits',
    () {
      const rawDiff = '''
diff --git a/src/old.rs b/src/new.rs
similarity index 80%
rename from src/old.rs
rename to src/new.rs
--- a/src/old.rs
+++ b/src/new.rs
@@ -1,3 +1,4 @@ fn demo()
 fn demo() {
-    let count = 1;
+    let count = 42;
+    println!("done");
 }
diff --git a/assets/icon.png b/assets/icon.png
Binary files a/assets/icon.png and b/assets/icon.png differ
''';

      final parsed = parseUnifiedDiff(rawDiff);
      expect(parsed.length, 2);

      final renamed = parsed[0];
      expect(renamed.status, 'R');
      expect(renamed.oldPath, 'src/old.rs');
      expect(renamed.newPath, 'src/new.rs');
      expect(renamed.additions, 2);
      expect(renamed.deletions, 1);
      expect(renamed.hunks.length, 1);

      final lines = renamed.hunks.first.lines;
      expect(lines[1].kind, DiffLineKind.removed);
      expect(lines[1].oldLine, 2);
      expect(lines[1].emphasisRanges, isNotEmpty);
      expect(lines[2].kind, DiffLineKind.added);
      expect(lines[2].newLine, 2);
      expect(lines[2].emphasisRanges, isNotEmpty);

      expect(parsed[1].isBinary, isTrue);
    },
  );

  test('builds expandable hunk context and full-file diff rows', () {
    const rawDiff = '''
diff --git a/main.dart b/main.dart
--- a/main.dart
+++ b/main.dart
@@ -4,3 +4,4 @@ void main()
   print('c');
-  print('old');
+  print('new');
+  print('extra');
   print('d');
''';
    const fullText =
        "void main() {\n  print('a');\n  print('b');\n  print('c');\n  print('new');\n  print('extra');\n  print('d');\n  print('e');\n}\n";

    final parsed = parseUnifiedDiff(rawDiff).single;
    final fullLines = splitFileLinesPreservingContent(fullText);

    final collapsedRows = buildExpandableHunkRows(
      fileDiff: parsed,
      fullNewLines: fullLines,
      expandedCounts: const {},
    );
    final topDivider = collapsedRows.first as DiffHunkDividerRow;
    expect(topDivider.canExpand, isTrue);
    expect(topDivider.hiddenCount, 3);

    final expandedRows = buildExpandableHunkRows(
      fileDiff: parsed,
      fullNewLines: fullLines,
      expandedCounts: const {0: 3, 1: 2},
    );
    expect(
      expandedRows.whereType<DiffCodeDisplayRow>().any(
        (r) => r.line.text.contains("print('a')"),
      ),
      isTrue,
    );
    expect(
      expandedRows.whereType<DiffCodeDisplayRow>().any(
        (r) => r.line.text.contains('}'),
      ),
      isTrue,
    );

    final fullDiff = buildFullFileWithDiff(
      fullContent: fullText,
      fileDiff: parsed,
      status: 'M',
    );
    expect(fullDiff.any((l) => l.kind == DiffLineKind.removed), isTrue);
    expect(fullDiff.any((l) => l.kind == DiffLineKind.added), isTrue);
    expect(fullDiff.first.text, 'void main() {');
    expect(fullDiff.last.text, '}');
  });

  test('syntax highlighter preserves block comments and overlays', () {
    final doc = CodeDocumentHighlighter.forLines('demo.rs', const [
      '/* multi-line',
      '   comment */',
      'fn main() {}',
    ]);
    final palette = SyntaxPalette.forBrightness(Brightness.dark);
    const base = TextStyle(fontFamily: 'monospace', fontSize: 12);

    final line2 = doc.highlightLine(1, base, palette);
    expect(line2.first.style?.color, palette.comment);

    final line3 = doc.highlightLine(
      2,
      base,
      palette,
      overlays: const [
        HighlightOverlay(start: 3, end: 7, background: Color(0xFFFEF08A)),
      ],
    );
    expect(line3.map((s) => s.text ?? '').join(), 'fn main() {}');
    expect(
      line3.any((s) => s.text == 'main' && s.style?.backgroundColor != null),
      isTrue,
    );
  });

  test(
    'HippoClient parses line anchors and caches git history & file diffs',
    () async {
      final client = await _makeConnectedClient();
      final target = client.resolveFileTarget(
        'file:///tmp/hippo/lib/main.dart#L12-L18',
      );
      expect(target?.relPath, 'lib/main.dart');
      expect(target?.startLine, 12);
      expect(target?.endLine, 18);

      await client.handleServerMessageForTest({
        'type': 'git_history',
        'workspace_id': 'ws1',
        'is_git_repo': true,
        'branch': 'main',
        'working_files': [
          {
            'path': 'lib/main.dart',
            'status': 'M',
            'additions': 2,
            'deletions': 1,
            'is_binary': false,
          },
        ],
        'working_diff': '',
        'commits': [
          {
            'hash': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            'short_hash': 'aaaaaaa',
            'subject': 'feat: first commit',
            'author': 'Dev',
            'authored_at': '2026-11-29T10:00:00Z',
            'files': [
              {
                'path': 'lib/main.dart',
                'status': 'A',
                'additions': 10,
                'deletions': 0,
                'is_binary': false,
              },
            ],
            'total_additions': 10,
            'total_deletions': 0,
          },
        ],
        'has_more_commits': true,
        'offset': 0,
      });

      expect(client.gitHistory?.branch, 'main');
      expect(client.gitHistory?.commits.length, 1);

      await client.handleServerMessageForTest({
        'type': 'commit_file_diff',
        'workspace_id': 'ws1',
        'commit_hash': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        'path': 'lib/main.dart',
        'diff':
            'diff --git a/lib/main.dart b/lib/main.dart\n@@ -0,0 +1,1 @@\n+void main() {}\n',
        'file_content': 'void main() {}\n',
        'truncated': false,
      });

      final cached =
          client.diffFileCache[HippoClient.diffFileKey(
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            'lib/main.dart',
          )];
      expect(cached?.fileContent, 'void main() {}\n');
    },
  );

  testWidgets(
    'CodeTabWorkspace supports code viewer read/search/edit and commit diff drill-down',
    (tester) async {
      final client = await _makeConnectedClient();
      final rpcs = <Map<String, dynamic>>[];
      client.debugOnSendRpc = rpcs.add;

      await client.handleServerMessageForTest({
        'type': 'tree_listing',
        'workspace_id': 'ws1',
        'path': 'lib',
        'entries': [
          {
            'name': 'widgets',
            'path': 'lib/widgets',
            'is_dir': true,
            'size_bytes': 0,
          },
          {
            'name': 'app.dart',
            'path': 'lib/app.dart',
            'is_dir': false,
            'size_bytes': 128,
          },
        ],
      });

      var showDiff = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: HippoTheme.build(
            brightness: Brightness.dark,
            accent: HippoAccentTheme.slateTeal,
          ),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => CodeTabWorkspace(
                client: client,
                showDiff: showDiff,
                onShowDiffChanged: (v) => setState(() => showDiff = v),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Breadcrumbs + tree entries + formatted file size
      expect(find.text('Root'), findsOneWidget);
      expect(find.text('lib'), findsOneWidget);
      expect(find.text('..'), findsOneWidget);
      expect(find.text('app.dart'), findsOneWidget);
      expect(find.text('128 B'), findsOneWidget);

      // Open file into Read mode viewer
      await tester.tap(find.text('app.dart'));
      await tester.pumpAndSettle();
      const sampleContent = 'void main() {\n  final greeting = "hello";\n}\n';
      await client.handleServerMessageForTest({
        'type': 'file_content',
        'workspace_id': 'ws1',
        'path': 'lib/app.dart',
        'content': sampleContent,
        'sha256': 'sha-v1',
        'dirty_in_ide': false,
        'truncated': false,
      });
      await tester.pumpAndSettle();

      expect(find.text('app.dart'), findsOneWidget);
      expect(find.text('lib'), findsOneWidget);
      expect(find.text('Edit'), findsOneWidget);
      expect(
        find.text('Dart • 4 lines • ${sampleContent.length} B'),
        findsOneWidget,
      );

      // Find in file
      await tester.tap(find.byTooltip('Find in file'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'greeting');
      await tester.pumpAndSettle();
      expect(find.text('1/1'), findsOneWidget);

      // Switch to Edit mode and edit
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      expect(find.text('Save'), findsOneWidget);

      // Switch to Diff tab -> Commit dropdown separation + file diff view
      await tester.tap(find.text('Diff'));
      await tester.pumpAndSettle();

      await client.handleServerMessageForTest({
        'type': 'git_history',
        'workspace_id': 'ws1',
        'is_git_repo': true,
        'branch': 'main',
        'working_files': [
          {
            'path': 'lib/app.dart',
            'status': 'M',
            'additions': 1,
            'deletions': 1,
            'is_binary': false,
          },
        ],
        'working_diff': '',
        'commits': [
          {
            'hash': '1234567890abcdef1234567890abcdef12345678',
            'short_hash': '1234567',
            'subject': 'feat: redesign viewer',
            'author': 'Adhwaith',
            'authored_at': '2026-11-29T12:00:00Z',
            'files': [
              {
                'path': 'lib/viewer.dart',
                'status': 'M',
                'additions': 2,
                'deletions': 1,
                'is_binary': false,
              },
              {
                'path': 'README.md',
                'status': 'A',
                'additions': 3,
                'deletions': 0,
                'is_binary': false,
              },
            ],
            'total_additions': 5,
            'total_deletions': 1,
          },
        ],
        'has_more_commits': false,
        'offset': 0,
      });
      await tester.pumpAndSettle();

      expect(find.text('Uncommitted changes'), findsOneWidget);
      expect(find.text('1234567'), findsOneWidget);
      expect(find.text('feat: redesign viewer'), findsOneWidget);
      // Commit collapsed while working tree has changes -> files hidden until expanded
      expect(find.text('viewer.dart'), findsNothing);

      // Expand commit dropdown
      await tester.tap(find.text('feat: redesign viewer'));
      await tester.pumpAndSettle();
      expect(find.text('viewer.dart'), findsOneWidget);
      expect(find.text('README.md'), findsOneWidget);

      // Click file inside commit -> opens GitHub-style file diff view
      await tester.tap(find.text('viewer.dart'));
      await tester.pumpAndSettle();

      await client.handleServerMessageForTest({
        'type': 'commit_file_diff',
        'workspace_id': 'ws1',
        'commit_hash': '1234567890abcdef1234567890abcdef12345678',
        'path': 'lib/viewer.dart',
        'diff': '''diff --git a/lib/viewer.dart b/lib/viewer.dart
--- a/lib/viewer.dart
+++ b/lib/viewer.dart
@@ -2,3 +2,4 @@ class Viewer
 final a = 1;
-final b = 2;
+final b = 3;
+final c = 4;
''',
        'file_content':
            'class Viewer {\nfinal a = 1;\nfinal b = 3;\nfinal c = 4;\n}\n',
        'truncated': false,
      });
      await tester.pumpAndSettle();

      expect(find.text('Changes'), findsOneWidget);
      expect(find.text('Full file'), findsOneWidget);
      expect(find.text('File 1 of 2'), findsOneWidget);

      // Toggle Full file mode to see full file with edited changes inline
      await tester.tap(find.text('Full file'));
      await tester.pumpAndSettle();
      expect(find.textContaining('class Viewer'), findsOneWidget);

      // Step to next file in commit
      await tester.tap(find.text('Next file'));
      await tester.pumpAndSettle();
      expect(find.text('File 2 of 2'), findsOneWidget);
      expect(find.text('README.md'), findsOneWidget);
    },
  );
}
