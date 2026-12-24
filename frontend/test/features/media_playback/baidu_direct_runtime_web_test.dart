@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:synctv_video_player_media_kit/src/web_video_player_runtime.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:web/web.dart' as web;

// Substitute decoder counters on the runtime's own element. Shadow src to
// ensure the test never contacts a media server.
void _set(web.HTMLVideoElement video, String key, Object value) {
  globalContext
      .getProperty<JSObject>('Object'.toJS)
      .callMethod<JSAny?>(
        'defineProperty'.toJS,
        video,
        key.toJS,
        {'configurable': true, 'writable': true, 'value': value}.jsify(),
      );
}

Future<Future<void> Function(int)> _openWithTicks(
  WebVideoPlayerRuntime runtime,
  Media media,
) async {
  late Timer monitor;
  late void Function(Timer) sample;
  await runZoned(
    () => runtime.open(media),
    zoneSpecification: ZoneSpecification(
      createPeriodicTimer: (self, parent, zone, duration, callback) {
        sample = callback;
        return monitor = parent.createPeriodicTimer(
          zone,
          const Duration(days: 1),
          callback,
        );
      },
    ),
  );
  return (seconds) async {
    for (var i = 0; i < seconds && monitor.isActive; i++) {
      sample(monitor);
    }
    await Future<void>.delayed(Duration.zero);
  };
}

void main() {
  var id = 98750;
  const url = 'https://fixture.baidupcs.com/file?sign=private';
  final media = Media(url, extras: const {'formatHint': 'violet-direct-mkv'});
  final mp4 = Media(url, extras: const {'formatHint': 'violet-direct-mp4'});

  test('silent direct startup falls back after four empty samples', () async {
    final runtime = WebVideoPlayerRuntime(++id);
    final errors = <Object>[];
    final subscription = runtime.events.listen((_) {}, onError: errors.add);
    final video = web.document.getElementById(
      'synctv-video-element-$id',
    ) as web.HTMLVideoElement;
    try {
      _set(video, 'src', '');
      _set(video, 'readyState', 0);
      final tick = await _openWithTicks(runtime, mp4);
      await tick(3);
      expect(errors, isEmpty);
      await tick(1);
      expect((errors.single as PlatformException).code, 'direct_no_data');
      expect(errors.single.toString(), isNot(contains('private')));
      runtime.reportOpenError(StateError('private'), StackTrace.current);
      await tick(1);
      expect(errors, hasLength(1));
    } finally {
      await subscription.cancel();
      await runtime.dispose();
    }
  });

  test(
    'a slow start with progress and active scrubbing keep the stream',
    () async {
      final runtime = WebVideoPlayerRuntime(++id);
      final errors = <Object>[];
      final events = <VideoEvent>[];
      final subscription = runtime.events.listen(
        events.add,
        onError: errors.add,
      );
      final video = web.document.getElementById(
        'synctv-video-element-$id',
      ) as web.HTMLVideoElement;
      try {
        _set(video, 'src', '');
        _set(video, 'readyState', 0);
        final tick = await _openWithTicks(runtime, mp4);
        await tick(3);
        video.dispatchEvent(web.Event('progress'));
        await tick(3);
        expect(errors, isEmpty);
        _set(video, 'paused', false);
        _set(video, 'readyState', 4);
        _set(video, 'videoWidth', 1280);
        _set(video, 'duration', 120.0);
        video.dispatchEvent(web.Event('loadedmetadata'));
        video.dispatchEvent(web.Event('stalled'));
        await tick(0);
        expect(events.map((e) => e.eventType), [VideoEventType.initialized]);
        _set(video, 'seeking', true);
        _set(video, 'readyState', 1);
        video.dispatchEvent(web.Event('waiting'));
        for (var i = 1; i < 20; i++) {
          _set(video, 'currentTime', i);
          await tick(1);
        }
        expect(errors, isEmpty);
        _set(video, 'seeking', false);
        await tick(5);
        expect(errors, isEmpty);
        await tick(1);
        expect((errors.single as PlatformException).code, 'direct_stalled');
      } finally {
        await subscription.cancel();
        await runtime.dispose();
      }
    },
  );

  for (final hasAudio in [false, true]) {
    test('direct MKV needs current audio, hasAudio=$hasAudio', () async {
      final runtime = WebVideoPlayerRuntime(++id);
      final events = <VideoEvent>[];
      final errors = <Object>[];
      final subscription = runtime.events.listen(
        events.add,
        onError: errors.add,
      );
      final video = web.document.getElementById(
        'synctv-video-element-$id',
      ) as web.HTMLVideoElement;
      try {
        _set(video, 'src', '');
        _set(video, 'paused', true);
        _set(video, 'readyState', 4);
        _set(video, 'videoWidth', 1280);
        _set(video, 'duration', 120.0);
        _set(video, 'webkitAudioDecodedByteCount', 500);
        final tick = await _openWithTicks(runtime, media);

        video.dispatchEvent(web.Event('loadedmetadata'));
        await tick(0);
        expect(video.src, url);
        expect(video.getAttribute('crossorigin'), isNull);
        expect(
          events.any((event) => event.eventType == VideoEventType.initialized),
          isTrue,
        );
        await tick(20);
        expect(errors, isEmpty, reason: 'Pausing is intentional');
        _set(video, 'paused', false);
        if (hasAudio) _set(video, 'webkitAudioDecodedByteCount', 600);
        for (var t = 1; t <= 2; t++) {
          _set(video, 'currentTime', t);
          await tick(1);
        }
        if (hasAudio) {
          expect(errors, isEmpty);
          await tick(12);
          expect((errors.single as PlatformException).code, 'direct_stalled');
        } else {
          expect(
            (errors.single as PlatformException).code,
            'direct_audio_unavailable',
          );
        }
        expect(errors.single.toString(), isNot(contains('private')));
        await runtime.open(Media('https://example.invalid/proxy'));
        await tick(20);
        expect(errors, hasLength(1));
      } finally {
        await subscription.cancel();
        await runtime.dispose();
      }
    });
  }
}
