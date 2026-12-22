import 'package:synctv_app/contracts/source_config_codec.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart' as client;
import 'package:synctv_app/src/generated/proto/source_config.pbenum.dart';

final _roomId = RegExp(r'^room_[A-Za-z0-9]{1,59}$');
final _mediaId = RegExp(r'^med_[A-Za-z0-9]{1,60}$');
const _available = client.ResourceAvailability.RESOURCE_AVAILABILITY_AVAILABLE;

bool isStaticMediaId(String mediaId) => _mediaId.hasMatch(mediaId);

// Discovery and membership are separate snapshots. Require positive evidence
// from both, even for a room owner, before opening any playback watch.
bool canPreviewRoom({
  required String roomId,
  required String userId,
  required Iterable<SyncTvRoom> discovery,
  required Iterable<SyncTvRoom> memberships,
}) {
  if (userId.trim().isEmpty || !_roomId.hasMatch(roomId)) return false;
  final matches = discovery.where((r) => r.roomId == roomId);
  final member = memberships.where((r) => r.roomId == roomId).singleOrNull;
  if (matches.isEmpty || member == null || member.creatorId.trim().isEmpty) {
    return false;
  }
  bool safe(SyncTvRoom room) =>
      room.creatorId == member.creatorId &&
      room.joined &&
      room.isActive &&
      room.hasExplicitVisibility &&
      room.isPublic &&
      !room.hidden &&
      !room.isBanned &&
      !room.creatorBlocked &&
      !room.needVerify &&
      !room.needPassword &&
      room.availability == _available;
  const enter = client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER;
  return safe(member) &&
      (member.discoveryAccess ==
              client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_UNSPECIFIED ||
          member.discoveryAccess == enter) &&
      (member.creatorId == userId ||
          member.myPermissions & RoomEffectivePermissions.browseLibrary != 0) &&
      matches.every((r) => safe(r) && r.discoveryAccess == enter);
}

bool _restrictedMetadata(Map<String, dynamic> metadata) {
  for (final key in const ['provider', 'playbackMetadata']) {
    final source = metadata[key];
    if (source is! Map || !source.containsKey('synology')) continue;
    final item = source['synology'];
    if (item is! Map ||
        (item.containsKey('parentalControlled') &&
            item['parentalControlled'] != false)) {
      return true;
    }
  }
  return false;
}

/// Check the library item before allowing any fallback to its playback entry.
bool isPreviewableMedia(String roomId, String mediaId, RoomMediaEntry entry) =>
    _roomId.hasMatch(roomId) &&
    isStaticMediaId(mediaId) &&
    entry.roomId == roomId &&
    entry.id == mediaId &&
    !entry.isPlaylist &&
    !entry.isProviderDynamicEntry &&
    (entry.subPath ?? '').isEmpty &&
    !entry.live &&
    entry.headers.isEmpty &&
    !_restrictedMetadata(entry.metadata) &&
    // A Playback snapshot has no availability field. Library objects do.
    (entry is RoomPlaybackEntry || entry.availability == _available);

// Only canonical API URLs supplied by this server. Check raw paths before Dart
// normalizes traversal, encoded separators or backslashes. Never resolve a
// provider's arbitrary path, external hostname or redirect target here.
({Uri uri, String route})? _resource(Uri server, String value) {
  if (server.scheme != 'https' ||
      server.host.isEmpty ||
      server.userInfo.isNotEmpty ||
      server.hasQuery ||
      server.hasFragment) {
    return null;
  }
  final base = server.toString().replaceFirst(RegExp(r'/$'), '');
  final absolute = value.startsWith('/api/') ? '$base$value' : value;
  if (!absolute.startsWith('$base/api/')) return null;
  final route = absolute.substring(base.length).split('?').first;
  if (!RegExp(r'^/api/[A-Za-z0-9_~./-]+$').hasMatch(route) ||
      route.contains('//') ||
      route.contains('/.') ||
      route.contains('..') ||
      absolute.contains('%')) {
    return null;
  }
  final uri = Uri.tryParse(absolute);
  if (uri == null ||
      uri.hasFragment ||
      uri.userInfo.isNotEmpty ||
      uri.origin != server.origin ||
      !RegExp(r'^[A-Za-z0-9_=&.-]+$').hasMatch(uri.query) ||
      uri.queryParametersAll.values.any(
        (v) => v.length != 1 || v.single.isEmpty,
      )) {
    return null;
  }
  return (uri: uri, route: route);
}

