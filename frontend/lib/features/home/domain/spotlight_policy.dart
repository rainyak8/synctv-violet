import 'package:synctv_app/contracts/proto_mapping.dart';
import 'package:synctv_app/contracts/source_config_codec.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart' as client;
import 'package:synctv_app/src/generated/proto/source_config.pbenum.dart';

final _roomId = RegExp(r'^room_[A-Za-z0-9]{1,59}$');
final _mediaId = RegExp(r'^med_[A-Za-z0-9]{1,60}$');
final _playlistId = RegExp(r'^pl_[A-Za-z0-9]{1,61}$');
final _historyId = RegExp(r'^ph_[A-Za-z0-9]{1,61}$');
final _targetHash = RegExp(r'^[0-9a-f]{64}$');
const _emptyTarget =
    'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
const _available = client.ResourceAvailability.RESOURCE_AVAILABILITY_AVAILABLE;

// Selection alone is not playback. A paused target also needs a history
// cursor and a valid progress position. The server checks the actual history.
bool hasPreviewPlayback(SyncTvPlaybackStatus status) =>
    status.isPlaying ||
    (status.historyCursorId.trim().isNotEmpty &&
        status.currentTime.isFinite &&
        status.currentTime > 0);

bool isStaticMediaId(String mediaId) => _mediaId.hasMatch(mediaId);

bool stoppedAtHistoryCursor(SyncTvPlaybackStatus status) =>
    !status.isPlaying &&
    status.entry == null &&
    status.playingMediaId.isEmpty &&
    status.playingPlaylistId.isEmpty &&
    hasNoPlaybackTarget(status) &&
    _historyId.hasMatch(status.historyCursorId);

Uri? stoppedStillUri(Uri server, String roomId, String cursor) {
  if (!_roomId.hasMatch(roomId) ||
      !_historyId.hasMatch(cursor) ||
      server.scheme != 'https' ||
      server.host.isEmpty ||
      server.userInfo.isNotEmpty ||
      server.hasQuery ||
      server.hasFragment) {
    return null;
  }
  final root = server.toString().replaceFirst(RegExp(r'/$'), '');
  return Uri.tryParse(
    '$root/api/playback-providers/$roomId/alist/still/$cursor',
  );
}

// RoomPlaybackState.target_hash() hashes the empty target too. Older servers
// can omit this field. Neither form authorizes a real provider target.
bool hasNoPlaybackTarget(SyncTvPlaybackStatus status) =>
    (status.targetHash.isEmpty || status.targetHash == _emptyTarget) &&
    (status.entry?.subPath ?? '').isEmpty;

bool isAlistTargetHash(String hash) =>
    hash != _emptyTarget && _targetHash.hasMatch(hash);

bool hasAlistPlaybackTarget(SyncTvPlaybackStatus status) {
  final entry = status.entry;
  if (entry == null ||
      status.playingMediaId.isNotEmpty ||
      !_playlistId.hasMatch(status.playingPlaylistId) ||
      !isAlistTargetHash(status.targetHash) ||
      !entry.hasPlaybackTarget ||
      entry.id != entry.subPath ||
      entry.parentId != status.playingPlaylistId) {
    return false;
  }
  try {
    final target = providerTargetFromBase64(entry.subPath);
    return target.hasAlist() && target.alist.relativePath.isNotEmpty;
  } catch (_) {
    return false;
  }
}

bool isPreviewablePlaylist(
  String roomId,
  String id,
  String userId,
  RoomPlaylistItem item,
) =>
    _roomId.hasMatch(roomId) &&
    _playlistId.hasMatch(id) &&
    item.roomId == roomId &&
    item.id == id &&
    item.isDynamicPlaylist &&
    item.availability == _available &&
    item.canBrowsePlaylistFor(userId) &&
    item.sourceProvider == SourceProvider.SOURCE_PROVIDER_ALIST;

bool _publicRoom(SyncTvRoom room) =>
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

/// A light recheck can revoke a displayed public preview. It cannot grant
/// a new one without the separately authorized membership snapshot.
bool stillPubliclyVisible(String roomId, SyncTvRoom room) =>
    _roomId.hasMatch(roomId) &&
    room.roomId == roomId &&
    room.creatorId.trim().isNotEmpty &&
    _publicRoom(room) &&
    room.discoveryAccess ==
        client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER;

/// The full permission check grants access. This lighter check can only
/// revoke a displayed member card while waiting for the next full check.
bool stillVisibleToMember(String roomId, SyncTvRoom room) =>
    _roomId.hasMatch(roomId) &&
    room.roomId == roomId &&
    room.creatorId.trim().isNotEmpty &&
    room.joined &&
    room.isActive &&
    room.hasExplicitVisibility &&
    !room.hidden &&
    !room.isBanned &&
    !room.creatorBlocked &&
    room.availability == _available &&
    room.discoveryAccess ==
        client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER;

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
  const enter = client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER;
  return _publicRoom(member) &&
      (member.discoveryAccess ==
              client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_UNSPECIFIED ||
          member.discoveryAccess == enter) &&
      (member.creatorId == userId ||
          member.myPermissions & RoomEffectivePermissions.browseLibrary != 0) &&
      matches.every(
        (r) =>
            r.creatorId == member.creatorId && stillPubliclyVisible(roomId, r),
      );
}

