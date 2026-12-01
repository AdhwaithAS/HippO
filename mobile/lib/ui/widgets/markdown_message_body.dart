import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../theme/hippo_theme.dart';

class MarkdownMessageBody extends StatefulWidget {
  final String text;
  final ValueChanged<String> onLinkTap;

  const MarkdownMessageBody({
    super.key,
    required this.text,
    required this.onLinkTap,
  });

  @override
  State<MarkdownMessageBody> createState() => _MarkdownMessageBodyState();
}

class _MarkdownMessageBodyState extends State<MarkdownMessageBody> {
  static final _headingRe = RegExp(r'^(#{1,3})\s+(.*)$');
  static final _numRe = RegExp(r'^(\d+\.)\s+(.*)$');

  String _cachedText = '';
  int _stableOffset = 0;
  List<_MdBlock> _stableBlocks = const [];
  List<_MdBlock> _cachedBlocks = const [];

  // Reuse identical `_MdBlockView` widget instances for unchanged blocks.
  // Flutter's Element.updateChild short-circuits when the widget is identical,
  // so a streaming append only rebuilds the tail instead of every block.
  final List<Widget> _blockWidgets = <Widget>[];
  final List<_MdBlock> _blockWidgetBlocks = <_MdBlock>[];
  final List<_MdBlock?> _blockWidgetPrev = <_MdBlock?>[];
  TextStyle? _blockWidgetStyle;
  ValueChanged<String>? _blockWidgetOnLinkTap;

  void _handleLinkTap(String url) => widget.onLinkTap(url);

  @override
  void initState() {
    super.initState();
    _syncBlocks();
  }

