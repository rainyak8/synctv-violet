import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:canvas_danmaku/models/danmaku_option.dart';
import 'package:synctv_app/core/presentation/notifications/app_notifications.dart';
import 'package:synctv_app/core/time/synced_clock.dart';
import 'package:video_player/video_player.dart';
import 'package:synctv_video_player_media_kit/synctv_video_player_media_kit.dart'
    show
        BrowserOriginalRuntime,
        EmbeddedSubtitleController,
        VideoOutputController,
        VideoSharpeningController;
import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:synctv_app/features/media_playback/viewer_quality.dart';
import 'package:synctv_app/features/media_playback/video_output_label.dart';
import 'package:synctv_app/features/room/application/danmaku_stream_controller.dart';
import 'package:synctv_app/features/room/application/subtitle_source.dart';
import 'package:synctv_app/features/room/application/subtitle_selection_controller.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/features/room/presentation/widgets/danmaku_overlay.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/features/room/domain/danmaku_model.dart';
import 'package:synctv_app/features/room/domain/playback_resource_localizer.dart';
import 'package:synctv_app/features/room/domain/media_document_parsing.dart';
import 'package:synctv_app/core/network/resource_url_resolver.dart';
import 'package:synctv_app/features/room/application/player_volume_preferences_controller.dart';
import 'package:synctv_app/features/room/application/browser_autoplay_controller.dart';
import 'package:synctv_app/features/room/application/playback_overlay_preferences_controller.dart';
import 'package:synctv_app/features/media_p2p/application/p2p_media_preferences_controller.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/room/presentation/widgets/playback_context_menu.dart';
import 'package:synctv_app/features/room/presentation/widgets/playback_diagnostics.dart';
import 'package:synctv_app/features/room/presentation/widgets/player_control_popup_style.dart';
import 'package:synctv_app/theme/app_colors.dart';

typedef ViewerQualityControl = ({
  ViewerQuality selected,
  ValueChanged<ViewerQuality> onSelected,
});

String _qualityLabel(BuildContext context, ViewerQuality quality) {
  final zh = Localizations.localeOf(context).languageCode == 'zh';
  return switch (quality) {
    ViewerQuality.original => zh ? '原画' : 'Original',
    ViewerQuality.browserOriginal =>
      zh ? '尝试原画 · 仅本机' : 'Try original · local only',
    ViewerQuality.adaptive => context.l10n.automatic,
    ViewerQuality.smooth => zh ? '流畅 480p' : 'Smooth 480p',
    ViewerQuality.hd => zh ? '高清 720p' : 'HD 720p',
  };
}

class PlayerExtraControl {
  const PlayerExtraControl({
    required this.label,
    required this.icon,
    required this.control,
  });

  final String label;
  final IconData icon;
  final Widget control;
}

/// A released seek can still be positioning the player when a newer room
/// command arrives. Keep the room informed until positioning finishes.
typedef UserSeekSession = ({ValueGetter<bool> isCurrent, VoidCallback finish});

class CustomVideoPlayer extends StatefulWidget {
  final VideoPlayerController controller;
  final String title;
  final DanmakuController? danmakuController;
  final Map<String, dynamic>? subtitles;
  final String playbackResourceIdentity;
  final SubtitleSelectionController? subtitleSelection;
  final PlaybackResourceLocalizer? resolveSubtitleResource;
  final VoidCallback? onSubtitleP2pDeactivated;
  final VoidCallback? onToggleFullScreen;

  /// Opens the fullscreen player route without touching the OS: the player
  /// fills the app's own surface — the browser viewport on web (theater
  /// mode, like bilibili's web fullscreen) or the app window on desktop.
  /// The room screen only provides it on web and desktop builds, so the
  /// mobile player keeps this option in the overflow menu.
  final VoidCallback? onSurfaceFullScreen;

  /// Enters true fullscreen — the browser document on web, the OS window on
  /// desktop; when null the second fullscreen button falls back to
  /// [onToggleFullScreen].
  final VoidCallback? onTrueFullScreen;
  final VoidCallback? onSync;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final ValueListenable<bool>? pictureInPictureActive;
  final ValueChanged<bool>? onPictureInPictureChanged;
  final bool freeModeEnabled;
  final ValueChanged<bool>? onFreeModeChanged;
  final ValueChanged<bool>? onUserPlaybackStateChanged;
  final ValueChanged<Duration>? onUserSeek;
  final ValueChanged<double>? onUserPlaybackSpeedChanged;
  final ValueGetter<bool>? isPlaybackExpectedToBePlaying;
  final ValueGetter<bool>? isPlaybackSourceCurrent;
  final ValueGetter<UserSeekSession>? beginUserSeek;
  final bool canControlPlayback;
  final bool isFullScreen;
  final bool isLive;
  final int? liveStartedAt;
  final Function(String)? onSendDanmaku;
  final IconData? fullScreenIcon;
  final IconData? exitFullScreenIcon;
  final List<PlayerExtraControl> extraBottomControls;
  final Widget? Function(BuildContext context)? diagnosticsBuilder;
  final PlaybackDiagnosticsContext diagnostics;
  final ValueGetter<PlaybackDiagnosticsContext>? diagnosticsProvider;
  final bool loopPlayback;
  final bool shufflePlayback;
  final bool canChangePlayMode;
  final Future<bool> Function(bool enabled)? onLoopPlaybackChanged;
  final Future<bool> Function(bool enabled)? onShufflePlaybackChanged;
  final VoidCallback? onReloadPlayback;
  final VoidCallback? onUseProxy;
  final bool usingOpenListProxy;
  final ViewerQualityControl? viewerQuality;
  final VideoPlayerInteractionMode interactionMode;
  final ResourceUrlResolver resourceUrlResolver;
  final PlayerVolumePreferencesController volumePreferences;
  final BrowserAutoplayController? browserAutoplay;
  final PlaybackOverlayPreferencesController? overlayPreferences;
  final P2pMediaPreferencesController? p2pMediaPreferences;
  final SubtitleSource subtitleSource;

  const CustomVideoPlayer({
    super.key,
    required this.controller,
    required this.title,
    required this.volumePreferences,
    this.browserAutoplay,
    this.overlayPreferences,
    this.p2pMediaPreferences,
    required this.subtitleSource,
    this.danmakuController,
    this.subtitles,
    this.playbackResourceIdentity = '',
    this.subtitleSelection,
    this.resolveSubtitleResource,
    this.onSubtitleP2pDeactivated,
    this.onToggleFullScreen,
    this.onSurfaceFullScreen,
    this.onTrueFullScreen,
    this.onSync,
    this.onPrevious,
    this.onNext,
    this.pictureInPictureActive,
    this.onPictureInPictureChanged,
    this.freeModeEnabled = false,
    this.onFreeModeChanged,
    this.onUserPlaybackStateChanged,
    this.onUserSeek,
    this.onUserPlaybackSpeedChanged,
    this.isPlaybackExpectedToBePlaying,
    this.isPlaybackSourceCurrent,
    this.beginUserSeek,
    this.canControlPlayback = true,
    this.isFullScreen = false,
    this.isLive = false,
    this.liveStartedAt,
    this.onSendDanmaku,
    this.fullScreenIcon,
    this.exitFullScreenIcon,
    this.extraBottomControls = const [],
    this.diagnosticsBuilder,
    this.diagnostics = const PlaybackDiagnosticsContext(),
    this.diagnosticsProvider,
    this.loopPlayback = false,
    this.shufflePlayback = false,
    this.canChangePlayMode = false,
    this.onLoopPlaybackChanged,
    this.onShufflePlaybackChanged,
    this.onReloadPlayback,
    this.onUseProxy,
    this.usingOpenListProxy = false,
    this.viewerQuality,
    this.interactionMode = VideoPlayerInteractionMode.mobile,
    this.resourceUrlResolver = const IdentityResourceUrlResolver(),
  });

  @override
  State<CustomVideoPlayer> createState() => _CustomVideoPlayerState();
}

class PlaybackNavigationControls extends StatelessWidget {
  const PlaybackNavigationControls({
    super.key,
    required this.previousTooltip,
    required this.nextTooltip,
    this.onPrevious,
    this.onNext,
    this.center,
    this.iconSize = 20,
    this.gap = 8,
    this.buttonSize = 40,
  });

  final String previousTooltip;
  final String nextTooltip;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final Widget? center;
  final double iconSize;
  final double gap;
  final double buttonSize;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _PlayerIconButton(
          key: const Key('playback_previous_button'),
          icon: Icons.skip_previous_rounded,
          tooltip: previousTooltip,
          onPressed: onPrevious,
          constraints: BoxConstraints.tightFor(
            width: buttonSize,
            height: buttonSize,
          ),
          iconSize: iconSize,
        ),
        SizedBox(width: gap),
        if (center != null) ...[center!, SizedBox(width: gap)],
        _PlayerIconButton(
          key: const Key('playback_next_button'),
          icon: Icons.skip_next_rounded,
          tooltip: nextTooltip,
          onPressed: onNext,
          constraints: BoxConstraints.tightFor(
            width: buttonSize,
            height: buttonSize,
          ),
          iconSize: iconSize,
        ),
      ],
    );
  }
}

class PictureInPictureControl extends StatelessWidget {
  const PictureInPictureControl({
    super.key,
    required this.tooltip,
    required this.onPressed,
    this.iconSize = 20,
  });

  final String tooltip;
  final VoidCallback onPressed;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    return _PlayerIconButton(
      key: const Key('picture_in_picture_button'),
      icon: Icons.picture_in_picture_alt_rounded,
      tooltip: tooltip,
      onPressed: onPressed,
      constraints: const BoxConstraints.tightFor(width: 40, height: 40),
      iconSize: iconSize,
    );
  }
}

class _PlayerIconButton extends StatelessWidget {
  const _PlayerIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.iconSize = 20,
    this.constraints = const BoxConstraints.tightFor(width: 40, height: 40),
    this.padding = EdgeInsets.zero,
    this.selected = false,
    this.showTooltip = true,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final double iconSize;
  final BoxConstraints? constraints;
  final EdgeInsetsGeometry padding;
  final bool selected;
  final bool showTooltip;

  @override
  Widget build(BuildContext context) {
    // Keep the native button's focus and tap semantics with its single label.
    Widget button = MergeSemantics(
      child: Semantics(
        label: tooltip,
        child: IconButton(
          onPressed: onPressed,
          padding: padding,
          constraints: const BoxConstraints(),
          icon: Icon(icon),
          style:
              IconButton.styleFrom(
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                foregroundColor: Colors.white,
                disabledForegroundColor: Colors.white60,
                shape: const CircleBorder(),
                backgroundColor: selected
                    ? Colors.white.withValues(alpha: 0.16)
                    : Colors.transparent,
                hoverColor: Colors.white.withValues(alpha: 0.16),
                focusColor: Colors.white30,
                highlightColor: Colors.white24,
              ).copyWith(
                side: WidgetStateProperty.resolveWith(
                  (states) => states.contains(WidgetState.focused)
                      ? const BorderSide(color: Colors.white, width: 2)
                      : BorderSide.none,
                ),
              ),
          iconSize: iconSize,
        ),
      ),
    );
    if (constraints != null) {
      button = ConstrainedBox(constraints: constraints!, child: button);
    }
    return showTooltip
        ? AppTooltip(
            message: tooltip,
            excludeFromSemantics: true,
            child: button,
          )
        : button;
  }
}

class _PlayerControlsPopupEntry extends PopupMenuEntry<bool> {
  const _PlayerControlsPopupEntry({
    super.key,
    required this.entryHeight,
    required this.child,
  });

  final double entryHeight;
  final Widget child;

  @override
  double get height => entryHeight;

  @override
  bool represents(bool? value) => false;

  @override
  State<_PlayerControlsPopupEntry> createState() =>
      _PlayerControlsPopupEntryState();
}

class _PlayerControlsPopupEntryState extends State<_PlayerControlsPopupEntry> {
  @override
  Widget build(BuildContext context) => widget.child;
}

