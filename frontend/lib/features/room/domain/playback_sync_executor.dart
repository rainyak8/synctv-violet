import 'package:flutter/foundation.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/core/time/synced_clock.dart';
import 'package:synctv_app/features/room/domain/playback_mode_config.dart';
import 'package:synctv_app/features/room/domain/playback_sync_target.dart';

/// The player surface the playback sync loop drives. Keeping this an
/// interface lets the orchestration run under test without a live platform
/// player.
abstract class SyncedPlaybackPlayer {
  bool get isInitialized;
  double get playbackSpeed;
  bool get isPlaying;
  Duration get position;
  Duration get duration;
  Future<void> setPlaybackSpeed(double speed);
  Future<void> pause();
  Future<void> seekTo(Duration position);

  /// Starts playback through the platform's autoplay-aware path (a plain
  /// play can be rejected by browser autoplay policy).
  Future<void> play();
}

/// Drives [player] toward [status]: playback rate first, then pause, then
/// the seek decision, and only then playback start. Every step re-checks
/// [isCurrentSync] after its await and bails out without touching the player
/// again once a newer sync (or a controller replacement) has superseded
/// this one. Errors are swallowed after being reported through
/// [onSyncError], which decides whether they are worth surfacing.
Future<void> runPlaybackSync({
  required SyncedPlaybackPlayer player,
  required SyncTvPlaybackStatus status,
  required PlaybackModeConfig config,
  bool forceSeek = false,
  bool deferAutoSeek = false,
  Future<Duration?> Function()? readPausedPosition,
  required bool Function() isCurrentSync,
  required VoidCallback onPlayerMutated,
  required void Function(Object error) onSyncError,
  DateTime Function()? now,
}) {
  return _runPlaybackSync(
    player: player,
    status: status,
    config: config,
    forceSeek: forceSeek,
    deferAutoSeek: deferAutoSeek,
    readPausedPosition: readPausedPosition,
    isCurrentSync: isCurrentSync,
    onPlayerMutated: onPlayerMutated,
    onSyncError: onSyncError,
    now: now ?? SyncedClock.now,
  );
}

Future<void> _runPlaybackSync({
  required SyncedPlaybackPlayer player,
  required SyncTvPlaybackStatus status,
  required PlaybackModeConfig config,
  required bool forceSeek,
  required bool deferAutoSeek,
  required Future<Duration?> Function()? readPausedPosition,
  required bool Function() isCurrentSync,
  required VoidCallback onPlayerMutated,
  required void Function(Object error) onSyncError,
  required DateTime Function() now,
}) async {
  try {
    if (!isCurrentSync()) return;
    if (player.playbackSpeed != status.playbackRate) {
      await player.setPlaybackSpeed(status.playbackRate);
      if (!isCurrentSync()) return;
      onPlayerMutated();
    }

    final isLive = status.entry?.live == true;
    final target = isLive
        ? null
        : resolvePlaybackSyncTarget(
            status: status,
            duration: player.duration,
            now: now(),
          );
    final targetIsPlaying = target?.isAtEnd == true ? false : status.isPlaying;
    if (!targetIsPlaying && player.isPlaying) {
      await player.pause();
      if (!isCurrentSync()) return;
      onPlayerMutated();
    }
    if (target != null) {
      Duration? stoppedAt;
      if (!targetIsPlaying && readPausedPosition != null && !target.isAtEnd) {
        // pause() ends periodic sampling. Compare the final browser clock
        // with the new room position.
        try {
          stoppedAt = await readPausedPosition();
        } catch (_) {
          // Fall back to the latest player value if a clock is unavailable.
        }
        if (!isCurrentSync()) return;
      }
      final currentPositionSeconds =
          (stoppedAt ?? player.position).inMilliseconds / 1000.0;
      final positionDrift = (currentPositionSeconds - target.positionSeconds)
          .abs();
      final shouldAutoSeek =
          !deferAutoSeek &&
          shouldAutoSeekToPlaybackSyncTarget(
            currentPositionSeconds: currentPositionSeconds,
            target: target,
            driftThresholdSeconds: config.autoSeekDriftThresholdSeconds,
            freeModeEnabled: config.freeModeEnabled,
          );
      final shouldManualSeek =
          forceSeek && positionDrift >= config.manualSeekDriftThresholdSeconds;
      // Replayed past-end snapshots must not reissue a completed seek.
      // Preserve the player's precise duration instead of rounding it twice.
      final seekToEnd = target.isAtEnd && player.position != player.duration;
      if (seekToEnd || shouldManualSeek || shouldAutoSeek) {
        await player.seekTo(
          target.isAtEnd
              ? player.duration
              : Duration(milliseconds: (target.positionSeconds * 1000).toInt()),
        );
        if (!isCurrentSync()) return;
        onPlayerMutated();
      }
    }

    if (targetIsPlaying && !player.isPlaying) {
      await player.play();
      if (!isCurrentSync()) return;
      onPlayerMutated();
    }
    if (isCurrentSync()) onPlayerMutated();
  } catch (error) {
    onSyncError(error);
  }
}
