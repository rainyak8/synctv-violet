import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'spotlight_frame_format.dart';

typedef StillPixels = ({Uint8List rgba, int width, int height});

/// This decoder only receives bounded bytes. The detached element is never
/// given a network URL, added to the document, or asked to play.
Future<StillPixels?> decodeVideoStill(
  Uint8List bytes,
  String mimeType,
  double seconds, {
  web.AbortSignal? signal,
  void Function()? onUnusableSample,
  bool Function(Uint8List rgba, int width, int height)? acceptFrame,
}) async {
  if (signal?.aborted == true || !seconds.isFinite || seconds < 0) return null;
  if (!isInlineVideo(bytes, mimeType)) {
    onUnusableSample?.call();
    return null;
  }
  final video = web.HTMLVideoElement()
    ..preload = 'auto'
    ..muted = true
    ..playsInline = true;
  final result = Completer<StillPixels?>();
  double? firstBlack;
  var triedMiddle = false;
  final listeners = <StreamSubscription<web.Event>>[];
  void finish([StillPixels? pixels]) {
    if (!result.isCompleted) result.complete(pixels);
  }

  void capture() {
    if (result.isCompleted || video.seeking || video.readyState < 2) return;
    try {
      if (video.videoWidth < 1 || video.videoHeight < 1) return finish();
      final scale = math.min(
        1.0,
        math.min(1280 / video.videoWidth, 720 / video.videoHeight),
      );
      final width = (video.videoWidth * scale).round();
      final height = (video.videoHeight * scale).round();
      final canvas = web.HTMLCanvasElement()
        ..width = width
        ..height = height;
      final ctx = canvas.getContext('2d') as web.CanvasRenderingContext2D;
      ctx.drawImage(video, 0, 0, width.toDouble(), height.toDouble());
      final pixels = ctx.getImageData(0, 0, width, height).data.toDart;
      final rgba = pixels.buffer.asUint8List(
        pixels.offsetInBytes,
        pixels.lengthInBytes,
      );
      if (!isBlackVideoStill(rgba) &&
          (acceptFrame == null || acceptFrame(rgba, width, height))) {
        return finish((rgba: rgba, width: width, height: height));
      }
      // Stay inside the already buffered local blob and retain the
      // original deadline. Leave room for an incomplete final GOP.
      final buffered = video.buffered;
      final current = video.currentTime;
      if (buffered.length > 0 && current >= buffered.start(0)) {
        final start = buffered.start(0);
        final last = buffered.end(0) - 0.25;
        if (firstBlack == null) {
          firstBlack = current;
          final next = math.min(current + 3, last);
          if (next > current + 0.25) {
            video.currentTime = next;
            return;
          }
        }
        if (!triedMiddle && last - start > 0.5) {
          triedMiddle = true;
          // A black tail needs an earlier point. A longer black intro
          // benefits from looking in the latter half of this same range.
          final fraction = firstBlack! < (start + last) / 2 ? 0.6 : 0.4;
          final middle = start + (last - start) * fraction;
          final next = middle.clamp(current - 8, current + 8).toDouble();
          if (next >= start &&
              next <= last &&
              (current - next).abs() > 0.25 &&
              (firstBlack! - next).abs() > 0.25) {
            video.currentTime = next;
            return;
          }
        }
      }
      onUnusableSample?.call();
      finish();
    } catch (_) {
      finish();
    }
  }

  final abort = ((web.Event _) => finish()).toJS;
  final url = web.URL.createObjectURL(
    web.Blob([bytes.toJS].toJS, web.BlobPropertyBag(type: mimeType)),
  );
  final deadline = Timer(const Duration(seconds: 4), finish);
  try {
    signal?.addEventListener('abort', abort);
    listeners.add(video.onError.listen((_) => finish()));
    listeners.add(video.onSeeked.listen((_) => capture()));
    listeners.add(
      video.onLoadedData.listen((_) {
        // Prefer the requested position only when locally buffered. Otherwise
        // sample near the start, without asking for a second range.
        try {
          final buffered = video.buffered;
          if (buffered.length > 0) {
            final end = buffered.end(0);
            final target = seconds < end ? seconds : math.min(1.0, end / 2);
            if (target > 0 && target > buffered.start(0)) {
              video.currentTime = target;
              return;
            }
          }
        } catch (_) {
          // The first decoded frame may still be available.
        }
        capture();
      }),
    );
    video.src = url;
    return await result.future;
  } finally {
    deadline.cancel();
    signal?.removeEventListener('abort', abort);
    for (final listener in listeners) {
      unawaited(listener.cancel());
    }
    web.URL.revokeObjectURL(url);
    video.removeAttribute('src');
    video.load();
  }
}
