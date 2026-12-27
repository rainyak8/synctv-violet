import 'dart:typed_data';

const videoStillLimit = 4 * 1024 * 1024;

bool isRoomVideoSource(Uri source, String origin) =>
    source.scheme == 'https' &&
    source.hasAuthority &&
    source.userInfo.isEmpty &&
    !source.hasFragment &&
    source.origin == origin &&
    RegExp(
      r'^(?:/[A-Za-z0-9_.~-]+)*/api/playback-providers/room_[A-Za-z0-9]+(?:/[A-Za-z0-9_.~-]+)+$',
    ).hasMatch(source.path);

bool validVideoPrefixLength(int status, int length, String? contentRange) {
  if (length <= 0 || length > videoStillLimit) return false;
  if (status == 200) return contentRange == null;
  if (status != 206 || contentRange == null) return false;
  final range = RegExp(r'^bytes 0-([0-9]+)/([0-9]+)$').firstMatch(contentRange);
  return range != null &&
      int.tryParse(range[1]!) == length - 1 &&
      (int.tryParse(range[2]!) ?? 0) >= length;
}

/// A proxy can return a shorter range than requested. Only a complete file
/// or the full 4 MiB allowance establishes that no larger sample is possible.
bool completeVideoPrefix(int length, String? contentRange) =>
    length == videoStillLimit ||
    contentRange == null ||
    contentRange.endsWith('/$length');

/// Sample at most 4096 pixels. Be conservative with intentional dark scenes.
bool isBlackVideoStill(Uint8List rgba) {
  final stride = ((rgba.length + 16383) ~/ 16384) * 4;
  var samples = 0;
  var black = 0;
  for (var i = 0; i + 3 < rgba.length; i += stride) {
    final luma = 299 * rgba[i] + 587 * rgba[i + 1] + 114 * rgba[i + 2];
    if (luma < 16000) black++;
    samples++;
  }
  return black * 100 >= samples * 99;
}

/// Only feed the browser progressive video bytes. A MIME type alone does not
/// exclude a playlist, a reference movie, or a linked Matroska segment.
bool isInlineVideo(Uint8List bytes, String type) {
  if (bytes.length < 32 || bytes.length > videoStillLimit) return false;
  final data = ByteData.sublistView(bytes);
  return switch (type) {
    'video/mp4' =>
      data.getUint32(4) == 0x66747970 && // ftyp
          _mp4Boxes(data, 0, bytes.length, 0),
    'video/webm' => _webm(bytes),
    _ => false,
  };
}

// Every track must contain a single, self-contained data reference. Reject
// compressed headers and QuickTime reference movies. The media payload itself
// can extend beyond the fetched prefix, but its index must precede it.
bool _mp4Boxes(ByteData data, int start, int end, int level) {
  const path = ['moov', 'trak', 'mdia', 'minf', 'dinf', 'dref'];
  var found = false;
  var i = start;
  while (i + 8 <= end) {
    final size = data.getUint32(i);
    final kind = String.fromCharCodes(
      data.buffer.asUint8List(data.offsetInBytes + i + 4, 4),
    );
    if (level == 0 && kind == 'mdat') {
      return found &&
          (size == 0 || size > 8 || size == 1 && i + 16 < end) &&
          i + 8 < end;
    }
    if (size < 8 ||
        size > end - i ||
        const {'rmra', 'rdrf', 'cmov', 'mvex', 'moof', 'pssh'}.contains(kind)) {
      return false;
    }
    if (kind == path[level]) {
      if (found && kind != 'trak') return false;
      found = true;
      if (kind == 'dref') {
        if (size != 28 ||
            data.getUint32(i + 12) != 1 ||
            data.getUint32(i + 16) != 12 ||
            data.getUint32(i + 20) != 0x75726c20 || // url
            data.getUint32(i + 24) != 1) {
          return false;
        }
      } else if (!_mp4Boxes(data, i + 8, i + size, level + 1)) {
        return false;
      }
    }
    i += size;
  }
  return level != 0 && found && i == end;
}

bool _webm(Uint8List bytes) {
  // Require the EBML header's WebM DocType and a Segment with local media.
  final size = bytes[4] ^ 0x80;
  if (size >= 127 || size + 9 > bytes.length) return false;
  final data = ByteData.sublistView(bytes);
  if (data.getUint32(0) != 0x1a45dfa3 ||
      !String.fromCharCodes(bytes, 5, 5 + size).contains('\x42\x82\x84webm') ||
      data.getUint32(5 + size) != 0x18538067) {
    return false;
  }
  for (var i = 9 + size; i + 4 < bytes.length; i++) {
    if (data.getUint32(i) == 0x1f43b675) return true; // First Cluster.
    if (data.getUint32(i) == 0x1043a770 || // Chapters can link other segments.
        const {0x7384, 0x3c83, 0x3e83}.contains(data.getUint16(i))) {
      return false;
    }
  }
  return false;
}
