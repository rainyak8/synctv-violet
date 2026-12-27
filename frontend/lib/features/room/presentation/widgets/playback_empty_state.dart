import 'dart:async';

import 'package:flutter/material.dart';
import 'package:synctv_app/features/room/presentation/room_shell_view.dart';
import 'package:synctv_app/theme/app_colors.dart';
import 'package:synctv_app/theme/violet_mark.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';

// The bottom row sits 12 px above the edge and uses 48 px hit targets.
const _controlClearance = 64.0;

class PlaybackEmptyState extends StatelessWidget {
  final String? roomName;
  final String? loadingTitle;
  final ({String label, VoidCallback onPressed})? loadingAction;
  final ({String label, VoidCallback onPressed})? recoveryAction;
  final bool refreshing;
  final String? error;
  final bool loading;
  final bool hasPlayback;
  final VoidCallback? onReload;
  final double iconSize;
  final double textSize;

  const PlaybackEmptyState({
    super.key,
    this.roomName,
    this.loadingTitle,
    this.loadingAction,
    this.recoveryAction,
    this.refreshing = false,
    required this.error,
    required this.loading,
    required this.hasPlayback,
    this.onReload,
    this.iconSize = 44,
    this.textSize = 16,
  });

  @override
  Widget build(BuildContext context) {
    final message =
        error ??
        (loading || hasPlayback
            ? context.l10n.loadingVideo
            : context.l10n.waitingForPlayback);

    final waiting = !loading && !hasPlayback && error == null;
    final type = Theme.of(context).textTheme;
    if (waiting && roomName?.trim().isNotEmpty == true) {
      return _WaitingRoom(title: roomName!, message: message);
    }
    final title = loadingTitle?.trim();
    // Some providers fall back to the original URL for a missing name.
    final safeTitle =
        title != null &&
        title.isNotEmpty &&
        !RegExp(r'://|[?&][^=\s]+=').hasMatch(title);
    if (loading &&
        error == null &&
        hasPlayback &&
        (safeTitle || loadingAction != null)) {
      return _LoadingMedia(
        title: safeTitle ? title : null,
        label: message,
        action: loadingAction,
      );
    }
    final retry = error != null && !loading && onReload != null;
    return ColoredBox(
      color: Colors.black,
      child: LayoutBuilder(
        builder: (context, bounds) {
          final largeText = MediaQuery.textScalerOf(context).scale(15) > 18;
          final compact =
              bounds.maxHeight < 260 ||
              (retry && largeText && bounds.maxHeight < 320);
          final shortError =
              compact &&
              retry &&
              (bounds.maxHeight < 190 ||
                  (largeText && bounds.maxWidth < 440)) &&
              recoveryAction != null;
          final caption = shortError
              ? message.split(RegExp(r'[。.]')).first
              : message;
          // A room can overlay its queue and source controls along the bottom.
          final reserve = retry && roomName != null && bounds.maxHeight >= 134;
          final status = AppSingleChildScrollView(
            padding: EdgeInsets.all(
              shortError
                  ? 4
                  : compact
                  ? 8
                  : 24,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!compact || !retry) ...[
                  if (error != null)
                    Icon(
                      Icons.error_outline_rounded,
                      color: Colors.white70,
                      size: iconSize,
                    )
                  else if (waiting)
                    VioletMark(width: iconSize, color: AppColors.primaryDark)
                  else
                    AppLoadingIndicator(
                      size: compact ? AppLoadingSize.sm : AppLoadingSize.md,
                      centered: false,
                      color: AppColors.playerAccent,
                    ),
                  SizedBox(height: compact ? 10 : 16),
                ],
                RoomPlaybackNotice(
                  child: Semantics(
                    liveRegion: !waiting,
                    child: Text(
                      caption,
                      semanticsLabel: shortError ? message : null,
                      textScaler: shortError
                          ? MediaQuery.textScalerOf(context)
                                .clamp(maxScaleFactor: 1.3)
                          : null,
                      textAlign: TextAlign.center,
                      style: type.bodyLarge?.copyWith(
                        color: error == null ? Colors.white70 : Colors.white,
                        fontSize: compact
                            ? textSize.clamp(12, 15).toDouble()
                            : textSize,
                        height: shortError ? 1.25 : 1.4,
                        fontWeight: error == null
                            ? FontWeight.w500
                            : FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: retry
                  ? Padding(
                      padding: EdgeInsets.fromLTRB(
                        12,
                        0,
                        12,
                        reserve ? _controlClearance : 8,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: shortError
                                ? LayoutBuilder(
                                    builder: (_, space) => FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: SizedBox(
                                        width: space.maxWidth,
                                        child: status,
                                      ),
                                    ),
                                  )
                                : status,
                          ),
                          MediaQuery.withClampedTextScaling(
                            maxScaleFactor: compact ? 1.4 : 2,
                            child: _recoveryButtons(context, bounds.maxWidth),
                          ),
                        ],
                      ),
                    )
                  : status,
            ),
          );
        },
      ),
    );
  }