// Playback requests carry a server signature and expiry. Verification belongs
// to the server. Preserve the exact query and reject extra URL/path parameters.
bool _signed(Uri uri, String roomId) {
  final q = uri.queryParameters;
  return q.keys.every(const {'sig', 'uid', 'exp', 'rid'}.contains) &&
      q.containsKey('sig') &&
      q.containsKey('uid') &&
      (q['rid'] == null || q['rid'] == roomId) &&
      RegExp(r'^[1-9][0-9]*$').hasMatch(q['exp'] ?? '');
}

/// A library poster must be identified as such by the matching typed provider.
/// Neither browse thumbnails nor user-entered covers establish that provenance.
Uri? libraryPosterUri(
  Uri server,
  String roomId,
  String mediaId,
  RoomMediaEntry? entry,
) {
  if (entry == null || !isPreviewableMedia(roomId, mediaId, entry)) return null;
  final provider = switch (entry.sourceProvider) {
    SourceProvider.SOURCE_PROVIDER_SYNOLOGY => 'synology',
    SourceProvider.SOURCE_PROVIDER_FNOS => 'fnos',
    _ => null,
  };
  if (provider == null) return null;
  final metadata = entry.metadata;
  if (metadata.containsKey('provider') &&
      metadata.containsKey('playbackMetadata')) {
    return null;
  }
  final source = metadata['provider'] ?? metadata['playbackMetadata'];
  if (source is! Map || source.length != 1) return null;
  final details = source[provider];
  if (details is! Map) return null;
  final media = provider == 'fnos' ? details['media'] : details;
  if (media is! Map) return null;
  final config = entry.sourceConfig;
  var poster = media['posterUrl'];
  if (provider == 'synology' && config.isNotEmpty) {
    if (config['type'] == 'file') return null;
    if (config['type'] == 'libraryItem') {
      final id = config['itemId']?.toString();
      final serverId = config['serverId'];
      if (media['itemId'] != null && id != media['itemId'].toString()) {
        return null;
      }
      // The library browser has an authenticated poster endpoint of its
      // own. Use it only when BOTH the source and metadata identify this
      // item. Never construct a URL from a file path or a display name.
      if ((poster == null || poster == '') &&
          id != null &&
          id == media['itemId']?.toString() &&
          serverId is String &&
          RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(serverId)) {
        final type = switch (config['kind']) {
          'movie' => 'movie',
          'episode' => 'tvshow_episode',
          'homeVideo' => 'home_video',
          'tvRecording' => 'tv_record',
          _ => null,
        };
        if (type == null) return null;
        poster = Uri(
          path: '/api/providers/synology/image',
          queryParameters: {
            'kind': 'poster',
            'serverId': serverId,
            'itemId': id,
            'mediaType': type,
          },
        ).toString();
      }
    }
  }
  if (poster is! String) return null;
  final resource = _resource(server, poster);
  if (resource == null) return null;
  final (:uri, :route) = resource;
  final prefix = '/api/playback-providers/$roomId/$provider/';
  if (route.startsWith(prefix)) {
    final suffix = route.substring(prefix.length);
    return _signed(uri, roomId) &&
            RegExp(
              r'^[A-Za-z0-9_~.-]+/(poster|thumbnail)(?:\.(?:jpe?g|webp|png))?$',
            ).hasMatch(suffix)
        ? uri
        : null;
  }
  final q = uri.queryParameters;
  if (!q.containsKey('serverId') ||
      (config['serverId'] != null && config['serverId'] != q['serverId'])) {
    return null;
  }
  if (provider == 'synology' &&
      route == '/api/providers/synology/image' &&
      q['kind'] == 'poster' &&
      q.keys.every(
        const {
          'kind',
          'serverId',
          'mediaType',
          'itemId',
          'posterMtime',
        }.contains,
      ) &&
      const {
        'movie',
        'tvshow',
        'tvshow_episode',
        'home_video',
        'tv_record',
      }.contains(q['mediaType']) &&
      RegExp(r'^[1-9][0-9]*$').hasMatch(q['itemId'] ?? '') &&
      (config['itemId'] == null ||
          config['itemId'].toString() == q['itemId']) &&
      (media['itemId'] == null || media['itemId'].toString() == q['itemId'])) {
    return uri;
  }
  // FNOS accepts an imagePath. Never forward a private file path or filename.
  if (provider == 'fnos' &&
      route == '/api/providers/fnos/thumbnail' &&
      q.keys.every(const {'serverId', 'imagePath', 'width'}.contains) &&
      RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(q['imagePath'] ?? '') &&
      (!q.containsKey('width') ||
          RegExp(r'^[1-9][0-9]{0,3}$').hasMatch(q['width']!))) {
    return uri;
  }
  return null;
}

