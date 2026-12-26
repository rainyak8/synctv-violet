import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/web_media_fixture_server.dart' show resolveMediaFixture;

void main() {
  final root = Directory('test media').absolute;

  test('top-level and nested media use native file paths', () {
    for (final name in ['sample.mp4', 'hls/master.m3u8', 'dash/part.m4s']) {
      final request = Uri.parse('/$name?part=1');
      final file = resolveMediaFixture(root, request);
      expect(file?.uri, root.uri.resolve(name));
    }
  });

  test('decodes file name components exactly once', () {
    final uri = Uri(pathSegments: ['hls', '第一集 %20.ts']);
    final file = resolveMediaFixture(root, uri);
    expect(file?.uri.pathSegments.last, '第一集 %20.ts');
  });

  test('empty and non-file components are not media fixtures', () {
    for (final uri in ['/', '/hls/', '/hls//part.ts', '/hls/a%2Fb.ts']) {
      expect(resolveMediaFixture(root, Uri.parse(uri)), isNull, reason: uri);
    }
  });
}
