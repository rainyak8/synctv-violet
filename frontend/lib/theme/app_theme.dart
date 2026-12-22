import 'package:flex_color_scheme/flex_color_scheme.dart';
import 'package:flutter/material.dart';
import 'package:synctv_app/theme/app_colors.dart';

class AppTheme {
  static const Color _lightScaffold = Color(0xFFF7F6F9);
  static const Color _lightSurface = Color(0xFFFFFFFF);
  static const Color _darkScaffold = Color(0xFF0D0D10);
  static const Color _darkSurface = Color(0xFF19191F);
  static const BorderRadius _controlRadius = BorderRadius.all(
    Radius.circular(8),
  );
  static const Size _controlMinSize = Size(44, 44);

  static const FlexSchemeData _scheme = FlexSchemeData(
    name: 'SyncTV',
    description: 'SyncTV production color system',
    light: FlexSchemeColor(
      primary: AppColors.primary,
      primaryContainer: Color(0xFFEBDFFF),
      secondary: AppColors.secondary,
      secondaryContainer: Color(0xFFEAE6F0),
      tertiary: Color(0xFF365E7F),
      tertiaryContainer: Color(0xFFDDECF9),
      appBarColor: _lightScaffold,
      error: Color(0xFFDC2626),
    ),
    dark: FlexSchemeColor(
      primary: AppColors.primaryDark,
      primaryContainer: Color(0xFF49385F),
      secondary: Color(0xFFCBC5D5),
      secondaryContainer: Color(0xFF302E39),
      tertiary: Color(0xFFABCDEC),
      tertiaryContainer: Color(0xFF263E54),
      appBarColor: _darkScaffold,
      error: Color(0xFFF87171),
    ),
  );

  static const FlexSubThemesData _subThemes = FlexSubThemesData(
    interactionEffects: true,
    useMaterial3Typography: true,
    defaultRadius: 8,
    buttonMinSize: _controlMinSize,
    textButtonRadius: 8,
    filledButtonRadius: 8,
    elevatedButtonRadius: 8,
    outlinedButtonRadius: 8,
    segmentedButtonRadius: 8,
    inputDecoratorRadius: 8,
    inputDecoratorBorderType: FlexInputBorderType.outline,
    inputDecoratorIsDense: true,
    inputDecoratorIsFilled: true,
    inputDecoratorUnfocusedHasBorder: true,
    inputDecoratorFocusedBorderWidth: 1.4,
    cardRadius: 8,
    dialogRadius: 12,
    bottomSheetRadius: 12,
    popupMenuRadius: 8,
    menuRadius: 8,
    tooltipRadius: 6,
    snackBarRadius: 8,
  );

  static InputDecorationTheme _inputDecorationTheme({
    required Color fillColor,
    required Color borderColor,
    required Color focusedColor,
    required Color disabledColor,
    required Color errorColor,
    required Color iconColor,
  }) {
    OutlineInputBorder border(Color color, {double width = 1}) {
      return OutlineInputBorder(
        borderRadius: _controlRadius,
        borderSide: BorderSide(color: color, width: width),
      );
    }

    return InputDecorationTheme(
      filled: true,
      fillColor: fillColor,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      constraints: const BoxConstraints(minHeight: 44),
      prefixIconColor: iconColor,
      suffixIconColor: iconColor,
      prefixIconConstraints: const BoxConstraints.tightFor(
        width: 44,
        height: 44,
      ),
      suffixIconConstraints: const BoxConstraints(minWidth: 40, minHeight: 40),
      border: border(borderColor),
      enabledBorder: border(borderColor),
      focusedBorder: border(focusedColor, width: 1.4),
      disabledBorder: border(disabledColor),
      errorBorder: border(errorColor),
      focusedErrorBorder: border(errorColor, width: 1.4),
      floatingLabelBehavior: FloatingLabelBehavior.auto,
    );
  }

