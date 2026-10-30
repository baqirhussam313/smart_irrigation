import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

/// Design tokens (see CLAUDE.md). Dark mode only.
abstract final class AppColors {
  static const Color accent = Color(0xFF39FF14);
  static const Color card = Color(0xFF1E1E1E);
  static const Color background = Color(0xFF121212);
  static const Color cardHigh = Color(0xFF2A2A2A);
  static const Color outline = Color(0xFF3A3A3A);
  static const Color textPrimary = Color(0xFFF2F2F2);
  static const Color textSecondary = Color(0xFFA8A8A8);
  static const Color textMuted = Color(0xFF6E6E6E);
  static const Color danger = Color(0xFFFF4D4D);
  static const Color warning = Color(0xFFFFB020);
  static const Color water = Color(0xFF00E5C8);
  static const Color gap = Color(0xFFB388FF); // land that no sprinkler or drip line reaches (an estimate)
  static const Color onAccent = Color(0xFF0A0A0A);
}

abstract final class AppDecorations {
  static const BorderRadius radius = BorderRadius.all(Radius.circular(20));
  static const BorderRadius radiusSmall = BorderRadius.all(Radius.circular(12));

  /// Subtle neon glow used on active states.
  static List<BoxShadow> glow([Color color = AppColors.accent, double strength = 1]) => [
        BoxShadow(color: color.withValues(alpha: 0.28 * strength), blurRadius: 18, spreadRadius: 0.5),
        BoxShadow(color: color.withValues(alpha: 0.12 * strength), blurRadius: 36, spreadRadius: 2),
      ];

  static BoxDecoration card({bool active = false, Color glowColor = AppColors.accent}) => BoxDecoration(
        color: AppColors.card,
        borderRadius: radius,
        border: Border.all(
          color: active ? glowColor.withValues(alpha: 0.75) : AppColors.outline.withValues(alpha: 0.6),
          width: active ? 1.4 : 1,
        ),
        boxShadow: active ? glow(glowColor) : null,
      );
}

abstract final class AppTheme {
  /// Applies Tajawal to every text style. google_fonts loads the matching
  /// weight from the bundled assets/fonts/Tajawal-*.ttf files (no network).
  static TextTheme _tajawal(TextTheme t) {
    TextStyle? f(TextStyle? s) => s == null ? null : GoogleFonts.tajawal(textStyle: s);
    return t.copyWith(
      displayLarge: f(t.displayLarge),
      displayMedium: f(t.displayMedium),
      displaySmall: f(t.displaySmall),
      headlineLarge: f(t.headlineLarge),
      headlineMedium: f(t.headlineMedium),
      headlineSmall: f(t.headlineSmall),
      titleLarge: f(t.titleLarge),
      titleMedium: f(t.titleMedium),
      titleSmall: f(t.titleSmall),
      bodyLarge: f(t.bodyLarge),
      bodyMedium: f(t.bodyMedium),
      bodySmall: f(t.bodySmall),
      labelLarge: f(t.labelLarge),
      labelMedium: f(t.labelMedium),
      labelSmall: f(t.labelSmall),
    );
  }

