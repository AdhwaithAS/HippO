import 'dart:math' as math;
import '../../protocol/hippo_messages.dart';

enum DiffLineKind { context, added, removed }

class DiffInlineRange {
  final int start;
  final int end;

  const DiffInlineRange({required this.start, required this.end});
}

class ParsedDiffLine {
  final DiffLineKind kind;
  final String text;
  final int? oldLine;
  final int? newLine;
  final List<DiffInlineRange> emphasisRanges;

  const ParsedDiffLine({
    required this.kind,
    required this.text,
    required this.oldLine,
    required this.newLine,
    this.emphasisRanges = const [],
  });

  ParsedDiffLine withEmphasis(List<DiffInlineRange> ranges) => ParsedDiffLine(
    kind: kind,
    text: text,
    oldLine: oldLine,
    newLine: newLine,
    emphasisRanges: ranges,
  );
}

class ParsedDiffHunk {
  final int oldStart;
  final int oldCount;
  final int newStart;
  final int newCount;
  final String headerContext;
  final List<ParsedDiffLine> lines;

  const ParsedDiffHunk({
    required this.oldStart,
    required this.oldCount,
    required this.newStart,
    required this.newCount,
    required this.headerContext,
    required this.lines,
  });

  String get rawHeader {
    final oldPart = oldCount == 1 ? '$oldStart' : '$oldStart,$oldCount';
    final newPart = newCount == 1 ? '$newStart' : '$newStart,$newCount';
    final ctx = headerContext.isEmpty ? '' : ' $headerContext';
    return '@@ -$oldPart +$newPart @@$ctx';
  }
}

class ParsedFileDiff {
  final String oldPath;
  final String newPath;
  final String status;
  final bool isBinary;
  final List<String> metadataNotes;
  final List<ParsedDiffHunk> hunks;
  final int additions;
  final int deletions;

  const ParsedFileDiff({
    required this.oldPath,
    required this.newPath,
    required this.status,
    required this.isBinary,
    required this.metadataNotes,
    required this.hunks,
    required this.additions,
    required this.deletions,
  });

  String get displayPath => status == 'D' ? oldPath : newPath;
}

final _diffGitHeaderRe = RegExp(r'^diff --git a/(.+?) b/(.+)$');
final _hunkHeaderRe = RegExp(
  r'^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*)$',
);

