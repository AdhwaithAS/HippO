import 'package:flutter/material.dart';

enum CodeLanguage {
  plain,
  dart,
  rust,
  typescript,
  python,
  go,
  cLike,
  jvmSwift,
  json,
  yaml,
  toml,
  shell,
  markdown,
  markup,
  css,
  sql,
}

class LanguageMeta {
  final CodeLanguage language;
  final String label;
  final String badge;
  final Color accentLight;
  final Color accentDark;

  const LanguageMeta({
    required this.language,
    required this.label,
    required this.badge,
    required this.accentLight,
    required this.accentDark,
  });

  Color accentFor(Brightness brightness) =>
      brightness == Brightness.dark ? accentDark : accentLight;
}

LanguageMeta languageMetaForPath(String path) {
  final norm = path.replaceAll('\\', '/');
  final name = norm.split('/').last.toLowerCase();
  final dot = name.lastIndexOf('.');
  final ext = dot != -1 ? name.substring(dot + 1) : '';

  if (name == 'dockerfile' || name.startsWith('dockerfile.')) {
    return const LanguageMeta(
      language: CodeLanguage.shell,
      label: 'Dockerfile',
      badge: 'DK',
      accentLight: Color(0xFF0284C7),
      accentDark: Color(0xFF38BDF8),
    );
  }
  if (name == 'justfile' || name == 'makefile') {
    return LanguageMeta(
      language: CodeLanguage.shell,
      label: name == 'justfile' ? 'Justfile' : 'Makefile',
      badge: 'MK',
      accentLight: const Color(0xFF475569),
      accentDark: const Color(0xFF94A3B8),
    );
  }

  return switch (ext) {
    'dart' => const LanguageMeta(
      language: CodeLanguage.dart,
      label: 'Dart',
      badge: 'DT',
      accentLight: Color(0xFF0284C7),
      accentDark: Color(0xFF38BDF8),
    ),
    'rs' => const LanguageMeta(
      language: CodeLanguage.rust,
      label: 'Rust',
      badge: 'RS',
      accentLight: Color(0xFFC2410C),
      accentDark: Color(0xFFFB923C),
    ),
    'ts' || 'tsx' => LanguageMeta(
      language: CodeLanguage.typescript,
      label: ext.toUpperCase(),
      badge: 'TS',
      accentLight: const Color(0xFF2563EB),
      accentDark: const Color(0xFF60A5FA),
    ),
    'js' || 'jsx' || 'mjs' || 'cjs' => const LanguageMeta(
      language: CodeLanguage.typescript,
      label: 'JavaScript',
      badge: 'JS',
      accentLight: Color(0xFFCA8A04),
      accentDark: Color(0xFFFACC15),
    ),
    'py' => const LanguageMeta(
      language: CodeLanguage.python,
      label: 'Python',
      badge: 'PY',
      accentLight: Color(0xFF0D9488),
      accentDark: Color(0xFF2DD4BF),
    ),
    'go' => const LanguageMeta(
      language: CodeLanguage.go,
      label: 'Go',
      badge: 'GO',
      accentLight: Color(0xFF0891B2),
      accentDark: Color(0xFF22D3EE),
    ),
    'c' || 'h' || 'cpp' || 'cc' || 'hpp' => LanguageMeta(
      language: CodeLanguage.cLike,
      label: ext.startsWith('c') && ext.length > 1 ? 'C++' : 'C',
      badge: 'C+',
      accentLight: const Color(0xFF4F46E5),
      accentDark: const Color(0xFF818CF8),
    ),
    'java' || 'kt' || 'kts' || 'swift' => LanguageMeta(
      language: CodeLanguage.jvmSwift,
      label: switch (ext) {
        'swift' => 'Swift',
        'java' => 'Java',
        _ => 'Kotlin',
      },
      badge: ext == 'swift' ? 'SW' : (ext == 'java' ? 'JV' : 'KT'),
      accentLight: const Color(0xFF9333EA),
      accentDark: const Color(0xFFC084FC),
    ),
    'json' || 'jsonl' || 'arb' => const LanguageMeta(
      language: CodeLanguage.json,
      label: 'JSON',
      badge: '{}',
      accentLight: Color(0xFFD97706),
      accentDark: Color(0xFFFBBF24),
    ),
    'yaml' || 'yml' => const LanguageMeta(
      language: CodeLanguage.yaml,
      label: 'YAML',
      badge: 'YM',
      accentLight: Color(0xFFDB2777),
      accentDark: Color(0xFFF472B6),
    ),
    'toml' || 'lock' => const LanguageMeta(
      language: CodeLanguage.toml,
      label: 'TOML',
      badge: 'TM',
      accentLight: Color(0xFF64748B),
      accentDark: Color(0xFF94A3B8),
    ),
    'sh' || 'bash' || 'zsh' => const LanguageMeta(
      language: CodeLanguage.shell,
      label: 'Shell',
      badge: 'SH',
      accentLight: Color(0xFF16A34A),
      accentDark: Color(0xFF4ADE80),
    ),
    'md' || 'markdown' => const LanguageMeta(
      language: CodeLanguage.markdown,
      label: 'Markdown',
      badge: 'MD',
      accentLight: Color(0xFF475569),
      accentDark: Color(0xFFCBD5E1),
    ),
    'html' || 'htm' || 'xml' || 'svg' => LanguageMeta(
      language: CodeLanguage.markup,
      label: ext.toUpperCase(),
      badge: '<>',
      accentLight: const Color(0xFFEA580C),
      accentDark: const Color(0xFFFB923C),
    ),
    'css' || 'scss' => const LanguageMeta(
      language: CodeLanguage.css,
      label: 'CSS',
      badge: 'CS',
      accentLight: Color(0xFF7C3AED),
      accentDark: Color(0xFFA78BFA),
    ),
    'sql' => const LanguageMeta(
      language: CodeLanguage.sql,
      label: 'SQL',
      badge: 'SQ',
      accentLight: Color(0xFF059669),
      accentDark: Color(0xFF34D399),
    ),
    _ => LanguageMeta(
      language: CodeLanguage.plain,
      label: ext.isEmpty ? 'Text' : ext.toUpperCase(),
      badge: ext.isEmpty
          ? 'TX'
          : ext.substring(0, ext.length >= 2 ? 2 : 1).toUpperCase(),
      accentLight: const Color(0xFF64748B),
      accentDark: const Color(0xFF94A3B8),
    ),
  };
}

