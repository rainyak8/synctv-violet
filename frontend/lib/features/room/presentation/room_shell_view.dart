import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/theme/app_colors.dart';
import 'package:synctv_app/theme/app_responsive.dart';
import 'package:synctv_app/theme/violet_mark.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';

@immutable
class RoomShellState {
  const RoomShellState({
    required this.roomName,
    required this.hasCurrentPlayback,
    required this.canControlPlayback,
    required this.hasCurrentUser,
    required this.canManageRoom,
    this.compactChat = false,
    this.unreadChatCount = 0,
    this.playbackError,
  });

  final String roomName;
  final bool hasCurrentPlayback;
  final bool canControlPlayback;
  final bool hasCurrentUser;
  final bool canManageRoom;
  final bool compactChat;
  final int unreadChatCount;
  final String? playbackError;
}

@immutable
class RoomShellCallbacks {
  const RoomShellCallbacks({
    required this.back,
    required this.stopPlayback,
    required this.openRoomSettings,
    this.onPanelVisibilityChanged,
  });

  final VoidCallback back;
  final VoidCallback stopPlayback;
  final VoidCallback openRoomSettings;
  final ValueChanged<bool>? onPanelVisibilityChanged;
}

/// Track the bottom of the message area independently of the composer. In
/// landscape, the panel header can be on screen while every message is below it.
class RoomChatViewport extends StatelessWidget {
  const RoomChatViewport({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => SizeChangedLayoutNotifier(
    key: context.findAncestorStateOfType<_RoomShellViewState>()?._messages,
    child: child,
  );
}

/// Keep the playback actions accessible when a scroll leaves the error above
/// the viewport. Only the text moves to the header.
class RoomPlaybackNotice extends StatelessWidget {
  const RoomPlaybackNotice({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final shell = context.findAncestorStateOfType<_RoomShellViewState>();
    if (shell == null) return child;
    return ValueListenableBuilder<bool>(
      key: shell._playbackNotice,
      valueListenable: shell._noticeInHeader,
      child: child,
      builder: (_, inHeader, child) =>
          ExcludeSemantics(excluding: inHeader, child: child),
    );
  }
}

class RoomChatEmpty extends StatelessWidget {
  const RoomChatEmpty({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ink = theme.colorScheme.onSurfaceVariant;
    return IgnorePointer(
      child: LayoutBuilder(
        builder: (context, bounds) => Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (bounds.maxHeight >=
                  MediaQuery.textScalerOf(context).scale(132)) ...[
                Icon(
                  Icons.forum_outlined,
                  color: ink.withValues(alpha: 0.54),
                  size: 28,
                ),
                const SizedBox(height: 12),
              ],
              Flexible(
                child: Text(
                  context.l10n.noChatMessages,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(color: ink),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The tab strip already provides direct access to the playlist. Keep
/// presence and the room-wide invitation action independent of the tab.
class RoomCollaborationPanel extends StatelessWidget {
  const RoomCollaborationPanel({
    super.key,
    required this.members,
    required this.guests,
    required this.onInvite,
    required this.tabs,
    required this.child,
  });

  final int members;
  final int guests;
  final VoidCallback onInvite;
  final Widget tabs;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final online = members + guests;
    final compact = AppBreakpoints.isCompact(context);
    return AppInkSurface(
      color: theme.brightness == Brightness.dark
          ? Color.alphaBlend(Colors.black26, colors.surface)
          : colors.surface,
      borderRadius: compact ? BorderRadius.zero : BorderRadius.circular(8),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 0),
            child: Row(
              children: [
                Icon(
                  Icons.circle,
                  size: 7,
                  color: online == 0
                      ? colors.onSurfaceVariant
                      : theme.brightness == Brightness.dark
                      ? AppColors.successOverlay
                      : AppColors.successDeep,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: AppTooltip(
                    message: context.l10n.roomPresenceSummary(members, guests),
                    child: Text(
                      context.l10n.roomOnlineTotal(online),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: colors.onSurfaceVariant,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
                if (MediaQuery.textScalerOf(context).scale(14) > 18)
                  AppIconButton(
                    icon: Icons.link_rounded,
                    tooltip: context.l10n.copyInviteLink,
                    onPressed: onInvite,
                  )
                else
                  Expanded(
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: AppActionButton(
                        icon: Icons.link_rounded,
                        label: context.l10n.copyInviteLink,
                        onPressed: onInvite,
                        style: AppActionButtonStyle.text,
                        foregroundColor: colors.onSurface,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          tabs,
          Expanded(child: child),
        ],
      ),
    );
  }
}

class RoomShellView extends StatefulWidget {
  const RoomShellView({
    super.key,
    required this.state,
    required this.callbacks,
    required this.primary,
    required this.secondary,
    required this.latencyBadge,
  });

  final RoomShellState state;
  final RoomShellCallbacks callbacks;
  final Widget primary;
  final Widget secondary;
  final Widget Function(bool compact) latencyBadge;

  @override
  State<RoomShellView> createState() => _RoomShellViewState();
}

class _RoomShellViewState extends State<RoomShellView> {
  bool _sidebarHidden = false;
  bool _panelOffstage = false;
  bool _checkScheduled = false;
  bool? _panelVisible;
  final _playbackNotice = GlobalKey();
  final _noticeInHeader = ValueNotifier(false);
  late final _scroll = ScrollController()..addListener(_checkPanelAfterLayout);
  final _viewport = GlobalKey();
  final _messages = GlobalKey();
  final _stage = GlobalKey();
  final _panel = GlobalKey();
  final _panelFocus = FocusScopeNode(debugLabel: 'Room collaboration');
  final _toggleFocus = FocusNode(debugLabel: 'Room sidebar toggle');
  FocusNode? _restoreFocus;

  void _toggleSidebar() {
    if (!_sidebarHidden) {
      // On web an outside tap can blur the editor between pointer-down
      // and activation. Keep its original node, not the empty focus scope.
      if (_panelFocus.hasFocus && !_panelFocus.hasPrimaryFocus) {
        _restoreFocus ??= FocusManager.instance.primaryFocus;
      }
      if (_restoreFocus != null) _toggleFocus.requestFocus();
    } else {
      final previous = _restoreFocus;
      _restoreFocus = null;
      if (previous != null && _toggleFocus.hasFocus) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              !_sidebarHidden &&
              previous.context != null &&
              previous.canRequestFocus &&
              previous.ancestors.contains(_panelFocus)) {
            previous.requestFocus();
          }
        });
      }
    }
    setState(() => _sidebarHidden = !_sidebarHidden);
  }

  bool _messagesOnScreen() {
    if (_panelOffstage) return false;
    final viewport = _viewport.currentContext?.findRenderObject();
    final messages = (_messages.currentContext ?? _panel.currentContext)
        ?.findRenderObject();
    if (viewport is! RenderBox ||
        messages is! RenderBox ||
        !viewport.hasSize ||
        !messages.hasSize ||
        messages.size.isEmpty) {
      return false;
    }
    final bottom = messages
        .localToGlobal(Offset(0, messages.size.height), ancestor: viewport)
        .dy;
    return bottom >= math.min(48, messages.size.height) &&
        bottom <= viewport.size.height + 0.5;
  }

  void _checkPanelAfterLayout() {
    if (_checkScheduled) return;
    _checkScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkScheduled = false;
      if (!mounted) return;
      _noticeInHeader.value =
          widget.state.playbackError != null && _playbackNoticeOffscreen();
      final visible = _messagesOnScreen();
      if (_panelVisible == visible) return;
      _panelVisible = visible;
      widget.callbacks.onPanelVisibilityChanged?.call(visible);
    });
  }

  bool _playbackNoticeOffscreen() {
    final notice = _playbackNotice.currentContext?.findRenderObject();
    final viewport = _viewport.currentContext?.findRenderObject();
    if (notice is! RenderBox ||
        viewport is! RenderBox ||
        !notice.hasSize ||
        !viewport.hasSize) {
      return false;
    }
    final center = notice.localToGlobal(
      notice.size.center(Offset.zero),
      ancestor: viewport,
    );
    return center.dy < 0 || center.dy > viewport.size.height;
  }

  @override
  void dispose() {
    _noticeInHeader.dispose();
    _toggleFocus.dispose();
    _panelFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Widget _withUnread({required Widget child}) {
    final unread = widget.state.unreadChatCount;
    final scheme = Theme.of(context).colorScheme;
    return Badge(
      label: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 26, maxHeight: 16),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(unread > 99 ? '99+' : '$unread'),
        ),
      ),
      isLabelVisible: unread > 0,
      backgroundColor: scheme.primary,
      textColor: scheme.onPrimary,
      offset: unread > 9 ? const Offset(-16, -2) : const Offset(-4, 1),
      child: child,
    );
  }

  Widget _landscapeNavigation() => ListenableBuilder(
    listenable: _scroll,
    builder: (context, _) {
      final atPanel =
          _scroll.hasClients &&
          _scroll.position.hasContentDimensions &&
          _scroll.offset >
              math.min(
                    _scroll.position.viewportDimension,
                    _scroll.position.maxScrollExtent,
                  ) /
                  2;
      final unread = widget.state.unreadChatCount;
      final button = AppIconButton(
        icon: atPanel
            ? Icons.keyboard_arrow_up_rounded
            : Icons.keyboard_arrow_down_rounded,
        tooltip: atPanel
            ? context.l10n.video
            : [
                context.l10n.roomCollaboration,
                if (unread > 0) context.l10n.unreadCount(unread),
              ].join(' · '),
        onPressed: () {
          final target = (atPanel ? _stage : _panel).currentContext;
          if (target == null) return;
          if (atPanel) FocusScope.of(context).unfocus();
          Scrollable.ensureVisible(
            target,
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          );
        },
      );
      return atPanel ? button : _withUnread(child: button);
    },
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: _buildRoom);

  Widget _buildRoom(BuildContext context, BoxConstraints constraints) {
    final state = widget.state;
    final callbacks = widget.callbacks;
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final size = constraints.biggest;
    final safe = MediaQuery.paddingOf(context);
    // Chat's composer reserves the keyboard inset in the room's outer
    // context, before Scaffold shortens the scroll viewport.
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final textScale = MediaQuery.textScalerOf(context).scale(16) / 16;
    final availableWidth = (size.width - safe.horizontal) / textScale;
    final compactChrome = availableWidth < 640;
    final showStop = state.hasCurrentPlayback && state.canControlPlayback;
    final stackLatency =
        availableWidth < (showStop ? 360 : 320) || textScale > 1.6;
    final phone = size.width < AppBreakpoints.mediumStart;
    final background = dark ? Colors.black : theme.scaffoldBackgroundColor;
    final gutter = phone ? 0.0 : 12.0;
    final width =
        size.width - math.max(gutter, safe.left) - math.max(gutter, safe.right);
    final short = size.height - safe.vertical < 500;
    final shortLandscape =
        short &&
        size.width > size.height &&
        size.width - safe.horizontal >= 480;
    final sidebarWidth = (size.width * 0.255).clamp(320.0, 380.0);
    final split =
        !short &&
        size.width > size.height &&
        width >= 560 + gutter + sidebarWidth;
    final hidden = split && _sidebarHidden;
    if (!split) _restoreFocus = null;
    final quiet = compactChrome || hidden;
    _panelOffstage = hidden;
    _checkPanelAfterLayout();
    final unread = state.unreadChatCount;
    final material = MaterialLocalizations.of(context);
    final toggleLabel = hidden
        ? material.collapsedIconTapHint
        : material.expandedIconTapHint;
    final roomTitle = ValueListenableBuilder<bool>(
      valueListenable: _noticeInHeader,
      child: AppTooltip(
        message: state.roomName,
        excludeFromSemantics: true,
        child: Text(
          state.roomName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.titleLarge?.copyWith(
            fontSize: compactChrome ? 16 : 18,
            fontWeight: FontWeight.w600,
            height: 1.2,
          ),
        ),
      ),
      builder: (context, inHeader, title) {
        final issue = state.playbackError;
        if (!inHeader || issue == null) return title!;
        return AppTooltip(
          message: issue,
          excludeFromSemantics: true,
          child: Semantics(
            liveRegion: true,
            child: Text(
              issue.split(RegExp(r'[。.]')).first,
              semanticsLabel: issue,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.error,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        );
      },
    );
    return Focus(
      canRequestFocus: false,
      includeSemantics: false,
      onKeyEvent: (_, event) {
        if (!split || event is! KeyDownEvent) return KeyEventResult.ignored;
        final keyboard = HardwareKeyboard.instance;
        final theater =
            event.logicalKey == LogicalKeyboardKey.keyT &&
            state.hasCurrentPlayback &&
            !_panelFocus.hasFocus &&
            !keyboard.isControlPressed &&
            !keyboard.isMetaPressed &&
            !keyboard.isAltPressed &&
            !keyboard.isShiftPressed;
        if (theater ||
            (hidden && event.logicalKey == LogicalKeyboardKey.escape)) {
          _toggleSidebar();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: AppBarTheme(
        data: theme.appBarTheme.copyWith(titleSpacing: compactChrome ? 4 : 12),
        child: AppScaffold(
          resizeToAvoidBottomInset: true,
          backgroundColor: background,
          appBar: AppPageBar(
            toolbarHeight: stackLatency
                ? 72 + (textScale - 1).clamp(0.0, 2.0) * 42
                : (compactChrome ? 48 : 56),
            centerTitle: false,
            leading: AppIconButton(
              onPressed: callbacks.back,
              icon: Icons.arrow_back_rounded,
              tooltip: context.l10n.back,
            ),
            title: stackLatency
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      roomTitle,
                      const SizedBox(height: 2),
                      widget.latencyBadge(true),
                    ],
                  )
                : compactChrome || !state.hasCurrentPlayback
                ? roomTitle
                : Row(
                    children: [
                      const VioletMark(width: 20),
                      const SizedBox(width: 10),
                      Expanded(child: roomTitle),
                    ],
                  ),
            backgroundColor: background,
            actions: [
              if (!stackLatency)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: widget.latencyBadge(quiet),
                ),
              if (widget.secondary case RoomCollaborationPanel(:final onInvite)
                  when hidden)
                AppIconButton(
                  icon: Icons.link_rounded,
                  tooltip: context.l10n.copyInviteLink,
                  onPressed: onInvite,
                ),
              if (showStop)
                quiet
                    ? AppIconButton(
                        onPressed: callbacks.stopPlayback,
                        icon: Icons.stop_circle_outlined,
                        tooltip: context.l10n.stopPlayback,
                        style: AppIconButtonStyle.ghost,
                      )
                    : AppTooltip(
                        message: context.l10n.stopPlayback,
                        child: AppActionButton(
                          onPressed: callbacks.stopPlayback,
                          icon: Icons.stop_circle_outlined,
                          label: context.l10n.stop,
                          style: AppActionButtonStyle.text,
                          foregroundColor: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
              if (state.hasCurrentUser)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: quiet
                      ? AppIconButton(
                          onPressed: callbacks.openRoomSettings,
                          icon: state.canManageRoom
                              ? Icons.tune_rounded
                              : Icons.lock_outline_rounded,
                          tooltip: context.l10n.roomSettings,
                        )
                      : AppTooltip(
                          message: context.l10n.roomSettings,
                          child: AppActionButton(
                            onPressed: callbacks.openRoomSettings,
                            icon: state.canManageRoom
                                ? Icons.tune_rounded
                                : Icons.lock_outline_rounded,
                            label: context.l10n.roomSettingsShort,
                            style: AppActionButtonStyle.text,
                          ),
                        ),
                ),
              if (split)
                Semantics(
                  expanded: !hidden,
                  child: _withUnread(
                    child: Listener(
                      onPointerDown: (_) {
                        if (!hidden) {
                          _restoreFocus =
                              _panelFocus.hasFocus &&
                                  !_panelFocus.hasPrimaryFocus
                              ? FocusManager.instance.primaryFocus
                              : null;
                        }
                      },
                      onPointerCancel: (_) {
                        if (!hidden) _restoreFocus = null;
                      },
                      child: AppIconButton(
                        key: const Key('room_panel_toggle'),
                        focusNode: _toggleFocus,
                        icon: hidden
                            ? Icons.view_sidebar_outlined
                            : Icons.view_sidebar_rounded,
                        tooltip: [
                          context.l10n.roomCollaboration,
                          toggleLabel,
                          if (unread > 0) context.l10n.unreadCount(unread),
                        ].join(' · '),
                        onPressed: _toggleSidebar,
                      ),
                    ),
                  ),
                )
              else if (shortLandscape)
                _landscapeNavigation(),
              SizedBox(width: compactChrome ? 4 : gutter),
            ],
          ),
          body: AppSafeArea(
            top: false,
            minimum: EdgeInsets.fromLTRB(gutter, 0, gutter, gutter),
            child: LayoutBuilder(
              builder: (context, bounds) {
                final gap = hidden ? 0.0 : gutter;
                const basePanelHeight = 420.0;
                // An inline video leaves 316 logical pixels on a 320×568
                // phone. Keep the message field on that first screen.
                final compactPanel =
                    phone &&
                    !shortLandscape &&
                    width >= 300 &&
                    state.compactChat &&
                    state.hasCurrentPlayback &&
                    textScale <= 1.15 &&
                    keyboard == 0;
                final minPanelHeight =
                    (compactPanel ? 308.0 : basePanelHeight) +
                    (textScale - 1).clamp(0.0, 2.0) * 120 +
                    keyboard;
                // Let the idle cover yield space to the playlist on small
                // phones. A playing video retains its usual aspect ratio.
                final compactCover =
                    phone && !shortLandscape && !state.hasCurrentPlayback;
                final videoHeight = math.min(
                  bounds.maxWidth * 9 / 16,
                  compactCover
                      ? math.max(
                          112.0,
                          bounds.maxHeight + keyboard - basePanelHeight,
                        )
                      : math.max(
                          160.0,
                          bounds.maxHeight * (shortLandscape ? 1.0 : 0.56),
                        ),
                );
                final panelHeight = math.max(
                  minPanelHeight,
                  bounds.maxHeight - videoHeight - gap,
                );
                // Keep the player and chat mounted when crossing the breakpoint
                // or scrolling the video out of view to type on a short screen.
                return AppSingleChildScrollView(
                  key: _viewport,
                  controller: _scroll,
                  child: SizedBox(
                    height: split
                        ? math.max(bounds.maxHeight, minPanelHeight)
                        : videoHeight + gap + panelHeight,
                    child: Flex(
                      direction: split ? Axis.horizontal : Axis.vertical,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          key: _stage,
                          // Keep the player subtree separate. On web, reordering
                          // its controls among the chat nodes can blur the editor.
                          child: Semantics(
                            container: true,
                            explicitChildNodes: true,
                            child: widget.primary,
                          ),
                        ),
                        SizedBox(width: gap, height: gap),
                        Visibility(
                          visible: !hidden,
                          maintainState: true,
                          child: SizedBox(
                            key: _panel,
                            width: split ? sidebarWidth : null,
                            height: split ? null : panelHeight,
                            child:
                                NotificationListener<
                                  SizeChangedLayoutNotification
                                >(
                                  onNotification: (_) {
                                    _checkPanelAfterLayout();
                                    return false;
                                  },
                                  child: FocusScope(
                                    node: _panelFocus,
                                    child: widget.secondary,
                                  ),
                                ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
