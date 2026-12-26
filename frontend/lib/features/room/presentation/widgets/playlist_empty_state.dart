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
    return LayoutBuilder(
      builder: (context, bounds) {
        final short = bounds.maxHeight < 150;
        return Align(
          alignment: compact ? const Alignment(0, -0.25) : Alignment.center,
          child: AppSingleChildScrollView(
            padding: EdgeInsets.symmetric(
              horizontal: 12,
              vertical: short ? 4 : 12,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 280),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    context.l10n.playlistEmpty,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (!short || onAdd == null) ...[
                    const SizedBox(height: 6),
                    Text(
                      context.l10n.playlistEmptyDescription,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  if (onAdd != null) ...[
                    SizedBox(
                      height: short
                          ? 8
                          : compact
                          ? 14
                          : 20,
                    ),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: AppOverlayActionButton(
                        onPressed: onAdd,
                        icon: Icons.add_rounded,
                        label: context.l10n.addMedia,
                        foregroundColor: theme.colorScheme.surface,
                        backgroundColor: theme.colorScheme.onSurface,
                        borderRadius: 6,
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        minimumSize: const Size(120, 44),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
