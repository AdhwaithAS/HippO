// On-device performance benchmark (profile mode).
//
//   flutter drive \
//     --driver=test_driver/integration_test.dart \
//     --target=integration_test/perf_test.dart \
//     -d emulator-5554 --profile
//
// Results are written to build/integration_response_data.json by
// integration_test_driver and also logged to the device console.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hippo_app/protocol/hippo_messages.dart';
import 'package:hippo_app/services/device_services.dart';
import 'package:hippo_app/services/hippo_client.dart';
import 'package:hippo_app/theme/hippo_theme.dart';
import 'package:hippo_app/ui/widgets/code_viewer.dart';
import 'package:hippo_app/ui/widgets/diff_viewer.dart';
import 'package:hippo_app/ui/widgets/markdown_message_body.dart';
import 'package:integration_test/integration_test.dart';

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

String _buildDartSource(int lines) {
  final out = StringBuffer();
  var i = 0;
  while (out.toString().split('\n').length < lines) {
    out.writeln('class BenchWidget$i extends StatelessWidget {');
    out.writeln('  const BenchWidget$i({super.key, this.value = $i});');
    out.writeln('  final int value;');
    out.writeln('  @override');
    out.writeln('  Widget build(BuildContext context) {');
    out.writeln('    final items = <String>[');
    for (var j = 0; j < 6; j++) {
      out.writeln("      'item-$i-$j',");
    }
    out.writeln('    ];');
    out.writeln('    // A comment describing widget $i.');
    out.writeln('    return ListView.builder(itemCount: items.length);');
    out.writeln('  }');
    out.writeln('}');
    i++;
  }
  return out.toString();
}

String _buildMarkdown(int sections) {
  final out = StringBuffer();
  for (var s = 0; s < sections; s++) {
    out.writeln('## Section $s');
    out.writeln('');
    out.writeln(
      'This paragraph explains section $s with **bold**, `code` and a '
      '[link](lib/main.dart).',
    );
    out.writeln('');
    out.writeln('- first item $s');
    out.writeln('- second item $s');
    out.writeln('');
    out.writeln('```dart');
    out.writeln('final v$s = compute($s);');
    out.writeln('```');
    out.writeln('');
  }
  return out.toString();
}

