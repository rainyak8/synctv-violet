@TestOn('browser')
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_poster.dart';
import 'package:web/web.dart' as web;

void main() {
  final original = web.window.getProperty<JSFunction>('fetch'.toJS);
  final server = Uri.parse('https://example.test/violet');
  final file = Uri.parse(
    '$server/api/playback-providers/room_1/alist/v1/files/violet_mkv/0?sig=1.test&uid=usr_1&exp=4102444800',
  );
  const auth = {'authorization': 'Bearer offline'};
  const id = '123456789abcdef0123456789abcdef0';
  late web.Response response;
  late web.RequestInit request;

  setUp(() {
    web.window.setProperty(
      'fetch'.toJS,
      ((JSString url, web.RequestInit init) {
        request = init;
        return Future.value(response).toJS;
      }).toJS,
    );
  });
  tearDown(() => web.window.setProperty('fetch'.toJS, original));

  testWidgets('Fetch preserves the frame ID on JPEG and revalidation', (
    tester,
  ) async {
    final canvas = web.HTMLCanvasElement()
      ..width = 32
      ..height = 18;
    final bytes = UriData.parse(canvas.toDataURL('image/jpeg'))
        .contentAsBytes();
    response = web.Response(
      bytes.toJS,
      web.ResponseInit(
        headers: web.Headers()
          ..set('Content-Type', 'image/jpeg')
          ..set('X-Violet-Frame', id),
      ),
    );
    final frame = await tester.runAsync(
      () => loadAlistStill(server, file, auth, publicCard: true).single,
    );
    addTearDown(frame!.image.dispose);
    expect((frame.image.width, frame.image.height), (32, 18));
    expect(frame.frameId, id);
    expect(request.credentials, 'omit');
    expect(request.redirect, 'error');
    expect(request.cache, 'no-store');
    expect(request.referrerPolicy, 'no-referrer');
    expect(web.Headers(request.headers).get('x-violet-still'), 'public');

    response = web.Response(
      null,
      web.ResponseInit(
        status: 204,
        headers: web.Headers()..set('X-Violet-Frame', id),
      ),
    );
    final access = await tester.runAsync(
      () => checkAlistStillAccess(
        server,
        file,
        auth,
        targetHash: '',
        frameId: frame.frameId,
        publicCard: true,
      ),
    );
    expect(access, StillAccess.current);
    expect(web.Headers(request.headers).get('x-violet-still'), 'public-check');
  });

  test('Fetch preserves the short retry when frame slots are full', () async {
    response = web.Response(
      null,
      web.ResponseInit(
        status: 503,
        headers: web.Headers()..set('Retry-After', '5'),
      ),
    );
    await expectLater(
      loadAlistStill(server, file, auth, publicCard: false).toList(),
      throwsA(isA<PreviewUnavailable>()),
    );
  });

  test(
    'Fetch reads a stopped episode title only after authorization',
    () async {
      const title = '剧集 02.mkv';
      final encoded = base64Url.encode(utf8.encode(title)).replaceAll('=', '');
      Stream<SpotlightPreview> stopped(int status) {
        response = web.Response(
          null,
          web.ResponseInit(
            status: status,
            headers: web.Headers()..set('X-Violet-Title', encoded),
          ),
        );
        return loadStoppedStill(
          server,
          'room_1',
          'ph_2',
          auth,
          publicCard: false,
        );
      }

      final preview = await stopped(204).single;
      expect(preview.title, title);
      expect(preview.frame, isNull);
      expect(request.cache, 'no-store');
      final headers = web.Headers(request.headers);
      expect(headers.get('x-violet-still'), '1');
      expect(headers.get('range'), 'bytes=0-0');
      expect(headers.has('x-violet-target'), isFalse);
      await expectLater(
        stopped(403).toList(),
        throwsA(isA<PosterAccessDenied>()),
      );
    },
  );
}
