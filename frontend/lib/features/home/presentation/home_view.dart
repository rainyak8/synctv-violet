import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart'
    as client_enum;
import 'package:synctv_app/theme/app_responsive.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/core/presentation/media_title.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';
import 'package:synctv_app/features/home/presentation/widgets/room_spotlight.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_room_card.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_billboard.dart';
import 'package:synctv_app/theme/app_colors.dart';

@immutable
class HomeViewState {
  const HomeViewState({
    required this.identity,
    required this.hasServer,
    required this.isLoading,
    required this.isLoadingTaxonomy,
    required this.rooms,
    required this.featuredRooms,
    required this.joinedRooms,
    required this.categories,
    required this.totalRooms,
    required this.page,
    required this.pageCount,
    required this.selectedCategoryId,
    required this.selectedLabelCount,
    required this.favoriteRoomIdsInFlight,
    this.spotlightSession,
    this.joinedSearch,
    this.searchingMemberships = false,
    this.currentUser,
    this.isAdmin = false,
    this.loadError,
  });

  final SpotlightSession? spotlightSession;
  final String? joinedSearch;
  final bool searchingMemberships;

  final SyncTvSessionIdentity identity;
  final bool hasServer;
  final bool isLoading;
  final bool isLoadingTaxonomy;
  final List<SyncTvRoom> rooms;
  final List<SyncTvRoom> featuredRooms;
  final List<SyncTvRoom> joinedRooms;
  final List<RoomCategoryInfo> categories;
  final int totalRooms;
  final int page;
  final int pageCount;
  final String selectedCategoryId;
  final int selectedLabelCount;
  final Set<String> favoriteRoomIdsInFlight;
  final SyncTvUser? currentUser;
  final bool isAdmin;
  final String? loadError;

  bool get isAccount => identity is AccountSessionIdentity;
}

@immutable
class HomeViewCallbacks {
  const HomeViewCallbacks({
    required this.openServerSettings,
    required this.openLanguageSelector,
    required this.openThemeModeSelector,
    required this.openAbout,
    required this.openLogin,
    required this.openJoinRoom,
    required this.openCreateRoom,
    required this.openAccountCenter,
    required this.openAdminSettings,
    this.switchAccount,
    required this.logout,
    required this.refresh,
    required this.search,
    required this.selectCategory,
    required this.openLabelFilter,
    required this.clearFilters,
    required this.openRoom,
    required this.toggleFavorite,
    required this.deleteRoom,
    required this.goToPage,
  });

  final VoidCallback openServerSettings;
  final VoidCallback openLanguageSelector;
  final VoidCallback openThemeModeSelector;
  final VoidCallback openAbout;
  final VoidCallback openLogin;
  final VoidCallback openJoinRoom;
  final VoidCallback openCreateRoom;
  final VoidCallback openAccountCenter;
  final VoidCallback openAdminSettings;
  final VoidCallback? switchAccount;
  final VoidCallback logout;
  final Future<void> Function() refresh;
  final ValueChanged<String> search;
  final ValueChanged<String> selectCategory;
  final VoidCallback openLabelFilter;
  final VoidCallback clearFilters;
  final ValueChanged<SyncTvRoom> openRoom;
  final ValueChanged<SyncTvRoom> toggleFavorite;
  final ValueChanged<SyncTvRoom> deleteRoom;
  final ValueChanged<int> goToPage;
}

bool _singleRowHeader(BuildContext context) {
  final viewport = MediaQuery.sizeOf(context);
  final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
  return isShortCinemaViewport(viewport) && scale <= 1.3 ||
      viewport.width >= 660 && scale <= 1.125;
}

const _discoveryProgressHeight = 2.0;

class HomeView extends StatelessWidget {
  const HomeView({
    super.key,
    required this.state,
    required this.callbacks,
    required this.searchController,
  });

  final HomeViewState state;
  final HomeViewCallbacks callbacks;
  final TextEditingController searchController;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final search = _RoomSearch(
      key: _RoomSearchKey(searchController),
      state: state,
      callbacks: callbacks,
      searchController: searchController,
    );
    final singleRow = _singleRowHeader(context);
    // Blend the navigation into the first poster. Flutter resolves the
    // opaque colour again as soon as the vertical feed scrolls underneath.
    final overlay =
        theme.brightness == Brightness.dark &&
        !MediaQuery.highContrastOf(context) &&
        !isShortCinemaViewport(MediaQuery.sizeOf(context));
    return AppScaffold(
      extendBodyBehindAppBar: overlay,
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppPageBar(
        toolbarHeight: AppBreakpoints.isCompact(context) ? 56 : 68,
        automaticallyImplyLeading: false,
        backgroundColor: overlay
            ? WidgetStateColor.resolveWith(
                (states) => states.contains(WidgetState.scrolledUnder)
                    ? theme.scaffoldBackgroundColor
                    : Colors.transparent,
              )
            : theme.appBarTheme.backgroundColor,
        elevation: 0,
        title: _HomeHeader(
          state: state,
          callbacks: callbacks,
          search: singleRow ? search : null,
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(_discoveryProgressHeight),
          child: SizedBox(
            height: _discoveryProgressHeight,
            child: state.isLoading
                ? const AppLinearProgress(minHeight: _discoveryProgressHeight)
                : null,
          ),
        ),
      ),
      body: _DiscoveryBody(
        state: state,
        callbacks: callbacks,
        searchController: searchController,
        search: singleRow ? null : search,
      ),
    );
  }
}

class _HomeHeader extends StatelessWidget {
  const _HomeHeader({
    required this.state,
    required this.callbacks,
    required this.search,
  });

  final HomeViewState state;
  final HomeViewCallbacks callbacks;
  final Widget? search;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final textScale = MediaQuery.textScalerOf(context).scale(16) / 16;
        final availableWidth = constraints.maxWidth / textScale;
        final compact = availableWidth < 1100;
        final extraCompact = availableWidth < 560;
        final inset =
            cinemaInset(MediaQuery.sizeOf(context).width) -
            NavigationToolbar.kMiddleSpacing;
        return Padding(
          padding: EdgeInsets.symmetric(horizontal: inset),
          child: Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: AppInkSurface(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(4),
                      onTap: callbacks.openServerSettings,
                      onLongPress: callbacks.openServerSettings,
                      semanticLabel: l10n.openServerSettings,
                      child: Text(
                        l10n.appTitle.toUpperCase(),
                        semanticsLabel: l10n.appTitle,
                        style: theme.textTheme.titleLarge?.copyWith(
                          color: theme.colorScheme.primary,
                          fontSize: extraCompact ? 24 : 30,
                          letterSpacing: 0.5,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (search != null) ...[
                const SizedBox(width: 10),
                SizedBox(
                  width:
                      (constraints.maxWidth -
                              inset * 2 -
                              (extraCompact ? 244 : 344))
                          .clamp(194.0, 406.0),
                  child: search,
                ),
              ],
              if (!extraCompact || !state.isAccount && search == null) ...[
                AppIconButton(
                  tooltip: l10n.serverSettings,
                  onPressed: callbacks.openServerSettings,
                  icon: Icons.dns_rounded,
                ),
                const SizedBox(width: 4),
              ],
              if (!state.isAccount) ...[
                AppIconButton(
                  tooltip: l10n.language,
                  onPressed: callbacks.openLanguageSelector,
                  icon: Icons.language_rounded,
                ),
                const SizedBox(width: 4),
              ],
              if (state.isAccount) ...[
                if (compact && !extraCompact)
                  AppIconButton(
                    tooltip: l10n.joinRoom,
                    onPressed: callbacks.openJoinRoom,
                    icon: Icons.login_rounded,
                  )
                else if (!compact)
                  AppActionButton(
                    onPressed: callbacks.openJoinRoom,
                    label: l10n.joinRoom,
                    style: AppActionButtonStyle.text,
                    foregroundColor: theme.colorScheme.onSurface,
                  ),
                if (!extraCompact) SizedBox(width: compact ? 8 : 10),
                if (compact)
                  AppIconButton(
                    tooltip: l10n.createRoom,
                    onPressed: callbacks.openCreateRoom,
                    icon: Icons.add_rounded,
                    style: AppIconButtonStyle.filled,
                  )
                else
                  AppActionButton(
                    onPressed: callbacks.openCreateRoom,
                    icon: Icons.add_rounded,
                    label: l10n.createRoom,
                    style: AppActionButtonStyle.outlined,
                    foregroundColor: theme.colorScheme.onSurface,
                  ),
                SizedBox(width: compact ? 8 : 12),
                _AccountMenu(
                  state: state,
                  callbacks: callbacks,
                  compact: compact,
                ),
              ] else if (availableWidth < 340 || search != null && extraCompact)
                AppIconButton(
                  tooltip: l10n.login,
                  onPressed: callbacks.openLogin,
                  icon: Icons.login_rounded,
                  style: AppIconButtonStyle.filled,
                )
              else
                AppActionButton(
                  onPressed: callbacks.openLogin,
                  label: l10n.login,
                ),
            ],
          ),
        );
      },
    );
  }
}

