import 'dart:ui' as ui;

import 'package:fixnum/fixnum.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/proto_mapping.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';
import 'package:synctv_app/features/home/showcase/home_showcase.dart';
import 'package:synctv_app/src/generated/proto/client.pb.dart' as client;
import 'package:synctv_app/src/generated/proto/common.pbenum.dart' as common;
import 'package:synctv_app/src/generated/proto/source_config.pbenum.dart'
    as source;

import '../../../tool/home_artwork_preview.dart';

const _roomId = 'room_A';
const _mediaId = 'med_A';
const _available = client.ResourceAvailability.RESOURCE_AVAILABILITY_AVAILABLE;

void main() {
  // Tiny transparent test buffers only. No external art, data or video access.
  late ui.Image landscape;
  late OfflineRoomArtwork sample;
  setUp(() {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder);
    final picture = recorder.endRecording();
    landscape = picture.toImageSync(16, 9);
    picture.dispose();
    client.Room room() => client.Room(
      id: _roomId,
      isPublic: true,
      status: common.RoomStatus.ROOM_STATUS_ACTIVE,
      availability: _available,
    );
    sample = OfflineRoomArtwork(
      discovery: client.RoomDiscoveryItem(
        room: room(),
        joined: true,
        access: client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER,
      ),
      membership: client.MyRoom(
        room: room(),
        permissions: Int64(RoomEffectivePermissions.browseLibrary),
      ),
      playback: client.PlaybackState(
        roomId: _roomId,
        isPlaying: true,
        playingMediaId: _mediaId,
      ),
      media: client.Media(
        id: _mediaId,
        roomId: _roomId,
        availability: _available,
        sourceProvider: source.SourceProvider.SOURCE_PROVIDER_SYNOLOGY,
        metadata: client.ResourceMetadata(
          provider: client.PlaybackMetadata(
            synology: client.SynologyPlaybackMetadata(posterUrl: 'poster'),
          ),
        ),
        cover: client.MediaCover(url: 'cover'),
        thumbnail: client.MediaThumbnail(url: 'thumb'),
      ),
      videoStill: (roomId: _roomId, mediaId: _mediaId, image: landscape),
    );
  });
  tearDown(() {
    landscape.dispose();
  });

  test(
    'a matched video frame is the only valid source despite provider metadata',
    () {
      expect(sample.select(_roomId)?.image, same(landscape));
      expect(sample.select(_roomId)?.sourceLabel, '视频画面');
      final metadata = sample.media.metadata;
      expect(resourceMetadataToJson(metadata)['provider'], {
        'synology': {'posterUrl': 'poster'},
      });
      sample.media.sourceProvider = source.SourceProvider.SOURCE_PROVIDER_FNOS;
      expect(sample.select(_roomId)?.sourceLabel, '视频画面');
      metadata.provider.fnos = client.FnosPlaybackMetadata(
        media: client.FnosMediaPlaybackMetadata(posterUrl: 'poster'),
      );
      expect(sample.select(_roomId)?.image, same(landscape));
      expect(resourceMetadataToJson(metadata)['provider'], {
        'fnos': {
          'media': {'posterUrl': 'poster'},
        },
      });
      metadata.provider.fnos.media.posterUrl = 'unresolved';
      expect(sample.select(_roomId)?.image, same(landscape));
    },
  );

  test('thumbnail, backdrop and stale still cannot become a poster', () {
    sample.media.metadata.provider.synology
      ..clearPosterUrl()
      ..backdropUrl = 'thumb';
    sample.media.id = sample.playback.playingMediaId = 'med_B';
    expect(sample.select(_roomId), isNull);
    sample.media.clearCover();
    expect(sample.select(_roomId), isNull);
    expect(sample.select('room_B'), isNull);
  });

  test('fail closed on denied, uncertain or inconsistent room access', () {
    final item = sample.discovery;
    final member = sample.membership;
    item.joined = false;
    expect(sample.select(_roomId), isNull);
    item
      ..joined = true
      ..access = client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_PASSWORD;
    expect(sample.select(_roomId), isNull);
    item.access = client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER;
    member.room.passwordEnabled = true;
    expect(sample.select(_roomId), isNull);
    member.room.passwordEnabled = false;
    member.permissions = Int64.ZERO;
    expect(sample.select(_roomId), isNull);
    member.permissions = Int64(RoomEffectivePermissions.browseLibrary);
    item.room.isPublic = false;
    expect(sample.select(_roomId), isNull);
    item.room.clearIsPublic();
    expect(sample.select(_roomId), isNull);
    item.room
      ..isPublic = true
      ..creatorBlocked = true;
    expect(sample.select(_roomId), isNull);
  });

  test('no current item, stale media and dynamic targets return no art', () {
    final state = sample.playback;
    state.isPlaying = false;
    expect(sample.select(_roomId), isNull);
    state
      ..isPlaying = true
      ..roomId = 'room_B';
    expect(sample.select(_roomId), isNull);
    state
      ..roomId = _roomId
      ..playingMediaId = 'med_B';
    expect(sample.select(_roomId), isNull);
    state
      ..playingMediaId = _mediaId
      ..targetHash = 'dynamic';
    expect(sample.select(_roomId), isNull);
    state.clearTargetHash();
    sample.media.roomId = 'room_B';
    expect(sample.select(_roomId), isNull);
  });

  testWidgets('even a cached manual cover cannot fill in for a missing frame', (
    tester,
  ) async {
    const ref = 'https://offline.invalid/room-cover';
    const provider = NetworkImage(ref);
    final cache = PaintingBinding.instance.imageCache;
    // Seed the exact Flutter cache key before mounting. No HTTP client is used.
    cache.putIfAbsent(
      provider,
      () => OneFrameImageStreamCompleter(
        Future.value(ImageInfo(image: landscape.clone())),
      ),
    );
    addTearDown(() => cache.evict(provider));
    final room = homeShowcaseRooms.first.copyWith(coverUrl: ref);
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(
          rooms: [room],
          joinedRooms: [room],
          featuredRooms: [],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Room · Cover'), findsNothing);
    expect(find.byType(CinemaBackdrop), findsOneWidget);
    expect(find.byType(RawImage), findsNothing);
    expect(find.text(room.roomName), findsOneWidget);
    expect(find.text('媒体库海报'), findsNothing);
    expect(find.text('视频画面'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
