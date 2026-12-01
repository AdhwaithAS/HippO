// Widget-level benchmarks for the hot UI paths.
// ignore_for_file: avoid_print
//
// Run with:
//   cd mobile
//   flutter test benchmark/bench_ui_test.dart
//
// The numbers are debug-mode (JIT) numbers; use them for relative comparisons
// (before/after an optimization) and run integration_test/perf_test.dart on a
// device for real frame timings.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hippo_app/protocol/hippo_messages.dart';
import 'package:hippo_app/services/device_services.dart';
import 'package:hippo_app/services/hippo_client.dart';
import 'package:hippo_app/theme/hippo_theme.dart';
import 'package:hippo_app/ui/home_shell.dart';
import 'package:hippo_app/ui/widgets/code_viewer.dart';
import 'package:hippo_app/ui/widgets/diff_viewer.dart';
import 'package:hippo_app/ui/widgets/markdown_message_body.dart';
import 'package:hippo_app/ui/widgets/syntax_highlighter.dart';

import 'bench_data.dart';
import 'bench_support.dart';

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

Widget _app(Widget home) => MaterialApp(
  theme: HippoTheme.build(
    brightness: Brightness.dark,
    accent: HippoAccentTheme.slateTeal,
  ),
  home: Scaffold(body: home),
);