class _AccountMenu extends StatefulWidget {
  const _AccountMenu({
    required this.state,
    required this.callbacks,
    required this.compact,
  });

  final HomeViewState state;
  final HomeViewCallbacks callbacks;
  final bool compact;

  @override
  State<_AccountMenu> createState() => _AccountMenuState();
}

class _AccountMenuState extends State<_AccountMenu> {
  final MenuController _controller = MenuController();

  _AccountMenu get _menu => widget;
  HomeViewState get state => _menu.state;
  HomeViewCallbacks get callbacks => _menu.callbacks;
  bool get compact => _menu.compact;

  void _select(String value) {
    _controller.close();
    switch (value) {
      case 'account':
        callbacks.openAccountCenter();
      case 'join':
        callbacks.openJoinRoom();
      case 'admin':
        callbacks.openAdminSettings();
      case 'server':
        callbacks.openServerSettings();
      case 'language':
        callbacks.openLanguageSelector();
      case 'appearance':
        callbacks.openThemeModeSelector();
      case 'about':
        callbacks.openAbout();
      case 'switchAccount':
        callbacks.switchAccount?.call();
      case 'logout':
        callbacks.logout();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final child = AppAvatar(
      name: state.currentUser?.username,
      radius: compact ? 18 : 15,
      backgroundColor: theme.colorScheme.primary,
      foregroundColor: theme.colorScheme.onPrimary,
      textStyle: const TextStyle(fontSize: 13),
    );
    // A MenuAnchor keeps the open menu attached to the widget tree, so
    // entries built from late-arriving state (for example the admin flag
    // that loads with the user profile) appear in the open menu without
    // closing and reopening it. PopupMenuButton would snapshot the items
    // once at open time.
    return MenuAnchor(
      controller: _controller,
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(theme.colorScheme.surface),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        elevation: const WidgetStatePropertyAll(4),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(vertical: 6),
        ),
        minimumSize: const WidgetStatePropertyAll(Size(180, 0)),
      ),
      menuChildren: [
        if (compact)
          _menuItem(
            'join',
            Icons.login_rounded,
            context.l10n.joinRoom,
            color: theme.colorScheme.onSurface,
          ),
        _menuItem(
          'account',
          Icons.account_circle_rounded,
          context.l10n.accountCenter,
          color: theme.colorScheme.onSurface,
        ),
        if (state.isAdmin)
          _menuItem(
            'admin',
            Icons.admin_panel_settings_rounded,
            context.l10n.adminSettings,
            color: theme.colorScheme.onSurface,
          ),
        _menuItem(
          'server',
          Icons.dns_rounded,
          context.l10n.serverSettings,
          color: theme.colorScheme.onSurface,
        ),
        _menuItem(
          'language',
          Icons.language_rounded,
          context.l10n.language,
          color: theme.colorScheme.onSurface,
        ),
        _menuItem(
          'appearance',
          Icons.brightness_6_rounded,
          context.l10n.appearance,
          color: theme.colorScheme.onSurface,
        ),
        _menuItem(
          'about',
          Icons.info_outline_rounded,
          context.l10n.aboutApp,
          color: theme.colorScheme.onSurface,
        ),
        const AppDivider(height: 9),
        if (state.isAccount && callbacks.switchAccount != null)
          _menuItem(
            'switchAccount',
            Icons.switch_account_rounded,
            context.l10n.switchAccount,
            color: theme.colorScheme.onSurface,
          ),
        _menuItem(
          'logout',
          Icons.logout_rounded,
          context.l10n.logout,
          color: AppColors.danger,
        ),
      ],
      builder: (context, controller, _) {
        void toggle() =>
            controller.isOpen ? controller.close() : controller.open();
        final trigger = compact
            ? SizedBox(width: 44, height: 44, child: Center(child: child))
            : Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                child: Row(
                  children: [
                    child,
                    const SizedBox(width: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 140),
                      child: Text(
                        state.currentUser?.username ?? 'User',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                    const SizedBox(width: 4),
                    const Icon(Icons.expand_more_rounded, size: 18),
                  ],
                ),
              );
        return Tooltip(
          message: context.l10n.accountMenu,
          child: compact
              ? InkWell(
                  onTap: toggle,
                  customBorder: const CircleBorder(),
                  child: trigger,
                )
              : AppInkSurface(
                  onTap: toggle,
                  color: Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                  child: trigger,
                ),
        );
      },
    );
  }

  MenuItemButton _menuItem(
    String value,
    IconData icon,
    String label, {
    Color? color,
  }) => MenuItemButton(
    onPressed: () => _select(value),
    style: const ButtonStyle(
      minimumSize: WidgetStatePropertyAll(Size(148, 48)),
      padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 16)),
      alignment: AlignmentDirectional.centerStart,
    ),
    child: Row(
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 8),
        Flexible(
          child: Text(label, style: TextStyle(color: color)),
        ),
      ],
    ),
  );
}

class _DiscoveryBody extends StatefulWidget {
  const _DiscoveryBody({
    required this.state,
    required this.callbacks,
    required this.searchController,
    required this.search,
  });

  final HomeViewState state;
  final HomeViewCallbacks callbacks;
  final TextEditingController searchController;
  final Widget? search;

  @override
  State<_DiscoveryBody> createState() => _DiscoveryBodyState();
}

class _DiscoveryBodyState extends State<_DiscoveryBody> {
  HomeViewState get state => widget.state;
  HomeViewCallbacks get callbacks => widget.callbacks;
  TextEditingController get searchController => widget.searchController;

  final _denied = <String>{};
  final _deferred = <String>[];
  // Keep two cold requests at a time. Once those return, fill the rest
  // of the visible row without tying up every HTTP/1 connection with SSE.
  int get _liveLimit => state.spotlightSession?.multiplexed == true ? 8 : 4;
  static const _openingLimit = 2;
  final _settled = <String>{};

  void _previewReady(String id) {
    if (!mounted || _settled.contains(id)) return;
    setState(() => _settled.add(id));
  }