List<ParsedFileDiff> parseUnifiedDiff(String rawDiff) {
  final normalized = rawDiff.replaceAll('\r\n', '\n');
  if (normalized.trim().isEmpty) return const [];
  final rawLines = normalized.split('\n');

  final files = <ParsedFileDiff>[];
  var i = 0;

  while (i < rawLines.length) {
    final line = rawLines[i];
    if (!line.startsWith('diff --git ') && !line.startsWith('@@ ')) {
      i++;
      continue;
    }

    var oldPath = '';
    var newPath = '';
    var status = 'M';
    var isBinary = false;
    final notes = <String>[];
    final hunks = <ParsedDiffHunk>[];
    var additions = 0;
    var deletions = 0;

    if (line.startsWith('diff --git ')) {
      final headerMatch = _diffGitHeaderRe.firstMatch(line);
      if (headerMatch != null) {
        oldPath = _unquoteGitPath(headerMatch.group(1)!);
        newPath = _unquoteGitPath(headerMatch.group(2)!);
      }
      i++;

      while (i < rawLines.length &&
          !rawLines[i].startsWith('diff --git ') &&
          !rawLines[i].startsWith('@@ ')) {
        final meta = rawLines[i];
        if (meta.startsWith('new file mode ')) {
          status = 'A';
          notes.add(meta);
        } else if (meta.startsWith('deleted file mode ')) {
          status = 'D';
          notes.add(meta);
        } else if (meta.startsWith('rename from ')) {
          status = 'R';
          oldPath = _unquoteGitPath(meta.substring('rename from '.length));
        } else if (meta.startsWith('rename to ')) {
          status = 'R';
          newPath = _unquoteGitPath(meta.substring('rename to '.length));
        } else if (meta.startsWith('copy from ')) {
          status = 'C';
          oldPath = _unquoteGitPath(meta.substring('copy from '.length));
        } else if (meta.startsWith('copy to ')) {
          status = 'C';
          newPath = _unquoteGitPath(meta.substring('copy to '.length));
        } else if (meta.startsWith('old mode ') ||
            meta.startsWith('new mode ')) {
          notes.add(meta);
        } else if (meta.startsWith('--- ')) {
          final p = meta.substring(4).trim();
          if (p == '/dev/null') {
            status = 'A';
          } else if (oldPath.isEmpty) {
            oldPath = _stripDiffPrefix(p);
          }
        } else if (meta.startsWith('+++ ')) {
          final p = meta.substring(4).trim();
          if (p == '/dev/null') {
            status = 'D';
          } else if (newPath.isEmpty) {
            newPath = _stripDiffPrefix(p);
          }
        } else if (meta.startsWith('Binary files ') ||
            meta == 'GIT binary patch') {
          isBinary = true;
        }
        i++;
      }
    }

    while (i < rawLines.length && !rawLines[i].startsWith('diff --git ')) {
      final lineStr = rawLines[i];
      final hm = _hunkHeaderRe.firstMatch(lineStr);
      if (hm == null) {
        if (lineStr.startsWith('Binary files ') ||
            lineStr == 'GIT binary patch') {
          isBinary = true;
        }
        i++;
        continue;
      }

      final oldStart = int.parse(hm.group(1)!);
      final oldCount = int.tryParse(hm.group(2) ?? '') ?? 1;
      final newStart = int.parse(hm.group(3)!);
      final newCount = int.tryParse(hm.group(4) ?? '') ?? 1;
      final headerContext = hm.group(5)?.trim() ?? '';
      i++;

      var oldCur = oldStart;
      var newCur = newStart;
      final hunkLines = <ParsedDiffLine>[];

      while (i < rawLines.length) {
        final hl = rawLines[i];
        if (hl.startsWith('diff --git ') || hl.startsWith('@@ ')) {
          break;
        }
        if (hl.startsWith(r'\ No newline at end of file')) {
          i++;
          continue;
        }
        if (hl.startsWith('+')) {
          additions++;
          hunkLines.add(
            ParsedDiffLine(
              kind: DiffLineKind.added,
              text: hl.substring(1),
              oldLine: null,
              newLine: newCur,
            ),
          );
          newCur++;
          i++;
        } else if (hl.startsWith('-')) {
          deletions++;
          hunkLines.add(
            ParsedDiffLine(
              kind: DiffLineKind.removed,
              text: hl.substring(1),
              oldLine: oldCur,
              newLine: null,
            ),
          );
          oldCur++;
          i++;
        } else if (hl.startsWith(' ')) {
          hunkLines.add(
            ParsedDiffLine(
              kind: DiffLineKind.context,
              text: hl.substring(1),
              oldLine: oldCur,
              newLine: newCur,
            ),
          );
          oldCur++;
          newCur++;
          i++;
        } else {
          // Stop hunk on blank trailing separator or unexpected footer text.
          if (hl.isEmpty && i + 1 == rawLines.length) {
            i++;
            break;
          }
          if (hl.startsWith('... [diff truncated')) {
            notes.add(hl);
            i++;
            break;
          }
          i++;
          break;
        }
      }

      _annotateIntralineDiffs(hunkLines);
      hunks.add(
        ParsedDiffHunk(
          oldStart: oldStart,
          oldCount: oldCount,
          newStart: newStart,
          newCount: newCount,
          headerContext: headerContext,
          lines: hunkLines,
        ),
      );
    }

    if (newPath.isEmpty) newPath = oldPath;
    if (oldPath.isEmpty) oldPath = newPath;
    if (newPath.isNotEmpty || hunks.isNotEmpty || isBinary) {
      files.add(
        ParsedFileDiff(
          oldPath: oldPath,
          newPath: newPath,
          status: status,
          isBinary: isBinary,
          metadataNotes: notes,
          hunks: hunks,
          additions: additions,
          deletions: deletions,
        ),
      );
    }
  }

  return files;
}

List<GitChangedFile> changedFilesFromUnifiedDiff(String rawDiff) {
  return parseUnifiedDiff(rawDiff)
      .map(
        (f) => GitChangedFile(
          path: f.displayPath,
          oldPath: f.oldPath != f.newPath ? f.oldPath : null,
          status: f.status,
          additions: f.additions,
          deletions: f.deletions,
          isBinary: f.isBinary,
        ),
      )
      .toList();
}

String _stripDiffPrefix(String raw) {
  final cleaned = _unquoteGitPath(raw);
  if (cleaned.startsWith('a/') || cleaned.startsWith('b/')) {
    return cleaned.substring(2);
  }
  return cleaned;
}

