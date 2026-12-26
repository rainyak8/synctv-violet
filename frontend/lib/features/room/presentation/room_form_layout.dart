import 'dart:async';

import 'package:flutter/material.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/l10n/l10n.dart';

/// Keep fields mounted when the keyboard opens. Pin the controls only
/// when the remaining viewport has space to edit a field between them.
class RoomFormLayout extends StatefulWidget {
  const RoomFormLayout({
    super.key,
    required this.title,
    required this.icon,
    required this.body,
    required this.actions,
    this.summary,
    this.onClose,
    this.loading = false,
  });

  final String title;
  final IconData icon;
  final Widget body;
  final List<Widget> actions;
  final String? summary;
  final VoidCallback? onClose;
  final bool loading;

  @override
  State<RoomFormLayout> createState() => _RoomFormLayoutState();
}

class _RoomFormLayoutState extends State<RoomFormLayout> {
  final _scroll = ScrollController();
  double _height = 0;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _revealEditor(Duration _) {
    if (!mounted || !_scroll.hasClients) return;
    final editor = FocusManager.instance.primaryFocus?.context;
    if (editor == null ||
        !editor.mounted ||
        editor.findAncestorStateOfType<EditableTextState>() == null ||
        editor.findAncestorStateOfType<_RoomFormLayoutState>() != this) {
      return;
    }
    final target = editor.findRenderObject();
    if (target == null || !target.attached) return;
    unawaited(
      _scroll.position.ensureVisible(
        target,
        alignment: _height < 220 ? 0.24 : 0.45,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      if (_height != constraints.maxHeight) {
        _height = constraints.maxHeight;
        // Dialog animates its insets for several frames. Follow actual
        // viewport changes, never the user's drag or a fixed timer.
        WidgetsBinding.instance.addPostFrameCallback(_revealEditor);
      }
      final theme = Theme.of(context);
      final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
      final pinTitle = constraints.maxHeight >= 400 && scale <= 1.35;
      final pinActions = constraints.maxHeight >= 310 && scale <= 1.35;
      final short = constraints.maxHeight < 220;
      final inset = constraints.maxWidth < 380 ? 16.0 : 22.0;
      final header = Padding(
        padding: EdgeInsets.fromLTRB(inset, 14, inset - 6, 8),
        child: Row(
          children: [
            if (constraints.maxWidth / scale >= 240) ...[
              Icon(widget.icon, size: 24, color: theme.colorScheme.primary),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Semantics(
                header: true,
                namesRoute: true,
                child: Text(
                  widget.title,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
            if (widget.onClose != null)
              AppIconButton(
                tooltip: context.l10n.close,
                icon: Icons.close_rounded,
                onPressed: widget.onClose,
              ),
          ],
        ),
      );
      final footer = Padding(
        padding: EdgeInsets.fromLTRB(
          inset,
          short ? 0 : 8,
          inset,
          short ? 8 : 18,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.summary case final value?) ...[
              Text(
                value,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
            ],
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 10,
              runSpacing: 8,
              children: widget.actions,
            ),
          ],
        ),
      );
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (pinTitle) header,
          if (widget.loading) const AppLinearProgress(minHeight: 2),
          Flexible(
            key: const ValueKey('room-form-viewport'),
            child: AppSingleChildScrollView(
              controller: _scroll,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!pinTitle) header,
                  Padding(
                    key: const ValueKey('room-form-body'),
                    padding: EdgeInsets.fromLTRB(
                      inset,
                      12,
                      inset,
                      short ? 8 : 14,
                    ),
                    child: widget.body,
                  ),
                  if (!pinActions) footer,
                ],
              ),
            ),
          ),
          if (pinActions) footer,
        ],
      );
    },
  );
}
