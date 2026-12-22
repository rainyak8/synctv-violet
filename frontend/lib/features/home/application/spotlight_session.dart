import 'dart:ui' as ui;

import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';

typedef PlaybackNotice = RoomResourceWatchEvent<SyncTvPlaybackStatus>;
typedef PlaybackWatch = Stream<PlaybackNotice> Function(String roomId);

abstract interface class SpotlightProvider {
  SpotlightSession? spotlightSession(String userId);
}

/// Bound to one account and endpoint. No raw credential or media URL belongs
/// in HomeViewState, the widget key, a diagnostic or a shared image cache.
class SpotlightSession {
  const SpotlightSession({
    this.generation,
    required this.server,
    required this.isCurrent,
    required this.checkAccess,
    required this.watchState,
    required this.getMedia,
    required this.watchPlayback,
    required this.poster,
    this.still,
  });

  final Uri server;
  final int? generation;
  final bool Function() isCurrent;
  final Future<bool> Function(String roomId) checkAccess;
  final PlaybackWatch watchState;
  final Future<RoomMediaItem> Function(String roomId, String mediaId) getMedia;
  final PlaybackWatch watchPlayback;
  final Stream<ui.Image> Function(Uri uri) poster;
  final Stream<ui.Image> Function(Uri uri, double seconds)? still;
}
