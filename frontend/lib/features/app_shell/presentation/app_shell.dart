import 'dart:async';

import 'package:flutter/material.dart';
import 'package:synctv_app/core/update/update_check_ui.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/contracts/public_models.dart';
import 'package:synctv_app/core/async/async_operation_coordinator.dart';
import 'package:synctv_app/features/home/domain/home_room_access.dart';
import 'package:synctv_app/features/home/application/home_gateway.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';
import 'package:synctv_app/features/room/presentation/room_screen.dart';
import 'package:synctv_app/features/room/presentation/room_settings_page.dart';
import 'package:synctv_app/features/room/domain/room_realtime.dart';
import 'package:synctv_app/features/admin/presentation/admin_settings_page.dart';
import 'package:synctv_app/features/account/presentation/account_center_page.dart';
import 'package:synctv_app/core/presentation/notifications/app_notifications.dart';
import 'package:synctv_app/core/presentation/dialogs/app_dialogs.dart';
import 'package:synctv_app/features/home/presentation/room_label_filter_dialog.dart';
import 'package:synctv_app/features/home/presentation/room_delete_confirmation_dialog.dart';
import 'package:synctv_app/features/room/presentation/create_room_dialog.dart';
import 'package:synctv_app/features/room/presentation/join_room_dialog.dart';
import 'package:synctv_app/core/localization/presentation/language_selector_dialog.dart';
import 'package:synctv_app/core/theme/presentation/theme_mode_selector_dialog.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/features/room_invite/presentation/room_invite_flow.dart';
import 'package:synctv_app/features/room_invite/presentation/room_entry_error.dart';
import 'package:synctv_app/features/room_invite/domain/room_invite.dart';
import 'package:synctv_app/features/server_settings/presentation/server_settings_dialog.dart';
import 'package:synctv_app/features/providers/presentation/binding/platform_binding_dialog.dart';
import 'package:synctv_app/features/room/domain/realtime_event_log.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart'
    as client_enum;