  Widget _recoveryButtons(BuildContext context, double width) {
    final action = recoveryAction;
    final short = action != null && width < 440;
    final reload = AppOverlayActionButton(
      key: const Key('playback_retry_source'),
      onPressed: refreshing ? null : onReload,
      label: refreshing
          ? context.l10n.loading
          : short
          ? context.l10n.retry
          : context.l10n.reloadPlaybackSource,
      fitLabel: true,
      icon: refreshing ? Icons.hourglass_top_rounded : Icons.refresh_rounded,
      foregroundColor: Colors.black,
      backgroundColor: Colors.white,
      textStyle: refreshing ? const TextStyle(color: Colors.black) : null,
      borderRadius: 5,
      minimumSize: const Size(120, 44),
      padding: EdgeInsets.symmetric(horizontal: short ? 8 : 14, vertical: 8),
    );
    if (action == null) return reload;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 414),
      child: Row(
        children: [
          Expanded(child: reload),
          const SizedBox(width: 12),
          Expanded(
            child: AppOverlayActionButton(
              key: const Key('playback_recovery_quality'),
              onPressed: action.onPressed,
              label: action.label,
              fitLabel: true,
              foregroundColor: Colors.white,
              backgroundColor: const Color(0xff303035),
              borderRadius: 5,
              minimumSize: const Size(120, 44),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            ),
          ),
        ],
      ),
    );
  }
}

/// Show the episode while it opens. Elapsed time is real wait time and
/// conveys no estimate of remaining transfer or transcoding progress.
class _LoadingMedia extends StatefulWidget {
  const _LoadingMedia({
    required this.title,
    required this.label,
    required this.action,
  });

  final String? title;
  final String label;
  final ({String label, VoidCallback onPressed})? action;

  @override
  State<_LoadingMedia> createState() => _LoadingMediaState();
}

