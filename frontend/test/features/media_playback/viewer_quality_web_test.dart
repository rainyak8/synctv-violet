@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:synctv_video_player_media_kit/src/web_video_player_runtime.dart';
import 'package:web/web.dart' as web;

JSObject _fragmentRetry(JSObject config) => config
    .getProperty<JSObject>('fragLoadPolicy'.toJS)
    .getProperty<JSObject>('default'.toJS)
    .getProperty<JSObject>('errorRetry'.toJS);

bool _retry(
  JSObject policy, {
  int count = 0,
  int? status = 0,
  bool timeout = false,
  bool normal = false,
}) => policy.callMethodVarArgs<JSBoolean>('shouldRetry'.toJS, [
  policy,
  count.toJS,
  timeout.toJS,
  status == null ? null : {'code': status}.jsify(),
  normal.toJS,
]).toDart;

void _checkBufferedRetries(JSObject config, web.HTMLVideoElement video) {
  final retry = _fragmentRetry(config);
  expect(retry.getProperty<JSNumber>('maxNumRetry'.toJS).toDartInt, 2);
  expect(_retry(retry), isFalse);
  expect(_retry(retry, status: 503, normal: true), isTrue);
  void mock(String name, JSAny value) {
    globalContext
        .getProperty<JSObject>('Object'.toJS)
        .callMethod<JSAny?>(
          'defineProperty'.toJS,
          video,
          name.toJS,
          {'configurable': true, 'value': value}.jsify(),
        );
  }

  var start = 0.0;
  var end = 20.0;
  mock(
    'buffered',
    JSObject()
      ..setProperty('length'.toJS, 1.toJS)
      ..setProperty('start'.toJS, ((JSNumber _) => start.toJS).toJS)
      ..setProperty('end'.toJS, ((JSNumber _) => end.toJS).toJS),
  );
  mock('readyState', 4.toJS);
  mock('seeking', false.toJS);
  video.playbackRate = 1.5;
  video.dispatchEvent(web.Event('loadedmetadata'));
  expect(_retry(retry), isTrue);
  expect(_retry(retry, count: 1), isTrue);
  expect(_retry(retry, count: 2), isFalse);
  expect(_retry(retry, count: 2, normal: true), isFalse);
  expect(_retry(retry, timeout: true), isFalse);
  for (final status in [null, 401, 403, 410, 429, 503]) {
    expect(_retry(retry, status: status), isFalse);
  }
  mock('seeking', true.toJS);
  expect(_retry(retry), isFalse);
  mock('seeking', false.toJS);
  start = 1; // A buffered range ahead of the playhead does not count.
  expect(_retry(retry), isFalse);
  start = 0;
  end = 3.5;
  expect(_retry(retry), isTrue);
  expect(_retry(retry, count: 1), isFalse);
  end = 2.9;
  expect(_retry(retry), isFalse);
}