class SyntaxPalette {
  final Color plain;
  final Color comment;
  final Color keyword;
  final Color string;
  final Color number;
  final Color type;
  final Color function;
  final Color annotation;
  final Color key;

  const SyntaxPalette({
    required this.plain,
    required this.comment,
    required this.keyword,
    required this.string,
    required this.number,
    required this.type,
    required this.function,
    required this.annotation,
    required this.key,
  });

  factory SyntaxPalette.forBrightness(Brightness brightness) {
    if (brightness == Brightness.dark) {
      return const SyntaxPalette(
        plain: Color(0xFFE6EDF3),
        comment: Color(0xFF8B949E),
        keyword: Color(0xFFFF7B72),
        string: Color(0xFFA5D6FF),
        number: Color(0xFF79C0FF),
        type: Color(0xFFFFA657),
        function: Color(0xFFD2A8FF),
        annotation: Color(0xFF7EE787),
        key: Color(0xFF79C0FF),
      );
    }
    return const SyntaxPalette(
      plain: Color(0xFF1F2328),
      comment: Color(0xFF6E7781),
      keyword: Color(0xFFCF222E),
      string: Color(0xFF0A3069),
      number: Color(0xFF0550AE),
      type: Color(0xFF953800),
      function: Color(0xFF8250DF),
      annotation: Color(0xFF116329),
      key: Color(0xFF0550AE),
    );
  }
}

class HighlightOverlay {
  final int start;
  final int end;
  final Color background;
  final Color? foreground;
  final FontWeight? fontWeight;

  const HighlightOverlay({
    required this.start,
    required this.end,
    required this.background,
    this.foreground,
    this.fontWeight,
  });
}

