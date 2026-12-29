import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/data/synctv_api/synctv_api_client.dart';
import 'package:synctv_app/data/synctv_api/synctv_room_media_service.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';
import 'package:synctv_app/src/generated/proto/client.pb.dart' as client;

void main() {
  const base = 'https://example.test';
  const room = 'room_A';
  const mediaId = 'med_A';
  const poster =
      '/api/providers/synology/image?kind=poster&serverId=s&itemId=12&mediaType=movie';
  const video =
      '/api/playback-providers/room_A/synology/v1/file-streams/direct/0?sig=s&uid=test&exp=4102444800';
  final server = Uri.parse(base);

  http.Response changed(String observation, String field, Object value) {
    final payload = jsonEncode({
      'observeId': observation,
      'eventCursor': {'sequence': 1},
      field: value,
    });
    return http.Response(
      'event: changed\ndata: $payload\n\n',
      200,
      headers: {'content-type': 'text/event-stream'},
    );
  }

  final mock = MockClient((request) async {
    expect(request.url.origin, base);
    expect(request.method, 'GET');
    switch (request.url.path) {
      case '/api/rooms/$room/watch/playback-state':
        return changed('playback-state', 'playbackState', {
          'roomId': room,
          'playingMediaId': mediaId,
          'targetHash': 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
          'isPlaying': true,
          'speed': 1,
          'position': 3,
        });
      case '/api/rooms/$room/media/$mediaId':
        return http.Response(
          jsonEncode({
            'id': mediaId,
            'roomId': room,
            'sourceProvider': 'SOURCE_PROVIDER_SYNOLOGY',
            'availability': 'RESOURCE_AVAILABILITY_AVAILABLE',
            'metadata': {
              'provider': {
                'synology': {'posterUrl': poster},
              },
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      case '/api/rooms/$room/watch/playback':
        return changed('playback', 'playback', {
          'roomId': room,
          'mediaId': mediaId,
          'provider': 'SOURCE_PROVIDER_SYNOLOGY',
          'defaultMode': 'proxied',
          'playbackInfos': {
            'proxied': {
              'medias': [
                {'format': 'mp4', 'url': video},
              ],
            },
          },
        });
      default:
        fail('Unexpected request');
    }
  });
  final api = SyncTvApiClient(
    baseUrl: base,
    session: SyncTvSession(),
    httpClient: mock,
  );
  final service = SyncTvRoomMediaDomainService(api);

  test(
    'only explicit room visibility survives discovery and membership mapping',
    () {
      final raw = client.Room(id: room);
      expect(api.mapRoom(raw).hasExplicitVisibility, isFalse);
      raw.isPublic = true;
      expect(
        api
            .mapRoomDiscoveryItem(client.RoomDiscoveryItem(room: raw))
            .hasExplicitVisibility,
        isTrue,
      );
      expect(
        api.mapMyRoom(client.MyRoom(room: raw)).hasExplicitVisibility,
        isTrue,
      );
    },
  );

  test(
    'only the matching signed stream is usable after protobuf mapping',
    () async {
      addTearDown(mock.close);
      final state =
          await service.watchPlaybackState(room).first
              as RoomResourceChanged<SyncTvPlaybackStatus>;
      expect(state.snapshot!.isPlaying, isTrue);
      expect(hasNoPlaybackTarget(state.snapshot!), isTrue);
      expect(state.snapshot!.entry!.roomId, room);
      expect(state.snapshot!.entry!.id, mediaId);
      final media = await service.getMedia(room, mediaId);
      expect(isPreviewableMedia(room, mediaId, media), isTrue);
      expect(roomFrameUri(server, room, mediaId, media), isNull);
      final snapshot =
          await service.watchPlaybackSnapshot(room).first
              as RoomResourceChanged<SyncTvPlaybackStatus>;
      expect(
        roomFrameUri(server, room, mediaId, snapshot.snapshot!.entry),
        server.resolve(video),
      );
    },
  );

  test('dynamic watch and playlist detail resolve one signed MKV file', () async {
    const playlist = 'pl_1';
    const hash =
        'ecd01a6d1ef764976f5a7c27cc6b595e2188e4f15ffef3cda0d00376404a1ab9';
    const file =
        '/api/playback-providers/$room/alist/AbC-123/files/violet_mkv/0?sig=1.test&uid=usr_1&exp=4102444800';
    final transport = MockClient((request) async {
      expect(request.url.origin, base);
      switch (request.url.path) {
        case '/api/rooms/$room/watch/playback-state':
          return changed('playback-state', 'playbackState', {
            'roomId': room,
            'playingPlaylistId': playlist,
            'isPlaying': true,
            'targetHash': hash,
            'target': {
              'alist': {'relativePath': '/episode-02.mkv'},
            },
          });
        case '/api/rooms/$room/playlists/$playlist':
          return http.Response(
            jsonEncode({
              'playlist': {
                'id': playlist,
                'roomId': room,
                'isDynamic': true,
                'sourceProvider': 'SOURCE_PROVIDER_ALIST',
                'availability': 'RESOURCE_AVAILABILITY_AVAILABLE',
                'creatorId': 'usr_1',
              },
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        case '/api/rooms/$room/watch/playback':
          return changed('playback', 'playback', {
            'roomId': room,
            'playlistId': playlist,
            'target': {
              'alist': {'relativePath': '/episode-02.mkv'},
            },
            'provider': 'SOURCE_PROVIDER_ALIST',
            'defaultMode': 'proxy_direct',
            'playbackInfos': {
              'proxy_direct': {
                'medias': [
                  {
                    'format': 'hls',
                    'url': '/api/violet-mkv/v1/external.m3u8$file',
                  },
                ],
              },
            },
          });
        default:
          fail('Unexpected request');
      }
    });
    addTearDown(transport.close);
    final media = SyncTvRoomMediaDomainService(
      SyncTvApiClient(
        baseUrl: base,
        session: SyncTvSession(),
        httpClient: transport,
      ),
    );
    final state =
        await media.watchPlaybackState(room).first
            as RoomResourceChanged<SyncTvPlaybackStatus>;
    expect(hasAlistPlaybackTarget(state.snapshot!), isTrue);
    final detail = (await media.getPlaylist(room, playlist)).playlist;
    expect(isPreviewablePlaylist(room, playlist, 'usr_1', detail), isTrue);
    expect(isPreviewablePlaylist(room, playlist, 'usr_2', detail), isFalse);
    final snapshot =
        await media.watchPlaybackSnapshot(room).first
            as RoomResourceChanged<SyncTvPlaybackStatus>;
    final entry = snapshot.snapshot!.entry;
    expect(roomFrameUri(server, room, playlist, entry), isNull);
    expect(
      roomFrameUri(
        server,
        room,
        playlist,
        entry,
        targetHash: state.snapshot!.targetHash,
      ),
      server.resolve(file),
    );
  });
}
