import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_poster.dart';

void main() {
  final server = Uri.parse('https://example.test/violet');
  final poster = Uri.parse('$server/api/providers/synology/image?kind=poster');
  const headers = {'authorization': 'Bearer offline', 'X-Origin': 'discard'};
  final file = Uri.parse(
    '$server/api/playback-providers/room_1/alist/v1/files/violet_mkv/0?sig=1.test&uid=usr_1&exp=4102444800',
  );
  const hash =
      'ecd01a6d1ef764976f5a7c27cc6b595e2188e4f15ffef3cda0d00376404a1ab9';
  const frameId = '123456789abcdef0123456789abcdef0';

  test(
    'a provider deadline permits a short retry even without Retry-After',
    () async {
      for (final status in [503, 504]) {
        await expectLater(
          loadAlistStill(
            server,
            file,
            headers,
            publicCard: false,
            clientFactory: () =>
                MockClient((_) async => http.Response('', status)),
          ),
          emitsError(isA<PreviewUnavailable>()),
        );
      }
    },
  );

  test(
    'history endpoint accepts only a local cursor without any signed URL',
    () async {
      var calls = 0;
      http.Client build() => MockClient((request) async {
        calls++;
        expect(
          request.url,
          Uri.parse('$server/api/playback-providers/room_1/alist/still/ph_7'),
        );
        expect(request.headers['authorization'], headers['authorization']);
        expect(request.headers['range'], 'bytes=0-0');
        expect(request.headers['x-violet-target'], isNull);
        expect(request.followRedirects, isFalse);
        return http.Response(
          '',
          204,
          headers: {
            'x-violet-title': base64Url
                .encode(utf8.encode('第 7 集'))
                .replaceAll('=', ''),
            if (request.headers['x-violet-still'] == 'check')
              'x-violet-frame': frameId,
          },
        );
      });
      for (final cursor in ['', 'ph_7/..', 'ph_7?sig=1', 'med_7', 'ph_../x']) {
        expect(
          await loadStoppedStill(
            server,
            'room_1',
            cursor,
            headers,
            publicCard: false,
            clientFactory: build,
          ).toList(),
          isEmpty,
        );
      }
      final result = await loadStoppedStill(
        server,
        'room_1',
        'ph_7',
        headers,
        publicCard: false,
        clientFactory: build,
      ).single;
      expect(result.frame, isNull);
      expect(result.title, '第 7 集');
      expect(
        await checkStoppedStillAccess(
          server,
          'room_1',
          'ph_7',
          headers,
          frameId: frameId,
          publicCard: false,
          clientFactory: build,
        ),
        StillAccess.current,
      );
      expect(calls, 2);
    },
  );

  test('denial discards even a well-formed private title', () async {
    await expectLater(
      loadStoppedStill(
        server,
        'room_1',
        'ph_7',
        headers,
        publicCard: true,
        clientFactory: () => MockClient((request) async {
          expect(request.headers['x-violet-still'], 'public');
          return http.Response(
            '',
            403,
            headers: {
              'x-violet-title': base64Url.encode(utf8.encode('blocked')),
            },
          );
        }),
      ),
      emitsError(isA<PosterAccessDenied>()),
    );
  });

  test('a title-only check never requests a second decode', () async {
    Future<StillAccess> check(int status) => checkStoppedStillAccess(
      server,
      'room_1',
      'ph_7',
      headers,
      frameId: null,
      publicCard: false,
      clientFactory: () => MockClient((request) async {
        expect(request.headers['x-violet-still'], 'check');
        return http.Response(
          '',
          status,
          headers: {if (status == 204) 'x-violet-frame': frameId},
        );
      }),
    );
    expect(await check(409), StillAccess.current);
    expect(await check(204), StillAccess.changed);
    expect(await check(403), StillAccess.denied);
  });

  test(
    'recheck uses a signed same-origin grant and never fetches a new frame',
    () async {
      var calls = 0;
      Future<StillAccess> check(
        Uri uri,
        int status, {
        String? id = frameId,
        bool publicCard = false,
      }) => checkAlistStillAccess(
        server,
        uri,
        headers,
        targetHash: hash,
        frameId: frameId,
        publicCard: publicCard,
        clientFactory: () => MockClient((request) async {
          calls++;
          expect(request.url, file);
          expect(request.followRedirects, isFalse);
          expect(request.headers['authorization'], headers['authorization']);
          expect(
            request.headers['x-violet-still'],
            publicCard ? 'public-check' : 'check',
          );
          expect(request.headers['x-violet-target'], hash);
          expect(request.headers['range'], 'bytes=0-0');
          return http.Response('', status, headers: {'x-violet-frame': ?id});
        }),
      );
      expect(
        await check(file.replace(host: 'other.test'), 204),
        StillAccess.denied,
      );
      expect(calls, 0);
      expect(await check(file, 204), StillAccess.current);
      expect(await check(file, 204, publicCard: true), StillAccess.current);
      expect(await check(file, 204, id: 'a' * 32), StillAccess.changed);
      expect(await check(file, 204, id: null), StillAccess.denied);
      expect(await check(file, 403, publicCard: true), StillAccess.denied);
      expect(await check(file, 206), StillAccess.denied);
      expect(await check(file, 409), StillAccess.changed);
      await expectLater(check(file, 503), throwsA(isA<PreviewUnavailable>()));
      expect(calls, 8);
    },
  );

  testWidgets(
    'a still requires session and signed file and decodes only a bounded JPEG',
    (tester) async {
      // A 32x18 solid red frame produced by FFmpeg.
      final bytes = base64Decode(
        '/9j/4AAQSkZJRgABAgAAAQABAAD//gAQTGF2YzYzLjI0LjEwMAD/2wBDAAgEBAQEBAUFBQUFBQYGBgYGBgYGBgYGBgYHBwcICAgHBwcGBgcHCAgICAkJCQgICAgJCQoKCgwMCwsODg4RERT/xABNAAEBAAAAAAAAAAAAAAAAAAAABgEBAQEAAAAAAAAAAAAAAAAAAAYHEAEAAAAAAAAAAAAAAAAAAAAAEQEAAAAAAAAAAAAAAAAAAAAA/8AAEQgAEgAgAwEiAAIRAAMRAP/aAAwDAQACEQMRAD8AiwEm38AAAAAB/9k=',
      );
      late http.Request sent;
      final client = MockClient((request) async {
        sent = request;
        return http.Response.bytes(
          bytes,
          200,
          headers: {'content-type': 'image/jpeg', 'x-violet-frame': frameId},
        );
      });
      final frame = await tester.runAsync(
        () => loadAlistStill(
          server,
          file,
          headers,
          targetHash: hash,
          publicCard: false,
          clientFactory: () => client,
        ).single,
      );
      expect(frame!.frameId, frameId);
      final image = frame.image;
      addTearDown(image.dispose);
      expect((image.width, image.height), (32, 18));
      expect(sent.url, file);
      expect(sent.followRedirects, isFalse);
      expect(sent.headers['authorization'], headers['authorization']);
      expect(sent.headers['range'], 'bytes=0-0');
      expect(sent.headers['x-violet-target'], hash);
      expect(sent.headers['x-violet-still'], '1');
      expect(sent.headers['x-violet-direct'], isNull);
      expect(sent.headers['x-origin'], isNull);
    },
  );

  test(
    'public artwork requests require a public grant even on a warm cache',
    () async {
      for (final status in [401, 403, 410, 503]) {
        final client = MockClient((request) async {
          expect(request.headers['x-violet-still'], 'public');
          return http.Response('', status, headers: {'retry-after': '5'});
        });
        await expectLater(
          loadAlistStill(
            server,
            file,
            headers,
            publicCard: true,
            clientFactory: () => client,
          ).toList(),
          throwsA(
            status != 503
                ? isA<PosterAccessDenied>()
                : isA<PreviewUnavailable>(),
          ),
        );
      }
    },
  );

  test(
    'invalid, unsigned or foreign still requests cannot send credentials',
    () async {
      var calls = 0;
      final client = MockClient((_) async {
        calls++;
        return http.Response('', 403);
      });
      for (final uri in [
        poster,
        file.replace(host: 'other.test'),
        file.replace(query: ''),
        file.replace(fragment: 'invalid'),
      ]) {
        expect(
          await loadAlistStill(
            server,
            uri,
            headers,
            publicCard: true,
            clientFactory: () => client,
          ).toList(),
          isEmpty,
        );
      }
      expect(
        await loadAlistStill(
          server,
          file,
          const {},
          publicCard: false,
          clientFactory: () => client,
        ).toList(),
        isEmpty,
      );
      expect(
        await loadAlistStill(
          server,
          file,
          headers,
          targetHash: '/private',
          publicCard: false,
          clientFactory: () => client,
        ).toList(),
        isEmpty,
      );
      expect(calls, 0);
      await expectLater(
        loadAlistStill(
          server,
          file,
          headers,
          publicCard: false,
          clientFactory: () => client,
        ).toList(),
        throwsA(isA<PosterAccessDenied>()),
      );
      expect(calls, 1);
    },
  );

  Stream<SpotlightFrame> load(
    http.Client client, {
    Uri? url,
    Map<String, String> auth = headers,
  }) {
    return loadAlistStill(
      server,
      url ?? file,
      auth,
      publicCard: false,
      clientFactory: () => client,
    );
  }

  test(
    'never sends credentials outside the selected API or with no session',
    () async {
      var requests = 0;
      final client = MockClient((_) async {
        requests++;
        return http.Response('', 403);
      });
      for (final url in [
        poster.replace(host: 'other.test'),
        poster.replace(port: 8443),
        poster.replace(scheme: 'http'),
        poster.replace(userInfo: 'guest'),
        poster.replace(fragment: 'secret'),
        poster.replace(path: '/api/providers/fnos/poster'),
        poster.replace(path: '/violet/apiary/image'),
        Uri.parse('$server/api/%2Fother/image'),
        Uri.parse('/violet/api/providers/synology/image'),
      ]) {
        expect(await load(client, url: url).toList(), isEmpty);
      }
      expect(await load(client, auth: const {}).toList(), isEmpty);
      expect(requests, 0);
    },
  );

  test('access denied cancels the preview without disclosing a URI', () async {
    for (final status in [401, 403, 410]) {
      final client = MockClient((_) async => http.Response('denied', status));
      await expectLater(
        load(client).toList(),
        throwsA(isA<PosterAccessDenied>()),
      );
    }
  });

  test(
    'redirect, unsupported content and oversize responses are silent',
    () async {
      const jpeg = {'content-type': 'image/jpeg', 'x-violet-frame': frameId};
      for (final response in [
        http.Response('', 302, headers: {'location': 'https://other.test'}),
        http.Response('', 404),
        http.Response('<html>', 200, headers: {'content-type': 'text/html'}),
        http.Response('<html>', 200, headers: jpeg),
        http.Response('', 200, headers: {'content-type': 'image/jpeg'}),
        http.Response(
          '',
          200,
          headers: {'content-type': 'image/png', 'x-violet-frame': frameId},
        ),
        http.Response.bytes(
          MockClient.pngResponse().bodyBytes,
          200,
          headers: jpeg,
        ),
      ]) {
        expect(await load(MockClient((_) async => response)).toList(), isEmpty);
      }
      var opened = false;
      final tooLarge = MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          Stream<List<int>>.multi((sink) {
            opened = true;
            sink.close();
          }),
          200,
          contentLength: 512 * 1024 + 1,
          headers: jpeg,
        ),
      );
      expect(await load(tooLarge).toList(), isEmpty);
      expect(opened, isFalse);
      final unbounded = MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          Stream.value(Uint8List(512 * 1024 + 1)),
          200,
          headers: jpeg,
        ),
      );
      expect(await load(unbounded).toList(), isEmpty);
    },
  );

  test('timeout and unmount abort in-flight requests', () {
    fakeAsync((clock) {
      for (final cancel in [false, true]) {
        var aborted = false;
        var done = false;
        final client = MockClient.streaming((request, _) async {
          await (request as http.AbortableRequest).abortTrigger!;
          aborted = true;
          throw http.RequestAbortedException();
        });
        final sub = load(client).listen(
          (image) => fail('unexpected image'),
          onDone: () => done = true,
        );
        clock.flushMicrotasks();
        if (cancel) {
          unawaited(sub.cancel());
        }
        clock.elapse(const Duration(seconds: 17));
        expect(aborted, isTrue);
        expect(done, !cancel);
      }
    });
  });
}
