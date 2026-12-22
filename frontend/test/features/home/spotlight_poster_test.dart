import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_poster.dart';

void main() {
  final server = Uri.parse('https://example.test/violet');
  final poster = Uri.parse('$server/api/providers/synology/image?kind=poster');
  const headers = {'authorization': 'Bearer offline', 'X-Origin': 'discard'};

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
    for (final status in [401, 403]) {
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