  void _previewReleased(String id) {
    if (!_settled.remove(id)) return;
    // The last card can be unmounted during a rebuild. Recalculate the
    // initial budget before a hidden page is resumed.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_settled.contains(id)) setState(() {});
    });
  }

  final _leadKey = GlobalKey();
  final _memberKey = GlobalKey();
  int _firstMember = 0;
  bool _favoritesOnly = false;
  bool _pastLead = false;
  bool _pastMembers = false;
  Timer? _leavePreviews;
  int _memberMoves = 0;
  Timer? _memberIdle;

  bool get _rapidBrowsing => _memberMoves >= 3;

  void _resetBrowsing() {
    _memberIdle?.cancel();
    _memberIdle = null;
    _memberMoves = 0;
  }

  @override
  void dispose() {
    _resetBrowsing();
    _leavePreviews?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(_DiscoveryBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.state;
    if (state.currentUser?.id != old.currentUser?.id ||
        state.spotlightSession?.generation !=
            old.spotlightSession?.generation ||
        state.joinedSearch != old.joinedSearch ||
        !state.joinedRooms.any((room) => room.isFavorite)) {
      _favoritesOnly = false;
    }
    if (state.isLoading ||
        state.currentUser?.id != old.currentUser?.id ||
        state.spotlightSession?.generation !=
            old.spotlightSession?.generation ||
        state.spotlightSession?.server != old.spotlightSession?.server) {
      _denied.clear();
      _deferred.clear();
      _settled.clear();
      _resetBrowsing();
    }
    if (state.joinedRooms.length != old.joinedRooms.length) _resetBrowsing();
    if (state.joinedRooms.isEmpty) _firstMember = 0;
    if (state.spotlightSession != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _feedViewport());
    }
  }

  void _releasePreview(String id, PreviewFailure reason) {
    if (!mounted || _denied.contains(id)) return;
    if (reason == PreviewFailure.denied) {
      setState(() => _denied.add(id));
    } else if (!_deferred.contains(id)) {
      setState(() => _deferred.insert(0, id));
    }
  }

  static double _memberWidth(double width) => width < 520
      ? (width * 0.80).clamp(236, 292)
      : ((width - 36) / 4).clamp(264, 361);

  // Preserve normal entry and a quick round trip. Repeated wheel stops
  // should not open an authenticated stream for every transient pair.
  // Store only a count: build chooses and authorizes the current cards.
  bool _memberScrolled(ScrollNotification event) {
    if (event.depth != 0 || event.metrics.axis != Axis.horizontal) return false;
    if (event is ScrollEndNotification) {
      final previous = _firstMember;
      _memberViewport(event.metrics, event.depth);
      if (state.spotlightSession == null) return false;
      if (_firstMember != previous) {
        _memberMoves++;
      } else if (!_rapidBrowsing) {
        return false;
      }
    } else if (!_rapidBrowsing || event is! ScrollUpdateNotification) {
      return false;
    }
    // A list can disappear mid-gesture, without sending an end event.
    // Always leave a timer armed to avoid a permanently suspended rail.
    _memberIdle?.cancel();
    _memberIdle = Timer(const Duration(milliseconds: 700), () {
      if (_rapidBrowsing) {
        setState(_resetBrowsing);
      } else {
        _resetBrowsing();
      }
    });
    return false;
  }

  // Rotate watches only after scrolling settles. Do not open a new pair on
  // every pixel or for an offscreen item built by the list's cache extent.
  bool _memberViewport(ScrollMetrics metrics, int depth) {
    if (depth != 0 || metrics.axis != Axis.horizontal) return false;
    final stride = _memberWidth(metrics.viewportDimension) + 12;
    final first = (metrics.pixels / stride).round().clamp(
      0,
      state.joinedRooms.length,
    );
    if (first != _firstMember) setState(() => _firstMember = first);
    return false;
  }

  bool _memberResized(ScrollMetricsNotification event) {
    // A lazy rail can revise its extent repeatedly during a single fling.
    final position = Scrollable.maybeOf(event.context)?.position;
    if (position?.isScrollingNotifier.value == true) return false;
    return _memberViewport(event.metrics, event.depth);
  }

  // The header stays mounted above the grid. Measure settled positions,
  // including the search row, safe area, filters and variable text heights.
  void _feedViewport({bool scrollEnded = false}) {
    if (!mounted || state.spotlightSession == null || state.isLoading) return;
    final anchor = _memberKey.currentContext ?? _leadKey.currentContext;
    if (anchor == null) return;
    final position = Scrollable.of(anchor, axis: Axis.vertical).position;
    // The grid's extent can change during a fling. ScrollEnd is dispatched
    // before ScrollPosition switches its scrolling flag back to false.
    if (!position.hasPixels ||
        (!scrollEnded && position.isScrollingNotifier.value)) {
      return;
    }
    bool above(GlobalKey key) {
      final box = key.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize) return false;
      final top = RenderAbstractViewport.of(box)
          .getOffsetToReveal(box, 0)
          .offset;
      return position.pixels >= top + box.size.height;
    }

    final lead = above(_leadKey);
    final members = above(_memberKey);
    final unchanged = lead == _pastLead && members == _pastMembers;
    final hidden = members || (lead && _memberKey.currentContext == null);
    // Keep the current pair on a quick round trip. If the timer expires
    // during another gesture, the next scroll end checks the final position.
    if (hidden && !unchanged) {
      _leavePreviews ??= Timer(
        const Duration(milliseconds: 520),
        _feedViewport,
      );
      if (_leavePreviews!.isActive) return;
    }
    _leavePreviews?.cancel();
    _leavePreviews = null;
    if (unchanged) return;
    setState(() {
      _pastLead = lead;
      _pastMembers = members;
    });
  }

  // Prefer the original objects over merging membership and access data.
  // If the snapshots disagree, keep both sections until the next refresh.
  Map<String, SyncTvRoom> _spotlights(
    List<SyncTvRoom> featured,
    List<SyncTvRoom> joined, {
    required bool allowCatalogHero,
  }) {
    if (state.pageCount > 1 ||
        state.page != 1 ||
        state.loadError != null ||
        (state.isLoading && state.rooms.isEmpty)) {
      return const {};
    }
    final rooms = <String, SyncTvRoom>{};
    var active = 0;
    for (final room in featured.followedBy(joined).followedBy(state.rooms)) {
      if (room.roomId.isEmpty) return const {};
      final other = rooms[room.roomId];
      if (other != null) {
        if (room.joined != other.joined ||
            room.isFavorite != other.isFavorite ||
            room.creatorBlocked != other.creatorBlocked ||
            room.creatorId != other.creatorId ||
            _unavailable(room) != _unavailable(other) ||
            (!room.joined &&
                (room.canJoin != other.canJoin ||
                    room.discoveryAccess != other.discoveryAccess))) {
          return const {};
        }
        if (room.myRelation !=
            client_enum.MyRoomRelation.MY_ROOM_RELATION_CREATED) {
          continue;
        }
        if (other.onlineCount > 0) active--;
      }
      if (room.onlineCount > 0) active++;
      rooms[room.roomId] = room;
    }
    // With a larger catalog keep a single lead and leave the other items
    // available in their original rails. Never promote an arbitrary search hit.
    if (active > 2) {
      if (featured.isEmpty || !allowCatalogHero) return const {};
      final id = featured.first.roomId;
      return {id: rooms[id]!};
    }
    // Memberships are ordered by last visit. Returning to a quiet home
    // should keep that room on stage, even when everyone has left it.
    // Keep the membership object and its access scope intact.
    if (rooms.length > 2 && active == 0 && allowCatalogHero) {
      for (final room in joined) {
        if (_denied.contains(room.roomId)) continue;
        final preview = _previewSession(
          state,
          room,
          memberPreview: !featured.any((r) => r.roomId == room.roomId),
        );
        if (preview != null) return {room.roomId: room};
      }
    }
    // A quiet room remains accessible below the occupied ones.
    if (rooms.length > 2) rooms.removeWhere((_, room) => room.onlineCount == 0);
    return rooms.length <= 2 ? rooms : const {};
  }

  @override
  Widget build(BuildContext context) {
    final hasFilters =
        state.selectedCategoryId.isNotEmpty ||
        state.selectedLabelCount > 0 ||
        searchController.text.trim().isNotEmpty;
    final pagePadding = AppMetrics.pagePadding(context);
    final navigationInset = MediaQuery.paddingOf(context).top;
    final horizontalPadding = cinemaInset(MediaQuery.sizeOf(context).width);
    final featured = state.page == 1 && !hasFilters
        ? state.featuredRooms
        : const <SyncTvRoom>[];
    final ownSearch =
        state.isAccount &&
        state.page == 1 &&
        !state.isLoading &&
        state.loadError == null &&
        state.selectedCategoryId.isEmpty &&
        state.selectedLabelCount == 0 &&
        state.joinedSearch != null &&
        state.joinedSearch!.isNotEmpty &&
        state.joinedSearch == searchController.text.trim();
    final joined = ownSearch
        ? state.joinedRooms
              .where(
                (member) =>
                    member.joined &&
                    !member.hidden &&
                    !member.creatorBlocked &&
                    !_unavailable(member) &&
                    !state.rooms.any((hit) => hit.roomId == member.roomId),
              )
              .toList(growable: false)
        : !hasFilters && state.page == 1 && state.isAccount
        ? state.joinedRooms
        : const <SyncTvRoom>[];
    final spotlights = hasFilters
        ? const <String, SyncTvRoom>{}
        : _spotlights(
            featured,
            joined,
            // A large-text hero can push categories several screens
            // down a phone. Keep these rooms in their browsable rails instead.
            allowCatalogHero: MediaQuery.textScalerOf(context).scale(16) <= 32,
          );
    // A feed can re-use the very same room in several rails. Keep distinct
    // snapshots even if their IDs match: one may carry different permissions.
    final visible = Set<SyncTvRoom>.identity();
    List<SyncTvRoom> remaining(List<SyncTvRoom> source) => source
        .where(
          (room) => !spotlights.containsKey(room.roomId) && visible.add(room),
        )
        .toList(growable: false);
    final featuredRooms = remaining(featured);
    final recent = remaining(joined);
    final favorites = recent
        .where((room) => room.isFavorite)
        .toList(growable: false);
    final canFilter =
        !hasFilters && favorites.isNotEmpty && favorites.length < recent.length;
    final filtered = canFilter && _favoritesOnly;
    final joinedRooms = filtered ? favorites : recent;
    // Only eligible cards consume a watch. A recommendation the viewer
    // hasn't joined must not displace previews in their own room rail.
    final previews = Map<SyncTvRoom, SpotlightSession>.identity();
    final railWidth = MediaQuery.sizeOf(context).width - horizontalPadding * 2;
    final visibleCount = (railWidth / (_memberWidth(railWidth) + 12))
        .ceil()
        .clamp(1, 12);
    final members = _rapidBrowsing || _pastMembers
        ? const <SyncTvRoom>[]
        : joinedRooms.skip(_firstMember).take(visibleCount);
    final leads = _pastLead ? const <SyncTvRoom>[] : spotlights.values;
    final candidates = leads.followedBy(members);
    // Keep the newest deferred cards mounted when all candidates fail.
    // Remounting the oldest ones would reset their retry timers in a loop.
    final ordered = [
      for (final room in candidates)
        if (!_deferred.contains(room.roomId)) room,
      for (final id in _deferred)
        ...candidates.where((room) => room.roomId == id),
    ];
    var opening = 0;
    for (final room in ordered) {
      if (_denied.contains(room.roomId)) continue;
      final cold = !_settled.contains(room.roomId);
      if (cold && opening >= _openingLimit) continue;
      final lead = spotlights.containsKey(room.roomId);
      final source = _previewSession(
        state,
        room,
        memberPreview:
            !lead ||
            (joined.any((r) => r.roomId == room.roomId) &&
                !featured.any((r) => r.roomId == room.roomId)),
      );
      if (source == null) continue;
      previews[room] = source;
      if (cold) opening++;
      if (previews.length == _liveLimit) break;
    }
    final results = remaining(state.rooms);
    // Only a public watch can be shared with a discovery card. A membership
    // preview, including for a formerly public room, stays on its own rail.
    final publicPreviews = {
      for (final preview in previews.entries)
        if (!preview.value.memberOnly) preview.key.roomId: preview.value,
    };
    final showEmpty =
        spotlights.isEmpty &&
        state.loadError == null &&
        featured.isEmpty &&
        (joined.isEmpty || state.isLoading) &&
        results.isEmpty;
    final welcome = showEmpty && !state.isLoading && !hasFilters;
    final search = widget.search;
    final searchHeight = search == null
        ? 0.0
        : 58.0 +
              (MediaQuery.textScalerOf(context).scale(22) - 22).clamp(
                0.0,
                double.infinity,
              );
    final overImage = navigationInset > 0;
    final leadInset = navigationInset + (overImage ? searchHeight : 0);
    final lead = spotlights.isNotEmpty
        ? _SpotlightRooms(
            key: _leadKey,
            navigationInset: leadInset,
            rooms: spotlights.values.toList(growable: false),
            previews: previews,
            onUnavailable: _releasePreview,
            hasRails:
                featuredRooms.isNotEmpty ||
                joinedRooms.isNotEmpty ||
                results.isNotEmpty,
            state: state,
            callbacks: callbacks,
          )
        : welcome
        ? _WelcomeBillboard(
            state: state,
            callbacks: callbacks,
            navigationInset: leadInset,
          )
        : SizedBox(height: leadInset);
    final feed = AppRefreshIndicator(
      edgeOffset: navigationInset + searchHeight,
      onRefresh: callbacks.refresh,
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        // Keep the keyboard open as the viewport resizes or results scroll.
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
        slivers: [
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Keep search at the same height with or without a poster.
                // A second row scrolls away so it cannot cover room details.
                Stack(
                  fit: StackFit.passthrough,
                  children: [
                    Padding(
                      padding: EdgeInsets.only(
                        top: overImage ? 0 : searchHeight,
                      ),
                      child: lead,
                    ),
                    if (search != null)
                      Positioned(
                        top: navigationInset + 4,
                        left: horizontalPadding,
                        right: horizontalPadding,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 520),
                            child: search,
                          ),
                        ),
                      ),
                  ],
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    horizontalPadding,
                    14,
                    horizontalPadding,
                    0,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (state.categories.isNotEmpty ||
                          state.pageCount > 1) ...[
                        _RoomControls(state: state, callbacks: callbacks),
                        SizedBox(
                          height: AppBreakpoints.isCompact(context) ? 14 : 22,
                        ),
                      ],
                      if (state.loadError != null) ...[
                        _DiscoveryError(
                          state: state,
                          callbacks: callbacks,
                          standalone:
                              featuredRooms.isEmpty &&
                              joinedRooms.isEmpty &&
                              results.isEmpty,
                        ),
                        const SizedBox(height: 20),
                      ],
                      if (joinedRooms.isNotEmpty) ...[
                        // A shorter list or a resized viewport can clamp
                        // the offset without producing a scroll-end event.
                        NotificationListener<ScrollMetricsNotification>(
                          key: _memberKey,
                          onNotification: _memberResized,
                          child: NotificationListener<ScrollNotification>(
                            onNotification: _memberScrolled,
                            child: _HorizontalRoomRail(
                              key: ValueKey((state.joinedSearch, filtered)),
                              title: ownSearch
                                  ? context.l10n.myRooms
                                  : filtered
                                  ? context.l10n.favorites
                                  : context.l10n.continueWatchingRooms,
                              action: canFilter
                                  ? AppIconButton(
                                      tooltip: filtered
                                          ? context.l10n.recentRooms
                                          : context.l10n.favorites,
                                      icon: Icons.bookmarks_outlined,
                                      selectedIcon: Icons.bookmarks_rounded,
                                      selected: filtered,
                                      onPressed: () => setState(() {
                                        _resetBrowsing();
                                        _firstMember = 0;
                                        _favoritesOnly = !filtered;
                                      }),
                                    )
                                  : null,
                              height: _scaledRoomHeight(
                                context,
                                (_memberWidth(railWidth) * 9 / 16).clamp(
                                  184.0,
                                  211.0,
                                ),
                              ),
                              itemCount: joinedRooms.length,
                              itemWidth: _memberWidth,
                              previousTooltip: context.l10n.previousRooms,
                              nextTooltip: context.l10n.nextRooms,
                              itemBuilder: (_, index) => _RoomCard(
                                room: joinedRooms[index],
                                preview: previews[joinedRooms[index]],
                                onUnavailable: _releasePreview,
                                state: state,
                                callbacks: callbacks,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 24),
                      ],
                      if (featuredRooms.isNotEmpty) ...[
                        _FeaturedRooms(
                          rooms: featuredRooms,
                          publicPreviews: publicPreviews,
                          onUnavailable: _releasePreview,
                          state: state,
                          callbacks: callbacks,
                        ),
                        const SizedBox(height: 24),
                      ],
                      if (results.isNotEmpty && state.loadError == null)
                        _SectionHeading(title: context.l10n.popularRooms),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (results.isNotEmpty)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                horizontalPadding,
                12,
                horizontalPadding,
                pagePadding.bottom,
              ),
              sliver: SliverLayoutBuilder(
                builder: (context, constraints) {
                  final columns = ((constraints.crossAxisExtent + 16) / 288)
                      .floor()
                      .clamp(1, 5);
                  final cardWidth =
                      (constraints.crossAxisExtent - (columns - 1) * 16) /
                      columns;
                  final coverHeight = (cardWidth * 9 / 16).clamp(148.0, 220.0);
                  final height = _scaledRoomHeight(context, coverHeight + 80);
                  final gridPreviews = {...publicPreviews};
                  var remainingSlots = _liveLimit - previews.length;
                  var pending = opening;
                  if (remainingSlots > 0 &&
                      constraints.remainingPaintExtent > 0 &&
                      state.spotlightSession != null) {
                    final stride = height + 16;
                    final first = (constraints.scrollOffset + 16) ~/ stride;
                    final end =
                        ((constraints.scrollOffset +
                                    constraints.remainingPaintExtent) /
                                stride)
                            .ceil();
                    final displayed = results
                        .skip(first * columns)
                        .take(
                          ((end - first) * columns).clamp(0, results.length),
                        );
                    for (final room in displayed) {
                      final id = room.roomId;
                      if (_denied.contains(id) ||
                          gridPreviews.containsKey(id)) {
                        continue;
                      }
                      final cold = !_settled.contains(id);
                      if (cold && pending >= _openingLimit) continue;
                      final source = _previewSession(
                        state,
                        room,
                        memberPreview: false,
                      );
                      if (source == null) continue;
                      gridPreviews[id] = source;
                      if (cold) pending++;
                      if (--remainingSlots == 0) break;
                    }
                  }
                  return SliverGrid(
                    delegate: SliverChildBuilderDelegate(
                      (context, index) => _RoomCard(
                        room: results[index],
                        preview: gridPreviews[results[index].roomId],
                        deferPreview: true,
                        onUnavailable: _releasePreview,
                        state: state,
                        callbacks: callbacks,
                      ),
                      childCount: results.length,
                    ),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: columns,
                      mainAxisExtent: height,
                      crossAxisSpacing: 16,
                      mainAxisSpacing: 16,
                    ),
                  );
                },
              ),
            )
          else if (showEmpty && !welcome)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                horizontalPadding,
                12,
                horizontalPadding,
                pagePadding.bottom,
              ),
              sliver: SliverToBoxAdapter(
                child: _RoomEmptyState(
                  state: state,
                  callbacks: callbacks,
                  searchController: searchController,
                ),
              ),
            ),
        ],
      ),
    );
    return NotificationListener<ScrollEndNotification>(
      onNotification: (event) {
        if (event.depth == 0 && event.metrics.axis == Axis.vertical) {
          _feedViewport(scrollEnded: true);
        }
        return false;
      },
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: (event) {
          if (event.depth == 0 && event.metrics.axis == Axis.vertical) {
            _feedViewport();
          }
          return false;
        },
        child: RoomSpotlightGroup(
          onSettled: _previewReady,
          onReleased: _previewReleased,
          child: feed,
        ),
      ),
    );
  }
}

