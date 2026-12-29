import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:synctv_app/core/time/synced_clock.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/data/spotlight_memberships.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_frame_stub.dart'
    if (dart.library.js_interop) 'package:synctv_app/features/home/infrastructure/spotlight_frame_web.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_poster.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_transport_stub.dart'
    if (dart.library.js_interop) 'package:synctv_app/features/home/infrastructure/spotlight_transport_web.dart';
import 'package:synctv_app/features/home/application/home_gateway.dart';
import 'package:synctv_app/contracts/public_models.dart';
import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/data/synctv_api/synctv_api_client.dart'
    show SyncTvApiException;
import 'package:synctv_app/data/synctv_api/synctv_service.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart' as client;

const _recentRooms =
    client.MyRoomListSortBy.MY_ROOM_LIST_SORT_BY_LAST_VISITED_AT;
const _newestFirst = client.SortDirection.SORT_DIRECTION_DESC;

class SyncTvHomeGateway implements HomeGateway, SpotlightProvider {
  const SyncTvHomeGateway();

  @override
  ValueListenable<int> get sessionChanges => SyncTvService.sessionChanges;

  @override
  SpotlightSession? spotlightSession(String userId) {
    final generation = sessionChanges.value;
    final endpoint = SyncTvService.activeServer?.endpoint;
    final server = Uri.tryParse(endpoint ?? '');
    if (sessionIdentity is! AccountSessionIdentity ||
        userId.isEmpty ||
        server == null ||
        server.scheme != 'https' ||
        server.host.isEmpty ||
        SyncTvService.allowInsecureTls ||
        SyncTvService.authenticatedResourceHeaders.isEmpty) {
      return null;
    }
    bool current() =>
        generation == sessionChanges.value &&
        sessionIdentity is AccountSessionIdentity &&
        endpoint == SyncTvService.activeServer?.endpoint &&
        endpoint == SyncTvService.baseUrl &&
        !SyncTvService.allowInsecureTls;

    bool authorized(Uri uri) {
      if (!current() || uri.origin != server.origin) return false;
      final query = uri.queryParameters;
      if (!query.containsKey('sig')) return false;
      final expiry = int.tryParse(query['exp'] ?? '') ?? 0;
      return query['uid'] == userId && expiry > SyncedClock.nowMillis() ~/ 1000;
    }

    final sameSite = !supportsVideoStill || server.origin == Uri.base.origin;
    final multiplexed = sameSite && multiplexedNavigation;
    Future<StillAccess> checkStill(
      String roomId,
      String id,
      String targetHash,
      String? frameId,
      bool publicCard,
    ) async {
      if (!current()) return StillAccess.denied;
      final event = await SyncTvService.watchPlaybackSnapshot(roomId)
          .where((notice) => notice is! RoomResourceObserved)
          .timeout(const Duration(seconds: 5))
          .first;
      if (event is RoomResourceWatchFailed<SyncTvPlaybackStatus> &&
          isTemporaryPreviewStatus(event.code)) {
        throw const PreviewUnavailable();
      }
      if (!current() || event is! RoomResourceChanged<SyncTvPlaybackStatus>) {
        return StillAccess.denied;
      }
      final uri = roomFrameUri(
        server,
        roomId,
        id,
        event.snapshot?.entry,
        targetHash: targetHash,
      );
      if (uri == null || !authorized(uri)) return StillAccess.denied;
      return checkAlistStillAccess(
        server,
        uri,
        SyncTvService.authenticatedResourceHeaders,
        targetHash: targetHash,
        frameId: frameId,
        publicCard: publicCard,
      );
    }

    final memberships = SpotlightMemberships(
      (page) => SyncTvService.getMyRoomsPage(
        page: page,
        pageSize: 12,
        sortBy: _recentRooms,
        sortDirection: _newestFirst,
        refresh: true,
      ),
    );

    SpotlightSession create({required bool member}) => SpotlightSession(
      multiplexed: multiplexed,
      generation: generation,
      userId: userId,
      memberOnly: member,
      memberSession: member || !sameSite ? null : create(member: true),
      server: server,
      isCurrent: current,
      transientFailure: (error) =>
          error is SyncTvApiException &&
          isTemporaryPreviewStatus(error.statusCode),
      checkPublicVisibility: member
          ? null
          : (roomId) async {
              if (!current()) return false;
              final room = await SyncTvService.getRoomDiscovery(roomId);
              return current() && stillPubliclyVisible(roomId, room);
            },
      checkMemberVisibility: !member
          ? null
          : (roomId) async {
              if (!current()) return false;
              final room = await SyncTvService.getRoomDiscovery(roomId);
              return current() && stillVisibleToMember(roomId, room);
            },
      checkAccess: (roomId) async {
        if (!current()) return false;
        final discovery = await SyncTvService.getRoomDiscovery(roomId);
        if (!current() || discovery.roomId != roomId || !discovery.joined) {
          return false;
        }
        // A card in the ordinary grid can refer to a room beyond the first
        // "My rooms" rail. Require the member record even then.
        final timer = Stopwatch()..start();
        late RoomsPage membership;
        for (var page = 1; ; page++) {
          membership = await memberships.page(page);
          if (!current() ||
              membership.page != page ||
              membership.pageSize <= 0) {
            return false;
          }
          if (membership.rooms.any((room) => room.roomId == roomId)) break;
          if (membership.rooms.isEmpty ||
              page * membership.pageSize >= membership.total ||
              timer.elapsed >= const Duration(seconds: 7)) {
            return false;
          }
        }
        if (member) {
          return canPreviewMemberRoom(
            roomId: roomId,
            userId: userId,
            discovery: [discovery],
            memberships: membership.rooms,
          );
        }
        return canPreviewRoom(
          roomId: roomId,
          userId: userId,
          discovery: [discovery],
          memberships: membership.rooms,
        );
      },
      watchState: SyncTvService.watchPlaybackState,
      getMedia: SyncTvService.getMedia,
      getPlaylist: (room, id) async =>
          (await SyncTvService.getPlaylist(room, id)).playlist,
      watchPlayback: SyncTvService.watchPlaybackSnapshot,
      stoppedStill: sameSite
          ? (roomId, cursor) => current()
                ? loadStoppedStill(
                    server,
                    roomId,
                    cursor,
                    SyncTvService.authenticatedResourceHeaders,
                    publicCard: !member,
                  )
                : const Stream.empty()
          : null,
      checkStoppedStill: sameSite
          ? (roomId, cursor, frameId) => current()
                ? checkStoppedStillAccess(
                    server,
                    roomId,
                    cursor,
                    SyncTvService.authenticatedResourceHeaders,
                    frameId: frameId,
                    publicCard: !member,
                  )
                : Future.value(StillAccess.denied)
          : null,
      checkAlistStill: sameSite
          ? (roomId, id, hash, frameId) =>
                checkStill(roomId, id, hash, frameId, !member)
          : null,
      alistStill: sameSite
          ? (uri, target) => authorized(uri)
                ? loadAlistStill(
                    server,
                    uri,
                    SyncTvService.authenticatedResourceHeaders,
                    targetHash: target,
                    publicCard: !member,
                    reportEmpty: true,
                  )
                : const Stream.empty()
          : null,
      still: !member && sameSite && supportsVideoStill
          ? (uri, seconds) => authorized(uri)
                ? extractVideoStill(uri, seconds)
                : const Stream.empty()
          : null,
    );
    return create(member: false);
  }