  static ThemeData dark({bool useGoogleFonts = true}) {
    const scheme = ColorScheme(
      brightness: Brightness.dark,
      primary: AppColors.accent,
      onPrimary: AppColors.onAccent,
      primaryContainer: Color(0xFF173D10),
      onPrimaryContainer: AppColors.accent,
      secondary: AppColors.accent,
      onSecondary: AppColors.onAccent,
      secondaryContainer: Color(0xFF1F3A1A),
      onSecondaryContainer: AppColors.accent,
      tertiary: AppColors.water,
      onTertiary: AppColors.onAccent,
      tertiaryContainer: Color(0xFF0F3A35),
      onTertiaryContainer: AppColors.water,
      error: AppColors.danger,
      onError: AppColors.onAccent,
      errorContainer: Color(0xFF3D1414),
      onErrorContainer: AppColors.danger,
      surface: AppColors.card,
      onSurface: AppColors.textPrimary,
      onSurfaceVariant: AppColors.textSecondary,
      surfaceDim: AppColors.background,
      surfaceBright: AppColors.cardHigh,
      surfaceContainerLowest: AppColors.background,
      surfaceContainerLow: Color(0xFF181818),
      surfaceContainer: AppColors.card,
      surfaceContainerHigh: Color(0xFF242424),
      surfaceContainerHighest: AppColors.cardHigh,
      outline: AppColors.outline,
      outlineVariant: Color(0xFF2C2C2C),
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: AppColors.textPrimary,
      onInverseSurface: AppColors.background,
      inversePrimary: Color(0xFF1B7F12),
      surfaceTint: Colors.transparent,
    );

    final base = ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: scheme,
      scaffoldBackgroundColor: AppColors.background,
      canvasColor: AppColors.background,
      splashColor: AppColors.accent.withValues(alpha: 0.08),
      highlightColor: AppColors.accent.withValues(alpha: 0.05),
    );
    final textTheme = useGoogleFonts ? _tajawal(base.textTheme) : base.textTheme;
    final fontFamily = useGoogleFonts ? GoogleFonts.tajawal().fontFamily : null;

