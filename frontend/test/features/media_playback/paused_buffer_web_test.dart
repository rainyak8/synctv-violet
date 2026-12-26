@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:synctv_video_player_media_kit/src/web_video_player_runtime.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:web/web.dart' as web;

void _set(web.HTMLVideoElement video, String key, JSAny? value) {
  final descriptor = JSObject()
    ..setProperty('configurable'.toJS, true.toJS)
    ..setProperty('writable'.toJS, true.toJS)
    ..setProperty('value'.toJS, value);
  globalContext
      .getProperty<JSObject>('Object'.toJS)
      .callMethod<JSAny?>('defineProperty'.toJS, video, key.toJS, descriptor);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  var id = 501400;
  for (final (paused, seeking, ready) in [
    (true, false, 4),
    (false, false, 4),
    (true, true, 4),
    (true, false, 1),
  ]) {
    test(
      'canplay refresh paused=$paused seeking=$seeking ready=$ready',
      () async {
        final runtime = WebVideoPlayerRuntime(++id);
        final events = <VideoEvent>[];
        final sub = runtime.events.listen(events.add);
        final video = web.document.getElementById(
          'synctv-video-element-$id',
        ) as web.HTMLVideoElement;
        try {
          // Shadow src on the element. No network request is made.
          _set(video, 'src', ''.toJS);
          _set(video, 'duration', 60.toJS);
          _set(video, 'videoWidth', 640.toJS);
          _set(video, 'readyState', 1.toJS);
          _set(video, 'seeking', false.toJS);
          _set(video, 'paused', true.toJS);
          final buffered = JSObject()
            ..setProperty('length'.toJS, 0.toJS)
            ..setProperty('start'.toJS, ((JSNumber _) => 7.0.toJS).toJS)
            ..setProperty('end'.toJS, ((JSNumber _) => 7.75.toJS).toJS);
          _set(video, 'buffered', buffered);
          await runtime.open(
            Media(
              'http://127.0.0.1:19128/fixture.mp4',
              extras: const {'formatHint': 'mp4'},
            ),
          );
          video.dispatchEvent(web.Event('loadedmetadata'));
          // Start sampling with an empty range. No timeupdate will follow.
          video.dispatchEvent(web.Event('progress'));
          buffered.setProperty('length'.toJS, 1.toJS);
          _set(video, 'readyState', ready.toJS);
          _set(video, 'seeking', seeking.toJS);
          _set(video, 'paused', paused.toJS);
          video.dispatchEvent(web.Event('canplay'));
          video.dispatchEvent(web.Event('canplay'));
          await Future<void>.delayed(Duration.zero);
          final ranges = events.where(
            (e) => e.eventType == VideoEventType.bufferingUpdate,
          );
          if (paused && !seeking && ready >= 2) {
            expect(ranges, hasLength(1));
            expect(
              ranges.single.buffered!.single.start,
              const Duration(seconds: 7),
            );
            expect(
              ranges.single.buffered!.single.end,
              const Duration(milliseconds: 7750),
            );
          } else {
            expect(ranges, isEmpty);
          }
        } finally {
          await sub.cancel();
          await runtime.dispose();
        }
      },
    );
  }
}