class CodeDocumentHighlighter {
  final CodeLanguage language;
  final List<String> lines;
  final List<bool> _startsInBlockComment;

  CodeDocumentHighlighter._({
    required this.language,
    required this.lines,
    required List<bool> startsInBlockComment,
  }) : _startsInBlockComment = startsInBlockComment;

  factory CodeDocumentHighlighter.forLines(String path, List<String> lines) {
    final lang = languageMetaForPath(path).language;
    final startsInComment = List<bool>.filled(lines.length, false);
    if (_supportsCBlockComments(lang)) {
      var inComment = false;
      for (var i = 0; i < lines.length; i++) {
        startsInComment[i] = inComment;
        inComment = _scanBlockCommentState(lines[i], inComment);
      }
    }
    return CodeDocumentHighlighter._(
      language: lang,
      lines: lines,
      startsInBlockComment: startsInComment,
    );
  }

  static bool _supportsCBlockComments(CodeLanguage lang) => switch (lang) {
    CodeLanguage.dart ||
    CodeLanguage.rust ||
    CodeLanguage.typescript ||
    CodeLanguage.go ||
    CodeLanguage.cLike ||
    CodeLanguage.jvmSwift ||
    CodeLanguage.css ||
    CodeLanguage.sql => true,
    _ => false,
  };

  static bool _scanBlockCommentState(String line, bool inBlock) {
    var i = 0;
    var inComment = inBlock;
    var quote = '';
    while (i < line.length) {
      if (inComment) {
        if (i + 1 < line.length && line[i] == '*' && line[i + 1] == '/') {
          inComment = false;
          i += 2;
          continue;
        }
        i++;
        continue;
      }
      final ch = line[i];
      if (quote.isNotEmpty) {
        if (ch == '\\' && i + 1 < line.length) {
          i += 2;
          continue;
        }
        if (ch == quote) {
          quote = '';
        }
        i++;
        continue;
      }
      if (ch == '"' || ch == '\'') {
        quote = ch;
        i++;
        continue;
      }
      if (i + 1 < line.length && line[i] == '/' && line[i + 1] == '/') {
        break;
      }
      if (i + 1 < line.length && line[i] == '/' && line[i + 1] == '*') {
        inComment = true;
        i += 2;
        continue;
      }
      i++;
    }
    return inComment;
  }

  List<TextSpan> highlightLine(
    int lineIndex,
    TextStyle baseStyle,
    SyntaxPalette palette, {
    List<HighlightOverlay> overlays = const [],
  }) {
    final text = lineIndex >= 0 && lineIndex < lines.length
        ? lines[lineIndex]
        : '';
    final inBlock = lineIndex >= 0 && lineIndex < _startsInBlockComment.length
        ? _startsInBlockComment[lineIndex]
        : false;
    final spans = _tokenizeLine(
      text,
      language: language,
      baseStyle: baseStyle,
      palette: palette,
      startsInBlockComment: inBlock,
    );
    if (overlays.isEmpty || text.isEmpty) return spans;
    return applyOverlaysToSpans(spans, text, overlays, baseStyle);
  }

  static List<TextSpan> highlightSingleLine(
    String text,
    CodeLanguage language,
    TextStyle baseStyle,
    SyntaxPalette palette, {
    List<HighlightOverlay> overlays = const [],
  }) {
    final spans = _tokenizeLine(
      text,
      language: language,
      baseStyle: baseStyle,
      palette: palette,
      startsInBlockComment: false,
    );
    if (overlays.isEmpty || text.isEmpty) return spans;
    return applyOverlaysToSpans(spans, text, overlays, baseStyle);
  }
}

