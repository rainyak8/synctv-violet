import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart'
    as client_enum;
import 'package:synctv_app/theme/app_responsive.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';
import 'package:synctv_app/features/home/presentation/widgets/room_spotlight.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_room_card.dart';
import 'package:synctv_app/core/presentation/widgets/synctv_brand_mark.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';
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
    this.spotlightArtwork,
    this.currentUser,
    this.isAdmin = false,
    this.loadError,
  });

  final SpotlightSession? spotlightSession;

  // Local showcases can supply pre-decoded images without any server access.
  final SpotlightArtwork? Function(String roomId)? spotlightArtwork;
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

double _homeInset(BuildContext context) {
  final width = MediaQuery.sizeOf(context).width;
  return ((width - 1480) / 2).clamp(
    (width * 0.04).clamp(16.0, 64.0),
    double.infinity,
  );
}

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
    return AppScaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppPageBar(
        toolbarHeight: AppBreakpoints.isCompact(context) ? 60 : 76,
        automaticallyImplyLeading: false,
        backgroundColor: theme.appBarTheme.backgroundColor,
        elevation: 0,
        title: _HomeHeader(state: state, callbacks: callbacks),
      ),
      body: Column(
        children: [
          SizedBox(
            height: 2,
            child: state.isLoading
                ? const AppLinearProgress(minHeight: 2)
                : null,
          ),
          Expanded(
            child: _DiscoveryBody(
              state: state,
              callbacks: callbacks,
              searchController: searchController,
            ),
          ),
        ],
      ),
    );
  }
}

class _HomeHeader extends StatelessWidget {
  const _HomeHeader({required this.state, required this.callbacks});