/// Runs [body] once per frame and returns the median pump duration in ms.
Future<double> _timePumps(
  WidgetTester tester, {
  int frames = 1,
  Future<void> Function(int frame)? body,
}) async {
  final samples = <double>[];
  for (var i = 0; i < frames; i++) {
    if (body != null) await body(i);
    final sw = Stopwatch()..start();
    await tester.pump();
    sw.stop();
    samples.add(sw.elapsedMicroseconds / 1000);
  }
  return medianOf(samples);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('syntax highlighting 5k lines', (tester) async {
    final source = buildDartSource(5000);
    final lines = source.split('\n');
    final palette = SyntaxPalette.forBrightness(Brightness.dark);
    const style = TextStyle(fontFamily: 'monospace', fontSize: 12.5);

    final buildSw = Stopwatch()..start();
    final highlighter = CodeDocumentHighlighter.forLines(
      'lib/bench.dart',
      lines,
    );
    buildSw.stop();

    final firstSw = Stopwatch()..start();
    for (var i = 0; i < lines.length; i++) {
      highlighter.highlightLine(i, style, palette);
    }
    firstSw.stop();

    final secondSw = Stopwatch()..start();
    for (var i = 0; i < lines.length; i++) {
      highlighter.highlightLine(i, style, palette);
    }
    secondSw.stop();

    print(
      'syntax: ${lines.length} lines, '
      'construct=${buildSw.elapsedMilliseconds}ms, '
      'highlight=${firstSw.elapsedMilliseconds}ms, '
      're-highlight=${secondSw.elapsedMilliseconds}ms '
      '(${(lines.length * 1000 / firstSw.elapsedMicroseconds).toStringAsFixed(1)}k lines/s)',
    );
    expect(lines.length, greaterThan(4000));
  });

  testWidgets('markdown streaming with growing answer', (tester) async {
    final full = buildMarkdownAnswer(sections: 25);
    final chunkSize = (full.length / 120).ceil();
    var shown = '';
    var index = 0;
    // Stable callback identity, as in the app (`widget.onOpenLink`).
    void onTap(String _) {}

    await tester.pumpWidget(
      _app(
        SingleChildScrollView(
          child: MarkdownMessageBody(text: shown, onLinkTap: onTap),
        ),
      ),
    );
    await tester.pump();

    final pumpMs = <double>[];
    while (index < full.length) {
      shown += full.substring(index, (index + chunkSize).clamp(0, full.length));
      index += chunkSize;
      final sw = Stopwatch()..start();
      await tester.pumpWidget(
        _app(
          SingleChildScrollView(
            child: MarkdownMessageBody(text: shown, onLinkTap: onTap),
          ),
        ),
      );
      await tester.pump();
      sw.stop();
      pumpMs.add(sw.elapsedMicroseconds / 1000);
    }

    print(
      'markdown: ${full.length} chars in ${pumpMs.length} stream ticks, '
      'median=${medianOf(pumpMs).toStringAsFixed(2)}ms '
      'p90=${percentileOf(pumpMs, 0.9).toStringAsFixed(2)}ms '
      'total=${pumpMs.fold<double>(0, (a, b) => a + b).toStringAsFixed(0)}ms',
    );
    expect(pumpMs.length, greaterThan(50));
  });

  testWidgets('code viewer first frame + rebuild for 5k-line file', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final client = await _makeConnectedClient();
    final content = buildDartSource(5000);
    client.openFile = FileSnapshot(
      workspaceId: 'ws1',
      path: 'lib/bench.dart',
      content: content,
      sha256: 'bench-sha',
      dirtyInIde: false,
      truncated: false,
    );

    final firstSw = Stopwatch()..start();
    await tester.pumpWidget(
      _app(
        CodeTabWorkspace(
          client: client,
          showDiff: false,
          onShowDiffChanged: (_) {},
        ),
      ),
    );
    await tester.pump();
    firstSw.stop();

    // Force rebuilds the way a find hit / line selection / theme change does.
    final rebuilds = <double>[];
    for (var i = 0; i < 5; i++) {
      client.codeNotifier.emit();
      final sw = Stopwatch()..start();
      await tester.pump();
      sw.stop();
      rebuilds.add(sw.elapsedMicroseconds / 1000);
    }

    print(
      'code viewer: ${content.split('\n').length} lines, '
      'first=${firstSw.elapsedMilliseconds}ms, '
      'rebuild median=${medianOf(rebuilds).toStringAsFixed(1)}ms '
      'max=${rebuilds.reduce((a, b) => a > b ? a : b).toStringAsFixed(1)}ms',
    );
    expect(find.text('bench.dart'), findsOneWidget);
  });

  testWidgets('diff detail rebuild re-parses the diff', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final client = await _makeConnectedClient();
    client.gitHistory = GitHistorySnapshot.fromJson(
      buildGitHistoryJson(commits: 30, diffFiles: 10),
    );

    await tester.pumpWidget(
      _app(
        GitDiffExplorer(client: client, onOpenInCodeViewer: (_, _) async {}),
      ),
    );
    await tester.pump();

    // Expand the working tree and open the first changed file.
    final fileFinder = find.text('example_0.dart');
    if (fileFinder.evaluate().isEmpty) {
      await tester.tap(find.textContaining('Uncommitted changes'));
      await tester.pump();
    }
    await tester.tap(fileFinder);
    await tester.pumpAndSettle();

    final rebuilds = <double>[];
    for (var i = 0; i < 6; i++) {
      final wrap = find.text(i.isEven ? 'Wrap' : 'Wrap: On');
      await tester.tap(wrap);
      final sw = Stopwatch()..start();
      await tester.pump();
      sw.stop();
      rebuilds.add(sw.elapsedMicroseconds / 1000);
    }

    print(
      'diff detail: 10 files / 40 hunks, '
      'rebuild median=${medianOf(rebuilds).toStringAsFixed(1)}ms '
      'max=${rebuilds.reduce((a, b) => a > b ? a : b).toStringAsFixed(1)}ms',
    );
    expect(find.text('Wrap'), findsOneWidget);
  });

  testWidgets('app shell rebuild cost per chat stream tick', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final client = await _makeConnectedClient();
    final theme = HippoTheme.build(
      brightness: Brightness.dark,
      accent: HippoAccentTheme.slateTeal,
    );

    // Before: the root client notified on every event and `main.dart` wrapped
    // MaterialApp in `ListenableBuilder(listenable: client)`, so a chat stream
    // tick rebuilt MaterialApp + HomeShell + all four IndexedStack tabs.
    final rootTick = ValueNotifier<int>(0);
    addTearDown(rootTick.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: ValueListenableBuilder<int>(
          valueListenable: rootTick,
          builder: (context, _, _) => HomeShell(client: client),
        ),
      ),
    );
    await tester.pump();

    final rootMs = <double>[];
    for (var i = 0; i < 10; i++) {
      rootTick.value++;
      final sw = Stopwatch()..start();
      await tester.pump();
      sw.stop();
      rootMs.add(sw.elapsedMicroseconds / 1000);
    }

    // After: the shell does not listen to the root notifier; only the prompt
    // tab listens to `chatNotifier`, so an off-screen tab does not rebuild.
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: HomeShell(client: client),
      ),
    );
    await tester.pump();

    final domainMs = <double>[];
    for (var i = 0; i < 10; i++) {
      client.chatNotifier.emit();
      final sw = Stopwatch()..start();
      await tester.pump();
      sw.stop();
      domainMs.add(sw.elapsedMicroseconds / 1000);
    }

    print(
      'app shell: full-shell tick median=${medianOf(rootMs).toStringAsFixed(1)}ms, '
      'chat-domain tick median=${medianOf(domainMs).toStringAsFixed(1)}ms',
    );
    expect(find.byType(HomeShell), findsOneWidget);
  });

  testWidgets('pump timing sanity', (tester) async {
    final ms = await _timePumps(
      tester,
      frames: 5,
      body: (_) async => tester.pumpWidget(_app(const SizedBox())),
    );
    print('empty frame pump median=${ms.toStringAsFixed(2)}ms');
  });
}
