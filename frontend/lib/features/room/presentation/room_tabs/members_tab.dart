part of '../room_screen.dart';

class RoomMemberRow extends StatelessWidget {
  const RoomMemberRow({
    super.key,
    required this.member,
    required this.isCreator,
    required this.isMe,
    required this.blocked,
    required this.onReportMember,
    required this.onReportUser,
    required this.onToggleBlock,
    this.onMakeAdmin,
    this.onRemoveAdmin,
    this.onRemove,
  });

  final SyncTvUser member;
  final bool isCreator;
  final bool isMe;
  final bool blocked;
  final VoidCallback onReportMember;
  final VoidCallback onReportUser;
  final VoidCallback onToggleBlock;
  final VoidCallback? onMakeAdmin;
  final VoidCallback? onRemoveAdmin;
  final VoidCallback? onRemove;

  Widget _menu(BuildContext context) {
    final labels = context.l10n;
    final danger = Theme.of(context).colorScheme.error;
    Widget action(
      IconData icon,
      String title,
      VoidCallback callback, {
      bool destructive = false,
    }) {
      final ink = destructive ? danger : null;
      return MenuItemButton(
        leadingIcon: Icon(icon, size: 20, color: ink),
        onPressed: callback,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: math.max(100, MediaQuery.sizeOf(context).width - 112),
          ),
          child: Text(title, style: TextStyle(color: ink)),
        ),
      );
    }

    return AppMenuAnchor(
      menuChildren: [
        if (onMakeAdmin case final callback?)
          action(
            Icons.admin_panel_settings_outlined,
            labels.makeAdmin,
            callback,
          ),
        if (onRemoveAdmin case final callback?)
          action(Icons.remove_moderator_outlined, labels.removeAdmin, callback),
        action(Icons.flag_outlined, labels.reportMember, onReportMember),
        action(Icons.person_search_outlined, labels.reportUser, onReportUser),
        action(
          Icons.person_off_outlined,
          blocked ? labels.unblockUser : labels.blockUser,
          onToggleBlock,
          destructive: !blocked,
        ),
        if (onRemove case final callback?)
          action(
            Icons.remove_circle_outline,
            labels.removeMember,
            callback,
            destructive: true,
          ),
      ],
      builder: (context, controller, _) => AppIconButton(
        key: ValueKey('room_member_actions-${member.id}'),
        icon: Icons.more_horiz_rounded,
        tooltip: '${labels.moreActions} · ${member.username}',
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final online = member.onlineCount > 0;
    final status = online
        ? context.l10n.onlineConnections(member.connectionCount)
        : context.l10n.offlineJoinedAt(
            DateTime.fromMillisecondsSinceEpoch(member.createdAt * 1000)
                .toString()
                .substring(0, 10),
          );
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 8, 8, 8),
      child: Row(
        children: [
          _RoomAvatarFrame(
            highlighted: isCreator,
            color: colors.primary,
            child: AppAvatar(
              name: member.username,
              backgroundColor: colors.primary.withValues(alpha: 0.1),
              foregroundColor: colors.primary,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    AppTooltip(
                      message: member.username,
                      excludeFromSemantics: true,
                      child: Text(
                        member.username,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (isMe)
                      _RoomMiniBadge(
                        label: context.l10n.me,
                        color: colors.onSurfaceVariant,
                      ),
                    if (blocked)
                      _RoomMiniBadge(
                        label: context.l10n.userBlocked,
                        color: colors.error,
                      ),
                    if (isCreator)
                      _RoomMiniBadge(
                        label: context.l10n.roomOwner,
                        color: colors.tertiary,
                      )
                    else if (member.role.isRoomAdministrator)
                      _RoomMiniBadge(
                        label: context.l10n.administrator,
                        color: colors.secondary,
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    if (online) ...[
                      Icon(
                        Icons.circle,
                        size: 6,
                        color: theme.brightness == Brightness.dark
                            ? AppColors.successOverlay
                            : AppColors.successDeep,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: AppTooltip(
                        message: status,
                        excludeFromSemantics: true,
                        child: Text(
                          status,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (!isMe) _menu(context),
        ],
      ),
    );
  }
}

mixin _RoomMembersTab on _RoomScreenBase {
  @override
  Widget _buildMembersTab() {
    final theme = Theme.of(context);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 8, 0),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  context.l10n.roomMembers,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              AppIconButton(
                tooltip: _membersLoading
                    ? context.l10n.refreshingMembers
                    : context.l10n.refresh,
                icon: Icons.refresh_rounded,
                loading: _membersLoading,
                onPressed: _observeRoomMembers,
              ),
            ],
          ),
        ),
        Expanded(
          child: AppRefreshIndicator(
            onRefresh: _observeRoomMembers,
            child: AppListView.builder(
              physics: const AlwaysScrollableScrollPhysics(),
              itemCount: _members.length,
              itemBuilder: (context, index) {
                final member = _members[index];
                final viewerIsCreator = _isRoomCreator;
                final viewerIsRoomAdmin =
                    _selfMember?.role ==
                    common_enum.RoomMemberRole.ROOM_MEMBER_ROLE_ADMIN;
                final viewerIsSysAdmin = _capabilities.isSystemAdmin;
                int viewerLevel = 1;
                if (viewerIsCreator) {
                  viewerLevel = 3;
                } else if (viewerIsRoomAdmin) {
                  viewerLevel = 2;
                }
                if (viewerIsSysAdmin) {
                  viewerLevel = 4;
                }

                final isTargetCreator =
                    member.role.isRoomCreator ||
                    member.username == widget.room.creator;
                final isTargetAdmin = member.role.isRoomAdministrator;
                final isMe = _currentUser?.id == member.id;
                final isBlocked = _blockedUserIds.contains(member.id);
                final targetLevel = isTargetCreator
                    ? 3
                    : (isTargetAdmin ? 2 : 1);
                final canManageRole =
                    _canManageMemberPermissions && viewerLevel > targetLevel;
                final canKick = _canRemoveMembers && viewerLevel > targetLevel;

                return RoomMemberRow(
                  key: ValueKey(member.id),
                  member: member,
                  isMe: isMe,
                  isCreator: isTargetCreator,
                  blocked: isBlocked,
                  onMakeAdmin:
                      !isTargetCreator &&
                          canManageRole &&
                          member.role.isRoomMember
                      ? () => _setRoomAdmin(member)
                      : null,
                  onRemoveAdmin:
                      !isTargetCreator && canManageRole && isTargetAdmin
                      ? () => _removeRoomAdmin(member)
                      : null,
                  onRemove: !isTargetCreator && canKick
                      ? () => _kickMember(member)
                      : null,
                  onReportMember: () => _showReportRoomMemberDialog(member),
                  onReportUser: () => _showReportUserDialog(member),
                  onToggleBlock: isBlocked
                      ? () => _unblockUserFromRoom(member)
                      : () => _blockUser(
                          userId: member.id,
                          username: member.username,
                        ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _setRoomAdmin(SyncTvUser member) async {
    if (!_canManageMemberPermissions) return;
    final confirmed = await AppDialogs.showStyledDialog<bool>(
      context: context,
      title: context.l10n.makeAdmin,
      icon: const Icon(Icons.admin_panel_settings_rounded, color: Colors.blue),
      content: Text(context.l10n.confirmMakeAdmin(member.username)),
      actions: [
        AppDialogs.createCancelButton(context),
        const SizedBox(width: 8),
        AppDialogs.createConfirmButton(
          context,
          () => Navigator.pop(context, true),
          text: context.l10n.confirm,
        ),
      ],
    );

    if (confirmed == true) {
      try {
        await _roomGateway.setRoomAdmin(widget.room.roomId, member.id);
        _observeRoomMembers();
        if (mounted) {
          AppNotifications.showSuccess(
            context,
            context.l10n.madeAdmin(member.username),
          );
        }
      } catch (e) {
        if (mounted) {
          AppNotifications.showError(context, context.l10n.settingFailed('$e'));
        }
      }
    }
  }

  Future<void> _removeRoomAdmin(SyncTvUser member) async {
    if (!_canManageMemberPermissions) return;
    final confirmed = await AppDialogs.showStyledDialog<bool>(
      context: context,
      title: context.l10n.removeAdmin,
      icon: const Icon(
        Icons.remove_moderator_rounded,
        color: AppColors.warning,
      ),
      content: Text(context.l10n.confirmRemoveAdmin(member.username)),
      actions: [
        AppDialogs.createCancelButton(context),
        const SizedBox(width: 8),
        AppDialogs.createConfirmButton(
          context,
          () => Navigator.pop(context, true),
          text: context.l10n.confirm,
        ),
      ],
    );

    if (confirmed == true) {
      try {
        await _roomGateway.removeRoomAdmin(widget.room.roomId, member.id);
        _observeRoomMembers();
        if (mounted) {
          AppNotifications.showSuccess(
            context,
            context.l10n.removedAdmin(member.username),
          );
        }
      } catch (e) {
        if (mounted) {
          AppNotifications.showError(
            context,
            context.l10n.cancelActionFailed('$e'),
          );
        }
      }
    }
  }

  Future<void> _kickMember(SyncTvUser member) async {
    if (!_canRemoveMembers) return;
    final cooldown = await _askKickCooldownSeconds(member.username);
    if (cooldown == null) return;
    try {
      await _roomGateway.kickMember(
        widget.room.roomId,
        member.id,
        kickCooldownSeconds: cooldown,
      );
      _observeRoomMembers();
      if (mounted) {
        AppNotifications.showSuccess(context, context.l10n.memberKicked);
      }
    } catch (e) {
      if (mounted) {
        AppNotifications.showError(
          context,
          context.l10n.kickMemberFailed('$e'),
        );
      }
    }
  }

  Future<int?> _askKickCooldownSeconds(String username) async {
    final controller = TextEditingController(text: '60');
    final value = await showAppDialog<int>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: Text(context.l10n.kickMember),
        icon: const Icon(Icons.remove_circle_outline),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(context.l10n.confirmKickMember(username)),
            const SizedBox(height: 12),
            AppTextField(
              controller: controller,
              label: context.l10n.cooldownSeconds,
              hintText: '1 - 2592000',
              prefixIcon: Icons.timer_outlined,
              keyboardType: TextInputType.number,
            ),
          ],
        ),
        actions: [
          AppActionButton(
            onPressed: () => Navigator.pop(dialogContext),
            label: context.l10n.cancel,
            style: AppActionButtonStyle.text,
          ),
          AppActionButton(
            onPressed: () {
              final seconds = int.tryParse(controller.text.trim());
              if (seconds == null || seconds < 1 || seconds > 2592000) {
                AppNotifications.showWarning(
                  context,
                  context.l10n.cooldownSecondsRange,
                );
                return;
              }
              Navigator.pop(dialogContext, seconds);
            },
            icon: Icons.logout_rounded,
            label: context.l10n.kick,
            style: AppActionButtonStyle.destructive,
          ),
        ],
      ),
    );
    controller.dispose();
    return value;
  }
}
