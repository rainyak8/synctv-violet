import 'package:flutter/material.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';

class PlaylistEmptyState extends StatelessWidget {
  final VoidCallback? onAdd;
  final bool compact;

  const PlaylistEmptyState({super.key, this.onAdd, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: AppSingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppEmptyState(
              icon: Icons.movie_filter_outlined,
              iconSize: compact ? 32 : 44,
              iconColor: theme.colorScheme.primary,
              titleStyle: theme.textTheme.titleMedium,
              subtitleStyle: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
              title: context.l10n.playlistEmpty,
              subtitle: context.l10n.playlistEmptyDescription,
              maxWidth: 280,
            ),
            if (onAdd != null) ...[
              const SizedBox(height: 8),
              AppActionButton(
                onPressed: onAdd,
                icon: Icons.add_rounded,
                label: context.l10n.addMedia,
                style: AppActionButtonStyle.tonal,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