  final HomeViewState state;
  final HomeViewCallbacks callbacks;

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
        return Padding(
          padding: EdgeInsets.symmetric(
            // AppBar already insets the title by NavigationToolbar.kMiddleSpacing.
            horizontal: _homeInset(context) - NavigationToolbar.kMiddleSpacing,
          ),
          child: Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: AppInkSurface(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                      onTap: callbacks.openServerSettings,
                      onLongPress: callbacks.openServerSettings,
                      semanticLabel: l10n.openServerSettings,
                      child: Row(
                        children: [
                          SyncTvBrandMark(
                            semanticLabel: l10n.appTitle,
                            size: 36,
                          ),
                          const SizedBox(width: 10),
                          Text(
                            l10n.appTitle,
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontSize: extraCompact ? 22 : 26,
                              letterSpacing: -0.6,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (!state.isAccount || !extraCompact) ...[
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
                    style: AppIconButtonStyle.tonal,
                  )
                else if (!compact)
                  AppActionButton(
                    onPressed: callbacks.openJoinRoom,
                    icon: Icons.login_rounded,
                    label: l10n.joinRoom,
                    style: AppActionButtonStyle.outlined,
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
                  ),
                SizedBox(width: compact ? 8 : 12),
                _AccountMenu(
                  state: state,
                  callbacks: callbacks,
                  compact: compact,
                ),
              ] else if (availableWidth < 340)
                AppIconButton(
                  tooltip: l10n.login,
                  onPressed: callbacks.openLogin,
                  icon: Icons.login_rounded,
                  style: AppIconButtonStyle.filled,
                )
              else
                AppActionButton(
                  onPressed: callbacks.openLogin,
                  icon: Icons.login_rounded,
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

class _DiscoveryBody extends StatelessWidget {
  const _DiscoveryBody({
    required this.state,
    required this.callbacks,
    required this.searchController,
  });

  final HomeViewState state;
  final HomeViewCallbacks callbacks;
  final TextEditingController searchController;

  // Prefer the original objects over merging membership and access data.
  // If the snapshots disagree, keep both sections until the next refresh.
  Map<String, SyncTvRoom> _spotlights(
    List<SyncTvRoom> featured,
    List<SyncTvRoom> joined,
  ) {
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
      if (active > 2) return const {};
      rooms[room.roomId] = room;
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
    final horizontalPadding = _homeInset(context);
    final featured = state.page == 1 && !hasFilters
        ? state.featuredRooms
        : const <SyncTvRoom>[];
    final joined = !hasFilters && state.isAccount
        ? state.joinedRooms
        : const <SyncTvRoom>[];
    final spotlights = _spotlights(featured, joined);
    List<SyncTvRoom> remaining(List<SyncTvRoom> source) => spotlights.isEmpty
        ? source
        : source
              .where((room) => !spotlights.containsKey(room.roomId))
              .toList(growable: false);
    final featuredRooms = remaining(featured);
    final joinedRooms = remaining(joined);
    final results = remaining(state.rooms);
    final showEmpty =
        spotlights.isEmpty && state.loadError == null && featured.isEmpty;
    return AppRefreshIndicator(
      onRefresh: callbacks.refresh,
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        // The search field lives inside this scrollable, so onDrag would let
        // the adjustResize jolt while the field is being tapped count as a
        // drag and close the keyboard right after it opens.
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
        slivers: [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              horizontalPadding,
              6,
              horizontalPadding,
              0,
            ),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _RoomControls(
                    state: state,
                    callbacks: callbacks,
                    searchController: searchController,
                  ),
                  SizedBox(height: AppBreakpoints.isCompact(context) ? 14 : 22),
                  if (state.loadError != null) ...[
                    _DiscoveryError(state: state, onRetry: callbacks.refresh),
                    const SizedBox(height: 20),
                  ],
                  if (spotlights.isNotEmpty) ...[
                    _SpotlightRooms(
                      rooms: spotlights.values.toList(growable: false),
                      state: state,
                      callbacks: callbacks,
                    ),
                    const SizedBox(height: 28),
                  ],
                  if (featuredRooms.isNotEmpty) ...[
                    _SectionHeading(title: context.l10n.featuredRooms),
                    const SizedBox(height: 12),
                    _FeaturedRooms(
                      rooms: featuredRooms,
                      state: state,
                      callbacks: callbacks,
                    ),
                    const SizedBox(height: 24),
                  ],
                  if (joinedRooms.isNotEmpty) ...[
                    _SectionHeading(title: context.l10n.continueWatchingRooms),
                    const SizedBox(height: 12),
                    _HorizontalRoomRail(
                      height: _scaledRoomHeight(context, 196),
                      itemCount: joinedRooms.length,
                      itemWidth: (width) =>
                          width < 520 ? (width * 0.80).clamp(236, 292) : 264,
                      previousTooltip: context.l10n.previousRooms,
                      nextTooltip: context.l10n.nextRooms,
                      itemBuilder: (_, index) => _RoomCard(
                        room: joinedRooms[index],
                        state: state,
                        callbacks: callbacks,
                      ),
                    ),
                    const SizedBox(height: 24),
                  ],
                  if (results.isNotEmpty && state.loadError == null)
                    _SectionHeading(title: context.l10n.popularRooms),
                ],
              ),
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
                  return SliverGrid(
                    delegate: SliverChildBuilderDelegate(
                      (context, index) => _RoomCard(
                        room: results[index],
                        state: state,
                        callbacks: callbacks,
                      ),
                      childCount: results.length,
                    ),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: columns,
                      mainAxisExtent: _scaledRoomHeight(
                        context,
                        coverHeight + 116,
                      ),
                      crossAxisSpacing: 16,
                      mainAxisSpacing: 16,
                    ),
                  );
                },
              ),
            )
          else if (showEmpty)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                horizontalPadding,
                12,
                horizontalPadding,
                pagePadding.bottom,
              ),
              sliver: SliverToBoxAdapter(
                child: _RoomEmptyState(state: state, callbacks: callbacks),
              ),
            ),
        ],
      ),
    );
  }
}

class _DiscoveryError extends StatelessWidget {
  const _DiscoveryError({required this.state, required this.onRetry});

  final HomeViewState state;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Icon(Icons.cloud_off_rounded, color: Theme.of(context).colorScheme.error),
      const SizedBox(width: 12),
      Expanded(child: Text(context.l10n.loadRoomsFailed(state.loadError!))),
      const SizedBox(width: 12),
      AppIconButton(
        tooltip: context.l10n.retry,
        icon: Icons.refresh_rounded,
        loading: state.isLoading,
        onPressed: () => onRetry(),
      ),
    ],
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

