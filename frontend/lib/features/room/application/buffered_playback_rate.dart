import 'dart:async';

import 'package:video_player/video_player.dart';

import '../domain/playback_sync_target.dart';

/// One measurement per play or speed change, followed by one bounded
/// adjustment of the web runtime. This never changes the user's speed setting.
final class BufferedPlaybackRate {
  Timer? _timer;
  void Function()? _restore;

  void cancel() {
    _timer?.cancel();
    _timer = null;
    final restore = _restore;
    _restore = null;
    restore?.call();
  }

  static Future<void> _setRate(
    Future<void> Function(double) setLocalRate,
    double rate,
  ) async {
    try {
      await setLocalRate(rate);
    } catch (_) {
      // Some native web players decline rate changes.
    }
  }

  void measureAfterStart({
    required VideoPlayerController controller,
    required Future<void> Function(double) setLocalRate,
    required double roomRate,
    required bool Function() isCurrent,
    required PlaybackSyncTarget Function() target,
  }) {
    cancel();
    _timer = Timer(const Duration(milliseconds: 250), () async {
      final token = _timer;
      bool valid() =>
          token == _timer &&
          isCurrent() &&
          controller.value.isInitialized &&
          controller.value.isPlaying &&
          !controller.value.isBuffering &&
          controller.value.playbackSpeed == roomRate;
      if (!valid()) return;
      Duration? position;
      try {
        position = await controller.position;
      } catch (_) {
        return;
      }
      if (position == null || !valid()) return;
      final plan = BufferedRateAdjustment.plan(
        position: position,
        target: target(),
        playbackRate: roomRate,
        buffered: controller.value.buffered.map((r) => (r.start, r.end)),
      );
      if (plan == null || plan.duration == Duration.zero) return;
      _restore = () {
        if (controller.value.isInitialized &&
            controller.value.playbackSpeed == roomRate) {
          unawaited(_setRate(setLocalRate, roomRate));
        }
      };
      _timer = Timer(plan.duration, cancel);
      await _setRate(setLocalRate, plan.rate);
    });
  }
}
