import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart';
import 'package:synctv_app/src/generated/proto/common.pbenum.dart';
import 'package:synctv_app/src/generated/proto/source_config.pbenum.dart';

const _room = 'room_A';
const _media = 'med_A';
const _base = 'https://example.test/tv';
final _server = Uri.parse(_base);
const _available = ResourceAvailability.RESOURCE_AVAILABILITY_AVAILABLE;
const _poster =
    '/api/providers/synology/image?kind=poster&serverId=s&itemId=12&mediaType=movie';
const _proxy = '/api/playback-providers/$_room';
const _signed = 'sig=s&uid=user_1&exp=4102444800';
const _stream = '$_base$_proxy/alist/v1/files/direct/0?$_signed';

SyncTvRoom _access({bool explicit = true}) => SyncTvRoom(
  roomId: _room,
  roomName: '',
  creatorId: 'owner',
  hasExplicitVisibility: explicit,
  joined: true,
  status: RoomStatus.ROOM_STATUS_ACTIVE,
  availability: _available,
  discoveryAccess: RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER,
  myPermissions: RoomEffectivePermissions.browseLibrary,
);

RoomMediaItem _item(Object? poster) => RoomMediaItem(
  id: _media,
  name: '',
  url: '',
  roomId: _room,
  availability: _available,
  sourceProvider: SourceProvider.SOURCE_PROVIDER_SYNOLOGY,
  metadata: {
    'provider': {
      'synology': {'posterUrl': poster, 'itemId': '12'},
    },
  },
);

RoomPlaybackEntry _playing({
  String url = _stream,
  String format = 'mp4',
  bool live = false,
  String? subPath,
  SourceProvider provider = SourceProvider.SOURCE_PROVIDER_ALIST,
  Map<String, String> headers = const {},
  Map<String, dynamic> metadata = const {},
  List<SyncTvPlaybackModeOption> modes = const [],
  String selected = '',
}) => RoomPlaybackEntry(
  id: _media,
  roomId: _room,
  name: '',
  url: url,
  type: format,
  live: live,
  subPath: subPath,
  sourceProvider: provider,
  headers: headers,
  metadata: metadata,
  playbackModes: modes,
  selectedPlaybackMode: selected,
);

