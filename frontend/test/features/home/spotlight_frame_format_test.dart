import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_frame_format.dart';

List<int> _word(int n) => (ByteData(4)..setUint32(0, n)).buffer.asUint8List();

List<int> _box(String kind, List<int> content) => [
  ..._word(content.length + 8),
  ...kind.codeUnits,
  ...content,
];

Uint8List _mp4({bool selfContained = true, bool fastStart = true}) {
  var track = _box('dref', [
    ..._word(0),
    ..._word(1),
    ..._box('url ', _word(selfContained ? 1 : 0)),
  ]);
  for (final kind in ['dinf', 'minf', 'mdia', 'trak', 'moov']) {
    track = _box(kind, track);
  }
  return Uint8List.fromList([
    ..._box('ftyp', [...'isom'.codeUnits, ..._word(0)]),
    if (fastStart) ...track,
    ..._word(1024),
    ...'mdat'.codeUnits,
    ..._word(0),
    if (!fastStart) ...track,
  ]);
}

void main() {
  test('a cover needs scene detail beyond a logo, subtitle or gradient', () {
    bool accepted(int Function(int, int) pixel) {
      final rgba = Uint8List(64 * 36 * 4);
      for (var i = 0; i < rgba.length; i += 4) {
        final value = pixel((i ~/ 4) % 64, i ~/ 256);
        rgba[i] = rgba[i + 1] = rgba[i + 2] = value;
        rgba[i + 3] = 255;
      }
      return hasVideoSceneDetail(rgba, 64, 36);
    }

    expect(accepted((x, y) => 0), isFalse);
    expect(accepted((x, y) => 238), isFalse);
    expect(accepted((x, y) => 12 + x * 3), isFalse);
    expect(accepted((x, y) => y > 30 && x.isEven ? 220 : 8), isFalse);
    expect(
      accepted((x, y) => x >= 26 && x < 38 && y >= 13 && y < 23 ? 5 : 240),
      isFalse,
    );
    expect(accepted((x, y) => (x ~/ 4 + y ~/ 5).isEven ? 45 : 192), isTrue);
    expect(hasVideoSceneDetail(Uint8List(0), 64, 36), isFalse);
  });

  test('only same-origin room playback routes may be read', () {
    const origin = 'https://violet.example';
    const route = '/app/api/playback-providers/room_1/direct-url/stream/0';
    expect(isRoomVideoSource(Uri.parse('$origin$route'), origin), isTrue);
    for (final url in [
      'https://other.example$route',
      'https://private@violet.example$route',
      '$origin:8443$route',
      '$origin/api/rooms/room_1/other.mp4',
      '$origin$route#fragment',
      '$origin$route%2Fother',
      'blob:$origin$route',
      route,
    ]) {
      expect(isRoomVideoSource(Uri.parse(url), origin), isFalse);
    }
  });

  test('requires a bounded complete response or a matching prefix range', () {
    expect(validVideoPrefixLength(206, 64, 'bytes 0-63/9000000'), isTrue);
    expect(validVideoPrefixLength(200, videoStillLimit, null), isTrue);
    expect(validVideoPrefixLength(200, videoStillLimit + 1, null), isFalse);
    expect(validVideoPrefixLength(200, 0, null), isFalse);
    expect(validVideoPrefixLength(302, 64, null), isFalse);
    expect(validVideoPrefixLength(403, 64, null), isFalse);
    for (final range in [
      null,
      'bytes 1-64/98',
      'bytes 0-65/80',
      'bytes 0-63/9',
    ]) {
      expect(validVideoPrefixLength(206, 64, range), isFalse);
    }
  });

  test('short partial prefixes can still recover on a future request', () {
    expect(completeVideoPrefix(64, null), isTrue);
    expect(completeVideoPrefix(64, 'bytes 0-63/64'), isTrue);
    expect(completeVideoPrefix(64, 'bytes 0-63/1064'), isFalse);
    expect(
      completeVideoPrefix(videoStillLimit, 'bytes 0-4194303/8388608'),
      isTrue,
    );
  });

  test('skip black openings while keeping dark scenes and colored pixels', () {
    final rgba = Uint8List(400);
    for (var offset = 3; offset < rgba.length; offset += 4) {
      rgba[offset] = 255;
    }
    expect(isBlackVideoStill(rgba), isTrue);
    rgba[0] = 255;
    expect(isBlackVideoStill(rgba), isTrue);
    rgba[6] = 255;
    expect(isBlackVideoStill(rgba), isFalse);
    expect(isBlackVideoStill(Uint8List(1280 * 720 * 4)), isTrue);
    rgba.fillRange(0, rgba.length, 20);
    expect(isBlackVideoStill(rgba), isFalse);
  });

  test('MP4 accepts an indexed local track and a partial media payload', () {
    final prefix = _mp4();
    expect(isInlineVideo(prefix, 'video/mp4'), isTrue);
    expect(isInlineVideo(_mp4(selfContained: false), 'video/mp4'), isFalse);
    expect(isInlineVideo(_mp4(fastStart: false), 'video/mp4'), isFalse);
    expect(isInlineVideo(prefix, 'video/webm'), isFalse);
    expect(isInlineVideo(prefix, 'application/octet-stream'), isFalse);
    final playlist = Uint8List.fromList(
      '#EXTM3U\nhttps://other.example/file'.codeUnits,
    );
    expect(isInlineVideo(playlist, 'video/mp4'), isFalse);
    expect(isInlineVideo(playlist, 'video/webm'), isFalse);
    for (var end = 0; end < prefix.length - 4; end++) {
      expect(
        isInlineVideo(Uint8List.sublistView(prefix, 0, end), 'video/mp4'),
        isFalse,
      );
    }
  });

  test('WebM requires EBML, a WebM DocType and a local cluster', () {
    final prefix = Uint8List.fromList([
      ..._word(0x1a45dfa3),
      0x87,
      0x42,
      0x82,
      0x84,
      ...'webm'.codeUnits,
      ..._word(0x18538067),
      0xff,
      ..._word(0x1549a966),
      0x80,
      ..._word(0x1f43b675),
      0xff,
      ..._word(0),
      ..._word(0),
    ]);
    expect(isInlineVideo(prefix, 'video/webm'), isTrue);
    prefix.setRange(17, 21, _word(0x1043a770));
    expect(isInlineVideo(prefix, 'video/webm'), isFalse);
  });
}
