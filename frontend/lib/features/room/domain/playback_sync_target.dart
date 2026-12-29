import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/core/time/synced_clock.dart';
import 'package:synctv_app/features/room/domain/playback_mode_config.dart';

class PlaybackSyncTarget {
  final double positionSeconds;
  final bool isAtEnd;

  const PlaybackSyncTarget({
    required this.positionSeconds,
    this.isAtEnd = false,
  });
}

/// A small in-buffer seek in a long GOP can take longer than the gap itself.
/// A zero-duration plan means the player is close enough to leave alone.
/// Outside the buffered window the normal seek policy still applies.
final class BufferedRateAdjustment {
  final double rate;
  final Duration duration;

  const BufferedRateAdjustment._(this.rate, this.duration);

  static BufferedRateAdjustment? plan({
    required Duration position,
    required PlaybackSyncTarget target,
    required double playbackRate,
    required Iterable<(Duration, Duration)> buffered,
  }) {
    if (!playbackRate.isFinite ||
        playbackRate < .75 ||
        playbackRate > 2 ||
        position.isNegative ||
        target.isAtEnd ||
        !target.positionSeconds.isFinite ||
        target.positionSeconds < 0) {
      return null;
    }
    final desired = target.positionSeconds * Duration.millisecondsPerSecond;
    final gap = desired - position.inMilliseconds;
    if (gap.abs() > 500 * playbackRate ||
        !buffered.any(
          (range) =>
              range.$1 <= position &&
              range.$1.inMilliseconds <= desired &&
              range.$2.inMilliseconds >= desired + 1000 * playbackRate,
        )) {
      return null;
    }
    // Leave sub-frame rounding and small clock-estimate errors alone. Limit
    // one correction to 8% for at most five seconds, without reversing it.
    if (gap.abs() < 65) {
      return BufferedRateAdjustment._(playbackRate, Duration.zero);
    }
    final cap = playbackRate * .08;
    final delta = (gap / 1500).clamp(-cap, cap);
    final ms = ((gap.abs() - 20) / delta.abs()).round().clamp(1, 5000);
    return BufferedRateAdjustment._(
      playbackRate + delta,
      Duration(milliseconds: ms),
    );
  }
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

/// A second cold seek discards data loaded for the first one. Once the
/// target and a second of playback at the room rate fit in the same range,
/// we can catch up without another round trip. A player with sparse or
/// missing buffer reports still gets a bounded retry when it can play.
bool shouldDeferPlaybackDrift({
  required bool isBuffering,
  required Duration? sinceSeek,
  required double targetSeconds,
  required double playbackRate,
  required Iterable<(Duration, Duration)> buffered,
}) {
  if (isBuffering) return true;
  // Skip up to two cold one-second snapshots, but allow the third even
  // when the browser never reported a usable buffered range.
  if (sinceSeek == null || sinceSeek >= const Duration(milliseconds: 2600)) {
    return false;
  }
  if (sinceSeek < const Duration(milliseconds: 750)) return true;
  final target = targetSeconds * Duration.millisecondsPerSecond;
  final through = target + playbackRate * Duration.millisecondsPerSecond;
  return !buffered.any(
    (range) =>
        range.$1.inMilliseconds <= target && range.$2.inMilliseconds >= through,
  );
}

/// After a sustained stall, check the next few buffer updates without
/// waiting for a periodic sample. A new stall starts a separate interval.
class BufferedStallRecovery {
  // A fragmented stream may need more than one append before the target
  // is usable. Limit the grace period to two normal two-second polls.
  static const _recoveryWindow = Duration(seconds: 4);

  Duration? _start;
  Duration? _resumed;
  Duration? _resumePosition;
  Duration _stalledLead = Duration.zero;

  bool get pending => _start != null;
  Duration get stalledLead => _stalledLead;

  /// Let a recovering player use the first buffered correction. A timer
  /// seek during this interval could discard the fragment being fetched.
  bool isRecovering(Duration now) {
    final resumed = _resumed;
    return resumed != null && now - resumed < _recoveryWindow;
  }

  void cancel() {
    _start = null;
    _resumed = null;
    _resumePosition = null;
    _stalledLead = Duration.zero;
  }

