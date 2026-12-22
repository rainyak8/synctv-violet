import 'dart:ui' as ui;

import 'package:fixnum/fixnum.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/contracts/proto_mapping.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';
import 'package:synctv_app/features/home/presentation/home_view.dart';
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
  late ui.Image portrait;
  late ui.Image landscape;
  late OfflineRoomArtwork sample;
  setUp(() {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder);
    final picture = recorder.endRecording();
    portrait = picture.toImageSync(2, 3);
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
      images: {'poster': portrait, 'thumb': portrait, 'cover': landscape},
      videoStill: (roomId: _roomId, mediaId: _mediaId, image: landscape),
    );
  });
  tearDown(() {
    portrait.dispose();
    landscape.dispose();
  });

  test('only explicit library poster fields outrank a supplied still', () {
    expect(sample.select(_roomId)?.image, same(portrait));
    expect(sample.select(_roomId)?.sourceLabel, '媒体库海报');
    final metadata = sample.media.metadata;
    expect(resourceMetadataToJson(metadata)['provider'], {
      'synology': {'posterUrl': 'poster'},
    });
    sample.media.sourceProvider = source.SourceProvider.SOURCE_PROVIDER_FNOS;
    expect(sample.select(_roomId)?.sourceLabel, '视频画面');
    metadata.provider.fnos = client.FnosPlaybackMetadata(
      media: client.FnosMediaPlaybackMetadata(posterUrl: 'poster'),
    );
    expect(sample.select(_roomId)?.image, same(portrait));
    expect(resourceMetadataToJson(metadata)['provider'], {
      'fnos': {
        'media': {'posterUrl': 'poster'},
      },
    });
    metadata.provider.fnos.media.posterUrl = 'unresolved';
    expect(sample.select(_roomId)?.image, same(landscape));
  });

  test('thumbnail, backdrop and stale still cannot become a poster', () {
    sample.media.metadata.provider.synology
      ..clearPosterUrl()
      ..backdropUrl = 'thumb';
    sample.media.id = sample.playback.playingMediaId = 'med_B';
    expect(sample.select(_roomId)?.sourceLabel, '媒体封面');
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

  testWidgets('a room cover is labeled only after its image loads', (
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
    expect(find.text('Room · Cover'), findsOneWidget);
    expect(find.text('媒体库海报'), findsNothing);
    expect(find.text('视频画面'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'home labels local artwork, then immediately drops it on pause or logout',
    (tester) async {
      final room = homeShowcaseRooms.first.copyWith(
        roomId: _roomId,
        discoveryAccess: client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER,
      );
      Future<void> render({bool signedIn = true}) async {
        await tester.pumpWidget(
          HomeShowcaseApp(
            state: HomeViewState(
              identity: signedIn
                  ? const AccountSessionIdentity()
                  : const AnonymousSessionIdentity(),
              hasServer: true,
              isLoading: false,
              isLoadingTaxonomy: false,
              rooms: [room],
              featuredRooms: [],
              joinedRooms: [room],
              categories: [],
              totalRooms: 1,
              page: 1,
              pageCount: 1,
              selectedCategoryId: '',
              selectedLabelCount: 0,
              favoriteRoomIdsInFlight: {},
              spotlightArtwork: sample.select,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      addTearDown(tester.view.reset);
      for (final width in [320.0, 1440.0]) {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = Size(width, 900);
        sample.playback.isPlaying = true;
        sample.media.metadata.provider.synology.posterUrl = 'poster';
        await render();
        expect(find.text('媒体库海报'), findsOneWidget);
        expect(
          tester.widget<RawImage>(find.byType(RawImage)).fit,
          BoxFit.contain,
        );
        sample.media.metadata.provider.synology.clearPosterUrl();
        await render();
        expect(find.text('视频画面'), findsOneWidget);
        expect(find.text('媒体库海报'), findsNothing);
        await render(signedIn: false);
        expect(find.byType(RawImage), findsNothing);
        sample.playback.isPlaying = false;
        await render();
        expect(find.byType(RawImage), findsNothing);
        expect(find.byType(CinemaBackdrop), findsNothing);
        expect(find.text(room.roomName), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox());
    },
  );
}