class _SpotlightRooms extends StatelessWidget {
  const _SpotlightRooms({
    required this.rooms,
    required this.state,
    required this.callbacks,
  });

  final List<SyncTvRoom> rooms;
  final HomeViewState state;
  final HomeViewCallbacks callbacks;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final pair = rooms.length == 2;
      final sideBySide = pair && width >= 800 && scale <= 1.4;
      final viewport = MediaQuery.sizeOf(context);
      final height = sideBySide
          ? (viewport.height * 0.68).clamp(420.0, 640.0)
          : pair
          ? (width * 0.79).clamp(300.0, 410.0)
          : (viewport.height * 0.68).clamp(390.0, 720.0);
      final artwork = {
        for (final room in rooms)
          if (state.spotlightArtwork != null &&
              state.hasServer &&
              state.isAccount &&
              !state.isLoading &&
              room.isPublic &&
              !room.hidden &&
              !room.needPassword &&
              !room.needVerify &&
              room.joined &&
              room.discoveryAccess ==
                  client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER &&
              !_unavailable(room) &&
              !room.creatorBlocked)
            room.roomId: state.spotlightArtwork?.call(room.roomId),
      };
      final session = state.spotlightSession;
      final allowed = <String>{
        if (session != null &&
            state.hasServer &&
            state.isAccount &&
            !state.isLoading &&
            state.loadError == null &&
            session.isCurrent())
          for (final room in rooms)
            if (canPreviewRoom(
              roomId: room.roomId,
              userId: state.currentUser?.id ?? '',
              discovery: state.featuredRooms.followedBy(state.rooms),
              memberships: state.joinedRooms,
            ))
              room.roomId,
      };
      final hasArt =
          allowed.isNotEmpty ||
          rooms.any(
            (room) =>
                room.coverUrl.trim().isNotEmpty || artwork[room.roomId] != null,
          );
      Widget poster(SyncTvRoom room) {
        Widget card(SpotlightArtwork? art) => _RoomCard(
          key: ValueKey(room.roomId),
          room: room,
          state: state,
          callbacks: callbacks,
          spotlight: true,
          artwork: art,
        );
        return ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: hasArt
                ? height
                : height.clamp(0.0, width < 520 ? 320.0 : 440.0),
          ),
          child: session != null && allowed.contains(room.roomId)
              ? RoomSpotlight(
                  key: ValueKey((
                    session.server,
                    session.generation ?? state.identity,
                    state.currentUser?.id,
                    room.roomId,
                  )),
                  session: session,
                  roomId: room.roomId,
                  builder: card,
                )
              : card(artwork[room.roomId]),
        );
      }

      if (!pair) return poster(rooms.single);
      if (sideBySide) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: poster(rooms.first)),
            const SizedBox(width: 20),
            Expanded(child: poster(rooms.last)),
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          poster(rooms.first),
          const SizedBox(height: 16),
          poster(rooms.last),
        ],
      );
    },
  );
}

class _FeaturedRooms extends StatelessWidget {
  const _FeaturedRooms({
    required this.rooms,
    required this.state,
    required this.callbacks,
  });
  final List<SyncTvRoom> rooms;
  final HomeViewState state;
  final HomeViewCallbacks callbacks;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      return _HorizontalRoomRail(
        height: _scaledRoomHeight(context, 300),
        itemCount: rooms.length,
        itemWidth: (width) => width < 520
            ? (width * 0.88).clamp(240, 340)
            : ((width - 36) / 4).clamp(280, 360),
        previousTooltip: context.l10n.previousRooms,
        nextTooltip: context.l10n.nextRooms,
        itemBuilder: (_, index) =>
            _RoomCard(room: rooms[index], state: state, callbacks: callbacks),
      );
    },
  );
}