  @override
  Stream<void> get authErrors => SyncTvService.onAuthError;

  @override
  bool get hasServer => SyncTvService.activeServer != null;

  @override
  SyncTvSessionIdentity get sessionIdentity => SyncTvService.sessionIdentity;

  @override
  String? get guestRoomId => SyncTvService.guestRoomId;

  @override
  Future<SyncTvUser> getCurrentUser() => SyncTvService.getMe();

  @override
  Future<List<RoomCategoryInfo>> listRoomCategories({bool refresh = false}) {
    return SyncTvService.listRoomCategories(refresh: refresh);
  }

  @override
  Future<List<RoomLabelInfo>> listRoomLabels({bool refresh = false}) {
    return SyncTvService.listRoomLabels(refresh: refresh);
  }

  @override
  Future<RoomDiscoveryPage> discoverRooms({
    required int page,
    required int pageSize,
    String? search,
    String categoryId = '',
    List<String> labelIds = const [],
  }) {
    return SyncTvService.discoverRooms(
      page: page,
      pageSize: pageSize,
      search: search,
      categoryId: categoryId,
      labelIds: labelIds,
    );
  }

  @override
  Future<RoomsPage> getJoinedRooms({
    required int page,
    required int pageSize,
    String? search,
  }) {
    return SyncTvService.getMyRoomsPage(
      page: page,
      pageSize: pageSize,
      search: search,
      refresh: search != null,
      sortBy: _recentRooms,
      sortDirection: _newestFirst,
    );
  }

  @override
  Future<SyncTvRoom> getRoom(String roomId) {
    final room = SyncTvService.getRoomDiscovery(roomId);
    if (sessionIdentity is AccountSessionIdentity) {
      // Resolve public transport capabilities alongside invite discovery.
      // The room shares the cached or pending lookup and handles failures.
      // Tickets and playback still require a successful join.
      SyncTvService.getServerInfo().ignore();
    }
    return room;
  }

  @override
  Future<JoinRoomResult> joinRoom(String roomId, String password) {
    return SyncTvService.joinRoom(roomId, password);
  }

  @override
  Future<void> deleteRoom(String roomId) => SyncTvService.deleteRoom(roomId);

  @override
  Future<SyncTvRoom> favoriteRoom(String roomId) {
    return SyncTvService.favoriteRoom(roomId);
  }

  @override
  Future<SyncTvRoom> unfavoriteRoom(String roomId) {
    return SyncTvService.unfavoriteRoom(roomId);
  }

  @override
  Future<void> logout() => SyncTvService.logout();
}
