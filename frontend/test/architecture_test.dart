import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../tool/check_architecture.dart' as architecture;
import '../tool/generate_feature_gateways.dart' as gateways;

void main() {
  test('source dependencies follow the application architecture', () {
    expect(architecture.checkArchitecture(), 0);
  });

  test('only the real app shell may compose admin settings', () {
    final root = [
      '.',
      'lib',
      'features',
      'app_shell',
    ].join(Platform.pathSeparator);
    expect(architecture.checkArchitecture([root]), 0);
    final elsewhere = Directory.systemTemp.createTempSync('architecture-');
    addTearDown(() => elsewhere.deleteSync(recursive: true));
    File('${elsewhere.path}/app_shell.dart').writeAsStringSync(
      "import 'package:synctv_app/features/admin/presentation/admin_settings_page.dart';",
    );
    expect(architecture.checkArchitecture([elsewhere.path]), 1);
  });

  test('generated feature gateways match their checked-in manifest', () {
    expect(
      () => gateways.generateFeatureGateways(check: true),
      returnsNormally,
    );
  });
}