class _CategoryStrip extends StatelessWidget {
  const _CategoryStrip({required this.state, required this.callbacks});
  final HomeViewState state;
  final HomeViewCallbacks callbacks;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      Widget categoryChip(String id, String name) => AppTooltip(
        message: name,
        excludeFromSemantics: true,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: constraints.maxWidth.clamp(0, 360),
          ),
          child: AppChip(
            style: AppChipStyle.category,
            label: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
            selected: state.selectedCategoryId == id,
            onSelected: (_) => callbacks.selectCategory(id),
          ),
        ),
      );
      return SizedBox(
        height: (MediaQuery.textScalerOf(context).scale(14) + 28).clamp(
          44,
          double.infinity,
        ),
        child: AppListView(
          scrollDirection: Axis.horizontal,
          children: [
            categoryChip('', context.l10n.allCategories),
            const SizedBox(width: 8),
            for (final category in state.categories) ...[
              categoryChip(
                category.id,
                category.name.trim().isEmpty
                    ? category.key
                    : category.name.trim(),
              ),
              const SizedBox(width: 8),
            ],
          ],
        ),
      );
    },
  );
}

class _RoomControls extends StatefulWidget {
  const _RoomControls({
    required this.state,
    required this.callbacks,
    required this.searchController,
  });
  final HomeViewState state;
  final HomeViewCallbacks callbacks;
  final TextEditingController searchController;

  @override
  State<_RoomControls> createState() => _RoomControlsState();
}

class _RoomControlsState extends State<_RoomControls> {
  Timer? _searchDebounce;

  HomeViewState get state => widget.state;
  HomeViewCallbacks get callbacks => widget.callbacks;
  TextEditingController get searchController => widget.searchController;

  @override
  void didUpdateWidget(covariant _RoomControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.searchController != searchController ||
        oldWidget.state.identity != state.identity) {
      _searchDebounce?.cancel();
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    super.dispose();
  }

  void _submitSearch(String value) {
    _searchDebounce?.cancel();
    callbacks.search(value);
  }

  void _scheduleSearch(String value) {
    _searchDebounce?.cancel();
    if (value.trim().isEmpty) {
      _submitSearch(value);
    } else {
      _searchDebounce = Timer(const Duration(milliseconds: 350), () {
        if (searchController.text == value &&
            searchController.value.composing.isCollapsed) {
          _submitSearch(value);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasTaxonomyFilters =
        state.selectedCategoryId.isNotEmpty || state.selectedLabelCount > 0;
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final desktop = AppBreakpoints.widthOf(context) >= 960 && scale <= 1.4;
    final hasCategories = state.categories.isNotEmpty;
    final search = Row(
      children: [
        Expanded(
          child: AppSearchField(
            controller: searchController,
            hintText: context.l10n.searchRooms,
            onChanged: _scheduleSearch,
            onSubmitted: _submitSearch,
          ),
        ),
        const SizedBox(width: 8),
        if (desktop && state.selectedLabelCount > 0)
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 144),
            child: AppActionButton(
              label: context.l10n.selectedLabels(state.selectedLabelCount),
              icon: Icons.sell_outlined,
              style: AppActionButtonStyle.tonal,
              onPressed: state.isLoadingTaxonomy
                  ? null
                  : callbacks.openLabelFilter,
            ),
          )
        else
          AppIconButton(
            tooltip: state.selectedLabelCount == 0
                ? context.l10n.labels
                : context.l10n.selectedLabels(state.selectedLabelCount),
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
    );
    final categories = _CategoryStrip(state: state, callbacks: callbacks);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (desktop)
          Row(
            children: [
              Expanded(
                child: hasCategories
                    ? categories
                    : _SectionHeading(title: context.l10n.rooms),
              ),
              const SizedBox(width: 24),
              SizedBox(width: 400, child: search),
            ],
          )
        else ...[
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: search,
            ),
          ),
          if (hasCategories) ...[const SizedBox(height: 8), categories],
        ],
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
  const _RoomEmptyState({required this.state, required this.callbacks});
  final HomeViewState state;
  final HomeViewCallbacks callbacks;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (state.isLoading && state.rooms.isEmpty) {
      return ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 280),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const AppLoadingIndicator(),
              const SizedBox(height: 20),
              AppActionButton(
                onPressed: callbacks.openServerSettings,
                icon: Icons.dns_rounded,
                label: context.l10n.server,
                style: AppActionButtonStyle.tonal,
              ),
            ],
          ),
        ),
      );
    }
    if (state.rooms.isEmpty) {
      return AppPanelSurface(
        borderRadius: BorderRadius.circular(18),
        child: Stack(
          children: [
            const Positioned.fill(child: CinemaBackdrop(seed: '')),
            const Positioned.fill(child: ColoredBox(color: Color(0xBC090911))),
            ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: (MediaQuery.sizeOf(context).height * 0.56).clamp(
                  340.0,
                  580.0,
                ),
              ),
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 460),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          state.hasServer
                              ? Icons.meeting_room_outlined
                              : Icons.dns_rounded,
                          size: 44,
                          color: AppColors.primaryDark,
                        ),
                        const SizedBox(height: 14),
                        Text(
                          state.hasServer
                              ? context.l10n.noRooms
                              : context.l10n.addServerToStart,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          state.hasServer
                              ? context.l10n.filteredRoomsEmptyDescription
                              : context.l10n.addServerDescription,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: Colors.white.withValues(alpha: 0.86),
                          ),
                        ),
                        const SizedBox(height: 20),
                        AppActionButton(
                          onPressed: state.hasServer
                              ? () => callbacks.refresh()
                              : callbacks.openServerSettings,
                          icon: state.hasServer
                              ? Icons.refresh_rounded
                              : Icons.add_link,
                          label: state.hasServer
                              ? context.l10n.refresh
                              : context.l10n.addServer,
                          style: state.hasServer
                              ? AppActionButtonStyle.tonal
                              : AppActionButtonStyle.filled,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }
    return const SizedBox.shrink();
  }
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
    this.spotlight = false,
    this.artwork,
    required this.room,
    required this.state,
    required this.callbacks,
  });
  final SyncTvRoom room;
  final bool spotlight;
  final SpotlightArtwork? artwork;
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
    return CinemaRoomCard(
      spotlight: spotlight,
      artwork: artwork,
      details: spotlight
          ? {
              if (room.category != null) room.category!.name.trim(),
              for (final label in room.labels) label.name.trim(),
            }.where((text) => text.isNotEmpty).take(3).join('  ·  ')
          : '',
      roomName: room.roomName,
      description: room.description,
      coverUrl: room.coverUrl,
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
  }
}

