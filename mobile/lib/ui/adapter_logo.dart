import 'package:flutter/material.dart';

class AdapterLogo extends StatelessWidget {
  final String adapterId;
  final double size;

  const AdapterLogo({super.key, required this.adapterId, this.size = 24});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rawLower = adapterId.trim().toLowerCase();
    final baseId = rawLower.split(':').first.trim();

    if (rawLower.startsWith('opencode:')) {
      final sub = rawLower.substring('opencode:'.length);
      final subProv = sub.split('/').first.trim();
      if (subProv == 'google' || sub.contains('gemini')) {
        return ClipRRect(
          borderRadius: BorderRadius.circular(size * 0.25),
          child: Image.asset(
            'assets/antigravity-logo.png',
            width: size,
            height: size,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) =>
                _iconBadge(theme, Icons.auto_awesome_mosaic_outlined, size),
          ),
        );
      }
      if (subProv == 'anthropic' || sub.contains('claude')) {
        return _assetBadge(
          theme,
          'assets/claude-logo.png',
          Icons.auto_awesome,
          size,
        );
      }
      if (subProv == 'openai' || sub.contains('gpt') || sub.contains('codex')) {
        return _assetBadge(
          theme,
          'assets/codex-logo.png',
          Icons.terminal,
          size,
        );
      }
      if (subProv == 'deepseek' || sub.contains('deepseek')) {
        return _assetBadge(
          theme,
          'assets/deepseek-logo.png',
          Icons.psychology_outlined,
          size,
        );
      }
      if (subProv != 'opencode' && subProv.isNotEmpty) {
        return _iconBadge(theme, Icons.hub_outlined, size);
      }
      return _openCodeBadge(theme, size);
    }

    if (baseId == 'agy' ||
        baseId == 'antigravity' ||
        baseId.startsWith('agy_') ||
        baseId.startsWith('antigravity')) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(size * 0.25),
        child: Image.asset(
          'assets/antigravity-logo.png',
          width: size,
          height: size,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(size * 0.25),
            ),
            child: Icon(
              Icons.rocket_launch_outlined,
              size: size * 0.62,
              color: theme.colorScheme.primary,
            ),
          ),
        ),
      );
    }

    if (baseId == 'opencode' ||
        baseId == 'open-code' ||
        baseId == 'open_code') {
      return _openCodeBadge(theme, size);
    }

    if (baseId == 'deepseek') {
      return _assetBadge(
        theme,
        'assets/deepseek-logo.png',
        Icons.psychology_outlined,
        size,
      );
    }

    if (baseId == 'claude') {
      return _assetBadge(
        theme,
        'assets/claude-logo.png',
        Icons.auto_awesome,
        size,
      );
    }

    if (baseId == 'claude-desktop') {
      return _claudeDesktopBadge(theme, size);
    }

    if (baseId == 'codex') {
      return _assetBadge(theme, 'assets/codex-logo.png', Icons.terminal, size);
    }

    return _iconBadge(theme, Icons.smart_toy_outlined, size);
  }

  Widget _openCodeBadge(ThemeData theme, double size) {
    final asset = theme.brightness == Brightness.dark
        ? 'assets/opencode-logo-light.png'
        : 'assets/opencode-logo-dark.png';
    return ClipRRect(
      borderRadius: BorderRadius.circular(size * 0.25),
      child: Image.asset(
        asset,
        width: size,
        height: size,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(size * 0.28),
          ),
          child: CustomPaint(
            size: Size.square(size),
            painter: _OpenCodeLogoPainter(color: theme.colorScheme.primary),
          ),
        ),
      ),
    );
  }

  Widget _claudeDesktopBadge(ThemeData theme, double size) {
    final badgeSize = (size * 0.44).clamp(10.0, 20.0);
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          _assetBadge(
            theme,
            'assets/claude-logo.png',
            Icons.auto_awesome,
            size,
          ),
          Positioned(
            right: -1.5,
            bottom: -1.5,
            child: Container(
              width: badgeSize,
              height: badgeSize,
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                shape: BoxShape.circle,
                border: Border.all(
                  color: theme.colorScheme.outlineVariant,
                  width: 1,
                ),
              ),
              child: Icon(
                Icons.desktop_windows_rounded,
                size: badgeSize * 0.65,
                color: theme.colorScheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _assetBadge(
    ThemeData theme,
    String assetPath,
    IconData fallbackIcon,
    double size,
  ) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(size * 0.25),
      child: Image.asset(
        assetPath,
        width: size,
        height: size,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => _iconBadge(theme, fallbackIcon, size),
      ),
    );
  }

  Widget _iconBadge(ThemeData theme, IconData iconData, double size) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: theme.colorScheme.primary.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(size * 0.28),
      ),
      child: Icon(
        iconData,
        size: size * 0.58,
        color: theme.colorScheme.primary,
      ),
    );
  }
}

class _OpenCodeLogoPainter extends CustomPainter {
  final Color color;

  const _OpenCodeLogoPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = (s * 0.11).clamp(1.6, 3.0)
      ..strokeJoin = StrokeJoin.miter;

    final outerInset = s * 0.22;
    final outerRect = Rect.fromLTWH(
      outerInset,
      outerInset,
      s - outerInset * 2,
      s - outerInset * 2,
    );
    canvas.drawRect(outerRect, stroke);

    final innerInset = s * 0.37;
    final innerFill = Paint()
      ..color = color.withValues(alpha: 0.85)
      ..style = PaintingStyle.fill;
    final innerRect = Rect.fromLTWH(
      innerInset,
      innerInset,
      s - innerInset * 2,
      s - innerInset * 2,
    );
    canvas.drawRect(innerRect, innerFill);
  }

  @override
  bool shouldRepaint(covariant _OpenCodeLogoPainter oldDelegate) =>
      oldDelegate.color != color;
}
