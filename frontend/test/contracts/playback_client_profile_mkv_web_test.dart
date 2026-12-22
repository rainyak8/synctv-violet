@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/playback_client_profile.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart';
import 'package:web/web.dart' as web;

void main() {
  test('advertises MKV only for a supported native codec pair', () {
    final supported = web.HTMLVideoElement()
        .canPlayType('video/x-matroska; codecs="avc1.42E01E, mp4a.40.2"')
        .isNotEmpty;
    final profile = defaultPlaybackClientProfile();
    final mkv = profile.mediaCapabilities
        .where((c) => c.container == PlaybackContainer.PLAYBACK_CONTAINER_MKV)
        .toList();
    expect(mkv.length, supported ? 1 : 0);
    expect(
      profile.supportedContainers.contains(
        PlaybackContainer.PLAYBACK_CONTAINER_MKV,
      ),
      supported,
    );
    if (supported) {
      expect(
        mkv.single.transport,
        PlaybackMediaTransport.PLAYBACK_MEDIA_TRANSPORT_PROGRESSIVE,
      );
      expect(
        mkv.single.pipeline,
        PlaybackMediaPipeline.PLAYBACK_MEDIA_PIPELINE_NATIVE,
      );
      expect(
        mkv.single.videoCodec,
        PlaybackVideoCodec.PLAYBACK_VIDEO_CODEC_H264,
      );
      expect(
        mkv.single.audioCodec,
        PlaybackAudioCodec.PLAYBACK_AUDIO_CODEC_AAC,
      );
    }
  });
}