void main() {
  test('rendition rewind is bounded on small and unknown devices', () {
    expect(renditionRewindSeconds(0.5), 24);
    expect(renditionRewindSeconds(2), 24);
    expect(renditionRewindSeconds(null), 60);
    expect(renditionRewindSeconds(4), 60);
    expect(renditionRewindSeconds(8), 210);
  });

  test('HLS opens at the requested position, starts ABR low and ignores stale errors', () async {
    // Replace only the engine. Record the production runtime's exact HLS
    // requests and callbacks without ever sending a request to a server.
    final original = globalContext.getProperty<JSAny?>('Hls'.toJS);
    final configs = <JSObject>[];
    final sources = <String>[];
    final handlers = <JSFunction>[];
    final callbacks = <String, JSFunction>{};
    late JSObject engine;
    var stopped = 0;
    final errors = <Object>[];
    final constructor = ((JSObject config) {
      configs.add(config);
      callbacks.clear();
      engine = JSObject()
        ..setProperty('levels'.toJS, <JSObject>[].toJS)
        ..setProperty(
          'on'.toJS,
          ((JSString event, JSFunction handler) {
            callbacks[event.toDart] = handler;
            if (event.toDart == 'error') handlers.add(handler);
          }).toJS,
        )
        ..setProperty(
          'loadSource'.toJS,
          ((JSString url) => sources.add(url.toDart)).toJS,
        )
        ..setProperty('attachMedia'.toJS, ((JSAny media) {}).toJS)
        ..setProperty(
          'stopLoad'.toJS,
          (() {
            stopped++;
          }).toJS,
        )
        ..setProperty('destroy'.toJS, (() {}).toJS);
      return engine;
    }).toJS;
    constructor.setProperty('isSupported'.toJS, (() => true.toJS).toJS);
    constructor.setProperty(
      'Events'.toJS,
      {
        'ERROR': 'error',
        'MANIFEST_PARSED': 'parsed',
        'FRAG_BUFFERED': 'buffered',
        'LEVEL_SWITCHED': 'level',
      }.jsify(),
    );
    globalContext.setProperty('Hls'.toJS, constructor);
    final runtime = WebVideoPlayerRuntime(98703);
    final events = runtime.events.listen((_) {}, onError: errors.add);
    addTearDown(() async {
      globalContext.setProperty('Hls'.toJS, original);
      await events.cancel();
      await runtime.dispose();
    });
    for (final name in ['adaptive', 'smooth', 'hd']) {
      final url =
          '${web.window.location.origin}/api/violet-mkv/v1/$name.m3u8'
          '/api/playback-providers/room_a/alist/v-1/files/direct/0'
          '?sig=test%2Bvalue&uid=person&exp=2000000000';
      await runtime.open(
        Media(url, extras: const {'formatHint': 'hls', 'startSeconds': 302.75}),
      );
      expect(sources.last, url);
      callbacks['parsed']!.callAsFunction(null, 'parsed'.toJS, JSObject());
      final video = web.document.getElementById('synctv-video-element-98703')!;
      void seek() => video.dispatchEvent(web.Event('seeking'));
      int? cap() =>
          engine.getProperty<JSNumber?>('autoLevelCapping'.toJS)?.toDartInt;
      if (name == 'adaptive') {
        void buffered(String type) => callbacks['buffered']!.callAsFunction(
          null,
          'buffered'.toJS,
          {
            'frag': {'type': type},
          }.jsify(),
        );
        expect(cap(), 0);
        buffered('main');
        buffered('audio');
        expect(cap(), 0);
        buffered('main');
        expect(cap(), -1);
        engine.setProperty('autoLevelEnabled'.toJS, false.toJS);
        seek();
        expect(cap(), -1);
        expect(engine.has('nextAutoLevel'), isFalse);
        engine.setProperty('autoLevelEnabled'.toJS, true.toJS);
        seek();
        expect(cap(), 0);
        expect(engine.getProperty<JSNumber>('nextAutoLevel'.toJS).toDartInt, 0);
        buffered('main');
        expect(cap(), 0);
        buffered('main');
        expect(cap(), -1);
      } else {
        engine.setProperty('autoLevelEnabled'.toJS, true.toJS);
        seek();
        expect(cap(), isNull);
        expect(engine.has('nextAutoLevel'), isFalse);
        expect(callbacks, isNot(contains('buffered')));
      }
      final memory = web.window.navigator
          .getProperty<JSNumber?>('deviceMemory'.toJS)
          ?.toDartDouble;
      expect(
        configs.last.getProperty<JSNumber>('backBufferLength'.toJS).toDartInt,
        renditionRewindSeconds(memory),
      );
      expect(
        configs.last.getProperty<JSNumber>('startPosition'.toJS).toDartDouble,
        302.75,
      );
      expect(
        configs.last.getProperty<JSNumber?>('startLevel'.toJS)?.toDartInt,
        name == 'adaptive' ? 0 : isNull,
      );
      _checkBufferedRetries(configs.last, video as web.HTMLVideoElement);
      if (configs.length > 1) {
        expect(_retry(_fragmentRetry(configs.first), normal: true), isFalse);
      }
    }
    void failLoad(JSFunction handler, int code) {
      handler.callAsFunction(
        null,
        'error'.toJS,
        {
          'type': 'networkError',
          'fatal': true,
          'details': 'manifestLoadError',
          'response': {'code': code},
        }.jsify(),
      );
    }

    failLoad(handlers.first, 403);
    await Future<void>.delayed(Duration.zero);
    expect(errors, isEmpty);
    failLoad(handlers.last, 503);
    await Future<void>.delayed(Duration.zero);
    expect((errors.single as PlatformException).message, contains('http 503'));
    failLoad(handlers.last, 403);
    await Future<void>.delayed(Duration.zero);
    expect((errors.last as PlatformException).message, contains('http 403'));
    expect(sources, hasLength(3));
    for (final status in [401, 403, 410]) {
      await runtime.open(
        Media(sources.first, extras: const {'formatHint': 'hls'}),
      );
      final before = errors.length;
      final initial = stopped;
      for (final fatal in [false, true]) {
        handlers.last.callAsFunction(
          null,
          'error'.toJS,
          {
            'type': 'networkError',
            'fatal': fatal,
            'details': 'fragLoadError',
            'response': {'code': status},
          }.jsify(),
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(stopped, initial + 1);
      expect(errors, hasLength(before + 1));
      expect(
        (errors.last as PlatformException).message,
        contains('http $status'),
      );
      expect(_retry(_fragmentRetry(configs.last), normal: true), isFalse);
    }
    await runtime.dispose();
    expect(_retry(_fragmentRetry(configs.last), normal: true), isFalse);
  });
}
