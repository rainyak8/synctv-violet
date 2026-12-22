import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:http/http.dart' as http;
import 'package:synctv_app/core/network/resource_url_resolver.dart';

import 'spotlight_poster_io.dart'
    if (dart.library.js_interop) 'spotlight_poster_web.dart';

const _maxBytes = 4 * 1024 * 1024;
const _formats = {'image/jpeg', 'image/png', 'image/webp'};

/// Prevent a fallback request when the server explicitly denies access.
/// Carry no URI, headers or response body.
final class PosterAccessDenied implements Exception {
  const PosterAccessDenied();
}

/// Fetch one policy-approved library poster without a disk or ImageCache entry.
/// The subscriber owns the delivered image and must dispose it on replacement.
/// Never log transport exceptions: they may include a signed request URI.
Stream<ui.Image> loadSpotlightPoster(
  Uri server,
  Uri uri,
  Map<String, String> headers, {
  http.Client Function() clientFactory = createPosterClient,
}) {
  final output = StreamController<ui.Image>(sync: true);
  final abort = Completer<void>();
  http.Client? client;
  Timer? deadline;

  void cancel() {
    if (abort.isCompleted) return;
    abort.complete();
    deadline?.cancel();
    client?.close();
  }

  void finish() {
    cancel();
    if (!output.isClosed) unawaited(output.close());
  }

  Future<void> load() async {
    try {
      final auth = headers['authorization'] ?? headers['Authorization'];
      if (abort.isCompleted ||
          auth == null ||
          !RegExp(r'^Bearer \S+$').hasMatch(auth) ||
          server.scheme != 'https' ||
          server.host.isEmpty ||
          server.userInfo.isNotEmpty ||
          server.hasQuery ||
          server.hasFragment ||
          uri.userInfo.isNotEmpty ||
          uri.hasFragment ||
          uri.path.contains('%') ||
          uri.path.contains('//') ||
          !isServerApiResourceUrl(uri.toString(), server.toString())) {
        return;
      }
      final request =
          http.AbortableRequest('GET', uri, abortTrigger: abort.future)
            ..followRedirects = false
            ..headers.addAll({
              'authorization': auth,
              'accept': _formats.join(', '),
              'cache-control': 'no-store',
            });
      client = clientFactory();
      final response = await client!.send(request);
      if (abort.isCompleted) return;
      if (response.statusCode == 401 || response.statusCode == 403) {
        output.addError(const PosterAccessDenied());
        return;
      }
      final type = response.headers['content-type']
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      if (abort.isCompleted ||
          response.statusCode != 200 ||
          response.isRedirect ||
          type == null ||
          !_formats.contains(type) ||
          (response.contentLength ?? 0) > _maxBytes) {
        return;
      }

      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        if (abort.isCompleted || bytes.length + chunk.length > _maxBytes) {
          return;
        }
        bytes.add(chunk);
      }
      if (abort.isCompleted) return;
      final image = await _decode(bytes.takeBytes(), type);
      if (image == null) return;
      if (!abort.isCompleted && output.hasListener && !output.isPaused) {
        output.add(image);
      } else {
        image.dispose();
      }
    } catch (_) {
      // Missing or invalid images fall through to the next source.
    } finally {
      finish();
    }
  }

  output.onCancel = cancel;
  output.onListen = () {
    deadline = Timer(const Duration(seconds: 5), finish);
    scheduleMicrotask(load);
  };
  return output.stream;
}

Future<ui.Image?> _decode(Uint8List bytes, String type) async {
  final size = _dimensions(ByteData.sublistView(bytes), type);
  if (size == null) return null;
  final (width, height) = size;
  if (width < 1 ||
      height < 1 ||
      width > 6000 ||
      height > 6000 ||
      width * height > 12000000) {
    return null;
  }
  final codec = await ui.instantiateImageCodec(
    bytes,
    targetWidth: width >= height ? 1280 : null,
    targetHeight: height > width ? 1280 : null,
    allowUpscaling: false,
  );
  try {
    if (codec.frameCount != 1) return null;
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
  }
}

// Web may decode the full image just to discover its dimensions. Reject large
// images and mismatched content types before handing bytes to the codec.
(int, int)? _dimensions(ByteData data, String type) {
  final length = data.lengthInBytes;
  if (length < 24) return null;
  if (type == 'image/png' &&
      data.getUint32(0) == 0x89504e47 &&
      data.getUint32(4) == 0x0d0a1a0a &&
      data.getUint32(12) == 0x49484452) {
    return (data.getUint32(16), data.getUint32(20));
  }
  if (type == 'image/jpeg' && data.getUint16(0) == 0xffd8) {
    var offset = 2;
    while (offset + 9 <= length && data.getUint8(offset) == 0xff) {
      final marker = data.getUint8(offset + 1);
      if (marker == 0xda || marker == 0xd9) break;
      if (marker == 0xc0 || marker == 0xc1 || marker == 0xc2) {
        return (data.getUint16(offset + 7), data.getUint16(offset + 5));
      }
      final size = data.getUint16(offset + 2);
      if (size < 2) break;
      offset += 2 + size;
    }
  }
  if (type == 'image/webp' &&
      length >= 30 &&
      data.getUint32(0) == 0x52494646 &&
      data.getUint32(8) == 0x57454250) {
    switch (data.getUint32(12)) {
      case 0x56503820: // VP8
        return (
          data.getUint16(26, Endian.little) & 0x3fff,
          data.getUint16(28, Endian.little) & 0x3fff,
        );
      case 0x5650384c: // VP8L
        final packed = data.getUint32(21, Endian.little);
        return ((packed & 0x3fff) + 1, ((packed >> 14) & 0x3fff) + 1);
      case 0x56503858: // VP8X
        if (data.getUint8(20) & 2 != 0) return null; // Animated
        return (
          (data.getUint32(24, Endian.little) & 0xffffff) + 1,
          (data.getUint32(26, Endian.little) >> 8) + 1,
        );
    }
  }
  return null;
}
