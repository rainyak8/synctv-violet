import 'package:flex_color_scheme/flex_color_scheme.dart';
import 'package:flutter/material.dart';
import 'package:synctv_app/theme/app_colors.dart';

class AppTheme {
  static const Color _lightScaffold = Color(0xFFF6F6F6);
  static const Color _lightSurface = Colors.white;
  static const Color _darkScaffold = Color(0xFF0A0A0A);
  static const Color _darkSurface = Color(0xFF181818);
  static const BorderRadius _controlRadius = BorderRadius.all(
    Radius.circular(5),
  );
  static const Size _controlMinSize = Size(44, 44);

  static const FlexSchemeData _scheme = FlexSchemeData(
    name: 'Violet',
    description: 'Violet cinema',
    light: FlexSchemeColor(
      primary: AppColors.primary,
      primaryContainer: Color(0xFFE2E2E2),
      secondary: AppColors.secondary,
      secondaryContainer: Color(0xFFEAEAEA),
      tertiary: Color(0xFF805000),
      tertiaryContainer: Color(0xFFFFE5BD),
      appBarColor: _lightScaffold,
      error: Color(0xFFBA1A1A),
    ),
    dark: FlexSchemeColor(
      primary: AppColors.primaryDark,
      primaryContainer: Color(0xFF393939),
      secondary: Color(0xFFC8C8C8),
      secondaryContainer: Color(0xFF303030),
      tertiary: Color(0xFFFFC16B),
      tertiaryContainer: Color(0xFF533100),
      appBarColor: _darkScaffold,
      error: Color(0xFFFF9188),
    ),
  );

  static const FlexSubThemesData _subThemes = FlexSubThemesData(
    interactionEffects: true,
    useMaterial3Typography: true,
    defaultRadius: 5,
    buttonMinSize: _controlMinSize,
    inputDecoratorBorderType: FlexInputBorderType.outline,
    inputDecoratorIsDense: true,
    inputDecoratorIsFilled: true,
    inputDecoratorFocusedBorderWidth: 1.4,
    dialogRadius: 10,
    bottomSheetRadius: 10,
  );

  static InputDecorationTheme _inputDecorationTheme(ColorScheme colors) {
    OutlineInputBorder border(Color color, {double width = 1}) {
      return OutlineInputBorder(
        borderRadius: _controlRadius,
        borderSide: BorderSide(color: color, width: width),
      );
    }

    return InputDecorationTheme(
      filled: true,
      fillColor: colors.surfaceContainerHigh,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      constraints: const BoxConstraints(minHeight: 44),
      prefixIconColor: colors.onSurfaceVariant,
      suffixIconColor: colors.onSurfaceVariant,
      prefixIconConstraints: const BoxConstraints.tightFor(
        width: 44,
        height: 44,
      ),
      suffixIconConstraints: const BoxConstraints(minWidth: 40, minHeight: 40),
      border: border(colors.outlineVariant),
      enabledBorder: border(colors.outlineVariant),
      focusedBorder: border(colors.primary, width: 1.4),
      disabledBorder: border(colors.surfaceContainerHighest),
      errorBorder: border(colors.error),
      focusedErrorBorder: border(colors.error, width: 1.4),
    );
  }

  static final ThemeData light = _finish(
    FlexThemeData.light(
      fontFamilyFallback: const ['SyncTV UI CJK'],
      colors: _scheme.light,
      scaffoldBackground: _lightScaffold,
      surface: _lightSurface,
      subThemesData: _subThemes,
      visualDensity: VisualDensity.standard,
      useMaterial3: true,
      swapLegacyOnMaterial3: true,
    ),
  );

  static final ThemeData dark = _finish(
    FlexThemeData.dark(
      fontFamilyFallback: const ['SyncTV UI CJK'],
      colors: _scheme.dark,
      scaffoldBackground: _darkScaffold,
      surface: _darkSurface,
      subThemesData: _subThemes,
      visualDensity: VisualDensity.standard,
      useMaterial3: true,
      swapLegacyOnMaterial3: true,
    ),
  );

