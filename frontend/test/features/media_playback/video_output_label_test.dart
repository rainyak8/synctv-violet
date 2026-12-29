import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/media_playback/video_output_label.dart';
import 'package:synctv_app/l10n/app_localizations.dart';
import 'package:synctv_video_player_media_kit/synctv_video_player_media_kit.dart'
    show VideoDelivery, VideoOutput;

void main() {
  testWidgets('open quality menu follows the actual frames and route', (
    tester,
  ) async {
    final output = ValueNotifier<VideoOutput?>(null);
    addTearDown(output.dispose);
    Future<void> show({bool direct = false}) => tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Center(
          child: SizedBox(
            width: 200,
            height: 32,
            child: VideoOutputLabel(
              output: output,
              baiduDirect: direct,
              openListProxy: !direct,
            ),
          ),
        ),
      ),
    );
    await show();
    expect(find.text('等待视频画面'), findsOneWidget);
    output.value = (
      width: 3840,
      height: 2160,
      delivery: VideoDelivery.hevcCopy,
    );
    await tester.pump();
    expect(find.text('3840×2160 · HEVC 原画 · 代理'), findsOneWidget);
    output.value = (
      width: 1280,
      height: 544,
      delivery: VideoDelivery.avcEncode,
    );
    await tester.pump();
    expect(find.text('1280×544 · AVC 转码 · 代理'), findsOneWidget);
    expect(find.textContaining('原画'), findsNothing);
    output.value = (width: 960, height: 540, delivery: VideoDelivery.nativeHls);
    await tester.pump();
    expect(find.text('960×540 · 系统 HLS · 代理'), findsOneWidget);
    output.value = (width: 1920, height: 1080, delivery: VideoDelivery.file);
    await show(direct: true);
    expect(find.text('1920×1080 · 文件 · 百度直连'), findsOneWidget);
    output.value = null;
    await tester.pump();
    expect(find.text('等待视频画面'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