    WidgetStateProperty<Color?> selected(Color on, Color off) =>
        WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return off.withValues(alpha: 0.4);
          return states.contains(WidgetState.selected) ? on : off;
        });

    return base.copyWith(
      textTheme: textTheme.apply(bodyColor: AppColors.textPrimary, displayColor: AppColors.textPrimary),
      primaryTextTheme: textTheme,
      appBarTheme: AppBarTheme(
        backgroundColor: AppColors.background,
        foregroundColor: AppColors.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: textTheme.titleLarge?.copyWith(
          fontWeight: FontWeight.w700,
          color: AppColors.textPrimary,
          fontFamily: fontFamily,
        ),
      ),
      cardTheme: const CardThemeData(
        color: AppColors.card,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(borderRadius: AppDecorations.radius),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: selected(AppColors.onAccent, AppColors.textSecondary),
        trackColor: selected(AppColors.accent, AppColors.cardHigh),
        trackOutlineColor: selected(AppColors.accent, AppColors.outline),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: AppColors.accent,
          foregroundColor: AppColors.onAccent,
          disabledBackgroundColor: AppColors.cardHigh,
          disabledForegroundColor: AppColors.textMuted,
          minimumSize: const Size(48, 48),
          shape: const RoundedRectangleBorder(borderRadius: AppDecorations.radiusSmall),
          textStyle: TextStyle(fontWeight: FontWeight.w700, fontFamily: fontFamily, fontSize: 15),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: AppColors.accent,
          foregroundColor: AppColors.onAccent,
          minimumSize: const Size(48, 48),
          shape: const RoundedRectangleBorder(borderRadius: AppDecorations.radiusSmall),
          textStyle: TextStyle(fontWeight: FontWeight.w700, fontFamily: fontFamily, fontSize: 15),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.accent,
          side: const BorderSide(color: AppColors.accent),
          minimumSize: const Size(48, 48),
          shape: const RoundedRectangleBorder(borderRadius: AppDecorations.radiusSmall),
          textStyle: TextStyle(fontWeight: FontWeight.w600, fontFamily: fontFamily, fontSize: 15),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: AppColors.accent,
          textStyle: TextStyle(fontWeight: FontWeight.w600, fontFamily: fontFamily),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(foregroundColor: AppColors.textPrimary),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: AppColors.cardHigh,
        labelStyle: const TextStyle(color: AppColors.textSecondary),
        floatingLabelStyle: const TextStyle(color: AppColors.accent),
        hintStyle: const TextStyle(color: AppColors.textMuted),
        helperStyle: const TextStyle(color: AppColors.textMuted),
        errorStyle: const TextStyle(color: AppColors.danger),
        prefixIconColor: AppColors.textSecondary,
        suffixIconColor: AppColors.textSecondary,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        border: const OutlineInputBorder(borderRadius: AppDecorations.radiusSmall, borderSide: BorderSide.none),
        enabledBorder: const OutlineInputBorder(
          borderRadius: AppDecorations.radiusSmall,
          borderSide: BorderSide(color: AppColors.outline),
        ),
        focusedBorder: const OutlineInputBorder(
          borderRadius: AppDecorations.radiusSmall,
          borderSide: BorderSide(color: AppColors.accent, width: 1.5),
        ),
        errorBorder: const OutlineInputBorder(
          borderRadius: AppDecorations.radiusSmall,
          borderSide: BorderSide(color: AppColors.danger),
        ),
        focusedErrorBorder: const OutlineInputBorder(
          borderRadius: AppDecorations.radiusSmall,
          borderSide: BorderSide(color: AppColors.danger, width: 1.5),
        ),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: AppColors.accent,
        selectionColor: AppColors.accent.withValues(alpha: 0.3),
        selectionHandleColor: AppColors.accent,
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: AppColors.accent,
        linearTrackColor: AppColors.cardHigh,
        circularTrackColor: AppColors.cardHigh,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.cardHigh,
        contentTextStyle: TextStyle(color: AppColors.textPrimary, fontFamily: fontFamily, fontSize: 14),
        actionTextColor: AppColors.accent,
        shape: const RoundedRectangleBorder(borderRadius: AppDecorations.radiusSmall),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: AppColors.card,
        shape: const RoundedRectangleBorder(borderRadius: AppDecorations.radius),
        titleTextStyle: textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700, fontFamily: fontFamily),
        contentTextStyle: textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary, fontFamily: fontFamily),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: AppColors.card,
        modalBackgroundColor: AppColors.card,
        showDragHandle: true,
        dragHandleColor: AppColors.textMuted,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: AppColors.card,
        indicatorColor: AppColors.accent.withValues(alpha: 0.16),
        surfaceTintColor: Colors.transparent,
        height: 68,
        iconTheme: WidgetStateProperty.resolveWith(
          (states) => IconThemeData(
            color: states.contains(WidgetState.selected) ? AppColors.accent : AppColors.textSecondary,
          ),
        ),
        labelTextStyle: WidgetStateProperty.resolveWith(
          (states) => TextStyle(
            fontFamily: fontFamily,
            fontSize: 12,
            fontWeight: states.contains(WidgetState.selected) ? FontWeight.w700 : FontWeight.w500,
            color: states.contains(WidgetState.selected) ? AppColors.accent : AppColors.textSecondary,
          ),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: selected(AppColors.accent, AppColors.cardHigh),
          foregroundColor: selected(AppColors.onAccent, AppColors.textSecondary),
          side: const WidgetStatePropertyAll(BorderSide(color: AppColors.outline)),
          textStyle: WidgetStatePropertyAll(TextStyle(fontFamily: fontFamily, fontWeight: FontWeight.w600)),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: AppColors.cardHigh,
          borderRadius: AppDecorations.radiusSmall,
          border: Border.all(color: AppColors.accent.withValues(alpha: 0.5)),
        ),
        textStyle: TextStyle(color: AppColors.textPrimary, fontFamily: fontFamily, fontSize: 13, height: 1.5),
        padding: const EdgeInsets.all(12),
        margin: const EdgeInsets.symmetric(horizontal: 24),
      ),
      dividerTheme: const DividerThemeData(color: AppColors.outline, thickness: 0.6),
      listTileTheme: const ListTileThemeData(iconColor: AppColors.textSecondary, textColor: AppColors.textPrimary),
      chipTheme: ChipThemeData(
        backgroundColor: AppColors.cardHigh,
        side: const BorderSide(color: AppColors.outline),
        labelStyle: TextStyle(color: AppColors.textPrimary, fontFamily: fontFamily),
      ),
      badgeTheme: const BadgeThemeData(backgroundColor: AppColors.danger, textColor: Colors.white),
    );
  }
}