Map<String, Object> _frameStats(List<FrameTiming> timings) {
  final totals =
      timings
          .map((t) => t.totalSpan.inMicroseconds / 1000.0)
          .where((v) => v.isFinite && v > 0)
          .toList()
        ..sort();
  final builds = timings
      .map((t) => t.buildDuration.inMicroseconds / 1000.0)
      .toList();
  if (totals.isEmpty) {
    return {'frames': 0};
  }
  double pct(double p) =>
      totals[((totals.length - 1) * p).round().clamp(0, totals.length - 1)];
  final janky = totals.where((v) => v > 16.67).length;
  return {
    'frames': totals.length,
    'p50_ms': pct(0.5),
    'p90_ms': pct(0.9),
    'p99_ms': pct(0.99),
    'worst_ms': totals.last,
    'janky_pct': janky * 100 / totals.length,
    'build_p50_ms': (builds..sort())[builds.length ~/ 2],
  };
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('code viewer scroll frame timings', (tester) async {
    final timings = <FrameTiming>[];
    void onTimings(List<FrameTiming> batch) => timings.addAll(batch);
    SchedulerBinding.instance.addTimingsCallback(onTimings);
    addTearDown(
      () => SchedulerBinding.instance.removeTimingsCallback(onTimings),
    );

    final client = await _makeConnectedClient();
    final content = _buildDartSource(5000);
    client.openFile = FileSnapshot(
      workspaceId: 'ws1',
      path: 'lib/bench.dart',
      content: content,
      sha256: 'bench-sha',
      dirtyInIde: false,
      truncated: false,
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

    final list = find.byType(ListView).last;
    for (var i = 0; i < 8; i++) {
      await tester.fling(list, const Offset(0, -900), 3000);
      await tester.pumpAndSettle();
    }
    await tester.fling(list, const Offset(0, 3000), 6000);
    await tester.pumpAndSettle();

    final stats = _frameStats(timings);
    debugPrint('HIPPO_PERF code_viewer ${stats.toString()}');
    binding.reportData = {'code_viewer': stats};
    expect(stats['frames'], greaterThan(10));
  });

  testWidgets('diff detail wrap-toggle frame timings', (tester) async {
    final timings = <FrameTiming>[];
    void onTimings(List<FrameTiming> batch) => timings.addAll(batch);
    SchedulerBinding.instance.addTimingsCallback(onTimings);
    addTearDown(
      () => SchedulerBinding.instance.removeTimingsCallback(onTimings),
    );

    final client = await _makeConnectedClient();
    final history = {
      'workspace_id': 'ws1',
      'is_git_repo': true,
      'branch': 'main',
      'working_files': [
        for (var f = 0; f < 10; f++)
          {
            'path': 'lib/f$f.dart',
            'status': 'M',
            'additions': 10,
            'deletions': 2,
            'is_binary': false,
          },
      ],
      'working_diff': () {
        final out = StringBuffer();
        for (var f = 0; f < 10; f++) {
          out.writeln('diff --git a/lib/f$f.dart b/lib/f$f.dart');
          out.writeln('--- a/lib/f$f.dart');
          out.writeln('+++ b/lib/f$f.dart');
          out.writeln('@@ -1,24 +1,32 @@');
          for (var i = 0; i < 24; i++) {
            if (i % 3 == 2) {
              out.writeln('-  final old$i = compute$i();');
              out.writeln('+  final new$i = computeNew$i();');
              out.writeln('+  final extra$i = computeExtra$i();');
            } else {
              out.writeln('   return widget.build(context, index: $i);');
            }
          }
        }
        return out.toString();
      }(),
      'commits': const [],
      'has_more_commits': false,
      'offset': 0,
    };
    client.gitHistory = GitHistorySnapshot.fromJson(history);

    await tester.pumpWidget(
      MaterialApp(
        theme: HippoTheme.build(
          brightness: Brightness.dark,
          accent: HippoAccentTheme.slateTeal,
        ),
        home: Scaffold(
          body: GitDiffExplorer(
            client: client,
            onOpenInCodeViewer: (_, _) async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('f0.dart'));
    await tester.pumpAndSettle();

    for (var i = 0; i < 6; i++) {
      final wrap = find.text(i.isEven ? 'Wrap' : 'Wrap: On');
      await tester.tap(wrap);
      await tester.pumpAndSettle();
    }

    final stats = _frameStats(timings);
    debugPrint('HIPPO_PERF diff_detail ${stats.toString()}');
    binding.reportData = {'diff_detail': stats};
    expect(stats['frames'], greaterThan(5));
  });

  testWidgets('markdown streaming frame timings', (tester) async {
    final timings = <FrameTiming>[];
    void onTimings(List<FrameTiming> batch) => timings.addAll(batch);
    SchedulerBinding.instance.addTimingsCallback(onTimings);
    addTearDown(
      () => SchedulerBinding.instance.removeTimingsCallback(onTimings),
    );

    final full = _buildMarkdown(30);
    final chunk = (full.length / 150).ceil();
    var shown = '';

    await tester.pumpWidget(
      MaterialApp(
        theme: HippoTheme.build(
          brightness: Brightness.dark,
          accent: HippoAccentTheme.slateTeal,
        ),
        home: Scaffold(
          body: SingleChildScrollView(
            child: MarkdownMessageBody(text: shown, onLinkTap: (_) {}),
          ),
        ),
      ),
    );

    var index = 0;
    while (index < full.length) {
      shown += full.substring(index, math.min(index + chunk, full.length));
      index += chunk;
      await tester.pumpWidget(
        MaterialApp(
          theme: HippoTheme.build(
            brightness: Brightness.dark,
            accent: HippoAccentTheme.slateTeal,
          ),
          home: Scaffold(
            body: SingleChildScrollView(
              child: MarkdownMessageBody(text: shown, onLinkTap: (_) {}),
            ),
          ),
        ),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();

    final stats = _frameStats(timings);
    debugPrint('HIPPO_PERF markdown ${stats.toString()}');
    binding.reportData = {'markdown': stats};
    expect(stats['frames'], greaterThan(10));
  });
}