List<TextSpan> applyOverlaysToSpans(
  List<TextSpan> baseSpans,
  String fullText,
  List<HighlightOverlay> overlays,
  TextStyle baseStyle,
) {
  if (overlays.isEmpty || fullText.isEmpty) return baseSpans;
  final boundaries = <int>{0, fullText.length};
  var cursor = 0;
  for (final s in baseSpans) {
    final len = s.text?.length ?? 0;
    cursor += len;
    if (cursor > 0 && cursor < fullText.length) {
      boundaries.add(cursor);
    }
  }
  for (final o in overlays) {
    final a = o.start.clamp(0, fullText.length);
    final b = o.end.clamp(0, fullText.length);
    if (a < b) {
      boundaries.add(a);
      boundaries.add(b);
    }
  }

  final pts = boundaries.toList()..sort();
  final spanRanges = <({int start, int end, TextStyle style})>[];
  cursor = 0;
  for (final s in baseSpans) {
    final len = s.text?.length ?? 0;
    if (len > 0) {
      spanRanges.add((
        start: cursor,
        end: cursor + len,
        style: s.style ?? baseStyle,
      ));
      cursor += len;
    }
  }

  final result = <TextSpan>[];
  var spanIdx = 0;
  for (var i = 0; i + 1 < pts.length; i++) {
    final a = pts[i];
    final b = pts[i + 1];
    if (a >= b) continue;
    while (spanIdx < spanRanges.length && spanRanges[spanIdx].end <= a) {
      spanIdx++;
    }
    var style = spanIdx < spanRanges.length
        ? spanRanges[spanIdx].style
        : baseStyle;

    for (final o in overlays) {
      if (o.start <= a && o.end >= b) {
        style = style.copyWith(
          backgroundColor: o.background,
          color: o.foreground ?? style.color,
          fontWeight: o.fontWeight ?? style.fontWeight,
        );
      }
    }
    result.add(TextSpan(text: fullText.substring(a, b), style: style));
  }
  return result;
}

