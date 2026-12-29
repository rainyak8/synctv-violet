import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:synctv_video_player_media_kit/synctv_video_player_media_kit.dart'
    show VideoDelivery, VideoOutput;

/// Describes the decoded stream while the menu is open, including ABR switches.
class VideoOutputLabel extends StatelessWidget {
  const VideoOutputLabel({
    super.key,
    required this.output,
    required this.baiduDirect,
    required this.openListProxy,
  });

  final ValueListenable<VideoOutput?> output;
  final bool baiduDirect;
  final bool openListProxy;

  String _label(VideoOutput? video, bool zh) {
    if (video == null) return zh ? '等待视频画面' : 'Waiting for video';
    final format = switch (video.delivery) {
      VideoDelivery.file => zh ? '文件' : 'File',
      VideoDelivery.nativeHls => zh ? '系统 HLS' : 'Native HLS',
      VideoDelivery.hls => 'HLS',
      VideoDelivery.hevcCopy => zh ? 'HEVC 原画' : 'HEVC original',
      VideoDelivery.avcCopy => zh ? 'AVC 原画' : 'AVC original',
      VideoDelivery.avcEncode => zh ? 'AVC 转码' : 'AVC transcode',
    };
    return [
      '${video.width}×${video.height}',
      format,
      if (baiduDirect)
        zh ? '百度直连' : 'Baidu direct'
      else if (openListProxy)
        zh ? '代理' : 'Proxy',
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return ValueListenableBuilder<VideoOutput?>(
      valueListenable: output,
      builder: (_, video, _) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: AlignmentDirectional.centerStart,
          child: Text(
            _label(video, zh),
            maxLines: 1,
            style: const TextStyle(color: Colors.white70, fontSize: 13),
          ),
        ),
      ),
    );
  }
}