void main() {
  test('both discovery and membership must permit a public room preview', () {
    final room = _access();
    bool can(
      List<SyncTvRoom> rooms,
      List<SyncTvRoom> members, {
      String viewer = 'user_1',
    }) => canPreviewRoom(
      roomId: _room,
      userId: viewer,
      discovery: rooms,
      memberships: members,
    );
    expect(can([room], [room]), isTrue);
    expect(can([], [room]), isFalse);
    expect(can([room], []), isFalse);
    expect(can([room], [room, room]), isFalse);
    expect(can([room], [room], viewer: ''), isFalse);
    final restricted = room.copyWith(myPermissions: 0);
    expect(can([room], [restricted]), isFalse);
    expect(can([room], [restricted], viewer: 'owner'), isTrue);
    for (final denied in [
      _access(explicit: false),
      room.copyWith(joined: false),
      room.copyWith(creatorId: 'unknown'),
      room.copyWith(needPassword: true),
      room.copyWith(needVerify: true),
      room.copyWith(isBanned: true),
      room.copyWith(hidden: true),
      room.copyWith(isPublic: false),
      room.copyWith(creatorBlocked: true),
      room.copyWith(status: RoomStatus.ROOM_STATUS_UNSPECIFIED),
      room.copyWith(
        availability: ResourceAvailability.RESOURCE_AVAILABILITY_UNSPECIFIED,
      ),
      room.copyWith(
        discoveryAccess: RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_INVITATION,
      ),
    ]) {
      expect(can([room, denied], [room]), isFalse);
      expect(can([room], [denied]), isFalse);
    }
  });

  Uri? frame(RoomMediaEntry? entry) =>
      roomFrameUri(_server, _room, _media, entry);

  test('only canonical static IDs are accepted', () {
    expect(isStaticMediaId(_media), isTrue);
    for (final value in [
      '',
      'med_',
      'med_../A',
      'pl_A',
      'med_A?query=1',
      'med_A/file.mp4',
    ]) {
      expect(isStaticMediaId(value), isFalse);
    }
  });

  test('parental control and insecure servers suppress video frames', () {
    final media = _item(_poster).copyWith(
      metadata: {
        'provider': {
          'synology': {'parentalControlled': true},
        },
      },
    );
    expect(isPreviewableMedia(_room, _media, media), isFalse);
    final protected = _playing(
      url: _stream.replaceFirst('alist', 'synology'),
      provider: SourceProvider.SOURCE_PROVIDER_SYNOLOGY,
      metadata: {
        'playbackMetadata': {
          'synology': {'posterUrl': _poster, 'parentalControlled': true},
        },
      },
    );
    expect(frame(protected), isNull);
    final http = Uri.parse('http://example.test/tv');
    expect(
      roomFrameUri(
        http,
        _room,
        _media,
        _playing(url: _stream.replaceFirst('https:', 'http:')),
      ),
      isNull,
    );
  });

  test('provider posters, uploads and thumbnails cannot supply a frame', () {
    final item = _item(_poster)
        .copyWith(coverUrl: _poster, thumbnailUrl: _poster);
    expect(frame(item), isNull);
    for (final url in [
      _poster,
      '$_proxy/fnos/v1/thumbnail?$_signed',
      '$_proxy/fnos/v1/poster.webp?$_signed',
    ]) {
      expect(
        frame(
          _playing(url: url, provider: SourceProvider.SOURCE_PROVIDER_FNOS),
        ),
        isNull,
      );
    }
  });

  test('AList still accepts the exact file or its signed MKV wrapper', () {
    const direct = '$_proxy/alist/v1/files/direct/0?$_signed';
    const file = '$_proxy/alist/v1/files/violet_mkv/0?$_signed';
    const wrapper = '/api/violet-mkv/v1/master.m3u8$file';
    expect(frame(_playing(url: direct)), Uri.parse('$_base$direct'));
    expect(
      frame(_playing(url: direct.replaceFirst('/files/', '/file-streams/'))),
      isNull,
    );
    expect(
      frame(_playing(url: wrapper, format: 'hls')),
      Uri.parse('$_base$file'),
    );
    for (final mode in ['hevc-master', 'hevc-external']) {
      expect(
        frame(
          _playing(url: wrapper.replaceFirst('master', mode), format: 'hls'),
        ),
        Uri.parse('$_base$file'),
      );
    }
    for (final value in [
      file,
      wrapper.replaceFirst('master', 'other'),
      wrapper.replaceFirst('violet_mkv', 'direct'),
      wrapper.replaceFirst(_room, 'room_B'),
      wrapper.replaceFirst('/0?', '/1?'),
      '$wrapper&rid=$_room',
      '$wrapper&uid=other',
      wrapper.replaceFirst('v1/files', '../files'),
      wrapper.replaceFirst('v1/files', 'v1%2ffiles'),
      '$wrapper&path=secret',
    ]) {
      expect(frame(_playing(url: value, format: 'hls')), isNull);
    }
  });

  test('a transcoded AList manifest can use only its signed original', () {
    const manifest =
        '$_proxy/alist/v1/transcoded-hls-manifests/transcoded/0?$_signed';
    const file = '$_proxy/alist/v1/files/direct/0?$_signed';
    Uri? resolve(String original) => frame(
      _playing(
        url: manifest,
        format: 'hls',
        selected: 'proxy_transcoded',
        modes: [
          const SyncTvPlaybackModeOption(
            key: 'proxy_transcoded',
            urls: [SyncTvPlaybackUrlOption(name: '', url: manifest)],
          ),
          SyncTvPlaybackModeOption(
            key: 'proxy_direct',
            urls: [SyncTvPlaybackUrlOption(name: '', url: original)],
          ),
        ],
      ),
    );
    expect(resolve(file), Uri.parse('$_base$file'));
    for (final value in [
      file.replaceFirst(_room, 'room_B'),
      file.replaceFirst('v1', 'v2'),
      file.replaceFirst('user_1', 'user_2'),
      file.split('?').first,
      'https://another.test$file',
    ]) {
      expect(resolve(value), isNull);
    }
  });

  test('only server-selected signed progressive resources are eligible', () {
    expect(frame(_playing()), Uri.parse(_stream));
    const opaque = '$_proxy/direct-url/ver.7-X~e/stream.mp4?$_signed';
    expect(
      frame(
        _playing(
          url: opaque,
          provider: SourceProvider.SOURCE_PROVIDER_DIRECT_URL,
        ),
      ),
      Uri.parse('$_base$opaque'),
    );
    const direct =
        '$_proxy/direct-url/v1/streams/original/0?$_signed&rid=$_room';
    expect(
      frame(
        _playing(
          url: direct,
          format: 'video/webm',
          provider: SourceProvider.SOURCE_PROVIDER_DIRECT_URL,
        ),
      ),
      Uri.parse('$_base$direct'),
    );
    expect(frame(_playing(format: 'm3u8')), isNull);
    expect(frame(_playing(live: true)), isNull);
    expect(frame(_playing(subPath: 'dynamic')), isNull);
    expect(frame(_playing(headers: {'custom': 'value'})), isNull);
    expect(
      frame(_playing(provider: SourceProvider.SOURCE_PROVIDER_EMBY)),
      isNull,
    );
    expect(
      frame(
        _playing(
          modes: [
            const SyncTvPlaybackModeOption(
              key: 'direct',
              urls: [
                SyncTvPlaybackUrlOption(
                  name: '',
                  url: 'https://example.invalid',
                ),
              ],
            ),
          ],
        ),
      ),
      isNull,
    );
    expect(frame(_item(_poster).copyWith(url: _stream)), isNull);
    expect(roomFrameUri(_server, 'room_B', _media, _playing()), isNull);
    expect(roomFrameUri(_server, _room, 'med_B', _playing()), isNull);
    expect(frame(null), isNull);
  });

  test(
    'no source URL, manifest, unscoped proxy, redirect or unsigned resource',
    () {
      for (final url in [
        'https://example.test/movie.mp4',
        '$_base/api/providers/proxy/alist/entry.mp4?$_signed',
        _stream.replaceFirst(_base, 'https://example.invalid'),
        _stream.replaceFirst(_room, 'room_B'),
        _stream.replaceFirst(_room, 'room_AA'),
        _stream.replaceFirst('files', 'hls-manifests'),
        _stream.replaceFirst('direct', 'dash'),
        _stream.replaceFirst('direct', 'live'),
        _stream.replaceFirst('direct', 'direct/../direct'),
        _stream.replaceFirst('direct', 'x%2fdirect'),
        _stream.replaceFirst('0?', '0.m3u8?'),
        _stream.split('?').first,
        '$_stream&sig=other',
        '$_stream&rid=room_B',
        '$_stream&url=https%3A%2F%2Fexample.invalid',
      ]) {
        expect(frame(_playing(url: url)), isNull);
      }
    },
  );
}
