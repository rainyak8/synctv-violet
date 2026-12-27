import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:synctv_app/core/time/synced_clock.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_frame_stub.dart'
    if (dart.library.js_interop) 'package:synctv_app/features/home/infrastructure/spotlight_frame_web.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_poster.dart';
import 'package:synctv_app/features/home/application/home_gateway.dart';
import 'package:synctv_app/contracts/public_models.dart';
import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/data/synctv_api/synctv_api_client.dart'
    show SyncTvApiException;
import 'package:synctv_app/data/synctv_api/synctv_service.dart';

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
      if (!query.containsKey('sig')) return true;
      final expiry = int.tryParse(query['exp'] ?? '') ?? 0;
      return query['uid'] == userId && expiry > SyncedClock.nowMillis() ~/ 1000;
    }

    final sameSite = !supportsVideoStill || server.origin == Uri.base.origin;
    Future<StillAccess> checkStill(
      String roomId,
      String id,
      String targetHash,
      String frameId,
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

    SpotlightSession create({required bool member}) => SpotlightSession(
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
      checkAccess: (roomId) async {
        if (!current()) return false;
        final discovery = await SyncTvService.getRoomDiscovery(roomId);
        if (!current()) return false;
        final membership = await SyncTvService.getMyRoomsPage(
          page: 1,
          pageSize: 12,
          refresh: true,
        );
        if (!current() || discovery.roomId != roomId) return false;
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
      checkAlistStill: sameSite
          ? (roomId, id, hash, frameId) =>
                checkStill(roomId, id, hash, frameId, !member)
          : null,
      poster: (uri) => !member && authorized(uri)
          ? loadSpotlightPoster(
              server,
              uri,
              SyncTvService.authenticatedResourceHeaders,
            )
          : const Stream.empty(),
      alistStill: sameSite
          ? (uri, target) => authorized(uri)
                ? loadAlistStill(
                    server,
                    uri,
                    SyncTvService.authenticatedResourceHeaders,
                    targetHash: target,
                    publicCard: !member,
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
  Future<RoomsPage> getJoinedRooms({required int page, required int pageSize}) {
    return SyncTvService.getMyRoomsPage(page: page, pageSize: pageSize);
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