class _DiscoveryError extends StatelessWidget {
  const _DiscoveryError({
    required this.state,
    required this.callbacks,
    required this.standalone,
  });

  final HomeViewState state;
  final HomeViewCallbacks callbacks;
  final bool standalone;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    // Transport errors can include internal endpoint paths and server
    // responses. Show a recovery action without exposing those details.
    if (standalone) {
      return _DiscoveryNotice(
        icon: const Icon(Icons.cloud_off_outlined, size: 40),
        message: l10n.roomDiscoveryUnavailable,
        detail: l10n.roomDiscoveryHelp,
        actions: [
          AppTooltip(
            message: l10n.retry,
            excludeFromSemantics: true,
            child: AppActionButton(
              label: l10n.retry,
              icon: Icons.refresh_rounded,
              loading: state.isLoading,
              onPressed: callbacks.refresh,
            ),
          ),
          AppActionButton(
            label: l10n.server,
            icon: Icons.dns_outlined,
            style: AppActionButtonStyle.outlined,
            onPressed: callbacks.openServerSettings,
          ),
        ],
      );
    }
    // A failed refresh should not push the last good rooms offscreen.
    return Row(
      children: [
        Icon(
          Icons.cloud_off_outlined,
          color: Theme.of(context).colorScheme.error,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Semantics(
            liveRegion: true,
            child: Text(l10n.roomDiscoveryStale),
          ),
        ),
        const SizedBox(width: 12),
        AppIconButton(
          tooltip: l10n.retry,
          icon: Icons.refresh_rounded,
          loading: state.isLoading,
          onPressed: callbacks.refresh,
        ),
      ],
    );
  }
}

