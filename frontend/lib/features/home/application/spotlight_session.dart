import 'dart:ui' as ui;

import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';

typedef PlaybackNotice = RoomResourceWatchEvent<SyncTvPlaybackStatus>;
typedef PlaybackWatch = Stream<PlaybackNotice> Function(String roomId);
typedef SpotlightFrame = ({ui.Image image, String frameId});
typedef SpotlightPreview = ({SpotlightFrame? frame, String? title});

enum StillAccess { current, changed, denied }

enum PreviewFailure { denied, disconnected }

/// An identical browser video request cannot recover this sample. Carry no
/// grant or image bytes across the decoder boundary.
enum VideoStillRejected implements Exception { grant, sample }

typedef PreviewFailureCallback = void Function(
  String roomId,
  PreviewFailure reason,
);

// Watch streams carry gRPC codes. Transport exceptions carry HTTP status.
bool isTemporaryPreviewStatus(int code) =>
    const {4, 8, 13, 14, 408, 429}.contains(code) ||
    (code >= 500 && code < 600);

/// A temporary watch failure or full extraction queue has no negative cache
/// entry, so it can be retried sooner with a fresh playback grant.
final class PreviewUnavailable implements Exception {
  const PreviewUnavailable();
}

/// The server verified access and found no representative video frame.
final class AuthorizedEmptyStill implements Exception {
  const AuthorizedEmptyStill();
}

abstract interface class SpotlightProvider {
  SpotlightSession? spotlightSession(String userId);
}

/// Bound to one account and endpoint. No raw credential or media URL belongs
/// in HomeViewState, the widget key, a diagnostic or a shared image cache.
class SpotlightSession {
  const SpotlightSession({
    this.generation,
    this.userId = '',
    this.multiplexed = false,
    this.memberOnly = false,
    this.memberSession,
    required this.server,
    required this.isCurrent,
    required this.checkAccess,
    required this.watchState,
    required this.getMedia,
    required this.watchPlayback,
    this.still,
    this.getPlaylist,
    this.alistStill,
    this.checkAlistStill,
    this.stoppedStill,
    this.checkStoppedStill,
    this.transientFailure,
    this.checkPublicVisibility,
    this.checkMemberVisibility,
  });

  final Uri server;
  final int? generation;
  final String userId;
  final bool multiplexed;
  final bool memberOnly;
  final SpotlightSession? memberSession;
  final bool Function() isCurrent;
  final bool Function(Object error)? transientFailure;
  final Future<bool> Function(String roomId) checkAccess;
  final Future<bool> Function(String roomId)? checkPublicVisibility;
  final Future<bool> Function(String roomId)? checkMemberVisibility;
  Future<bool> Function(String roomId)? get checkVisibility =>
      memberOnly ? checkMemberVisibility : checkPublicVisibility;
  final PlaybackWatch watchState;
  final Future<RoomMediaItem> Function(String roomId, String mediaId) getMedia;
  final Future<RoomPlaylistItem> Function(String roomId, String playlistId)?
  getPlaylist;
  final Stream<SpotlightFrame> Function(Uri uri, String targetHash)? alistStill;
  final Stream<SpotlightPreview> Function(String roomId, String cursor)?
  stoppedStill;
  // A null frame ID represents an authorized title with no visible pixels.
  final Future<StillAccess> Function(
    String roomId,
    String cursor,
    String? frameId,
  )?
  checkStoppedStill;
  final Future<StillAccess> Function(
    String roomId,
    String id,
    String targetHash,
    String? frameId,
  )?
  checkAlistStill;
  final PlaybackWatch watchPlayback;
  final Stream<ui.Image> Function(Uri uri, double seconds)? still;
}
