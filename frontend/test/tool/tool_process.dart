import 'dart:io';

/// Runs a pure Dart tool with the test SDK and resolved project dependencies.
///
/// The icon generator needs only the XML package. Starting another package
/// resolution and native build can contend with the running Flutter tests.
Future<ProcessResult> runToolDart(List<String> arguments) {
  return Process.run(_sdkDart(), [
    '--packages=.dart_tool/package_config.json',
    ...arguments,
  ]);
}

String _sdkDart() {
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  if (flutterRoot != null && flutterRoot.isNotEmpty) {
    const executableNames = ['dart', 'dart.exe'];
    for (final name in executableNames) {
      final candidate = File('$flutterRoot/bin/cache/dart-sdk/bin/$name');
      if (candidate.existsSync()) return candidate.path;
    }
  }
  // Plain `dart test` runs already resolve the right SDK from PATH.
  return 'dart';
}