class _DiscoveryNotice extends StatelessWidget {
  const _DiscoveryNotice({
    required this.icon,
    required this.message,
    required this.actions,
    this.detail,
  });
  final Widget icon;
  final String message;
  final String? detail;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 520),
      child: Padding(
        padding: EdgeInsets.symmetric(
          vertical: MediaQuery.sizeOf(context).height < 400
              ? 8
              : (MediaQuery.sizeOf(context).height * 0.12).clamp(24, 132),
        ),
        child: Column(
          children: [
            IconTheme.merge(
              data: IconThemeData(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              child: icon,
            ),
            const SizedBox(height: 16),
            Semantics(
              liveRegion: true,
              child: Text(
                message,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                  fontSize: AppBreakpoints.isCompact(context) ? 18 : 21,
                  height: 1.35,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (detail != null && MediaQuery.sizeOf(context).height >= 400) ...[
              const SizedBox(height: 6),
              Text(
                detail!,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 20),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 12,
              runSpacing: 10,
              children: actions,
            ),
          ],
        ),
      ),
    ),
  );
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({required this.title});
  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      header: true,
      child: Text(
        title,
        style: theme.textTheme.titleLarge?.copyWith(
          fontSize: AppBreakpoints.isCompact(context) ? 19 : 22,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.2,
        ),
      ),
    );
  }
}

double _scaledRoomHeight(BuildContext context, double baseHeight) {
  final scaler = MediaQuery.textScalerOf(context);
  return baseHeight +
      ((scaler.scale(14) / 14 - 1) * 88).clamp(0, double.infinity);
}

double _billboardHeight(BuildContext context, {bool hasRails = false}) {
  final viewport = MediaQuery.sizeOf(context);
  if (isShortCinemaViewport(viewport)) {
    // The stage is bottom aligned. A fixed portrait minimum would put the
    // action below the fold, especially with a status bar or title bar.
    final header = Scaffold.of(context).appBarMaxHeight ?? 0;
    return (viewport.height - header).clamp(0, double.infinity);
  }
  if (viewport.width < 800) {
    return (viewport.height * (hasRails ? 0.45 : 0.66)).clamp(330.0, 620.0);
  }
  return hasRails
      ? (viewport.height * 0.48).clamp(360.0, 840.0)
      : (viewport.height * 0.83).clamp(420.0, 1020.0);
}

class _WelcomeBillboard extends StatelessWidget {
  const _WelcomeBillboard({
    required this.state,
    required this.callbacks,
    required this.navigationInset,
  });

