import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synctv_app/core/theme/app_theme_mode_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('new and invalid preferences use the platform default', () async {
    for (final value in [null, 'unknown', 42]) {
      SharedPreferences.setMockInitialValues({
        AppThemeModeController.preferenceKey: ?value,
      });
      final controller = AppThemeModeController();
      addTearDown(controller.dispose);
      const expected = kIsWeb ? ThemeMode.dark : ThemeMode.system;
      expect(controller.themeMode, expected);
      await controller.load();
      expect(controller.themeMode, expected);
    }
  });

  test(
    'an explicit choice survives a new controller, including system',
    () async {
      SharedPreferences.setMockInitialValues({});
      final controller = AppThemeModeController();
      addTearDown(controller.dispose);
      for (final value in AppThemeModePreference.values) {
        await controller.setPreference(value);
        final restored = AppThemeModeController();
        addTearDown(restored.dispose);
        await restored.load();
        expect(restored.themeMode.name, value.name);
      }
    },
  );
}