  static ButtonStyle _buttonStyle(ThemeData theme) {
    return ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(_controlMinSize),
      tapTargetSize: MaterialTapTargetSize.padded,
      visualDensity: VisualDensity.standard,
      shape: const WidgetStatePropertyAll(
        RoundedRectangleBorder(borderRadius: _controlRadius),
      ),
      textStyle: WidgetStatePropertyAll(
        theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
      ),
    );
  }

  static IconButtonThemeData _iconButtonTheme() {
    return const IconButtonThemeData(
      style: ButtonStyle(
        minimumSize: WidgetStatePropertyAll(_controlMinSize),
        tapTargetSize: MaterialTapTargetSize.padded,
        visualDensity: VisualDensity.standard,
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: _controlRadius),
        ),
      ),
    );
  }

  static final ThemeData light = _buildLight();
  static final ThemeData dark = _buildDark();

  static ThemeData _buildLight() {
    final theme = FlexThemeData.light(
      fontFamilyFallback: const ['SyncTV UI CJK'],
      colors: _scheme.light,
      surfaceMode: FlexSurfaceMode.levelSurfacesLowScaffold,
      blendLevel: 3,
      scaffoldBackground: _lightScaffold,
      surface: _lightSurface,
      subThemesData: _subThemes,
      visualDensity: VisualDensity.standard,
      useMaterial3: true,
      swapLegacyOnMaterial3: true,
    );
    return _finishLight(theme);
  }

  static ThemeData _buildDark() {
    final theme = FlexThemeData.dark(
      fontFamilyFallback: const ['SyncTV UI CJK'],
      colors: _scheme.dark,
      surfaceMode: FlexSurfaceMode.levelSurfacesLowScaffold,
      blendLevel: 2,
      scaffoldBackground: _darkScaffold,
      surface: _darkSurface,
      darkIsTrueBlack: false,
      subThemesData: _subThemes,
      visualDensity: VisualDensity.standard,
      useMaterial3: true,
      swapLegacyOnMaterial3: true,
    );
    return _finishDark(theme);
  }

  static ThemeData _finishLight(ThemeData theme) {
    return theme.copyWith(
      scaffoldBackgroundColor: _lightScaffold,
      cardTheme: const CardThemeData(
        color: _lightSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: Color(0xFFE4E1EB)),
          borderRadius: BorderRadius.all(Radius.circular(8)),
        ),
      ),
      dialogTheme: const DialogThemeData(
        backgroundColor: _lightSurface,
        surfaceTintColor: Colors.transparent,
        // M3's default dialog icon color is `colorScheme.secondary`, which
        // gave raw dialogs a different accent from AppDialogs.showStyledDialog.
        iconColor: AppColors.primary,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(12)),
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: _lightSurface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
        ),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: _lightScaffold,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        iconTheme: IconThemeData(color: Color(0xFF111827)),
        titleTextStyle: TextStyle(
          color: Color(0xFF111827),
          fontSize: 20,
          fontWeight: FontWeight.w700,
        ),
      ),
      inputDecorationTheme: _inputDecorationTheme(
        fillColor: _lightSurface,
        borderColor: const Color(0xFFD6D2DF),
        focusedColor: AppColors.primary,
        disabledColor: const Color(0xFFE2E8F0),
        errorColor: const Color(0xFFDC2626),
        iconColor: const Color(0xFF64748B),
      ),
      filledButtonTheme: FilledButtonThemeData(style: _buttonStyle(theme)),
      elevatedButtonTheme: ElevatedButtonThemeData(style: _buttonStyle(theme)),
      outlinedButtonTheme: OutlinedButtonThemeData(style: _buttonStyle(theme)),
      textButtonTheme: TextButtonThemeData(style: _buttonStyle(theme)),
      iconButtonTheme: _iconButtonTheme(),
      dividerTheme: const DividerThemeData(color: Color(0xFFE4E1EB)),
      textTheme: theme.textTheme.apply(
        bodyColor: const Color(0xFF111827),
        displayColor: const Color(0xFF111827),
      ),
    );
  }

  static ThemeData _finishDark(ThemeData theme) {
    return theme.copyWith(
      colorScheme: theme.colorScheme.copyWith(
        onError: const Color(0xFF450A0A),
        errorContainer: const Color(0xFF7F1D1D),
        onErrorContainer: const Color(0xFFFEE2E2),
      ),
      scaffoldBackgroundColor: _darkScaffold,
      cardTheme: const CardThemeData(
        color: _darkSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: Color(0xFF313039), width: 1),
          borderRadius: BorderRadius.all(Radius.circular(8)),
        ),
      ),
      dialogTheme: const DialogThemeData(
        backgroundColor: _darkSurface,
        surfaceTintColor: Colors.transparent,
        // See the light dialogTheme: one accent for every dialog icon.
        iconColor: AppColors.primaryDark,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: Color(0xFF313039), width: 1),
          borderRadius: BorderRadius.all(Radius.circular(12)),
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: _darkSurface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: Color(0xFF313039), width: 1),
          borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
        ),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: _darkScaffold,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        iconTheme: IconThemeData(color: Color(0xFFF6F5F9)),
        titleTextStyle: TextStyle(
          color: Color(0xFFF6F5F9),
          fontSize: 20,
          fontWeight: FontWeight.w700,
        ),
      ),
      inputDecorationTheme: _inputDecorationTheme(
        fillColor: _darkSurface,
        borderColor: const Color(0xFF484650),
        focusedColor: AppColors.primaryDark,
        disabledColor: const Color(0xFF2B2A32),
        errorColor: const Color(0xFFF87171),
        iconColor: const Color(0xFFBAB6C6),
      ),
      filledButtonTheme: FilledButtonThemeData(style: _buttonStyle(theme)),
      elevatedButtonTheme: ElevatedButtonThemeData(style: _buttonStyle(theme)),
      outlinedButtonTheme: OutlinedButtonThemeData(style: _buttonStyle(theme)),
      textButtonTheme: TextButtonThemeData(style: _buttonStyle(theme)),
      iconButtonTheme: _iconButtonTheme(),
      dividerColor: const Color(0xFF313039),
      dividerTheme: const DividerThemeData(color: Color(0xFF313039)),
      textTheme: theme.textTheme.apply(
        bodyColor: const Color(0xFFF6F5F9),
        displayColor: const Color(0xFFF6F5F9),
      ),
    );
  }
}