  final HomeViewState state;
  final HomeViewCallbacks callbacks;
  final double navigationInset;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final text = Theme.of(context).textTheme;
    final viewport = MediaQuery.sizeOf(context);
    final width = viewport.width;
    final short = isShortCinemaViewport(viewport);
    final configured = state.hasServer;
    return ConstrainedBox(
      constraints: BoxConstraints(
        minHeight: _billboardHeight(context) + navigationInset,
      ),
      child: CinemaBillboard(
        backdrop: const CinemaBackdrop(),
        navigationInset: navigationInset,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              header: true,
              child: Text(
                configured ? l10n.homeWelcomeTitle : l10n.addServerToStart,
                style: text.displaySmall?.copyWith(
                  fontSize: short
                      ? shortCinemaTitleSize(viewport)
                      : (width * 0.064).clamp(36.0, 76.0),
                  height: 1.12,
                  fontWeight: FontWeight.w900,
                  letterSpacing: -1,
                  color: Colors.white,
                ),
              ),
            ),
            SizedBox(height: short ? 10 : 14),
            Text(
              configured ? l10n.homeWelcomeDetail : l10n.addServerDescription,
              style: text.bodyLarge?.copyWith(
                fontSize: short || width < 520 ? 15 : 18,
                color: Colors.white,
                height: 1.5,
              ),
            ),
            SizedBox(height: short ? 18 : 26),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                AppOverlayActionButton(
                  onPressed: !configured
                      ? callbacks.openServerSettings
                      : state.isAccount
                      ? callbacks.openCreateRoom
                      : callbacks.openLogin,
                  label: !configured
                      ? l10n.addServer
                      : state.isAccount
                      ? l10n.createRoom
                      : l10n.signInToJoin,
                  icon: !configured
                      ? Icons.add_link
                      : state.isAccount
                      ? Icons.add
                      : Icons.play_arrow_rounded,
                  minimumSize: const Size(146, 48),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 22,
                    vertical: 12,
                  ),
                  borderRadius: 5,
                  foregroundColor: Colors.black,
                  backgroundColor: Colors.white,
                  textStyle: text.titleMedium?.copyWith(
                    color: Colors.black,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (configured && state.isAccount)
                  AppOverlayActionButton(
                    icon: Icons.login_rounded,
                    label: l10n.joinRoom,
                    onPressed: callbacks.openJoinRoom,
                    minimumSize: const Size(132, 48),
                    foregroundColor: Colors.white,
                    backgroundColor: Colors.white24,
                    borderRadius: 5,
                    textStyle: text.titleMedium?.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _SpotlightRooms extends StatelessWidget {
  const _SpotlightRooms({
    super.key,
    required this.navigationInset,
    required this.rooms,
    required this.previews,
    required this.onUnavailable,
    required this.hasRails,
    required this.state,
    required this.callbacks,
  });

  final List<SyncTvRoom> rooms;
  final double navigationInset;
  final Map<SyncTvRoom, SpotlightSession> previews;
  final PreviewFailureCallback onUnavailable;
  final bool hasRails;
  final HomeViewState state;
  final HomeViewCallbacks callbacks;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final pair = rooms.length == 2;
      final sideBySide = pair && width >= 860 && scale <= 1.4;
      final viewport = MediaQuery.sizeOf(context);
      final height = isShortCinemaViewport(viewport)
          ? _billboardHeight(context)
          : sideBySide
          ? (viewport.height * 0.54).clamp(380.0, 540.0)
          : pair
          ? (width * 0.79).clamp(300.0, 410.0)
          : _billboardHeight(context, hasRails: hasRails);
      Widget poster(SyncTvRoom room) {
        final top = sideBySide || room == rooms.first ? navigationInset : 0.0;
        return ConstrainedBox(
          constraints: BoxConstraints(minHeight: height + top),
          child: _RoomCard(
            key: ValueKey(room.roomId),
            navigationInset: top,
            room: room,
            state: state,
            callbacks: callbacks,
            spotlight: true,
            preview: previews[room],
            onUnavailable: onUnavailable,
          ),
        );
      }

      if (!pair) return poster(rooms.single);
      if (sideBySide) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: poster(rooms.first)),
            const SizedBox(width: 6),
            Expanded(child: poster(rooms.last)),
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          poster(rooms.first),
          const SizedBox(height: 6),
          poster(rooms.last),
        ],
      );
    },
  );
}

class _FeaturedRooms extends StatelessWidget {
  const _FeaturedRooms({
    required this.rooms,
    required this.publicPreviews,
    required this.onUnavailable,
    required this.state,
    required this.callbacks,
  });
  final List<SyncTvRoom> rooms;
  final Map<String, SpotlightSession> publicPreviews;
  final PreviewFailureCallback onUnavailable;
  final HomeViewState state;
  final HomeViewCallbacks callbacks;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      // A short featured row can use the available width without changing
      // phone swipes or the position of any member preview.
      final width = constraints.maxWidth;
      final shortRow = width >= 720 && (rooms.length == 2 || rooms.length == 3);
      final itemWidth = width < 520
          ? (width * 0.80).clamp(230.0, 340.0)
          : shortRow
          ? ((width + 12) / rooms.length - 12).clamp(280.0, 640.0)
          : ((width - 36) / 4).clamp(280.0, 360.0);
      final baseHeight = (itemWidth * 0.62 + 7).clamp(186.0, 231.0);
      return _HorizontalRoomRail(
        title: context.l10n.featuredRooms,
        height: _scaledRoomHeight(context, baseHeight),
        itemCount: rooms.length,
        itemWidth: (_) => itemWidth,
        previousTooltip: context.l10n.previousRooms,
        nextTooltip: context.l10n.nextRooms,
        itemBuilder: (_, index) => _RoomCard(
          room: rooms[index],
          state: state,
          callbacks: callbacks,
          preview: publicPreviews[rooms[index].roomId],
          onUnavailable: onUnavailable,
        ),
      );
    },
  );
}

ScrollBehavior _horizontalBehavior(BuildContext context) =>
    ScrollConfiguration.of(context).copyWith(
      dragDevices: const {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.stylus,
        PointerDeviceKind.invertedStylus,
        PointerDeviceKind.trackpad,
      },
      scrollbars: false,
    );

class _CategoryStrip extends StatefulWidget {
  const _CategoryStrip({required this.state, required this.callbacks});
  final HomeViewState state;
  final HomeViewCallbacks callbacks;

  @override
  State<_CategoryStrip> createState() => _CategoryStripState();
}

class _CategoryStripState extends State<_CategoryStrip> {
  final _selected = GlobalKey();
  final _controller = ScrollController();

  @override
  void initState() {
    super.initState();
    if (widget.state.selectedCategoryId.isNotEmpty) _revealSelection();
  }

  @override
  void didUpdateWidget(_CategoryStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.state.selectedCategoryId != oldWidget.state.selectedCategoryId) {
      _revealSelection();
    }
  }

  void _revealSelection() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controller.hasClients) return;
      final duration = MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 200);
      if (widget.state.selectedCategoryId.isEmpty) {
        if (duration == Duration.zero) {
          _controller.jumpTo(0);
        } else {
          unawaited(
            _controller.animateTo(0, duration: duration, curve: Curves.easeOut),
          );
        }
        return;
      }
      final target = _selected.currentContext?.findRenderObject();
      if (target == null) return;
      // Only reveal the horizontal selection. Scrolling the whole page can
      // move the search field while the mobile keyboard is still open.
      unawaited(
        _controller.position.ensureVisible(
          target,
          alignment: 0.4,
          duration: duration,
          curve: Curves.easeOut,
        ),
      );
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final state = widget.state;
      // Anchor the label rather than moving the interactive chip's focus
      // state between selections. Treat duplicate server IDs as one target.
      final active = state.categories.indexWhere(
        (category) => category.id == state.selectedCategoryId,
      );
      Widget categoryChip(String id, String name, {int? index}) => AppTooltip(
        message: name,
        excludeFromSemantics: true,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: constraints.maxWidth.clamp(0, 360),
          ),
          child: AppChip(
            style: AppChipStyle.category,
            label: Text(
              name,
              key: index == active && id.isNotEmpty ? _selected : null,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            selected: state.selectedCategoryId == id,
            onSelected: (_) => widget.callbacks.selectCategory(id),
          ),
        ),
      );
      return SizedBox(
        height: (MediaQuery.textScalerOf(context).scale(14) + 28).clamp(
          44,
          double.infinity,
        ),
        child: ScrollConfiguration(
          behavior: _horizontalBehavior(context),
          child: AppListView(
            controller: _controller,
            scrollDirection: Axis.horizontal,
            children: [
              categoryChip('', context.l10n.allCategories),
              const SizedBox(width: 8),
              for (final (index, category) in state.categories.indexed) ...[
                categoryChip(
                  category.id,
                  category.name.trim().isEmpty
                      ? category.key
                      : category.name.trim(),
                  index: index,
                ),
                const SizedBox(width: 8),
              ],
            ],
          ),
        ),
      );
    },
  );
}

// Keep the same focus node and debounce timer as search moves into the
// navigation row on rotation. The controller belongs to this home screen.
class _RoomSearchKey extends GlobalObjectKey<_RoomSearchState> {
  const _RoomSearchKey(super.value);
}

class _RoomSearch extends StatefulWidget {
  const _RoomSearch({
    super.key,
    required this.state,
    required this.callbacks,
    required this.searchController,
  });
  final HomeViewState state;
  final HomeViewCallbacks callbacks;
  final TextEditingController searchController;

  @override
  State<_RoomSearch> createState() => _RoomSearchState();
}

class _RoomSearchState extends State<_RoomSearch> {
  Timer? _searchDebounce;
  String? _pendingQuery;

  HomeViewState get state => widget.state;
  HomeViewCallbacks get callbacks => widget.callbacks;
  TextEditingController get searchController => widget.searchController;

