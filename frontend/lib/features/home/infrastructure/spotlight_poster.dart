import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:http/http.dart' as http;
import 'package:synctv_app/core/network/resource_url_resolver.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';

import 'spotlight_poster_io.dart'
    if (dart.library.js_interop) 'spotlight_poster_web.dart';

const _maxBytes = 4 * 1024 * 1024;
const _formats = {'image/jpeg', 'image/png', 'image/webp'};
final _frameId = RegExp(r'^[a-f0-9]{32}$');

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
}) => _loadImage(
  server,
  uri,
  headers,
  clientFactory,
  still: false,
).map((frame) => frame.image);

/// A playback grant alone is insufficient. Require a current bearer on the
/// same API. An older server may return one video byte, discarded unread.
Stream<SpotlightFrame> loadAlistStill(
  Uri server,
  Uri uri,
  Map<String, String> headers, {
  String targetHash = '',
  required bool publicCard,
  http.Client Function() clientFactory = createPosterClient,
}) {
  if (!isAlistStillSource(server, uri) ||
      (targetHash.isNotEmpty && !isAlistTargetHash(targetHash))) {
    return const Stream.empty();
  }
  return _loadImage(
    server,
    uri,
    headers,
    clientFactory,
    still: true,
    targetHash: targetHash,
    publicCard: publicCard,
  );
}

http.AbortableRequest? _request(
  Uri server,
  Uri uri,
  Map<String, String> headers,
  Future<void> abort, {
  required bool still,
  required String targetHash,
  required bool publicCard,
  bool check = false,
}) {
  final auth = headers['authorization'] ?? headers['Authorization'];
  if (auth == null ||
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
    return null;
  }
  return http.AbortableRequest('GET', uri, abortTrigger: abort)
    ..followRedirects = false
    ..headers.addAll({
      'authorization': auth,
      if (still) ...{
        'x-violet-still': publicCard
            ? (check ? 'public-check' : 'public')
            : (check ? 'check' : '1'),
        'range': 'bytes=0-0',
        if (targetHash.isNotEmpty) 'x-violet-target': targetHash,
      },
      'accept': still ? 'image/jpeg' : _formats.join(', '),
      'cache-control': 'no-store',
    });
}

/// Confirm that a fresh grant still authorizes the cached frame. Neither the
/// signed URL nor a second copy of the image is retained between checks.
Future<StillAccess> checkAlistStillAccess(
  Uri server,
  Uri uri,
  Map<String, String> headers, {
  required String targetHash,
  required String frameId,
  required bool publicCard,
  http.Client Function() clientFactory = createPosterClient,
}) async {
  if (!_frameId.hasMatch(frameId) ||
      !isAlistStillSource(server, uri) ||
      (targetHash.isNotEmpty && !isAlistTargetHash(targetHash))) {
    return StillAccess.denied;
  }
  final abort = Completer<void>();
  final request = _request(
    server,
    uri,
    headers,
    abort.future,
    still: true,
    targetHash: targetHash,
    publicCard: publicCard,
    check: true,
  );
  if (request == null) return StillAccess.denied;
  final client = clientFactory();
  try {
    final response = await client
        .send(request)
        .timeout(const Duration(seconds: 5));
    if (response.statusCode == 204) {
      final actual = response.headers['x-violet-frame'];
      if (actual == null || !_frameId.hasMatch(actual)) {
        return StillAccess.denied;
      }
      return actual == frameId ? StillAccess.current : StillAccess.changed;
    }
    if (response.statusCode == 409) return StillAccess.changed;
    if (response.statusCode == 429 || response.statusCode >= 500) {
      throw const PreviewUnavailable();
    }
    return StillAccess.denied;
  } catch (_) {
    throw const PreviewUnavailable();
  } finally {
    abort.complete();
    client.close();
  }
}

Stream<SpotlightFrame> _loadImage(
  Uri server,
  Uri uri,
  Map<String, String> headers,
  http.Client Function() clientFactory, {
  required bool still,
  String targetHash = '',
  bool publicCard = false,
}) {
  final limit = still ? 512 * 1024 : _maxBytes;
  final output = StreamController<SpotlightFrame>(sync: true);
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
      if (abort.isCompleted) return;
      final request = _request(
        server,
        uri,
        headers,
        abort.future,
        still: still,
        targetHash: targetHash,
        publicCard: publicCard,
      );
      if (request == null) return;
      client = clientFactory();
      final response = await client!.send(request);
      if (abort.isCompleted) return;
      if (response.statusCode == 401 ||
          response.statusCode == 403 ||
          response.statusCode == 410) {
        output.addError(const PosterAccessDenied());
        return;
      }
      if (still &&
          response.statusCode == 503 &&
          response.headers['retry-after'] == '5') {
        output.addError(const PreviewUnavailable());
        return;
      }
      final frameId = response.headers['x-violet-frame'] ?? '';
      if (still && !_frameId.hasMatch(frameId)) return;
      final type = response.headers['content-type']
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      if (abort.isCompleted ||
          response.statusCode != 200 ||
          response.isRedirect ||
          type == null ||
          (still ? type != 'image/jpeg' : !_formats.contains(type)) ||
          (response.contentLength ?? 0) > limit) {
        return;
      }

      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        if (abort.isCompleted || bytes.length + chunk.length > limit) {
          return;
        }
        bytes.add(chunk);
      }
      if (abort.isCompleted) return;
      final image = await _decode(bytes.takeBytes(), type);
      if (image == null) return;
      if (!abort.isCompleted && output.hasListener && !output.isPaused) {
        output.add((image: image, frameId: frameId));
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
    deadline = Timer(Duration(seconds: still ? 17 : 5), finish);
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