/// For the signed-in user's own room cards only. Discovery can omit private
/// rooms. The member session must confirm ENTER with a fresh per-room lookup
/// before subscribing, and the server checks each file and playlist again.
bool canPreviewMemberRoom({
  required String roomId,
  required String userId,
  required Iterable<SyncTvRoom> memberships,
  Iterable<SyncTvRoom> discovery = const [],
}) {
  if (userId.trim().isEmpty || !_roomId.hasMatch(roomId)) return false;
  final member = memberships.where((r) => r.roomId == roomId).singleOrNull;
  if (member == null || member.creatorId.trim().isEmpty) return false;
  const enter = client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER;
  bool safe(SyncTvRoom room) =>
      room.joined &&
      room.isActive &&
      room.hasExplicitVisibility &&
      room.isPublic == member.isPublic &&
      !room.hidden &&
      !room.isBanned &&
      !room.creatorBlocked &&
      room.creatorId == member.creatorId &&
      room.availability == _available;
  return safe(member) &&
      (member.discoveryAccess ==
              client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_UNSPECIFIED ||
          member.discoveryAccess == enter) &&
      (member.creatorId == userId ||
          member.myPermissions & RoomEffectivePermissions.browseLibrary != 0) &&
      discovery
          .where((r) => r.roomId == roomId)
          .every((room) => safe(room) && room.discoveryAccess == enter);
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

final _alistFile = RegExp(
  r'^/api/playback-providers/(room_[A-Za-z0-9]{1,59})/alist/[A-Za-z0-9_~-]+/files/(direct|violet_mkv)/0$',
);

bool isAlistStillSource(Uri server, Uri uri) {
  final resource = _resource(server, uri.toString());
  if (resource == null) return false;
  final file = _alistFile.firstMatch(resource.route);
  return file != null &&
      _signed(uri, file[1]!) &&
      uri.queryParameters.length == 3;
}

/// Read only the active resource selected by the playback server. For the
/// site's MKV wrapper, preserve its exact signed file path and query. Never
/// request a manifest, external media URL or custom headers.
Uri? roomFrameUri(
  Uri server,
  String roomId,
  String mediaId,
  RoomMediaEntry? entry, {
  String targetHash = '',
}) {
  if (entry is! RoomPlaybackEntry) return null;
  if (targetHash.isNotEmpty) {
    // Dynamic playback carries only a playlist ID in the resolved snapshot.
    // Only the server can bind it to the exact target and generation.
    if (!isAlistTargetHash(targetHash) ||
        !_playlistId.hasMatch(mediaId) ||
        entry.roomId != roomId ||
        entry.id != mediaId ||
        entry.live ||
        entry.headers.isNotEmpty ||
        (entry.subPath ?? '').isNotEmpty ||
        entry.sourceProvider != SourceProvider.SOURCE_PROVIDER_ALIST) {
      return null;
    }
  } else if (!isPreviewableMedia(roomId, mediaId, entry)) {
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
  final format = entry.type.toLowerCase();
  if (provider == 'alist') {
    final wrapper = RegExp(
      r'^/api/violet-mkv/v1/(?:hevc-)?(?:master|external)\.m3u8',
    ).firstMatch(resource.route);
    final path = resource.route.substring(wrapper?.end ?? 0);
    final file = _alistFile.firstMatch(path);
    if (file != null) {
      if (file[1] != roomId || resource.uri.queryParameters.length != 3) {
        return null;
      }
      if (wrapper != null) {
        if (format != 'hls' || file[2] != 'violet_mkv') return null;
        final base = resource.uri.path.length - resource.route.length;
        return resource.uri.replace(
          path: resource.uri.path.substring(0, base) + path,
        );
      }
      return file[2] == 'direct' &&
              const {
                'mp4',
                'mkv',
                'webm',
                'avi',
                'video',
                'video/mp4',
                'video/webm',
              }.contains(format)
          ? resource.uri
          : null;
    }
    // AList can select transcoded HLS while also supplying the original as
    // a signed proxy sibling. It must be the very same provider mapping.
    final version = RegExp(
      r'^/api/playback-providers/(room_[A-Za-z0-9]+)/alist/([A-Za-z0-9_~-]+)/transcoded-hls-manifests/transcoded/[0-9]+$',
    ).firstMatch(resource.route);
    if (version != null &&
        version[1] == roomId &&
        entry.selectedPlaybackMode == 'proxy_transcoded') {
      final original = entry.playbackModes
          .where((mode) => mode.key == 'proxy_direct')
          .singleOrNull
          ?.defaultUrl;
      if (original == null || original.headers.isNotEmpty) return null;
      final sibling = _resource(server, original.url);
      if (sibling == null ||
          sibling.route !=
              '/api/playback-providers/$roomId/alist/${version[2]}/files/direct/0' ||
          sibling.uri.queryParameters['uid'] !=
              resource.uri.queryParameters['uid'] ||
          !isAlistStillSource(server, sibling.uri)) {
        return null;
      }
      return sibling.uri;
    }
    // AList needs the server-side membership and target binding even on a
    // public room card. Never let a generic stream path bypass that check.
    return null;
  }
  if (targetHash.isNotEmpty) return null;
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
  if (!const {'mp4', 'webm', 'video/mp4', 'video/webm'}.contains(format) &&
      !(format.isEmpty &&
          (suffix.endsWith('.mp4') || suffix.endsWith('.webm')))) {
    return null;
  }
  return resource.uri;
}
