@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_video_player_media_kit/synctv_video_player_media_kit.dart';
import 'package:video_player/video_player.dart';
import 'package:web/web.dart' as web;

// Run on Chrome with the loopback URL printed by tool/mkv/fixture-server.mjs
// and SYNCTV_WEB_PLAYBACK_ENGINE_ASSET_BASE serving frontend/web/ over CORS.
const _fixture = String.fromEnvironment('SYNCTV_WEB_MKV_FIXTURE');

int _decodedAudioBytes(web.HTMLVideoElement video) =>
    video
        .getProperty<JSNumber?>('webkitAudioDecodedByteCount'.toJS)
        ?.toDartInt ??
    0;

int _presentedFrames(web.HTMLVideoElement video) {
  final quality = video.getVideoPlaybackQuality();
  return quality.totalVideoFrames - quality.droppedVideoFrames;
}

void main() {
  SyncTvVideoPlayerMediaKit.ensureInitialized(web: true);
  testWidgets(
    'MKV HLS decodes audio and video across a seek and toggles sharpening',
    (tester) async {
      final base = Uri.parse(_fixture);
      expect(base.scheme, 'http');
      expect(base.host, '127.0.0.1');
      final controller = VideoPlayerController.networkUrl(
        base.resolve(
          '/api/violet-mkv/v1/master.m3u8/api/playback-providers/test/'
          'alist/v1/files/violet_mkv/0?sig=alpha&uid=one&exp=2000000000',
        ),
        httpHeaders: const {syncTvVideoFormatHeader: 'hls'},
      );
      addTearDown(controller.dispose);
      await tester.runAsync(
        () => controller.initialize().timeout(const Duration(seconds: 30)),
      );
      await tester.pumpWidget(
        MaterialApp(home: Center(child: VideoPlayer(controller))),
      );
      await tester.pump();
      final video = web.document.querySelector('video') as web.HTMLVideoElement;
      expect(video.videoWidth, 160);
      expect(video.videoHeight, 90);
      expect(controller.value.duration.inMilliseconds, closeTo(612028, 50));
      final sharpening = controller.videoSharpening!;
      final filter = video.style.filter;
      expect(sharpening.sharpeningEnabled, isTrue);
      expect(filter, contains('-sharpen'));
      expect(web.document.querySelector('filter feConvolveMatrix'), isNotNull);
      sharpening.sharpeningEnabled = false;
      expect(video.style.filter, isEmpty);
      expect(web.document.querySelector('filter feConvolveMatrix'), isNull);
      sharpening.sharpeningEnabled = true;
      expect(video.style.filter, filter);

      await tester.runAsync(() async {
        // Keep the headless player silent. Test the decoder counters, not
        // system audio or the existence of an AAC declaration in a manifest.
        await controller.setVolume(0);
        await controller.play();
        for (final position in [0.0, 599.8]) {
          final beforeAudio = _decodedAudioBytes(video);
          final beforeFrames = _presentedFrames(video);
          if (position > 0) {
            await controller.seekTo(const Duration(milliseconds: 599800));
          }
          final deadline = DateTime.now().add(const Duration(seconds: 15));
          while (DateTime.now().isBefore(deadline) &&
              video.error == null &&
              (video.currentTime < position + 1.2 ||
                  _presentedFrames(video) < beforeFrames + 4 ||
                  _decodedAudioBytes(video) <= beforeAudio)) {
            await Future<void>.delayed(const Duration(milliseconds: 80));
          }
          final audio = _decodedAudioBytes(video) - beforeAudio;
          final frames = _presentedFrames(video) - beforeFrames;
          debugPrint(
            'MKV fixture: t=${video.currentTime}, +$frames video frames, '
            '+$audio decoded audio bytes, muted=${video.muted}',
          );
          expect(video.error, isNull);
          expect(controller.value.errorDescription, isNull);
          expect(video.currentTime, greaterThanOrEqualTo(position + 1.2));
          expect(frames, greaterThanOrEqualTo(4));
          expect(audio, greaterThan(0));
        }
        await controller.pause();
      });
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
      expect(video.style.filter, isEmpty);
      expect(web.document.querySelector('filter feConvolveMatrix'), isNull);
    },
    skip: _fixture.isEmpty,
  );
}
