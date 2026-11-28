import 'package:flutter/material.dart';

class AdapterLogo extends StatelessWidget {
  final String adapterId;
  final double size;

  const AdapterLogo({super.key, required this.adapterId, this.size = 24});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final baseId = adapterId.split(':').first.trim().toLowerCase();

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

    final IconData iconData = switch (baseId) {
      'claude' => Icons.auto_awesome,
      'codex' => Icons.terminal,
      _ => Icons.smart_toy_outlined,
    };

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