import 'package:synctv_app/features/auth/application/device_login.dart';
import 'package:synctv_app/features/auth/presentation/auth_panel.dart';
import 'package:synctv_app/features/app_shell/presentation/app_shell_dependencies.dart';
import 'package:synctv_app/features/home/presentation/home_view.dart';
import 'package:synctv_app/theme/app_colors.dart';

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.dependencies, this.initialInvite});

  final AppShellDependencies dependencies;
  final String? initialInvite;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  static const String _startRoomId = String.fromEnvironment(
    'SYNCTV_START_ROOM_ID',
    defaultValue: '',
  );

  bool _isLoading = true;
  String? _roomLoadError;
  bool _isLoadingTaxonomy = false;
  bool _taxonomyLoaded = false;
  String? _taxonomyError;
  final _taxonomyOperations = LatestAsyncOperationCoordinator();
  List<SyncTvRoom> _rooms = [];
  List<SyncTvRoom> _featuredRooms = [];
  List<SyncTvRoom> _joinedRooms = [];
  String? _joinedSearch;
  bool _searchingMemberships = false;
  List<RoomCategoryInfo> _roomCategories = const [];
  List<RoomLabelInfo> _roomLabels = const [];
  int _roomsTotal = 0;
  int _roomPage = 1;
  static const int _roomPageSize = 24;
  SyncTvUser? _currentUser;
  StreamSubscription? _authErrorSubscription;
  Timer? _startupUpdateCheckTimer;
  final Map<String, Object> _joiningRoomOperations = <String, Object>{};
  final Map<String, Object> _deletingRoomOperations = <String, Object>{};
  final Set<String> _favoriteRoomIdsInFlight = <String>{};
  final _favoriteOverrides = <String, ({bool value, int revision})>{};
  int _favoriteRevision = 0;
  final Set<String> _selectedRoomLabelIds = <String>{};
  final TextEditingController _roomSearchController = TextEditingController();
  String _selectedRoomCategoryId = '';
  int _roomLoadGeneration = 0;
  final AsyncStateEpoch _homeStateEpoch = AsyncStateEpoch();
  bool _modalOpen = false;
  Object? _labelFilterOperation;
  bool _loginOpen = false;
  bool _handlingAuthError = false;
  bool _leavingAccount = false;
  bool _startRoomHandled = false;
  Timer? _inviteFeedTimer;

  HomeGateway get _gateway => widget.dependencies.homeGateway;

  @override
  void initState() {
    super.initState();
    _gateway.sessionChanges.addListener(_onSessionChanged);
    _authErrorSubscription = _gateway.authErrors.listen((_) {
      unawaited(_handleAuthError());
    });
    _checkLoginAndLoadData();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_gateway.hasServer) {
        _showServerSettingsDialog(requireServer: true);
      }
    });
    // Silent update check for direct-download builds; throttled to one
    // attempt per day and quiet on every failure path. Deferred so it
    // never competes with first paint or the first-run onboarding.
    _startupUpdateCheckTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) {
        unawaited(runStartupUpdateCheck(context));
      }
    });
  }

  @override
  void dispose() {
    _gateway.sessionChanges.removeListener(_onSessionChanged);
    _taxonomyOperations.invalidate();
    _authErrorSubscription?.cancel();
    _startupUpdateCheckTimer?.cancel();
    _inviteFeedTimer?.cancel();
    _roomSearchController.dispose();
    super.dispose();
  }

  SyncTvSessionIdentity get _sessionIdentity => _gateway.sessionIdentity;

  bool get _isGuestSession => _sessionIdentity is GuestSessionIdentity;
  bool get _isAccountSession => _sessionIdentity is AccountSessionIdentity;

  Future<void> _handleAuthError() async {
    if (!mounted || _handlingAuthError) return;
    _handlingAuthError = true;
    try {
      setState(_clearRoomSessionState);
      final epoch = _homeStateEpoch.capture();
      unawaited(_loadRooms());
      if (_loginOpen) return;
      final shellRoute = ModalRoute.of(context);
      Navigator.of(context)
          .popUntil((route) => route == shellRoute || route.isFirst);
      // Let dismissed modal owners release their guards before opening login.
      await Future<void>.value();
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      await _showLoginDialog();
    } finally {
      _handlingAuthError = false;
    }
  }

  // Credentials can be cleared before the async logout / auth error callback.
  // Drop the previous home immediately, leaving navigation to that callback.
  void _onSessionChanged() => setState(_clearHomeContent);

  void _clearHomeContent() {
    for (final url in {
      _currentUser?.avatarUrl,
      for (final room
          in _rooms.followedBy(_featuredRooms).followedBy(_joinedRooms)) ...[
        room.coverUrl,
        room.creatorAvatarUrl,
      ],
    }) {
      if (url != null && url.trim().isNotEmpty) {
        imageCache.evict(NetworkImage(url.trim()));
      }
    }
    _roomSearchController.clear();
    _selectedRoomCategoryId = '';
    _selectedRoomLabelIds.clear();
    _roomLoadGeneration++;
    _currentUser = null;
    _rooms = const [];
    _featuredRooms = const [];
    _joinedRooms = const [];
    _joinedSearch = null;
    _searchingMemberships = false;
    _roomsTotal = 0;
    _roomLoadError = null;
    _roomPage = 1;
  }

  void _clearRoomSessionState({bool clearTaxonomy = false}) {
    if (_labelFilterOperation != null) {
      _labelFilterOperation = null;
      _modalOpen = false;
    }
    _homeStateEpoch.advance();
    _clearHomeContent();
    _isLoadingTaxonomy = false;
    _taxonomyLoaded = false;
    _taxonomyError = null;
    _taxonomyOperations.invalidate();
    _joiningRoomOperations.clear();
    _deletingRoomOperations.clear();
    _favoriteRoomIdsInFlight.clear();
    _favoriteOverrides.clear();
    if (clearTaxonomy) {
      _roomCategories = const [];
      _roomLabels = const [];
    }
  }

  Future<void> _fetchUserInfo() async {
    if (!_isAccountSession) return;
    final epoch = _homeStateEpoch.capture();
    final generation = _gateway.sessionChanges.value;
    // A transient failure on the first fetch (server waking up, token
    // still settling) must not leave the account menu without the
    // profile for the rest of the session, so retry with backoff.
    for (var attempt = 0; attempt < 3; attempt++) {
      if (!_homeStateEpoch.isCurrent(epoch) ||
          generation != _gateway.sessionChanges.value) {
        return;
      }
      if (await _fetchUserOnce()) return;
      if (!mounted || !_isAccountSession) return;
      if (attempt < 2) {
        await Future<void>.delayed(Duration(seconds: 1 << attempt));
        if (!mounted || !_isAccountSession) return;
      }
    }
  }

  Future<bool> _fetchUserOnce() async {
    if (!_isAccountSession) return false;
    final epoch = _homeStateEpoch.capture();
    final generation = _gateway.sessionChanges.value;
    try {
      final user = await _gateway.getCurrentUser();
      if (mounted &&
          _homeStateEpoch.isCurrent(epoch) &&
          generation == _gateway.sessionChanges.value &&
          _isAccountSession) {
        setState(() {
          _currentUser = user;
        });
        return true;
      }
      return false;
    } catch (e) {
      return false;
    }
  }

  void _checkLoginAndLoadData() {
    final invite = widget.initialInvite ?? _startRoomId.trim();
    final deferFeed = _isAccountSession && invite.isNotEmpty;
    if (!deferFeed) unawaited(_loadRooms());
    if (_isAccountSession) {
      unawaited(_fetchUserInfo());
    }
    _openStartRoomIfRequested(invite, deferFeed: deferFeed);
  }

  Future<void> _loadRoomTaxonomy({bool refresh = false}) {
    if (!_gateway.hasServer) return Future.value();
    return _taxonomyOperations.run(
      'taxonomy',
      (_) => _fetchRoomTaxonomy(refresh: refresh),
    );
  }

  Future<void> _fetchRoomTaxonomy({required bool refresh}) async {
    final epoch = _homeStateEpoch.capture();
    setState(() {
      _isLoadingTaxonomy = true;
      _taxonomyError = null;
    });
    try {
      final results = await Future.wait([
        _gateway.listRoomCategories(refresh: refresh),
        _gateway.listRoomLabels(refresh: refresh),
      ]);
      final categories =
          results[0]
              .cast<RoomCategoryInfo>()
              .where((category) => category.isEnabled)
              .toList()
            ..sort((a, b) {
              final order = a.sortOrder.compareTo(b.sortOrder);
              if (order != 0) return order;
              return _roomCategoryName(a).compareTo(_roomCategoryName(b));
            });
      final labels =
          results[1]
              .cast<RoomLabelInfo>()
              .where((label) => label.isEnabled)
              .toList()
            ..sort((a, b) {
              final order = a.sortOrder.compareTo(b.sortOrder);
              if (order != 0) return order;
              return _roomLabelName(a).compareTo(_roomLabelName(b));
            });
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      final previousCategoryId = _selectedRoomCategoryId;
      final previousLabelCount = _selectedRoomLabelIds.length;
      setState(() {
        _roomCategories = categories;
        _roomLabels = labels;
        if (_selectedRoomCategoryId.isNotEmpty &&
            !categories.any(
              (category) => category.id == _selectedRoomCategoryId,
            )) {
          _selectedRoomCategoryId = '';
        }
        final availableIds = _availableRoomLabels
            .map((label) => label.id)
            .toSet();
        _selectedRoomLabelIds.removeWhere((id) => !availableIds.contains(id));
        _isLoadingTaxonomy = false;
        _taxonomyLoaded = true;
      });
      if (previousCategoryId != _selectedRoomCategoryId ||
          previousLabelCount != _selectedRoomLabelIds.length) {
        setState(() => _roomPage = 1);
        await _loadRooms();
      }
    } catch (e) {
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      setState(() {
        _isLoadingTaxonomy = false;
        _taxonomyError = e.toString();
      });
    }
  }

  void _openStartRoomIfRequested(String value, {required bool deferFeed}) {
    if (_startRoomHandled || value.isEmpty) return;
    _startRoomHandled = true;
    final generation = _roomLoadGeneration;
    void loadFeedIfNeeded() {
      if (deferFeed && mounted && generation == _roomLoadGeneration) {
        unawaited(_loadRooms());
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final epoch = _homeStateEpoch.capture();
      final route = ModalRoute.of(context);
      final session = _gateway.sessionChanges.value;
      // An invite must never reopen a room over a newer page or session.
      bool current() =>
          _homeStateEpoch.isCurrent(epoch) &&
          _gateway.sessionChanges.value == session &&
          route?.isCurrent == true;

      Future<void> lookup(String roomId) async {
        final SyncTvRoom room;
        try {
          room = await _gateway.getRoom(roomId);
        } catch (error) {
          if (!mounted || !current()) return;
          final message = roomEntryError(context.l10n, error);
          if (!canRetryRoomLookup(error)) {
            AppNotifications.showError(context, message);
            return;
          }
          // Keep the invite available until the viewer retries or dismisses
          // it. A feed refresh must never be confused with the invite action.
          loadFeedIfNeeded();
          final retry = await showAppDialog<bool>(
            context: context,
            builder: (dialog) => AppDialog(
              title: Text(dialog.l10n.joinRoom),
              body: Text(message),
              actions: [
                AppDialogs.createCancelButton(dialog),
                AppDialogs.createConfirmButton(
                  dialog,
                  () => Navigator.of(dialog).pop(true),
                  text: dialog.l10n.retry,
                ),
              ],
            ),
          );
          if (retry == true && mounted && current()) unawaited(lookup(roomId));
          return;
        }
        _inviteFeedTimer?.cancel();
        if (!mounted || !current()) return;
        if (!room.joined) loadFeedIfNeeded();
        await _handleJoinRoom(room);
      }

      try {
        final roomId = RoomInviteService.parse(value).roomId;
        // A stalled lookup should not leave the rest of the app unusable.
        if (deferFeed) {
          _inviteFeedTimer = Timer(
            const Duration(seconds: 2),
            loadFeedIfNeeded,
          );
        }
        await lookup(roomId);
      } on FormatException {
        if (mounted && current()) {
          AppNotifications.showWarning(
            context,
            context.l10n.roomIdOrInviteRequired,
          );
        }
      } finally {
        // Successful navigation refreshes the feed when the viewer leaves.
        // Restore it here for a cancelled, rejected or malformed invitation.
        _inviteFeedTimer?.cancel();
        loadFeedIfNeeded();
      }
    });
  }

  Future<void> _loadRooms() async {
    final epoch = _homeStateEpoch.capture();
    final loadGeneration = ++_roomLoadGeneration;
    final favoriteRevision = _favoriteRevision;
    final pendingFavorites = Set<String>.of(_favoriteRoomIdsInFlight);
    final requestedPage = _roomPage;
    if (!_gateway.hasServer) {
      if (mounted) {
        setState(() {
          _rooms = const [];
          _featuredRooms = const [];
          _joinedRooms = const [];
          _joinedSearch = null;
          _searchingMemberships = false;
          _roomsTotal = 0;
          _isLoading = false;
          _roomLoadError = null;
        });
      }
      return;
    }
    setState(() {
      _isLoading = true;
      _joinedSearch = null;
      _searchingMemberships = false;
    });
    try {
      if (!_taxonomyLoaded) {
        unawaited(_loadRoomTaxonomy(refresh: true));
      }
      final search = _roomSearchController.text.trim();
      final showHomeSections =
          requestedPage == 1 &&
          search.isEmpty &&
          _selectedRoomCategoryId.isEmpty &&
          _selectedRoomLabelIds.isEmpty;
      final includeOwnRooms =
          _isAccountSession &&
          requestedPage == 1 &&
          search.isNotEmpty &&
          _selectedRoomCategoryId.isEmpty &&
          _selectedRoomLabelIds.isEmpty;
      final discoveryFuture = _gateway.discoverRooms(
        page: requestedPage,
        pageSize: _roomPageSize,
        search: search.isEmpty ? null : search,
        categoryId: _selectedRoomCategoryId,
        labelIds: _selectedRoomLabelIds.toList(growable: false),
      );
      bool current() =>
          mounted &&
          _homeStateEpoch.isCurrent(epoch) &&
          loadGeneration == _roomLoadGeneration;
      final results = await Future.wait<Object>([
        discoveryFuture,
        if (showHomeSections && _isAccountSession)
          _gateway.getJoinedRooms(page: 1, pageSize: 12),
      ]);
      final discovery = results[0] as RoomDiscoveryPage;
      final joined = results.length == 2
          ? (results[1] as RoomsPage).rooms
          : const <SyncTvRoom>[];

      if (current()) {
        final lastPage = discovery.total <= 0
            ? 1
            : ((discovery.total - 1) ~/ _roomPageSize) + 1;
        if (requestedPage > lastPage) {
          setState(() {
            _roomPage = lastPage;
            _roomsTotal = discovery.total;
          });
          await _loadRooms();
          return;
        }
        setState(() {
          // Reads overlapping a mutation cannot replace its latest local result.
          _favoriteOverrides.removeWhere(
            (id, override) =>
                override.revision <= favoriteRevision &&
                !pendingFavorites.contains(id) &&
                !_favoriteRoomIdsInFlight.contains(id),
          );
          List<SyncTvRoom> reconcile(List<SyncTvRoom> rooms) => rooms
              .map((room) {
                final override = _favoriteOverrides[room.roomId];
                return override == null
                    ? room
                    : room.copyWith(isFavorite: override.value);
              })
              .toList(growable: false);
          _rooms = reconcile(discovery.rooms);
          _featuredRooms = reconcile(discovery.featuredRooms);
          _joinedRooms = reconcile(joined);
          _joinedSearch = includeOwnRooms ? search : null;
          _searchingMemberships = includeOwnRooms;
          _roomsTotal = discovery.total;
          _roomLoadError = null;
          _isLoading = false;
        });
        if (!showHomeSections &&
            _isAccountSession &&
            (includeOwnRooms || _gateway is SpotlightProvider)) {
          // Publish the text results first. A slow or failed membership
          // lookup should only delay the protected artwork.
          unawaited(
            _loadSearchMemberships(discovery.rooms, current, _joinedSearch),
          );
        }
      }
    } catch (e) {
      if (mounted &&
          _homeStateEpoch.isCurrent(epoch) &&
          loadGeneration == _roomLoadGeneration) {
        setState(() {
          _isLoading = false;
          _roomLoadError = e.toString();
        });
      }
    }
  }

  Future<void> _loadSearchMemberships(
    List<SyncTvRoom> hits,
    bool Function() current,
    String? search,
  ) async {
    final wanted = {
      for (final room in hits)
        if (stillPubliclyVisible(room.roomId, room)) room.roomId,
    };
    if (wanted.isEmpty && search == null) return;
    final timer = Stopwatch()..start();
    try {
      for (var page = 1; current(); page++) {
        final remaining = const Duration(seconds: 7) - timer.elapsed;
        if (remaining <= Duration.zero) return;
        final result = await _gateway
            .getJoinedRooms(page: page, pageSize: 24, search: search)
            .timeout(remaining);
        if (!current() || result.page != page || result.pageSize <= 0) return;
        final matches = result.rooms
            .where(
              (room) =>
                  wanted.contains(room.roomId) ||
                  (search != null &&
                      room.joined &&
                      !room.hidden &&
                      !room.isBanned &&
                      !room.creatorBlocked),
            )
            .toList(growable: false);
        if (matches.isNotEmpty) {
          wanted.removeAll(matches.map((room) => room.roomId));
          setState(() {
            _joinedRooms = [
              ..._joinedRooms,
              for (final room in matches)
                room.copyWith(
                  isFavorite:
                      _favoriteOverrides[room.roomId]?.value ?? room.isFavorite,
                ),
            ];
          });
        }
        if (search != null ||
            wanted.isEmpty ||
            result.rooms.isEmpty ||
            page * result.pageSize >= result.total) {
          return;
        }
      }
    } catch (_) {
      // Never use a discovery hit by itself to grant access to a frame.
    } finally {
      if (current() && _searchingMemberships) {
        setState(() => _searchingMemberships = false);
      }
    }
  }

  int get _roomPageCount =>
      _roomsTotal <= 0 ? 1 : ((_roomsTotal - 1) ~/ _roomPageSize) + 1;

  void _applyRoomSearch(String value) {
    setState(() => _roomPage = 1);
    _loadRooms();
  }

  List<RoomLabelInfo> get _availableRoomLabels {
    if (_selectedRoomCategoryId.isEmpty) return _roomLabels;
    return _roomLabels
        .where((label) => label.categoryId == _selectedRoomCategoryId)
        .toList(growable: false);
  }

  String _roomCategoryName(RoomCategoryInfo category) {
    final name = category.name.trim();
    return name.isEmpty ? category.key : name;
  }

  String _roomLabelName(RoomLabelInfo label) {
    final name = label.name.trim();
    return name.isEmpty ? label.key : name;
  }

  void _clearRoomTaxonomyFilters({bool load = true}) {
    setState(() {
      _selectedRoomCategoryId = '';
      _selectedRoomLabelIds.clear();
      _roomPage = 1;
    });
    if (load) _loadRooms();
  }

  Future<void> _showRoomLabelFilter() async {
    if (_modalOpen) return;
    final operation = Object();
    _labelFilterOperation = operation;
    final epoch = _homeStateEpoch.capture();
    _modalOpen = true;
    try {
      if (_isLoadingTaxonomy || _roomLabels.isEmpty || _taxonomyError != null) {
        await _loadRoomTaxonomy(refresh: true);
      }
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      if (_taxonomyError case final error?) {
        AppNotifications.showError(
          context,
          context.l10n.loadCategoriesLabelsFailed(error),
        );
        return;
      }
      final categoryId = _selectedRoomCategoryId;
      final selectedIds = await showRoomLabelFilterDialog(
        context: context,
        labels: _availableRoomLabels,
        categories: _roomCategories,
        selectedIds: _selectedRoomLabelIds,
        hasCategory: categoryId.isNotEmpty,
      );
      if (!mounted ||
          !_homeStateEpoch.isCurrent(epoch) ||
          categoryId != _selectedRoomCategoryId ||
          selectedIds == null) {
        return;
      }
      final availableIds = _availableRoomLabels
          .map((label) => label.id)
          .toSet();
      setState(() {
        _selectedRoomLabelIds
          ..clear()
          ..addAll(selectedIds.intersection(availableIds));
        _roomPage = 1;
      });
      await _loadRooms();
    } finally {
      if (identical(_labelFilterOperation, operation)) {
        _labelFilterOperation = null;
        _modalOpen = false;
      }
    }
  }

  void _goRoomPage(int page) {
    final next = page.clamp(1, _roomPageCount);
    if (next == _roomPage) return;
    setState(() => _roomPage = next);
    _loadRooms();
  }

  Future<bool> _showLoginDialog({
    String? guestRoomId,
    String? guestRoomName,
    bool startWithGuest = false,
  }) async {
    if (_modalOpen) return false;
    _modalOpen = true;
    _loginOpen = true;
    final bool? result;
    try {
      result = await showAppBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: false,
        backgroundColor: Colors.transparent,
        barrierColor: Colors.black.withValues(alpha: 0.48),
        builder: (context) => AuthPanel(
          gateway: widget.dependencies.authGateway,
          passkeyClient: widget.dependencies.passkeyClient,
          opaqueAuthenticator: widget.dependencies.opaqueAuthenticator,
          oauth2Callbacks: widget.dependencies.oauth2Callbacks,
          nativeAppleSignIn: widget.dependencies.nativeAppleSignIn,
          initialGuestRoomId: guestRoomId,
          initialGuestRoomName: guestRoomName,
          startWithGuest: startWithGuest,
        ),
      );
    } finally {
      _loginOpen = false;
      _modalOpen = false;
    }
    if (result == true) {
      if (mounted) {
        setState(() {
          _clearRoomSessionState();
          _isLoading = true;
        });
        unawaited(_loadRooms());
        if (_isAccountSession) unawaited(_fetchUserInfo());
      }
      return true;
    }
    if (mounted) setState(() => _isLoading = false);
    return false;
  }

  void _showCreateRoomDialog() {
    if (_modalOpen) return;
    final epoch = _homeStateEpoch.capture();
    _modalOpen = true;
    () async {
      try {
        await showCreateRoomDialog(
          context: context,
          width: 300,
          onCreated: (room) async {
            if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
            if (room.isActive) {
              await _navigateToRoom(room);
            } else {
              await _loadRooms();
            }
          },
        );
      } finally {
        _modalOpen = false;
      }
    }();
  }

  void _showJoinRoomDialog() {
    if (_modalOpen) return;
    _modalOpen = true;
    () async {
      try {
        await showJoinRoomDialog(context: context, onSubmitted: _joinRoomById);
      } finally {
        _modalOpen = false;
      }
    }();
  }

  Future<void> _joinRoomById(BuildContext dialogContext, String value) async {
    if (value.trim().isEmpty) {
      AppNotifications.showWarning(context, context.l10n.roomIdRequired);
      return;
    }
    final epoch = _homeStateEpoch.capture();
    final id = await parseInviteOrShowError(
      context: dialogContext,
      value: value,
    );
    // Resolving an invite may intentionally activate a different server.
    if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
    final session = _gateway.sessionChanges.value;
    bool sameSession() =>
        _homeStateEpoch.isCurrent(epoch) &&
        _gateway.sessionChanges.value == session;
    bool isCurrent() =>
        mounted &&
        sameSession() &&
        dialogContext.mounted &&
        ModalRoute.of(dialogContext)?.isCurrent == true;
    if (!isCurrent() || id == null || id.isEmpty) return;
    final SyncTvRoom room;
    try {
      room = await _gateway.getRoom(id);
    } catch (_) {
      if (isCurrent()) rethrow;
      return;
    }
    if (!isCurrent() || !dialogContext.mounted) return;
    Navigator.pop(dialogContext);
    // Let the invite dialog release its modal guard before opening login.
    await Future<void>.value();
    if (!mounted ||
        !sameSession() ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    await _handleJoinRoom(room);
  }

  void _showAdminSettingsPage() {
    final epoch = _homeStateEpoch.capture();
    Navigator.push(
      context,
      MaterialPageRoute(builder: (context) => const AdminSettingsPage()),
    ).then((_) {
      if (mounted && _homeStateEpoch.isCurrent(epoch)) _loadRooms();
    });
  }

  Future<void> _showAccountCenter() async {
    final epoch = _homeStateEpoch.capture();
    final generation = _gateway.sessionChanges.value;
    // The profile may still be loading (or the boot fetch may have been
    // retried); fetch it on demand instead of dropping the tap silently.
    if (_currentUser == null) await _fetchUserOnce();
    final user = _currentUser;
    if (!mounted ||
        user == null ||
        !_homeStateEpoch.isCurrent(epoch) ||
        generation != _gateway.sessionChanges.value) {
      return;
    }
    Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) => AccountCenterPage(
          initialUser: user,
          onOpenRoom: _openAccountRoom,
          onCreateRoom: _createAccountRoom,
          onManageRoom: _manageAccountRoom,
          onOpenProviderBinding: _openProviderBinding,
        ),
      ),
    ).then((accountClosed) {
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      if (accountClosed == true) {
        setState(() {
          _clearRoomSessionState();
        });
        unawaited(_loadRooms());
      } else {
        unawaited(_fetchUserInfo());
        unawaited(_loadRooms());
      }
    });
  }

  Future<void> _openAccountRoom(SyncTvRoom room) async {
    final epoch = _homeStateEpoch.capture();
    final latest = await _gateway.getRoom(room.roomId);
    if (mounted && _homeStateEpoch.isCurrent(epoch)) {
      await _navigateToRoom(latest);
    }
  }

  Future<void> _createAccountRoom() {
    final epoch = _homeStateEpoch.capture();
    return showCreateRoomDialog(
      context: context,
      onCreated: (room) async {
        if (room.isActive && mounted && _homeStateEpoch.isCurrent(epoch)) {
          await _navigateToRoom(room);
        }
      },
    );
  }

  Future<void> _manageAccountRoom(SyncTvRoom room) async {
    final user = _currentUser;
    if (user == null) return;
    final epoch = _homeStateEpoch.capture();
    final settings = await widget.dependencies.roomManagementGateway
        .getRoomSettings(room.roomId);
    if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
    await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) => RoomSettingsPage(
          roomId: room.roomId,
          roomName: room.roomName,
          creatorId: room.creatorId,
          currentUserId: user.id,
          isPublic: room.isPublic,
          currentSettings: settings,
          realtime: RoomRealtimeSession(
            send: (_) {},
            messages: const Stream<RoomRealtimeMessage>.empty(),
            events: const Stream<RealtimeEventLogEntry>.empty(),
            reconnects: const Stream<void>.empty(),
          ),
          p2pMediaPreferences: widget.dependencies.p2pMediaPreferences,
          canViewPlaybackHistory: user.id == room.creatorId,
          canNavigatePlayback: user.id == room.creatorId,
          canManagePlaybackHistory: user.id == room.creatorId,
          canUseWebRtc: false,
        ),
      ),
    );
  }

  Future<void> _openProviderBinding(String providerType) =>
      PlatformBindingDialog.show(context, initialProviderType: providerType);

  void _showServerSettingsDialog({bool requireServer = false}) {
    if (_modalOpen) return;
    _modalOpen = true;
    () async {
      var refreshedDuringDialog = false;
      try {
        final changed = await showServerSettingsDialog(
          context: context,
          requireServer: requireServer,
          onServerChanged: () {
            refreshedDuringDialog = true;
            _refreshAfterServerChanged();
          },
        );
        if (!mounted || changed != true || refreshedDuringDialog) return;
        _refreshAfterServerChanged();
      } finally {
        _modalOpen = false;
      }
    }();
  }

  void _refreshAfterServerChanged() {
    if (!mounted) return;
    setState(() {
      _clearRoomSessionState(clearTaxonomy: true);
      _isLoading = true;
    });
    unawaited(_loadRooms());
    if (_isAccountSession) unawaited(_fetchUserInfo());
  }

  DeviceLogin? get _switchableLogin {
    if (!_isAccountSession || _currentUser?.isBanned != false) return null;
    return switch (widget.dependencies.authGateway) {
      DeviceLogin login
          when login.deviceLoginSupported && login.canSwitchAccount =>
        login,
      _ => null,
    };
  }

  Future<void> _leaveAccount({int? switchGeneration}) async {
    if (!mounted || _leavingAccount) return;
    final switching = switchGeneration != null;
    final login = switching ? _switchableLogin : null;
    if (switching &&
        (login == null || switchGeneration != _gateway.sessionChanges.value)) {
      return;
    }
    _leavingAccount = true;
    final epoch = _homeStateEpoch.capture();
    var confirmationClosed = false;
    void closeConfirmation(bool result) {
      if (!mounted || confirmationClosed || !_homeStateEpoch.isCurrent(epoch)) {
        return;
      }
      confirmationClosed = true;
      Navigator.pop(context, result);
    }

    try {
      final confirm = await AppDialogs.showStyledDialog<bool>(
        context: context,
        title: switching ? context.l10n.switchAccount : context.l10n.logout,
        icon: switching
            ? const Icon(Icons.switch_account_rounded)
            : const Icon(Icons.logout, color: AppColors.danger),
        content: Text(
          switching
              ? context.l10n.switchAccountConfirmMessage
              : context.l10n.logoutConfirmMessage,
        ),
        actions: [
          AppActionButton(
            label: context.l10n.cancel,
            style: AppActionButtonStyle.outlined,
            onPressed: () => closeConfirmation(false),
          ),
          const SizedBox(width: 8),
          AppDialogs.createConfirmButton(
            context,
            () => closeConfirmation(true),
            text: switching
                ? context.l10n.switchAccount
                : context.l10n.logoutAction,
          ),
        ],
      );

      confirmationClosed = true;
      if (confirm != true || !mounted || !_homeStateEpoch.isCurrent(epoch)) {
        return;
      }
      if (login != null) {
        // The confirmation only applies to the account that opened the menu.
        if (switchGeneration != _gateway.sessionChanges.value ||
            !identical(login, _switchableLogin)) {
          return;
        }
        await login.switchAccount();
        if (!mounted ||
            !_homeStateEpoch.isCurrent(epoch) ||
            _sessionIdentity is! AnonymousSessionIdentity) {
          return;
        }
        _clearLoggedOutPages();
        await _showLoginDialog();
        return;
      }
      await _gateway.logout();
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      _clearLoggedOutPages();
      AppNotifications.showSuccess(context, context.l10n.loggedOut);
    } catch (error) {
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      if (_sessionIdentity is AnonymousSessionIdentity) {
        _clearLoggedOutPages();
      }
      AppNotifications.showError(
        context,
        switching
            ? context.l10n.switchAccountFailed
            : context.l10n.actionFailed(context.l10n.logout, error.toString()),
      );
    } finally {
      _leavingAccount = false;
    }
  }

  void _clearLoggedOutPages() {
    setState(_clearRoomSessionState);
    final shellRoute = ModalRoute.of(context);
    Navigator.of(context)
        .popUntil((route) => route == shellRoute || route.isFirst);
    unawaited(_loadRooms());
  }

  Future<void> _handleJoinRoom(SyncTvRoom room) async {
    final operation = Object();
    if (_joiningRoomOperations.putIfAbsent(room.roomId, () => operation) !=
        operation) {
      return;
    }
    var epoch = _homeStateEpoch.capture();
    var targetRoom = room;
    JoinRoomResult? completedJoin;

    try {
      final authenticationMode = roomAuthenticationMode(
        identity: _sessionIdentity,
        roomId: room.roomId,
        discoveryAccess: room.discoveryAccess,
      );
      if (authenticationMode != RoomAuthenticationMode.ready) {
        final authenticated = await _showLoginDialog(
          guestRoomId: room.roomId,
          guestRoomName:
              authenticationMode == RoomAuthenticationMode.guest &&
                  room.hasExplicitVisibility &&
                  room.isPublic &&
                  !room.creatorBlocked &&
                  !room.isBanned
              ? room.roomName
              : null,
          startWithGuest: authenticationMode == RoomAuthenticationMode.guest,
        );
        if (!authenticated || !mounted) return;
        epoch = _homeStateEpoch.capture();
        _joiningRoomOperations[room.roomId] = operation;
        if (_isAccountSession) {
          targetRoom = await _gateway.getRoom(room.roomId);
        }
        if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      }

      if (_isGuestSession &&
          room.discoveryAccess !=
              client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_GUEST) {
        AppNotifications.showWarning(context, context.l10n.roomUnavailable);
        return;
      }

      if (targetRoom.joined) {
        if (mounted) await _navigateToRoom(targetRoom);
        return;
      }
      if (!targetRoom.canJoin && !_isGuestSession) {
        if (mounted) {
          AppNotifications.showWarning(context, context.l10n.roomUnavailable);
        }
        return;
      }

      if (targetRoom.discoveryAccess ==
          client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_PASSWORD) {
        completedJoin = await showRoomPasswordDialog(
          context: context,
          roomName: targetRoom.roomName,
          onSubmitted: (password) =>
              _gateway.joinRoom(targetRoom.roomId, password),
        );

        if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
        if (completedJoin == null) return;
      }

      final result =
          completedJoin ?? await _gateway.joinRoom(targetRoom.roomId, '');
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      switch (result) {
        case RoomJoinReviewPending():
          AppNotifications.showSuccess(
            context,
            context.l10n.roomJoinRequestSubmitted,
          );
          await _loadRooms();
          return;
        case RoomJoined():
          break;
      }
      if (mounted) {
        await _navigateToRoom(
          targetRoom.copyWith(
            joined: true,
            canJoin: false,
            discoveryAccess:
                client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER,
          ),
        );
      }
    } catch (e) {
      if (mounted && _homeStateEpoch.isCurrent(epoch)) {
        AppNotifications.showError(context, roomEntryError(context.l10n, e));
      }
    } finally {
      if (identical(_joiningRoomOperations[room.roomId], operation)) {
        _joiningRoomOperations.remove(room.roomId);
      }
    }
  }

  Future<void> _navigateToRoom(SyncTvRoom room) async {
    final epoch = _homeStateEpoch.capture();
    final deleted = await Navigator.push<bool>(
      context,
      PageRouteBuilder(
        opaque: true,
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (context, animation, secondaryAnimation) => RoomScreen(
          room: room,
          p2pMediaPreferences: widget.dependencies.p2pMediaPreferences,
        ),
      ),
    );
    if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
    if (deleted == true) {
      setState(() {
        _rooms = _rooms.where((item) => item.roomId != room.roomId).toList();
        if (_roomsTotal > 0) _roomsTotal -= 1;
      });
    }
    await _loadRooms();
  }

  Future<void> _handleDeleteRoom(SyncTvRoom room) async {
    if (!mounted) return;
    final operation = Object();
    if (_deletingRoomOperations.putIfAbsent(room.roomId, () => operation) !=
        operation) {
      return;
    }
    final epoch = _homeStateEpoch.capture();
    try {
      final confirm = await showRoomDeleteConfirmationDialog(
        context: context,
        roomName: room.roomName,
      );
      if (confirm != true || !mounted || !_homeStateEpoch.isCurrent(epoch)) {
        return;
      }
      await _gateway.deleteRoom(room.roomId);
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      AppNotifications.showSuccess(context, context.l10n.roomDeleted);
      await _loadRooms();
    } catch (e) {
      if (mounted && _homeStateEpoch.isCurrent(epoch)) {
        AppNotifications.showError(
          context,
          context.l10n.deleteFailed(e.toString()),
        );
      }
    } finally {
      if (identical(_deletingRoomOperations[room.roomId], operation)) {
        _deletingRoomOperations.remove(room.roomId);
      }
    }
  }

  Future<void> _toggleRoomFavorite(SyncTvRoom room) async {
    if (!_isAccountSession) {
      await _showLoginDialog();
      return;
    }
    if (!room.joined) return;
    if (!_favoriteRoomIdsInFlight.add(room.roomId)) return;
    final epoch = _homeStateEpoch.capture();
    final wasFavorite = room.isFavorite;
    void updateFavorite(bool isFavorite) {
      _favoriteOverrides[room.roomId] = (
        value: isFavorite,
        revision: ++_favoriteRevision,
      );
      SyncTvRoom updateItem(SyncTvRoom item) => item.roomId == room.roomId
          ? item.copyWith(isFavorite: isFavorite)
          : item;
      _rooms = _rooms.map(updateItem).toList(growable: false);
      _featuredRooms = _featuredRooms.map(updateItem).toList(growable: false);
      _joinedRooms = _joinedRooms.map(updateItem).toList(growable: false);
    }

    setState(() {
      updateFavorite(!wasFavorite);
    });
    try {
      final SyncTvRoom updatedRoom;
      if (wasFavorite) {
        updatedRoom = await _gateway.unfavoriteRoom(room.roomId);
      } else {
        updatedRoom = await _gateway.favoriteRoom(room.roomId);
      }
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      setState(() {
        updateFavorite(updatedRoom.isFavorite);
      });
    } catch (e) {
      if (!mounted || !_homeStateEpoch.isCurrent(epoch)) return;
      setState(() {
        updateFavorite(wasFavorite);
      });
      AppNotifications.showError(
        context,
        context.l10n.updateFavoriteFailed(e.toString()),
      );
    } finally {
      if (mounted && _homeStateEpoch.isCurrent(epoch)) {
        setState(() {
          _favoriteRoomIdsInFlight.remove(room.roomId);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isAdmin = _currentUser?.role.hasSystemAdminPrivileges ?? false;
    final generation = _gateway.sessionChanges.value;
    return HomeView(
      key: ValueKey(generation),
      state: HomeViewState(
        identity: _sessionIdentity,
        spotlightSession: switch (_gateway) {
          SpotlightProvider provider when _currentUser?.isBanned == false =>
            provider.spotlightSession(_currentUser!.id),
          _ => null,
        },
        hasServer: _gateway.hasServer,
        isLoading: _isLoading,
        loadError: _roomLoadError,
        isLoadingTaxonomy: _isLoadingTaxonomy,
        rooms: _rooms,
        featuredRooms: _featuredRooms,
        joinedRooms: _joinedRooms,
        joinedSearch: _joinedSearch,
        searchingMemberships: _searchingMemberships,
        categories: _roomCategories,
        totalRooms: _roomsTotal,
        page: _roomPage,
        pageCount: _roomPageCount,
        selectedCategoryId: _selectedRoomCategoryId,
        selectedLabelCount: _selectedRoomLabelIds.length,
        favoriteRoomIdsInFlight: _favoriteRoomIdsInFlight,
        currentUser: _currentUser,
        isAdmin: isAdmin,
      ),
      callbacks: HomeViewCallbacks(
        openServerSettings: _showServerSettingsDialog,
        openLanguageSelector: () => showLanguageSelectorDialog(context),
        openThemeModeSelector: () => showThemeModeSelectorDialog(context),
        openAbout: () => showAboutAppDialog(context),
        openLogin: _showLoginDialog,
        openJoinRoom: _showJoinRoomDialog,
        openCreateRoom: _showCreateRoomDialog,
        openAccountCenter: _showAccountCenter,
        openAdminSettings: _showAdminSettingsPage,
        switchAccount: _switchableLogin == null
            ? null
            : () => _leaveAccount(switchGeneration: generation),
        logout: _leaveAccount,
        refresh: () async {
          await Future.wait([_loadRoomTaxonomy(refresh: true), _loadRooms()]);
        },
        search: _applyRoomSearch,
        selectCategory: (categoryId) {
          setState(() {
            _selectedRoomCategoryId = categoryId;
            _selectedRoomLabelIds.removeWhere(
              (id) => !_availableRoomLabels.any((label) => label.id == id),
            );
            _roomPage = 1;
          });
          _loadRooms();
        },
        openLabelFilter: _showRoomLabelFilter,
        clearFilters: _clearRoomTaxonomyFilters,
        openRoom: _handleJoinRoom,
        toggleFavorite: _toggleRoomFavorite,
        deleteRoom: _handleDeleteRoom,
        goToPage: _goRoomPage,
      ),
      searchController: _roomSearchController,
    );
  }
}