  static ThemeData _finish(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    final scaffold = isDark ? _darkScaffold : _lightScaffold;
    final surface = isDark ? _darkSurface : _lightSurface;
    final divider = isDark ? const Color(0xFF292929) : const Color(0xFFE5E5E5);
    final colors = theme.colorScheme.copyWith(
      surface: surface,
      surfaceDim: isDark ? _darkScaffold : const Color(0xFFE0E0E0),
      surfaceBright: isDark ? const Color(0xFF363636) : _lightSurface,
      surfaceContainerLowest: isDark ? Colors.black : _lightSurface,
      surfaceContainerLow: isDark
          ? const Color(0xFF121212)
          : const Color(0xFFFAFAFA),
      surfaceContainer: isDark
          ? const Color(0xFF1E1E1E)
          : const Color(0xFFF4F4F4),
      surfaceContainerHigh: isDark
          ? const Color(0xFF242424)
          : const Color(0xFFF0F0F0),
      surfaceContainerHighest: isDark
          ? const Color(0xFF2C2C2C)
          : const Color(0xFFEAEAEA),
      onSurface: isDark ? const Color(0xFFF7F7F7) : const Color(0xFF161616),
      onSurfaceVariant: isDark
          ? const Color(0xFFB6B6B6)
          : const Color(0xFF555555),
      outline: isDark ? const Color(0xFF808080) : const Color(0xFF737373),
      outlineVariant: isDark
          ? const Color(0xFF414141)
          : const Color(0xFFD0D0D0),
      onPrimary: isDark ? const Color(0xFF101010) : Colors.white,
      onError: isDark ? const Color(0xFF440D08) : Colors.white,
      errorContainer: isDark
          ? const Color(0xFF5D1915)
          : const Color(0xFFFFDAD6),
      onErrorContainer: isDark
          ? const Color(0xFFFFDAD6)
          : const Color(0xFF410002),
    );
    final type = theme.textTheme.apply(
      bodyColor: colors.onSurface,
      displayColor: colors.onSurface,
    );
    final text = type.copyWith(
      headlineMedium: type.headlineMedium?.copyWith(
        fontWeight: FontWeight.w800,
        letterSpacing: -0.6,
      ),
      headlineSmall: type.headlineSmall?.copyWith(
        fontWeight: FontWeight.w800,
        letterSpacing: -0.4,
      ),
      titleLarge: type.titleLarge?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.2,
      ),
      titleMedium: type.titleMedium?.copyWith(
        fontWeight: FontWeight.w600,
        letterSpacing: 0,
      ),
    );

    const controlStyle = ButtonStyle(
      minimumSize: WidgetStatePropertyAll(_controlMinSize),
      tapTargetSize: MaterialTapTargetSize.padded,
      visualDensity: VisualDensity.standard,
      shape: WidgetStatePropertyAll(
        RoundedRectangleBorder(borderRadius: _controlRadius),
      ),
    );
    final buttonStyle = controlStyle.copyWith(
      textStyle: WidgetStatePropertyAll(
        text.labelLarge?.copyWith(fontWeight: FontWeight.w700),
      ),
      elevation: const WidgetStatePropertyAll(0),
    );
    // Leave disabled and destructive actions to their own state colors.
    final filled = buttonStyle.merge(
      FilledButton.styleFrom(
        backgroundColor: isDark ? Colors.white : colors.onSurface,
        foregroundColor: isDark ? Colors.black : Colors.white,
      ),
    );
    final secondary = buttonStyle.merge(
      TextButton.styleFrom(foregroundColor: colors.onSurface),
    );

    return theme.copyWith(
      colorScheme: colors,
      scaffoldBackgroundColor: scaffold,
      cardTheme: CardThemeData(
        color: surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(6)),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
        iconColor: colors.onSurface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(10)),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(10)),
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: scaffold,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        iconTheme: IconThemeData(color: colors.onSurface),
        titleTextStyle: text.titleLarge,
      ),
      inputDecorationTheme: _inputDecorationTheme(colors),
      filledButtonTheme: FilledButtonThemeData(style: filled),
      elevatedButtonTheme: ElevatedButtonThemeData(style: filled),
      outlinedButtonTheme: OutlinedButtonThemeData(style: secondary),
      textButtonTheme: TextButtonThemeData(style: secondary),
      iconButtonTheme: const IconButtonThemeData(style: controlStyle),
      dividerColor: divider,
      dividerTheme: DividerThemeData(color: divider),
      textTheme: text,
    );
  }
}
