import 'package:synctv_app/contracts/synctv_models.dart';

enum PlaybackPlayerUpdateAction { dispose, drain, keep, initialize, reload }

bool isMkvPlaybackUrl(String url) =>
    Uri.tryParse(url)?.path.contains('/api/violet-mkv/v1/') == true;

/// An offered swarm can remain in room snapshots while this viewer plays
/// HTTP (disabled, unsupported, or a failed P2P attempt). Reopening the
/// same player for each snapshot can interrupt a pending MP4 range seek.
bool playbackP2pRouteChanged({
  required bool enabled,
  required String active,
  required String previousOffer,
  required String nextOffer,
}) {
  if (active.isNotEmpty) return !enabled || active != nextOffer;
  return enabled && nextOffer.isNotEmpty && previousOffer != nextOffer;
}

/// Start a progressive file or MKV HLS near the room clock. The actual duration and
/// the latest room state still take precedence once the player is ready.
double? webVideoStartPosition(
  SyncTvPlaybackStatus? status,
  DateTime now, {
  bool progressive = false,
}) {
  final entry = status?.entry;
  if (status == null ||
      entry == null ||
      entry.live ||
      (!progressive && !isMkvPlaybackUrl(entry.url))) {
    return null;
  }
  final seconds = status.derivedCurrentTime(now: now);
  if (!seconds.isFinite || seconds <= 0) return null;
  final duration = entry.metadata['durationSeconds'];
  if (duration is num &&
      duration.isFinite &&
      duration > 0 &&
      seconds >= duration) {
    // Stay inside the last fragment, even if the room has reached the end.
    return duration > 0.001 ? duration - 0.001 : null;
  }
  return seconds;
}

SyncTvPlaybackStatus? mergeReloadedPlaybackSource({
  required SyncTvPlaybackStatus requested,
  required SyncTvPlaybackStatus? current,
  required SyncTvPlaybackStatus? snapshot,
}) {
  final entry = current?.entry;
  final refreshed = snapshot?.entry;
  if (current == null ||
      entry == null ||
      refreshed == null ||
      refreshed.url.isEmpty ||
      !current.hasSamePlaybackSource(requested) ||
      requested.entry?.playbackAttachmentIdentity !=
          entry.playbackAttachmentIdentity ||
      !entry.hasSamePlaybackIdentity(refreshed)) {
    return null;
  }
  return mergePlaybackStatusSnapshot(
    current: current,
    incoming: snapshot!,
    incomingHasTiming: false,
  );
}

bool playbackSyncCorrectionRequired({
  required bool isLive,
  required bool targetIsPlaying,
  required bool playerIsPlaying,
  required bool positionRequiresCorrection,
}) {
  return targetIsPlaying != playerIsPlaying ||
      (!isLive && positionRequiresCorrection);
}

bool activePlaybackSourceCanContinue({
  required int? expireAt,
  required DateTime now,
}) {
  if (expireAt == null || expireAt <= 0 || expireAt > 8640000000000) {
    return false;
  }
  final expiresAt = DateTime.fromMillisecondsSinceEpoch(
    expireAt * 1000,
    isUtc: true,
  );
  return expiresAt.isAfter(now.toUtc());
}

bool liveStreamGenerationChanged(
  RoomMediaEntry? previous,
  RoomMediaEntry? next,
) {
  return next?.live == true &&
      next!.isLiveStreamPlayable &&
      previous?.liveStreamGenerationId != next.liveStreamGenerationId;
}

bool managedLiveStreamEnded(RoomMediaEntry? previous, RoomMediaEntry? next) {
  return previous != null &&
      next != null &&
      previous.hasSamePlaybackIdentity(next) &&
      previous.live &&
      next.live &&
      previous.liveStreamAvailability == SyncTvLiveStreamAvailability.live &&
      previous.liveStreamGenerationId.isNotEmpty &&
      next.liveStreamAvailability == SyncTvLiveStreamAvailability.offline;
}

bool shouldRetainActivePlaybackSource({
  required RoomMediaEntry? previous,
  required RoomMediaEntry? next,
  required bool authoritativeSourceChanged,
  required bool activeSourceCanContinue,
}) {
  return !authoritativeSourceChanged &&
      activeSourceCanContinue &&
      previous != null &&
      next != null &&
      previous.playbackAttachmentIdentity == next.playbackAttachmentIdentity;
}

PlaybackPlayerUpdateAction playbackPlayerUpdateAction({
  required RoomMediaEntry? previous,
  required RoomMediaEntry? next,
  required bool hasController,
  required bool controllerHasPlayed,
  required bool isDrainingEndedLiveStream,
  required bool samePlayerSource,
  bool forceReload = false,
}) {
  if (next == null || next.url.isEmpty || !next.isLiveStreamPlayable) {
    final canContinueDrain =
        hasController &&
        previous != null &&
        next != null &&
        previous.hasSamePlaybackIdentity(next) &&
        (isDrainingEndedLiveStream ||
            (controllerHasPlayed && managedLiveStreamEnded(previous, next)));
    if (canContinueDrain) return PlaybackPlayerUpdateAction.drain;
    return PlaybackPlayerUpdateAction.dispose;
  }
  if (!hasController) return PlaybackPlayerUpdateAction.initialize;
  if (forceReload || liveStreamGenerationChanged(previous, next)) {
    return PlaybackPlayerUpdateAction.reload;
  }
  return samePlayerSource
      ? PlaybackPlayerUpdateAction.keep
      : PlaybackPlayerUpdateAction.initialize;
}