class _PlayerOverflowSwitchRow extends StatelessWidget {
  const _PlayerOverflowSwitchRow({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final IconData icon;
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final switchTheme = SwitchTheme.of(context).copyWith(
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      thumbColor: WidgetStatePropertyAll(
        value ? const Color(0xFF11131B) : Colors.white70,
      ),
      trackColor: WidgetStatePropertyAll(
        value ? AppColors.playerAccentSoft : Colors.white24,
      ),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    );
    return MergeSemantics(
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: () => onChanged(!value),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 18, color: Colors.white),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
              Theme(
                data: Theme.of(context).copyWith(switchTheme: switchTheme),
                child: Switch(
                  value: value,
                  onChanged: onChanged,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PlayerOverflowActionRow extends StatelessWidget {
  const _PlayerOverflowActionRow({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.trailing,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final row = Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              Icon(icon, size: 18, color: Colors.white),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
              if (trailing != null)
                Flexible(fit: FlexFit.loose, child: trailing!),
            ],
          ),
        ),
      ),
    );
    if (trailing != null) return row;
    // Keep the InkWell's live focus and tap state with the visible label.
    return MergeSemantics(
      child: Semantics(button: true, enabled: onPressed != null, child: row),
    );
  }
}

class _PlayerSubtitleSelectionRow extends StatelessWidget {
  const _PlayerSubtitleSelectionRow({
    required this.label,
    required this.selected,
    required this.icon,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final foreground = selected
        ? Colors.white
        : Colors.white.withValues(alpha: 0.9);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        onTap: onPressed,
        child: ExcludeSemantics(
          child: Material(
            color: selected ? const Color(0xFF30304A) : const Color(0xFF25252F),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
              side: BorderSide(
                color: selected
                    ? AppColors.playerAccentSoft
                    : Colors.white.withValues(alpha: 0.08),
                width: selected ? 1.2 : 1,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onPressed,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Icon(icon, color: foreground, size: 20),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: foreground,
                          fontSize: 14,
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 160),
                      child: selected
                          ? const Icon(
                              Icons.check_circle_rounded,
                              key: ValueKey('selected'),
                              color: AppColors.playerAccentSoft,
                              size: 20,
                            )
                          : const SizedBox(
                              key: ValueKey('unselected'),
                              width: 20,
                              height: 20,
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

@immutable
class PictureInPicturePlaybackChoice {
  const PictureInPicturePlaybackChoice({
    required this.value,
    required this.groupLabel,
    required this.label,
    required this.selected,
  });

  final String value;
  final String groupLabel;
  final String label;
  final bool selected;
}

class PictureInPicturePlaybackOptionsControl extends StatelessWidget {
  const PictureInPicturePlaybackOptionsControl({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.buttonKey,
    required this.optionKeyPrefix,
    required this.choices,
    required this.onSelected,
  });

  final String tooltip;
  final IconData icon;
  final Key buttonKey;
  final String optionKeyPrefix;
  final List<PictureInPicturePlaybackChoice> choices;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    return Builder(
      builder: (anchorContext) => Semantics(
        button: true,
        label: tooltip,
        onTap: () => unawaited(_openMenu(anchorContext)),
        child: AppTooltip(
          message: tooltip,
          child: ExcludeSemantics(
            child: GestureDetector(
              key: buttonKey,
              behavior: HitTestBehavior.opaque,
              onTap: () => unawaited(_openMenu(anchorContext)),
              child: SizedBox.square(
                dimension: 30,
                child: Icon(icon, color: Colors.white, size: 18),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openMenu(BuildContext anchorContext) async {
    final renderBox = anchorContext.findRenderObject() as RenderBox?;
    final overlay =
        Navigator.of(
              anchorContext,
              rootNavigator: true,
            ).overlay?.context.findRenderObject()
            as RenderBox?;
    if (renderBox == null || overlay == null || !renderBox.hasSize) return;
    final topLeft = renderBox.localToGlobal(Offset.zero, ancestor: overlay);
    final bottomRight = renderBox.localToGlobal(
      renderBox.size.bottomRight(Offset.zero),
      ancestor: overlay,
    );
    final items = _buildChoices();
    final menuHeight =
        16.0 + items.fold<double>(0, (height, item) => height + item.height);
    final menuTop = (topLeft.dy - menuHeight - 8)
        .clamp(8.0, max(8.0, overlay.size.height - menuHeight - 8))
        .toDouble();
    final selected = await showMenu<String>(
      context: anchorContext,
      useRootNavigator: true,
      popUpAnimationStyle: playerControlPopupAnimationStyle,
      color: AppColors.playerScrim,
      position: RelativeRect.fromLTRB(
        topLeft.dx,
        menuTop,
        overlay.size.width - bottomRight.dx,
        overlay.size.height - bottomRight.dy + 8,
      ),
      items: items,
    );
    if (selected != null) onSelected(selected);
  }

  List<PopupMenuEntry<String>> _buildChoices() {
    final children = <PopupMenuEntry<String>>[];
    String? previousGroup;
    for (final choice in choices) {
      if (choice.groupLabel != previousGroup) {
        previousGroup = choice.groupLabel;
        children.add(
          PopupMenuItem<String>(
            enabled: false,
            height: 28,
            child: Text(
              choice.groupLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        );
      }
      children.add(
        PopupMenuItem<String>(
          key: ValueKey('${optionKeyPrefix}_${choice.value}'),
          value: choice.value,
          height: 36,
          child: Row(
            children: [
              Icon(
                choice.selected
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_unchecked_rounded,
                size: 16,
                color: choice.selected
                    ? AppColors.successOverlay
                    : Colors.white70,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  choice.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                ),
              ),
            ],
          ),
        ),
      );
    }
    return children;
  }
}

class PictureInPicturePlaybackSurface extends StatefulWidget {
  const PictureInPicturePlaybackSurface({
    super.key,
    required this.controller,
    required this.danmakuController,
    this.overlayPreferences,
    required this.emptyState,
    this.playbackResourceIdentity = '',
    this.exitTooltip,
    this.volumeTooltip,
    this.playbackOptionsControls = const [],
    this.diagnostics,
    this.isLive = false,
    this.liveStartedAt,
    this.canControlPlayback = false,
    this.onPlaybackStateChanged,
    this.onPlaybackSpeedChanged,
    this.onSeek,
    this.isPlaybackExpectedToBePlaying,
    this.isPlaybackSourceCurrent,
    this.beginUserSeek,
    this.onSync,
    this.onPrevious,
    this.onNext,
    this.onDragStart,
    this.onExit,
    this.browserAutoplay,
  });

  final VideoPlayerController? controller;
  final DanmakuController danmakuController;
  final PlaybackOverlayPreferencesController? overlayPreferences;
  final Widget emptyState;
  final String playbackResourceIdentity;
  final String? exitTooltip;
  final String? volumeTooltip;
  final List<Widget> playbackOptionsControls;
  final Widget? diagnostics;
  final bool isLive;
  final int? liveStartedAt;
  final bool canControlPlayback;
  final ValueChanged<bool>? onPlaybackStateChanged;
  final ValueChanged<double>? onPlaybackSpeedChanged;
  final ValueChanged<Duration>? onSeek;
  final ValueGetter<bool>? isPlaybackExpectedToBePlaying;
  final ValueGetter<bool>? isPlaybackSourceCurrent;
  final ValueGetter<UserSeekSession>? beginUserSeek;
  final VoidCallback? onSync;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final VoidCallback? onDragStart;
  final VoidCallback? onExit;
  final BrowserAutoplayController? browserAutoplay;

  @override
  State<PictureInPicturePlaybackSurface> createState() =>
      _PictureInPicturePlaybackSurfaceState();
}

class _PictureInPicturePlaybackSurfaceState
    extends State<PictureInPicturePlaybackSurface> {
  bool _showControls = false;
  double? _pendingSeekSeconds;
  int _seekGeneration = 0;
  int _playGeneration = 0;
  int _speedGeneration = 0;
  late PlaybackOverlayPreferenceValues _overlayStyle;

  @override
  void initState() {
    super.initState();
    _overlayStyle =
        widget.overlayPreferences?.value ??
        const PlaybackOverlayPreferenceValues();
    widget.overlayPreferences?.addListener(_onOverlayPreferencesChanged);
    widget.browserAutoplay?.addListener(_onBrowserAutoplayChanged);
  }

  void _onBrowserAutoplayChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _restoreAutoplayAudio() async {
    final controller = widget.controller;
    if (controller == null) return;
    try {
      await widget.browserAutoplay?.restoreForUserInteraction(controller);
    } on Object catch (error) {
      debugPrint('Restore browser autoplay audio failed: $error');
    }
  }

  void _onOverlayPreferencesChanged() {
    if (!mounted || widget.overlayPreferences == null) return;
    setState(() => _overlayStyle = widget.overlayPreferences!.value);
  }

  Future<void> _setVolume(double volume) async {
    final controller = widget.controller;
    if (controller == null || !controller.value.isInitialized) return;
    await controller.setVolume(volume);
  }

  Future<void> _setPlaybackSpeed(double speed) async {
    final controller = widget.controller;
    if (!widget.canControlPlayback ||
        controller == null ||
        !controller.value.isInitialized) {
      return;
    }
    final request = ++_speedGeneration;
    await controller.setPlaybackSpeed(speed);
    if (!mounted || request != _speedGeneration) return;
    widget.onPlaybackSpeedChanged?.call(speed);
  }

  @override
  void didUpdateWidget(PictureInPicturePlaybackSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.controller, oldWidget.controller) ||
        oldWidget.isPlaybackSourceCurrent?.call() == false ||
        widget.playbackResourceIdentity != oldWidget.playbackResourceIdentity ||
        widget.isLive != oldWidget.isLive ||
        widget.canControlPlayback != oldWidget.canControlPlayback) {
      _seekGeneration++;
      _playGeneration++;
      _speedGeneration++;
      _pendingSeekSeconds = null;
    }
    if (widget.overlayPreferences != oldWidget.overlayPreferences) {
      oldWidget.overlayPreferences?.removeListener(
        _onOverlayPreferencesChanged,
      );
      widget.overlayPreferences?.addListener(_onOverlayPreferencesChanged);
      _overlayStyle =
          widget.overlayPreferences?.value ??
          const PlaybackOverlayPreferenceValues();
    }
    if (widget.browserAutoplay != oldWidget.browserAutoplay) {
      oldWidget.browserAutoplay?.removeListener(_onBrowserAutoplayChanged);
      widget.browserAutoplay?.addListener(_onBrowserAutoplayChanged);
    }
  }

  @override
  void dispose() {
    widget.overlayPreferences?.removeListener(_onOverlayPreferencesChanged);
    widget.browserAutoplay?.removeListener(_onBrowserAutoplayChanged);
    super.dispose();
  }

  Future<void> _togglePlayback() async {
    final controller = widget.controller;
    if (!widget.canControlPlayback ||
        controller == null ||
        !controller.value.isInitialized) {
      return;
    }
    final request = ++_playGeneration;
    bool current() => mounted && request == _playGeneration;
    final nextIsPlaying = !controller.value.isPlaying;
    if (nextIsPlaying) {
      await resumeVideoPlayback(
        controller,
        isLive: widget.isLive,
        browserAutoplay: widget.browserAutoplay,
        isCurrent: current,
      );
    } else {
      await controller.pause();
    }
    if (current()) widget.onPlaybackStateChanged?.call(nextIsPlaying);
  }

  Future<void> _commitSeek(double seconds) async {
    final controller = widget.controller;
    if (_pendingSeekSeconds == null ||
        widget.isPlaybackSourceCurrent?.call() == false ||
        !widget.canControlPlayback ||
        widget.isLive ||
        controller == null ||
        !controller.value.isInitialized) {
      return;
    }
    final target = Duration(milliseconds: (seconds * 1000).round());
    final request = ++_seekGeneration;
    final session = widget.beginUserSeek?.call();
    bool current() =>
        mounted &&
        request == _seekGeneration &&
        session?.isCurrent() != false &&
        widget.isPlaybackSourceCurrent?.call() != false;
    var report = false;
    try {
      await seekVideoPlayback(
        controller,
        position: target,
        expectedToBePlaying:
            widget.isPlaybackExpectedToBePlaying?.call() ??
            controller.value.isPlaying,
        browserAutoplay: widget.browserAutoplay,
        isCurrent: current,
      );
      report = current();
    } catch (error) {
      if (mounted && current()) {
        _showSeekFailure(context, error);
      }
      return;
    } finally {
      session?.finish();
      if (mounted && request == _seekGeneration) {
        setState(() => _pendingSeekSeconds = null);
      }
    }
    if (report) widget.onSeek?.call(target);
  }

  Widget _buildTransportButton({
    required Key key,
    required IconData icon,
    required String tooltip,
    required VoidCallback? onPressed,
  }) {
    return _PlayerIconButton(
      key: key,
      onPressed: onPressed,
      tooltip: tooltip,
      icon: icon,
      iconSize: 18,
      constraints: const BoxConstraints.tightFor(width: 30, height: 30),
    );
  }

  RelativeRect? _controlMenuPosition(
    BuildContext anchorContext, {
    required double menuWidth,
    required double menuHeight,
  }) {
    final renderBox = anchorContext.findRenderObject() as RenderBox?;
    final overlayBox =
        Navigator.of(
              context,
              rootNavigator: true,
            ).overlay?.context.findRenderObject()
            as RenderBox?;
    if (renderBox == null || overlayBox == null || !renderBox.hasSize) {
      return null;
    }
    final topLeft = renderBox.localToGlobal(Offset.zero, ancestor: overlayBox);
    final left = (topLeft.dx + (renderBox.size.width - menuWidth) / 2)
        .clamp(8.0, max(8.0, overlayBox.size.width - menuWidth - 8))
        .toDouble();
    final top = (topLeft.dy - menuHeight - 4)
        .clamp(8.0, max(8.0, overlayBox.size.height - menuHeight - 8))
        .toDouble();
    return RelativeRect.fromLTRB(
      left,
      top,
      overlayBox.size.width - left - menuWidth,
      overlayBox.size.height - topLeft.dy + 4,
    );
  }

  Future<void> _openVolumeMenu(BuildContext anchorContext) async {
    const menuWidth = 54.0;
    const menuHeight = 112.0;
    final position = _controlMenuPosition(
      anchorContext,
      menuWidth: menuWidth,
      menuHeight: menuHeight,
    );
    final controller = widget.controller;
    if (position == null || controller == null) return;
    await showMenu<bool>(
      context: context,
      useRootNavigator: true,
      popUpAnimationStyle: playerControlPopupAnimationStyle,
      color: AppColors.playerScrim,
      constraints: const BoxConstraints.tightFor(width: menuWidth),
      position: position,
      items: [
        _PlayerControlsPopupEntry(
          entryHeight: menuHeight,
          child: ValueListenableBuilder<VideoPlayerValue>(
            valueListenable: controller,
            builder: (context, value, _) => SizedBox(
              width: menuWidth,
              height: menuHeight,
              child: RotatedBox(
                quarterTurns: 3,
                child: Slider(
                  key: const Key('picture_in_picture_volume_slider'),
                  value: value.volume.clamp(0.0, 1.0),
                  onChanged: (volume) => unawaited(_setVolume(volume)),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _openPlaybackSpeedMenu(
    BuildContext anchorContext,
    double currentSpeed,
  ) async {
    final generation = _speedGeneration;
    const menuWidth = 132.0;
    const menuHeight = 148.0;
    final position = _controlMenuPosition(
      anchorContext,
      menuWidth: menuWidth,
      menuHeight: menuHeight,
    );
    if (position == null) return;
    await showMenu<bool>(
      context: context,
      useRootNavigator: true,
      popUpAnimationStyle: playerControlPopupAnimationStyle,
      color: AppColors.playerScrim,
      constraints: const BoxConstraints.tightFor(width: menuWidth),
      position: position,
      items: [
        _PlayerControlsPopupEntry(
          entryHeight: menuHeight,
          child: SizedBox(
            width: menuWidth,
            height: menuHeight,
            child: ScrollConfiguration(
              behavior: ScrollConfiguration.of(context)
                  .copyWith(scrollbars: false),
              child: ListView.builder(
                key: const Key('picture_in_picture_speed_options_list'),
                padding: const EdgeInsets.symmetric(vertical: 4),
                itemExtent: 36,
                itemCount: playerPlaybackSpeedOptions.length,
                itemBuilder: (context, index) {
                  final speed = playerPlaybackSpeedOptions[index];
                  final selected = (currentSpeed - speed).abs() < 0.001;
                  return InkWell(
                    key: ValueKey('picture_in_picture_speed_option_$speed'),
                    onTap: () {
                      Navigator.of(context).pop();
                      if (!mounted || generation != _speedGeneration) return;
                      unawaited(_setPlaybackSpeed(speed));
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Row(
                        children: [
                          Icon(
                            selected
                                ? Icons.radio_button_checked_rounded
                                : Icons.radio_button_unchecked_rounded,
                            size: 16,
                            color: selected
                                ? AppColors.successOverlay
                                : Colors.white70,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${speed.toStringAsFixed(speed == speed.roundToDouble() ? 0 : 2)}x',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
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
      ],
    );
  }

  Widget _buildTransportControls(VideoPlayerValue? value) {
    final duration = value?.duration ?? Duration.zero;
    final position = value?.position ?? Duration.zero;
    final displayPosition = widget.isLive
        ? livePlaybackPosition(
            playerPosition: position,
            liveStartedAt: widget.liveStartedAt,
          )
        : position;
    final maxSeconds = duration.inMilliseconds / 1000.0;
    final positionSeconds = position.inMilliseconds / 1000.0;
    final sliderValue = (_pendingSeekSeconds ?? positionSeconds).clamp(
      0.0,
      maxSeconds > 0 ? maxSeconds : 1.0,
    );
    final canSeek =
        widget.canControlPlayback &&
        !widget.isLive &&
        value != null &&
        maxSeconds > 0;
    final canToggle = widget.canControlPlayback && value != null;

    return Material(
      color: Colors.black.withValues(alpha: 0.72),
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!widget.isLive && value != null)
              SizedBox(
                height: 18,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 5,
                      disabledThumbRadius: 4,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 10,
                    ),
                  ),
                  child: Slider(
                    key: const Key('picture_in_picture_progress_slider'),
                    value: sliderValue,
                    max: maxSeconds > 0 ? maxSeconds : 1,
                    onChangeStart: canSeek
                        ? (seconds) {
                            _seekGeneration++;
                            setState(() => _pendingSeekSeconds = seconds);
                          }
                        : null,
                    onChanged: canSeek
                        ? (seconds) {
                            if (_pendingSeekSeconds != null) {
                              setState(() => _pendingSeekSeconds = seconds);
                            }
                          }
                        : null,
                    onChangeEnd: canSeek
                        ? (seconds) => unawaited(_commitSeek(seconds))
                        : null,
                    semanticFormatterCallback: (seconds) =>
                        formatPlayerDuration(
                          Duration(seconds: seconds.round()),
                        ),
                  ),
                ),
              ),
            Row(
              mainAxisSize: MainAxisSize.max,
              children: [
                if (widget.onPrevious != null)
                  _buildTransportButton(
                    key: const Key('picture_in_picture_previous_button'),
                    icon: Icons.skip_previous_rounded,
                    tooltip: context.l10n.previousVideo,
                    onPressed: widget.onPrevious,
                  ),
                _buildTransportButton(
                  key: const Key('picture_in_picture_play_pause_button'),
                  icon: value?.isPlaying == true
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                  tooltip: value?.isPlaying == true
                      ? context.l10n.pause
                      : context.l10n.play,
                  onPressed: canToggle
                      ? () => unawaited(_togglePlayback())
                      : null,
                ),
                if (widget.onNext != null)
                  _buildTransportButton(
                    key: const Key('picture_in_picture_next_button'),
                    icon: Icons.skip_next_rounded,
                    tooltip: context.l10n.nextVideo,
                    onPressed: widget.onNext,
                  ),
                if (widget.onSync != null)
                  _buildTransportButton(
                    key: const Key('picture_in_picture_sync_button'),
                    icon: widget.isLive
                        ? Icons.refresh_rounded
                        : Icons.sync_rounded,
                    tooltip: widget.isLive
                        ? context.l10n.reload
                        : context.l10n.sync,
                    onPressed: widget.onSync,
                  ),
                if (value != null)
                  Builder(
                    builder: (anchorContext) => _buildTransportButton(
                      key: const Key('picture_in_picture_volume_button'),
                      icon: value.volume <= 0.01
                          ? Icons.volume_off_rounded
                          : Icons.volume_up_rounded,
                      tooltip: widget.volumeTooltip ?? context.l10n.volume,
                      onPressed: () =>
                          unawaited(_openVolumeMenu(anchorContext)),
                    ),
                  ),
                if (value != null && !widget.isLive)
                  Builder(
                    builder: (anchorContext) => _buildTransportButton(
                      key: const Key(
                        'picture_in_picture_playback_speed_button',
                      ),
                      icon: Icons.speed_rounded,
                      tooltip: context.l10n.playbackSpeedValue(
                        value.playbackSpeed.toStringAsFixed(2),
                      ),
                      onPressed: canToggle
                          ? () => unawaited(
                              _openPlaybackSpeedMenu(
                                anchorContext,
                                value.playbackSpeed,
                              ),
                            )
                          : null,
                    ),
                  ),
                for (
                  var index = 0;
                  index < widget.playbackOptionsControls.length;
                  index++
                )
                  KeyedSubtree(
                    key: ValueKey(
                      'picture_in_picture_playback_options_button_$index',
                    ),
                    child: widget.playbackOptionsControls[index],
                  ),
                const Spacer(),
                if (value != null)
                  Text(
                    playbackPositionLabel(
                          isLive: widget.isLive,
                          position: displayPosition,
                          liveLabel: context.l10n.live,
                        ) +
                        (widget.isLive
                            ? ''
                            : ' / ${formatPlayerDuration(duration)}'),
                    style: const TextStyle(color: Colors.white, fontSize: 10),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final videoController = widget.controller;
    final temporarilyMuted =
        videoController != null &&
        widget.browserAutoplay?.isTemporarilyMuted(videoController) == true;
    return ColoredBox(
      key: const Key('picture_in_picture_surface'),
      color: Colors.black,
      child: MouseRegion(
        onEnter: (_) => setState(() => _showControls = true),
        onExit: (_) => setState(() => _showControls = false),
        child: Stack(
          fit: StackFit.expand,
          children: [
            videoController == null || !videoController.value.isInitialized
                ? widget.emptyState
                : ListenableBuilder(
                    listenable: widget.danmakuController,
                    builder: (context, _) => Stack(
                      fit: StackFit.expand,
                      alignment: Alignment.center,
                      children: [
                        Center(
                          child: AspectRatio(
                            aspectRatio: videoController.value.aspectRatio > 0
                                ? videoController.value.aspectRatio
                                : 16 / 9,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                VideoPlayer(videoController),
                                IgnorePointer(
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      if (_overlayStyle.videoDanmakuEnabled)
                                        DanmakuOverlay(
                                          key: const ValueKey(
                                            'pip_video_danmaku_overlay',
                                          ),
                                          videoController: videoController,
                                          danmakuList:
                                              widget.danmakuController.items,
                                          origin: DanmakuOrigin.video,
                                          option: _danmakuOption(
                                            _overlayStyle.videoDanmakuStyle,
                                          ),
                                        ),
                                      if (_overlayStyle.chatDanmakuEnabled)
                                        DanmakuOverlay(
                                          key: const ValueKey(
                                            'pip_chat_danmaku_overlay',
                                          ),
                                          videoController: videoController,
                                          danmakuList:
                                              widget.danmakuController.items,
                                          origin: DanmakuOrigin.chat,
                                          option: _danmakuOption(
                                            _overlayStyle.chatDanmakuStyle,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                excludeFromSemantics: true,
                onTapDown: (_) => unawaited(_restoreAutoplayAudio()),
                onPanStart: widget.onDragStart == null
                    ? null
                    : (_) => widget.onDragStart?.call(),
                onDoubleTap: widget.onExit,
              ),
            ),
            if (_showControls)
              Positioned(
                left: 8,
                right: 8,
                bottom: 6,
                child: videoController?.value.isInitialized == true
                    ? ValueListenableBuilder<VideoPlayerValue>(
                        valueListenable: videoController!,
                        builder: (context, value, _) =>
                            _buildTransportControls(value),
                      )
                    : _buildTransportControls(null),
              ),
            if (_showControls)
              if (widget.onExit case final onExit?)
                Positioned(
                  top: 8,
                  left: 8,
                  child: Material(
                    color: Colors.black.withValues(alpha: 0.62),
                    shape: const CircleBorder(),
                    child: _PlayerIconButton(
                      key: const Key('picture_in_picture_exit_button'),
                      onPressed: onExit,
                      tooltip:
                          widget.exitTooltip ??
                          context.l10n.exitPictureInPicture,
                      icon: Icons.fullscreen_exit_rounded,
                      iconSize: 19,
                      constraints: const BoxConstraints.tightFor(
                        width: 34,
                        height: 34,
                      ),
                    ),
                  ),
                ),
            if (_showControls && widget.diagnostics != null)
              Positioned(
                top: 8,
                right: 8,
                child: KeyedSubtree(
                  key: const Key('picture_in_picture_diagnostics'),
                  child: widget.diagnostics!,
                ),
              ),
            if (temporarilyMuted)
              Positioned(
                top: 8,
                left: widget.onExit == null ? 8 : 50,
                child: Material(
                  color: Colors.black.withValues(alpha: 0.62),
                  shape: const CircleBorder(),
                  child: _PlayerIconButton(
                    key: const Key('picture_in_picture_autoplay_unmute'),
                    onPressed: () => unawaited(_restoreAutoplayAudio()),
                    tooltip: context.l10n.unmute,
                    icon: Icons.volume_off_rounded,
                    iconSize: 19,
                    constraints: const BoxConstraints.tightFor(
                      width: 34,
                      height: 34,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _PlaybackCue extends StatelessWidget {
  const _PlaybackCue({this.label, this.icon, this.waiting = false});
  final String? label;
  final IconData? icon;
  final bool waiting;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: FittedBox(
      fit: BoxFit.scaleDown,
      child: DecoratedBox(
        key: icon == null ? const Key('playback_buffering') : null,
        decoration: BoxDecoration(
          color: const Color(0xd10c0c0e),
          borderRadius: BorderRadius.circular(label == null ? 24 : 6),
        ),
        child: Padding(
          padding: label == null && !waiting
              ? const EdgeInsets.all(12)
              : const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null)
                Icon(icon, color: Colors.white, size: 20)
              else
                AppLoadingIndicator(
                  size: label == null && !waiting
                      ? AppLoadingSize.md
                      : AppLoadingSize.sm,
                  centered: false,
                  color: AppColors.primaryDark,
                  semanticLabel: waiting
                      ? context.l10n.playerStateBuffering
                      : context.l10n.loadingVideo,
                ),
              if (waiting) ...[
                const SizedBox(width: 8),
                ExcludeSemantics(
                  child: Text(
                    context.l10n.playerStateBuffering,
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                  ),
                ),
              ],
              if (label != null) ...[
                const SizedBox(width: 8),
                if (icon == null) ...[
                  Text(
                    Localizations.localeOf(context).languageCode == 'zh'
                        ? '正在跳转'
                        : 'Seeking',
                    style: const TextStyle(color: Colors.white70, fontSize: 14),
                  ),
                  const SizedBox(width: 7),
                ],
                Text(
                  label!,
                  key: const Key('playback_seek_target'),
                  textDirection: TextDirection.ltr,
                  style: const TextStyle(
                    fontSize: 16,
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                    height: 1.15,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}

/// Early buffering and a completed seek can leave no moving frame to prove
/// a slow original. Only surface the existing local choices in that case.
class _LongWaitAction extends StatefulWidget {
  const _LongWaitAction({required super.key, required this.child});

  final Widget child;

  @override
  State<_LongWaitAction> createState() => _LongWaitActionState();
}

class _LongWaitActionState extends State<_LongWaitAction> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(seconds: 8), () => setState(() {}));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _timer.isActive ? const SizedBox.shrink() : widget.child;
}

enum VideoPlayerInteractionMode { mobile, desktop }

class _PlayerVisualIgnorePointer extends StatelessWidget {
  const _PlayerVisualIgnorePointer({
    super.key,
    required this.ignoring,
    required this.child,
  });

  final bool ignoring;
  final Widget child;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    ignoring: ignoring,
    child: AnimatedOpacity(
      opacity: ignoring ? 0 : 1,
      alwaysIncludeSemantics: true,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Duration(milliseconds: ignoring ? 180 : 110),
      curve: Curves.easeOutCubic,
      child: child,
    ),
  );
}

const playerPlaybackSpeedOptions = <double>[2.0, 1.5, 1.25, 1.0, 0.75, 0.5];

class PlayerControlVisibility {
  const PlayerControlVisibility({
    required this.showTime,
    required this.showFullscreen,
    required this.showVolume,
    required this.showSync,
    required this.showExtraControls,
    required this.showSpeed,
    required this.showVideoDanmaku,
    required this.showChatDanmaku,
    required this.showSubtitles,
    required this.showPictureInPicture,
    required this.showSendDanmaku,
    required this.showSettings,
  });

  factory PlayerControlVisibility.forWidth(
    double width, {
    required bool desktop,
  }) {
    return PlayerControlVisibility(
      showTime: width >= 260,
      showFullscreen: true,
      showVolume: desktop && width >= 460,
      showSync: width >= 520,
      showExtraControls: width >= 600,
      showSpeed: width >= 680,
      showVideoDanmaku: width >= 740,
      showChatDanmaku: false,
      showSubtitles: width >= 860,
      showPictureInPicture: width >= 920,
      showSendDanmaku: width >= 980,
      showSettings: width >= 460,
    );
  }

  final bool showTime;
  final bool showFullscreen;
  final bool showVolume;
  final bool showSync;
  final bool showExtraControls;
  final bool showSpeed;
  final bool showVideoDanmaku;
  final bool showChatDanmaku;
  final bool showSubtitles;
  final bool showPictureInPicture;
  final bool showSendDanmaku;
  final bool showSettings;
}

VideoPlayerInteractionMode videoPlayerInteractionModeForPlatform(
  TargetPlatform platform,
) => switch (platform) {
  TargetPlatform.android ||
  TargetPlatform.iOS => VideoPlayerInteractionMode.mobile,
  _ => VideoPlayerInteractionMode.desktop,
};

/// Maps parsed danmaku records onto the presentation model.
String subtitleDisplayLabel(String key, dynamic value) {
  if (value is Map) {
    final name = value['name']?.toString().trim() ?? '';
    if (name.isNotEmpty) return name;
    final language = value['language']?.toString().trim() ?? '';
    if (language.isNotEmpty) return language;
  }
  return key;
}

String formatPlayerDuration(Duration duration) {
  String twoDigits(int value) => value.toString().padLeft(2, '0');
  final minutes = twoDigits(duration.inMinutes.remainder(60));
  final seconds = twoDigits(duration.inSeconds.remainder(60));
  if (duration.inHours > 0) {
    return '${twoDigits(duration.inHours)}:$minutes:$seconds';
  }
  return '$minutes:$seconds';
}

const _completedPlaybackTolerance = Duration(milliseconds: 500);

bool shouldRestartCompletedPlayback(
  VideoPlayerValue value, {
  required bool isLive,
}) {
  if (isLive ||
      value.duration <= Duration.zero ||
      value.position <= Duration.zero) {
    return false;
  }
  return value.position >= value.duration - _completedPlaybackTolerance;
}

Future<void> resumeVideoPlayback(
  VideoPlayerController controller, {
  required bool isLive,
  BrowserAutoplayController? browserAutoplay,
  bool Function()? isCurrent,
}) async {
  if (shouldRestartCompletedPlayback(controller.value, isLive: isLive)) {
    await controller.seekTo(Duration.zero);
    if (isCurrent?.call() == false) return;
  }
  await browserAutoplay?.restoreForUserInteraction(controller);
  if (isCurrent?.call() == false) return;
  await (browserAutoplay?.play(controller) ?? controller.play());
}

Future<void> seekVideoPlayback(
  VideoPlayerController controller, {
  required Duration position,
  required bool expectedToBePlaying,
  BrowserAutoplayController? browserAutoplay,
  bool Function()? isCurrent,
}) async {
  await controller.seekTo(position);
  if (isCurrent?.call() == false) return;
  if (controller.value.isPlaying == expectedToBePlaying) return;
  if (expectedToBePlaying) {
    await browserAutoplay?.restoreForUserInteraction(controller);
    if (isCurrent?.call() == false) return;
    await (browserAutoplay?.play(controller) ?? controller.play());
  } else {
    await controller.pause();
  }
}

void _showSeekFailure(BuildContext context, Object error) {
  // Native player exceptions may include a signed URL.
  debugPrint('Video seek failed (${error.runtimeType})');
  AppNotifications.showError(
    context,
    context.l10n.operationFailed(context.l10n.playbackProgress),
  );
}

String playbackPositionLabel({
  required bool isLive,
  required Duration position,
  required String liveLabel,
}) {
  final formattedPosition = formatPlayerDuration(position);
  return isLive ? '$liveLabel · $formattedPosition' : formattedPosition;
}

Duration livePlaybackPosition({
  required Duration playerPosition,
  required int? liveStartedAt,
  DateTime? now,
}) {
  if (liveStartedAt == null || liveStartedAt <= 0) return playerPosition;
  final currentTime = now ?? SyncedClock.now();
  final elapsedSeconds =
      currentTime.millisecondsSinceEpoch ~/ 1000 - liveStartedAt;
  return Duration(seconds: elapsedSeconds > 0 ? elapsedSeconds : 0);
}

/// Returns the letterboxed video rectangle used by the player overlays.
Size videoContentSize(Size viewport, {double aspectRatio = 16 / 9}) {
  if (viewport.isEmpty || !aspectRatio.isFinite || aspectRatio <= 0) {
    return Size.zero;
  }
  final width = min(viewport.width, viewport.height * aspectRatio);
  return Size(width, width / aspectRatio);
}

Color subtitleBackgroundColor(double opacity, {int color = 0xFF000000}) {
  final normalized = opacity.isFinite
      ? opacity.clamp(0.0, 1.0).toDouble()
      : 0.0;
  return normalized <= 0
      ? Colors.transparent
      : Color(color).withValues(alpha: normalized);
}

DanmakuOption _danmakuOption(DanmakuOverlayStyle style) => DanmakuOption(
  fontSize: style.fontSize,
  opacity: style.opacity,
  duration: style.duration,
  area: style.area,
  strokeWidth: style.strokeWidth,
  massiveMode: style.massiveMode,
  hideTop: style.hideTop,
  hideBottom: style.hideBottom,
  hideScroll: style.hideScroll,
  safeArea: true,
);

enum _OverlaySettingsSection { subtitle, videoDanmaku, chatDanmaku }

class _CustomVideoPlayerState extends State<CustomVideoPlayer>
    with SingleTickerProviderStateMixin {
  /// Idle delay before the desktop controls hide while the cursor stays
  /// inside the player.
  static const _desktopIdleControlsHideDuration = Duration(seconds: 3);
  double get _timelineHeight => _isDesktopMode ? 36 : 40;
  double get _transportHeight => _isDesktopMode ? 40 : 44;

  /// Delay before the desktop controls hide once the cursor leaves the
  /// player, or right after a menu closes.
  static const _desktopExitedControlsHideDuration = Duration(milliseconds: 900);

  bool get _pictureInPictureActive =>
      widget.pictureInPictureActive?.value ?? false;

  bool _showControls = true;
  bool _showDetailedStatistics = false;
  bool _navigatingControls = false;
  final _playerFocus = FocusNode();
  late bool _wasPlaying;
  Size _viewportSize = Size.zero;
  Orientation? _orientation;
  double? _doubleTapX;
  bool? _loopPlaybackOverride;
  bool? _shufflePlaybackOverride;
  bool _playModeChangePending = false;
  Timer? _hideTimer;
  bool _isDragging = false;
  bool _isVerticalDragging = false;
  bool _showVideoDanmaku = true;
  bool _showChatDanmaku = true;
  bool _p2pMediaEnabled = false;
  double _lastAudibleVolume = 1.0;
  Timer? _volumeOverlayHideTimer;
  final GlobalKey _volumeAnchorKey = GlobalKey();
  OverlayEntry? _volumeOverlayEntry;
  bool _isVolumeButtonHovered = false;
  bool _isVolumeMenuHovered = false;
  bool _isVolumeSliderDragging = false;
  bool _isPlaybackSpeedMenuOpen = false;
  Future<bool?>? _overflowMenuFuture;

  bool get _isVolumeControlHovered =>
      _isVolumeButtonHovered || _isVolumeMenuHovered;

  // Gesture State
  double? _dragStartVolume;
  double? _dragStartBrightness;
  Duration? _dragStartPosition;
  String _dragLabel = '';
  IconData _dragIcon = Icons.info;

  // Slider Drag State
  bool _isSliderDragging = false;
  double? _sliderPointerValue;
  int? _gesturePointer;
  bool _interruptedGesture = false;
  double _sliderDragValue = 0.0;
  int _seekGeneration = 0;
  int? _pendingUserSeek;
  Duration? _seekTarget;
  Timer? _bufferingDelay;

  bool get _awaitingSeek => _pendingUserSeek == _seekGeneration;

  // Local commands can finish after the room has switched episodes. A
  // change of speed and a play/pause intent remain independent.
  int _playGeneration = 0;
  int _speedGeneration = 0;
  bool _playedOriginal = false;
  Timer? _stallTimer;
  Timer? _progressTimer;
  Duration? _lastOriginalPosition;
  Duration _continuousProgress = Duration.zero;
  bool _offerSmooth = false;

  // Subtitles
  final List<SubtitleCue> _subtitleItems = [];
  String _currentSubtitle = '';
  Timer? _subtitleTimer;
  String? _selectedSubtitleKey;
  bool _subtitlesDisabled = false;
  bool _subtitleLoaded = false;
  int _subtitleLoadGeneration = 0;
  late PlaybackOverlayPreferenceValues _overlayPreferences;

  PlaybackOverlayPreferenceValues get _overlayStyle => _overlayPreferences;

  bool get _isDesktopMode =>
      widget.interactionMode == VideoPlayerInteractionMode.desktop;

  bool get _loopPlayback => _loopPlaybackOverride ?? widget.loopPlayback;

  bool get _shufflePlayback =>
      _shufflePlaybackOverride ?? widget.shufflePlayback;

  @override
  void initState() {
    super.initState();
    if (widget.isFullScreen) _applyFullScreenSystemUi(fullScreen: true);
    widget.controller.addListener(_videoListener);
    _wasPlaying = widget.controller.value.isPlaying;
    _observeStall();
    widget.danmakuController?.addListener(_onDanmakuUpdate);
    _p2pMediaEnabled = widget.p2pMediaPreferences?.enabled ?? false;
    widget.p2pMediaPreferences?.addListener(_onP2pPreferenceChanged);
    widget.browserAutoplay?.addListener(_onBrowserAutoplayChanged);
    _overlayPreferences =
        widget.overlayPreferences?.value ??
        const PlaybackOverlayPreferenceValues();
    _showVideoDanmaku = _overlayPreferences.videoDanmakuEnabled;
    _showChatDanmaku = _overlayPreferences.chatDanmakuEnabled;
    widget.overlayPreferences?.addListener(_onOverlayPreferencesChanged);
    _restorePersistedVolume();
    _startHideTimer();
    widget.subtitleSelection?.addListener(_restoreSubtitleSelection);
    _restoreSubtitleSelection();
  }

  bool get _hasExternalSubtitles => widget.subtitles?.isNotEmpty == true;

  bool get _hasSubtitles =>
      _hasExternalSubtitles ||
      widget.controller.embeddedSubtitles?.embeddedSubtitleTracks.isNotEmpty ==
          true;

  void _restoreSubtitleSelection() {
    final selection = widget.subtitleSelection?.selectionFor(
      widget.playbackResourceIdentity,
    );
    _selectedSubtitleKey = selection?.key;
    _subtitlesDisabled = selection?.disabled ?? false;
    unawaited(_reloadSubtitleForPlaybackSelection());
  }

  void _selectSubtitle(String? key) {
    final selection = widget.subtitleSelection;
    if (selection != null) {
      selection.select(widget.playbackResourceIdentity, key);
    } else {
      _selectedSubtitleKey = key;
      _subtitlesDisabled = key == null;
      unawaited(_reloadSubtitleForPlaybackSelection());
    }
  }

  void _onDanmakuUpdate() {
    if (mounted) setState(() {});
  }

  void _onOverlayPreferencesChanged() {
    if (!mounted || widget.overlayPreferences == null) return;
    setState(() {
      _overlayPreferences = widget.overlayPreferences!.value;
      _showVideoDanmaku = _overlayPreferences.videoDanmakuEnabled;
      _showChatDanmaku = _overlayPreferences.chatDanmakuEnabled;
    });
  }

  void _onP2pPreferenceChanged() {
    if (!mounted || widget.p2pMediaPreferences == null) return;
    setState(() => _p2pMediaEnabled = widget.p2pMediaPreferences!.enabled);
  }

  void _onBrowserAutoplayChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _restoreAutoplayAudio() async {
    try {
      await widget.browserAutoplay?.restoreForUserInteraction(
        widget.controller,
      );
    } on Object catch (error) {
      debugPrint('Restore browser autoplay audio failed: $error');
    }
  }

  // A release in a different layout does not confirm the old preview.
  // A seek that was already released must still finish normally.
  void _discardGesture() {
    if (_gesturePointer != null) _interruptedGesture = true;
    _doubleTapX = null;
    _sliderPointerValue = null;
    if (_awaitingSeek) return;
    _isSliderDragging = false;
    _isDragging = false;
    _dragStartPosition = null;
    _dragLabel = '';
    _startHideTimer();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = MediaQuery.orientationOf(context);
    if (_orientation != null && _orientation != next) _discardGesture();
    _orientation = next;
  }

  @override
  void didUpdateWidget(CustomVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isFullScreen != oldWidget.isFullScreen) {
      _discardGesture();
      _applyFullScreenSystemUi(fullScreen: widget.isFullScreen);
    }
    // The room can reuse the same player for two entries with the same URL.
    // Invalidate on attachment and permission changes as well as replacement.
    if (!identical(widget.controller, oldWidget.controller) ||
        oldWidget.isPlaybackSourceCurrent?.call() == false ||
        widget.playbackResourceIdentity != oldWidget.playbackResourceIdentity ||
        widget.canControlPlayback != oldWidget.canControlPlayback ||
        widget.isLive != oldWidget.isLive) {
      _seekGeneration++;
      _playGeneration++;
      _speedGeneration++;
      _discardGesture();
      _seekTarget = null;
      _bufferingDelay?.cancel();
      _bufferingDelay = null;
      _resetStall();
    }
    if (!identical(widget.controller, oldWidget.controller)) {
      oldWidget.controller.removeListener(_videoListener);
      widget.controller.addListener(_videoListener);
      _wasPlaying = widget.controller.value.isPlaying;
      _restorePersistedVolume();
    }
    _observeStall();

    if (widget.danmakuController != oldWidget.danmakuController) {
      oldWidget.danmakuController?.removeListener(_onDanmakuUpdate);
      widget.danmakuController?.addListener(_onDanmakuUpdate);
    }
    if (widget.overlayPreferences != oldWidget.overlayPreferences) {
      oldWidget.overlayPreferences?.removeListener(
        _onOverlayPreferencesChanged,
      );
      widget.overlayPreferences?.addListener(_onOverlayPreferencesChanged);
      _overlayPreferences =
          widget.overlayPreferences?.value ??
          const PlaybackOverlayPreferenceValues();
      _showVideoDanmaku = _overlayPreferences.videoDanmakuEnabled;
      _showChatDanmaku = _overlayPreferences.chatDanmakuEnabled;
    }
    if (widget.p2pMediaPreferences != oldWidget.p2pMediaPreferences) {
      oldWidget.p2pMediaPreferences?.removeListener(_onP2pPreferenceChanged);
      widget.p2pMediaPreferences?.addListener(_onP2pPreferenceChanged);
      _p2pMediaEnabled = widget.p2pMediaPreferences?.enabled ?? false;
    }
    if (widget.browserAutoplay != oldWidget.browserAutoplay) {
      oldWidget.browserAutoplay?.removeListener(_onBrowserAutoplayChanged);
      widget.browserAutoplay?.addListener(_onBrowserAutoplayChanged);
    }

    if (widget.subtitleSelection != oldWidget.subtitleSelection) {
      oldWidget.subtitleSelection?.removeListener(_restoreSubtitleSelection);
      widget.subtitleSelection?.addListener(_restoreSubtitleSelection);
      _restoreSubtitleSelection();
    }

    final oldSubtitleDelivery = _subtitleDelivery(
      oldWidget.subtitles,
      _selectedSubtitleKey,
    );
    final nextSubtitleDelivery = _subtitleDelivery(
      widget.subtitles,
      _selectedSubtitleKey,
    );
    final subtitleResourceChanged =
        oldSubtitleDelivery != null &&
        nextSubtitleDelivery != null &&
        oldSubtitleDelivery.swarmId != nextSubtitleDelivery.swarmId;
    if (widget.playbackResourceIdentity != oldWidget.playbackResourceIdentity ||
        _hasExternalSubtitles != (oldWidget.subtitles?.isNotEmpty == true)) {
      _restoreSubtitleSelection();
    } else if (widget.controller != oldWidget.controller &&
        !_hasExternalSubtitles) {
      // A renewed signed URL gets a fresh runtime for the same resource.
      unawaited(_reloadSubtitleForPlaybackSelection());
    } else if (subtitleResourceChanged) {
      unawaited(_reloadSubtitleForPlaybackSelection());
    } else if (widget.subtitles != oldWidget.subtitles &&
        !_subtitlesDisabled &&
        !_subtitleLoaded) {
      unawaited(_reloadSubtitleForPlaybackSelection());
    }

    if (widget.loopPlayback != oldWidget.loopPlayback ||
        widget.shufflePlayback != oldWidget.shufflePlayback) {
      _loopPlaybackOverride = null;
      _shufflePlaybackOverride = null;
    }
  }

  @override
  void dispose() {
    _stallTimer?.cancel();
    _progressTimer?.cancel();
    _bufferingDelay?.cancel();
    _playerFocus.dispose();
    widget.subtitleSelection?.removeListener(_restoreSubtitleSelection);
    if (widget.isFullScreen) {
      _applyFullScreenSystemUi(fullScreen: false);
    }
    widget.controller.removeListener(_videoListener);
    widget.danmakuController?.removeListener(_onDanmakuUpdate);
    widget.p2pMediaPreferences?.removeListener(_onP2pPreferenceChanged);
    widget.browserAutoplay?.removeListener(_onBrowserAutoplayChanged);
    widget.overlayPreferences?.removeListener(_onOverlayPreferencesChanged);
    _hideTimer?.cancel();
    _closeVolumeMenu();
    _overflowMenuFuture = null;
    _subtitleTimer?.cancel();
    _subtitleLoadGeneration++;
    super.dispose();
  }

  void _applyFullScreenSystemUi({required bool fullScreen}) {
    if (fullScreen) {
      unawaited(
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]),
      );
      unawaited(
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
      );
      return;
    }
    unawaited(SystemChrome.setPreferredOrientations(const []));
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
  }

  void _videoListener() {
    if (mounted) {
      _rememberAudibleVolume();
      final target = _seekTarget;
      final value = widget.controller.value;
      // The web controller publishes a new position before its waiting
      // event. Keep the exact requested time until playback moves on.
      if (target != null &&
          (value.hasError ||
              (!_awaitingSeek &&
                  (value.isCompleted ||
                      (value.position - target).abs().inMilliseconds > 80)))) {
        _seekTarget = null;
      }
      _observeStall();
      final playing = widget.controller.value.isPlaying;
      if (playing && !_wasPlaying && _showControls) _startHideTimer();
      _wasPlaying = playing;
      setState(_updateCurrentSubtitle);
    }
  }

  // Web reports waiting separately from pause. Require a running picture
  // before offering a local quality change, even when resuming mid-film.
  bool get _playingOriginal {
    final selected = widget.viewerQuality?.selected;
    if ((selected != ViewerQuality.original &&
            selected != ViewerQuality.browserOriginal) ||
        widget.isLive ||
        _isDragging ||
        _isSliderDragging ||
        _isVerticalDragging ||
        _pendingUserSeek == _seekGeneration) {
      return false;
    }
    final value = widget.controller.value;
    return value.isInitialized &&
        value.isPlaying &&
        !value.isCompleted &&
        !value.hasError &&
        !value.size.isEmpty &&
        value.position > Duration.zero;
  }

  void _resetStall() {
    _stallTimer?.cancel();
    _stallTimer = null;
    _progressTimer?.cancel();
    _progressTimer = null;
    _lastOriginalPosition = null;
    _continuousProgress = Duration.zero;
    _offerSmooth = false;
    _playedOriginal = false;
  }

  bool get _progressOverdue => _progressTimer?.isActive == false;

  // A seek can finish on a single frame, briefly clearing "waiting" before
  // the next range stalls. Only sustained clock movement proves recovery.
  void _observeOriginalClock(VideoPlayerValue value) {
    final position = value.position;
    final step = position - (_lastOriginalPosition ?? position);
    _lastOriginalPosition = position;
    if (value.isBuffering ||
        step.isNegative ||
        step > const Duration(seconds: 1)) {
      _continuousProgress = Duration.zero;
      return;
    }
    _continuousProgress += step;
    if (_continuousProgress < const Duration(seconds: 1)) return;
    _continuousProgress = Duration.zero;
    _progressTimer?.cancel();
    _progressTimer = Timer(const Duration(seconds: 12), () {
      if (!mounted || !_playingOriginal || _stallTimer?.isActive == false) {
        return;
      }
      // Share the existing single-use action with a continuous wait. Keep
      // its identity until the picture advances again, even across seeks.
      _stallTimer?.cancel();
      _stallTimer = _progressTimer;
      setState(() => _offerSmooth = true);
    });
  }

  // Delay the whole overlay, including the compact header substitution,
  // so a short wait never flashes a spinner or hides the title.
  void _observeBuffering() {
    if (widget.controller.value.hasError ||
        (!widget.controller.value.isBuffering && !_awaitingSeek)) {
      _bufferingDelay?.cancel();
      _bufferingDelay = null;
    } else {
      _bufferingDelay ??= Timer(const Duration(milliseconds: 400), () {
        if (mounted) setState(() {});
      });
    }
  }

  void _observeStall() {
    _observeBuffering();
    if (!_playingOriginal) {
      if (_playedOriginal) _resetStall();
      return;
    }
    final value = widget.controller.value;
    if (_playedOriginal || !value.isBuffering) _observeOriginalClock(value);
    if (!value.isBuffering) {
      if (_stallTimer != null && !_progressOverdue) {
        _stallTimer!.cancel();
        _stallTimer = null;
        _offerSmooth = false;
      }
      _playedOriginal = true;
    } else if (_playedOriginal) {
      _stallTimer ??= Timer(const Duration(seconds: 5), () {
        if (mounted &&
            _playingOriginal &&
            widget.controller.value.isBuffering) {
          setState(() => _offerSmooth = true);
        }
      });
    }
  }

  void _switchToSmooth(Timer stall) {
    if (!mounted ||
        !_offerSmooth ||
        !identical(stall, _stallTimer) ||
        !_playingOriginal ||
        (!widget.controller.value.isBuffering && !_progressOverdue)) {
      return;
    }
    // Keep the completed timer until playback recovers so the same stall
    // cannot prompt again while the rendition is being prepared.
    setState(() => _offerSmooth = false);
    widget.viewerQuality!.onSelected(ViewerQuality.smooth);
  }

  bool get _showWaitOptions {
    final value = widget.controller.value;
    // A paused seek can wait for its frame long after metadata is ready.
    // Offer local options only after the pointer is released.
    return (value.isBuffering || _awaitingSeek) &&
        value.isInitialized &&
        !value.hasError &&
        !value.isCompleted &&
        !widget.isLive &&
        _stallTimer == null &&
        !_isDragging &&
        (!_isSliderDragging || _awaitingSeek) &&
        !_isVerticalDragging &&
        (widget.viewerQuality != null ||
            widget.onUseProxy != null ||
            widget.onReloadPlayback != null);
  }

  Widget _buildWaitAction(EdgeInsets safe, {Timer? stall}) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final retry =
        stall == null &&
        widget.viewerQuality == null &&
        widget.onUseProxy == null &&
        !widget.usingOpenListProxy;
    final label = stall != null
        ? (zh ? '切至流畅' : 'Use 480p')
        : retry
        ? context.l10n.retry
        : widget.viewerQuality != null
        ? (zh ? '画质' : 'Quality')
        : (zh ? '线路' : 'Source');
    // A mouse entering the player reveals the controls. Keep this target
    // stationary on desktop while allowing more room on a small touch screen.
    final reserveControls = _showControls || _isDesktopMode;
    final mute =
        widget.browserAutoplay?.isTemporarilyMuted(widget.controller) == true;
    return Positioned.fill(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          safe.left + 12,
          safe.top + (_cueInHeader ? 0 : 46),
          safe.right + (_cueInHeader && mute ? 58 : 12),
          (widget.isFullScreen ? safe.bottom : 0) + (reserveControls ? 90 : 12),
        ),
        child: LayoutBuilder(
          builder: (context, bounds) => Align(
            alignment: _cueInHeader
                ? Alignment.topRight
                : _currentSubtitle.isEmpty
                ? Alignment.bottomRight
                : Alignment.centerRight,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: max(0, bounds.maxWidth / 2 - 32),
                // The caption band can begin at y=44 on a compact screen.
                maxHeight: 44,
              ),
              child: Builder(
                builder: (anchor) => AppOverlayActionButton(
                  key: stall == null
                      ? const Key('playback_wait_options')
                      : const Key('playback_switch_smooth'),
                  onPressed: () {
                    if (stall != null) {
                      _switchToSmooth(stall);
                    } else if (mounted && anchor.mounted && _showWaitOptions) {
                      if (retry) {
                        widget.onReloadPlayback?.call();
                        return;
                      }
                      unawaited(
                        _openOverflowMenu(anchor, const [], waiting: true),
                      );
                    }
                  },
                  label: label,
                  fitLabel: true,
                  icon: retry
                      ? Icons.refresh_rounded
                      : stall == null
                      ? Icons.tune_rounded
                      : bounds.maxWidth >= 480
                      ? Icons.speed_rounded
                      : null,
                  foregroundColor: Colors.white,
                  backgroundColor: const Color(0xe0222222),
                  borderRadius: 5,
                  minimumSize: const Size(98, 44),
                  textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _updateCurrentSubtitle() {
    final position = widget.controller.value.position;
    _currentSubtitle = _subtitleItems
        .firstWhere(
          (item) => item.start <= position && item.end >= position,
          orElse: () => const SubtitleCue(Duration.zero, Duration.zero, ''),
        )
        .text;
  }

  Future<void> _reloadSubtitleForPlaybackSelection() async {
    final embedded = widget.controller.embeddedSubtitles;
    if (embedded != null && embedded.embeddedSubtitleTracks.isNotEmpty) {
      if (_hasExternalSubtitles || _subtitlesDisabled) {
        embedded.selectEmbeddedSubtitleTrack(null);
      } else if (embedded.embeddedSubtitleTracks.any(
        (track) => track.id == _selectedSubtitleKey,
      )) {
        embedded.selectEmbeddedSubtitleTrack(_selectedSubtitleKey);
      }
      if (!_hasExternalSubtitles) {
        // Keep the manifest default until the user explicitly chooses a track.
        _clearSubtitles();
        widget.onSubtitleP2pDeactivated?.call();
        return;
      }
    }
    if (_subtitlesDisabled) {
      _clearSubtitles();
      return;
    }
    final selectedKey = _selectedSubtitleKey;
    if (selectedKey != null &&
        widget.subtitles?.containsKey(selectedKey) == true) {
      await _loadSubtitleByKey(selectedKey);
      return;
    }
    await _loadDefaultSubtitles();
  }

  Future<void> _loadDefaultSubtitles() async {
    final subtitles = widget.subtitles;
    if (subtitles == null || subtitles.isEmpty) {
      _selectedSubtitleKey = null;
      _clearSubtitles();
      widget.onSubtitleP2pDeactivated?.call();
      return;
    }

    String? defaultKey;
    for (final key in subtitles.keys) {
      if (key.toLowerCase().contains('zh') ||
          key.toLowerCase().contains('chi') ||
          key.toLowerCase().contains('中')) {
        defaultKey = key;
        break;
      }
    }
    defaultKey ??= subtitles.keys.first;
    await _loadSubtitleByKey(defaultKey);
  }

  Future<void> _loadSubtitleByKey(String key) async {
    final value = widget.subtitles?[key];
    if (value is! Map) return;
    final subtitle = Map<String, dynamic>.from(value);
    final url = subtitle['url'] as String?;
    if (url == null || url.isEmpty) return;

    _selectedSubtitleKey = key;
    _subtitlesDisabled = false;
    _subtitleLoaded = false;
    final generation = ++_subtitleLoadGeneration;
    _subtitleItems.clear();
    _currentSubtitle = '';
    if (mounted) setState(() {});
    debugPrint('Loading subtitle: $key');
    await _fetchAndParseSubtitles(
      url,
      generation: generation,
      format: subtitle['format']?.toString(),
      headers: _headersFromDynamicMap(subtitle['headers']),
      p2pDelivery: subtitle['p2pDelivery'] is P2pResourceDelivery
          ? subtitle['p2pDelivery'] as P2pResourceDelivery
          : null,
    );
  }

  P2pResourceDelivery? _subtitleDelivery(
    Map<String, dynamic>? subtitles,
    String? key,
  ) {
    if (subtitles == null || subtitles.isEmpty || key == null) return null;
    final value = subtitles[key];
    if (value is! Map) return null;
    final delivery = value['p2pDelivery'];
    return delivery is P2pResourceDelivery ? delivery : null;
  }

  Future<void> _fetchAndParseSubtitles(
    String url, {
    required int generation,
    String? format,
    Map<String, String> headers = const {},
    P2pResourceDelivery? p2pDelivery,
  }) async {
    try {
      final resolvedUrl = widget.resourceUrlResolver.resolve(url);
      final delivery = p2pDelivery;
      final resolver = widget.resolveSubtitleResource;
      if (delivery == null || resolver == null) {
        widget.onSubtitleP2pDeactivated?.call();
      }
      final resource = delivery == null || resolver == null
          ? LocalizedPlaybackResource(
              uri: Uri.parse(resolvedUrl),
              headers: headers,
            )
          : await resolver(resolvedUrl, headers, delivery);
      if (!mounted || generation != _subtitleLoadGeneration) return;

      final bytes = await widget.subtitleSource.load(
        resource.uri,
        headers: resource.headers,
      );
      if (mounted && generation == _subtitleLoadGeneration && bytes != null) {
        // Documents are untrusted (server, provider host, or P2P peer):
        // decode and parse off the UI isolate with a hard size cap.
        final document = await documentParseRunner(
          parseSubtitleDocumentBytes,
          SubtitleParseRequest(bytes: bytes, format: format),
        );
        if (!mounted || generation != _subtitleLoadGeneration) return;
        if (document.isDanmaku) {
          _subtitleItems.clear();
          widget.danmakuController?.replaceVideoItems(
            danmakuItemsFromRecords(document.danmaku),
          );
          debugPrint(
            'Parsed ${document.danmaku.length} danmaku items from ASS',
          );
        } else {
          _subtitleItems
            ..clear()
            ..addAll(document.cues);
          debugPrint('Parsed ${_subtitleItems.length} subtitles');
        }

        _subtitleLoaded = true;
        setState(_updateCurrentSubtitle);
      }
    } catch (e) {
      debugPrint('Failed to load subtitles: $e');
    }
  }

  void _clearSubtitles() {
    _subtitleLoadGeneration++;
    _subtitleLoaded = false;
    _subtitleItems.clear();
    _currentSubtitle = '';
    if (mounted) setState(() {});
  }

  Map<String, String> _headersFromDynamicMap(dynamic value) {
    if (value is! Map) return const {};
    return value.map((key, value) => MapEntry('$key', '$value'));
  }

  void _startHideTimer() {
    if (!mounted) return;
    if (_isDesktopMode) {
      _scheduleDesktopControlsHide(_desktopIdleControlsHideDuration);
      return;
    }
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted &&
          !MediaQuery.accessibleNavigationOf(context) &&
          widget.controller.value.isPlaying &&
          !_isDragging &&
          !_isSliderDragging &&
          !_hasKeyboardFocus &&
          _overflowMenuFuture == null &&
          !_isDesktopMode) {
        setState(() {
          _showControls = false;
        });
      }
    });
  }

  bool get _hasKeyboardFocus =>
      _playerFocus.hasFocus &&
      !_playerFocus.hasPrimaryFocus &&
      FocusManager.instance.highlightMode == FocusHighlightMode.traditional;

  void _showDesktopControls() {
    if (!_isDesktopMode && !_hasKeyboardFocus) return;
    _hideTimer?.cancel();
    if (mounted && !_showControls) {
      setState(() => _showControls = true);
    }
  }

  void _handleDesktopPointerHover(PointerHoverEvent event) {
    _navigatingControls = false;
    _showDesktopControls();
    // Each movement restarts the idle hide: controls stay while the mouse is
    // in use and dismiss after it goes quiet, wherever the cursor parks.
    _scheduleDesktopControlsHide(_desktopIdleControlsHideDuration);
  }

  void _hideDesktopControlsIfIdle() {
    if (!mounted ||
        MediaQuery.accessibleNavigationOf(context) ||
        !widget.controller.value.isPlaying ||
        _isDragging ||
        _isSliderDragging ||
        _navigatingControls ||
        _isVolumeControlHovered ||
        _isVolumeSliderDragging ||
        _isPlaybackSpeedMenuOpen ||
        _overflowMenuFuture != null) {
      return;
    }
    setState(() {
      _showControls = false;
    });
    _closeVolumeMenu();
  }

  void _scheduleDesktopControlsHide([
    Duration delay = _desktopExitedControlsHideDuration,
  ]) {
    _hideTimer?.cancel();
    _hideTimer = Timer(delay, _hideDesktopControlsIfIdle);
  }

  void _handlePlaybackSpeedMenuVisibilityChanged(bool isVisible) {
    _isPlaybackSpeedMenuOpen = isVisible;
    if (isVisible) {
      _hideTimer?.cancel();
    } else if (_isDesktopMode) {
      _scheduleDesktopControlsHide();
    }
  }

  void _handleDesktopPointerExit(PointerExitEvent event) {
    if (!_isDesktopMode) return;
    if (!widget.controller.value.isPlaying) return;
    _scheduleDesktopControlsHide();
  }

  void _toggleControls() {
    setState(() {
      _showControls = !_showControls;
    });
    if (_showControls) _startHideTimer();
  }

  bool get _canResumeLocally =>
      !widget.controller.value.isPlaying &&
      !widget.controller.value.isCompleted &&
      widget.isPlaybackExpectedToBePlaying?.call() == true;

  Future<void> _togglePlayPause() async {
    final request = ++_playGeneration;
    bool current() => mounted && request == _playGeneration;
    if (!widget.canControlPlayback) {
      if (!_canResumeLocally) return;
      await _restoreAutoplayAudio();
      if (!current() || !_canResumeLocally) return;
      await (widget.browserAutoplay?.play(widget.controller) ??
          widget.controller.play());
      return;
    }
    final nextIsPlaying = !widget.controller.value.isPlaying;
    if (widget.controller.value.isPlaying) {
      if (_playedOriginal) setState(_resetStall);
      await widget.controller.pause();
    } else {
      await resumeVideoPlayback(
        widget.controller,
        isLive: widget.isLive,
        browserAutoplay: widget.browserAutoplay,
        isCurrent: current,
      );
    }
    if (!current()) return;
    widget.onUserPlaybackStateChanged?.call(nextIsPlaying);
    if (mounted) {
      setState(() => _showControls = true);
    }
    _startHideTimer();
  }

  Future<void> _seekFromUser(Duration target) async {
    if (!widget.canControlPlayback ||
        widget.isLive ||
        widget.isPlaybackSourceCurrent?.call() == false) {
      return;
    }
    final controller = widget.controller;
    final duration = controller.value.duration;
    final clamped = target < Duration.zero
        ? Duration.zero
        : duration > Duration.zero && target > duration
        ? duration
        : target;
    final request = ++_seekGeneration;
    setState(() {
      _pendingUserSeek = request;
      _seekTarget = clamped;
      _observeBuffering();
      if (_playedOriginal) _resetStall();
    });
    final session = widget.beginUserSeek?.call();
    bool current() =>
        mounted &&
        request == _seekGeneration &&
        session?.isCurrent() != false &&
        widget.isPlaybackSourceCurrent?.call() != false;
    var report = false;
    try {
      await seekVideoPlayback(
        controller,
        position: clamped,
        expectedToBePlaying:
            widget.isPlaybackExpectedToBePlaying?.call() ??
            controller.value.isPlaying,
        browserAutoplay: widget.browserAutoplay,
        isCurrent: current,
      );
      report = current();
    } catch (error) {
      if (mounted && current()) {
        _seekTarget = null;
        _showSeekFailure(context, error);
      }
      return;
    } finally {
      session?.finish();
      if (mounted && request == _seekGeneration) {
        setState(() {
          _pendingUserSeek = null;
          if (!report) _seekTarget = null;
          _isSliderDragging = false;
          _observeBuffering();
        });
        _showDesktopControls();
        _startHideTimer();
      }
    }
    if (report) widget.onUserSeek?.call(clamped);
  }

  Future<void> _setPlaybackSpeedFromUser(
    double speed, {
    VoidCallback? onChanged,
  }) async {
    if (!widget.canControlPlayback) return;
    final request = ++_speedGeneration;
    await widget.controller.setPlaybackSpeed(speed);
    if (!mounted || request != _speedGeneration) return;
    widget.onUserPlaybackSpeedChanged?.call(speed);
    _startHideTimer();
    if (mounted) setState(() {});
    onChanged?.call();
  }

  List<_PlaybackSpeedOption> _playbackSpeedOptions() {
    return [
      for (final speed in playerPlaybackSpeedOptions)
        _PlaybackSpeedOption(
          speed: speed,
          label:
              '${speed.toStringAsFixed(speed == speed.roundToDouble() ? 0 : 2)}x',
        ),
    ];
  }

  Future<void> _showOverflowPlaybackSpeed() async {
    final generation = _speedGeneration;
    final currentSpeed = widget.controller.value.playbackSpeed;
    final speed = await showDialog<double>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(context.l10n.playbackSpeed),
        children: [
          for (final option in _playbackSpeedOptions())
            SimpleDialogOption(
              onPressed: () => Navigator.of(dialogContext).pop(option.speed),
              child: Row(
                children: [
                  SizedBox(
                    width: 32,
                    child: currentSpeed == option.speed
                        ? const Icon(Icons.check_rounded)
                        : null,
                  ),
                  Text(option.label),
                ],
              ),
            ),
        ],
      ),
    );
    if (!mounted || generation != _speedGeneration || speed == null) return;
    await _setPlaybackSpeedFromUser(speed);
  }

  Widget _buildSubtitleControl(double iconSize) {
    return _PlayerIconButton(
      key: const Key('playback_subtitles_button'),
      icon: Icons.closed_caption_rounded,
      tooltip: context.l10n.subtitles,
      onPressed: _showSubtitleMenu,
      iconSize: widget.isFullScreen ? 24 : iconSize,
    );
  }

  Widget _buildSpeedControl(
    VideoPlayerValue value,
    double iconSize, {
    VoidCallback? onChanged,
    Key? key,
  }) {
    final generation = _speedGeneration;
    return _PlaybackSpeedMenuButton(
      key: key,
      currentSpeed: value.playbackSpeed,
      options: _playbackSpeedOptions(),
      dimension: 40,
      iconSize: widget.isFullScreen ? 24 : iconSize,
      onMenuVisibilityChanged: _handlePlaybackSpeedMenuVisibilityChanged,
      onOpenDialog: _showOverflowPlaybackSpeed,
      onSelected: (speed) async {
        if (!mounted || generation != _speedGeneration) return;
        await _setPlaybackSpeedFromUser(speed, onChanged: onChanged);
      },
    );
  }

  void _toggleDanmaku(DanmakuOrigin source) {
    final preferences = widget.overlayPreferences;
    setState(() {
      switch (source) {
        case DanmakuOrigin.video:
          _showVideoDanmaku = !_showVideoDanmaku;
          break;
        case DanmakuOrigin.chat:
          _showChatDanmaku = !_showChatDanmaku;
          break;
      }
    });
    if (preferences == null) return;
    final value = preferences.value.copyWith(
      videoDanmakuEnabled: _showVideoDanmaku,
      chatDanmakuEnabled: _showChatDanmaku,
    );
    unawaited(preferences.save(value));
  }

  bool _danmakuEnabled(DanmakuOrigin source) => switch (source) {
    DanmakuOrigin.video => _showVideoDanmaku,
    DanmakuOrigin.chat => _showChatDanmaku,
  };

  Widget _buildDanmakuControl(
    double iconSize, {
    required DanmakuOrigin source,
    VoidCallback? onChanged,
  }) {
    final enabled = _danmakuEnabled(source);
    final isVideo = source == DanmakuOrigin.video;
    return _PlayerIconButton(
      key: ValueKey(
        isVideo
            ? 'playback_video_danmaku_button'
            : 'playback_chat_danmaku_button',
      ),
      icon: isVideo ? Icons.subtitles_rounded : Icons.forum_rounded,
      tooltip: switch ((source, enabled)) {
        (DanmakuOrigin.video, true) => context.l10n.disableVideoDanmaku,
        (DanmakuOrigin.video, false) => context.l10n.enableVideoDanmaku,
        (DanmakuOrigin.chat, true) => context.l10n.disableChatDanmaku,
        (DanmakuOrigin.chat, false) => context.l10n.enableChatDanmaku,
      },
      selected: enabled,
      onPressed: () {
        _toggleDanmaku(source);
        onChanged?.call();
      },
      iconSize: widget.isFullScreen ? 24 : iconSize,
    );
  }

  Widget _buildP2pMediaControl(double iconSize) {
    return _PlayerIconButton(
      key: const Key('playback_p2p_media_button'),
      icon: Icons.hub_rounded,
      tooltip: context.l10n.p2pMedia,
      selected: _p2pMediaEnabled,
      onPressed: () => _setP2pMediaEnabled(!_p2pMediaEnabled),
      iconSize: widget.isFullScreen ? 24 : iconSize,
    );
  }

  Widget _buildOverlaySettingsControl(
    double iconSize, {
    required String tooltip,
    required VoidCallback onPressed,
    required Key key,
  }) {
    return _PlayerIconButton(
      key: key,
      icon: Icons.tune_rounded,
      tooltip: tooltip,
      onPressed: onPressed,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(),
      iconSize: widget.isFullScreen ? 24 : iconSize,
    );
  }

  void _setP2pMediaEnabled(bool enabled) {
    final preferences = widget.p2pMediaPreferences;
    if (preferences == null || preferences.enabled == enabled) return;
    unawaited(preferences.setEnabled(enabled));
  }

  Widget _buildSyncControl(double iconSize) {
    return _PlayerIconButton(
      key: const Key('playback_sync_button'),
      icon: widget.isLive ? Icons.refresh_rounded : Icons.sync_rounded,
      tooltip: widget.isLive ? context.l10n.reload : context.l10n.sync,
      onPressed: widget.onSync,
      iconSize: widget.isFullScreen ? 24 : iconSize,
    );
  }

  bool get _surfaceInMenu =>
      !_isDesktopMode &&
      !widget.isFullScreen &&
      widget.onSurfaceFullScreen != null;

  Future<void> _openOverflowMenu(
    BuildContext anchorContext,
    List<
      ({
        String label,
        IconData icon,
        Widget Function(VoidCallback onChanged) build,
        VoidCallback? onPressed,
        bool Function()? switchValue,
        ValueChanged<bool>? onSwitchChanged,
        bool dismissOnSwitch,
      })
    >
    controls, {
    bool waiting = false,
  }) async {
    if (_overflowMenuFuture != null) return;
    final renderBox = anchorContext.findRenderObject() as RenderBox?;
    final overlayBox =
        Navigator.of(
              context,
              rootNavigator: true,
            ).overlay?.context.findRenderObject()
            as RenderBox?;
    if (renderBox == null || overlayBox == null || !renderBox.hasSize) return;

    final topLeft = renderBox.localToGlobal(Offset.zero, ancestor: overlayBox);
    final bottomRight = renderBox.localToGlobal(
      renderBox.size.bottomRight(Offset.zero),
      ancestor: overlayBox,
    );
    final menuWidth = min(280.0, max(48.0, overlayBox.size.width - 16));
    final menuLeft = (bottomRight.dx - menuWidth)
        .clamp(8.0, max(8.0, overlayBox.size.width - menuWidth - 8))
        .toDouble();
    final controlsHeight = controls.fold<double>(
      0,
      (height, control) => height + (control.onSwitchChanged == null ? 40 : 52),
    );
    final direct = widget.onUseProxy != null;
    final showRoute = direct || widget.usingOpenListProxy;
    final quality = widget.viewerQuality;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    var choosingQuality = waiting && quality != null;
    final showSurface = !waiting && _surfaceInMenu;
    final showFree = !waiting && widget.onFreeModeChanged != null;
    final controller = widget.controller;
    final runtime = quality != null || showRoute
        ? controller.outputRuntime
        : null;
    final output = runtime?.videoOutput;
    final canTryOriginal =
        quality?.selected == ViewerQuality.browserOriginal ||
        runtime is BrowserOriginalRuntime && runtime.canTryBrowserOriginal;
    final choices = ViewerQuality.values.where(
      (choice) => canTryOriginal || choice != ViewerQuality.browserOriginal,
    );
    String qualityChoice(ViewerQuality choice) {
      if (choice == ViewerQuality.original && canTryOriginal) {
        return zh ? '系统 HLS' : 'Native HLS';
      }
      return output != null && choice == ViewerQuality.original
          ? (zh ? '原画优先' : 'Prefer original')
          : _qualityLabel(context, choice);
    }

    final source = widget.playbackResourceIdentity;
    void dismissAndRun(BuildContext menu, VoidCallback? action) {
      Navigator.of(menu).pop();
      if (!mounted ||
          !identical(widget.controller, controller) ||
          widget.playbackResourceIdentity != source) {
        return;
      }
      action?.call();
    }

    final contentHeight =
        (output == null ? 0.0 : 32.0) +
        (quality == null ? 0.0 : 40.0) +
        (choosingQuality ? 40.0 * choices.length : 0.0) +
        (showRoute ? 40.0 : 0.0) +
        (showSurface ? 40.0 : 0.0) +
        (showFree ? 52.0 : 0.0) +
        (controls.isEmpty
            ? 0
            : controlsHeight + max(0, controls.length - 1) * 4.0);
    final menuHeight = 16.0 + contentHeight;
    final menuTop =
        (topLeft.dy -
                menuHeight -
                8 -
                (widget.isLive || waiting ? 0 : _timelineHeight))
            .clamp(8.0, max(8.0, overlayBox.size.height - menuHeight - 8))
            .toDouble();
    var freeModeEnabled = widget.freeModeEnabled;

    final future = showMenu<bool>(
      context: context,
      routeSettings: PlaybackMenuSettings(context),
      useRootNavigator: true,
      popUpAnimationStyle: playerControlPopupAnimationStyle,
      color: AppColors.playerScrim,
      constraints: BoxConstraints.tightFor(width: menuWidth),
      position: RelativeRect.fromLTRB(
        menuLeft,
        menuTop,
        overlayBox.size.width - bottomRight.dx,
        overlayBox.size.height - bottomRight.dy + 8,
      ),
      items: [
        _PlayerControlsPopupEntry(
          key: const Key('playback_overflow_controls'),
          entryHeight: contentHeight,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: StatefulBuilder(
              builder: (context, setMenuState) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (output != null)
                    SizedBox(
                      height: 32,
                      child: VideoOutputLabel(
                        output: output,
                        baiduDirect: direct,
                        openListProxy: widget.usingOpenListProxy,
                      ),
                    ),
                  if (choosingQuality && quality != null) ...[
                    if (waiting)
                      SizedBox(
                        height: 40,
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Text(
                              zh ? '画质 · 仅自己' : 'Quality · Only you',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ),
                      )
                    else
                      SizedBox(
                        height: 40,
                        child: _PlayerOverflowActionRow(
                          icon: Icons.arrow_back_rounded,
                          label: zh ? '画质 · 仅自己' : 'Quality · Only you',
                          onPressed: () =>
                              setMenuState(() => choosingQuality = false),
                        ),
                      ),
                    for (final choice in choices)
                      Semantics(
                        selected: choice == quality.selected,
                        child: SizedBox(
                          height: 40,
                          child: _PlayerOverflowActionRow(
                            key: Key('playback_quality_${choice.name}'),
                            icon: choice == quality.selected
                                ? Icons.radio_button_checked_rounded
                                : Icons.radio_button_unchecked_rounded,
                            label: qualityChoice(choice),
                            onPressed: () => dismissAndRun(context, () {
                              if (mounted && choice != quality.selected) {
                                quality.onSelected(choice);
                              }
                            }),
                          ),
                        ),
                      ),
                  ] else if (quality != null)
                    SizedBox(
                      height: 40,
                      child: _PlayerOverflowActionRow(
                        key: const Key('playback_quality_action'),
                        icon: Icons.high_quality_outlined,
                        label: zh ? '画质' : 'Quality',
                        onPressed: () =>
                            setMenuState(() => choosingQuality = true),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                qualityChoice(quality.selected),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            const Icon(
                              Icons.chevron_right_rounded,
                              size: 18,
                              color: Colors.white70,
                            ),
                          ],
                        ),
                      ),
                    ),
                  if ((!choosingQuality || waiting) && showRoute)
                    SizedBox(
                      height: 40,
                      child: _PlayerOverflowActionRow(
                        key: const Key('playback_route_action'),
                        icon: direct
                            ? Icons.cloud_done_outlined
                            : Icons.dns_outlined,
                        label: direct
                            ? context.l10n.baiduDirectPlaybackAction
                            : context.l10n.openListProxyPlaybackAction,
                        onPressed: () => dismissAndRun(
                          context,
                          direct ? widget.onUseProxy : widget.onReloadPlayback,
                        ),
                      ),
                    ),
                  if (!choosingQuality && showSurface)
                    SizedBox(
                      height: 40,
                      child: _PlayerOverflowActionRow(
                        icon: Icons.smart_display_rounded,
                        label: context.l10n.webFullscreen,
                        onPressed: () =>
                            dismissAndRun(context, widget.onSurfaceFullScreen),
                      ),
                    ),
                  if (!choosingQuality && showFree)
                    _PlayerOverflowSwitchRow(
                      key: const Key('free_mode_toggle'),
                      icon: Icons.explore_rounded,
                      label: context.l10n.freeMode,
                      value: freeModeEnabled,
                      onChanged: (enabled) {
                        setMenuState(() => freeModeEnabled = enabled);
                        widget.onFreeModeChanged?.call(enabled);
                      },
                    ),
                  if (!choosingQuality && controls.isNotEmpty) ...[
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (
                          var index = 0;
                          index < controls.length;
                          index++
                        ) ...[
                          if (index > 0) const SizedBox(height: 4),
                          if (controls[index].onSwitchChanged
                              case final onSwitchChanged?)
                            SizedBox(
                              key: ValueKey(
                                'playback_overflow_control_slot_$index',
                              ),
                              height: 52,
                              child: _PlayerOverflowSwitchRow(
                                icon: controls[index].icon,
                                label: controls[index].label,
                                value:
                                    controls[index].switchValue?.call() ??
                                    false,
                                onChanged: (enabled) {
                                  if (controls[index].dismissOnSwitch) {
                                    Navigator.of(context).pop();
                                    WidgetsBinding.instance
                                        .addPostFrameCallback((_) {
                                          onSwitchChanged(enabled);
                                        });
                                    return;
                                  }
                                  onSwitchChanged(enabled);
                                  if (context.mounted) {
                                    setMenuState(() {});
                                  }
                                },
                              ),
                            )
                          else
                            SizedBox(
                              key: ValueKey(
                                'playback_overflow_control_slot_$index',
                              ),
                              height: 40,
                              child: _PlayerOverflowActionRow(
                                icon: controls[index].icon,
                                label: controls[index].label,
                                onPressed: controls[index].onPressed == null
                                    ? null
                                    : () {
                                        controls[index].onPressed!.call();
                                        if (context.mounted) {
                                          setMenuState(() {});
                                        }
                                      },
                                trailing: controls[index].onPressed == null
                                    ? controls[index].build(
                                        () => setMenuState(() {}),
                                      )
                                    : null,
                              ),
                            ),
                        ],
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
    _overflowMenuFuture = future;
    unawaited(
      future.whenComplete(() {
        if (!mounted) return;
        if (identical(_overflowMenuFuture, future)) {
          _overflowMenuFuture = null;
          _startHideTimer();
        }
      }),
    );
  }

  Widget _buildOverflowButton(
    BuildContext anchorContext,
    List<
      ({
        String label,
        IconData icon,
        Widget Function(VoidCallback onChanged) build,
        VoidCallback? onPressed,
        bool Function()? switchValue,
        ValueChanged<bool>? onSwitchChanged,
        bool dismissOnSwitch,
      })
    >
    controls,
    double iconSize,
  ) {
    return _PlayerIconButton(
      key: const Key('playback_overflow_button'),
      icon: Icons.settings_rounded,
      tooltip: context.l10n.moreActions,
      onPressed: () => unawaited(_openOverflowMenu(anchorContext, controls)),
      constraints: BoxConstraints.tightFor(
        width: _transportHeight,
        height: _transportHeight,
      ),
      padding: EdgeInsets.zero,
      iconSize: iconSize,
    );
  }

  Widget _buildFullscreenControl(double iconSize) {
    final surfaceFullScreen = widget.onSurfaceFullScreen;
    // Inline surface fullscreen: separate buttons for surface fullscreen
    // (the browser viewport on web, the app window on desktop) and true
    // fullscreen (browser Fullscreen API / OS window fullscreen).
    if (!widget.isFullScreen && surfaceFullScreen != null && !_surfaceInMenu) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _PlayerIconButton(
            key: const Key('playback_surface_fullscreen_button'),
            icon: kIsWeb
                ? Icons.smart_display_rounded
                : Icons.fit_screen_rounded,
            tooltip: kIsWeb
                ? context.l10n.webFullscreen
                : context.l10n.windowFullscreen,
            onPressed: surfaceFullScreen,
            iconSize: iconSize,
          ),
          _PlayerIconButton(
            key: const Key('playback_fullscreen_button'),
            icon: widget.fullScreenIcon ?? Icons.fullscreen,
            tooltip: context.l10n.fullscreen,
            onPressed: widget.onTrueFullScreen ?? widget.onToggleFullScreen,
            iconSize: iconSize,
          ),
        ],
      );
    }
    return _PlayerIconButton(
      key: const Key('playback_fullscreen_button'),
      icon: widget.isFullScreen
          ? (widget.exitFullScreenIcon ?? Icons.fullscreen_exit)
          : (widget.fullScreenIcon ?? Icons.fullscreen),
      tooltip: widget.isFullScreen
          ? context.l10n.exitFullscreen
          : context.l10n.fullscreen,
      constraints: BoxConstraints.tightFor(
        width: _transportHeight,
        height: _transportHeight,
      ),
      onPressed: widget.isFullScreen
          ? widget.onToggleFullScreen
          : widget.onTrueFullScreen ?? widget.onToggleFullScreen,
      iconSize: widget.isFullScreen || _surfaceInMenu ? 24 : iconSize,
    );
  }

  Widget _buildSendDanmakuControl() {
    return _PlayerIconButton(
      icon: Icons.send_rounded,
      onPressed: _showDanmakuInput,
      tooltip: context.l10n.sendDanmaku,
    );
  }

  Future<void> _seekRelative(Duration offset) async {
    if (!widget.canControlPlayback || widget.isLive) return;
    final value = widget.controller.value;
    final duration = value.duration;
    if (duration <= Duration.zero) return;
    final target = value.position + offset;
    final clamped = target < Duration.zero
        ? Duration.zero
        : target > duration
        ? duration
        : target;
    await _seekFromUser(clamped);
  }

  void _handlePictureDoubleTap() {
    final x = _doubleTapX;
    _doubleTapX = null;
    if (x == null) return;
    final width = _viewportSize.width;
    // Preserve the familiar pause gesture on small inline players. Only
    // the outer quarters of a wide fullscreen picture act as seek zones.
    if (widget.isFullScreen &&
        width >= 500 &&
        (x < width * 0.25 || x > width * 0.75)) {
      if (!_showControls) setState(() => _showControls = true);
      unawaited(_seekRelative(Duration(seconds: x < width / 2 ? -10 : 10)));
      return;
    }
    unawaited(_togglePlayPause());
  }

  Duration _displayPosition(VideoPlayerValue value) {
    if (widget.isLive) {
      return livePlaybackPosition(
        playerPosition: value.position,
        liveStartedAt: widget.liveStartedAt,
      );
    }
    if (_isDragging && _dragStartPosition != null) return _dragStartPosition!;
    if (_awaitingSeek && _seekTarget != null) return _seekTarget!;
    if (!_isSliderDragging) return value.position;
    return Duration(milliseconds: _sliderDragValue.round());
  }

  // A distant prefetched segment must not make the gap look playable.
  double? _bufferedUntil(VideoPlayerValue value) {
    if (_isDragging ||
        _isSliderDragging ||
        _awaitingSeek ||
        value.duration <= Duration.zero) {
      return null;
    }
    for (final range in value.buffered) {
      if (range.start <= value.position && value.position < range.end) {
        return range.end.inMilliseconds
            .clamp(0, value.duration.inMilliseconds)
            .toDouble();
      }
    }
    return null;
  }

  Widget _buildTimeline(VideoPlayerValue value) {
    final duration = value.duration;
    final limit = max(1, duration.inMilliseconds).toDouble();
    final position = _displayPosition(value);
    final canSeek = widget.canControlPlayback && duration > Duration.zero;
    const step = Duration(seconds: 5);
    return Semantics(
      container: true,
      slider: true,
      enabled: canSeek,
      label: context.l10n.playbackProgress,
      value: [
        if (_isDragging || _isSliderDragging || _awaitingSeek)
          context.l10n.target,
        '${_formatDuration(position)} / ${_formatDuration(duration)}',
      ].join(' '),
      increasedValue: _formatDuration(
        position + step > duration ? duration : position + step,
      ),
      decreasedValue: _formatDuration(
        position < step ? Duration.zero : position - step,
      ),
      onIncrease: canSeek ? () => unawaited(_seekRelative(step)) : null,
      onDecrease: canSeek ? () => unawaited(_seekRelative(-step)) : null,
      child: SizedBox(
        height: _timelineHeight,
        child: _TimelinePreview(
          canSeek: canSeek,
          dragging: _isSliderDragging && !_awaitingSeek,
          duration: duration,
          current: value.position,
          target: position,
          visible: _showControls,
          onPointerDrag: (fraction) {
            // Tiny moves can precede Slider's tap recognition. Keep the last
            // position even if the gesture is accepted only on release.
            final target = _sliderPointerValue = fraction == null
                ? null
                : limit * fraction;
            if (target == null || !_isSliderDragging || _awaitingSeek) return;
            setState(() => _sliderDragValue = target);
          },
          // On a short inline video the preview would cover the caption.
          // The transport clock already previews the destination.
          showPreview:
              _currentSubtitle.isEmpty || _isDesktopMode || widget.isFullScreen,
          onKeyEvent: (_, event) {
            if (event is! KeyDownEvent ||
                !canSeek ||
                HardwareKeyboard.instance.isControlPressed ||
                HardwareKeyboard.instance.isAltPressed ||
                HardwareKeyboard.instance.isMetaPressed) {
              return KeyEventResult.ignored;
            }
            final key = event.logicalKey;
            if (key == LogicalKeyboardKey.space) {
              unawaited(_togglePlayPause());
            } else if (key == LogicalKeyboardKey.arrowLeft ||
                key == LogicalKeyboardKey.arrowRight) {
              final forward =
                  (key == LogicalKeyboardKey.arrowRight) ==
                  (Directionality.of(context) == TextDirection.ltr);
              unawaited(_seekRelative(forward ? step : -step));
            } else {
              return KeyEventResult.ignored;
            }
            _navigatingControls = true;
            _showDesktopControls();
            return KeyEventResult.handled;
          },
          child: AppSlider(
            key: const Key('playback_progress_slider'),
            value: position.inMilliseconds.clamp(0, limit).toDouble(),
            max: limit,
            secondaryTrackValue: _bufferedUntil(value),
            onChangeStart: canSeek ? _handleProgressChangeStart : null,
            onChanged: canSeek ? _handleProgressChanged : null,
            onChangeEnd: canSeek ? _handleProgressChangeEnd : null,
          ),
        ),
      ),
    );
  }

  Widget _buildClock(VideoPlayerValue value) => LayoutBuilder(
    builder: (context, bounds) {
      final preview = _isDragging || _isSliderDragging || _awaitingSeek;
      // Keep elapsed time visible on phones even with queue controls active.
      final showTotal =
          !widget.isLive &&
          bounds.maxWidth >= MediaQuery.textScalerOf(context).scale(124);
      const style = TextStyle(
        fontFeatures: [FontFeature.tabularFigures()],
        fontSize: 14,
        fontWeight: FontWeight.w500,
        color: Colors.white,
      );
      return Align(
        alignment: Alignment.centerLeft,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                playbackPositionLabel(
                  isLive: widget.isLive,
                  position: _displayPosition(value),
                  liveLabel: context.l10n.live,
                ),
                key: const Key('playback_position_clock'),
                style: preview
                    ? style.copyWith(
                        color: AppColors.playerAccentSoft,
                        fontWeight: FontWeight.w700,
                      )
                    : style,
              ),
              if (showTotal)
                Text(
                  '  /  ${_formatDuration(value.duration)}',
                  style: style.copyWith(color: Colors.white70),
                ),
            ],
          ),
        ),
      );
    },
  );

  void _handleProgressChangeStart(double value) {
    if (_interruptedGesture) return;
    _seekGeneration++;
    _seekTarget = null;
    _resetStall();
    _hideTimer?.cancel();
    setState(() {
      _isSliderDragging = true;
      _sliderDragValue = _sliderPointerValue ?? value;
      _showControls = true;
    });
  }

  // After a drag wins the gesture arena, Flutter can deliver a drag end
  // even for a pointer cancellation. Clear the preview before dispatch to
  // the recognizers, including gestures that began over the title bar.
  Widget _playerSurface({required Widget body}) => AppScaffold(
    backgroundColor: Colors.black,
    body: Listener(
      // Slider may first accept a short movement on pointer up. Keep the
      // interruption in force through the recognizers' release callbacks.
      onPointerDown: (event) {
        if (_gesturePointer != null) return;
        _gesturePointer = event.pointer;
        _interruptedGesture = false;
      },
      onPointerUp: (event) {
        if (_gesturePointer == event.pointer) _gesturePointer = null;
      },
      onPointerCancel: (event) {
        if (_gesturePointer == event.pointer) {
          _gesturePointer = null;
          _interruptedGesture = true;
        }
        _cancelHorizontalDrag();
        _sliderPointerValue = null;
        if (!_isSliderDragging || _pendingUserSeek == _seekGeneration) return;
        setState(() => _isSliderDragging = false);
        _startHideTimer();
      },
      child: body,
    ),
  );

  void _handleProgressChanged(double value) {
    if (!_isSliderDragging || _sliderPointerValue != null) return;
    setState(() => _sliderDragValue = value);
  }

  void _handleProgressChangeEnd(double value) {
    if (!_isSliderDragging) return;
    _sliderDragValue = _sliderPointerValue ?? value;
    _sliderPointerValue = null;
    unawaited(_seekFromUser(Duration(milliseconds: _sliderDragValue.round())));
  }

  KeyEventResult _handleDesktopKeyEvent(FocusNode node, KeyEvent event) {
    if (!_isDesktopMode ||
        event is! KeyDownEvent ||
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isAltPressed ||
        HardwareKeyboard.instance.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    unawaited(_restoreAutoplayAudio());
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.tab || !node.hasPrimaryFocus) {
      _navigatingControls = true;
      _showDesktopControls();
      // Let Tab advance focus and Space activate the focused button.
      if (key == LogicalKeyboardKey.tab || key == LogicalKeyboardKey.space) {
        return KeyEventResult.ignored;
      }
    }
    if (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.keyK) {
      if (!widget.canControlPlayback || widget.isLive) {
        return KeyEventResult.ignored;
      }
      _togglePlayPause();
      return KeyEventResult.handled;
    }
    final seconds = switch (key) {
      LogicalKeyboardKey.arrowLeft => -5,
      LogicalKeyboardKey.arrowRight => 5,
      LogicalKeyboardKey.keyJ => -10,
      LogicalKeyboardKey.keyL => 10,
      _ => null,
    };
    if (seconds != null) {
      if (!widget.canControlPlayback || widget.isLive) {
        return KeyEventResult.ignored;
      }
      _showDesktopControls();
      unawaited(_seekRelative(Duration(seconds: seconds)));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _showDesktopControls();
      _setPlayerVolume(widget.controller.value.volume + 0.05);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _showDesktopControls();
      _setPlayerVolume(widget.controller.value.volume - 0.05);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyM) {
      _showDesktopControls();
      _toggleMute();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyF && widget.onToggleFullScreen != null) {
      widget.onToggleFullScreen?.call();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape &&
        widget.isFullScreen &&
        widget.onToggleFullScreen != null) {
      widget.onToggleFullScreen?.call();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyP &&
        widget.onPictureInPictureChanged != null) {
      widget.onPictureInPictureChanged?.call(!_pictureInPictureActive);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _onHorizontalDragStart(DragStartDetails details) {
    if (_isDesktopMode || _interruptedGesture) return;
    if (!widget.canControlPlayback || widget.isLive) return;
    _seekGeneration++;
    _seekTarget = null;
    _resetStall();
    _isSliderDragging = false;
    _isDragging = true;
    _dragStartPosition = widget.controller.value.position;
    _hideTimer?.cancel();
    setState(() {
      _showControls = true;
      _dragLabel = _formatDuration(_dragStartPosition!);
      _dragIcon = Icons.fast_forward;
    });
  }

  void _onHorizontalDragUpdate(DragUpdateDetails details) {
    if (_isDesktopMode) return;
    if (!widget.canControlPlayback || widget.isLive) return;
    if (_dragStartPosition == null) return;

    final duration = widget.controller.value.duration.inMilliseconds.toDouble();
    final deltaMs = details.primaryDelta! * 200;

    final currentMs = _dragStartPosition!.inMilliseconds.toDouble();
    final newPosMs = (currentMs + deltaMs).clamp(0.0, duration);
    _dragStartPosition = Duration(milliseconds: newPosMs.toInt());

    setState(() {
      _dragLabel = _formatDuration(_dragStartPosition!);
      _dragIcon = details.primaryDelta! > 0
          ? Icons.fast_forward
          : Icons.fast_rewind;
    });
  }

  void _onHorizontalDragEnd(DragEndDetails details) {
    if (_isDesktopMode) return;
    if (!widget.canControlPlayback || widget.isLive) return;
    if (_dragStartPosition != null) {
      unawaited(_seekFromUser(_dragStartPosition!));
    }
    _cancelHorizontalDrag();
  }

  void _cancelHorizontalDrag() {
    if (!_isDragging) return;
    _isDragging = false;
    _dragStartPosition = null;
    _startHideTimer();
    setState(() {
      _dragLabel = '';
    });
  }

  void _onVerticalDragStart(DragStartDetails details) async {
    if (_isDesktopMode) return;
    if (_playedOriginal) setState(_resetStall);
    _isVerticalDragging = true;
    final width = MediaQuery.of(context).size.width;
    final isLeft = details.globalPosition.dx < width / 2;

    if (isLeft) {
      if (!_isDesktopMode) {
        try {
          _dragStartBrightness = await ScreenBrightness().application;
          if (!_isVerticalDragging) return;
          setState(() {
            _dragIcon = Icons.brightness_6;
            _dragLabel = context.l10n.brightness;
          });
        } catch (e) {
          debugPrint('Brightness get error: $e');
        }
      }
    } else {
      try {
        _dragStartVolume = await VolumeController.instance.getVolume();
      } catch (e) {
        _dragStartVolume = widget.controller.value.volume;
      }
      if (!_isVerticalDragging) return;
      await widget.controller.setVolume(_dragStartVolume!.clamp(0.0, 1.0));
      setState(() {
        _dragIcon = Icons.volume_up;
        _dragLabel = context.l10n.volume;
      });
    }
    _showControls = true;
  }

  void _onVerticalDragUpdate(DragUpdateDetails details) async {
    if (_isDesktopMode) return;
    if (!_isVerticalDragging) return;
    final delta = details.primaryDelta! / -200; // Up is negative, so invert

    if (_dragStartBrightness != null) {
      // Platform check before setting brightness
      if (!_isDesktopMode) {
        final newVal = (_dragStartBrightness! + delta).clamp(0.0, 1.0);
        try {
          await ScreenBrightness().setApplicationScreenBrightness(newVal);
          if (!_isVerticalDragging) return;
          _dragStartBrightness = newVal; // accumulate
          setState(() {
            _dragLabel = context.l10n.brightnessPercent((newVal * 100).toInt());
          });
        } catch (e) {
          debugPrint('Brightness set error: $e');
        }
      }
    } else if (_dragStartVolume != null) {
      final newVal = (_dragStartVolume! + delta).clamp(0.0, 1.0);

      try {
        await VolumeController.instance.setVolume(newVal);
      } catch (e) {
        // System volume is unavailable on some desktop targets.
      }
      await widget.controller.setVolume(newVal);
      unawaited(_persistVolume(newVal));

      if (!_isVerticalDragging) return;
      _dragStartVolume = newVal;
      setState(() {
        _dragLabel = context.l10n.volumePercent((newVal * 100).toInt());
      });
    }
  }

  void _onVerticalDragEnd(DragEndDetails details) {
    _isVerticalDragging = false;
    _dragStartBrightness = null;
    _dragStartVolume = null;

    _startHideTimer();

    // Force immediate hide first to clear icon
    if (mounted) {
      setState(() {
        _dragLabel = '';
      });
    }
  }

  void _onVerticalDragCancel() {
    _isVerticalDragging = false;
    _dragStartBrightness = null;
    _dragStartVolume = null;

    _startHideTimer();

    if (mounted) {
      setState(() {
        _dragLabel = '';
      });
    }
  }

  String _formatDuration(Duration duration) {
    return formatPlayerDuration(duration);
  }

  void _rememberAudibleVolume() {
    final volume = widget.controller.value.volume;
    if (volume.isFinite && volume > 0.01) {
      _lastAudibleVolume = volume.clamp(0.0, 1.0).toDouble();
    }
  }

  Future<void> _restorePersistedVolume() async {
    try {
      final preferences = widget.volumePreferences.value;
      _lastAudibleVolume = preferences.lastAudibleVolume;
      await (widget.browserAutoplay?.applyPreferredVolume(widget.controller) ??
          widget.controller.setVolume(preferences.volume));
      if (mounted) setState(() {});
    } catch (e) {
      debugPrint('Restore player volume failed: $e');
      _rememberAudibleVolume();
    }
  }

  Future<void> _persistVolume(double volume) async {
    try {
      await widget.volumePreferences.save(
        volume: volume,
        lastAudibleVolume: _lastAudibleVolume,
      );
    } catch (e) {
      debugPrint('Persist player volume failed: $e');
    }
  }

  IconData _volumeIcon(double volume) {
    if (volume <= 0.01) return Icons.volume_off_rounded;
    if (volume < 0.5) return Icons.volume_down_rounded;
    return Icons.volume_up_rounded;
  }

  Future<void> _setPlayerVolume(double volume) async {
    final nextVolume = volume.clamp(0.0, 1.0);
    if (nextVolume > 0.01) _lastAudibleVolume = nextVolume;
    await widget.controller.setVolume(nextVolume);
    unawaited(_persistVolume(nextVolume));
    _startHideTimer();
    if (mounted) setState(() {});
  }

  Future<void> _toggleMute() async {
    final currentVolume = widget.controller.value.volume;
    if (currentVolume > 0.01) {
      _lastAudibleVolume = currentVolume.clamp(0.0, 1.0).toDouble();
      await _setPlayerVolume(0);
    } else {
      await _setPlayerVolume(
        _lastAudibleVolume <= 0.01
            ? 1.0
            : _lastAudibleVolume.clamp(0.0, 1.0).toDouble(),
      );
    }
  }

  void _showVolumeMenu(double buttonSize) {
    _volumeOverlayHideTimer?.cancel();
    _hideTimer?.cancel();
    if (_volumeOverlayEntry == null) _openVolumeMenu(buttonSize);
  }

  void _openVolumeMenu(double buttonSize) {
    final anchorBox =
        _volumeAnchorKey.currentContext?.findRenderObject() as RenderBox?;
    final overlayBox =
        Navigator.of(
              context,
              rootNavigator: true,
            ).overlay?.context.findRenderObject()
            as RenderBox?;
    if (anchorBox == null || !anchorBox.hasSize || overlayBox == null) return;
    final overlay = Overlay.of(context, rootOverlay: true);

    final anchorTopLeft = anchorBox.localToGlobal(
      Offset.zero,
      ancestor: overlayBox,
    );
    const menuSize = Size(44, 132);
    final left = (anchorTopLeft.dx + (buttonSize - menuSize.width) / 2)
        .clamp(0.0, max(0.0, overlayBox.size.width - menuSize.width))
        .toDouble();
    final top = (anchorTopLeft.dy - menuSize.height)
        .clamp(0.0, max(0.0, overlayBox.size.height - menuSize.height))
        .toDouble();

    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => Positioned(
        left: left,
        top: top,
        child: MouseRegion(
          key: const Key('desktop_volume_menu_hover_region'),
          onEnter: (_) {
            _isVolumeMenuHovered = true;
            _volumeOverlayHideTimer?.cancel();
          },
          onHover: (_) {
            _isVolumeMenuHovered = true;
            _volumeOverlayHideTimer?.cancel();
          },
          onExit: (_) {
            _isVolumeMenuHovered = false;
            _scheduleVolumeMenuHide();
          },
          child: Material(
            color: AppColors.playerScrim,
            elevation: 8,
            borderRadius: BorderRadius.circular(6),
            child: SizedBox(
              width: menuSize.width,
              height: menuSize.height,
              child: _buildVolumeSlider(),
            ),
          ),
        ),
      ),
    );
    _volumeOverlayEntry = entry;
    overlay.insert(entry);
  }

  Widget _buildVolumeSlider() => ValueListenableBuilder<VideoPlayerValue>(
    valueListenable: widget.controller,
    builder: (context, value, _) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: SliderTheme(
        data: SliderTheme.of(context).copyWith(
          trackHeight: 3,
          activeTrackColor: AppColors.playerAccent,
          inactiveTrackColor: Colors.white24,
          thumbColor: Colors.white,
          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
          overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
        ),
        child: RotatedBox(
          quarterTurns: 3,
          child: Slider(
            key: const Key('desktop_volume_slider'),
            value: value.volume.clamp(0.0, 1.0).toDouble(),
            min: 0,
            max: 1,
            onChangeStart: (_) {
              _isVolumeSliderDragging = true;
              _volumeOverlayHideTimer?.cancel();
            },
            onChanged: _setPlayerVolume,
            onChangeEnd: (_) {
              _isVolumeSliderDragging = false;
              if (!_isVolumeControlHovered) _scheduleVolumeMenuHide();
            },
          ),
        ),
      ),
    ),
  );

  void _closeVolumeMenu() {
    _volumeOverlayHideTimer?.cancel();
    _isVolumeButtonHovered = false;
    _isVolumeMenuHovered = false;
    final entry = _volumeOverlayEntry;
    _volumeOverlayEntry = null;
    entry?.remove();
    entry?.dispose();
  }

  void _scheduleVolumeMenuHide() {
    _volumeOverlayHideTimer?.cancel();
    _volumeOverlayHideTimer = Timer(playerControlHoverDismissDelay, () {
      if (_isVolumeControlHovered || _isVolumeSliderDragging) return;
      _closeVolumeMenu();
      if (_isDesktopMode) {
        _scheduleDesktopControlsHide();
      } else {
        _startHideTimer();
      }
    });
  }

  Widget _buildHoverVolumeControl(
    VideoPlayerValue videoValue, {
    required double iconSize,
    VoidCallback? onChanged,
  }) {
    // Keep every bottom-bar control on the same 40px grid so the icon
    // rhythm and tap targets stay uniform.
    const buttonSize = 40.0;
    return MouseRegion(
      key: _volumeAnchorKey,
      onEnter: (_) {
        _isVolumeButtonHovered = true;
        _showVolumeMenu(buttonSize);
      },
      onHover: (_) {
        _isVolumeButtonHovered = true;
        _showVolumeMenu(buttonSize);
      },
      onExit: (_) {
        _isVolumeButtonHovered = false;
        _scheduleVolumeMenuHide();
      },
      child: _PlayerIconButton(
        key: const Key('desktop_volume_button'),
        tooltip: videoValue.volume <= 0.01
            ? context.l10n.unmute
            : context.l10n.mute,
        icon: _volumeIcon(videoValue.volume),
        padding: EdgeInsets.zero,
        constraints: BoxConstraints.tightFor(width: buttonSize, height: 40),
        iconSize: iconSize,
        showTooltip: false,
        onPressed: () async {
          await _toggleMute();
          onChanged?.call();
        },
      ),
    );
  }

  void _showSubtitleMenu() {
    final controller = widget.controller;
    final identity = widget.playbackResourceIdentity;
    final embedded = controller.embeddedSubtitles;
    final labels = <String, String>{
      if (_hasExternalSubtitles)
        for (final e in widget.subtitles!.entries)
          e.key: subtitleDisplayLabel(e.key, e.value)
      else if (embedded != null)
        for (final track in embedded.embeddedSubtitleTracks)
          track.id: track.label,
    };
    if (labels.isEmpty) return;
    final selected = _hasExternalSubtitles
        ? (_subtitlesDisabled ? null : _selectedSubtitleKey)
        : embedded?.selectedEmbeddedSubtitleTrackId;

    void choose(String? key) {
      // A room switch can replace the player while the sheet is visible.
      if (mounted &&
          widget.controller == controller &&
          widget.playbackResourceIdentity == identity) {
        _selectSubtitle(key);
      }
    }

    showAppBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.playerSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => AppSafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.86,
          ),
          child: AppSingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.closed_caption_rounded,
                        color: Colors.white,
                        size: 22,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          context.l10n.chooseSubtitles,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      AppIconButton(
                        tooltip: context.l10n.close,
                        onPressed: () => Navigator.pop(context),
                        icon: Icons.close_rounded,
                      ),
                    ],
                  ),
                ),
                _PlayerSubtitleSelectionRow(
                  icon: Icons.subtitles_off_rounded,
                  label: context.l10n.disableSubtitles,
                  selected: selected == null,
                  onPressed: () {
                    choose(null);
                    Navigator.pop(context);
                  },
                ),
                for (final e in labels.entries)
                  _PlayerSubtitleSelectionRow(
                    icon: Icons.closed_caption_rounded,
                    label: e.value,
                    selected: selected == e.key,
                    onPressed: () {
                      choose(e.key);
                      Navigator.pop(context);
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showOverlaySettings(_OverlaySettingsSection section) {
    if (widget.overlayPreferences == null) return;
    showAppBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.playerSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => AppSafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.86,
          ),
          child: AppSingleChildScrollView(
            child: _buildOverlaySettingsSection(context, section: section),
          ),
        ),
      ),
    );
  }

  void _showSubtitleSettings() =>
      _showOverlaySettings(_OverlaySettingsSection.subtitle);

  void _showVideoDanmakuSettings() =>
      _showOverlaySettings(_OverlaySettingsSection.videoDanmaku);

  void _showChatDanmakuSettings() =>
      _showOverlaySettings(_OverlaySettingsSection.chatDanmaku);

  Widget _buildOverlaySettingsSection(
    BuildContext context, {
    required _OverlaySettingsSection section,
  }) {
    final preferences = widget.overlayPreferences;
    if (preferences == null) return const SizedBox.shrink();
    PlaybackOverlayPreferenceValues updateDanmakuStyle(
      PlaybackOverlayPreferenceValues values,
      DanmakuOverlayStyle Function(DanmakuOverlayStyle style) update,
    ) => switch (section) {
      _OverlaySettingsSection.videoDanmaku => values.copyWith(
        videoDanmakuStyle: update(values.videoDanmakuStyle),
      ),
      _OverlaySettingsSection.chatDanmaku => values.copyWith(
        chatDanmakuStyle: update(values.chatDanmakuStyle),
      ),
      _OverlaySettingsSection.subtitle => values,
    };
    Widget slider({
      required String label,
      required double value,
      required double min,
      required double max,
      required PlaybackOverlayPreferenceValues Function(
        PlaybackOverlayPreferenceValues style,
        double value,
      )
      update,
      String Function(double value)? valueLabel,
    }) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    style: const TextStyle(color: Colors.white),
                  ),
                ),
                Text(
                  valueLabel?.call(value) ?? value.toStringAsFixed(0),
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ],
            ),
            Slider(
              value: value,
              min: min,
              max: max,
              divisions: ((max - min) * 10).round(),
              onChanged: (next) =>
                  unawaited(preferences.save(update(preferences.value, next))),
            ),
          ],
        ),
      );
    }

    return ListenableBuilder(
      listenable: preferences,
      builder: (context, _) {
        final values = preferences.value;
        final danmakuStyle = switch (section) {
          _OverlaySettingsSection.videoDanmaku => values.videoDanmakuStyle,
          _OverlaySettingsSection.chatDanmaku => values.chatDanmakuStyle,
          _OverlaySettingsSection.subtitle => const DanmakuOverlayStyle(),
        };
        return ExpansionTile(
          key: const Key('playback_overlay_settings'),
          initiallyExpanded: true,
          tilePadding: const EdgeInsets.symmetric(horizontal: 16),
          title: Text(
            section == _OverlaySettingsSection.subtitle
                ? context.l10n.subtitleSettings
                : section == _OverlaySettingsSection.videoDanmaku
                ? context.l10n.videoDanmakuSettings
                : context.l10n.chatDanmakuSettings,
            style: const TextStyle(color: Colors.white),
          ),
          iconColor: Colors.white,
          collapsedIconColor: Colors.white70,
          children: [
            if (section == _OverlaySettingsSection.subtitle) ...[
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 4,
                  ),
                  child: Text(
                    context.l10n.subtitleStyle,
                    style: const TextStyle(color: Colors.white70),
                  ),
                ),
              ),
              slider(
                label: context.l10n.subtitleSize,
                value: values.subtitleFontSize,
                min: 12,
                max: 48,
                update: (s, v) => s.copyWith(subtitleFontSize: v),
              ),
              slider(
                label: context.l10n.subtitleOpacity,
                value: values.subtitleOpacity,
                min: 0,
                max: 1,
                update: (s, v) => s.copyWith(subtitleOpacity: v),
                valueLabel: (v) => '${(v * 100).round()}%',
              ),
              slider(
                label: context.l10n.subtitleBackground,
                value: values.subtitleBackgroundOpacity,
                min: 0,
                max: 1,
                update: (s, v) => s.copyWith(subtitleBackgroundOpacity: v),
                valueLabel: (v) => '${(v * 100).round()}%',
              ),
              slider(
                label: context.l10n.subtitlePosition,
                value: values.subtitleBottom,
                min: 0,
                max: 0.3,
                update: (s, v) => s.copyWith(subtitleBottom: v),
                valueLabel: (v) => '${(v * 100).round()}%',
              ),
              _buildColorSelector(
                context,
                label: context.l10n.subtitleColor,
                value: Color(_overlayStyle.subtitleColor),
                onChanged: (color) => unawaited(
                  preferences.save(
                    preferences.value.copyWith(subtitleColor: color.toARGB32()),
                  ),
                ),
              ),
              _buildColorSelector(
                context,
                label: context.l10n.subtitleBackgroundColor,
                value: Color(_overlayStyle.subtitleBackgroundColor),
                onChanged: (color) => unawaited(
                  preferences.save(
                    preferences.value.copyWith(
                      subtitleBackgroundColor: color.toARGB32(),
                    ),
                  ),
                ),
              ),
              slider(
                label: context.l10n.subtitleOutline,
                value: values.subtitleOutlineWidth,
                min: 0,
                max: 6,
                update: (s, v) => s.copyWith(subtitleOutlineWidth: v),
                valueLabel: (v) => v.toStringAsFixed(1),
              ),
            ],
            if (section != _OverlaySettingsSection.subtitle) ...[
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 4,
                  ),
                  child: Text(
                    section == _OverlaySettingsSection.videoDanmaku
                        ? context.l10n.videoDanmakuStyle
                        : context.l10n.chatDanmakuStyle,
                    style: const TextStyle(color: Colors.white70),
                  ),
                ),
              ),
              slider(
                label: context.l10n.danmakuSize,
                value: danmakuStyle.fontSize,
                min: 12,
                max: 64,
                update: (s, v) => updateDanmakuStyle(
                  s,
                  (style) => style.copyWith(fontSize: v),
                ),
              ),
              slider(
                label: context.l10n.danmakuOpacity,
                value: danmakuStyle.opacity,
                min: 0,
                max: 1,
                update: (s, v) => updateDanmakuStyle(
                  s,
                  (style) => style.copyWith(opacity: v),
                ),
                valueLabel: (v) => '${(v * 100).round()}%',
              ),
              slider(
                label: context.l10n.danmakuSpeed,
                value: danmakuStyle.duration,
                min: 3,
                max: 20,
                update: (s, v) => updateDanmakuStyle(
                  s,
                  (style) => style.copyWith(duration: v),
                ),
                valueLabel: (v) => '${v.toStringAsFixed(0)}s',
              ),
              slider(
                label: context.l10n.danmakuArea,
                value: danmakuStyle.area,
                min: 0.1,
                max: 1,
                update: (s, v) =>
                    updateDanmakuStyle(s, (style) => style.copyWith(area: v)),
                valueLabel: (v) => '${(v * 100).round()}%',
              ),
              slider(
                label: context.l10n.danmakuOutline,
                value: danmakuStyle.strokeWidth,
                min: 0,
                max: 6,
                update: (s, v) => updateDanmakuStyle(
                  s,
                  (style) => style.copyWith(strokeWidth: v),
                ),
                valueLabel: (v) => v.toStringAsFixed(1),
              ),
              SwitchListTile(
                value: danmakuStyle.massiveMode,
                title: Text(
                  context.l10n.danmakuMassiveMode,
                  style: const TextStyle(color: Colors.white),
                ),
                onChanged: (value) => unawaited(
                  preferences.save(
                    updateDanmakuStyle(
                      values,
                      (style) => style.copyWith(massiveMode: value),
                    ),
                  ),
                ),
              ),
              for (final entry in <(String, bool, ValueChanged<bool>)>[
                (
                  context.l10n.danmakuTop,
                  !danmakuStyle.hideTop,
                  (v) => unawaited(
                    preferences.save(
                      updateDanmakuStyle(
                        values,
                        (style) => style.copyWith(hideTop: !v),
                      ),
                    ),
                  ),
                ),
                (
                  context.l10n.danmakuBottom,
                  !danmakuStyle.hideBottom,
                  (v) => unawaited(
                    preferences.save(
                      updateDanmakuStyle(
                        values,
                        (style) => style.copyWith(hideBottom: !v),
                      ),
                    ),
                  ),
                ),
                (
                  context.l10n.danmakuScroll,
                  !danmakuStyle.hideScroll,
                  (v) => unawaited(
                    preferences.save(
                      updateDanmakuStyle(
                        values,
                        (style) => style.copyWith(hideScroll: !v),
                      ),
                    ),
                  ),
                ),
              ])
                SwitchListTile(
                  value: entry.$2,
                  title: Text(
                    entry.$1,
                    style: const TextStyle(color: Colors.white),
                  ),
                  onChanged: entry.$3,
                ),
            ],
            TextButton.icon(
              onPressed: () => unawaited(preferences.reset()),
              icon: const Icon(Icons.restore_rounded),
              label: Text(context.l10n.resetOverlaySettings),
            ),
          ],
        );
      },
    );
  }

  Widget _buildColorSelector(
    BuildContext context, {
    required String label,
    required Color value,
    required ValueChanged<Color> onChanged,
  }) {
    const colors = <Color>[
      Colors.white,
      Colors.yellow,
      Colors.cyan,
      Colors.lightGreen,
      AppColors.warning,
      AppColors.danger,
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(label, style: const TextStyle(color: Colors.white)),
          ),
          for (final color in colors)
            Padding(
              padding: const EdgeInsets.only(left: 7),
              child: Semantics(
                label: label,
                button: true,
                selected: value.toARGB32() == color.toARGB32(),
                child: InkWell(
                  onTap: () => onChanged(color),
                  borderRadius: BorderRadius.circular(14),
                  child: Container(
                    width: 22,
                    height: 22,
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: value.toARGB32() == color.toARGB32()
                            ? Colors.white
                            : Colors.white38,
                        width: value.toARGB32() == color.toARGB32() ? 2 : 1,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  List<Shadow> get _subtitleShadows {
    final width = _overlayStyle.subtitleOutlineWidth;
    if (width <= 0) return const [];
    return [
      Shadow(offset: Offset(width, 0), blurRadius: width, color: Colors.black),
      Shadow(offset: Offset(-width, 0), blurRadius: width, color: Colors.black),
      Shadow(offset: Offset(0, width), blurRadius: width, color: Colors.black),
      Shadow(offset: Offset(0, -width), blurRadius: width, color: Colors.black),
    ];
  }

  Widget _buildDanmakuOverlay(
    DanmakuOrigin source,
    DanmakuOverlayStyle style,
    bool enabled,
  ) {
    final sourceKey = source == DanmakuOrigin.video ? 'video' : 'chat';
    return DanmakuOverlay(
      key: ValueKey(
        '${sourceKey}_danmaku_${style.fontSize}_${style.opacity}_'
        '${style.duration}_${style.area}_${style.strokeWidth}_'
        '${style.massiveMode}_${style.hideTop}_${style.hideBottom}_'
        '${style.hideScroll}',
      ),
      videoController: widget.controller,
      danmakuList: widget.danmakuController?.items ?? const [],
      origin: source,
      isEnabled: enabled,
      option: _danmakuOption(style),
    );
  }

  Widget _buildVideoContent(VideoPlayerValue videoValue) {
    final aspectRatio = videoValue.aspectRatio > 0
        ? videoValue.aspectRatio
        : 16 / 9;
    return LayoutBuilder(
      builder: (context, stage) => Center(
        child: AspectRatio(
          aspectRatio: aspectRatio,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final contentHeight = constraints.maxHeight;
              final letterbox = max(0.0, (stage.maxHeight - contentHeight) / 2);
              final inset = widget.isFullScreen
                  ? MediaQuery.paddingOf(context)
                  : EdgeInsets.zero;
              // Captions belong to the decoded picture. Count only the
              // controls that actually overlap it, including gesture insets.
              final bottomEdge = max(
                0.0,
                inset.bottom +
                    (_showControls
                        ? _transportHeight +
                              6 +
                              (widget.isLive ? 0 : _timelineHeight)
                        : 0) -
                    letterbox,
              );
              final topEdge = max(
                0.0,
                inset.top +
                    (_cueInHeader && _hasCue
                        ? (widget.isFullScreen ? 54 : 44)
                        : _showControls
                        ? (widget.isFullScreen ? 54 : 36)
                        : 0) -
                    letterbox,
              );
              final preferredBottom = max(
                max(8.0, bottomEdge + (_showControls ? 20.0 : 0.0)),
                bottomEdge + contentHeight * _overlayStyle.subtitleBottom,
              );
              final subtitleBottom = min(
                preferredBottom,
                max(bottomEdge, contentHeight - topEdge - 52),
              );
              final captionHeight = max(
                0.0,
                contentHeight - topEdge - subtitleBottom,
              );
              final captionWidth = max(
                1.0,
                constraints.maxWidth - 40 - inset.horizontal,
              );
              // Give the text its final line width before FittedBox scales it
              // down. Wrapping at the original size first can squeeze a long
              // bilingual cue into a narrow column with empty space either side.
              final lineHeight = _overlayStyle.subtitleFontSize * 1.2;
              final reflow = ((lineHeight * 4 + 8) / max(1.0, captionHeight))
                  .clamp(1.0, 1.65);
              return Stack(
                fit: StackFit.expand,
                children: [
                  // The web platform view can claim a single tap before the
                  // picture gestures above it. Keep native desktop controls
                  // intact and route mobile gestures through this player.
                  IgnorePointer(
                    ignoring: kIsWeb && !_isDesktopMode,
                    child: VideoPlayer(widget.controller),
                  ),
                  Positioned.fill(
                    child: IgnorePointer(
                      child: ExcludeSemantics(
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            _buildDanmakuOverlay(
                              DanmakuOrigin.video,
                              _overlayStyle.videoDanmakuStyle,
                              _showVideoDanmaku,
                            ),
                            _buildDanmakuOverlay(
                              DanmakuOrigin.chat,
                              _overlayStyle.chatDanmakuStyle,
                              _showChatDanmaku,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (_currentSubtitle.isNotEmpty && captionHeight > 0)
                    Positioned(
                      left: 12 + inset.left,
                      right: 12 + inset.right,
                      bottom: subtitleBottom,
                      child: Align(
                        alignment: Alignment.center,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: captionHeight),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: DecoratedBox(
                              key: const Key('playback_caption'),
                              decoration: BoxDecoration(
                                color: subtitleBackgroundColor(
                                  _overlayStyle.subtitleBackgroundOpacity,
                                  color: _overlayStyle.subtitleBackgroundColor,
                                ),
                                borderRadius: BorderRadius.circular(3),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxWidth: captionWidth * reflow,
                                  ),
                                  child: Text(
                                    _currentSubtitle,
                                    textScaler: const TextScaler.linear(1),
                                    style: TextStyle(
                                      color: Color(_overlayStyle.subtitleColor)
                                          .withValues(
                                            alpha:
                                                _overlayStyle.subtitleOpacity,
                                          ),
                                      fontSize: _overlayStyle.subtitleFontSize,
                                      height: 1.2,
                                      shadows: _subtitleShadows,
                                    ),
                                    textAlign: TextAlign.center,
                                    maxLines: 12,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  PlaybackDiagnosticsSnapshot _playbackDiagnosticsSnapshot() {
    final value = widget.controller.value;
    return PlaybackDiagnosticsSnapshot(
      capturedAt: DateTime.now(),
      title: widget.title,
      isLive: widget.isLive,
      isInitialized: value.isInitialized,
      isPlaying: value.isPlaying,
      isBuffering: value.isBuffering,
      isCompleted: value.isCompleted,
      isLooping: value.isLooping,
      position: value.position,
      duration: value.duration,
      buffered: [
        for (final range in value.buffered)
          PlaybackBufferRange(start: range.start, end: range.end),
      ],
      viewportSize: _viewportSize,
      videoSize: value.size,
      volume: value.volume,
      playbackSpeed: value.playbackSpeed,
      errorDescription: value.errorDescription,
      context: widget.diagnosticsProvider?.call() ?? widget.diagnostics,
    );
  }

  Future<void> _copyPlaybackDebugInfo() async {
    await Clipboard.setData(
      ClipboardData(text: _playbackDiagnosticsSnapshot().toPrettyJson()),
    );
    if (!mounted) return;
    AppNotifications.showInfo(
      context,
      context.l10n.playbackDebugInfoCopied,
      duration: const Duration(seconds: 1),
    );
  }

  Future<void> _changeContextMenuPlayMode({
    required bool loop,
    required bool shuffle,
    required Future<bool> Function(bool enabled)? callback,
  }) async {
    if (_playModeChangePending || callback == null) return;
    setState(() => _playModeChangePending = true);
    var changed = false;
    try {
      changed = await callback(loop || shuffle);
    } finally {
      if (mounted) {
        setState(() {
          _playModeChangePending = false;
          if (changed) {
            _loopPlaybackOverride = loop;
            _shufflePlaybackOverride = shuffle;
          }
        });
      }
    }
  }

  Future<void> _showPlaybackContextMenu(Offset globalPosition) async {
    _hideTimer?.cancel();
    if (mounted && !_showControls) {
      setState(() => _showControls = true);
    }
    final action = await showPlaybackContextMenu(
      context: context,
      globalPosition: globalPosition,
      state: PlaybackContextMenuState(
        isLive: widget.isLive,
        loopEnabled: _loopPlayback,
        shuffleEnabled: _shufflePlayback,
        canChangePlayMode:
            widget.canChangePlayMode &&
            !_playModeChangePending &&
            widget.onLoopPlaybackChanged != null &&
            widget.onShufflePlaybackChanged != null,
        detailedStatisticsVisible: _showDetailedStatistics,
        canSync: widget.onSync != null,
        canReloadSource: widget.onReloadPlayback != null,
        canUseProxy: widget.onUseProxy != null,
        canEnterPictureInPicture: widget.onPictureInPictureChanged != null,
      ),
    );
    if (!mounted || action == null) {
      _startHideTimer();
      return;
    }
    switch (action) {
      case PlaybackContextMenuAction.toggleLoop:
        await _changeContextMenuPlayMode(
          loop: !_loopPlayback,
          shuffle: false,
          callback: widget.onLoopPlaybackChanged,
        );
        break;
      case PlaybackContextMenuAction.toggleShuffle:
        await _changeContextMenuPlayMode(
          loop: false,
          shuffle: !_shufflePlayback,
          callback: widget.onShufflePlaybackChanged,
        );
        break;
      case PlaybackContextMenuAction.sync:
        widget.onSync?.call();
        break;
      case PlaybackContextMenuAction.reloadSource:
        widget.onReloadPlayback?.call();
        break;
      case PlaybackContextMenuAction.useProxy:
        widget.onUseProxy?.call();
        break;
      case PlaybackContextMenuAction.pictureInPicture:
        widget.onPictureInPictureChanged?.call(!_pictureInPictureActive);
        break;
      case PlaybackContextMenuAction.copyDebugInfo:
        await _copyPlaybackDebugInfo();
        break;
      case PlaybackContextMenuAction.toggleDetailedStatistics:
        setState(() {
          _showDetailedStatistics = !_showDetailedStatistics;
        });
        break;
    }
    _startHideTimer();
  }

  void _showDanmakuInput() {
    final textController = TextEditingController();
    // The sheet owns the field for its lifetime; dispose once it closes so
    // repeated danmaku sends do not leak a controller each time.
    showAppBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      clipBehavior: Clip.none,
      useSafeArea: false,
      showDragHandle: false,
      builder: (context) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(context).viewInsets.bottom,
        ),
        child: AppPanelSurface(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          clipBehavior: Clip.antiAlias,
          color: AppColors.playerSurface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          child: AppSafeArea(
            child: Row(
              children: [
                Expanded(
                  child: AppTextField(
                    controller: textController,
                    label: context.l10n.danmaku,
                    showLabel: false,
                    hintText: context.l10n.danmakuHint,
                    prefixIcon: Icons.subtitles_rounded,
                    style: const TextStyle(color: Colors.white),
                    fillColor: Colors.white.withValues(alpha: 0.08),
                    enabledBorderSide: BorderSide(
                      color: Colors.white.withValues(alpha: 0.14),
                    ),
                    focusedBorderSide: const BorderSide(
                      color: AppColors.playerAccent,
                      width: 1.4,
                    ),
                    showClearButton: true,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (value) {
                      if (value.trim().isNotEmpty) {
                        widget.onSendDanmaku?.call(value.trim());
                        Navigator.pop(context);
                      }
                    },
                    autofocus: true,
                    smartDashesType: SmartDashesType.disabled,
                    smartQuotesType: SmartQuotesType.disabled,
                  ),
                ),
                AppIconButton(
                  icon: Icons.send,
                  tooltip: context.l10n.send,
                  style: AppIconButtonStyle.tonal,
                  onPressed: () {
                    if (textController.text.trim().isNotEmpty) {
                      widget.onSendDanmaku?.call(textController.text.trim());
                      Navigator.pop(context);
                    }
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    ).whenComplete(textController.dispose);
  }

  bool get _hasCue =>
      _isDragging ||
      (_bufferingDelay?.isActive == false &&
          (widget.controller.value.isBuffering || _awaitingSeek) &&
          !widget.controller.value.hasError &&
          !_isVerticalDragging &&
          (!_isSliderDragging || _awaitingSeek));

  // A long bilingual cue can reach the middle of even a wide frame.
  // Keep the seek or buffering status above the caption band.
  bool get _cueInHeader =>
      _currentSubtitle.isNotEmpty ||
      (!_isDragging &&
          (_seekTarget != null || !widget.controller.value.isPlaying) &&
          !_isDesktopMode &&
          (!widget.isFullScreen || MediaQuery.sizeOf(context).height < 380));

  Widget _buildCue(EdgeInsets safe, bool muted) {
    return Positioned.fill(
      child: LayoutBuilder(
        builder: (context, bounds) {
          final short = bounds.maxHeight < 340;
          final cue = _isDragging
              ? _PlaybackCue(label: _dragLabel, icon: _dragIcon)
              : _PlaybackCue(
                  waiting:
                      _seekTarget == null && !widget.controller.value.isPlaying,
                  label: _seekTarget == null
                      ? null
                      : _formatDuration(_seekTarget!),
                );
          if (_cueInHeader) {
            return Padding(
              padding: EdgeInsets.fromLTRB(
                safe.left + (_showControls && widget.isFullScreen ? 60 : 12),
                safe.top + (widget.isFullScreen ? 10 : 4),
                safe.right + (muted ? 164 : 124),
                0,
              ),
              child: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  height: widget.isFullScreen ? 38 : 32,
                  child: cue,
                ),
              ),
            );
          }
          return Padding(
            padding: EdgeInsets.fromLTRB(
              safe.left + 12,
              safe.top + (_showControls && short ? 38 : 8),
              safe.right + 12,
              (widget.isFullScreen ? safe.bottom : 0) +
                  (_showControls && short ? 90 : 8),
            ),
            child: Align(child: cue),
          );
        },
      ),
    );
  }

  Widget _buildPlayerHeader({required bool fitInlineTitle}) {
    final replacingTitle = _cueInHeader && _hasCue;
    final diagnostics = widget.diagnosticsBuilder?.call(context);
    return LayoutBuilder(
      builder: (context, bounds) {
        final titleSize = bounds.maxWidth < 520
            ? 15.0
            : bounds.maxWidth < 820
            ? 18.0
            : 21.0;
        return Row(
          children: [
            if (widget.isFullScreen)
              BackButton(
                color: Colors.white,
                onPressed: widget.onToggleFullScreen,
              ),
            if (replacingTitle)
              const Spacer()
            else
              Expanded(
                child: Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textScaler: fitInlineTitle
                      ? MediaQuery.textScalerOf(context)
                            .clamp(maxScaleFactor: 24 / titleSize)
                      : null,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    color: Colors.white,
                    fontSize: titleSize,
                    height: fitInlineTitle ? 1.15 : null,
                    fontWeight: FontWeight.w600,
                    shadows: const [
                      Shadow(color: Colors.black87, blurRadius: 5),
                    ],
                  ),
                ),
              ),
            if (diagnostics != null && !replacingTitle) ...[
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: bounds.maxWidth * 0.48,
                  maxHeight: fitInlineTitle ? 28 : 40,
                ),
                child: FittedBox(fit: BoxFit.scaleDown, child: diagnostics),
              ),
            ],
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final videoValue = widget.controller.value;
    final canDoubleTap =
        !_isDesktopMode && widget.canControlPlayback && !widget.isLive;
    // Large type still has to fit the 36px inline header above the captions.
    final fitInlineTitle =
        !widget.isFullScreen && MediaQuery.textScalerOf(context).scale(15) > 16;
    final safe = MediaQuery.paddingOf(context);
    final temporarilyMuted =
        widget.browserAutoplay?.isTemporarilyMuted(widget.controller) == true;
    return _playerSurface(
      body: Focus(
        focusNode: _playerFocus,
        autofocus: _isDesktopMode,
        skipTraversal: !_isDesktopMode,
        includeSemantics: false,
        onFocusChange: (focused) {
          if (_playerFocus.hasPrimaryFocus) return;
          if (!_isDesktopMode && focused && !_hasKeyboardFocus) return;
          _navigatingControls = focused;
          if (focused) {
            _showDesktopControls();
          } else {
            _startHideTimer();
          }
        },
        onKeyEvent: _handleDesktopKeyEvent,
        child: MouseRegion(
          // Hide the cursor together with the controls while playing, like
          // bilibili and YouTube; any movement reveals both again.
          cursor:
              _isDesktopMode &&
                  !_showControls &&
                  widget.controller.value.isPlaying
              ? SystemMouseCursors.none
              : MouseCursor.defer,
          onHover: _handleDesktopPointerHover,
          onExit: _handleDesktopPointerExit,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTapDown: (_) => unawaited(_restoreAutoplayAudio()),
            onSecondaryTapDown: (details) =>
                unawaited(_showPlaybackContextMenu(details.globalPosition)),
            onTap: _isDesktopMode
                ? (!widget.canControlPlayback || widget.isLive
                      ? null
                      : _togglePlayPause)
                : _toggleControls,
            child: Stack(
              alignment: Alignment.center,
              children: [
                // Keep picture gestures behind the controls. A swipe starting
                // on a button must never become a room seek or volume change.
                // Only the picture should wait for a possible second tap.
                // Safari needs the fullscreen button's original tap gesture.
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  excludeFromSemantics: true,
                  onLongPressStart: _isDesktopMode
                      ? null
                      : (details) => unawaited(
                          _showPlaybackContextMenu(details.globalPosition),
                        ),
                  onHorizontalDragStart: _isDesktopMode
                      ? null
                      : _onHorizontalDragStart,
                  onHorizontalDragUpdate: _isDesktopMode
                      ? null
                      : _onHorizontalDragUpdate,
                  onHorizontalDragEnd: _isDesktopMode
                      ? null
                      : _onHorizontalDragEnd,
                  onHorizontalDragCancel: _isDesktopMode
                      ? null
                      : _cancelHorizontalDrag,
                  onVerticalDragStart: _isDesktopMode
                      ? null
                      : _onVerticalDragStart,
                  onVerticalDragUpdate: _isDesktopMode
                      ? null
                      : _onVerticalDragUpdate,
                  onVerticalDragEnd: _isDesktopMode ? null : _onVerticalDragEnd,
                  onVerticalDragCancel: _isDesktopMode
                      ? null
                      : _onVerticalDragCancel,
                  onDoubleTapDown: canDoubleTap
                      ? (details) => _doubleTapX = details.localPosition.dx
                      : null,
                  onDoubleTapCancel: canDoubleTap
                      ? () => _doubleTapX = null
                      : null,
                  onDoubleTap: canDoubleTap ? _handlePictureDoubleTap : null,
                  child: _buildVideoContent(videoValue),
                ),
                if (_dragLabel.isNotEmpty && !_isDragging)
                  AppPanelSurface(
                    padding: const EdgeInsets.all(16),
                    color: Colors.black54,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(_dragIcon, color: Colors.white, size: 32),
                        const SizedBox(height: 8),
                        Text(
                          _dragLabel,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                          ),
                        ),
                      ],
                    ),
                  ),
                _PlayerVisualIgnorePointer(
                  key: const Key('playback_controls_layer'),
                  ignoring: !_showControls,
                  child: Stack(
                    children: [
                      // Top Bar
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: AppPanelSurface(
                          padding: EdgeInsets.only(
                            top:
                                safe.top +
                                (widget.isFullScreen || fitInlineTitle
                                    ? 6
                                    : 12),
                            bottom: 14,
                            left: safe.left + (widget.isFullScreen ? 8 : 20),
                            right: safe.right + (temporarilyMuted ? 62 : 18),
                          ),
                          color: Colors.transparent,
                          borderRadius: BorderRadius.zero,
                          clipBehavior: Clip.none,
                          gradient: const LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Color(0xDD000000),
                              Color(0x99000000),
                              Colors.transparent,
                            ],
                            stops: [0, 0.50, 1],
                          ),
                          child: _buildPlayerHeader(
                            fitInlineTitle: fitInlineTitle,
                          ),
                        ),
                      ),

                      // Bottom Bar
                      Positioned(
                        // Fullscreen lifts the bar above the system gesture
                        // inset; on web the inset is zero, so the bar sits
                        // flush with the bottom edge like bilibili.
                        bottom: widget.isFullScreen
                            ? MediaQuery.paddingOf(context).bottom
                            : 0,
                        left: 0,
                        right: 0,
                        child: AppSafeArea(
                          top: false,
                          bottom: false,
                          child: AppPanelSurface(
                            padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
                            color: Colors.transparent,
                            borderRadius: BorderRadius.zero,
                            clipBehavior: Clip.none,
                            gradient: const LinearGradient(
                              begin: Alignment.bottomCenter,
                              end: Alignment.topCenter,
                              colors: [
                                Color(0xED000000),
                                Color(0xA6000000),
                                Colors.transparent,
                              ],
                              stops: [0, 0.64, 1],
                            ),
                            child: LayoutBuilder(
                              builder: (context, constraints) {
                                final controlsWidth = constraints.maxWidth;
                                final visibility =
                                    PlayerControlVisibility.forWidth(
                                      controlsWidth,
                                      desktop: _isDesktopMode,
                                    );
                                final iconSize = widget.isFullScreen
                                    ? 24.0
                                    : controlsWidth < 360
                                    ? 20.0
                                    : 22.0;
                                final playIconSize = controlsWidth < 360
                                    ? 28.0
                                    : 32.0;
                                final horizontalGap = controlsWidth < 360
                                    ? 4.0
                                    : 8.0;
                                final controlGap = widget.isFullScreen
                                    ? 0.0
                                    : 4.0;
                                final playPauseControl = _PlayerIconButton(
                                  key: const Key('playback_play_pause_button'),
                                  onPressed:
                                      widget.canControlPlayback ||
                                          _canResumeLocally
                                      ? _togglePlayPause
                                      : null,
                                  tooltip: videoValue.isPlaying
                                      ? context.l10n.pause
                                      : context.l10n.play,
                                  constraints: BoxConstraints.tightFor(
                                    width: _transportHeight,
                                    height: _transportHeight,
                                  ),
                                  icon: videoValue.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  iconSize: playIconSize,
                                );
                                final controls =
                                    <
                                      ({
                                        String label,
                                        IconData icon,
                                        Widget Function(VoidCallback onChanged)
                                        build,
                                        VoidCallback? onPressed,
                                        bool Function()? switchValue,
                                        ValueChanged<bool>? onSwitchChanged,
                                        bool dismissOnSwitch,
                                        bool visible,
                                      })
                                    >[
                                      if (_isDesktopMode)
                                        (
                                          label: videoValue.volume <= 0.01
                                              ? context.l10n.unmute
                                              : context.l10n.mute,
                                          icon: _volumeIcon(videoValue.volume),
                                          build: (onChanged) =>
                                              _buildHoverVolumeControl(
                                                widget.controller.value,
                                                iconSize: iconSize,
                                                onChanged: onChanged,
                                              ),
                                          onPressed: () {
                                            unawaited(_toggleMute());
                                          },
                                          switchValue: null,
                                          onSwitchChanged: null,
                                          dismissOnSwitch: false,
                                          visible: visibility.showVolume,
                                        ),
                                      if (_hasSubtitles)
                                        (
                                          label: context.l10n.subtitles,
                                          icon: Icons.closed_caption_rounded,
                                          build: (_) =>
                                              _buildSubtitleControl(iconSize),
                                          onPressed: _showSubtitleMenu,
                                          switchValue: null,
                                          onSwitchChanged: null,
                                          dismissOnSwitch: false,
                                          visible: visibility.showSubtitles,
                                        ),
                                      if (widget.canControlPlayback &&
                                          !widget.isLive)
                                        (
                                          label: context.l10n.playbackSpeed,
                                          icon: Icons.speed_rounded,
                                          build: (onChanged) =>
                                              _buildSpeedControl(
                                                widget.controller.value,
                                                iconSize,
                                                onChanged: onChanged,
                                              ),
                                          onPressed: () => unawaited(
                                            _showOverflowPlaybackSpeed(),
                                          ),
                                          switchValue: null,
                                          onSwitchChanged: null,
                                          dismissOnSwitch: false,
                                          visible: visibility.showSpeed,
                                        ),
                                      (
                                        label: context.l10n.videoDanmaku,
                                        icon: Icons.subtitles_rounded,
                                        build: (onChanged) =>
                                            _buildDanmakuControl(
                                              iconSize,
                                              source: DanmakuOrigin.video,
                                              onChanged: onChanged,
                                            ),
                                        onPressed: () =>
                                            _toggleDanmaku(DanmakuOrigin.video),
                                        switchValue: () => _showVideoDanmaku,
                                        onSwitchChanged: (_) =>
                                            _toggleDanmaku(DanmakuOrigin.video),
                                        dismissOnSwitch: false,
                                        visible: visibility.showVideoDanmaku,
                                      ),
                                      (
                                        label: context.l10n.chatDanmaku,
                                        icon: Icons.forum_rounded,
                                        build: (onChanged) =>
                                            _buildDanmakuControl(
                                              iconSize,
                                              source: DanmakuOrigin.chat,
                                              onChanged: onChanged,
                                            ),
                                        onPressed: () =>
                                            _toggleDanmaku(DanmakuOrigin.chat),
                                        switchValue: () => _showChatDanmaku,
                                        onSwitchChanged: (_) =>
                                            _toggleDanmaku(DanmakuOrigin.chat),
                                        dismissOnSwitch: false,
                                        visible: false,
                                      ),
                                      if (widget.controller.videoSharpening
                                          case final sharpening?)
                                        (
                                          label: context.l10n.mildSharpening,
                                          icon: Icons.deblur_rounded,
                                          build: (_) => const SizedBox.shrink(),
                                          onPressed: null,
                                          switchValue: () =>
                                              sharpening.sharpeningEnabled,
                                          onSwitchChanged: (enabled) {
                                            sharpening.sharpeningEnabled =
                                                enabled;
                                          },
                                          dismissOnSwitch: false,
                                          visible: false,
                                        ),
                                      if (widget.p2pMediaPreferences
                                          case final p2pPreferences?)
                                        (
                                          label: context.l10n.p2pMedia,
                                          icon: Icons.hub_rounded,
                                          build: (_) =>
                                              _buildP2pMediaControl(iconSize),
                                          onPressed: () => unawaited(
                                            p2pPreferences.setEnabled(
                                              !p2pPreferences.enabled,
                                            ),
                                          ),
                                          switchValue: () =>
                                              p2pPreferences.enabled,
                                          onSwitchChanged: (enabled) =>
                                              unawaited(
                                                p2pPreferences.setEnabled(
                                                  enabled,
                                                ),
                                              ),
                                          dismissOnSwitch: true,
                                          visible: false,
                                        ),
                                      if (widget.overlayPreferences != null)
                                        (
                                          label: context.l10n.subtitleSettings,
                                          icon: Icons.closed_caption_rounded,
                                          build: (_) =>
                                              _buildOverlaySettingsControl(
                                                iconSize,
                                                tooltip: context
                                                    .l10n
                                                    .subtitleSettings,
                                                onPressed:
                                                    _showSubtitleSettings,
                                                key: const Key(
                                                  'playback_subtitle_settings_button',
                                                ),
                                              ),
                                          onPressed: _showSubtitleSettings,
                                          switchValue: null,
                                          onSwitchChanged: null,
                                          dismissOnSwitch: false,
                                          visible: false,
                                        ),
                                      if (widget.overlayPreferences != null &&
                                          widget.danmakuController != null)
                                        (
                                          label:
                                              context.l10n.videoDanmakuSettings,
                                          icon: Icons.subtitles_rounded,
                                          build: (_) =>
                                              _buildOverlaySettingsControl(
                                                iconSize,
                                                tooltip: context
                                                    .l10n
                                                    .videoDanmakuSettings,
                                                onPressed:
                                                    _showVideoDanmakuSettings,
                                                key: const Key(
                                                  'playback_video_danmaku_settings_button',
                                                ),
                                              ),
                                          onPressed: _showVideoDanmakuSettings,
                                          switchValue: null,
                                          onSwitchChanged: null,
                                          dismissOnSwitch: false,
                                          visible: false,
                                        ),
                                      if (widget.overlayPreferences != null &&
                                          widget.danmakuController != null)
                                        (
                                          label:
                                              context.l10n.chatDanmakuSettings,
                                          icon: Icons.forum_rounded,
                                          build: (_) =>
                                              _buildOverlaySettingsControl(
                                                iconSize,
                                                tooltip: context
                                                    .l10n
                                                    .chatDanmakuSettings,
                                                onPressed:
                                                    _showChatDanmakuSettings,
                                                key: const Key(
                                                  'playback_chat_danmaku_settings_button',
                                                ),
                                              ),
                                          onPressed: _showChatDanmakuSettings,
                                          switchValue: null,
                                          onSwitchChanged: null,
                                          dismissOnSwitch: false,
                                          visible: false,
                                        ),
                                      if (widget.onSync != null)
                                        (
                                          label: widget.isLive
                                              ? context.l10n.reload
                                              : context.l10n.sync,
                                          icon: widget.isLive
                                              ? Icons.refresh_rounded
                                              : Icons.sync_rounded,
                                          build: (_) =>
                                              _buildSyncControl(iconSize),
                                          onPressed: widget.onSync,
                                          switchValue: null,
                                          onSwitchChanged: null,
                                          dismissOnSwitch: false,
                                          visible: visibility.showSync,
                                        ),
                                      for (final extraControl
                                          in widget.extraBottomControls)
                                        (
                                          label: extraControl.label,
                                          icon: extraControl.icon,
                                          build: (_) => extraControl.control,
                                          onPressed: null,
                                          switchValue: null,
                                          onSwitchChanged: null,
                                          dismissOnSwitch: false,
                                          visible: visibility.showExtraControls,
                                        ),
                                      if (widget.isFullScreen &&
                                          widget.onSendDanmaku != null)
                                        (
                                          label: context.l10n.sendDanmaku,
                                          icon: Icons.send_rounded,
                                          build: (_) =>
                                              _buildSendDanmakuControl(),
                                          onPressed: _showDanmakuInput,
                                          switchValue: null,
                                          onSwitchChanged: null,
                                          dismissOnSwitch: false,
                                          visible: visibility.showSendDanmaku,
                                        ),
                                      if (widget.onPictureInPictureChanged !=
                                          null)
                                        (
                                          label: context.l10n.pictureInPicture,
                                          icon: Icons
                                              .picture_in_picture_alt_rounded,
                                          build: (_) => PictureInPictureControl(
                                            tooltip:
                                                context.l10n.pictureInPicture,
                                            onPressed: () =>
                                                widget
                                                    .onPictureInPictureChanged!(
                                                  !_pictureInPictureActive,
                                                ),
                                            iconSize: widget.isFullScreen
                                                ? 24
                                                : iconSize,
                                          ),
                                          onPressed: () =>
                                              widget.onPictureInPictureChanged!(
                                                !_pictureInPictureActive,
                                              ),
                                          switchValue: () =>
                                              _pictureInPictureActive,
                                          onSwitchChanged:
                                              widget.onPictureInPictureChanged,
                                          dismissOnSwitch: true,
                                          visible:
                                              visibility.showPictureInPicture,
                                        ),
                                    ];
                                final hiddenControls =
                                    <
                                      ({
                                        String label,
                                        IconData icon,
                                        Widget Function(VoidCallback onChanged)
                                        build,
                                        VoidCallback? onPressed,
                                        bool Function()? switchValue,
                                        ValueChanged<bool>? onSwitchChanged,
                                        bool dismissOnSwitch,
                                      })
                                    >[
                                      for (final entry in controls)
                                        if (!entry.visible)
                                          (
                                            label: entry.label,
                                            icon: entry.icon,
                                            build: entry.build,
                                            onPressed: entry.onPressed,
                                            switchValue: entry.switchValue,
                                            onSwitchChanged:
                                                entry.onSwitchChanged,
                                            dismissOnSwitch:
                                                entry.dismissOnSwitch,
                                          ),
                                    ];
                                final fullscreenControl =
                                    widget.onToggleFullScreen == null
                                    ? null
                                    : _buildFullscreenControl(iconSize);
                                final showOverflow =
                                    hiddenControls.isNotEmpty ||
                                    _surfaceInMenu ||
                                    widget.viewerQuality != null ||
                                    widget.onUseProxy != null ||
                                    widget.usingOpenListProxy ||
                                    widget.onFreeModeChanged != null;

                                return Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (!widget.isLive)
                                      _buildTimeline(videoValue),
                                    Row(
                                      children: [
                                        if (widget.onPrevious != null ||
                                            widget.onNext != null)
                                          PlaybackNavigationControls(
                                            previousTooltip:
                                                context.l10n.previousVideo,
                                            nextTooltip: context.l10n.nextVideo,
                                            onPrevious: widget.onPrevious,
                                            onNext: widget.onNext,
                                            center: playPauseControl,
                                            iconSize: iconSize,
                                            buttonSize: _transportHeight,
                                            gap: horizontalGap,
                                          )
                                        else
                                          playPauseControl,
                                        SizedBox(width: horizontalGap),
                                        if (visibility.showTime)
                                          Expanded(
                                            child: _buildClock(videoValue),
                                          )
                                        else
                                          const Spacer(),
                                        for (final entry in controls)
                                          if (entry.visible) ...[
                                            SizedBox(width: controlGap),
                                            ConstrainedBox(
                                              constraints: BoxConstraints(
                                                minWidth: _transportHeight,
                                                minHeight: _transportHeight,
                                              ),
                                              child: entry.build(() {}),
                                            ),
                                          ],
                                        if (showOverflow) ...[
                                          SizedBox(width: controlGap),
                                          Builder(
                                            builder: (anchorContext) =>
                                                _buildOverflowButton(
                                                  anchorContext,
                                                  hiddenControls,
                                                  iconSize,
                                                ),
                                          ),
                                        ],
                                        if (fullscreenControl != null &&
                                            visibility.showFullscreen) ...[
                                          SizedBox(width: controlGap),
                                          fullscreenControl,
                                        ],
                                      ],
                                    ),
                                  ],
                                );
                              },
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (_hasCue) _buildCue(safe, temporarilyMuted),
                if (_offerSmooth && !_showDetailedStatistics)
                  _buildWaitAction(safe, stall: _stallTimer!)
                else if (!_showDetailedStatistics && _showWaitOptions)
                  _LongWaitAction(
                    key: ValueKey((
                      widget.controller,
                      widget.playbackResourceIdentity,
                      widget.viewerQuality?.selected,
                      videoValue.isPlaying,
                      _seekGeneration,
                    )),
                    child: _buildWaitAction(safe),
                  ),
                if (temporarilyMuted)
                  Positioned(
                    top: safe.top + 6,
                    right: safe.right + 12,
                    child: Material(
                      color: Colors.black.withValues(alpha: 0.68),
                      shape: const CircleBorder(),
                      child: _PlayerIconButton(
                        key: const Key('playback_autoplay_unmute'),
                        onPressed: () => unawaited(_restoreAutoplayAudio()),
                        tooltip: context.l10n.unmute,
                        icon: Icons.volume_off_rounded,
                        iconSize: 20,
                        constraints: const BoxConstraints.tightFor(
                          width: 42,
                          height: 42,
                        ),
                      ),
                    ),
                  ),
                Positioned.fill(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      _viewportSize = constraints.biggest;
                      if (!_showDetailedStatistics) {
                        return const SizedBox.shrink();
                      }
                      return Padding(
                        padding: EdgeInsets.fromLTRB(
                          12,
                          widget.isFullScreen ? 62 : 8,
                          12,
                          widget.isFullScreen ? 104 : 96,
                        ),
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              maxWidth: 460,
                              maxHeight: 410,
                            ),
                            child: PlaybackStatisticsPanel(
                              snapshot: _playbackDiagnosticsSnapshot(),
                              onClose: () => setState(
                                () => _showDetailedStatistics = false,
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Only this small overlay rebuilds while a pointer travels along the rail.
/// The player receives seek requests exclusively from the existing controls.
class _TimelinePreview extends StatefulWidget {
  const _TimelinePreview({
    required this.canSeek,
    required this.dragging,
    required this.current,
    required this.duration,
    required this.target,
    required this.visible,
    required this.showPreview,
    required this.onPointerDrag,
    required this.onKeyEvent,
    required this.child,
  });

  final bool canSeek;
  final bool dragging;
  final Duration current;
  final Duration duration;
  final Duration target;
  final bool visible;
  final bool showPreview;
  final ValueChanged<double?> onPointerDrag;
  final FocusOnKeyEventCallback onKeyEvent;
  final Widget child;

  @override
  State<_TimelinePreview> createState() => _TimelinePreviewState();
}

class _TimelinePreviewState extends State<_TimelinePreview> {
  static const _trackInset = 12.0;
  int? _dragPointer;
  double? _pointer;
  Duration? _dragOrigin;
  bool _focused = false;

  double _fraction(double x, double width) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final span = max(1.0, width - 2 * _trackInset);
    return (((rtl ? width - x : x) - _trackInset) / span).clamp(0.0, 1.0);
  }

  void _releasePointer(PointerEvent event) {
    if (_dragPointer != event.pointer) return;
    _dragPointer = null;
    if (_pointer != null) setState(() => _pointer = null);
  }

  @override
  void didUpdateWidget(_TimelinePreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.dragging) {
      _dragOrigin = null;
    } else if (!oldWidget.dragging) {
      _dragOrigin = oldWidget.current;
    }
    if (!widget.canSeek ||
        !widget.visible ||
        widget.duration != oldWidget.duration) {
      _pointer = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.dragging || _pointer != null || _focused;
    return MouseRegion(
      onHover: widget.canSeek
          ? (event) {
              if (_dragPointer == null &&
                  event.kind != PointerDeviceKind.touch) {
                setState(() => _pointer = event.localPosition.dx);
              }
            }
          : null,
      onExit: (_) {
        if (_pointer != null) setState(() => _pointer = null);
      },
      child: Focus(
        debugLabel: 'Playback timeline',
        canRequestFocus: widget.canSeek,
        // Flutter's default arrow increment is a percentage of the movie.
        // Use the same five-second step as the player and its semantics.
        descendantsAreFocusable: false,
        onFocusChange: (focused) => setState(() => _focused = focused),
        onKeyEvent: widget.onKeyEvent,
        child: ExcludeSemantics(
          child: LayoutBuilder(
            builder: (context, bounds) => Stack(
              fit: StackFit.expand,
              clipBehavior: Clip.none,
              children: [
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    thumbShape: RoundSliderThumbShape(
                      enabledThumbRadius: active ? 7 : 5,
                      disabledThumbRadius: 0,
                    ),
                    trackHeight: active ? 6 : 4,
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: _trackInset,
                    ),
                    overlayColor: Colors.white24,
                    activeTrackColor: AppColors.playerAccent,
                    disabledActiveTrackColor: AppColors.playerAccent,
                    secondaryActiveTrackColor: Colors.white60,
                    disabledSecondaryActiveTrackColor: Colors.white60,
                    inactiveTrackColor: Colors.white30,
                    disabledInactiveTrackColor: Colors.white30,
                    thumbColor: active ? Colors.white : AppColors.playerAccent,
                    trackShape: const RectangularSliderTrackShape(),
                  ),
                  // After a held tap Slider starts adding deltas only once the
                  // drag threshold is crossed. Use the actual track position,
                  // leaving gesture recognition and release with Slider.
                  child: Listener(
                    onPointerDown: (event) {
                      if (_dragPointer != null) return;
                      _dragPointer = event.pointer;
                      widget.onPointerDrag(null);
                      if (_pointer != null) setState(() => _pointer = null);
                    },
                    onPointerMove: (event) {
                      if (event.pointer == _dragPointer && widget.canSeek) {
                        widget.onPointerDrag(
                          _fraction(event.localPosition.dx, bounds.maxWidth),
                        );
                      }
                    },
                    onPointerUp: _releasePointer,
                    onPointerCancel: _releasePointer,
                    child: widget.child,
                  ),
                ),
                if (widget.canSeek &&
                    _pointer != null &&
                    !widget.dragging &&
                    widget.visible)
                  Positioned(
                    left: (_pointer! - 1).clamp(
                      _trackInset - 1,
                      max(_trackInset - 1, bounds.maxWidth - _trackInset - 1),
                    ),
                    top: (bounds.maxHeight - 12) / 2,
                    child: const IgnorePointer(
                      child: ColoredBox(
                        color: Colors.white,
                        child: SizedBox(width: 2, height: 12),
                      ),
                    ),
                  ),
                if (widget.canSeek &&
                    widget.visible &&
                    widget.showPreview &&
                    (widget.dragging || _pointer != null))
                  _preview(context, bounds.maxWidth),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _preview(BuildContext context, double width) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final span = max(1.0, width - 2 * _trackInset);
    final duration = widget.duration.inMilliseconds;
    final fraction = widget.dragging
        ? (widget.target.inMilliseconds / duration).clamp(0.0, 1.0)
        : _fraction(_pointer!, width);
    final x = _trackInset + span * (rtl ? 1 - fraction : fraction);
    final position = Duration(milliseconds: (fraction * duration).round());
    final delta = position - (_dragOrigin ?? widget.current);
    final showDistance = widget.dragging && width >= 640;
    final extent = min(width, showDistance ? 186.0 : 98.0);
    return Positioned(
      left: (x - extent / 2).clamp(0.0, width - extent),
      width: extent,
      bottom: 28,
      height: 28,
      child: IgnorePointer(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: DecoratedBox(
            key: const Key('playback_time_preview'),
            decoration: BoxDecoration(
              color: const Color(0xe50a0a0a),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                textDirection: TextDirection.ltr,
                children: [
                  Text(
                    formatPlayerDuration(position),
                    textDirection: TextDirection.ltr,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      height: 1.15,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  if (showDistance) ...[
                    const SizedBox(width: 10),
                    Text(
                      '${delta.isNegative ? '−' : '+'}${formatPlayerDuration(delta.abs())}',
                      textDirection: TextDirection.ltr,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                        height: 1.15,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlaybackSpeedOption {
  final double speed;
  final String label;

  const _PlaybackSpeedOption({required this.speed, required this.label});
}

class _PlaybackSpeedMenuButton extends StatefulWidget {
  final double currentSpeed;
  final List<_PlaybackSpeedOption> options;
  final double dimension;
  final double iconSize;
  final ValueChanged<bool> onMenuVisibilityChanged;
  final VoidCallback onOpenDialog;
  final ValueChanged<double> onSelected;

  const _PlaybackSpeedMenuButton({
    super.key,
    required this.currentSpeed,
    required this.options,
    required this.dimension,
    required this.iconSize,
    required this.onMenuVisibilityChanged,
    required this.onOpenDialog,
    required this.onSelected,
  });

  @override
  State<_PlaybackSpeedMenuButton> createState() =>
      _PlaybackSpeedMenuButtonState();
}

class _PlaybackSpeedMenuButtonState extends State<_PlaybackSpeedMenuButton> {
  final Object _tapRegionGroup = Object();
  OverlayEntry? _menuOverlayEntry;
  Timer? _menuHideTimer;
  bool _isButtonHovered = false;
  bool _isMenuHovered = false;

  void _openSpeedSelector() {
    _closeMenu();
    widget.onOpenDialog();
  }

  void _keepMenuOpen() => _menuHideTimer?.cancel();

  void _scheduleMenuHide() {
    _menuHideTimer?.cancel();
    if (_menuOverlayEntry == null) return;
    _menuHideTimer = Timer(playerControlHoverDismissDelay, () {
      if (!mounted || _isButtonHovered || _isMenuHovered) return;
      _closeMenu();
    });
  }

  void _openMenu() {
    _keepMenuOpen();
    if (_menuOverlayEntry != null) return;
    final renderBox = context.findRenderObject() as RenderBox?;
    if (renderBox == null || !renderBox.hasSize) return;
    final overlayBox =
        Navigator.of(
              context,
              rootNavigator: true,
            ).overlay?.context.findRenderObject()
            as RenderBox?;
    if (overlayBox == null || !overlayBox.hasSize) return;
    final overlay = Overlay.of(context, rootOverlay: true);
    final topLeft = renderBox.localToGlobal(Offset.zero, ancestor: overlayBox);
    const menuWidth = 132.0;
    final left = (topLeft.dx + (renderBox.size.width - menuWidth) / 2)
        .clamp(8.0, max(8.0, overlayBox.size.width - menuWidth - 8))
        .toDouble();
    final menuHeight = widget.options.length * 36.0 + 16;
    final select = widget.onSelected;
    final top = (topLeft.dy - menuHeight)
        .clamp(8.0, max(8.0, overlayBox.size.height - menuHeight - 8))
        .toDouble();

    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => Positioned(
        left: left,
        top: top,
        child: TapRegion(
          groupId: _tapRegionGroup,
          child: MouseRegion(
            key: const Key('playback_speed_menu_hover_region'),
            onEnter: (_) {
              _isMenuHovered = true;
              _keepMenuOpen();
            },
            onHover: (_) {
              _isMenuHovered = true;
              _keepMenuOpen();
            },
            onExit: (_) {
              _isMenuHovered = false;
              _scheduleMenuHide();
            },
            child: Material(
              color: AppColors.playerScrim,
              elevation: 8,
              borderRadius: BorderRadius.circular(6),
              clipBehavior: Clip.antiAlias,
              child: SizedBox(
                width: menuWidth,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final option in widget.options)
                        SizedBox(
                          height: 36,
                          child: InkWell(
                            key: ValueKey(
                              'playback_speed_option_${option.speed}',
                            ),
                            onTap: () {
                              _closeMenu();
                              select(option.speed);
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    (widget.currentSpeed - option.speed).abs() <
                                            0.001
                                        ? Icons.radio_button_checked_rounded
                                        : Icons.radio_button_unchecked_rounded,
                                    size: 18,
                                    color:
                                        (widget.currentSpeed - option.speed)
                                                .abs() <
                                            0.001
                                        ? AppColors.successOverlay
                                        : Colors.white70,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    option.label,
                                    style: const TextStyle(color: Colors.white),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    _menuOverlayEntry = entry;
    overlay.insert(entry);
    widget.onMenuVisibilityChanged(true);
  }

  void _closeMenu() {
    _menuHideTimer?.cancel();
    _isMenuHovered = false;
    final entry = _menuOverlayEntry;
    _menuOverlayEntry = null;
    if (entry == null) return;
    entry.remove();
    entry.dispose();
    widget.onMenuVisibilityChanged(false);
  }

  @override
  void didUpdateWidget(_PlaybackSpeedMenuButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    final entry = _menuOverlayEntry;
    if (entry == null ||
        (oldWidget.currentSpeed == widget.currentSpeed &&
            _samePlaybackSpeedOptions(oldWidget.options, widget.options))) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(_menuOverlayEntry, entry)) {
        entry.markNeedsBuild();
      }
    });
  }

  bool _samePlaybackSpeedOptions(
    List<_PlaybackSpeedOption> previous,
    List<_PlaybackSpeedOption> next,
  ) {
    if (previous.length != next.length) return false;
    for (var index = 0; index < previous.length; index++) {
      if (previous[index].speed != next[index].speed ||
          previous[index].label != next[index].label) {
        return false;
      }
    }
    return true;
  }

  @override
  void dispose() {
    _closeMenu();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: context.l10n.playbackSpeed,
      child: TapRegion(
        groupId: _tapRegionGroup,
        onTapOutside: (_) => _closeMenu(),
        child: AppTooltip(
          message: context.l10n.playbackSpeedValue(
            widget.currentSpeed.toStringAsFixed(2),
          ),
          child: MouseRegion(
            onEnter: (_) {
              _isButtonHovered = true;
              _keepMenuOpen();
              _openMenu();
            },
            onHover: (_) {
              _isButtonHovered = true;
              _keepMenuOpen();
            },
            onExit: (_) {
              _isButtonHovered = false;
              _scheduleMenuHide();
            },
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.enter):
                    _openSpeedSelector,
                const SingleActivator(LogicalKeyboardKey.space):
                    _openSpeedSelector,
              },
              child: AppInkSurface(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(widget.dimension / 2),
                onTap: _openMenu,
                child: SizedBox.square(
                  dimension: widget.dimension,
                  child: Center(
                    child: widget.currentSpeed == 1
                        ? Icon(
                            Icons.speed_rounded,
                            color: Colors.white,
                            size: widget.iconSize,
                          )
                        : FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              '${widget.currentSpeed.toStringAsFixed(2).replaceFirst(RegExp(r"\.?0+$"), "")}×',
                              style: const TextStyle(
                                fontSize: 14,
                                color: Colors.white,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
