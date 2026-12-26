import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:synctv_app/l10n/l10n.dart';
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
  });

  final String roomName;
  final bool hasCurrentPlayback;
  final bool canControlPlayback;
  final bool hasCurrentUser;
  final bool canManageRoom;
}

@immutable
class RoomShellCallbacks {
  const RoomShellCallbacks({
    required this.back,
    required this.stopPlayback,
    required this.openRoomSettings,
  });

  final VoidCallback back;
  final VoidCallback stopPlayback;
  final VoidCallback openRoomSettings;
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
  final _scroll = ScrollController();
  final _stage = GlobalKey();
  final _panel = GlobalKey();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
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
      return AppIconButton(
        icon: atPanel
            ? Icons.keyboard_arrow_up_rounded
            : Icons.keyboard_arrow_down_rounded,
        tooltip: atPanel ? context.l10n.video : context.l10n.roomCollaboration,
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
    final gutter = phone ? 0.0 : (size.width >= 1200 ? 16.0 : 12.0);
    final width =
        size.width - math.max(gutter, safe.left) - math.max(gutter, safe.right);
    final short = size.height - safe.vertical < 500;
    final shortLandscape =
        short &&
        size.width > size.height &&
        size.width - safe.horizontal >= 480;
    final sidebarWidth = (size.width * 0.27).clamp(320.0, 400.0);
    final split =
        !short &&
        size.width > size.height &&
        width >= 560 + gutter + sidebarWidth;
    final hidden = split && _sidebarHidden;
    final material = MaterialLocalizations.of(context);
    final toggleLabel = hidden
        ? material.collapsedIconTapHint
        : material.expandedIconTapHint;
    final roomTitle = AppTooltip(
      message: state.roomName,
      excludeFromSemantics: true,
      child: Text(
        state.roomName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.titleLarge?.copyWith(
          fontSize: compactChrome ? 18 : 22,
          fontWeight: FontWeight.w800,
          height: 1.2,
        ),
      ),
    );
    return AppBarTheme(
      data: theme.appBarTheme.copyWith(titleSpacing: compactChrome ? 4 : 12),
      child: AppScaffold(
        resizeToAvoidBottomInset: true,
        backgroundColor: background,
        appBar: AppPageBar(
          toolbarHeight: stackLatency
              ? 72 + (textScale - 1).clamp(0.0, 2.0) * 42
              : (compactChrome ? 52 : 60),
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
                    const VioletMark(width: 24),
                    const SizedBox(width: 12),
                    Expanded(child: roomTitle),
                  ],
                ),
          backgroundColor: background,
          actions: [
            if (!stackLatency)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: widget.latencyBadge(compactChrome),
              ),
            if (showStop)
              compactChrome
                  ? AppIconButton(
                      onPressed: callbacks.stopPlayback,
                      icon: Icons.stop_circle_outlined,
                      tooltip: context.l10n.stopPlayback,
                      style: AppIconButtonStyle.destructiveSubtle,
                    )
                  : AppTooltip(
                      message: context.l10n.stopPlayback,
                      child: AppActionButton(
                        onPressed: callbacks.stopPlayback,
                        icon: Icons.stop_circle_outlined,
                        label: context.l10n.stop,
                        style: AppActionButtonStyle.text,
                        foregroundColor: theme.colorScheme.error,
                      ),
                    ),
            if (state.hasCurrentUser)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: compactChrome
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
                child: AppIconButton(
                  icon: hidden
                      ? Icons.view_sidebar_outlined
                      : Icons.view_sidebar_rounded,
                  tooltip: '${context.l10n.roomCollaboration} · $toggleLabel',
                  onPressed: () => setState(() => _sidebarHidden = !hidden),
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
              final minPanelHeight =
                  basePanelHeight +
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
                controller: _scroll,
                child: SizedBox(
                  height: split
                      ? math.max(bounds.maxHeight, minPanelHeight)
                      : videoHeight + gap + panelHeight,
                  child: Flex(
                    direction: split ? Axis.horizontal : Axis.vertical,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(key: _stage, child: widget.primary),
                      SizedBox(width: gap, height: gap),
                      Visibility(
                        visible: !hidden,
                        maintainState: true,
                        child: SizedBox(
                          key: _panel,
                          width: split ? sidebarWidth : null,
                          height: split ? null : panelHeight,
                          child: widget.secondary,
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
    );
  }
}