class _HorizontalRoomRail extends StatefulWidget {
  const _HorizontalRoomRail({
    required this.height,
    required this.itemCount,
    required this.itemWidth,
    required this.itemBuilder,
    required this.previousTooltip,
    required this.nextTooltip,
  });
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
      final behavior = ScrollConfiguration.of(context).copyWith(
        dragDevices: const {
          PointerDeviceKind.touch,
          PointerDeviceKind.mouse,
          PointerDeviceKind.stylus,
          PointerDeviceKind.invertedStylus,
          PointerDeviceKind.trackpad,
        },
        scrollbars: false,
      );
      return SizedBox(
        height: widget.height,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Listener(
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
            if (_canScrollBackward)
              Positioned(
                left: 8,
                child: _RailButton(
                  icon: Icons.chevron_left_rounded,
                  tooltip: widget.previousTooltip,
                  onPressed: () =>
                      _moveBy(-_controller.position.viewportDimension * 0.82),
                ),
              ),
            if (_canScrollForward)
              Positioned(
                right: 8,
                child: _RailButton(
                  icon: Icons.chevron_right_rounded,
                  tooltip: widget.nextTooltip,
                  onPressed: () =>
                      _moveBy(_controller.position.viewportDimension * 0.82),
                ),
              ),
          ],
        ),
      );
    },
  );
}

class _RailButton extends StatelessWidget {
  const _RailButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.94),
        shape: BoxShape.circle,
        border: Border.all(color: theme.dividerColor),
        boxShadow: [
          BoxShadow(
            color: theme.shadowColor.withValues(alpha: 0.18),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: AppIconButton(
        onPressed: onPressed,
        icon: icon,
        tooltip: tooltip,
        style: AppIconButtonStyle.ghost,
        constraints: const BoxConstraints.tightFor(width: 42, height: 42),
      ),
    );
  }
}
