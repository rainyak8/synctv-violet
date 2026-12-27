import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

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

  Stream<ui.Image> load(
    http.Client client, {
    Uri? url,
    Map<String, String> auth = headers,
  }) {
    return loadSpotlightPoster(
      server,
      url ?? poster,
      auth,
      clientFactory: () => client,
    );
  }

  testWidgets(
    'same-server poster decodes once and forwards only session authorization',
    (tester) async {
      late http.Request sent;
      final client = MockClient((request) async {
        sent = request;
        return MockClient.pngResponse();
      });
      final images = await tester.runAsync(() => load(client).toList());
      expect(images, hasLength(1));
      final image = images!.single;
      addTearDown(image.dispose);
      expect((image.width, image.height), (1, 1));
      expect(sent.url, poster);
      expect(sent.followRedirects, isFalse);
      expect(sent.headers['cache-control'], 'no-store');
      expect(sent.headers['authorization'], headers['authorization']);
      expect(sent.headers.containsKey('x-origin'), isFalse);
    },
  );

  testWidgets(
    'poster decodes at a bounded display size without an image cache',
    (tester) async {
      final images = await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder);
        final picture = recorder.endRecording();
        final fixture = await picture.toImage(1600, 2400);
        picture.dispose();
        final data = await fixture.toByteData(format: ui.ImageByteFormat.png);
        fixture.dispose();
        final bytes = data!.buffer.asUint8List();
        return load(
          MockClient(
            (_) async => http.Response.bytes(
              bytes,
              200,
              headers: {'content-type': 'image/png'},
            ),
          ),
        ).toList();
      });
      expect(images, hasLength(1));
      final image = images!.single;
      addTearDown(image.dispose);
      expect(image.height, 1280);
      expect(image.width, inInclusiveRange(852, 854));
    },
  );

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
      const png = {'content-type': 'image/png'};
      for (final response in [
        http.Response('', 302, headers: {'location': 'https://other.test'}),
        http.Response('', 404),
        http.Response('<html>', 200, headers: {'content-type': 'text/html'}),
        http.Response('<html>', 200, headers: png),
        http.Response.bytes(
          MockClient.pngResponse().bodyBytes,
          200,
          headers: {'content-type': 'image/jpeg'},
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
          contentLength: 5 * 1024 * 1024,
          headers: png,
        ),
      );
      expect(await load(tooLarge).toList(), isEmpty);
      expect(opened, isFalse);
      final unbounded = MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          Stream.value(Uint8List(4 * 1024 * 1024 + 1)),
          200,
          headers: png,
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
        clock.elapse(const Duration(seconds: 5));
        expect(aborted, isTrue);
        expect(done, !cancel);
      }
    });
  });
}