List<TextSpan> _tokenizeLine(
  String line, {
  required CodeLanguage language,
  required TextStyle baseStyle,
  required SyntaxPalette palette,
  required bool startsInBlockComment,
}) {
  if (line.isEmpty) {
    return [
      TextSpan(
        text: '',
        style: baseStyle.copyWith(color: palette.plain),
      ),
    ];
  }

  if (language == CodeLanguage.plain) {
    return [
      TextSpan(
        text: line,
        style: baseStyle.copyWith(color: palette.plain),
      ),
    ];
  }

  if (language == CodeLanguage.markdown) {
    return _tokenizeMarkdownLine(line, baseStyle, palette);
  }

  final spans = <TextSpan>[];
  final keywords = _keywordsFor(language);
  var i = 0;
  var inBlock = startsInBlockComment;

  void addSpan(
    int start,
    int end,
    Color color, {
    FontStyle? fontStyle,
    FontWeight? fontWeight,
  }) {
    if (start >= end) return;
    spans.add(
      TextSpan(
        text: line.substring(start, end),
        style: baseStyle.copyWith(
          color: color,
          fontStyle: fontStyle,
          fontWeight: fontWeight,
        ),
      ),
    );
  }

  while (i < line.length) {
    if (inBlock) {
      final closeIdx = line.indexOf('*/', i);
      if (closeIdx == -1) {
        addSpan(i, line.length, palette.comment, fontStyle: FontStyle.italic);
        break;
      }
      addSpan(i, closeIdx + 2, palette.comment, fontStyle: FontStyle.italic);
      i = closeIdx + 2;
      inBlock = false;
      continue;
    }

    final ch = line[i];

    // Line comments
    if (_isLineCommentAt(line, i, language)) {
      addSpan(i, line.length, palette.comment, fontStyle: FontStyle.italic);
      break;
    }

    // Block comment start
    if (CodeDocumentHighlighter._supportsCBlockComments(language) &&
        i + 1 < line.length &&
        ch == '/' &&
        line[i + 1] == '*') {
      final closeIdx = line.indexOf('*/', i + 2);
      if (closeIdx == -1) {
        addSpan(i, line.length, palette.comment, fontStyle: FontStyle.italic);
        break;
      }
      addSpan(i, closeIdx + 2, palette.comment, fontStyle: FontStyle.italic);
      i = closeIdx + 2;
      continue;
    }

    // Annotations / Rust attributes / C preprocessor
    if (ch == '@' ||
        (language == CodeLanguage.rust &&
            ch == '#' &&
            i + 1 < line.length &&
            (line[i + 1] == '[' || line[i + 1] == '!')) ||
        (language == CodeLanguage.cLike && ch == '#')) {
      var j = i + 1;
      if (language == CodeLanguage.cLike && ch == '#') {
        while (j < line.length && _isIdentPart(line.codeUnitAt(j))) {
          j++;
        }
      } else {
        while (j < line.length &&
            (_isIdentPart(line.codeUnitAt(j)) || line[j] == '[')) {
          if (line[j] == '[') break;
          j++;
        }
      }
      addSpan(i, j, palette.annotation);
      i = j;
      continue;
    }

    // Strings
    if (ch == '"' ||
        ch == '\'' ||
        (ch == '`' && language == CodeLanguage.typescript)) {
      final start = i;
      i++;
      while (i < line.length) {
        if (line[i] == '\\' && i + 1 < line.length) {
          i += 2;
          continue;
        }
        if (line[i] == ch) {
          i++;
          break;
        }
        i++;
      }
      final isJsonKey =
          (language == CodeLanguage.json || language == CodeLanguage.yaml) &&
          _followedByColon(line, i);
      addSpan(start, i, isJsonKey ? palette.key : palette.string);
      continue;
    }

    // Numbers
    if (_isDigit(ch.codeUnitAt(0)) &&
        (i == 0 || !_isIdentPart(line.codeUnitAt(i - 1)))) {
      final start = i;
      i++;
      while (i < line.length &&
          (_isIdentPart(line.codeUnitAt(i)) || line[i] == '.')) {
        i++;
      }
      addSpan(start, i, palette.number);
      continue;
    }

    // Identifiers / keywords / types / function calls / YAML/TOML keys
    if (_isIdentStart(ch.codeUnitAt(0))) {
      final start = i;
      i++;
      while (i < line.length && _isIdentPart(line.codeUnitAt(i))) {
        i++;
      }
      final word = line.substring(start, i);
      final lower = word.toLowerCase();

      if ((language == CodeLanguage.yaml || language == CodeLanguage.toml) &&
          _followedByKeySep(line, i, language)) {
        addSpan(start, i, palette.key);
      } else if (keywords.contains(
        language == CodeLanguage.sql ? lower : word,
      )) {
        addSpan(start, i, palette.keyword, fontWeight: FontWeight.w500);
      } else if (_isUpperStart(word.codeUnitAt(0)) && word.length > 1) {
        addSpan(start, i, palette.type);
      } else if (_followedByParen(line, i)) {
        addSpan(start, i, palette.function);
      } else {
        addSpan(start, i, palette.plain);
      }
      continue;
    }

    // Punctuation / whitespace batch
    final start = i;
    i++;
    while (i < line.length) {
      final c = line[i];
      if (c == '"' ||
          c == '\'' ||
          c == '`' ||
          c == '@' ||
          c == '#' ||
          c == '/' ||
          c == '-' ||
          _isIdentStart(c.codeUnitAt(0)) ||
          _isDigit(c.codeUnitAt(0))) {
        break;
      }
      i++;
    }
    addSpan(start, i, palette.plain);
  }

  return spans;
}

List<TextSpan> _tokenizeMarkdownLine(
  String line,
  TextStyle baseStyle,
  SyntaxPalette palette,
) {
  final trimmed = line.trimLeft();
  if (trimmed.startsWith('#')) {
    return [
      TextSpan(
        text: line,
        style: baseStyle.copyWith(
          color: palette.keyword,
          fontWeight: FontWeight.w700,
        ),
      ),
    ];
  }
  if (trimmed.startsWith('```')) {
    return [
      TextSpan(
        text: line,
        style: baseStyle.copyWith(color: palette.comment),
      ),
    ];
  }
  if (trimmed.startsWith('>')) {
    return [
      TextSpan(
        text: line,
        style: baseStyle.copyWith(
          color: palette.comment,
          fontStyle: FontStyle.italic,
        ),
      ),
    ];
  }
  return [
    TextSpan(
      text: line,
      style: baseStyle.copyWith(color: palette.plain),
    ),
  ];
}