String _unquoteGitPath(String path) {
  if (path.length >= 2 && path.startsWith('"') && path.endsWith('"')) {
    return path
        .substring(1, path.length - 1)
        .replaceAll(r'\"', '"')
        .replaceAll(r'\\', '\\');
  }
  return path;
}

void _annotateIntralineDiffs(List<ParsedDiffLine> lines) {
  var i = 0;
  while (i < lines.length) {
    if (lines[i].kind != DiffLineKind.removed) {
      i++;
      continue;
    }
    final remStart = i;
    while (i < lines.length && lines[i].kind == DiffLineKind.removed) {
      i++;
    }
    final remEnd = i;
    final addStart = i;
    while (i < lines.length && lines[i].kind == DiffLineKind.added) {
      i++;
    }
    final addEnd = i;

    final remCount = remEnd - remStart;
    final addCount = addEnd - addStart;
    if (remCount == 0 || addCount == 0) continue;

    final pairCount = math.min(remCount, addCount);
    if (pairCount > 24) continue;

    for (var k = 0; k < pairCount; k++) {
      final remLine = lines[remStart + k];
      final addLine = lines[addStart + k];
      final pair = computeIntralineRanges(remLine.text, addLine.text);
      if (pair.oldRanges.isNotEmpty) {
        lines[remStart + k] = remLine.withEmphasis(pair.oldRanges);
      }
      if (pair.newRanges.isNotEmpty) {
        lines[addStart + k] = addLine.withEmphasis(pair.newRanges);
      }
    }
  }
}

({List<DiffInlineRange> oldRanges, List<DiffInlineRange> newRanges})
computeIntralineRanges(String oldText, String newText) {
  if (oldText.isEmpty || newText.isEmpty || oldText == newText) {
    return (oldRanges: const [], newRanges: const []);
  }

  final oldTokens = _splitDiffTokens(oldText);
  final newTokens = _splitDiffTokens(newText);
  final n = oldTokens.length;
  final m = newTokens.length;
  if (n * m > 20000) {
    return (oldRanges: const [], newRanges: const []);
  }

  final dp = List.generate(n + 1, (_) => List<int>.filled(m + 1, 0));
  for (var i = n - 1; i >= 0; i--) {
    for (var j = m - 1; j >= 0; j--) {
      if (oldTokens[i].text == newTokens[j].text) {
        dp[i][j] = dp[i + 1][j + 1] + 1;
      } else {
        dp[i][j] = math.max(dp[i + 1][j], dp[i][j + 1]);
      }
    }
  }

  final oldMatched = List<bool>.filled(n, false);
  final newMatched = List<bool>.filled(m, false);
  var i = 0;
  var j = 0;
  var matchedChars = 0;
  while (i < n && j < m) {
    if (oldTokens[i].text == newTokens[j].text) {
      oldMatched[i] = true;
      newMatched[j] = true;
      matchedChars += oldTokens[i].text.trim().length;
      i++;
      j++;
    } else if (dp[i + 1][j] >= dp[i][j + 1]) {
      i++;
    } else {
      j++;
    }
  }

  // If almost nothing matches between the two lines, full-row tint is clearer.
  if (matchedChars < 2) {
    return (oldRanges: const [], newRanges: const []);
  }

  return (
    oldRanges: _mergeUnmatchedRanges(oldTokens, oldMatched),
    newRanges: _mergeUnmatchedRanges(newTokens, newMatched),
  );
}

List<({int start, int end, String text})> _splitDiffTokens(String text) {
  final tokens = <({int start, int end, String text})>[];
  var i = 0;
  while (i < text.length) {
    final start = i;
    final cu = text.codeUnitAt(i);
    if (_isWordCu(cu)) {
      i++;
      while (i < text.length && _isWordCu(text.codeUnitAt(i))) {
        i++;
      }
    } else if (cu == 32 || cu == 9) {
      i++;
      while (i < text.length &&
          (text.codeUnitAt(i) == 32 || text.codeUnitAt(i) == 9)) {
        i++;
      }
    } else {
      i++;
    }
    tokens.add((start: start, end: i, text: text.substring(start, i)));
  }
  return tokens;
}

bool _isWordCu(int c) =>
    (c >= 65 && c <= 90) ||
    (c >= 97 && c <= 122) ||
    (c >= 48 && c <= 57) ||
    c == 95;