class _LoadingMediaState extends State<_LoadingMedia> {
  late final Timer _timer;
  int _seconds = 0;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (timer.tick >= 5) setState(() => _seconds = timer.tick);
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    return ColoredBox(
      color: Colors.black,
      child: LayoutBuilder(
        builder: (context, bounds) {
          final compact = bounds.maxHeight < 260 || bounds.maxWidth < 500;
          final action = _seconds >= 7 ? widget.action : null;
          final reserve = action != null && bounds.maxHeight >= 134;
          final elapsed = _seconds == 0
              ? ''
              : '  ·  ${_seconds ~/ 60}:${(_seconds % 60).toString().padLeft(2, '0')}';
          final label = Semantics(
            liveRegion: true,
            child: Text(
              '${widget.label}$elapsed',
              semanticsLabel: widget.label,
              maxLines: 1,
              style: type.bodyMedium?.copyWith(
                color: Colors.white70,
                fontSize: compact ? 13 : 15,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          );
          final status = Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ExcludeSemantics(
                child: AppLoadingIndicator(
                  centered: false,
                  size: AppLoadingSize.sm,
                  color: AppColors.playerAccent,
                ),
              ),
              const SizedBox(width: 10),
              Flexible(
                child: FittedBox(fit: BoxFit.scaleDown, child: label),
              ),
            ],
          );
          final gap = compact ? (action == null ? 14.0 : 6.0) : 18.0;
          final bottom = reserve
              ? _controlClearance
              : (compact && bounds.maxHeight >= 110 ? 28.0 : 8.0);
          final top = reserve && compact ? 4.0 : 8.0;
          return Center(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, top, 16, bottom),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 600),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.title case final title?)
                      Flexible(
                        child: LayoutBuilder(
                          builder: (context, remaining) {
                            // The timer and the local action take priority over
                            // another line of an unusually long episode title.
                            final size = compact ? 18.0 : 26.0;
                            final line =
                                MediaQuery.textScalerOf(context).scale(size) *
                                1.25;
                            final space = remaining.maxHeight - gap;
                            if (space < line) return const SizedBox.shrink();
                            return Padding(
                              padding: EdgeInsets.only(bottom: gap),
                              child: Text(
                                title,
                                textAlign: TextAlign.center,
                                maxLines: space >= line * 2 ? 2 : 1,
                                overflow: TextOverflow.ellipsis,
                                style: type.titleLarge?.copyWith(
                                  fontSize: size,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                  height: 1.25,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    if (reserve && compact)
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: bounds.maxHeight - bottom - top - 44 - 6,
                        ),
                        child: status,
                      )
                    else
                      status,
                    if (action != null) ...[
                      SizedBox(height: compact ? 6 : 18),
                      MediaQuery.withClampedTextScaling(
                        maxScaleFactor: compact ? 1.4 : 2,
                        child: AppOverlayActionButton(
                          key: const Key('playback_loading_quality'),
                          label: action.label,
                          fitLabel: true,
                          onPressed: action.onPressed,
                          foregroundColor: Colors.white,
                          backgroundColor: const Color(0xff303035),
                          minimumSize: const Size(120, 44),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 8,
                          ),
                          borderRadius: 5,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Only the idle room gets a cover. Keep the surface black while a source
/// loads, on errors and in the compact picture-in-picture window.
class _WaitingRoom extends StatelessWidget {
  const _WaitingRoom({required this.title, required this.message});

  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: SizedBox(
          width: double.infinity,
          child: AspectRatio(
            aspectRatio: 2.1,
            child: DecoratedBox(
              decoration: BoxDecoration(
                image: DecorationImage(
                  image: const AssetImage('assets/artwork/violet-hero.jpg'),
                  fit: BoxFit.cover,
                  alignment: const Alignment(0.44, -0.12),
                  // Keep the title on black if the local cover is unavailable.
                  onError: (_, _) {},
                ),
              ),
              child: DecoratedBox(
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      Color(0xCF000000),
                      Color(0x99000000),
                      Color(0x19000000),
                    ],
                    stops: [0, 0.38, 0.75],
                  ),
                ),
                child: LayoutBuilder(builder: _buildTitle),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTitle(BuildContext context, BoxConstraints bounds) {
    final type = Theme.of(context).textTheme;
    final width = bounds.maxWidth;
    final wide = width >= 560 && bounds.maxHeight >= 240;
    return Align(
      alignment: Alignment.centerLeft,
      child: AppSingleChildScrollView(
        padding: EdgeInsets.symmetric(horizontal: width * 0.06, vertical: 12),
        child: SizedBox(
          width: width * 0.54,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              VioletMark(width: wide ? 34 : 26, color: AppColors.primaryDark),
              SizedBox(height: wide ? 18 : 10),
              if (wide) ...[
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: type.headlineMedium?.copyWith(
                    fontSize: (width * 0.05).clamp(28, 52),
                    color: Colors.white,
                    height: 1.14,
                  ),
                ),
                const SizedBox(height: 10),
              ],
              Text(
                message,
                style: type.titleLarge?.copyWith(
                  fontSize: wide ? 18 : 20,
                  fontWeight: wide ? FontWeight.w500 : FontWeight.w700,
                  color: wide ? Colors.white70 : Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
