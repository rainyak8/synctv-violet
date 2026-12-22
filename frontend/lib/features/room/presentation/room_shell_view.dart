import 'package:flutter/material.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/theme/app_responsive.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/core/presentation/widgets/app_responsive_layout.dart';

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

class RoomShellView extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final textScale = MediaQuery.textScalerOf(context).scale(16) / 16;
    final availableWidth = MediaQuery.sizeOf(context).width / textScale;
    final compactChrome = availableWidth < 560;
    final stackLatency = availableWidth < 360;
    final phone = AppBreakpoints.isCompact(context);
    final roomTitle = AppTooltip(
      message: state.roomName,
      excludeFromSemantics: true,
      child: Text(
        state.roomName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.titleLarge?.copyWith(
          fontSize: compactChrome ? 17 : 20,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
    return AppScaffold(
      resizeToAvoidBottomInset: true,
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppPageBar(
        toolbarHeight: stackLatency ? 76 : (compactChrome ? 52 : 60),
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
                  latencyBadge(true),
                ],
              )
            : roomTitle,
        backgroundColor: theme.appBarTheme.backgroundColor,
        actions: [
          if (!stackLatency)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: latencyBadge(compactChrome),
            ),
          if (state.hasCurrentPlayback && state.canControlPlayback)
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
                      style: AppActionButtonStyle.destructiveSubtle,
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
                      style: AppIconButtonStyle.tonal,
                    )
                  : AppTooltip(
                      message: context.l10n.roomSettings,
                      child: AppActionButton(
                        onPressed: callbacks.openRoomSettings,
                        icon: state.canManageRoom
                            ? Icons.tune_rounded
                            : Icons.lock_outline_rounded,
                        label: context.l10n.roomSettingsShort,
                        style: AppActionButtonStyle.tonal,
                      ),
                    ),
            ),
          SizedBox(width: compactChrome ? 4 : 16),
        ],
      ),
      body: Padding(
        padding: phone
            ? const EdgeInsets.only(bottom: 8)
            : AppMetrics.pagePadding(context).copyWith(top: 8),
        child: AppAdaptiveSplitView(
          minPrimaryWidth: MediaQuery.sizeOf(context).height >= 640 ? 620 : 680,
          minSecondaryWidth: 320,
          maxSecondaryWidth: 420,
          spacing: phone ? 10 : 16,
          primary: primary,
          secondary: Padding(
            padding: EdgeInsets.symmetric(horizontal: phone ? 8 : 0),
            child: secondary,
          ),
          collapsedPrimaryAspectRatio: 16 / 9,
          collapsedSecondaryMinHeight: 520,
        ),
      ),
    );
  }
}