List<DiffInlineRange> _mergeUnmatchedRanges(
  List<({int start, int end, String text})> tokens,
  List<bool> matched,
) {
  final out = <DiffInlineRange>[];
  int? curStart;
  int? curEnd;
  for (var i = 0; i < tokens.length; i++) {
    if (!matched[i]) {
      curStart ??= tokens[i].start;
      curEnd = tokens[i].end;
    } else if (curStart != null && curEnd != null) {
      out.add(DiffInlineRange(start: curStart, end: curEnd));
      curStart = null;
      curEnd = null;
    }
  }
  if (curStart != null && curEnd != null) {
    out.add(DiffInlineRange(start: curStart, end: curEnd));
  }
  return out;
}

List<String> splitFileLinesPreservingContent(String content) {
  if (content.isEmpty) return const [];
  final normalized = content.replaceAll('\r\n', '\n');
  final lines = normalized.split('\n');
  if (normalized.endsWith('\n') && lines.isNotEmpty) {
    lines.removeLast();
  }
  return lines;
}

sealed class DiffDisplayRow {
  const DiffDisplayRow();
}

class DiffCodeDisplayRow extends DiffDisplayRow {
  final ParsedDiffLine line;
  final int? hunkIndex;
  const DiffCodeDisplayRow(this.line, {this.hunkIndex});
}

class DiffHunkDividerRow extends DiffDisplayRow {
  final int gapIndex;
  final int hiddenCount;
  final String headerLabel;
  final bool canExpand;
  final bool isTrailing;

  const DiffHunkDividerRow({
    required this.gapIndex,
    required this.hiddenCount,
    required this.headerLabel,
    required this.canExpand,
    this.isTrailing = false,
  });
}

List<DiffDisplayRow> buildExpandableHunkRows({
  required ParsedFileDiff fileDiff,
  List<String>? fullNewLines,
  required Map<int, int> expandedCounts,
}) {
  final rows = <DiffDisplayRow>[];
  final hunks = [...fileDiff.hunks]
    ..sort((a, b) => a.newStart.compareTo(b.newStart));

  var prevNewEnd = 1;
  var prevOldEnd = 1;

  for (var hi = 0; hi < hunks.length; hi++) {
    final h = hunks[hi];
    final canExpandContext =
        fullNewLines != null &&
        fileDiff.status != 'D' &&
        h.newStart >= prevNewEnd;
    final gapLines = canExpandContext ? (h.newStart - prevNewEnd) : 0;
    final expanded = math.min(expandedCounts[hi] ?? 0, gapLines);
    final hiddenCount = math.max(0, gapLines - expanded);

    if (hi == 0) {
      if (h.newStart > 1) {
        if (hiddenCount > 0 || !canExpandContext) {
          rows.add(
            DiffHunkDividerRow(
              gapIndex: hi,
              hiddenCount: hiddenCount,
              headerLabel: h.rawHeader,
              canExpand: canExpandContext && hiddenCount > 0,
            ),
          );
        }
        if (canExpandContext && expanded > 0) {
          final startLine = h.newStart - expanded;
          final oldOffset = h.oldStart - h.newStart;
          for (var nl = startLine; nl < h.newStart; nl++) {
            final idx = nl - 1;
            if (idx >= 0 && idx < fullNewLines.length) {
              rows.add(
                DiffCodeDisplayRow(
                  ParsedDiffLine(
                    kind: DiffLineKind.context,
                    text: fullNewLines[idx],
                    oldLine: nl + oldOffset,
                    newLine: nl,
                  ),
                ),
              );
            }
          }
        }
      } else {
        rows.add(
          DiffHunkDividerRow(
            gapIndex: hi,
            hiddenCount: 0,
            headerLabel: h.rawHeader,
            canExpand: false,
          ),
        );
      }
    } else {
      if (canExpandContext && gapLines > 0) {
        final topCount = math.min(expanded, gapLines);
        final topStart = prevNewEnd;
        final topOldOffset = prevOldEnd - prevNewEnd;
        final showHalf = topCount;
        for (var k = 0; k < showHalf; k++) {
          final nl = topStart + k;
          final idx = nl - 1;
          if (idx >= 0 && idx < fullNewLines.length) {
            rows.add(
              DiffCodeDisplayRow(
                ParsedDiffLine(
                  kind: DiffLineKind.context,
                  text: fullNewLines[idx],
                  oldLine: nl + topOldOffset,
                  newLine: nl,
                ),
              ),
            );
          }
        }
      }
      if (hiddenCount > 0 || !canExpandContext) {
        rows.add(
          DiffHunkDividerRow(
            gapIndex: hi,
            hiddenCount: hiddenCount,
            headerLabel: h.rawHeader,
            canExpand: canExpandContext && hiddenCount > 0,
          ),
        );
      }
    }

    for (final l in h.lines) {
      rows.add(DiffCodeDisplayRow(l, hunkIndex: hi));
    }

    prevNewEnd = math.max(1, h.newStart + h.newCount);
    prevOldEnd = math.max(1, h.oldStart + h.oldCount);
  }

  if (fullNewLines != null &&
      fileDiff.status != 'D' &&
      hunks.isNotEmpty &&
      prevNewEnd <= fullNewLines.length) {
    final trailingIndex = hunks.length;
    final totalRemaining = fullNewLines.length - prevNewEnd + 1;
    final expanded = math.min(
      expandedCounts[trailingIndex] ?? 0,
      totalRemaining,
    );
    final oldOffset = prevOldEnd - prevNewEnd;
    for (var k = 0; k < expanded; k++) {
      final nl = prevNewEnd + k;
      final idx = nl - 1;
      if (idx >= 0 && idx < fullNewLines.length) {
        rows.add(
          DiffCodeDisplayRow(
            ParsedDiffLine(
              kind: DiffLineKind.context,
              text: fullNewLines[idx],
              oldLine: nl + oldOffset,
              newLine: nl,
            ),
          ),
        );
      }
    }
    final hiddenTrailing = totalRemaining - expanded;
    if (hiddenTrailing > 0) {
      rows.add(
        DiffHunkDividerRow(
          gapIndex: trailingIndex,
          hiddenCount: hiddenTrailing,
          headerLabel: 'End of file ($hiddenTrailing more lines)',
          canExpand: true,
          isTrailing: true,
        ),
      );
    }
  }

  return rows;
}

