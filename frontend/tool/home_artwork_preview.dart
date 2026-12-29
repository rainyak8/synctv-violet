/// Offline adapter for the home showcase. Not composed into AppShell.
///
/// Only use test inputs and already decoded, viewer-scoped video frames.
library;

import 'dart:ui' as ui;

import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_room_card.dart';
import 'package:synctv_app/src/generated/proto/client.pb.dart' as client;
import 'package:synctv_app/src/generated/proto/common.pbenum.dart' as common;

/// One test session, one room and one media item. A video still must be
/// supplied independently. Neither a file thumbnail nor a storyboard URL
/// establishes that the pixels came from a video frame.
class OfflineRoomArtwork {
  const OfflineRoomArtwork({
    required this.discovery,
    required this.membership,
    required this.playback,
    required this.media,
    this.videoStill,
  });

  final client.RoomDiscoveryItem discovery;
  final client.MyRoom membership;
  final client.PlaybackState playback;
  final client.Media media;
  final ({String roomId, String mediaId, ui.Image image})? videoStill;

  SpotlightArtwork? select(String roomId) {
    const available =
        client.ResourceAvailability.RESOURCE_AVAILABILITY_AVAILABLE;
    bool visible(client.Room room) =>
        room.id == roomId &&
        room.hasIsPublic() &&
        room.isPublic &&
        !room.isBanned &&
        !room.creatorBlocked &&
        !room.passwordEnabled &&
        !room.settings.requireApproval &&
        room.status == common.RoomStatus.ROOM_STATUS_ACTIVE &&
        room.availability == available;
    if (roomId.isEmpty ||
        !discovery.joined ||
        discovery.access !=
            client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER ||
        !visible(discovery.room) ||
        !visible(membership.room) ||
        membership.permissions.toInt() &
                RoomEffectivePermissions.browseLibrary ==
            0 ||
        playback.roomId != roomId ||
        !playback.isPlaying ||
        playback.hasTarget() ||
        playback.targetHash.isNotEmpty ||
        media.roomId != roomId ||
        media.id.isEmpty ||
        media.id != playback.playingMediaId ||
        media.availability != available) {
      return null;
    }

    if (videoStill case final still?
        when still.roomId == roomId && still.mediaId == media.id) {
      return (image: still.image, sourceLabel: '视频画面');
    }
    return null;
  }
}