  @override
  void didUpdateWidget(covariant _RoomSearch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.searchController != searchController ||
        oldWidget.state.identity != state.identity) {
      _cancelSearch(oldWidget.searchController);
    }
  }

  @override
  void dispose() {
    _cancelSearch(searchController);
    super.dispose();
  }

  void _cancelSearch(TextEditingController controller) {
    _searchDebounce?.cancel();
    if (_pendingQuery == null) return;
    controller.removeListener(_onEditingChanged);
    _pendingQuery = null;
  }

  void _submitSearch(String value) {
    _cancelSearch(searchController);
    callbacks.search(value);
  }

  void _scheduleSearch(String value) {
    if (value.trim().isEmpty) {
      _submitSearch(value);
      return;
    }
    _cancelSearch(searchController);
    _pendingQuery = value;
    // An IME can commit the same text by clearing only its composing range.
    // TextField.onChanged then stays silent. Observe just this pending edit.
    searchController.addListener(_onEditingChanged);
    _onEditingChanged();
  }

  void _onEditingChanged() {
    final edit = searchController.value;
    if (edit.text != _pendingQuery) {
      _cancelSearch(searchController);
    } else if (!edit.composing.isCollapsed) {
      _searchDebounce?.cancel();
    } else if (_searchDebounce?.isActive != true) {
      _searchDebounce = Timer(
        const Duration(milliseconds: 350),
        () => _submitSearch(edit.text),
      );
    }
  }

  KeyEventResult _searchKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape ||
        !searchController.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    if (searchController.text.isEmpty) {
      node.unfocus();
    } else {
      searchController.clear();
      _submitSearch('');
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final hasTaxonomyFilters =
        state.selectedCategoryId.isNotEmpty || state.selectedLabelCount > 0;
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final desktop = AppBreakpoints.widthOf(context) >= 960 && scale <= 1.4;
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < (hasTaxonomyFilters ? 314 : 250);
        final labels = state.selectedLabelCount == 0
            ? context.l10n.labels
            : context.l10n.selectedLabels(state.selectedLabelCount);
        return Row(
          children: [
            Expanded(
              child: Focus(
                canRequestFocus: false,
                onKeyEvent: _searchKey,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Theme.of(context).scaffoldBackgroundColor
                        .withValues(alpha: 0.78),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: AppSearchField(
                    controller: searchController,
                    hintText: context.l10n.searchRooms,
                    onChanged: _scheduleSearch,
                    onSubmitted: _submitSearch,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            // With display cutouts or an active filter, the clear action can
            // otherwise leave less than a character between the two field icons.
            if (compact)
              MenuAnchor(
                menuChildren: [
                  MenuItemButton(
                    leadingIcon: const Icon(Icons.sell_outlined),
                    onPressed: state.isLoadingTaxonomy
                        ? null
                        : callbacks.openLabelFilter,
                    child: Text(labels),
                  ),
                  if (hasTaxonomyFilters)
                    MenuItemButton(
                      leadingIcon: const Icon(Icons.filter_alt_off_rounded),
                      onPressed: callbacks.clearFilters,
                      child: Text(context.l10n.clearRoomTaxonomyFilters),
                    ),
                  MenuItemButton(
                    leadingIcon: const Icon(Icons.refresh_rounded),
                    onPressed: state.isLoading ? null : callbacks.refresh,
                    child: Text(context.l10n.refresh),
                  ),
                ],
                builder: (context, controller, _) => AppIconButton(
                  tooltip: context.l10n.moreActions,
                  icon: Icons.more_vert_rounded,
                  selected: hasTaxonomyFilters,
                  onPressed: () => controller.isOpen
                      ? controller.close()
                      : controller.open(),
                ),
              )
            else ...[
              if (desktop && state.selectedLabelCount > 0)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 144),
                  child: AppActionButton(
                    label: labels,
                    icon: Icons.sell_outlined,
                    style: AppActionButtonStyle.tonal,
                    onPressed: state.isLoadingTaxonomy
                        ? null
                        : callbacks.openLabelFilter,
                  ),
                )
              else
                AppIconButton(
                  tooltip: labels,
                  icon: Icons.sell_outlined,
                  selected: state.selectedLabelCount > 0,
                  onPressed: state.isLoadingTaxonomy
                      ? null
                      : callbacks.openLabelFilter,
                  style: state.selectedLabelCount > 0
                      ? AppIconButtonStyle.filled
                      : AppIconButtonStyle.ghost,
                ),
              if (hasTaxonomyFilters)
                AppIconButton(
                  tooltip: context.l10n.clearRoomTaxonomyFilters,
                  icon: Icons.filter_alt_off_rounded,
                  onPressed: callbacks.clearFilters,
                ),
              AppIconButton(
                tooltip: context.l10n.refresh,
                onPressed: state.isLoading ? null : () => callbacks.refresh(),
                icon: Icons.refresh_rounded,
              ),
            ],
          ],
        );
      },
    );
  }
}

class _RoomControls extends StatelessWidget {
  const _RoomControls({required this.state, required this.callbacks});

  final HomeViewState state;
  final HomeViewCallbacks callbacks;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (state.categories.isNotEmpty)
          _CategoryStrip(state: state, callbacks: callbacks),
        if (state.pageCount > 1) ...[
          const SizedBox(height: 8),
          AppPaginationBar(
            padding: EdgeInsets.zero,
            label: context.l10n.roomsPageSummary(
              state.totalRooms,
              state.page,
              state.pageCount,
            ),
            onPrevious: state.isLoading || state.page <= 1
                ? null
                : () => callbacks.goToPage(state.page - 1),
            onNext: state.isLoading || state.page >= state.pageCount
                ? null
                : () => callbacks.goToPage(state.page + 1),
          ),
        ],
      ],
    );
  }
}

class _RoomEmptyState extends StatelessWidget {
  const _RoomEmptyState({
    required this.state,
    required this.callbacks,
    required this.searchController,
  });
  final HomeViewState state;
  final HomeViewCallbacks callbacks;
  final TextEditingController searchController;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    if ((state.isLoading || state.searchingMemberships) &&
        state.rooms.isEmpty) {
      final theme = Theme.of(context);
      // The navigation bar already indicates progress. Keep these static
      // and decorative while the first rooms are unknown.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 16,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Semantics(
                liveRegion: true,
                child: Text(l10n.loading, style: theme.textTheme.titleMedium),
              ),
              AppActionButton(
                onPressed: callbacks.openServerSettings,
                icon: Icons.dns_outlined,
                label: l10n.server,
                style: AppActionButtonStyle.text,
              ),
            ],
          ),
          const SizedBox(height: 16),
          const _DiscoverySkeleton(),
        ],
      );
    }
    return _DiscoveryNotice(
      icon: const Icon(Icons.search_off_rounded, size: 40),
      message: l10n.filteredRoomsEmptyDescription,
      actions: [
        if (searchController.text.trim().isNotEmpty)
          AppActionButton(
            onPressed: () {
              searchController.clear();
              callbacks.search('');
            },
            label: l10n.clear,
            icon: Icons.close_rounded,
          ),
        if (state.selectedCategoryId.isNotEmpty || state.selectedLabelCount > 0)
          AppActionButton(
            onPressed: callbacks.clearFilters,
            label: l10n.clearRoomTaxonomyFilters,
            icon: Icons.filter_alt_off_rounded,
            wrapLabel: true,
            style: AppActionButtonStyle.outlined,
          ),
      ],
    );
  }
}

class _DiscoverySkeleton extends StatelessWidget {
  const _DiscoverySkeleton();

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      final columns = (width / 260).floor().clamp(1, 5);
      final color = Theme.of(context).colorScheme.onSurface;
      Widget block(double height, {double opacity = .06}) => Container(
        height: height,
        decoration: BoxDecoration(
          color: color.withValues(alpha: opacity),
          borderRadius: BorderRadius.circular(6),
        ),
      );
      return ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            block(
              (_billboardHeight(context, hasRails: true) - 94).clamp(120, 420),
            ),
            const SizedBox(height: 28),
            SizedBox(width: 112, child: block(18, opacity: .1)),
            const SizedBox(height: 16),
            Row(
              children: [
                for (var i = 0; i < columns; i++) ...[
                  if (i != 0) const SizedBox(width: 12),
                  Expanded(
                    child: block((width / columns * .56).clamp(120, 224)),
                  ),
                ],
              ],
            ),
          ],
        ),
      );
    },
  );
}

bool _unavailable(SyncTvRoom room) =>
    room.isBanned ||
    room.availability ==
        client_enum
            .ResourceAvailability
            .RESOURCE_AVAILABILITY_CREATOR_INACTIVE ||
    room.discoveryAccess ==
        client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_UNAVAILABLE;