List<ParsedDiffLine> buildFullFileWithDiff({
  required String? fullContent,
  required ParsedFileDiff? fileDiff,
  required String status,
}) {
  if (status == 'D') {
    if (fileDiff != null && fileDiff.hunks.isNotEmpty) {
      return [
        for (final h in fileDiff.hunks)
          for (final l in h.lines) l,
      ];
    }
    if (fullContent != null) {
      final lines = splitFileLinesPreservingContent(fullContent);
      return [
        for (var i = 0; i < lines.length; i++)
          ParsedDiffLine(
            kind: DiffLineKind.removed,
            text: lines[i],
            oldLine: i + 1,
            newLine: null,
          ),
      ];
    }
    return const [];
  }

  if ((status == 'A' || status == 'U') && fullContent != null) {
    final lines = splitFileLinesPreservingContent(fullContent);
    return [
      for (var i = 0; i < lines.length; i++)
        ParsedDiffLine(
          kind: DiffLineKind.added,
          text: lines[i],
          oldLine: null,
          newLine: i + 1,
        ),
    ];
  }

  if (fullContent == null) {
    if (fileDiff == null) return const [];
    return [
      for (final h in fileDiff.hunks)
        for (final l in h.lines) l,
    ];
  }

  final newLines = splitFileLinesPreservingContent(fullContent);
  if (fileDiff == null || fileDiff.hunks.isEmpty) {
    return [
      for (var i = 0; i < newLines.length; i++)
        ParsedDiffLine(
          kind: DiffLineKind.context,
          text: newLines[i],
          oldLine: i + 1,
          newLine: i + 1,
        ),
    ];
  }

  final out = <ParsedDiffLine>[];
  final hunks = [...fileDiff.hunks]
    ..sort((a, b) => a.newStart.compareTo(b.newStart));
  var cursor = 1;
  var oldOffset = 0;

  for (final h in hunks) {
    final targetStart = h.newCount == 0 && h.newStart > 0
        ? h.newStart + 1
        : math.max(1, h.newStart);
    while (cursor < targetStart && cursor <= newLines.length) {
      out.add(
        ParsedDiffLine(
          kind: DiffLineKind.context,
          text: newLines[cursor - 1],
          oldLine: cursor + oldOffset,
          newLine: cursor,
        ),
      );
      cursor++;
    }
    for (final l in h.lines) {
      out.add(l);
      if (l.newLine != null && l.newLine! >= cursor) {
        cursor = l.newLine! + 1;
      }
    }
    oldOffset = (h.oldStart + h.oldCount) - (h.newStart + h.newCount);
  }

  while (cursor <= newLines.length) {
    out.add(
      ParsedDiffLine(
        kind: DiffLineKind.context,
        text: newLines[cursor - 1],
        oldLine: cursor + oldOffset,
        newLine: cursor,
      ),
    );
    cursor++;
  }

  return out;
}
