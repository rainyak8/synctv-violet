@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:synctv_video_player_media_kit/src/web_video_fullscreen.dart';
import 'package:synctv_video_player_media_kit/src/web_video_player_runtime.dart';
import 'package:web/web.dart' as web;

void _define(JSObject target, String key, JSAny value) {
  globalContext
      .getProperty<JSObject>('Object'.toJS)
      .callMethod<JSAny?>(
        'defineProperty'.toJS,
        target,
        key.toJS,
        JSObject()
          ..setProperty('configurable'.toJS, true.toJS)
          ..setProperty('writable'.toJS, true.toJS)
          ..setProperty('value'.toJS, value),
      );
}

void _device(String label, int touches) {
  final navigator = web.window.navigator;
  _define(
    navigator,
    'userAgent',
    'Mozilla/5.0 ($label) AppleWebKit/605.1.15'.toJS,
  );
  _define(navigator, 'maxTouchPoints', touches.toJS);
}

void _metadata(web.HTMLVideoElement video) {
  _define(video, 'readyState', 4.toJS);
  _define(video, 'videoWidth', 1280.toJS);
  _define(video, 'duration', 600.toJS);
  _define(video, 'currentTime', 19.25.toJS);
  _define(video, 'paused', false.toJS);
}

void main() {
  tearDown(() {
    web.window.navigator.delete('userAgent'.toJS);
    web.window.navigator.delete('maxTouchPoints'.toJS);
  });

  test(
    'buffer samples refresh on recovery and throttle progress events',
    () async {
      final runtime = WebVideoPlayerRuntime(81236);
      final ends = <int>[];
      final events = runtime.events.listen((event) {
        final ranges = event.buffered;
        if (ranges != null) ends.add(ranges.single.end.inMilliseconds);
      });
      final video = web.document.getElementById(
        'synctv-video-element-81236',
      ) as web.HTMLVideoElement;
      var end = 19.50;
      _metadata(video);
      _define(
        video,
        'buffered',
        JSObject()
          ..setProperty('length'.toJS, 1.toJS)
          ..setProperty('start'.toJS, ((JSNumber _) => 19.toJS).toJS)
          ..setProperty('end'.toJS, ((JSNumber _) => end.toJS).toJS),
      );
      void emit(String type) => video.dispatchEvent(web.Event(type));
      try {
        emit('loadedmetadata');
        emit('waiting');
        end = 20.75;
        emit('playing');
        emit('playing');
        end = 26;
        emit('progress');
        emit('timeupdate');
        await Future<void>.delayed(Duration.zero);
        expect(ends, [19500, 20750]);
        await Future<void>.delayed(const Duration(milliseconds: 800));
        emit('timeupdate');
        await Future<void>.delayed(Duration.zero);
        expect(ends, [19500, 20750, 26000]);
      } finally {
        await events.cancel();
        await runtime.dispose();
      }
    },
  );

  test(
    'desktop, not ready, denied and ignored requests retain inline video',
    () async {
      final video = web.HTMLVideoElement();
      final mode = WebVideoFullscreen(video);
      web.document.body!.append(video);
      try {
        _define(video, 'webkitEnterFullscreen', (() {}).toJS);
        _device('iPhone', 5);
        expect(mode.enter(), isFalse);
        _metadata(video);
        _device('Macintosh', 0);
        expect(mode.enter(), isFalse);
        _device('Macintosh', 5);
        _define(video, 'webkitSupportsFullscreen', false.toJS);
        expect(mode.enter(), isFalse);
        _define(video, 'webkitSupportsFullscreen', true.toJS);
        void deny() => throw StateError('denied');
        _define(video, 'webkitEnterFullscreen', deny.toJS);
        expect(mode.enter(), isFalse);
        expect(video.controls, isFalse);
        _define(video, 'webkitEnterFullscreen', (() {}).toJS);
        fakeAsync((clock) {
          var declined = 0;
          expect(mode.enter(onUnavailable: () => declined++), isTrue);
          expect(mode.interactionPending, isTrue);
          clock.elapse(const Duration(seconds: 2));
          expect(declined, 1);
          expect(mode.interactionPending, isFalse);
          expect(video.controls, isFalse);
          expect(mode.enter(onUnavailable: () => declined++), isTrue);
          mode.reset();
          clock.elapse(const Duration(seconds: 2));
          expect(declined, 1);
        });
      } finally {
        mode.reset();
        video.remove();
      }
    },
  );

  test(
    'native controls only report user actions, including exit once',
    () async {
      _device('iPhone', 5);
      final video = web.HTMLVideoElement()..playsInline = true;
      final mode = WebVideoFullscreen(video);
      web.document.body!.append(video);
      _metadata(video);
      void emit(String type) => video.dispatchEvent(web.Event(type));
      var calls = 0;
      _define(
        video,
        'webkitEnterFullscreen',
        (() {
          calls++;
          emit('webkitbeginfullscreen');
        }).toJS,
      );
      final actions = <Object>[];
      try {
        fakeAsync((clock) {
          void wait() => clock.elapse(const Duration(seconds: 2));
          void playing(bool value) {
            _define(video, 'paused', (!value).toJS);
            emit(value ? 'play' : 'pause');
          }

          expect(
            mode.enter(
              onUnavailable: () => actions.add('denied'),
              onPlaybackChanged: actions.add,
              onSeek: actions.add,
              onExit: () => actions.add('exit'),
            ),
            isTrue,
          );
          expect(calls, 1);
          expect(mode.enter(), isTrue);
          expect(calls, 1);
          expect(video.controls, isTrue);
          expect(video.currentTime, 19.25);
          mode.playbackCommand(false);
          playing(false);
          wait();
          mode.playbackCommand(true);
          playing(true);
          wait();
          mode.seekCommand(30);
          video.currentTime = 30;
          emit('seeked');
          wait();
          expect(actions, isEmpty);
          playing(false);
          expect(mode.interactionPending, isTrue);
          _define(video, 'seeking', true.toJS);
          emit('seeking');
          wait();
          expect(mode.interactionPending, isTrue);
          _define(video, 'seeking', false.toJS);
          video.currentTime = 51.125;
          emit('seeked');
          expect(mode.interactionPending, isFalse);
          playing(true);
          wait();
          playing(false);
          wait();
          playing(true);
          wait();
          playing(false);
          emit('webkitendfullscreen');
          expect(mode.interactionPending, isFalse);
          emit('webkitendfullscreen');
          emit('seeked');
          wait();
          expect(actions, [
            const Duration(milliseconds: 51125),
            false,
            true,
            'exit',
          ]);
          expect(video.controls, isFalse);
          expect(video.playsInline, isTrue);
          expect(video.currentTime, 51.125);
        });
      } finally {
        mode.reset();
        video.remove();
      }
    },
  );

  test(
    'native HLS attaches the resume time outside the signed query',
    () async {
      _device('Macintosh', 5);
      const source =
          'https://fixture.invalid/api/violet-mkv/v1/smooth.m3u8'
          '/api/playback-providers/room/alist/v1/files/direct/0'
          '?sig=sample%2Bvalue&uid=one&exp=2000000000';
      final runtime = WebVideoPlayerRuntime(81235);
      addTearDown(runtime.dispose);
      final video = web.document.getElementById(
        'synctv-video-element-81235',
      ) as web.HTMLVideoElement;
      _define(video, 'src', ''.toJS);
      _define(video, 'canPlayType', ((JSString _) => 'probably'.toJS).toJS);
      await runtime.open(
        Media(
          source,
          extras: const {'formatHint': 'hls', 'startSeconds': 306.25},
        ),
      );
      expect(runtime.hasActiveEngineForTesting, isFalse);
      expect(video.src, '$source#t=306.250');
    },
  );

  test('touch Mac user agent uses native HLS on the existing video', () async {
    _device('Macintosh', 5);
    const source = 'https://fixture.invalid/api/violet-mkv/v1/master.m3u8';
    final runtime = WebVideoPlayerRuntime(81234);
    final events = runtime.events.listen((_) {});
    final video = web.document.getElementById(
      'synctv-video-element-81234',
    ) as web.HTMLVideoElement;
    _metadata(video);
    _define(video, 'src', ''.toJS);
    _define(video, 'canPlayType', ((JSString _) => 'probably'.toJS).toJS);
    var entered = false;
    var exited = false;
    _define(
      video,
      'webkitEnterFullScreen',
      (() {
        entered = true;
        video.dispatchEvent(web.Event('webkitbeginfullscreen'));
      }).toJS,
    );
    _define(
      video,
      'webkitExitFullscreen',
      (() {
        exited = true;
      }).toJS,
    );
    try {
      await runtime.open(Media(source, extras: const {'formatHint': 'hls'}));
      video.dispatchEvent(web.Event('loadedmetadata'));
      await Future<void>.delayed(Duration.zero);
      expect(runtime.hasActiveEngineForTesting, isFalse);
      expect(runtime.supportsNativeFullscreen, isTrue);
      expect(runtime.enterNativeFullscreen(), isTrue);
      expect(entered, isTrue);
      expect(video.src, source);
      expect(video.isConnected, isTrue);
    } finally {
      await events.cancel();
      await runtime.dispose();
    }
    expect(exited, isTrue);
    expect(runtime.enterNativeFullscreen(), isFalse);
  });
}
