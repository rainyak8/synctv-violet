@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:synctv_video_player_media_kit/src/web_video_player_runtime.dart';
import 'package:synctv_video_player_media_kit/synctv_video_player_media_kit.dart';
import 'package:video_player/video_player.dart' show VideoPlayerController;
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:web/web.dart' as web;

// Substitute decoder counters on the runtime's own element. Shadow src to
// ensure the test never contacts a media server.
void _set(web.HTMLVideoElement video, String key, Object? value) {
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
  TestWidgetsFlutterBinding.ensureInitialized();
  var id = 98750;
  const url = 'https://fixture.baidupcs.com/file?sign=private';
  final media = Media(url, extras: const {'formatHint': 'violet-direct-mkv'});
  final mp4 = Media(url, extras: const {'formatHint': 'violet-direct-mp4'});

  for (final mode in [
    'denied',
    'expired',
    'busy',
    'invalid-range',
    'changed-src',
    'superseded',
    'decode',
  ]) {
    test('local reader closes only its own rejected media ($mode)', () async {
      final original = globalContext.getProperty<JSAny?>('VioletReader'.toJS);
      final api = JSObject();
      final runtime = WebVideoPlayerRuntime(++id);
      final video = web.document.getElementById(
        'synctv-video-element-$id',
      ) as web.HTMLVideoElement;
      final origin = web.window.location.origin;
      final source =
          '$origin/api/playback-providers/room/alist/ver/files/direct/0?sig=private&uid=viewer&exp=4102444800';
      final local =
          '$origin/__violet_stream__/abcdef0123456789abcdef0123456789';
      var clears = 0, released = 0;
      final errors = <PlatformException>[];
      final sub = runtime.events.listen(
        (_) {},
        onError: (Object error) {
          errors.add(error as PlatformException);
        },
      );
      _set(video, 'src', '');
      video.setProperty(
        'removeAttribute'.toJS,
        ((JSString key) {
          if (key.toDart == 'src') {
            clears++;
            _set(video, 'src', '');
          }
        }).toJS,
      );
      JSObject? first;
      final stats = JSObject()
        ..setProperty('mode'.toJS, 'ranges'.toJS)
        ..setProperty('delivered'.toJS, 32768.toJS);
      late web.AbortSignal grant;
      api.setProperty(
        'open'.toJS,
        ((
              JSString url,
              JSString format,
              web.HTMLVideoElement element,
              web.AbortSignal signal,
              JSObject options,
            ) {
              if (first != null) return Future<JSObject?>.value(null).toJS;
              first = options;
              grant = signal;
              final handle = JSObject()
                ..setProperty('stats'.toJS, (() => stats).toJS)
                ..setProperty('url'.toJS, local.toJS)
                ..setProperty(
                  'dispose'.toJS,
                  (() {
                    released++;
                  }).toJS,
                )
                ..setProperty(
                  'failed'.toJS,
                  (() {
                    released++;
                  }).toJS,
                );
              return Future<JSObject?>.value(handle).toJS;
            })
            .toJS,
      );
      globalContext.setProperty('VioletReader'.toJS, api);
      try {
        await runtime.open(
          Media(
            source,
            extras: const {'formatHint': 'mp4', 'startSeconds': 80.3},
          ),
        );
        expect(video.src, '$local#t=80.300');
        expect(runtime.openingIndexBytes, 0);
        video.dispatchEvent(web.Event('progress'));
        expect(runtime.nativeOpeningProgress, 0);
        stats.setProperty('indexBytes'.toJS, 524288.toJS);
        expect(runtime.openingIndexBytes, 32768);
        stats.setProperty('delivered'.toJS, 600000.toJS);
        expect(runtime.openingIndexBytes, 524288);
        stats.setProperty('mode'.toJS, 'closed'.toJS);
        expect(runtime.openingIndexBytes, 0);
        stats.setProperty('mode'.toJS, 'ranges'.toJS);
        void fail(String code) =>
            first!.callMethod<JSAny?>('onFailure'.toJS, code.toJS);
        void decodeError() {
          _set(video, 'error', {'code': 3, 'message': 'decoder failed'});
          video.dispatchEvent(web.Event('error'));
        }

        if (mode == 'decode') {
          decodeError();
          await Future<void>.delayed(Duration.zero);
          expect(video.src, '$source#t=80.300');
          expect(grant.aborted, isTrue);
          expect(released, 1);
          fail('denied');
          expect(video.src, '$source#t=80.300');
          expect(errors, isEmpty);
          return;
        }
        if (mode == 'changed-src' || mode == 'superseded') {
          final next = '$local-new';
          if (mode == 'superseded') {
            await runtime.open(
              Media(next, extras: const {'formatHint': 'mp4'}),
            );
          } else {
            _set(video, 'src', next);
          }
          final before = clears;
          fail('denied');
          await Future<void>.delayed(Duration.zero);
          expect(video.src, next);
          expect(runtime.openingIndexBytes, 0);
          expect(clears, before);
          expect(errors, isEmpty);
          return;
        }
        if (mode == 'denied' || mode == 'expired') {
          _set(video, 'readyState', 4);
          _set(video, 'videoWidth', 1280);
          _set(video, 'duration', 120.0);
          video.dispatchEvent(web.Event('loadedmetadata'));
        }
        final before = clears;
        fail(mode);
        fail(mode);
        decodeError();
        await Future<void>.delayed(Duration.zero);
        expect(video.src, isEmpty);
        expect(runtime.openingIndexBytes, 0);
        expect(clears, before + 1);
        expect(grant.aborted, isTrue);
        expect(released, 1);
        expect(errors.single.code, switch (mode) {
          'busy' => 'media_reader_busy',
          'invalid-range' => 'media_reader_invalid_range',
          _ => 'media_access_denied',
        });
        expect(errors.single.toString(), isNot(contains('private')));
        await runtime.open(
          Media('$local-new', extras: const {'formatHint': 'mp4'}),
        );
        expect(video.src, '$local-new');
      } finally {
        globalContext.setProperty('VioletReader'.toJS, original);
        await sub.cancel();
        await runtime.dispose();
      }
    });
  }

  for (final accept in [true, false]) {
    test(
      'file reader passes the room clock and releases the session, accepted=$accept',
      () async {
        final api = JSObject();
        final original = globalContext.getProperty<JSAny?>('VioletReader'.toJS);
        const local = '/__violet_stream__/1234567890abcdef1234567890abcdef';
        final localUrl = '${web.window.location.origin}$local';
        var calls = 0, disposals = 0;
        web.AbortSignal? received;
        final runtime = WebVideoPlayerRuntime(++id);
        final video = web.document.getElementById(
          'synctv-video-element-$id',
        ) as web.HTMLVideoElement;
        _set(video, 'src', '');
        api.setProperty(
          'open'.toJS,
          ((
                JSString source,
                JSString format,
                web.HTMLVideoElement element,
                web.AbortSignal signal,
              ) {
                expect(source.toDart, url);
                expect(format.toDart, 'mp4');
                expect(element, video);
                received = signal;
                calls++;
                final handle = JSObject();
                handle.setProperty('url'.toJS, localUrl.toJS);
                handle.setProperty(
                  'dispose'.toJS,
                  (() {
                    disposals++;
                  }).toJS,
                );
                return Future<JSObject?>.value(accept ? handle : null).toJS;
              })
              .toJS,
        );
        globalContext.setProperty('VioletReader'.toJS, api);
        try {
          await runtime.open(
            Media(
              url,
              extras: const {
                'formatHint': 'violet-direct-mp4',
                'startSeconds': 80.3,
              },
            ),
          );
          expect(calls, 1);
          expect(video.src, '${accept ? localUrl : url}#t=80.300');
          await runtime.open(
            Media(url, extras: const {'formatHint': 'mp4', 'isLive': 'true'}),
          );
          expect(calls, 1);
          expect(video.src, url);
          expect(received!.aborted, isTrue);
          expect(disposals, accept ? 1 : 0);
        } finally {
          globalContext.setProperty('VioletReader'.toJS, original);
          await runtime.dispose();
        }
      },
    );
  }

  for (final reason in [
    'denied',
    'expired',
    'busy',
    'range-hidden',
    'network',
  ]) {
    test('reader failure $reason does not retry a refused URL', () async {
      final api = JSObject();
      final original = globalContext.getProperty<JSAny?>('VioletReader'.toJS);
      final runtime = WebVideoPlayerRuntime(++id);
      final video = web.document.getElementById(
        'synctv-video-element-$id',
      ) as web.HTMLVideoElement;
      _set(video, 'src', '');
      final errors = <PlatformException>[];
      final sub = runtime.events.listen(
        (_) {},
        onError: (Object e) {
          errors.add(e as PlatformException);
        },
      );
      JSObject? previous;
      api.setProperty(
        'open'.toJS,
        ((
              JSString source,
              JSString format,
              web.HTMLVideoElement element,
              web.AbortSignal signal,
              JSObject options,
            ) {
              if (previous == null) {
                options.callMethod<JSAny?>('onFailure'.toJS, reason.toJS);
              } else {
                // A delayed response from the previous grant cannot reject the next.
                previous!.callMethod<JSAny?>('onFailure'.toJS, 'denied'.toJS);
              }
              previous = options;
              return Future<JSObject?>.value(null).toJS;
            })
            .toJS,
      );
      globalContext.setProperty('VioletReader'.toJS, api);
      try {
        await runtime.open(mp4);
        await Future<void>.delayed(Duration.zero);
        if (reason == 'denied' || reason == 'expired' || reason == 'busy') {
          expect(video.src, isEmpty);
          expect(
            errors.single.code,
            reason == 'busy' ? 'media_reader_busy' : 'media_access_denied',
          );
          expect(errors.single.message, isNot(contains('sign=')));
        } else {
          expect(video.src, url);
          expect(errors, isEmpty);
        }
        await runtime.open(
          Media('$url&new=1', extras: const {'formatHint': 'mp4'}),
        );
        expect(video.src, '$url&new=1');
      } finally {
        globalContext.setProperty('VioletReader'.toJS, original);
        await sub.cancel();
        await runtime.dispose();
      }
    });
  }

  test(
    'direct fragments preserve the signed URL and ignore unsafe hints',
    () async {
      final runtime = WebVideoPlayerRuntime(++id);
      addTearDown(runtime.dispose);
      final video = web.document.getElementById(
        'synctv-video-element-$id',
      ) as web.HTMLVideoElement;
      _set(video, 'src', '');
      const signed = '$url&escaped=x%2By%2Fz';
      for (final start in [0, -1, double.nan, double.infinity, 3.25]) {
        await runtime.open(
          Media(
            signed,
            extras: {'formatHint': 'violet-direct-mkv', 'startSeconds': start},
          ),
        );
        expect(video.src, start == 3.25 ? '$signed#t=3.250' : signed);
      }
      await runtime.open(
        Media(
          signed,
          extras: const {
            'formatHint': 'violet-direct-mp4',
            'isLive': 'true',
            'startSeconds': 3.25,
          },
        ),
      );
      expect(video.src, signed);
    },
  );

  for (final hint in ['mp4', 'violet-direct-mp4']) {
    test(
      '$hint defers clock correction during a cold seek without waiting',
      () async {
        final runtime = WebVideoPlayerRuntime(++id);
        addTearDown(runtime.dispose);
        final events = <VideoEventType>[];
        final sub = runtime.events.listen((e) => events.add(e.eventType));
        addTearDown(sub.cancel);
        final video = web.document.getElementById(
          'synctv-video-element-$id',
        ) as web.HTMLVideoElement;
        _set(video, 'src', '');
        _set(video, 'readyState', 1);
        _set(video, 'videoWidth', 1280);
        _set(video, 'duration', 180.0);
        await runtime.open(Media(url, extras: {'formatHint': hint}));
        video.dispatchEvent(web.Event('loadedmetadata'));
        await Future<void>.delayed(Duration.zero);
        expect(events, contains(VideoEventType.initialized));
        _set(video, 'seeking', true);
        video.dispatchEvent(web.Event('seeking'));
        video.dispatchEvent(web.Event('seeking'));
        video.dispatchEvent(web.Event('seeked'));
        await Future<void>.delayed(Duration.zero);
        expect(
          events.where((e) => e == VideoEventType.bufferingStart),
          hasLength(1),
        );
        expect(events, isNot(contains(VideoEventType.bufferingEnd)));
        _set(video, 'readyState', 2);
        _set(video, 'seeking', false);
        video.dispatchEvent(web.Event('seeked'));
        await Future<void>.delayed(Duration.zero);
        expect(events.last, VideoEventType.bufferingEnd);
      },
    );
  }

  // Synthetic loopback server only. It serves a 12-second H.264 + AAC
  // sample with Range support and rejects changed queries and custom headers.
  const fixture = String.fromEnvironment('SYNCTV_WEB_DIRECT_FIXTURE');
  for (final (format, hint) in [
    ('mp4', 'violet-direct-mp4'),
    ('mp4', 'mp4'),
    ('mkv', 'violet-direct-mkv'),
  ]) {
    test('$hint starts mid-film and remains seekable in Chrome', () async {
      final base = Uri.parse(fixture);
      expect(base.scheme, 'http');
      expect(base.host, '127.0.0.1');
      SyncTvVideoPlayerMediaKit.ensureInitialized(web: true);
      final uri = base.resolve(
        'original.$format?sig=test%2Babc%2Fdef&uid=viewer&exp=2000000000',
      );
      final controller = VideoPlayerController.networkUrl(
        uri,
        httpHeaders: {
          syncTvVideoFormatHeader: hint,
          syncTvVideoStartHeader: '7.25',
        },
      );
      addTearDown(controller.dispose);
      await controller.initialize().timeout(const Duration(seconds: 7));
      final video = web.document.querySelector('video') as web.HTMLVideoElement;
      expect(video.src, '$uri#t=7.250');
      expect((await controller.position)!.inMilliseconds, closeTo(7250, 10));
      expect(controller.dataSource, uri.toString());
      await controller.setVolume(0);
      await controller.play().timeout(const Duration(seconds: 4));
      final end = DateTime.now().add(const Duration(seconds: 5));
      while (video.currentTime < 9.5 && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(video.currentTime, greaterThanOrEqualTo(9.5));
      expect(controller.value.hasError, isFalse);
      expect(video.getVideoPlaybackQuality().totalVideoFrames, greaterThan(0));
      await controller.pause();
      await controller.seekTo(const Duration(seconds: 1));
      expect(video.currentTime, closeTo(1, 0.01));
    }, skip: fixture.isEmpty);
  }

  Future<void> withDirectVideo(
    String format,
    Future<void> Function(
      web.HTMLVideoElement video,
      Future<void> Function(int) tick,
      List<Object> errors,
    )
    check, {
    int? audioBytes,
    int? audioTracks,
  }) async {
    final runtime = WebVideoPlayerRuntime(++id);
    final errors = <Object>[];
    final subscription = runtime.events.listen((_) {}, onError: errors.add);
    final video = web.document.getElementById(
      'synctv-video-element-$id',
    ) as web.HTMLVideoElement;
    try {
      _set(video, 'src', '');
      _set(video, 'paused', false);
      _set(video, 'seeking', false);
      _set(video, 'readyState', 4);
      _set(video, 'videoWidth', 1280);
      _set(video, 'duration', 120.0);
      _set(video, 'webkitAudioDecodedByteCount', audioBytes);
      _set(video, 'mozHasAudio', null);
      _set(
        video,
        'audioTracks',
        audioTracks == null ? null : {'length': audioTracks},
      );
      final tick = await _openWithTicks(
        runtime,
        Media(url, extras: {'formatHint': 'violet-direct-$format'}),
      );
      video.dispatchEvent(web.Event('loadedmetadata'));
      await tick(0);
      await check(video, tick, errors);
    } finally {
      await subscription.cancel();
      await runtime.dispose();
    }
  }

  for (final format in ['mp4', 'm4v', 'webm']) {
    test('silent $format keeps playing without an audio track', () async {
      await withDirectVideo(
        format,
        (video, tick, errors) async {
          for (var i = 1; i <= 5; i++) {
            _set(video, 'currentTime', i);
            await tick(1);
          }
          expect(errors, isEmpty);
        },
        audioBytes: 0,
        audioTracks: 0,
      );
    });
  }

  for (final tracks in [null, 0, 1]) {
    test(
      'MKV without decoder counters needs a positive track count: $tracks',
      () async {
        await withDirectVideo('mkv', (video, tick, errors) async {
          for (var i = 1; i <= 2; i++) {
            _set(video, 'currentTime', i);
            await tick(1);
          }
          if (tracks == 1) {
            expect(errors, isEmpty);
          } else {
            expect(
              (errors.single as PlatformException).code,
              'direct_audio_unavailable',
            );
          }
        }, audioTracks: tracks);
      },
    );
  }

  test('a slow range seek can finish while progress continues', () async {
    await withDirectVideo('mp4', (video, tick, errors) async {
      _set(video, 'seeking', true);
      _set(video, 'readyState', 1);
      _set(video, 'currentTime', 80);
      for (var i = 0; i < 5; i++) {
        video.dispatchEvent(web.Event('progress'));
        await tick(4);
      }
      expect(errors, isEmpty);
      _set(video, 'seeking', false);
      _set(video, 'readyState', 4);
      _set(video, 'currentTime', 81);
      await tick(1);
      await tick(11);
      expect(errors, isEmpty);
      await tick(1);
      expect((errors.single as PlatformException).code, 'direct_stalled');
    });
  });

  for (final progress in [false, true]) {
    test(
      'a stuck seek has a hard limit even with progress=$progress',
      () async {
        await withDirectVideo('mp4', (video, tick, errors) async {
          _set(video, 'seeking', true);
          _set(video, 'readyState', 1);
          final limit = progress ? 24 : 12;
          for (var i = 1; i < limit; i++) {
            if (progress) video.dispatchEvent(web.Event('progress'));
            await tick(1);
          }
          expect(errors, isEmpty);
          await tick(1);
          expect((errors.single as PlatformException).code, 'direct_stalled');
        });
      },
    );
  }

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
