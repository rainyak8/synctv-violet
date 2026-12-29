import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:web/web.dart' as web;

import 'spotlight_frame_decoder.dart';
import 'spotlight_frame_format.dart';

const bool supportsVideoStill = true;

/// Fetch only a prefix. The media element never sees the API URL or headers.
Future<StillPixels?> _fetchStill(
  Uri source,
  double seconds,
  web.AbortSignal signal,
) async {
  final requestHeaders = web.Headers()
    ..set('Range', 'bytes=0-${videoStillLimit - 1}')
    ..set('Accept', 'video/mp4, video/webm');
  final response = await web.window
      .fetch(
        source.toString().toJS,
        web.RequestInit(
          headers: requestHeaders,
          signal: signal,
          mode: 'same-origin',
          redirect: 'error',
          credentials: 'omit',
          referrerPolicy: 'no-referrer',
          cache: 'no-store',
        ),
      )
      .toDart;
  if (response.status == 401 ||
      response.status == 403 ||
      response.status == 410) {
    throw VideoStillRejected.grant;
  }
  final body = response.body;
  final contentRange = response.headers.get('content-range');
  final type = response.headers
      .get('content-type')
      ?.split(';')
      .first
      .trim()
      .toLowerCase();
  final length =
      int.tryParse(response.headers.get('content-length') ?? '') ?? 0;
  if (body == null ||
      response.redirected ||
      (type != 'video/mp4' && type != 'video/webm') ||
      (response.headers.get('content-encoding') ?? 'identity') != 'identity' ||
      !validVideoPrefixLength(response.status, length, contentRange)) {
    return null;
  }

  // Never use arrayBuffer()/blob() here. A proxy can ignore Range or send
  // more bytes than promised. Bound the allocation and every stream read.
  final bytes = Uint8List(length);
  final reader = body.getReader() as web.ReadableStreamDefaultReader;
  var offset = 0;
  try {
    while (!signal.aborted) {
      final part = await reader.read().toDart;
      if (part.done) break;
      final chunk = (part.value as JSUint8Array).toDart;
      if (chunk.length > length - offset) return null;
      bytes.setRange(offset, offset + chunk.length, chunk);
      offset += chunk.length;
    }
  } finally {
    reader.releaseLock();
  }
  if (signal.aborted || offset != length) return null;
  var unusable = false;
  final pixels = await decodeVideoStill(
    bytes,
    type!,
    seconds,
    signal: signal,
    acceptFrame: hasVideoSceneDetail,
    onUnusableSample: () => unusable = true,
  );
  if (unusable && completeVideoPrefix(length, contentRange)) {
    throw VideoStillRejected.sample;
  }
  return pixels;
}

Stream<ui.Image> extractVideoStill(Uri source, double seconds) {
  if (!isRoomVideoSource(source, web.window.location.origin) ||
      !source.queryParameters.containsKey('sig') ||
      !seconds.isFinite ||
      seconds < 0) {
    return const Stream.empty();
  }
  final result = StreamController<ui.Image>(sync: true);
  final abort = web.AbortController();
  Timer? deadline;

  void release() {
    deadline?.cancel();
    abort.abort();
  }

  void finish([ui.Image? image]) {
    if (result.isClosed || !result.hasListener) {
      image?.dispose();
      return;
    }
    release();
    if (image != null) result.add(image);
    unawaited(result.close());
  }

  result.onCancel = release;
  result.onListen = () async {
    deadline = Timer(const Duration(seconds: 8), finish);
    try {
      final pixels = await _fetchStill(source, seconds, abort.signal);
      if (pixels == null || abort.signal.aborted) return finish();
      ui.decodeImageFromPixels(
        pixels.rgba,
        pixels.width,
        pixels.height,
        ui.PixelFormat.rgba8888,
        finish,
      );
    } on VideoStillRejected catch (reason) {
      if (!result.isClosed && result.hasListener) result.addError(reason);
      finish();
    } catch (_) {
      // A refused, incomplete, aborted or unsupported sample is not artwork.
      finish();
    }
  };
  return result.stream;
}