/// Read only the active progressive resource selected by the playback server.
/// Never use the original media URL, other modes, manifests or user headers.
Uri? roomFrameUri(
  Uri server,
  String roomId,
  String mediaId,
  RoomMediaEntry? entry,
) {
  if (entry is! RoomPlaybackEntry ||
      !isPreviewableMedia(roomId, mediaId, entry)) {
    return null;
  }
  final selected = entry.selectedPlaybackUrlOption;
  if (entry.playbackModes.isNotEmpty &&
      (selected == null ||
          selected.url != entry.url ||
          selected.headers.isNotEmpty)) {
    return null;
  }
  final provider = switch (entry.sourceProvider) {
    SourceProvider.SOURCE_PROVIDER_DIRECT_URL => 'direct-url',
    SourceProvider.SOURCE_PROVIDER_RTMP ||
    SourceProvider.SOURCE_PROVIDER_LIVE_PROXY => '',
    _ => SourceConfigCodec.providerToString(entry.sourceProvider),
  };
  if (provider.isEmpty) return null;
  final resource = _resource(server, entry.url);
  if (resource == null || !_signed(resource.uri, roomId)) return null;
  final prefix = '/api/playback-providers/$roomId/$provider/';
  if (!resource.route.startsWith(prefix)) return null;
  final suffix = resource.route.substring(prefix.length);
  // Providers use different names for the progressive resource. Treat the
  // version as opaque, then allow only media routes, never subresource routes.
  final separator = suffix.indexOf('/');
  if (separator < 1) return null;
  final resourcePath = suffix.substring(separator + 1);
  if (RegExp(
    r'live|hls|dash|manifest|m3u8|segment|subtitle|danmaku',
    caseSensitive: false,
  ).hasMatch(resourcePath)) {
    return null;
  }
  final stream = RegExp(
    r'^(?:(?:file-|media-)?streams?|resources?)(?:/[A-Za-z0-9_~-]+/[0-9]+)?(?:\.(?:mp4|webm))?$',
  );
  if (!stream.hasMatch(resourcePath)) {
    return null;
  }
  final format = entry.type.toLowerCase();
  if (!const {'mp4', 'webm', 'video/mp4', 'video/webm'}.contains(format) &&
      !(format.isEmpty &&
          (suffix.endsWith('.mp4') || suffix.endsWith('.webm')))) {
    return null;
  }
  return resource.uri;
}
