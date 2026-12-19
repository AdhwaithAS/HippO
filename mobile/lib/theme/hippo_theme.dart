import 'package:flutter/material.dart';

/// Strict 8px spatial scale used across all padding, gaps, and margins.
class HippoSpacing {
  static const double s8 = 8;
  static const double s16 = 16;
  static const double s24 = 24;
  static const double s32 = 32;

  static const EdgeInsets p8 = EdgeInsets.all(s8);
  static const EdgeInsets p16 = EdgeInsets.all(s16);
  static const EdgeInsets p24 = EdgeInsets.all(s24);
}

enum HippoAccentTheme {
  slateTeal('Slate Teal', Color(0xFF0D9488), Color(0xFF2DD4BF)),
  monochrome('Monochrome', Color(0xFF18181B), Color(0xFFF4F4F5)),
  cobalt('Cobalt', Color(0xFF2563EB), Color(0xFF60A5FA)),
  amber('Amber', Color(0xFFD97706), Color(0xFFFBBF24));

  final String label;
  final Color lightAccent;
  final Color darkAccent;
  const HippoAccentTheme(this.label, this.lightAccent, this.darkAccent);

  static HippoAccentTheme fromKey(String? key) {
    return HippoAccentTheme.values.firstWhere(
      (t) => t.name == key,
      orElse: () => HippoAccentTheme.monochrome,
    );
  }
}

class HippoTheme {
  static const String fontFamily = 'Manrope';

  static ThemeData build({
    required Brightness brightness,
    required HippoAccentTheme accent,
  }) {
    final isDark = brightness == Brightness.dark;
    final primary = isDark ? accent.darkAccent : accent.lightAccent;
    final bg = isDark ? const Color(0xFF09090B) : const Color(0xFFFFFFFF);
    final surface = isDark ? const Color(0xFF111114) : const Color(0xFFF8FAFC);
    final border = isDark ? const Color(0xFF27272A) : const Color(0xFFE2E8F0);
    final onBg = isDark ? const Color(0xFFFAFAFA) : const Color(0xFF09090B);
    final muted = isDark ? const Color(0xFFA1A1AA) : const Color(0xFF64748B);
    final onPrimary = isDark
        ? (accent == HippoAccentTheme.monochrome ? Colors.black : Colors.black)
        : Colors.white;

    final scheme = ColorScheme(
      brightness: brightness,
      primary: primary,
      onPrimary: onPrimary,
      secondary: primary,
      onSecondary: onPrimary,
      error: isDark ? const Color(0xFFF87171) : const Color(0xFFDC2626),
      onError: Colors.white,
      surface: surface,
      onSurface: onBg,
      outline: border,
    );

    final baseTextTheme = ThemeData(
      brightness: brightness,
      fontFamily: fontFamily,
    ).textTheme;

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      fontFamily: fontFamily,
      colorScheme: scheme,
      scaffoldBackgroundColor: bg,
      dividerColor: border,
      appBarTheme: AppBarTheme(
        backgroundColor: bg,
        foregroundColor: onBg,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleSpacing: HippoSpacing.s16,
      ),
      cardTheme: CardThemeData(
        color: surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: border, width: 1),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surface,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: HippoSpacing.s16,
          vertical: HippoSpacing.s16,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: primary, width: 1.5),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: bg,
        indicatorColor: primary.withValues(alpha: 0.14),
        elevation: 0,
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        iconTheme: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return IconThemeData(color: primary, size: 22);
          }
          return IconThemeData(color: muted, size: 22);
        }),
      ),
      textTheme: baseTextTheme.apply(
        fontFamily: fontFamily,
        bodyColor: onBg,
        displayColor: onBg,
      ),
      primaryTextTheme: baseTextTheme.apply(
        fontFamily: fontFamily,
        bodyColor: onBg,
        displayColor: onBg,
      ),
    );
  }
}