  bool observe({
    required bool buffering,
    required Duration now,
    required Duration position,
    required Iterable<(Duration, Duration)> buffered,
  }) {
    if (buffering) {
      if (_resumed != null) cancel();
      _start ??= now;
      // A stalled decoder can report tens of seconds of unusable data.
      // Only credit the growth beyond that lead when playback resumes.
      for (final (start, end) in buffered) {
        if (start <= position && end - position > _stalledLead) {
          _stalledLead = end - position;
        }
      }
      return false;
    }
    final start = _start;
    if (start == null) return false;
    final resumed = _resumed ??= now;
    final elapsed = now - resumed;
    final advanced = position - (_resumePosition ??= position);
    if (resumed - start < const Duration(milliseconds: 350) ||
        elapsed >= _recoveryWindow ||
        advanced.isNegative ||
        advanced > elapsed * 4 + const Duration(milliseconds: 500)) {
      cancel();
      return false;
    }
    // Chrome may still report a large buffered range during starvation.
    // Wait for the media clock to move past the first ready sample.
    return elapsed >= const Duration(milliseconds: 150) &&
        advanced >= const Duration(milliseconds: 100);
  }

  // A lagging polled clock alone is not evidence of a stall. Check the
  // real player clock again before seeking, including the buffer boundary.
  static bool canCatchUp({
    required PlaybackSyncTarget target,
    required Duration position,
    required Duration stalledLead,
    required double playbackRate,
    required PlaybackModeConfig config,
    required Iterable<(Duration, Duration)> buffered,
  }) {
    if (config.freeModeEnabled ||
        target.isAtEnd ||
        playbackRate <= 0 ||
        target.positionSeconds - position.inMilliseconds / 1000 <=
            config.autoSeekDriftThresholdSeconds) {
      return false;
    }
    final through =
        (target.positionSeconds + playbackRate) * 1000 +
        stalledLead.inMilliseconds;
    return buffered.any(
      (r) => r.$1 <= position && r.$2.inMilliseconds >= through,
    );
  }
}

/// A periodic snapshot can arrive between Safari's seeking and seeked events.
/// Do not let it overwrite the gesture or WebKit's transient pause.
bool canDriveRoomPlayer({
  required bool nativeInteractionPending,
  required bool explicit,
  required bool newRoomCommand,
  bool awaitingRoomClock = false,
}) =>
    explicit ||
    (!awaitingRoomClock && (!nativeInteractionPending || newRoomCommand));

/// A clock snapshot sent before a local request can arrive while waiting for
/// its echo. In particular it must not restart a player the user just paused.
bool replaysPendingPlaybackBaseline({
  required SyncTvPlaybackStatus? baseline,
  required SyncTvPlaybackStatus next,
}) =>
    baseline != null &&
    baseline.version != null &&
    baseline.version == next.version &&
    baseline.clientOperationId == next.clientOperationId &&
    baseline.hasSamePlaybackSource(next) &&
    baseline.entry?.id == next.entry?.id &&
    baseline.entry?.live == false &&
    baseline.isPlaying == next.isPlaying &&
    baseline.playbackRate == next.playbackRate;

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

/// While paused the clock never catches up on its own. A new position
/// command should move the viewer even inside the automatic drift tolerance.
bool shouldFollowRoomSeek({
  required SyncTvPlaybackStatus? previous,
  required SyncTvPlaybackStatus next,
  required PlaybackModeConfig config,
  required bool deferDriftSeek,
  required bool nativeInteractionPending,
  bool recoveredRoomClock = false,
  Duration? playingPosition,
  Duration? pausedPosition,
  Iterable<(Duration, Duration)> buffered = const [],
  DateTime? now,
}) {
  if (config.freeModeEnabled) return false;
  // An offline viewer may have missed a pause or a short scrub. Reconcile
  // the first paused snapshot against the actual player, even if the room
  // position itself did not change during the outage.
  if (recoveredRoomClock && !next.isPlaying && !nativeInteractionPending) {
    return true;
  }
  // Pauses and speed changes can preserve a gap left by a cold seek.
  // A delayed play command can also start a buffered viewer well behind
  // the room. Only match the player's state before this command.
  final position = previous?.isPlaying == true
      ? playingPosition
      : next.isPlaying
      ? pausedPosition
      : null;
  if (position != null &&
      !nativeInteractionPending &&
      previous != null &&
      next.entry?.live == false &&
      roomPlaybackCommandChanged(previous: previous, next: next)) {
    final movingCommand =
        !deferDriftSeek &&
        (!previous.isPlaying || previous.playbackRate != next.playbackRate) &&
        next.playbackRate.isFinite &&
        next.playbackRate > 0 &&
        next.generatedAtMillis > 0 &&
        next.generatedAtMillis >= previous.generatedAtMillis &&
        (previous.version == null ||
            next.version == null ||
            next.version! > previous.version!);
    if (!next.isPlaying || movingCommand) {
      final seconds = next.isPlaying
          ? next.derivedCurrentTime(now: now ?? SyncedClock.now())
          : next.currentTime;
      final target = seconds * Duration.millisecondsPerSecond;
      final through =
          target + next.playbackRate * Duration.millisecondsPerSecond;
      if (buffered.any(
        (range) =>
            range.$1 <= position &&
            position < range.$2 &&
            range.$1.inMilliseconds <= target &&
            target < range.$2.inMilliseconds &&
            (!next.isPlaying || through <= range.$2.inMilliseconds),
      )) {
        return true;
      }
    }
  }
  // Pause and scrub can be coalesced into one update before it arrives.
  return (deferDriftSeek || nativeInteractionPending || !next.isPlaying) &&
      roomPositionJumped(
        previous: previous,
        next: next,
        driftThresholdSeconds: config.manualSeekDriftThresholdSeconds,
      );
}

/// A playing seek waits for the next keyframe while the room clock advances.
/// Offer one local alignment when both positions are in a continuous buffer.
/// A clock snapshot alone must not renew that opportunity.
class BufferedSeekAlignment {
  bool _pending = false;
  bool _automatic = false;
  String? _localSeek;