bool _isLineCommentAt(String line, int i, CodeLanguage language) {
  if (i + 1 < line.length && line[i] == '/' && line[i + 1] == '/') {
    return language != CodeLanguage.python &&
        language != CodeLanguage.yaml &&
        language != CodeLanguage.toml &&
        language != CodeLanguage.shell &&
        language != CodeLanguage.sql;
  }
  if (line[i] == '#') {
    return language == CodeLanguage.python ||
        language == CodeLanguage.yaml ||
        language == CodeLanguage.toml ||
        language == CodeLanguage.shell;
  }
  if (language == CodeLanguage.sql &&
      i + 1 < line.length &&
      line[i] == '-' &&
      line[i + 1] == '-') {
    return true;
  }
  return false;
}

bool _followedByColon(String line, int i) {
  var j = i;
  while (j < line.length && line[j] == ' ') {
    j++;
  }
  return j < line.length && line[j] == ':';
}

bool _followedByKeySep(String line, int i, CodeLanguage lang) {
  var j = i;
  while (j < line.length && line[j] == ' ') {
    j++;
  }
  if (j >= line.length) return false;
  return lang == CodeLanguage.yaml ? line[j] == ':' : line[j] == '=';
}

bool _followedByParen(String line, int i) {
  var j = i;
  while (j < line.length && line[j] == ' ') {
    j++;
  }
  return j < line.length && line[j] == '(';
}

