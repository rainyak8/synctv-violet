import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:synctv_video_player_media_kit/src/web_video_player_runtime.dart';

void main() {
  if (Uri.base.host != '127.0.0.1') throw StateError('Loopback only');
  WidgetsFlutterBinding.ensureInitialized();
  final runtime = WebVideoPlayerRuntime(771);
  final events = JSArray<JSString>();
  globalContext.setProperty('playerEvents'.toJS, events);
  runtime.events.listen((event) {
    if (event.isPlaying != null) {
      events.add((event.isPlaying! ? 'play' : 'pause').toJS);
    }
  }, onError: (Object _) => events.add('error'.toJS));

  Future<void> control(JSString command) async {
    switch (command.toDart) {
      case 'open':
        const path =
            '/api/playback-providers/local/alist/v1/files/direct/0'
            '?sig=test&uid=1&exp=4102444800';
        await runtime.open(
          Media(
            Uri.base.resolve(path).toString(),
            extras: const {'formatHint': 'mp4', 'startSeconds': 80.3},
          ),
        );
        await runtime.setVolume(0);
      case 'play':
        await runtime.play();
      case 'pause':
        await runtime.pause();
      case 'dispose':
        await runtime.dispose();
    }
  }

  globalContext.setProperty(
    'readerTest'.toJS,
    ((JSString cmd) => control(cmd).toJS).toJS,
  );
}
