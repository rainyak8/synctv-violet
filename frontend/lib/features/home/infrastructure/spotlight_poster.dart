import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:http/http.dart' as http;
import 'package:synctv_app/core/network/resource_url_resolver.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';

import 'spotlight_poster_io.dart'
    if (dart.library.js_interop) 'spotlight_poster_web.dart';

const _maxBytes = 512 * 1024;
final _frameId = RegExp(r'^[a-f0-9]{32}$');

/// Prevent a fallback request when the server explicitly denies access.
/// Carry no URI, headers or response body.
final class PosterAccessDenied implements Exception {
  const PosterAccessDenied();
}

/// A playback grant alone is insufficient. Require a current bearer on the
/// same API. An older server may return one video byte, discarded unread.
Stream<SpotlightFrame> loadAlistStill(
  Uri server,
  Uri uri,
  Map<String, String> headers, {
  String targetHash = '',
  required bool publicCard,
  bool reportEmpty = false,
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
    targetHash: targetHash,
    publicCard: publicCard,
    reportEmpty: reportEmpty,
  ).where((preview) => preview.frame != null).map((preview) => preview.frame!);
}

Stream<SpotlightPreview> loadStoppedStill(
  Uri server,
  String roomId,
  String cursor,
  Map<String, String> headers, {
  required bool publicCard,
  http.Client Function() clientFactory = createPosterClient,
}) {
  final uri = stoppedStillUri(server, roomId, cursor);
  if (uri == null) return const Stream.empty();
  return _loadImage(
    server,
    uri,
    headers,
    clientFactory,
    publicCard: publicCard,
    stopped: true,
  );
}

String? _readTitle(String? encoded) {
  if (encoded == null ||
      encoded.length > 1366 ||
      !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(encoded)) {
    return null;
  }
  try {
    final title = utf8
        .decode(base64Url.decode(base64Url.normalize(encoded)))
        .trim();
    return title.isEmpty || title.contains(RegExp(r'[\x00-\x1f\x7f]'))
        ? null
        : title;
  } on FormatException {
    return null;
  }
}

http.AbortableRequest? _request(
  Uri server,
  Uri uri,
  Map<String, String> headers,
  Future<void> abort, {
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

      'x-violet-still': publicCard
          ? (check ? 'public-check' : 'public')
          : (check ? 'check' : '1'),
      'range': 'bytes=0-0',
      if (targetHash.isNotEmpty) 'x-violet-target': targetHash,
      'accept': 'image/jpeg',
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
  required String? frameId,
  required bool publicCard,
  http.Client Function() clientFactory = createPosterClient,
}) async {
  if ((frameId != null && !_frameId.hasMatch(frameId)) ||
      !isAlistStillSource(server, uri) ||
      (targetHash.isNotEmpty && !isAlistTargetHash(targetHash))) {
    return StillAccess.denied;
  }
  return _check(
    server,
    uri,
    headers,
    targetHash,
    frameId,
    publicCard,
    clientFactory,
  );
}

Future<StillAccess> checkStoppedStillAccess(
  Uri server,
  String roomId,
  String cursor,
  Map<String, String> headers, {
  required String? frameId,
  required bool publicCard,
  http.Client Function() clientFactory = createPosterClient,
}) async {
  final uri = stoppedStillUri(server, roomId, cursor);
  if (uri == null || (frameId != null && !_frameId.hasMatch(frameId))) {
    return StillAccess.denied;
  }
  return _check(server, uri, headers, '', frameId, publicCard, clientFactory);
}

Future<StillAccess> _check(
  Uri server,
  Uri uri,
  Map<String, String> headers,
  String targetHash,
  String? frameId,
  bool publicCard,
  http.Client Function() clientFactory,
) async {
  final abort = Completer<void>();
  final request = _request(
    server,
    uri,
    headers,
    abort.future,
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
    if (response.statusCode == 409) {
      // The grant is valid but no image is cached. Keep a verified title
      // without restarting a decoder or resetting its negative-cache timer.
      return frameId == null ? StillAccess.current : StillAccess.changed;
    }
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

Stream<SpotlightPreview> _loadImage(
  Uri server,
  Uri uri,
  Map<String, String> headers,
  http.Client Function() clientFactory, {
  String targetHash = '',
  bool publicCard = false,
  bool stopped = false,
  bool reportEmpty = false,
}) {
  final output = StreamController<SpotlightPreview>(sync: true);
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
      // A provider timeout produces a plain 503. It has not populated
      // the server's negative cache and should get the same short retry
      // as a full decoder queue.
      if (response.statusCode == 503 || response.statusCode == 504) {
        output.addError(const PreviewUnavailable());
        return;
      }
      final title = stopped
          ? _readTitle(response.headers['x-violet-title'])
          : null;
      if (response.statusCode == 204 && title != null) {
        output.add((frame: null, title: title));
        return;
      }
      if (response.statusCode == 204 && reportEmpty) {
        output.addError(const AuthorizedEmptyStill());
        return;
      }
      final frameId = response.headers['x-violet-frame'] ?? '';
      if (!_frameId.hasMatch(frameId)) return;
      final type = response.headers['content-type']
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      if (abort.isCompleted ||
          response.statusCode != 200 ||
          response.isRedirect ||
          type != 'image/jpeg' ||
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
      final image = await _decode(bytes.takeBytes());
      if (image == null) return;
      if (!abort.isCompleted && output.hasListener && !output.isPaused) {
        output.add((frame: (image: image, frameId: frameId), title: title));
      } else {
        image.dispose();
      }
    } catch (_) {
      // Keep the room text visible. Do not log signed request details.
    } finally {
      finish();
    }
  }

  output.onCancel = cancel;
  output.onListen = () {
    deadline = Timer(const Duration(seconds: 17), finish);
    scheduleMicrotask(load);
  };
  return output.stream;
}

Future<ui.Image?> _decode(Uint8List bytes) async {
  final size = _jpegDimensions(ByteData.sublistView(bytes));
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
(int, int)? _jpegDimensions(ByteData data) {
  final length = data.lengthInBytes;
  if (length >= 24 && data.getUint16(0) == 0xffd8) {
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

  return null;
}