  @override
  void didUpdateWidget(covariant MarkdownMessageBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.text != oldWidget.text) {
      _syncBlocks();
    }
  }

  void _syncBlocks() {
    final raw = widget.text.replaceAll('\r\n', '\n');
    if (raw == _cachedText) return;

    // If pure append during streaming, reuse already-completed prefix blocks before _stableOffset.
    if (_stableOffset > 0 &&
        raw.length >= _cachedText.length &&
        raw.startsWith(_cachedText)) {
      final tail = raw.substring(_stableOffset);
      final (tailStableOffset, tailStable, tailBlocks) = _parseIncremental(
        tail,
      );
      if (tailStableOffset > 0) {
        _stableBlocks = [..._stableBlocks, ...tailStable];
        _stableOffset += tailStableOffset;
      }
      _cachedBlocks = [..._stableBlocks, ...tailBlocks.skip(tailStable.length)];
    } else {
      final (stableOff, stable, all) = _parseIncremental(raw);
      _stableOffset = stableOff;
      _stableBlocks = stable;
      _cachedBlocks = all;
    }
    _cachedText = raw;
  }

  (int stableOffset, List<_MdBlock> stableBlocks, List<_MdBlock> allBlocks)
  _parseIncremental(String raw) {
    final lines = raw.split('\n');
    final blocks = <_MdBlock>[];
    final blockEndOffsets = <int>[];
    final paraBuf = <String>[];

    // Track exact char offset of each line end so we can freeze closed blocks cleanly.
    final lineEnds = List<int>.filled(lines.length, 0);
    var pos = 0;
    for (var k = 0; k < lines.length; k++) {
      pos += lines[k].length;
      if (k + 1 < lines.length) pos += 1; // '\n'
      lineEnds[k] = pos;
    }

    void pushBlock(_MdBlock b, int endCharOffset) {
      blocks.add(b);
      blockEndOffsets.add(endCharOffset);
    }

    void flushPara(int endCharOffset) {
      if (paraBuf.isEmpty) return;
      pushBlock(_MdBlock.paragraph(paraBuf.join('\n')), endCharOffset);
      paraBuf.clear();
    }

    var i = 0;
    while (i < lines.length) {
      final line = lines[i];
      final trimmed = line.trimLeft();

      if (trimmed.startsWith('```')) {
        flushPara(i > 0 ? lineEnds[i - 1] : 0);
        final lang = trimmed.substring(3).trim();
        final codeLines = <String>[];
        i++;
        while (i < lines.length && !lines[i].trimLeft().startsWith('```')) {
          codeLines.add(lines[i]);
          i++;
        }
        final closed = i < lines.length;
        final endOff = closed ? lineEnds[i] : raw.length;
        if (closed) i++;
        pushBlock(_MdBlock.code(codeLines.join('\n'), lang), endOff);
        continue;
      }

      if (trimmed.isEmpty) {
        flushPara(lineEnds[i]);
        i++;
        continue;
      }

      final headingMatch = _headingRe.firstMatch(trimmed);
      if (headingMatch != null) {
        flushPara(i > 0 ? lineEnds[i - 1] : 0);
        pushBlock(
          _MdBlock.heading(
            headingMatch.group(2)!,
            headingMatch.group(1)!.length,
          ),
          lineEnds[i],
        );
        i++;
        continue;
      }

      if (trimmed.startsWith('- ') || trimmed.startsWith('* ')) {
        flushPara(i > 0 ? lineEnds[i - 1] : 0);
        pushBlock(_MdBlock.listItem('•', trimmed.substring(2)), lineEnds[i]);
        i++;
        continue;
      }

      final numMatch = _numRe.firstMatch(trimmed);
      if (numMatch != null) {
        flushPara(i > 0 ? lineEnds[i - 1] : 0);
        pushBlock(
          _MdBlock.listItem(numMatch.group(1)!, numMatch.group(2)!),
          lineEnds[i],
        );
        i++;
        continue;
      }

      paraBuf.add(line);
      i++;
    }
    flushPara(raw.length);

    if (blocks.length <= 1) {
      return (0, const [], blocks);
    }
    final stableCount = blocks.length - 1;
    return (
      blockEndOffsets[stableCount - 1],
      blocks.sublist(0, stableCount),
      blocks,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bodyStyle =
        theme.textTheme.bodyMedium?.copyWith(height: 1.55) ??
        const TextStyle(fontSize: 14, height: 1.55);
    final blocks = _cachedBlocks;

    final children = <Widget>[];
    if (_blockWidgets.length > blocks.length) {
      _blockWidgets.removeRange(blocks.length, _blockWidgets.length);
      _blockWidgetBlocks.removeRange(blocks.length, _blockWidgetBlocks.length);
      _blockWidgetPrev.removeRange(blocks.length, _blockWidgetPrev.length);
    }
    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      final prev = i > 0 ? blocks[i - 1] : null;
      final reusable =
          i < _blockWidgets.length &&
          identical(_blockWidgetBlocks[i], block) &&
          identical(_blockWidgetPrev[i], prev) &&
          identical(_blockWidgetOnLinkTap, widget.onLinkTap) &&
          _blockWidgetStyle == bodyStyle;
      if (reusable) {
        children.add(_blockWidgets[i]);
        continue;
      }
      final gap = i == 0
          ? 0.0
          : (block.isListItem && prev != null && prev.isListItem ? 4.0 : 10.0);
      final widget_ = Padding(
        padding: EdgeInsets.only(top: gap),
        child: _MdBlockView(
          key: ValueKey('blk_$i'),
          block: block,
          bodyStyle: bodyStyle,
          onLinkTap: _handleLinkTap,
        ),
      );
      if (i < _blockWidgets.length) {
        _blockWidgets[i] = widget_;
        _blockWidgetBlocks[i] = block;
        _blockWidgetPrev[i] = prev;
      } else {
        _blockWidgets.add(widget_);
        _blockWidgetBlocks.add(block);
        _blockWidgetPrev.add(prev);
      }
      children.add(widget_);
    }
    _blockWidgetStyle = bodyStyle;
    _blockWidgetOnLinkTap = widget.onLinkTap;

    return SelectionArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

class _MdBlockView extends StatefulWidget {
  final _MdBlock block;
  final TextStyle bodyStyle;
  final ValueChanged<String> onLinkTap;

  const _MdBlockView({
    super.key,
    required this.block,
    required this.bodyStyle,
    required this.onLinkTap,
  });

  @override
  State<_MdBlockView> createState() => _MdBlockViewState();
}

class _MdBlockViewState extends State<_MdBlockView> {
  final List<TapGestureRecognizer> _recognizers = [];
  List<InlineSpan>? _cachedSpans;
  _MdBlock? _builtBlock;
  TextStyle? _builtStyle;
  Brightness? _builtBrightness;
  Color? _builtPrimary;

  @override
  void dispose() {
    _clearRecognizers();
    super.dispose();
  }

  void _clearRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  TapGestureRecognizer _makeRecognizer(String target) {
    final rec = TapGestureRecognizer()..onTap = () => widget.onLinkTap(target);
    _recognizers.add(rec);
    return rec;
  }

  List<InlineSpan> _getOrParseInline(TextStyle style, ThemeData theme) {
    if (_cachedSpans != null &&
        _builtBlock == widget.block &&
        _builtStyle == style &&
        _builtBrightness == theme.brightness &&
        _builtPrimary == theme.colorScheme.primary) {
      return _cachedSpans!;
    }
    _clearRecognizers();
    final spans = _parseInline(widget.block.text, style, theme);
    _cachedSpans = spans;
    _builtBlock = widget.block;
    _builtStyle = style;
    _builtBrightness = theme.brightness;
    _builtPrimary = theme.colorScheme.primary;
    return spans;
  }

  List<InlineSpan> _parseInline(
    String input,
    TextStyle baseStyle,
    ThemeData theme,
  ) {
    final spans = <InlineSpan>[];
    var i = 0;
    final buf = StringBuffer();

    void flushBuf() {
      if (buf.isNotEmpty) {
        spans.add(TextSpan(text: buf.toString(), style: baseStyle));
        buf.clear();
      }
    }

    while (i < input.length) {
      if (input[i] == '[') {
        final closeBracket = input.indexOf(']', i + 1);
        if (closeBracket != -1 &&
            closeBracket + 1 < input.length &&
            input[closeBracket + 1] == '(') {
          var depth = 1;
          var j = closeBracket + 2;
          while (j < input.length && depth > 0) {
            if (input[j] == '(') {
              depth++;
            } else if (input[j] == ')') {
              depth--;
            }
            if (depth > 0) j++;
          }
          if (depth == 0) {
            final label = input.substring(i + 1, closeBracket);
            final target = input.substring(closeBracket + 2, j).trim();
            final isWebUrl =
                target.startsWith('http://') || target.startsWith('https://');
            flushBuf();
            if (isWebUrl) {
              spans.add(
                TextSpan(
                  text: label,
                  style: baseStyle.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.w600,
                    decoration: TextDecoration.underline,
                    decorationColor: theme.colorScheme.primary.withValues(
                      alpha: 0.55,
                    ),
                  ),
                  recognizer: _makeRecognizer(target),
                ),
              );
            } else {
              spans.add(
                WidgetSpan(
                  alignment: PlaceholderAlignment.middle,
                  child: Material(
                    color: theme.colorScheme.primary.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(6),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => widget.onLinkTap(target),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.description_outlined,
                              size: 13,
                              color: theme.colorScheme.primary,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              label,
                              style: baseStyle.copyWith(
                                color: theme.colorScheme.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              );
            }
            i = j + 1;
            continue;
          }
        }
      }

      if (input[i] == '`') {
        final endTick = input.indexOf('`', i + 1);
        if (endTick != -1) {
          flushBuf();
          spans.add(
            TextSpan(
              text: ' ${input.substring(i + 1, endTick)} ',
              style: baseStyle.copyWith(
                fontFamily: 'monospace',
                fontSize: (baseStyle.fontSize ?? 14) - 1,
                backgroundColor: theme.colorScheme.onSurface.withValues(
                  alpha: 0.08,
                ),
              ),
            ),
          );
          i = endTick + 1;
          continue;
        }
      }

      if (input.startsWith('**', i)) {
        final endBold = input.indexOf('**', i + 2);
        if (endBold != -1) {
          flushBuf();
          spans.addAll(
            _parseInline(
              input.substring(i + 2, endBold),
              baseStyle.copyWith(fontWeight: FontWeight.w700),
              theme,
            ),
          );
          i = endBold + 2;
          continue;
        }
      }

      if (input[i] == '*' &&
          i + 1 < input.length &&
          input[i + 1] != ' ' &&
          input[i + 1] != '*') {
        final endItalic = input.indexOf('*', i + 1);
        if (endItalic != -1 && endItalic > i + 1) {
          flushBuf();
          spans.addAll(
            _parseInline(
              input.substring(i + 1, endItalic),
              baseStyle.copyWith(fontStyle: FontStyle.italic),
              theme,
            ),
          );
          i = endItalic + 1;
          continue;
        }
      }

      buf.write(input[i]);
      i++;
    }
    flushBuf();
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final b = widget.block;
    final bodyStyle = widget.bodyStyle;

    if (b.kind == _MdBlockKind.code) {
      return Container(
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: theme.dividerColor),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 6, 4),
              child: Row(
                children: [
                  Text(
                    b.lang.isEmpty ? 'code' : b.lang,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.copy_outlined, size: 15),
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    padding: EdgeInsets.zero,
                    tooltip: 'Copy code',
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: b.text));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Copied code')),
                      );
                    },
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: theme.dividerColor),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(12),
              child: SelectableText(
                b.text,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12.5,
                  height: 1.45,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (b.kind == _MdBlockKind.heading) {
      final style =
          (b.headingLevel == 1
                  ? theme.textTheme.titleMedium
                  : theme.textTheme.titleSmall)
              ?.copyWith(fontWeight: FontWeight.w700, height: 1.4) ??
          bodyStyle.copyWith(fontWeight: FontWeight.w700);
      return Text.rich(TextSpan(children: _getOrParseInline(style, theme)));
    }

    if (b.kind == _MdBlockKind.listItem) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: HippoSpacing.s8),
            child: Text(
              b.marker,
              style: bodyStyle.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          Expanded(
            child: Text.rich(
              TextSpan(children: _getOrParseInline(bodyStyle, theme)),
            ),
          ),
        ],
      );
    }

    return Text.rich(TextSpan(children: _getOrParseInline(bodyStyle, theme)));
  }
}

enum _MdBlockKind { paragraph, heading, listItem, code }

class _MdBlock {
  final _MdBlockKind kind;
  final String text;
  final String marker;
  final String lang;
  final int headingLevel;

  bool get isListItem => kind == _MdBlockKind.listItem;

  const _MdBlock._({
    required this.kind,
    required this.text,
    this.marker = '',
    this.lang = '',
    this.headingLevel = 0,
  });

  factory _MdBlock.paragraph(String text) =>
      _MdBlock._(kind: _MdBlockKind.paragraph, text: text);

  factory _MdBlock.heading(String text, int level) =>
      _MdBlock._(kind: _MdBlockKind.heading, text: text, headingLevel: level);

  factory _MdBlock.listItem(String marker, String text) =>
      _MdBlock._(kind: _MdBlockKind.listItem, text: text, marker: marker);

  factory _MdBlock.code(String text, String lang) =>
      _MdBlock._(kind: _MdBlockKind.code, text: text, lang: lang);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _MdBlock &&
          kind == other.kind &&
          text == other.text &&
          marker == other.marker &&
          lang == other.lang &&
          headingLevel == other.headingLevel;

  @override
  int get hashCode => Object.hash(kind, text, marker, lang, headingLevel);
}