class _RoomCard extends StatelessWidget {
  const _RoomCard({
    super.key,
    this.navigationInset = 0,
    this.spotlight = false,
    this.preview,
    this.deferPreview = false,
    this.onUnavailable,
    required this.room,
    required this.state,
    required this.callbacks,
  });
  final SyncTvRoom room;
  final double navigationInset;
  final bool spotlight;
  final SpotlightSession? preview;
  final bool deferPreview;
  final PreviewFailureCallback? onUnavailable;
  final HomeViewState state;
  final HomeViewCallbacks callbacks;

  @override
  Widget build(BuildContext context) {
    final isOwner =
        room.myRelation ==
            client_enum.MyRoomRelation.MY_ROOM_RELATION_CREATED ||
        state.currentUser?.id == room.creatorId;
    final canOpen =
        !_unavailable(room) &&
        (room.joined ||
            room.canJoin ||
            room.discoveryAccess ==
                client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_SIGN_IN);
    Widget card(SpotlightArtwork? image, MediaTitle? media) => CinemaRoomCard(
      spotlight: spotlight,
      navigationInset: navigationInset,
      artwork: image,
      media: media,
      details: spotlight
          ? {
              if (room.category != null) room.category!.name.trim(),
              for (final label in room.labels) label.name.trim(),
            }.where((text) => text.isNotEmpty).take(3).join('  ·  ')
          : '',
      roomName: room.roomName,
      description: room.description,
      onlineMemberCount: room.onlineMemberCount,
      onlineGuestCount: room.onlineGuestCount,
      creatorName: room.creator,
      creatorAvatarUrl: room.creatorAvatarUrl,
      creatorBlocked: room.creatorBlocked,
      availability: room.availability,
      isBanned: room.isBanned,
      isOwner: isOwner,
      joined: room.joined,
      canJoin: room.canJoin,
      discoveryAccess: room.discoveryAccess,
      onTap: canOpen ? () => callbacks.openRoom(room) : null,
      onFavoritePressed: room.joined
          ? () => callbacks.toggleFavorite(room)
          : null,
      isFavorite: room.isFavorite,
      favoriteLoading: state.favoriteRoomIdsInFlight.contains(room.roomId),
      onLongPress: isOwner ? () => callbacks.deleteRoom(room) : null,
    );
    final source = preview;
    if (source == null) return card(null, null);
    return RoomSpotlight(
      key: ValueKey((
        source.server,
        source.generation ?? state.identity,
        state.currentUser?.id,
        room.roomId,
        source.memberOnly ? 'member' : 'public',
      )),
      session: source,
      defer: deferPreview,
      onUnavailable: onUnavailable,
      roomId: room.roomId,
      builder: card,
    );
  }
}

SpotlightSession? _previewSession(
  HomeViewState state,
  SyncTvRoom room, {
  required bool memberPreview,
}) {
  final session = state.spotlightSession;
  if (session == null ||
      session.memberOnly ||
      !state.hasServer ||
      !state.isAccount ||
      state.isLoading ||
      state.loadError != null ||
      !room.joined ||
      !session.isCurrent()) {
    return null;
  }
  final discovery = state.featuredRooms.followedBy(state.rooms);
  final userId = state.currentUser?.id ?? '';
  if (session.userId.isNotEmpty && session.userId != userId) {
    return null;
  }
  final usePublic = canPreviewRoom(
    roomId: room.roomId,
    userId: userId,
    discovery: discovery,
    memberships: state.joinedRooms,
  );
  if (usePublic) return session;
  final member = session.memberSession;
  if (!memberPreview ||
      member == null ||
      !member.memberOnly ||
      member.userId != userId ||
      member.server != session.server ||
      member.generation != session.generation ||
      !member.isCurrent()) {
    return null;
  }
  return canPreviewMemberRoom(
        roomId: room.roomId,
        userId: userId,
        discovery: discovery,
        memberships: state.joinedRooms,
      )
      ? member
      : null;
}

class _HorizontalRoomRail extends StatefulWidget {
  const _HorizontalRoomRail({
    super.key,
    this.action,
    required this.title,
    required this.height,
    required this.itemCount,
    required this.itemWidth,
    required this.itemBuilder,
    required this.previousTooltip,
    required this.nextTooltip,
  });
  final String title;
  final Widget? action;
  final double height;
  final int itemCount;
  final double Function(double availableWidth) itemWidth;
  final IndexedWidgetBuilder itemBuilder;
  final String previousTooltip;
  final String nextTooltip;

  @override
  State<_HorizontalRoomRail> createState() => _HorizontalRoomRailState();
}

class _HorizontalRoomRailState extends State<_HorizontalRoomRail> {
  final ScrollController _controller = ScrollController();
  bool _canScrollBackward = false;
  bool _canScrollForward = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_updateScrollActions);
    WidgetsBinding.instance.addPostFrameCallback((_) => _updateScrollActions());
  }

  @override
  void didUpdateWidget(covariant _HorizontalRoomRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) => _updateScrollActions());
  }

  @override
  void dispose() {
    _controller
      ..removeListener(_updateScrollActions)
      ..dispose();
    super.dispose();
  }

  void _updateScrollActions() {
    if (!mounted || !_controller.hasClients) return;
    final position = _controller.position;
    final backward = position.pixels > position.minScrollExtent + 1;
    final forward = position.pixels < position.maxScrollExtent - 1;
    if (backward == _canScrollBackward && forward == _canScrollForward) return;
    setState(() {
      _canScrollBackward = backward;
      _canScrollForward = forward;
    });
  }

  void _moveBy(double delta, {bool animate = true}) {
    if (!_controller.hasClients) return;
    final position = _controller.position;
    final target = (_controller.offset + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    (animate && !MediaQuery.disableAnimationsOf(context))
        ? _controller.animateTo(
            target,
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
          )
        : _controller.jumpTo(target);
  }

  // Advance whole posters. Align a partially swiped row with the next
  // boundary, including the return trip from a clamped trailing edge.
  void _page(double stride, {required bool forward}) {
    if (!_controller.hasClients) return;
    final position = _controller.position;
    final count = ((position.viewportDimension + 12) / stride).floor().clamp(
      1,
      widget.itemCount,
    );
    final item = position.pixels / stride;
    final next = forward
        ? (item + 0.001).floor() + count
        : (item - 0.001).ceil() - count;
    _moveBy(next * stride - position.pixels);
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_controller.hasClients) return;
    // Preserve vertical page scrolling when the pointer crosses a room rail.
    final delta = event.scrollDelta.dx;
    if (delta == 0) return;
    final position = _controller.position;
    final target = (_controller.offset + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((target - _controller.offset).abs() < 0.5) return;
    GestureBinding.instance.pointerSignalResolver.register(
      event,
      (_) => _moveBy(delta, animate: false),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = widget.itemWidth(constraints.maxWidth);
      final behavior = _horizontalBehavior(context);
      final overflow =
          (width + 12) * widget.itemCount > constraints.maxWidth + 13;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: _SectionHeading(title: widget.title)),
              ?widget.action,
              if (overflow) ...[
                AppIconButton(
                  icon: Icons.chevron_left_rounded,
                  iconSize: 26,
                  tooltip: widget.previousTooltip,
                  onPressed: _canScrollBackward
                      ? () => _page(width + 12, forward: false)
                      : null,
                ),
                AppIconButton(
                  icon: Icons.chevron_right_rounded,
                  iconSize: 26,
                  tooltip: widget.nextTooltip,
                  onPressed: _canScrollForward
                      ? () => _page(width + 12, forward: true)
                      : null,
                ),
              ],
            ],
          ),
          SizedBox(height: overflow ? 4 : 12),
          SizedBox(
            height: widget.height,
            child: Listener(
              onPointerSignal: _handlePointerSignal,
              child: ScrollConfiguration(
                behavior: behavior,
                child: Scrollbar(
                  controller: _controller,
                  thickness: 3,
                  radius: const Radius.circular(3),
                  child: AppListView.separated(
                    controller: _controller,
                    scrollDirection: Axis.horizontal,
                    physics: const BouncingScrollPhysics(
                      parent: AlwaysScrollableScrollPhysics(),
                    ),
                    padding: const EdgeInsets.only(bottom: 7),
                    itemCount: widget.itemCount,
                    separatorBuilder: (_, _) => const SizedBox(width: 12),
                    itemBuilder: (context, index) => SizedBox(
                      width: width,
                      child: widget.itemBuilder(context, index),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}
