// Deterministic synthetic payloads used by the Hippo benchmarks.
//
// They intentionally mimic the shapes the daemon sends: git history snapshots,
// unified diffs, source files, markdown answers and conversations.

import 'dart:math';

/// Builds a unified diff with [files] files, each containing [hunksPerFile]
/// hunks of [linesPerHunk] lines (a third context, a third added, a third
/// removed).
String buildUnifiedDiff({
  int files = 10,
  int hunksPerFile = 8,
  int linesPerHunk = 24,
}) {
  final out = StringBuffer();
  for (var f = 0; f < files; f++) {
    final path = 'lib/feature_$f/example_$f.dart';
    out.writeln('diff --git a/$path b/$path');
    out.writeln('index ${_hex(f, 7)}..${_hex(f + 1, 7)} 100644');
    out.writeln('--- a/$path');
    out.writeln('+++ b/$path');
    var oldStart = 1;
    var newStart = 1;
    for (var h = 0; h < hunksPerFile; h++) {
      final oldCount = linesPerHunk;
      final newCount = linesPerHunk + (linesPerHunk ~/ 3);
      out.writeln(
        '@@ -$oldStart,$oldCount +$newStart,$newCount @@ '
        'class Feature$f${h}Builder {',
      );
      for (var i = 0; i < linesPerHunk; i++) {
        if (i % 3 == 2) {
          out.writeln('-  final oldValue$i = compute${f}_$h$i();');
          out.writeln('+  final newValue$i = computeNew${f}_$h$i();');
          out.writeln('+  final extraValue$i = computeExtra${f}_$h$i();');
        } else {
          out.writeln('   return widget.build(context, index: $i);');
        }
      }
      oldStart += oldCount;
      newStart += newCount;
    }
  }
  return out.toString();
}

/// Builds a realistic Dart source file of roughly [lines] lines.
String buildDartSource(int lines) {
  final out = StringBuffer();
  out.writeln('// Generated benchmark source.');
  out.writeln("import 'dart:async';");
  out.writeln("import 'package:flutter/material.dart';");
  out.writeln('');
  var i = 0;
  while (out.toString().split('\n').length < lines) {
    out.writeln('class BenchWidget$i extends StatelessWidget {');
    out.writeln('  const BenchWidget$i({super.key, this.value = $i});');
    out.writeln('');
    out.writeln('  final int value;');
    out.writeln('');
    out.writeln('  @override');
    out.writeln('  Widget build(BuildContext context) {');
    out.writeln('    // A comment describing the widget at index $i.');
    out.writeln('    final items = <String>[');
    for (var j = 0; j < 6; j++) {
      out.writeln("      'item-$i-$j',");
    }
    out.writeln('    ];');
    out.writeln('    return ListView.builder(');
    out.writeln('      itemCount: items.length,');
    out.writeln('      itemBuilder: (context, index) {');
    out.writeln("        final label = 'row \$index of \$value';");
    out.writeln('        return Text(label, style: Theme.of(context)');
    out.writeln('            .textTheme.bodyMedium);');
    out.writeln('      },');
    out.writeln('    );');
    out.writeln('  }');
    out.writeln('}');
    out.writeln('');
    i++;
  }
  return out.toString();
}

/// Builds a long markdown answer with headings, lists, code fences and links.
String buildMarkdownAnswer({int sections = 40}) {
  final out = StringBuffer();
  for (var s = 0; s < sections; s++) {
    out.writeln('## Section $s');
    out.writeln('');
    out.writeln(
      'This paragraph explains how the mobile client handles section $s. '
      'It includes **bold text**, `inline code`, and a [file link](lib/main.dart).',
    );
    out.writeln('');
    out.writeln('- First bullet for section $s');
    out.writeln('- Second bullet with `value_$s`');
    out.writeln('- Third bullet with a [reference](https://example.com/$s)');
    out.writeln('');
    out.writeln('```dart');
    out.writeln('final result$s = computeSomething($s);');
    out.writeln('print(result$s);');
    out.writeln('```');
    out.writeln('');
  }
  return out.toString();
}

/// JSON shape of a `git_history` host message.
Map<String, dynamic> buildGitHistoryJson({
  int commits = 60,
  int filesPerCommit = 12,
  int workingFiles = 40,
  int diffFiles = 10,
  int diffHunks = 4,
}) {
  List<Map<String, dynamic>> filesFor(int c) => [
    for (var f = 0; f < filesPerCommit; f++)
      {
        'path': 'lib/module_$c/file_$f.dart',
        'status': ['M', 'A', 'D'][f % 3],
        'additions': 4 + f,
        'deletions': f % 3,
        'is_binary': false,
      },
  ];

  return {
    'workspace_id': 'ws-bench',
    'is_git_repo': true,
    'branch': 'main',
    'working_files': [
      for (var f = 0; f < workingFiles; f++)
        {
          // The first `diffFiles` entries line up with `working_diff` so the
          // diff-detail view has a parsed file to render.
          'path': f < diffFiles
              ? 'lib/feature_$f/example_$f.dart'
              : 'lib/working/file_$f.dart',
          'status': ['M', 'A', 'D'][f % 3],
          'additions': 10 + f,
          'deletions': f % 5,
          'is_binary': false,
        },
    ],
    'working_diff': buildUnifiedDiff(files: diffFiles, hunksPerFile: diffHunks),
    'commits': [
      for (var c = 0; c < commits; c++)
        {
          'hash': _hex(c, 40),
          'short_hash': _hex(c, 7),
          'subject': 'feat: synthetic commit $c for benchmark data',
          'author': 'Bench Author',
          'authored_at': '2026-11-29T12:00:00Z',
          'files': filesFor(c),
          'total_additions': 120 + c,
          'total_deletions': 20 + (c % 7),
        },
    ],
    'has_more_commits': true,
    'offset': 0,
  };
}

/// JSON shape of a loaded conversation (`conversation_turns` host message).
Map<String, dynamic> buildConversationJson({
  int turns = 200,
  int outputChars = 1800,
}) {
  final output = buildMarkdownAnswer(sections: 6).padRight(outputChars, '.');
  return {
    'type': 'conversation_turns',
    'conversation_id': 'conv-bench',
    'workspace_id': 'ws-bench',
    'turns': [
      for (var t = 0; t < turns; t++)
        {
          'job_id': 'job-$t',
          'adapter': 'opencode',
          'prompt': 'Explain step $t of the implementation in detail.',
          'output': output,
          'tools': const ['read_file', 'run_command', 'apply_patch'],
          'status': 'completed',
          'started_at': '2026-11-29T12:00:00Z',
          'completed_at': '2026-11-29T12:00:05Z',
        },
    ],
    'job': null,
  };
}

String _hex(int value, int width) {
  final buffer = StringBuffer();
  for (var i = 0; i < width; i++) {
    buffer.write('0123456789abcdef'[(value + i * 7) % 16]);
  }
  return buffer.toString();
}

/// Simple deterministic pseudo random payload.
List<int> buildPayload(int bytes) {
  final random = Random(1337);
  return List<int>.generate(bytes, (_) => random.nextInt(256));
}
