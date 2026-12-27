@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:synctv_video_player_media_kit/src/web_video_player_runtime.dart';
import 'package:web/web.dart' as web;

final _root = '${web.window.location.origin}/api/violet-mkv/v1/';
const _tail =
    '.m3u8/api/playback-providers/room/alist/1/files/violet_mkv/0'
    '?sig=test%2B%2F%3D&uid=fixture&exp=2000000000#t=0';

void main() {
  var id = 98100;
  late WebVideoPlayerRuntime runtime;
  late JSObject engine;
  late JSFunction error;
  late JSFunction parsed;
  late web.HTMLVideoElement video;
  final sources = <String>[];
  final positions = <double>[];
  final errors = <Object>[];
  var main10 = true;
  var stops = 0;
  var recoveries = 0;

  Future<void> open(String url) => runtime.open(
    Media(url, extras: const {'formatHint': 'hls', 'startSeconds': 43.25}),
  );

  void manifest(String name) {
    engine.setProperty(
      'levels'.toJS,
      [
        {'uri': '$_root$name$_tail'},
      ].jsify(),
    );
    parsed.callAsFunction(null, 'parsed'.toJS, JSObject());
  }

  void fail({int? status, bool fatal = true}) {
    error.callAsFunction(
      null,
      'error'.toJS,
      {
        'fatal': fatal,
        'type': status == null ? 'mediaError' : 'networkError',
        'details': status == null ? 'bufferAppendError' : 'manifestLoadError',
        if (status != null) 'response': {'code': status},
      }.jsify(),
    );
  }

  setUp(() {
    sources.clear();
    positions.clear();
    errors.clear();
    main10 = true;
    stops = 0;
    recoveries = 0;
    final original = globalContext.getProperty<JSAny?>('Hls'.toJS);
    final mse = globalContext.getProperty<JSObject>('MediaSource'.toJS);
    final probe = mse.getProperty<JSFunction>('isTypeSupported'.toJS);
    mse.setProperty(
      'isTypeSupported'.toJS,
      ((JSString mime) {
        final type = mime.toDart;
        return (!type.contains('hvc1') ||
                (main10 && type.contains('hvc1.2.4.L153.B0')))
            .toJS;
      }).toJS,
    );
    // Record the runtime's actual engine calls without making HTTP requests.
    final constructor = ((JSObject config) {
      positions.add(
        config.getProperty<JSNumber>('startPosition'.toJS).toDartDouble,
      );
      engine = JSObject()
        ..setProperty(
          'on'.toJS,
          ((JSString event, JSFunction callback) {
            if (event.toDart == 'error') error = callback;
            if (event.toDart == 'parsed') parsed = callback;
          }).toJS,
        )
        ..setProperty(
          'loadSource'.toJS,
          ((JSString url) => sources.add(url.toDart)).toJS,
        )
        ..setProperty(
          'attachMedia'.toJS,
          ((web.HTMLVideoElement element) {
            video = element;
          }).toJS,
        )
        ..setProperty(
          'recoverMediaError'.toJS,
          (() {
            recoveries++;
          }).toJS,
        )
        ..setProperty(
          'stopLoad'.toJS,
          (() {
            stops++;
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
    runtime = WebVideoPlayerRuntime(++id);
    final events = runtime.events.listen((_) {}, onError: errors.add);
    addTearDown(() async {
      globalContext.setProperty('Hls'.toJS, original);
      mse.setProperty('isTypeSupported'.toJS, probe);
      await events.cancel();
      await runtime.dispose();
    });
  });

  test('only same-origin MKV originals on Main10 MSE opt in', () async {
    for (final name in ['master', 'external']) {
      await open('$_root$name$_tail');
      expect(sources.last, '${_root}hevc-$name$_tail');
    }
    for (final url in [
      for (final name in ['adaptive', 'hd', 'smooth', 'video', 'hevc-master'])
        '$_root$name$_tail',
      'https://other.invalid/api/violet-mkv/v1/master$_tail',
      '${_root}master.m3u8/other/api/playback-providers/test',
      '${_root}extra/master$_tail',
    ]) {
      await open(url);
      expect(sources.last, url);
    }
    main10 = false;
    await open('${_root}master$_tail');
    expect(sources.last, '${_root}master$_tail');
  });

  test(
    'old gateway 404 reopens once with the signed original and start',
    () async {
      await open('${_root}external$_tail');
      final stale = error;
      fail(status: 404, fatal: false);
      stale.callAsFunction(null, 'error'.toJS, {'fatal': true}.jsify());
      expect(sources, [
        '${_root}hevc-external$_tail',
        '${_root}external$_tail',
      ]);
      expect(positions, [43.25, 43.25]);
      expect(errors, isEmpty);
    },
  );

  test(
    'HEVC decoder failure restores the original at the current position',
    () async {
      await open('${_root}master$_tail');
      manifest('hevc-video');
      video.currentTime = 91.5;
      fail();
      expect(sources, ['${_root}hevc-master$_tail', '${_root}master$_tail']);
      expect(positions, [43.25, 91.5]);
      fail();
      expect(recoveries, 1);
      expect(sources, hasLength(2));
      expect(errors, isEmpty);
    },
  );

  test('HTML media decode failure also restores the original', () async {
    await open('${_root}master$_tail');
    manifest('hevc-video');
    globalContext
        .getProperty<JSObject>('Object'.toJS)
        .callMethod<JSAny?>(
          'defineProperty'.toJS,
          video,
          'error'.toJS,
          {
            'configurable': true,
            'value': {'code': 3, 'message': 'test decode failure'},
          }.jsify(),
        );
    video.dispatchEvent(web.Event('error'));
    expect(sources, ['${_root}hevc-master$_tail', '${_root}master$_tail']);
  });

  test('ordinary AVC uses the existing recovery without reloading', () async {
    await open('${_root}master$_tail');
    manifest('video');
    fail();
    expect(recoveries, 1);
    expect(sources, hasLength(1));
  });

  test(
    'denied or expired requests cannot fall back even after a later error',
    () async {
      for (final status in [401, 403, 410]) {
        await open('${_root}master$_tail');
        if (status != 401) manifest('hevc-video');
        fail(status: status, fatal: false);
        fail();
      }
      await Future<void>.delayed(Duration.zero);
      expect(stops, 3);
      expect(errors, hasLength(3));
      expect(sources, hasLength(3));
    },
  );
}
