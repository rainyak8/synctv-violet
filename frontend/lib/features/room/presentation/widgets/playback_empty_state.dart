import 'package:flutter/material.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';
import 'package:synctv_app/theme/app_colors.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';

class PlaybackEmptyState extends StatelessWidget {
  final String? roomName;
  final String? error;
  final bool loading;
  final bool hasPlayback;
  final VoidCallback? onReload;
  final double iconSize;
  final double textSize;

  const PlaybackEmptyState({
    super.key,
    this.roomName,
    required this.error,
    required this.loading,
    required this.hasPlayback,
    this.onReload,
    this.iconSize = 44,
    this.textSize = 16,
  });

  @override
  Widget build(BuildContext context) {
    final icon = error != null
        ? Icons.error_outline_rounded
        : hasPlayback
        ? Icons.hourglass_top_rounded
        : Icons.ondemand_video_rounded;
    final message =
        error ??
        (loading || hasPlayback
            ? context.l10n.loadingVideo
            : context.l10n.waitingForPlayback);

    final waiting = !loading && !hasPlayback && error == null;
    return Stack(
      children: [
        if (waiting && roomName != null) ...[
          Positioned.fill(child: CinemaBackdrop(seed: roomName!)),
          const Positioned.fill(child: ColoredBox(color: Color(0xB809080F))),
        ] else
          const Positioned.fill(child: ColoredBox(color: Color(0xFF0B0B10))),
        Center(
          child: AppSingleChildScrollView(
            child: AppPanelSurface(
              color: Colors.transparent,
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    icon,
                    color: error == null
                        ? AppColors.playerAccentSoft
                        : Colors.white,
                    size: iconSize,
                  ),
                  const SizedBox(height: 12),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: Text(
                      message,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                        color: Colors.white,
                        fontSize: textSize,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (error != null && !loading && onReload != null) ...[
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      onPressed: onReload,
                      icon: const Icon(Icons.refresh_rounded),
                      label: Text(context.l10n.reloadPlaybackSource),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
