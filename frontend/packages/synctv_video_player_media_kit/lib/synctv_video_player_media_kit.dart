import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import 'src/cancellable_media_kit_video_player.dart';

export 'src/cancellable_media_kit_video_player.dart'
    show
        AdaptiveAudioTrackController,
        AdaptiveVideoTrackController,
        BrowserNativeFullscreenController,
        BrowserPictureInPictureController,
        CancellableMediaKitVideoPlayer,
        EmbeddedSubtitleController,
        LocalPlaybackRateController,
        MediaKitVideoPlayerRuntime,
        OpeningIndexController,
        VideoOutputController,
        VideoSharpeningController,
        syncTvVideoFormatHeader,
        syncTvVideoLiveHeader,
        syncTvVideoStartHeader;
export 'src/media_kit_player_handle.dart'
    show MediaKitPlayerHandle, RealMediaKitPlayerHandle;
export 'src/video_player_runtime.dart'
    show
        AdaptiveAudioTrackInfo,
        AdaptiveAudioTrackRuntime,
        AdaptiveAudioTrackSnapshot,
        AdaptiveVideoTrackInfo,
        AdaptiveVideoTrackRuntime,
        AdaptiveVideoTrackSnapshot,
        EmbeddedSubtitleRuntime,
        EmbeddedSubtitleTrack,
        NativeVideoFullscreenRuntime,
        PictureInPictureRuntime,
        VideoDelivery,
        VideoOutput,
        VideoOutputRuntime,
        BrowserOriginalRuntime,
        VideoPlayerRuntime,
        VideoPlayerRuntimeFactory,
        VideoSharpeningRuntime;

class SyncTvVideoPlayerMediaKit {
  const SyncTvVideoPlayerMediaKit._();

  static void ensureInitialized({
    bool android = false,
    bool iOS = false,
    bool macOS = false,
    bool windows = false,
    bool linux = false,
    bool web = false,
  }) {
    final enabled = kIsWeb
        ? web
        : switch (defaultTargetPlatform) {
            TargetPlatform.android => android,
            TargetPlatform.iOS => iOS,
            TargetPlatform.macOS => macOS,
            TargetPlatform.windows => windows,
            TargetPlatform.linux => linux,
            TargetPlatform.fuchsia => false,
          };
    if (!enabled) return;
    if (!kIsWeb) MediaKit.ensureInitialized();
    CancellableMediaKitVideoPlayer.registerWith();
  }
}
