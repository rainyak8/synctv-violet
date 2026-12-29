@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/room/application/player_volume_preferences_controller.dart';
import 'package:synctv_app/features/room/application/subtitle_selection_controller.dart';
import 'package:synctv_app/features/room/application/subtitle_source.dart';
import 'package:synctv_app/features/room/presentation/widgets/custom_video_player.dart';
import 'package:synctv_app/l10n/app_localizations.dart';
import 'package:synctv_video_player_media_kit/synctv_video_player_media_kit.dart';
import 'package:video_player/video_player.dart';
import 'package:web/web.dart' as web;

// Run on Chrome with the loopback URL printed by tool/mkv/fixture-server.mjs
// and SYNCTV_WEB_PLAYBACK_ENGINE_ASSET_BASE serving frontend/web/ over CORS.
const _fixture = String.fromEnvironment('SYNCTV_WEB_MKV_FIXTURE');

final class _NoExternalSubtitles implements SubtitleSource {
  @override
  Future<Uint8List?> load(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async => null;
}

final class _VolumeStore implements PlayerVolumePreferencesStore {
  @override
  Future<PlayerVolumePreferenceValues> load() async =>
      const PlayerVolumePreferenceValues(volume: 0);

  @override
  Future<void> save(PlayerVolumePreferenceValues values) async {}
}

web.VTTCue? _activeCue(web.HTMLVideoElement video) {
  for (var i = 0; i < video.textTracks.length; i++) {
    final track = video.textTracks.getProperty<web.TextTrack>(i.toJS);
    final cues = track.activeCues;
    if (track.mode == 'showing' && cues != null && cues.length > 0) {
      return cues.getProperty<web.VTTCue>(0.toJS);
    }
  }
  return null;
}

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
    'an explicit MKV subtitle follows the viewer from original to HD and back',
    (tester) async {
      final base = Uri.parse(_fixture);
      expect(base.scheme, 'http');
      expect(base.host, '127.0.0.1');
      final selection = SubtitleSelectionController();
      addTearDown(selection.dispose);
      final volume = PlayerVolumePreferencesController(store: _VolumeStore());
      addTearDown(volume.dispose);
      await volume.load();
      const identity = 'synthetic-mkv';
      for (final (index, name) in ['master', 'text-hd', 'master'].indexed) {
        final controller = VideoPlayerController.networkUrl(
          base.resolve(
            '/api/violet-mkv/v1/$name.m3u8/api/playback-providers/test/'
            'alist/v1/files/violet_mkv/0?sig=gamma&uid=one&exp=2000000000',
          ),
          httpHeaders: const {
            syncTvVideoFormatHeader: 'hls',
            syncTvVideoStartHeader: '302.5',
          },
        );
        try {
          await tester.runAsync(
            () => controller.initialize().timeout(const Duration(seconds: 30)),
          );
          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: CustomVideoPlayer(
                  controller: controller,
                  title: 'MKV',
                  subtitleSource: _NoExternalSubtitles(),
                  volumePreferences: volume,
                  subtitleSelection: selection,
                  playbackResourceIdentity: identity,
                ),
              ),
            ),
          );
          await tester.pump();
          final video =
              web.document.querySelector('video') as web.HTMLVideoElement;
          final embedded = controller.embeddedSubtitles!;
          expect(embedded.embeddedSubtitleTracks.map((track) => track.id), [
            'mkv:3',
            'mkv:4',
          ]);
          if (index == 0) selection.select(identity, 'mkv:4');
          await tester.runAsync(() async {
            await controller.setVolume(0);
            await controller.play();
            final deadline = DateTime.now().add(const Duration(seconds: 10));
            while (DateTime.now().isBefore(deadline) &&
                video.error == null &&
                (video.currentTime < 303 ||
                    _presentedFrames(video) < 4 ||
                    _decodedAudioBytes(video) == 0 ||
                    _activeCue(video)?.text != 'English 300')) {
              await Future<void>.delayed(const Duration(milliseconds: 80));
            }
            await controller.pause();
            expect(video.error, isNull);
            expect(video.currentTime, inInclusiveRange(303, 315));
            expect(_presentedFrames(video), greaterThanOrEqualTo(4));
            expect(_decodedAudioBytes(video), greaterThan(0));
            expect(embedded.selectedEmbeddedSubtitleTrackId, 'mkv:4');
            final cue = _activeCue(video);
            expect(cue?.text, 'English 300', reason: name);
            expect(cue!.startTime, closeTo(300, 0.1));
          });
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(controller.dispose);
        }
      }
    },
    skip: _fixture.isEmpty,
  );

  testWidgets(
    'a mid-film MKV join loads the target first and preserves subtitles',
    (tester) async {
      final base = Uri.parse(_fixture);
      expect(base.scheme, 'http');
      expect(base.host, '127.0.0.1');
      web.window.performance.clearResourceTimings();
      final elapsed = Stopwatch()..start();
      final controller = VideoPlayerController.networkUrl(
        base.resolve(
          '/api/violet-mkv/v1/master.m3u8/api/playback-providers/test/'
          'alist/v1/files/violet_mkv/0?sig=beta&uid=two&exp=2000000000',
        ),
        httpHeaders: const {
          syncTvVideoFormatHeader: 'hls',
          syncTvVideoStartHeader: '302.5',
        },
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
      final subtitles = controller.embeddedSubtitles!;
      subtitles.selectEmbeddedSubtitleTrack(
        subtitles.embeddedSubtitleTracks.first.id,
      );
      bool hasSubtitle() {
        for (var i = 0; i < video.textTracks.length; i++) {
          final track = video.textTracks.getProperty<web.TextTrack>(i.toJS);
          if ((track.activeCues?.length ?? 0) > 0) return true;
        }
        return false;
      }

      await tester.runAsync(() async {
        await controller.setVolume(0);
        await controller.play();
        final readyMs = elapsed.elapsedMilliseconds;
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (DateTime.now().isBefore(deadline) &&
            video.error == null &&
            (video.currentTime < 303.5 ||
                _presentedFrames(video) < 4 ||
                _decodedAudioBytes(video) == 0 ||
                !hasSubtitle())) {
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
        final segments = web.window.performance
            .getEntriesByType('resource')
            .toDart
            .map((entry) => Uri.parse(entry.name).path)
            .where((path) => path.startsWith('/api/violet-mkv/v1/v-'));
        // Each GOP spans 4.004 seconds in the deterministic fixture.
        expect(segments.first, contains('/v-75.ts/'));
        expect(video.error, isNull);
        expect(video.currentTime, greaterThanOrEqualTo(303.5));
        expect(_presentedFrames(video), greaterThanOrEqualTo(4));
        expect(_decodedAudioBytes(video), greaterThan(0));
        expect(hasSubtitle(), isTrue);
        debugPrint(
          'MKV mid-film: play ready in ${readyMs}ms, t=${video.currentTime}, '
          '${_presentedFrames(video)} video frames, '
          '${_decodedAudioBytes(video)} decoded audio bytes, active subtitles',
        );
        await controller.pause();
      });
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
    },
    skip: _fixture.isEmpty,
  );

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