bool _isDigit(int c) => c >= 48 && c <= 57;
bool _isUpperStart(int c) => c >= 65 && c <= 90;
bool _isIdentStart(int c) =>
    (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36;
bool _isIdentPart(int c) => _isIdentStart(c) || _isDigit(c);

Set<String> _keywordsFor(CodeLanguage language) => switch (language) {
  CodeLanguage.dart => _dartKeywords,
  CodeLanguage.rust => _rustKeywords,
  CodeLanguage.typescript => _tsKeywords,
  CodeLanguage.python => _pyKeywords,
  CodeLanguage.go => _goKeywords,
  CodeLanguage.cLike => _cKeywords,
  CodeLanguage.jvmSwift => _jvmSwiftKeywords,
  CodeLanguage.shell => _shKeywords,
  CodeLanguage.sql => _sqlKeywords,
  CodeLanguage.json ||
  CodeLanguage.yaml ||
  CodeLanguage.toml => const {'true', 'false', 'null'},
  _ => const {},
};

const _dartKeywords = {
  'abstract',
  'as',
  'assert',
  'async',
  'await',
  'base',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'covariant',
  'default',
  'deferred',
  'do',
  'dynamic',
  'else',
  'enum',
  'export',
  'extends',
  'extension',
  'external',
  'factory',
  'false',
  'final',
  'finally',
  'for',
  'Function',
  'get',
  'hide',
  'if',
  'implements',
  'import',
  'in',
  'interface',
  'is',
  'late',
  'library',
  'mixin',
  'new',
  'null',
  'on',
  'operator',
  'part',
  'required',
  'rethrow',
  'return',
  'sealed',
  'set',
  'show',
  'static',
  'super',
  'switch',
  'sync',
  'this',
  'throw',
  'true',
  'try',
  'typedef',
  'var',
  'void',
  'when',
  'while',
  'with',
  'yield',
};

const _rustKeywords = {
  'as',
  'async',
  'await',
  'break',
  'const',
  'continue',
  'crate',
  'dyn',
  'else',
  'enum',
  'extern',
  'false',
  'fn',
  'for',
  'if',
  'impl',
  'in',
  'let',
  'loop',
  'match',
  'mod',
  'move',
  'mut',
  'pub',
  'ref',
  'return',
  'self',
  'Self',
  'static',
  'struct',
  'super',
  'trait',
  'true',
  'type',
  'unsafe',
  'use',
  'where',
  'while',
};

const _tsKeywords = {
  'as',
  'async',
  'await',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'debugger',
  'default',
  'delete',
  'do',
  'else',
  'enum',
  'export',
  'extends',
  'false',
  'finally',
  'for',
  'from',
  'function',
  'if',
  'implements',
  'import',
  'in',
  'instanceof',
  'interface',
  'let',
  'new',
  'null',
  'of',
  'package',
  'private',
  'protected',
  'public',
  'readonly',
  'return',
  'static',
  'super',
  'switch',
  'this',
  'throw',
  'true',
  'try',
  'type',
  'typeof',
  'undefined',
  'var',
  'void',
  'while',
  'with',
  'yield',
};

const _pyKeywords = {
  'and',
  'as',
  'assert',
  'async',
  'await',
  'break',
  'class',
  'continue',
  'def',
  'del',
  'elif',
  'else',
  'except',
  'False',
  'finally',
  'for',
  'from',
  'global',
  'if',
  'import',
  'in',
  'is',
  'lambda',
  'None',
  'nonlocal',
  'not',
  'or',
  'pass',
  'raise',
  'return',
  'True',
  'try',
  'while',
  'with',
  'yield',
};

const _goKeywords = {
  'break',
  'case',
  'chan',
  'const',
  'continue',
  'default',
  'defer',
  'else',
  'fallthrough',
  'false',
  'for',
  'func',
  'go',
  'goto',
  'if',
  'import',
  'interface',
  'map',
  'nil',
  'package',
  'range',
  'return',
  'select',
  'struct',
  'switch',
  'true',
  'type',
  'var',
};

const _cKeywords = {
  'auto',
  'bool',
  'break',
  'case',
  'char',
  'class',
  'const',
  'constexpr',
  'continue',
  'default',
  'delete',
  'do',
  'double',
  'else',
  'enum',
  'explicit',
  'extern',
  'false',
  'float',
  'for',
  'if',
  'inline',
  'int',
  'long',
  'namespace',
  'new',
  'nullptr',
  'operator',
  'override',
  'private',
  'protected',
  'public',
  'return',
  'short',
  'signed',
  'sizeof',
  'static',
  'struct',
  'switch',
  'template',
  'this',
  'throw',
  'true',
  'typedef',
  'typename',
  'unsigned',
  'using',
  'virtual',
  'void',
  'volatile',
  'while',
};

const _jvmSwiftKeywords = {
  'abstract',
  'actor',
  'as',
  'async',
  'await',
  'break',
  'case',
  'catch',
  'class',
  'companion',
  'const',
  'continue',
  'data',
  'default',
  'defer',
  'do',
  'else',
  'enum',
  'extends',
  'extension',
  'false',
  'final',
  'finally',
  'for',
  'fun',
  'func',
  'guard',
  'if',
  'implements',
  'import',
  'in',
  'init',
  'interface',
  'internal',
  'is',
  'let',
  'new',
  'nil',
  'null',
  'object',
  'open',
  'override',
  'package',
  'private',
  'protected',
  'protocol',
  'public',
  'return',
  'sealed',
  'self',
  'static',
  'struct',
  'super',
  'suspend',
  'switch',
  'this',
  'throw',
  'throws',
  'true',
  'try',
  'typealias',
  'val',
  'var',
  'void',
  'when',
  'where',
  'while',
};

const _shKeywords = {
  'case',
  'do',
  'done',
  'elif',
  'else',
  'esac',
  'export',
  'fi',
  'for',
  'function',
  'if',
  'in',
  'local',
  'readonly',
  'return',
  'then',
  'until',
  'while',
  'true',
  'false',
};

const _sqlKeywords = {
  'add',
  'all',
  'alter',
  'and',
  'as',
  'asc',
  'between',
  'by',
  'case',
  'create',
  'delete',
  'desc',
  'distinct',
  'drop',
  'else',
  'end',
  'exists',
  'from',
  'group',
  'having',
  'in',
  'index',
  'inner',
  'insert',
  'into',
  'is',
  'join',
  'left',
  'like',
  'limit',
  'not',
  'null',
  'offset',
  'on',
  'or',
  'order',
  'outer',
  'primary',
  'right',
  'select',
  'set',
  'table',
  'then',
  'union',
  'update',
  'values',
  'when',
  'where',
};