  bool get pending => _pending;

  /// A second correction can run as soon as the buffer covers the target.
  /// When it does not, throttle only repeated automatic cold seeks.
  bool protectAutomatic(Duration elapsed) =>
      _pending && _automatic && elapsed < const Duration(seconds: 8);

  void cancel() {
    _pending = false;
    _automatic = false;
    _localSeek = null;
  }

  /// A local scrub updates the room clock optimistically. Its server echo
  /// can therefore look like an unchanged position despite a long decode.
  void awaitSeekConfirmation(String operationId) {
    cancel();
    if (operationId.isNotEmpty) _localSeek = operationId;
  }

  void rejectSeek(String operationId) {
    if (_localSeek == operationId) cancel();
  }

  /// A viewer joining a moving room can load the right keyframe and still
  /// fall behind while decoding it. Recheck once in a continuous buffer.
  void observeOpening({
    required SyncTvPlaybackStatus status,
    required PlaybackModeConfig config,
  }) {
    cancel();
    _pending =
        !config.freeModeEnabled &&
        status.isPlaying &&
        status.entry?.live == false;
  }

  /// A stalled player can fall behind without a room command. Track only
  /// forward seeks actually issued by drift correction. A buffered finish
  /// is never itself an automatic seek and cannot schedule another finish.
  void observeAutomaticSeek({
    required Duration position,
    required Duration target,
    required SyncTvPlaybackStatus status,
    required PlaybackModeConfig config,
  }) {
    if (target <= position) {
      cancel();
      return;
    }
    observeOpening(status: status, config: config);
    _automatic = _pending;
  }

  void observe({
    required SyncTvPlaybackStatus? previous,
    required SyncTvPlaybackStatus next,
    required PlaybackModeConfig config,
  }) {
    if (config.freeModeEnabled ||
        !next.isPlaying ||
        next.entry?.live != false ||
        previous == null ||
        !previous.hasSamePlaybackSource(next)) {
      cancel();
    } else if (_localSeek == next.clientOperationId) {
      observeOpening(status: next, config: config);
    } else if (roomPlaybackCommandChanged(previous: previous, next: next)) {
      cancel();
      _pending =
          previous.isPlaying &&
          roomPositionJumped(
            previous: previous,
            next: next,
            driftThresholdSeconds: config.manualSeekDriftThresholdSeconds,
          );
    }
  }

  bool take({
    required Duration? sinceSeek,
    required PlaybackSyncTarget target,
    required Duration position,
    required double playbackRate,
    required Iterable<(Duration, Duration)> buffered,
  }) {
    if (!_pending || sinceSeek == null) return false;
    if (sinceSeek >= const Duration(seconds: 12) || target.isAtEnd) {
      cancel();
      return false;
    }
    if (sinceSeek < const Duration(milliseconds: 800)) return false;
    final through = (target.positionSeconds + playbackRate) * 1000;
    final ready = buffered.any(
      (r) =>
          r.$1 <= position &&
          position < r.$2 &&
          r.$1.inMilliseconds <= target.positionSeconds * 1000 &&
          r.$2.inMilliseconds >= through,
    );
    if (ready) cancel();
    return ready;
  }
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
