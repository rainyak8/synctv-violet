import 'package:synctv_app/contracts/synctv_models.dart';

class PlaybackSyncTarget {
  final double positionSeconds;
  final bool isAtEnd;

  const PlaybackSyncTarget({
    required this.positionSeconds,
    this.isAtEnd = false,
  });
}

PlaybackSyncTarget resolvePlaybackSyncTarget({
  required SyncTvPlaybackStatus status,
  required Duration duration,
  required DateTime now,
}) {
  final computedTime = status.derivedCurrentTime(now: now);
  if (!computedTime.isFinite || computedTime <= 0) {
    return const PlaybackSyncTarget(positionSeconds: 0);
  }
  if (duration <= Duration.zero) {
    return PlaybackSyncTarget(positionSeconds: computedTime);
  }
  final durationSeconds = duration.inMilliseconds / 1000.0;
  if (durationSeconds <= 0) {
    return PlaybackSyncTarget(positionSeconds: computedTime);
  }
  if (computedTime >= durationSeconds) {
    return PlaybackSyncTarget(positionSeconds: durationSeconds, isAtEnd: true);
  }
  return PlaybackSyncTarget(positionSeconds: computedTime);
}

bool shouldAutoSeekToPlaybackSyncTarget({
  required double currentPositionSeconds,
  required PlaybackSyncTarget target,
  required double driftThresholdSeconds,
  required bool freeModeEnabled,
}) {
  if (freeModeEnabled) return false;
  return (currentPositionSeconds - target.positionSeconds).abs() >
      driftThresholdSeconds;
}

/// A periodic snapshot can arrive between Safari's seeking and seeked events.
/// Do not let it overwrite the gesture or WebKit's transient pause.
bool canDriveRoomPlayer({
  required bool nativeInteractionPending,
  required bool explicit,
  required bool newRoomCommand,
}) => !nativeInteractionPending || explicit || newRoomCommand;

bool roomPlaybackCommandChanged({
  required SyncTvPlaybackStatus? previous,
  required SyncTvPlaybackStatus next,
}) {
  if (previous == null || !previous.hasSamePlaybackSource(next)) return false;
  final newCommand =
      next.clientOperationId.isNotEmpty &&
      next.clientOperationId != previous.clientOperationId;
  // Older clients can omit the command ID. A new state version can still
  // carry an explicit seek. Replayed snapshots must not repeat that seek.
  final newVersion =
      next.version != null &&
      previous.version != null &&
      next.version! > previous.version!;
  return newCommand || newVersion;
}

/// A new room command can move the playhead while the local player waits
/// for data. Compare the two *room* clocks, never the buffering player.
bool roomPositionJumped({
  required SyncTvPlaybackStatus? previous,
  required SyncTvPlaybackStatus next,
  required double driftThresholdSeconds,
}) {
  if (previous == null ||
      !roomPlaybackCommandChanged(previous: previous, next: next)) {
    return false;
  }
  var expected = previous.currentTime;
  if (previous.isPlaying && previous.generatedAtMillis > 0) {
    final elapsed = next.generatedAtMillis - previous.generatedAtMillis;
    if (elapsed > 0) expected += elapsed / 1000 * previous.playbackRate;
  }
  return (next.currentTime - expected).abs() >= driftThresholdSeconds;
}

/// Only a real browser position can confirm that the startup hint worked.
/// Keep normal open alignment when native HLS ignored it or the room jumped.
bool openedAtRoomPosition({
  required Duration? position,
  required PlaybackSyncTarget target,
  required double toleranceSeconds,
}) =>
    position != null &&
    position > Duration.zero &&
    !target.isAtEnd &&
    target.positionSeconds > 0 &&
    (position.inMilliseconds / 1000 - target.positionSeconds).abs() <=
        toleranceSeconds;
