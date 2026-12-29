@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:synctv_video_player_media_kit/src/video_player_runtime.dart';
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
  final progressive = <bool>[];
  final errors = <Object>[];
  var main10 = true;
  var stops = 0;
  var recoveries = 0;

  Future<void> open(String url) => runtime.open(
    Media(url, extras: const {'formatHint': 'hls', 'startSeconds': 43.25}),
  );

  void manifest(String name, {String? videoMode}) {
    engine.setProperty(
      'levels'.toJS,
      [
        {'uri': '$_root$name$_tail'},
      ].jsify(),
    );
    parsed.callAsFunction(
      null,
      'parsed'.toJS,
      {
        if (videoMode != null)
          'sessionData': {
            'wiki.violet.video': {'VALUE': videoMode},
          },
      }.jsify(),
    );
  }

  void subtitles(String prefix, List<int> tracks) {
    engine.setProperty(
      'subtitleTracks'.toJS,
      [
        for (final number in tracks)
          {'name': 'test $number', 'url': '$_root${prefix}cc-$number$_tail'},
      ].jsify(),
    );
    engine.setProperty('subtitleTrack'.toJS, 0.toJS);
  }

  void property(JSObject target, String name, JSAny? value) {
    globalContext
        .getProperty<JSObject>('Object'.toJS)
        .callMethod<JSAny?>(
          'defineProperty'.toJS,
          target,
          name.toJS,
          {'configurable': true, 'writable': true, 'value': value}.jsify(),
        );
  }

  void frame(int width, int height, {int ready = 2}) {
    property(video, 'videoWidth', width.toJS);
    property(video, 'videoHeight', height.toJS);
    property(video, 'readyState', ready.toJS);
    video.dispatchEvent(web.Event('resize'));
  }

  void fail({int? status, bool fatal = true, String? details}) {
    error.callAsFunction(
      null,
      'error'.toJS,
      {
        'fatal': fatal,
        'type': status == null ? 'mediaError' : 'networkError',
        'details':
            details ??
            (status == null ? 'bufferAppendError' : 'manifestLoadError'),
        if (status != null) 'response': {'code': status},
      }.jsify(),
    );
  }

  setUp(() {
    sources.clear();
    positions.clear();
    progressive.clear();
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
      progressive.add(
        config.getProperty<JSBoolean?>('progressive'.toJS)?.toDart ?? false,
      );
      positions.add(
        config.getProperty<JSNumber>('startPosition'.toJS).toDartDouble,
      );
      engine = JSObject()
        ..setProperty('startLoad'.toJS, (() {}).toJS)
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
      expect(progressive.last, isTrue);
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
      expect(progressive.last, isFalse);
    }
    main10 = false;
    await open('${_root}master$_tail');
    expect(sources.last, '${_root}master$_tail');
    expect(progressive.last, isFalse);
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
      expect(progressive, [true, false]);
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
      expect(progressive, [true, false]);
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

  // Browser API simulations only. Native decoders and AirPlay need hardware.
  Future<void> simulateApple() async {
    final navigator = web.window.navigator;
    property(navigator, 'userAgent', 'iPad AppleWebKit'.toJS);
    addTearDown(() => navigator.delete('userAgent'.toJS));
    video =
        web.document.getElementById('synctv-video-element-$id')!
            as web.HTMLVideoElement;
    property(video, 'src', ''.toJS);
    property(video, 'canPlayType', ((JSString _) => 'maybe'.toJS).toJS);
  }

  test(
    'a local attempt is opt-in and returns to native after a decode failure',
    () async {
      await simulateApple();
      final original = '${_root}master$_tail';
      await open(original);
      expect(runtime.canTryBrowserOriginal, isTrue);
      expect(sources, isEmpty);
      video.disableRemotePlayback = false;
      await open('${_root}hevc-master$_tail');
      expect(sources, ['${_root}hevc-master$_tail']);
      frame(3840, 2160);
      video.disableRemotePlayback = true;
      property(video, 'currentTime', 72.125.toJS);
      fail();
      expect(video.src, "${original.split('#').first}#t=72.125");
      expect(video.disableRemotePlayback, isFalse);
      frame(1280, 720);
      expect(runtime.videoOutput.value?.delivery, VideoDelivery.nativeHls);
      expect(sources, hasLength(1));
    },
  );

  test(
    'Apple capability checks exclude direct files and cross-origin playlists',
    () async {
      await simulateApple();
      await open('${_root}hd$_tail'.replaceFirst('violet_mkv', 'direct'));
      expect(runtime.canTryBrowserOriginal, isFalse);
      await open('https://example.test/api/violet-mkv/v1/master$_tail');
      expect(runtime.canTryBrowserOriginal, isFalse);
      await open('${_root}master${_tail.split('?').first}');
      expect(runtime.canTryBrowserOriginal, isFalse);
      main10 = false;
      await open('${_root}hevc-master$_tail');
      expect(runtime.canTryBrowserOriginal, isFalse);
      expect(sources, isEmpty);
      expect(video.src, '${_root}master$_tail');
    },
  );

  test(
    'a WebView without the remote playback property keeps native HLS',
    () async {
      await simulateApple();
      property(video, 'disableRemotePlayback', null);
      await open('${_root}hevc-master$_tail');
      expect(runtime.canTryBrowserOriginal, isFalse);
      expect(video.src, '${_root}master$_tail');
      expect(sources, isEmpty);
    },
  );

  test(
    'ManagedMediaSource can opt in and never retries a denied grant',
    () async {
      await simulateApple();
      main10 = false;
      final managed = globalContext.getProperty<JSAny?>(
        'ManagedMediaSource'.toJS,
      );
      addTearDown(() {
        if (managed == null) {
          globalContext.delete('ManagedMediaSource'.toJS);
        } else {
          property(globalContext, 'ManagedMediaSource', managed);
        }
      });
      property(
        globalContext,
        'ManagedMediaSource',
        JSObject()..setProperty(
          'isTypeSupported'.toJS,
          ((JSString _) => true.toJS).toJS,
        ),
      );
      await open('${_root}external$_tail');
      expect(runtime.canTryBrowserOriginal, isTrue);
      await open('${_root}hevc-external$_tail');
      expect(sources, ['${_root}hevc-external$_tail']);
      fail(status: 403);
      await Future<void>.delayed(Duration.zero);
      expect(stops, 1);
      expect(errors, hasLength(1));
      expect(sources, hasLength(1));
    },
  );

  // An API branch test, independent of actual device decoder support.
  test(
    'mobile WebKit keeps native HLS when available and uses MSE otherwise',
    () async {
      final navigator = web.window.navigator;
      property(navigator, 'userAgent', 'iPad AppleWebKit'.toJS);
      addTearDown(() => navigator.delete('userAgent'.toJS));
      video =
          web.document.getElementById('synctv-video-element-$id')!
              as web.HTMLVideoElement;
      // Intercept writes to the element so the native branch sends no request.
      property(video, 'src', ''.toJS);
      var native = true;
      property(
        video,
        'canPlayType',
        ((JSString mime) =>
                (native && mime.toDart == 'application/x-mpegURL'
                        ? 'maybe'
                        : '')
                    .toJS)
            .toJS,
      );
      final original = '${_root}master$_tail';
      await open(original);
      expect(video.src, original);
      expect(sources, isEmpty);
      await open('${_root}text-hd$_tail');
      expect(video.src, '${_root}hd$_tail');
      expect(sources, isEmpty);
      frame(1280, 720);
      expect(runtime.videoOutput.value?.delivery, VideoDelivery.nativeHls);
      native = false;
      main10 = false;
      await open(original);
      expect(sources, [original]);
      manifest('video', videoMode: 'avc-encode');
      frame(1280, 720);
      expect(runtime.videoOutput.value?.delivery, VideoDelivery.avcEncode);
    },
  );

  test(
    'captioned quality aliases fall back once to the same rendition',
    () async {
      for (final level in ['hd', 'smooth', 'adaptive']) {
        await open('${_root}text-$level$_tail');
        expect(sources.last, '${_root}text-$level$_tail');
        final stale = error;
        video.currentTime = 81.75;
        fail(status: 404, fatal: false);
        expect(sources.last, '$_root$level$_tail');
        expect(positions.last, 81.75);
        stale.callAsFunction(null, 'error'.toJS, {'fatal': true}.jsify());
        expect(progressive.last, isFalse);
      }
      expect(sources, hasLength(6));
      expect(errors, isEmpty);
    },
  );

  test('captioned quality aliases never retry a denied grant', () async {
    await open('${_root}text-hd$_tail');
    fail(status: 403, fatal: false);
    fail(status: 404);
    await Future<void>.delayed(Duration.zero);
    expect(stops, 1);
    expect(sources, hasLength(1));
    expect(errors, hasLength(1));
  });

  test(
    'subtitle identity survives a filtered list and decoder fallback',
    () async {
      await open('${_root}master$_tail');
      subtitles('hevc-', [3, 4]);
      manifest('hevc-video');
      final chosen = runtime.embeddedSubtitleTracks.last.id;
      expect(chosen, 'mkv:4');
      runtime.selectEmbeddedSubtitleTrack(chosen);
      expect(runtime.selectedEmbeddedSubtitleTrackId, chosen);
      fail();
      manifest('video', videoMode: 'avc-encode');
      expect(runtime.embeddedSubtitleTracks, isEmpty);
      subtitles('', [3, 4]);
      video.dispatchEvent(web.Event('loadedmetadata'));
      expect(runtime.selectedEmbeddedSubtitleTrackId, chosen);
      await open('${_root}text-hd$_tail');
      subtitles('text-', [4]);
      manifest('hd');
      expect(runtime.embeddedSubtitleTracks.single.id, chosen);
      runtime.selectEmbeddedSubtitleTrack(chosen);
      expect(runtime.selectedEmbeddedSubtitleTrackId, chosen);
    },
  );

  test('turning subtitles off survives an in-place decoder fallback', () async {
    await open('${_root}master$_tail');
    subtitles('hevc-', [3, 4]);
    manifest('hevc-video');
    runtime.selectEmbeddedSubtitleTrack(null);
    fail();
    manifest('video', videoMode: 'avc-encode');
    subtitles('', [3, 4]);
    video.dispatchEvent(web.Event('loadedmetadata'));
    expect(runtime.selectedEmbeddedSubtitleTrackId, isNull);
    expect(
      engine.getProperty<JSBoolean>('subtitleDisplay'.toJS).toDart,
      isFalse,
    );
  });

  test(
    'a network failure retries the same source and never changes codec',
    () async {
      await open('${_root}master$_tail');
      fail(status: 503);
      expect(sources, List.filled(2, '${_root}hevc-master$_tail'));
      manifest('hevc-video');
      fail(status: 0, details: 'fragLoadTimeOut');
      fail(status: 502, details: 'fragLoadError');
      fail(status: 404, fatal: false, details: 'fragLoadError');
      expect(positions, [43.25]);
      expect(errors, isEmpty);
      fail();
      expect(sources.last, '${_root}master$_tail');
      expect(positions, hasLength(2));
    },
  );

  test('an HTML network failure is not a decode failure', () async {
    await open('${_root}master$_tail');
    manifest('hevc-video');
    property(video, 'error', {'code': 2, 'message': 'network'}.jsify()!);
    video.dispatchEvent(web.Event('error'));
    await Future<void>.delayed(Duration.zero);
    expect(sources, hasLength(1));
    expect(errors, hasLength(1));
  });

  test(
    'the first painted size follows ABR rather than the requested level',
    () async {
      await open('${_root}adaptive$_tail');
      manifest('smooth');
      frame(854, 480, ready: 1);
      expect(runtime.videoOutput.value, isNull);
      frame(854, 480);
      expect(runtime.videoOutput.value, (
        width: 854,
        height: 480,
        delivery: VideoDelivery.avcEncode,
      ));
      frame(1280, 544);
      expect(runtime.videoOutput.value, (
        width: 1280,
        height: 544,
        delivery: VideoDelivery.avcEncode,
      ));
      await open('${_root}master$_tail');
      expect(runtime.videoOutput.value, isNull);
    },
  );

  test('an old master does not mislabel AVC as original or HEVC', () async {
    for (final (tag, delivery) in [
      (null, VideoDelivery.hls),
      ('hevc-copy', VideoDelivery.hls),
      ('avc-copy', VideoDelivery.avcCopy),
      ('avc-encode', VideoDelivery.avcEncode),
    ]) {
      await open('${_root}master$_tail');
      manifest('video', videoMode: tag);
      frame(1280, 720);
      expect(runtime.videoOutput.value?.delivery, delivery);
    }
    await open('https://other.invalid/api/violet-mkv/v1/master$_tail');
    manifest('hevc-video', videoMode: 'avc-copy');
    frame(1280, 720);
    expect(runtime.videoOutput.value?.delivery, VideoDelivery.hls);
  });

  test(
    'fallback keeps a seek to zero and clears the old size on denial',
    () async {
      await open('${_root}master$_tail');
      manifest('hevc-video');
      video.dispatchEvent(web.Event('loadedmetadata'));
      frame(3840, 2160);
      expect(runtime.videoOutput.value, (
        width: 3840,
        height: 2160,
        delivery: VideoDelivery.hevcCopy,
      ));
      video.currentTime = 0;
      fail();
      expect(positions, [43.25, 0]);
      expect(runtime.videoOutput.value, isNull);
      manifest('video', videoMode: 'avc-encode');
      frame(1280, 720);
      expect(runtime.videoOutput.value?.delivery, VideoDelivery.avcEncode);
      fail(status: 403, fatal: false, details: 'fragLoadError');
      fail();
      frame(3840, 2160);
      await Future<void>.delayed(Duration.zero);
      expect(runtime.videoOutput.value, isNull);
      expect(stops, 1);
      expect(errors, hasLength(1));
      expect(sources, hasLength(2));
      expect(video.paused, isTrue);
      expect(video.hasAttribute('src'), isFalse);
    },
  );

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
